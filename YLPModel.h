// YLPModel.h — line + syllable model for the TIDAL iOS port.
//
// Extended from v10.0 baseline to carry syllable (word-by-word) data.
// The native TIDAL LyricsScene renders from a Swift array of
//   struct LyricsSubtitle { duration: Double /* seconds */; text: String }
// at ivar +0x130. For syllable sync we store supplementary metadata
// via associated objects on the scene, and the YLPSyllableRenderer
// drives per-syllable attributed-string updates on the native cells.
//
// The userscript's word-by-word model:
//   Each line has an optional syllabus[] array of { text, time(ms), duration(ms) }.
//   Syllables are grouped into words (syllable text ending with a space closes
//   a word). The renderer builds a <span class="lyrics-word"> per word, and
//   each syllable gets a <span class="lyrics-syllable"> with wipe animation.
//
// We preserve this grouping: YLPSyllable.wordBoundary marks the end of a word.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// ============================================================================
#pragma mark - Syllable
// ============================================================================

/// One pronounceable unit within a lyric line. Mirrors the userscript's
/// syllabus entry: { text, time(ms), duration(ms), isBackground }.
@interface YLPSyllable : NSObject
@property (nonatomic, copy)   NSString *text;          // e.g. "Hel-" or "lo "
@property (nonatomic, assign) double    startTime;      // seconds (converted from ms)
@property (nonatomic, assign) double    duration;       // seconds
@property (nonatomic, assign) double    endTime;        // seconds (startTime + duration)
@property (nonatomic, assign) BOOL      isBackground;   // background vocal marker
@property (nonatomic, assign) BOOL      wordBoundary;   // true if this syllable ends a word
@end

// ============================================================================
#pragma mark - Line (extended)
// ============================================================================

/// One displayable lyric line — now with optional syllable data.
@interface YLPLine : NSObject
@property (nonatomic, assign) double    startTime;      // seconds
@property (nonatomic, copy)   NSString *text;
@property (nonatomic, assign) BOOL      isGap;
@property (nonatomic, strong, nullable) NSArray<YLPSyllable *> *syllables;
@end

// ============================================================================
#pragma mark - Result
// ============================================================================

typedef NS_ENUM(NSInteger, YLPSyncType) {
    YLPSyncTypeUnsynced = 0,
    YLPSyncTypeSynced   = 1,
};

@interface YLPResult : NSObject
@property (nonatomic, assign) YLPSyncType syncType;
@property (nonatomic, strong) NSArray<YLPLine *> *lines;
@property (nonatomic, copy)   NSString *source;
@property (nonatomic, assign) BOOL      hasSyllableData;  // true if any line has syllables
@end

// ============================================================================
#pragma mark - Song Info
// ============================================================================

@interface YLPSongInfo : NSObject
@property (nonatomic, copy)   NSString *title;
@property (nonatomic, copy)   NSString *artist;
@property (nonatomic, copy)   NSString *album;
@property (nonatomic, assign) double    duration;
@property (nonatomic, copy, nullable) NSString *isrc;
- (NSString *)cacheKey;
@end

// ============================================================================
#pragma mark - Syllable State (runtime)
// ============================================================================

/// Per-syllable highlight state, computed each frame by the renderer.
typedef NS_ENUM(NSInteger, YLPSyllableState) {
    YLPSyllableStateUpcoming  = 0,  // not yet reached — dimmed
    YLPSyllableStatePreActive = 1,  // within 150ms of start — slightly brighter
    YLPSyllableStateActive    = 2,  // currently being sung — full white
    YLPSyllableStateFinished  = 3,  // already sung — full white (persistent)
};

NS_ASSUME_NONNULL_END