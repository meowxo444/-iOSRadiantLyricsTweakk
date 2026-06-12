// YLPSyllableRenderer.h — drives per-syllable attributed-string updates.
//
// Attached to a _TtC4WiMP11LyricsScene instance via an associated object.
// Once syllable data has been stored on the scene (via the Swift bridge),
// this renderer:
//
//   1. Hooks cellForItemAtIndexPath: to build an NSAttributedString where
//      each syllable is a segment with its own foreground color.
//   2. Listens to the scene's timeElapsed timer to update syllable states
//      on the currently focused cell.
//   3. Manages the per-cell styling so that:
//        • Finished syllables → full white (matching native active line)
//        • Active syllable    → full white, bold weight
//        • Pre-active syllable → 55% opacity, anticipating
//        • Upcoming syllables → 35% opacity (matching native blur-inactive)
//
// This produces a word-by-word highlight effect that is faithful to the
// userscript's behavior while staying within the native UILabel cell.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "YLPModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface YLPSyllableRenderer : NSObject

/// Create and attach to a LyricsScene (its UICollectionView's parent VC).
/// Returns nil if the scene is invalid.
+ (nullable instancetype)attachToScene:(id)lyricsScene;

/// Store syllable data for the scene. `linesWithSyllables` is an NSArray
/// where each element is either an NSArray<YLPSyllable*> or NSNull (no syllables
/// for that line).
- (void)setSyllableData:(NSArray *)linesWithSyllables;

/// Call this from the time-update hook. `currentTime` is the player position
/// in seconds. Updates the focused cell's syllable states.
- (void)updateAtTime:(NSTimeInterval)currentTime;

/// Reload all visible cells with syllable-aware attributed strings.
- (void)reapplyToVisibleCells;

/// Focused line index (set externally, read from scene's focusedPosition).
@property (nonatomic, assign) NSInteger focusedLineIndex;

@end

/// Associated object key on LyricsScene instances.
extern const void *kYLPSyllableRendererKey;

NS_ASSUME_NONNULL_END