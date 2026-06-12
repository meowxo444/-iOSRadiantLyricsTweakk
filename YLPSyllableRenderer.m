// YLPSyllableRenderer.m — per-syllable attributed-string rendering.
//
// Strategy:
//   We hook cellForItemAtIndexPath: (via the Tweak.xm %hook, not here) to
//   call our -applySyllableStylingToCell:atIndex: after the native cell is
//   built. This method sets the cell's label.attributedText to an
//   NSAttributedString where each syllable is a segment colored according to
//   its state (finished/active/preActive/upcoming).
//
//   On each time update, we recompute syllable states for the focused line
//   and update that cell's attributedText. The update is batched and
//   throttled so we don't rebuild the string on every 250ms tick unless
//   the active syllable actually changed.
//
// Color palette (matches TIDAL's native look):
//   Finished  → white, alpha 1.0  (the native active-line text color)
//   Active    → white, alpha 1.0  (bright, prominent)
//   PreActive → white, alpha 0.55 (subtle anticipation)
//   Upcoming  → white, alpha 0.35 (dimmed, matches native blur-inactive)

#import "YLPSyllableRenderer.h"
#import <objc/runtime.h>

const void *kYLPSyllableRendererKey = &kYLPSyllableRendererKey;

// ============================================================================
#pragma mark - Constants
// ============================================================================

static const NSTimeInterval kPreActiveWindow = 0.150;  // 150ms before syllable start

// Opacity values matching the userscript's color scheme
static const CGFloat kFinishedAlpha  = 1.0;
static const CGFloat kActiveAlpha    = 1.0;
static const CGFloat kPreActiveAlpha = 0.55;
static const CGFloat kUpcomingAlpha  = 0.35;

// Background color transition values (for the "wipe" feel)
static NSString *const kFinishedColor  = @"#FFFFFF";
static NSString *const kActiveColor    = @"#FFFFFF";
static NSString *const kPreActiveColor = @"#FFFFFF";
static NSString *const kUpcomingColor  = @"#FFFFFF";

// ============================================================================
#pragma mark - YLPSyllableRenderer
// ============================================================================

@implementation YLPSyllableRenderer {
    __weak id _scene;                          // LyricsScene instance
    NSArray<NSArray<YLPSyllable *> *> *_syllableData;  // per-line syllable arrays
    NSInteger _lastActiveSyllableIndex;        // to detect changes
    NSInteger _lastFocusedLine;                // to detect line changes
    BOOL _hasSyllableData;
}

+ (instancetype)attachToScene:(id)lyricsScene {
    if (!lyricsScene) return nil;
    // Check if we already have one
    YLPSyllableRenderer *existing = objc_getAssociatedObject(lyricsScene, kYLPSyllableRendererKey);
    if (existing) return existing;

    YLPSyllableRenderer *r = [YLPSyllableRenderer new];
    r->_scene = lyricsScene;
    r->_lastActiveSyllableIndex = -1;
    r->_lastFocusedLine = -1;
    objc_setAssociatedObject(lyricsScene, kYLPSyllableRendererKey, r, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSLog(@"[YouLy+] SyllableRenderer attached to scene %@", lyricsScene);
    return r;
}

- (void)setSyllableData:(NSArray *)linesWithSyllables {
    _syllableData = [linesWithSyllables copy];
    _hasSyllableData = NO;
    for (id item in _syllableData) {
        if ([item isKindOfClass:[NSArray class]] && [(NSArray *)item count] > 0) {
            _hasSyllableData = YES;
            break;
        }
    }
    _lastActiveSyllableIndex = -1;
    _lastFocusedLine = -1;
    NSLog(@"[YouLy+] SyllableRenderer: stored %lu lines, hasSyllableData=%d",
          (unsigned long)_syllableData.count, _hasSyllableData);
}

- (BOOL)hasSyllableData { return _hasSyllableData; }

// ============================================================================
#pragma mark - Cell styling
// ============================================================================

/// Apply syllable-aware attributed string to a cell's label.
/// Called from the cellForItemAtIndexPath: hook in Tweak.xm.
- (void)applySyllableStylingToCell:(id)cellObj atIndex:(NSInteger)lineIndex {
    if (!_hasSyllableData || !cellObj) return;
    if (lineIndex < 0 || lineIndex >= (NSInteger)_syllableData.count) return;

    id item = _syllableData[lineIndex];
    if (![item isKindOfClass:[NSArray class]] || [(NSArray *)item count] == 0) return;

    NSArray<YLPSyllable *> *syllables = (NSArray *)item;

    // Get the cell's label — ivar +0x8 on LyricsCollectionViewCell
    // (verified in build 7555: _TtC4WiMP24LyricsCollectionViewCell has a single `label` ivar)
    UILabel *label = nil;
    @try {
        Ivar labelIvar = class_getInstanceVariable([cellObj class], "label");
        if (labelIvar) {
            label = object_getIvar(cellObj, labelIvar);
        }
    } @catch (NSException *e) {
        label = nil;
    }

    if (![label isKindOfClass:[UILabel class]]) return;

    // Build the attributed string — all syllables use the same base font
    // but different foreground colors based on their state.
    UIFont *baseFont = label.font ?: [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    NSMutableAttributedString *attrStr = [[NSMutableAttributedString alloc] init];

    for (NSInteger si = 0; si < (NSInteger)syllables.count; si++) {
        YLPSyllable *syl = syllables[si];
        NSString *text = syl.text ?: @"";
        if (!text.length) continue;

        // Determine state based on whether this is the focused line
        YLPSyllableState state = YLPSyllableStateUpcoming;
        if (lineIndex == _lastFocusedLine) {
            state = [self stateForSyllableAtIndex:si];
        }

        CGFloat alpha = [self alphaForState:state];
        UIColor *color = [UIColor colorWithWhite:1.0 alpha:alpha];

        // Active syllable gets a slightly heavier weight for emphasis
        UIFont *font = baseFont;
        if (state == YLPSyllableStateActive) {
            font = [UIFont systemFontOfSize:baseFont.pointSize weight:UIFontWeightHeavy];
        }

        NSDictionary *attrs = @{
            NSForegroundColorAttributeName: color,
            NSFontAttributeName: font,
            // Tag each syllable with its index for later identification
            @"YLPSyllableIndex": @(si)
        };
        NSAttributedString *segment = [[NSAttributedString alloc] initWithString:text attributes:attrs];
        [attrStr appendAttributedString:segment];
    }

    label.attributedText = attrStr;
}

/// State for a syllable on the currently focused line, given the playback time.
- (YLPSyllableState)stateForSyllableAtIndex:(NSInteger)si {
    if (si < _lastActiveSyllableIndex) return YLPSyllableStateFinished;
    if (si == _lastActiveSyllableIndex) return YLPSyllableStateActive;
    if (si == _lastActiveSyllableIndex + 1) return YLPSyllableStatePreActive;
    return YLPSyllableStateUpcoming;
}

- (CGFloat)alphaForState:(YLPSyllableState)state {
    switch (state) {
        case YLPSyllableStateFinished:  return kFinishedAlpha;
        case YLPSyllableStateActive:    return kActiveAlpha;
        case YLPSyllableStatePreActive: return kPreActiveAlpha;
        case YLPSyllableStateUpcoming:  return kUpcomingAlpha;
    }
}

// ============================================================================
#pragma mark - Time update
// ============================================================================

/// Called from the scene's timeElapsedDidChangeWithScrolledToInitialPosition: hook.
/// `currentTime` is the player position in seconds.
- (void)updateAtTime:(NSTimeInterval)currentTime {
    if (!_hasSyllableData) return;

    NSInteger focusedLine = _focusedLineIndex;
    if (focusedLine < 0 || focusedLine >= (NSInteger)_syllableData.count) {
        _lastFocusedLine = -1;
        _lastActiveSyllableIndex = -1;
        return;
    }

    id item = _syllableData[focusedLine];
    if (![item isKindOfClass:[NSArray class]] || [(NSArray *)item count] == 0) {
        _lastFocusedLine = focusedLine;
        _lastActiveSyllableIndex = -1;
        return;
    }

    NSArray<YLPSyllable *> *syllables = (NSArray *)item;

    // Find which syllable is active at currentTime
    NSInteger activeSyl = -1;
    for (NSInteger si = 0; si < (NSInteger)syllables.count; si++) {
        YLPSyllable *syl = syllables[si];
        if (currentTime >= syl.startTime && currentTime < syl.endTime) {
            activeSyl = si;
            break;
        }
        if (currentTime >= syl.endTime) {
            activeSyl = si;  // keep advancing; the last finished syllable wins for "finished"
        }
    }
    // If we're past all syllables, mark all as finished
    if (activeSyl == -1 && syllables.count > 0) {
        // Check if we're past the last syllable
        if (currentTime >= syllables.lastObject.endTime) {
            activeSyl = syllables.count;  // all finished
        }
    }

    // Detect changes
    BOOL lineChanged   = (focusedLine != _lastFocusedLine);
    BOOL sylChanged    = (activeSyl != _lastActiveSyllableIndex);
    _lastFocusedLine   = focusedLine;
    _lastActiveSyllableIndex = activeSyl;

    if (lineChanged || sylChanged) {
        [self updateCellAtIndex:focusedLine];
        // Also update the previous line to reset its state
        if (lineChanged && _lastFocusedLine >= 0 && _lastFocusedLine != focusedLine) {
            [self updateCellAtIndex:_lastFocusedLine];
        }
    }
}

/// Rebuild the attributed string for a specific cell and update it.
- (void)updateCellAtIndex:(NSInteger)lineIndex {
    id scene = _scene;
    if (!scene) return;

    UICollectionView *cv = nil;
    @try {
        Ivar cvIvar = class_getInstanceVariable([scene class], "collectionView");
        if (cvIvar) {
            cv = object_getIvar(scene, cvIvar);
        }
    } @catch (NSException *e) { return; }

    if (![cv isKindOfClass:[UICollectionView class]]) return;

    NSIndexPath *ip = [NSIndexPath indexPathForItem:lineIndex inSection:0];
    UICollectionViewCell *cell = [cv cellForItemAtIndexPath:ip];
    if (cell) {
        [self applySyllableStylingToCell:cell atIndex:lineIndex];
    }
}

/// Reapply syllable styling to all currently visible cells.
- (void)reapplyToVisibleCells {
    id scene = _scene;
    if (!scene) return;

    UICollectionView *cv = nil;
    @try {
        Ivar cvIvar = class_getInstanceVariable([scene class], "collectionView");
        if (cvIvar) {
            cv = object_getIvar(scene, cvIvar);
        }
    } @catch (NSException *e) { return; }

    if (![cv isKindOfClass:[UICollectionView class]]) return;

    for (UICollectionViewCell *cell in cv.visibleCells) {
        NSIndexPath *ip = [cv indexPathForCell:cell];
        if (ip) {
            [self applySyllableStylingToCell:cell atIndex:ip.item];
        }
    }
}

@end