#import "YLPModel.h"

@implementation YLPSyllable
- (instancetype)init {
    if ((self = [super init])) {
        _startTime = 0;
        _duration  = 0;
        _endTime   = 0;
        _isBackground = NO;
        _wordBoundary = NO;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<YLPSyllable \"%@\" %.3f-%.3f%@%@>",
            self.text, self.startTime, self.endTime,
            self.isBackground ? @" bg" : @"",
            self.wordBoundary ? @" |word" : @""];
}
@end

@implementation YLPLine
@end

@implementation YLPResult
@end

@implementation YLPSongInfo
- (NSString *)cacheKey {
    NSString *t = self.title ?: @"";
    NSString *a = self.artist ?: @"";
    long bucket = self.duration > 0 ? (long)llround(self.duration / 2.0) : 0;
    return [NSString stringWithFormat:@"%@|%@|%ld", t.lowercaseString, a.lowercaseString, bucket];
}
@end