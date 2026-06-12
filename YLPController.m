// YLPController.m — track detection, fetching, caching, syllable-aware.
//
// Userscript guards ported: repairSongInfo, looksLikeBadTidalMetadata,
// isGenericTidalArtist, 2-confirmation debounce.

#import "YLPController.h"
#import "YLPFetcher.h"
#import <MediaPlayer/MediaPlayer.h>

NSString *const kYLPLyricsReadyNotification = @"YLPLyricsReadyNotification";

#pragma mark - Metadata cleaning

static NSString *YLPCNormalize(NSString *s) {
    NSString *out = [(s ?: @"") lowercaseString];
    NSArray *parts = [out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *p in parts) if (p.length) [kept addObject:p];
    return [kept componentsJoinedByString:@" "];
}

static BOOL YLPIsGenericArtist(NSString *artist) {
    NSString *a = YLPCNormalize(artist);
    static NSSet *generic; static dispatch_once_t once;
    dispatch_once(&once, ^{ generic = [NSSet setWithArray:@[@"tidal", @"tracks", @"music"]]; });
    return a.length == 0 || [generic containsObject:a];
}

static BOOL YLPLooksLikeBadMetadata(NSString *title, NSString *artist) {
    NSString *t = YLPCNormalize(title), *a = YLPCNormalize(artist);
    if (!t.length || !a.length) return YES;
    static NSSet *genericTitles, *genericArtists; static dispatch_once_t once;
    dispatch_once(&once, ^{
        genericTitles = [NSSet setWithArray:@[@"tracks",@"track",@"albums",@"album",@"artists",@"artist",
                                              @"playlists",@"playlist",@"videos",@"video",@"home",@"explore",
                                              @"search",@"collection",@"mixes",@"tidal"]];
        genericArtists = [NSSet setWithArray:@[@"tidal",@"tracks",@"music"]];
    });
    return [genericTitles containsObject:t] && [genericArtists containsObject:a];
}

static void YLPRepairInfo(YLPSongInfo *info) {
    if (!info) return;
    if (YLPIsGenericArtist(info.artist) && [info.title rangeOfString:@" / "].location != NSNotFound) {
        NSArray *parts = [info.title componentsSeparatedByString:@" / "];
        if (parts.count >= 2) {
            info.artist = [parts.lastObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            info.title  = [[[parts subarrayWithRange:NSMakeRange(0, parts.count-1)] componentsJoinedByString:@" / "]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        }
    }
    if (YLPIsGenericArtist(info.artist)) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\s[-\\x{2013}\\x{2014}]\\s" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:info.title options:0 range:NSMakeRange(0, info.title.length)];
        if (m) {
            NSString *sep = [info.title substringWithRange:m.range];
            NSArray *parts = [info.title componentsSeparatedByString:sep];
            if (parts.count >= 2) {
                info.artist = [parts.lastObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                info.title  = [[[parts subarrayWithRange:NSMakeRange(0, parts.count-1)] componentsJoinedByString:sep]
                               stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            }
        }
    }
}

#pragma mark -

@implementation YLPController {
    NSString *_currentKey;
    YLPResult *_currentResult;
    NSCache<NSString *, YLPResult *> *_cache;
    NSTimer *_poll;
    NSInteger _fetchId;
    NSString *_pendingKey;
    NSInteger _pendingCount;
}

+ (instancetype)shared {
    static YLPController *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _cache = [NSCache new];
        _cache.countLimit = 60;
        _fetchId = 0;
    }
    return self;
}

- (void)start {
    if (_poll) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_poll = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(NSTimer *t) {
            [self refreshFromNowPlaying];
        }];
    });
}

- (void)observeTrackObject:(id)trackObject {
    [self refreshFromNowPlaying];
}

- (void)refreshFromNowPlaying {
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if (!info) return;

    NSString *title  = [info[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyTitle] : @"";
    NSString *artist = [info[MPMediaItemPropertyArtist] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyArtist] : @"";
    NSString *album  = [info[MPMediaItemPropertyAlbumTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyAlbumTitle] : @"";
    double duration  = [info[MPMediaItemPropertyPlaybackDuration] doubleValue];

    YLPSongInfo *song = [YLPSongInfo new];
    song.title    = title;
    song.artist   = artist;
    song.album    = album;
    song.duration = duration;

    YLPRepairInfo(song);

    if (!song.title.length || !song.artist.length) return;
    if (YLPLooksLikeBadMetadata(song.title, song.artist) || YLPIsGenericArtist(song.artist)) return;

    // 2-confirmation debounce
    NSString *key = song.cacheKey;
    if ([key isEqualToString:_currentKey]) return;  // already on this track

    if (![_pendingKey isEqualToString:key]) {
        _pendingKey   = key;
        _pendingCount = 0;
        return;
    }

    _pendingCount++;
    if (_pendingCount < 2) return;

    // Confirmed new track
    _currentKey = key;
    _pendingKey = nil;
    _pendingCount = 0;

    // Check cache
    YLPResult *cached = [_cache objectForKey:key];
    if (cached) {
        _currentResult = cached;
        [[NSNotificationCenter defaultCenter] postNotificationName:kYLPLyricsReadyNotification object:nil];
        NSLog(@"[YouLy+] Cache hit: %@ - %@ (%lu lines, hasSyllables=%d)",
              title, artist, (unsigned long)cached.lines.count, cached.hasSyllableData);
        return;
    }

    // Fetch
    _currentResult = nil;
    _fetchId = [[YLPFetcher shared] nextFetchId];
    NSInteger fid = _fetchId;

    NSLog(@"[YouLy+] Fetching: %@ - %@", title, artist);

    __weak typeof(self) weakSelf = self;
    [[YLPFetcher shared] fetchForSong:song fetchId:fid completion:^(YLPResult *result) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (![strongSelf->_currentKey isEqualToString:key]) return;  // track changed

        if (result) {
            strongSelf->_currentResult = result;
            [strongSelf->_cache setObject:result forKey:key];
            NSLog(@"[YouLy+] Fetched: %@ - %@ from %@ (%lu lines, hasSyllables=%d)",
                  title, artist, result.source, (unsigned long)result.lines.count, result.hasSyllableData);
        } else {
            strongSelf->_currentResult = nil;
            NSLog(@"[YouLy+] No lyrics found: %@ - %@", title, artist);
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:kYLPLyricsReadyNotification object:nil];
    }];
}

- (YLPResult *)currentLines {
    return _currentResult;
}

- (BOOL)hasLinesForCurrentTrack {
    return _currentResult != nil;
}

@end