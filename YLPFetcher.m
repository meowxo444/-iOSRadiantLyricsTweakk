// YLPFetcher.m — syllable-aware lyrics fetcher.
//
// Full ObjC port of the userscript's LyricsService waterfall.
// Each provider parser extracts syllabus[] when the upstream response
// includes word/syllable timing (KPoe with musixmatch-word source,
// Radiant with type:"Word").
//
// Mirror/endpoint ordering, timeout, featuring-strip retry, and
// abort-on-change are all faithful to the userscript v4.3.0-tidal3.

#import "YLPFetcher.h"
#import <UIKit/UIKit.h>   // for UIDevice (user-agent)

// ============================================================================
#pragma mark - Configuration (from userscript CONFIG)
// ============================================================================

static NSString *const kKPoeServers[] = {
    @"https://lyricsplus.binimum.org",
    @"https://lyricsplus-seven.vercel.app",
    @"https://lyricsplus.prjktla.workers.dev",
    @"https://lyrics-plus-backend.vercel.app"
};
static const NSInteger kKPoeServerCount = 4;

static NSString *const kKPoeSourceOrder =
    @"apple,lyricsplus,musixmatch,spotify,qq,deezer,musixmatch-word";

static NSString *const kRadiantEndpoints[][2] = {
    {@"https://api.atomix.one/rl-api",           @"auth"},
    {@"https://rl-api.kineticsand.net/lyrics",   @"noauth"}
};
static const NSInteger kRadiantEndpointCount = 2;

static NSString *const kRadiantAccessTokenId  = @"58hy4s86";
static NSString *const kRadiantAccessToken    = @"xjehy2lfg5h5mjwotoxrcqugam";
static NSString *const kRadiantPlatform       = @"YouLy+ TIDAL";

static NSString *const kLRCLIBGetURL    = @"https://lrclib.net/api/get";
static NSString *const kLRCLIBSearchURL = @"https://lrclib.net/api/search";

static const NSTimeInterval kTimeout = 8.0;

// ============================================================================
#pragma mark - Helpers
// ============================================================================

static NSString *YLPNormalize(NSString *s) {
    if (!s.length) return @"";
    NSString *out = [s lowercaseString];
    out = [out stringByReplacingOccurrencesOfString:@"\u2018" withString:@"'"];
    out = [out stringByReplacingOccurrencesOfString:@"\u2019" withString:@"'"];
    out = [out stringByReplacingOccurrencesOfString:@"\u201c" withString:@"\""];
    out = [out stringByReplacingOccurrencesOfString:@"\u201d" withString:@"\""];
    NSArray *parts = [out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *p in parts) if (p.length) [kept addObject:p];
    return [kept componentsJoinedByString:@" "];
}

static NSString *YLPStripFeaturing(NSString *title) {
    if (!title.length) return title;
    NSMutableString *s = [title mutableCopy];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\s*\\((?:feat\\.|ft\\.|with|prod\\.).*?\\)" options:NSRegularExpressionCaseInsensitive error:nil];
    [re replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    re = [NSRegularExpression regularExpressionWithPattern:
        @"\\s*\\[(?:feat\\.|ft\\.|with|prod\\.).*?\\]" options:NSRegularExpressionCaseInsensitive error:nil];
    [re replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    re = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil];
    [re replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@" "];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

static NSString *YLPPercentEncode(NSString *s) {
    return [s stringByAddingPercentEncodingWithAllowedCharacters:
            [NSCharacterSet URLQueryAllowedCharacterSet]] ?: @"";
}

// ============================================================================
#pragma mark - Syllable parsing
// ============================================================================

/// Parse a syllabus[] array from KPoe/Radiant JSON, converting ms→seconds.
/// Also marks word boundaries: a syllable whose text ends with a space
/// (or is the final syllable of the line) closes a word boundary.
/// This mirrors the userscript's cw (current word span) grouping.
static NSArray<YLPSyllable *> *YLPSyllablesFromJSON(NSArray *rawSyllabus) {
    if (![rawSyllabus isKindOfClass:[NSArray class]] || !rawSyllabus.count) return nil;

    NSMutableArray<YLPSyllable *> *out = [NSMutableArray arrayWithCapacity:rawSyllabus.count];
    for (NSDictionary *s in rawSyllabus) {
        if (![s isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = [s[@"text"] isKindOfClass:[NSString class]] ? s[@"text"] : @"";
        double timeMs   = [s[@"time"] doubleValue];
        double durMs    = [s[@"duration"] doubleValue];
        BOOL isBg       = [s[@"isBackground"] boolValue];

        YLPSyllable *syl = [YLPSyllable new];
        syl.text        = text;
        syl.startTime   = timeMs / 1000.0;
        syl.duration    = durMs / 1000.0;
        syl.endTime     = syl.startTime + syl.duration;
        syl.isBackground = isBg;
        // word boundary: text ends with a space or is the only/last syllable
        syl.wordBoundary = [text hasSuffix:@" "];
        [out addObject:syl];
    }
    // Last syllable always closes a word (if not already marked)
    if (out.count && !out.lastObject.wordBoundary) {
        out.lastObject.wordBoundary = YES;
    }
    return out;
}

// ============================================================================
#pragma mark - Fetcher implementation
// ============================================================================

@implementation YLPFetcher {
    NSInteger _nextId;
    NSMutableArray<NSURLSessionDataTask *> *_activeTasks;
    NSString *_publicIP;
    BOOL _ipFetching;
    NSURLSession *_session;
}

+ (instancetype)shared {
    static YLPFetcher *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _nextId = 1;
        _activeTasks = [NSMutableArray array];
        _preferredSource = [[NSUserDefaults alloc] initWithSuiteName:@"com.aspiro.TIDAL.youlyplus"]
                            .stringForKey:@"preferredSource"] ?: @"auto";
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest  = kTimeout;
        cfg.timeoutIntervalForResource = kTimeout + 4;
        cfg.HTTPAdditionalHeaders = @{
            @"User-Agent": @"YouLyPlus-TIDAL/10.1 (iOS; lyric fetcher)",
            @"Accept":     @"application/json"
        };
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (NSInteger)nextFetchId { return ++_nextId; }

- (void)abort {
    @synchronized (_activeTasks) {
        for (NSURLSessionDataTask *t in _activeTasks) { [t cancel]; }
        [_activeTasks removeAllObjects];
    }
}

- (BOOL)stillCurrent:(NSInteger)fid { return fid == _nextId; }

// ============================================================================
#pragma mark - HTTP helpers
// ============================================================================

- (NSURLSessionDataTask *)GET:(NSString *)url
                      headers:(nullable NSDictionary<NSString*,NSString*> *)headers
                      fetchId:(NSInteger)fid
                   completion:(void(^)(NSData *_Nullable data, NSHTTPURLResponse *_Nullable resp, NSError *_Nullable err))block {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"GET";
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *_) {
        [req setValue:v forHTTPHeaderField:k];
    }];

    __block BOOL resolved = NO;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (resolved) return;
        resolved = YES;
        @synchronized (self->_activeTasks) { [self->_activeTasks removeObject:task]; }
        if (![self stillCurrent:fid]) return;
        block(d, [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil, e);
    }];
    @synchronized (_activeTasks) { [_activeTasks addObject:task]; }
    [task resume];
    return task;
}

- (void)GETJSON:(NSString *)url
        headers:(nullable NSDictionary<NSString*,NSString*> *)headers
        fetchId:(NSInteger)fid
     completion:(void(^)(id _Nullable json))block {
    [self GET:url headers:headers fetchId:fid completion:^(NSData *d, NSHTTPURLResponse *r, NSError *e) {
        if (e || !d || r.statusCode < 200 || r.statusCode >= 300) { block(nil); return; }
        NSError *je = nil;
        id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:&je];
        block(je ? nil : json);
    }];
}

// ============================================================================
#pragma mark - Radiant IP
// ============================================================================

- (void)publicIPWithCompletion:(void(^)(NSString *ip))block {
    if (_publicIP) { block(_publicIP); return; }
    if (_ipFetching) {
        // Wait a short time and try again (simple polling)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.3 * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [self publicIPWithCompletion:block];
        });
        return;
    }
    _ipFetching = YES;
    NSURLSessionDataTask *task = [_session dataTaskWithURL:[NSURL URLWithString:@"https://api.ipify.org?format=text"]
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            self->_ipFetching = NO;
            NSString *ip = @"null";
            if (!e && d) {
                ip = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                ip = [ip stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (!ip.length) ip = @"null";
            }
            self->_publicIP = ip;
            block(ip);
        }];
    [task resume];
}

// ============================================================================
#pragma mark - KPoe / LyricsPlus
// ============================================================================

- (YLPResult *)fetchKPoe:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    // Build two title variants: exact + featuring-stripped
    NSMutableArray<NSDictionary *> *attempts = [NSMutableArray array];
    [attempts addObject:@{@"title": song.title ?: @"", @"artist": song.artist ?: @""}];
    NSString *stripped = YLPStripFeaturing(song.title);
    if (stripped.length && ![stripped isEqualToString:song.title]) {
        [attempts addObject:@{@"title": stripped, @"artist": song.artist ?: @""}];
    }

    for (NSDictionary *attempt in attempts) {
        for (NSInteger i = 0; i < kKPoeServerCount; i++) {
            if (![self stillCurrent:fid]) return nil;
            NSString *base = kKPoeServers[i];
            NSMutableString *url = [NSMutableString stringWithFormat:@"%@/v2/lyrics/get?", base];
            [url appendFormat:@"title=%@", YLPPercentEncode(attempt[@"title"])];
            [url appendFormat:@"&artist=%@", YLPPercentEncode(attempt[@"artist"])];
            if (song.duration > 0) [url appendFormat:@"&duration=%ld", (long)llround(song.duration)];
            if (song.album.length)   [url appendFormat:@"&album=%@", YLPPercentEncode(song.album)];
            if (song.isrc.length)    [url appendFormat:@"&isrc=%@", YLPPercentEncode(song.isrc)];
            [url appendFormat:@"&source=%@", YLPPercentEncode(kKPoeSourceOrder)];

            __block YLPResult *result = nil;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [self GETJSON:url headers:nil fetchId:fid completion:^(id json) {
                result = [self parseKPoe:json];
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kTimeout + 2) * NSEC_PER_SEC)));
            if (result) return result;
        }
    }
    return nil;
}

- (YLPResult *)parseKPoe:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *rawLines = json[@"lyrics"];
    if (![rawLines isKindOfClass:[NSArray class]] || !rawLines.count) return nil;

    NSString *type = [json[@"type"] isKindOfClass:[NSString class]] ? json[@"type"] : @"Line";
    BOOL synced = ![type isEqualToString:@"None"];
    BOOL hasAnySyllables = NO;

    NSMutableArray<YLPLine *> *lines = [NSMutableArray arrayWithCapacity:rawLines.count];
    for (NSDictionary *item in rawLines) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = [item[@"text"] isKindOfClass:[NSString class]] ? item[@"text"] : @"";
        double timeMs  = [item[@"time"] doubleValue];
        double durMs   = [item[@"duration"] doubleValue];

        YLPLine *line  = [YLPLine new];
        line.text       = text;
        line.startTime  = timeMs / 1000.0;
        line.isGap      = !text.length || [text isEqualToString:@"♪"] || [text isEqualToString:@"…"] || [text isEqualToString:@"..."];

        // ---- Syllable extraction (KPoe syllabus array) ----
        NSArray *rawSyl = item[@"syllabus"];
        NSArray<YLPSyllable *> *syllables = YLPSyllablesFromJSON(rawSyl);
        if (syllables) {
            line.syllables = syllables;
            hasAnySyllables = YES;
            // If the KPoe type is "Word" and we got syllables, it's synced by definition
            if ([type isEqualToString:@"Word"]) synced = YES;
        }

        [lines addObject:line];
    }

    // Drop gap lines
    NSMutableArray<YLPLine *> *kept = [NSMutableArray array];
    for (YLPLine *l in lines) if (!l.isGap && l.text.length) [kept addObject:l];
    if (!kept.count) return nil;

    // Sort by startTime if synced
    if (synced) {
        [kept sortUsingComparator:^NSComparisonResult(YLPLine *a, YLPLine *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }

    NSDictionary *meta = [json[@"metadata"] isKindOfClass:[NSDictionary class]] ? json[@"metadata"] : @{};
    NSString *source = meta[@"source"] ?: meta[@"provider"] ?: @"LyricsPlus (KPoe)";

    YLPResult *r = [YLPResult new];
    r.lines        = kept;
    r.syncType     = synced ? YLPSyncTypeSynced : YLPSyncTypeUnsynced;
    r.source       = source;
    r.hasSyllableData = hasAnySyllables;
    return r;
}

// ============================================================================
#pragma mark - Radiant / Atomix
// ============================================================================

- (YLPResult *)fetchRadiant:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSMutableArray<NSDictionary *> *attempts = [NSMutableArray array];
    [attempts addObject:@{@"title": song.title ?: @"", @"artist": song.artist ?: @""}];
    NSString *stripped = YLPStripFeaturing(song.title);
    if (stripped.length && ![stripped isEqualToString:song.title]) {
        [attempts addObject:@{@"title": stripped, @"artist": song.artist ?: @""}];
    }

    for (NSDictionary *attempt in attempts) {
        for (NSInteger ei = 0; ei < kRadiantEndpointCount; ei++) {
            if (![self stillCurrent:fid]) return nil;
            NSString *baseURL   = kRadiantEndpoints[ei][0];
            BOOL needsAuth      = [kRadiantEndpoints[ei][1] isEqualToString:@"auth"];

            NSMutableString *url = [NSMutableString stringWithFormat:@"%@?", baseURL];
            [url appendFormat:@"title=%@", YLPPercentEncode(attempt[@"title"])];
            [url appendFormat:@"&artist=%@", YLPPercentEncode(attempt[@"artist"])];
            [url appendFormat:@"&platform=%@", YLPPercentEncode(kRadiantPlatform)];
            if (song.isrc.length) [url appendFormat:@"&isrc=%@", YLPPercentEncode(song.isrc)];

            NSMutableDictionary *headers = [NSMutableDictionary dictionary];
            if (needsAuth) {
                headers[@"P-Access-Token-Id"] = kRadiantAccessTokenId;
                headers[@"P-Access-Token"]    = kRadiantAccessToken;
                // IP is resolved synchronously if cached, async otherwise (rare)
                __block NSString *ip = @"null";
                dispatch_semaphore_t ipSem = dispatch_semaphore_create(0);
                [self publicIPWithCompletion:^(NSString *pip) {
                    ip = pip;
                    dispatch_semaphore_signal(ipSem);
                }];
                dispatch_semaphore_wait(ipSem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
                headers[@"x-client-ip"] = ip;
            }

            __block YLPResult *result = nil;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [self GETJSON:url headers:headers fetchId:fid completion:^(id json) {
                result = [self parseRadiant:json];
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kTimeout + 2) * NSEC_PER_SEC)));
            if (result) return result;
        }
    }
    return nil;
}

- (YLPResult *)parseRadiant:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *rawData = json[@"data"];
    if (![rawData isKindOfClass:[NSArray class]] || !rawData.count) return nil;

    NSString *type = [json[@"type"] isKindOfClass:[NSString class]] ? json[@"type"] : @"Line";
    BOOL hasAnySyllables = NO;

    NSMutableArray<YLPLine *> *lines = [NSMutableArray arrayWithCapacity:rawData.count];
    for (NSDictionary *item in rawData) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text   = [item[@"text"] isKindOfClass:[NSString class]] ? item[@"text"] : @"";
        double startMs   = [item[@"startTime"] doubleValue];
        double durMs     = [item[@"duration"] doubleValue];
        double endMs     = item[@"endTime"] ? [item[@"endTime"] doubleValue] : (startMs + durMs);

        YLPLine *line  = [YLPLine new];
        line.text       = text;
        line.startTime  = startMs / 1000.0;
        line.isGap      = !text.length || [text isEqualToString:@"♪"] || [text isEqualToString:@"…"] || [text isEqualToString:@"..."];

        // ---- Syllable extraction (Radiant syllabus array) ----
        NSArray *rawSyl = item[@"syllabus"];
        NSArray<YLPSyllable *> *syllables = YLPSyllablesFromJSON(rawSyl);
        if (syllables) {
            line.syllables = syllables;
            hasAnySyllables = YES;
        }

        [lines addObject:line];
    }

    // Drop gaps
    NSMutableArray<YLPLine *> *kept = [NSMutableArray array];
    for (YLPLine *l in lines) if (!l.isGap && l.text.length) [kept addObject:l];
    if (!kept.count) return nil;

    // Radiant data is always timestamped
    [kept sortUsingComparator:^NSComparisonResult(YLPLine *a, YLPLine *b) {
        if (a.startTime < b.startTime) return NSOrderedAscending;
        if (a.startTime > b.startTime) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSDictionary *meta = [json[@"metadata"] isKindOfClass:[NSDictionary class]] ? json[@"metadata"] : @{};
    NSString *source = meta[@"source"] ? [NSString stringWithFormat:@"Radiant Lyrics / %@", meta[@"source"]] : @"Radiant Lyrics";

    YLPResult *r  = [YLPResult new];
    r.lines        = kept;
    r.syncType     = YLPSyncTypeSynced;
    r.source       = source;
    r.hasSyllableData = hasAnySyllables;
    return r;
}

// ============================================================================
#pragma mark - LRCLIB
// ============================================================================

- (YLPResult *)fetchLRCLib:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    // Try exact match first
    YLPResult *exact = [self fetchLRCLibExact:song fetchId:fid];
    if (exact) return exact;
    return [self fetchLRCLibSearch:song fetchId:fid];
}

- (YLPResult *)fetchLRCLibExact:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSMutableString *url = [NSMutableString stringWithFormat:@"%@?", kLRCLIBGetURL];
    [url appendFormat:@"artist_name=%@", YLPPercentEncode(song.artist ?: @"")];
    [url appendFormat:@"&track_name=%@", YLPPercentEncode(song.title ?: @"")];
    if (song.album.length)   [url appendFormat:@"&album_name=%@", YLPPercentEncode(song.album)];
    if (song.duration > 0)   [url appendFormat:@"&duration=%ld", (long)llround(song.duration)];

    __block YLPResult *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self GETJSON:url headers:nil fetchId:fid completion:^(id json) {
        result = [self parseLRCLib:json];
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kTimeout + 2) * NSEC_PER_SEC)));
    return result;
}

- (YLPResult *)fetchLRCLibSearch:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSString *q = [[NSString stringWithFormat:@"%@ %@", song.artist ?: @"", song.title ?: @""]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!q.length) return nil;

    NSString *url = [NSString stringWithFormat:@"%@?q=%@", kLRCLIBSearchURL, YLPPercentEncode(q)];

    __block YLPResult *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self GETJSON:url headers:nil fetchId:fid completion:^(id json) {
        if (![json isKindOfClass:[NSArray class]] || ![(NSArray *)json count]) {
            dispatch_semaphore_signal(sem);
            return;
        }
        NSArray *results = (NSArray *)json;
        NSString *targetTitle  = YLPNormalize(song.title);
        NSString *targetArtist = YLPNormalize(song.artist);

        // Score and pick best
        NSDictionary *best = nil;
        NSInteger bestScore = -1;
        for (NSDictionary *item in results) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *it = YLPNormalize(item[@"trackName"]);
            NSString *ia = YLPNormalize(item[@"artistName"]);
            NSInteger score = 0;
            if ([item[@"syncedLyrics"] isKindOfClass:[NSString class]] && [item[@"syncedLyrics"] length]) score += 100;
            if ([it isEqualToString:targetTitle]) score += 35;
            else if ([it rangeOfString:targetTitle].location != NSNotFound || [targetTitle rangeOfString:it].location != NSNotFound) score += 15;
            if ([ia isEqualToString:targetArtist]) score += 30;
            else if ([ia rangeOfString:targetArtist].location != NSNotFound || [targetArtist rangeOfString:ia].location != NSNotFound) score += 15;
            if (song.duration > 0 && item[@"duration"]) {
                double diff = fabs([item[@"duration"] doubleValue] - song.duration);
                if (diff <= 2) score += 25;
                else if (diff <= 5) score += 12;
            }
            if (score > bestScore) { bestScore = score; best = item; }
        }
        result = [self parseLRCLib:best];
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kTimeout + 2) * NSEC_PER_SEC)));
    return result;
}

- (YLPResult *)parseLRCLib:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;

    NSString *synced = [json[@"syncedLyrics"] isKindOfClass:[NSString class]] ? json[@"syncedLyrics"] : nil;
    if (synced.length) {
        // Parse LRC format: [mm:ss.xx]text or [mm:ss.xxx]text
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
            @"^\\[(\\d{1,3}):(\\d{2})\\.(\\d{2,3})\\](.*)$" options:NSRegularExpressionAnchorsMatchLines error:nil];
        NSArray<NSTextCheckingResult *> *matches = [re matchesInString:synced options:0 range:NSMakeRange(0, synced.length)];
        if (!matches.count) return nil;

        NSMutableArray<YLPLine *> *lines = [NSMutableArray arrayWithCapacity:matches.count];
        for (NSTextCheckingResult *m in matches) {
            if (m.numberOfRanges < 5) continue;
            NSInteger mm  = [[synced substringWithRange:[m rangeAtIndex:1]] integerValue];
            NSInteger ss  = [[synced substringWithRange:[m rangeAtIndex:2]] integerValue];
            NSString *msStr = [synced substringWithRange:[m rangeAtIndex:3]];
            double ms     = [msStr doubleValue];
            double t      = mm * 60.0 + ss + ms / (msStr.length == 2 ? 100.0 : 1000.0);
            NSString *text = [[synced substringWithRange:[m rangeAtIndex:4]] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

            BOOL isGap = !text.length || [text isEqualToString:@"♪"] || [text isEqualToString:@"…"] || [text isEqualToString:@"..."];
            YLPLine *line = [YLPLine new];
            line.text      = text;
            line.startTime = t;
            line.isGap     = isGap;
            // LRC has no syllable data
            [lines addObject:line];
        }

        NSMutableArray<YLPLine *> *kept = [NSMutableArray array];
        for (YLPLine *l in lines) if (!l.isGap && l.text.length) [kept addObject:l];
        if (!kept.count) return nil;

        YLPResult *r = [YLPResult new];
        r.lines        = kept;
        r.syncType     = YLPSyncTypeSynced;
        r.source       = @"LRCLIB";
        r.hasSyllableData = NO;  // LRC has no syllable timing
        return r;
    }

    // Plain lyrics fallback
    NSString *plain = [json[@"plainLyrics"] isKindOfClass:[NSString class]] ? json[@"plainLyrics"] : nil;
    if (plain.length) {
        NSArray *parts = [plain componentsSeparatedByString:@"\n"];
        NSMutableArray<YLPLine *> *lines = [NSMutableArray arrayWithCapacity:parts.count];
        for (NSString *p in parts) {
            NSString *trimmed = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (!trimmed.length) continue;
            YLPLine *line = [YLPLine new];
            line.text  = trimmed;
            line.isGap = NO;
            [lines addObject:line];
        }
        if (lines.count) {
            YLPResult *r = [YLPResult new];
            r.lines        = lines;
            r.syncType     = YLPSyncTypeUnsynced;
            r.source       = @"LRCLIB (Plain)";
            r.hasSyllableData = NO;
            return r;
        }
    }
    return nil;
}

// ============================================================================
#pragma mark - KPoe Catalog Search (last resort)
// ============================================================================

- (YLPSongInfo *)searchKPoeCatalog:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSString *q = [[NSString stringWithFormat:@"%@ %@", song.title ?: @"", song.artist ?: @""]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!q.length) return nil;

    for (NSInteger i = 0; i < kKPoeServerCount; i++) {
        if (![self stillCurrent:fid]) return nil;
        NSString *url = [NSString stringWithFormat:@"%@/v1/songlist/search?q=%@",
                         kKPoeServers[i], YLPPercentEncode(q)];

        __block YLPSongInfo *out = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [self GETJSON:url headers:nil fetchId:fid completion:^(id json) {
            NSArray *results = nil;
            if ([json isKindOfClass:[NSDictionary class]] && [json[@"results"] isKindOfClass:[NSArray class]]) {
                results = json[@"results"];
            } else if ([json isKindOfClass:[NSArray class]]) {
                results = json;
            }
            NSDictionary *chosen = nil;
            for (NSDictionary *item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                if ([item[@"id"] isKindOfClass:[NSDictionary class]] && item[@"id"][@"appleMusic"]) { chosen = item; break; }
                if (!chosen) chosen = item;
            }
            if (chosen[@"title"] && chosen[@"artist"]) {
                out = [YLPSongInfo new];
                out.title    = chosen[@"title"];
                out.artist   = chosen[@"artist"];
                out.album    = chosen[@"album"] ?: song.album;
                out.duration = chosen[@"durationMs"] ? llround([chosen[@"durationMs"] doubleValue] / 1000.0) : song.duration;
                out.isrc     = chosen[@"isrc"] ?: song.isrc;
            }
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kTimeout + 2) * NSEC_PER_SEC)));
        if (out) return out;
    }
    return nil;
}

// ============================================================================
#pragma mark - Orchestrator
// ============================================================================

- (void)fetchForSong:(YLPSongInfo *)song fetchId:(NSInteger)fid completion:(YLPFetchCompletion)completion {
    NSString *pref = self.preferredSource;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        YLPResult *r = nil;
        @try {
            if ([pref isEqualToString:@"kpoe"]) {
                r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            } else if ([pref isEqualToString:@"radiant"]) {
                r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            } else if ([pref isEqualToString:@"lrclib"]) {
                r = [self fetchLRCLib:song fetchId:fid];
                if (!r) r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
            } else {
                r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            }
            if (!r && ![pref isEqualToString:@"lrclib"]) {
                YLPSongInfo *norm = [self searchKPoeCatalog:song fetchId:fid];
                if (norm) r = [self fetchKPoe:norm fetchId:fid];
            }
        } @catch (NSException *e) {
            NSLog(@"[YouLy+] fetch exception: %@", e);
            r = nil;
        }
        BOOL current = [self stillCurrent:fid];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!current) return;
            completion(r);
        });
    });
}

@end