// YLPFetcher.h — syllable-aware lyrics fetcher.
//
// Direct ObjC port of the userscript's LyricsService waterfall:
//   1. KPoe / LyricsPlus  (mirrors, /v2/lyrics/get)
//   2. Radiant / Atomix   (api.atomix.one, rl-api.kineticsand.net)
//   3. LRCLIB             (/api/get → /api/search)
//   4. KPoe catalog normalize → retry KPoe
//
// Each provider parser now extracts syllabus[] data when available.
// Times are converted from ms → seconds at parse time.

#import <Foundation/Foundation.h>
#import "YLPModel.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^YLPFetchCompletion)(YLPResult *_Nullable result);

@interface YLPFetcher : NSObject
+ (instancetype)shared;

@property (nonatomic, copy) NSString *preferredSource;

- (void)fetchForSong:(YLPSongInfo *)song
             fetchId:(NSInteger)fetchId
          completion:(YLPFetchCompletion)completion;

- (NSInteger)nextFetchId;
- (void)abort;
@end

NS_ASSUME_NONNULL_END