/**
 * YouLy+ for TIDAL iOS — v10.1 (word-by-word syllable sync)
 *
 * Extends v10.0's native-faithful line-by-line injection with:
 *   • Word-by-word / syllable-level sync when the upstream API returns
 *     syllabus[] data (KPoe with musixmatch-word source, Radiant with type:"Word").
 *   • A YLPSyllableRenderer that builds per-syllable NSAttributedStrings
 *     on the native UILabel cells, with segmented opacities matching
 *     the userscript's "finished / active / pre-active / upcoming" states.
 *   • All rendering stays within TIDAL's native layout — no custom views,
 *     no tinting, no new UI.
 *
 * How it works:
 *   - YLPController fetches lyrics (line + syllable data) via the userscript's
 *     provider waterfall.
 *   - The Swift bridge (YLPSubtitleBridge.swift) populates the native
 *     [LyricsSubtitle] (line-by-line) AND stores syllable metadata on the
 *     LyricsScene via associated objects.
 *   - YLPSyllableRenderer (ObjC) reads the syllable metadata, hooks into the
 *     cell rendering and time-update cycle, and drives per-syllable
 *     attributed-string updates on each visible cell.
 *   - When no syllable data is available (LRCLIB, plain KPoe), falls back to
 *     standard line-by-line rendering (native behavior unchanged).
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "YLPModel.h"
#import "YLPController.h"
#import "YLPBridge.h"
#import "YLPSyllableRenderer.h"

// ============================================================================
#pragma mark - Ivar offsets (verified build 7555)
// ============================================================================
static const ptrdiff_t kPlayerSceneLyricsButtonOffset = 0x270;

// ============================================================================
#pragma mark - Helpers
// ============================================================================

static BOOL YLPFirstLineRTL(YLPResult *result) {
    for (YLPLine *l in result.lines) {
        if (l.text.length) {
            static NSRegularExpression *re; static dispatch_once_t once;
            dispatch_once(&once, ^{
                re = [NSRegularExpression regularExpressionWithPattern:
                      @"[\\x{0600}-\\x{06FF}\\x{0590}-\\x{05FF}\\x{0750}-\\x{077F}\\x{FB50}-\\x{FDFF}\\x{FE70}-\\x{FEFF}]"
                                                                options:0 error:nil];
            });
            return [re numberOfMatchesInString:l.text options:0 range:NSMakeRange(0, l.text.length)] > 0;
        }
    }
    return NO;
}

// ============================================================================
#pragma mark - Syllable data packing
// ============================================================================

/// Pack syllable arrays from a YLPResult into an NSArray suitable for the
/// Swift bridge's ylp_store_syllable_data(). Each element is either an
/// NSArray<YLPSyllable*> (lines with syllable data) or NSNull (lines without).
static NSArray *YLPPackSyllableData(YLPResult *result) {
    if (!result.hasSyllableData) return @[];
    NSMutableArray *packed = [NSMutableArray arrayWithCapacity:result.lines.count];
    for (YLPLine *line in result.lines) {
        if (line.syllables.count > 0) {
            [packed addObject:line.syllables];
        } else {
            [packed addObject:[NSNull null]];
        }
    }
    return packed;
}

// ============================================================================
#pragma mark - Injection into LyricsScene
// ============================================================================

/// Inject the controller's current lines into a LyricsScene instance.
/// Handles both the line-by-line population AND syllable data storage.
static BOOL YLPInjectIntoScene(id scene) {
    if (!scene) return NO;
    YLPResult *result = [[YLPController shared] currentLines];
    if (result.lines.count == 0) return NO;

    void *scenePtr = (__bridge void *)scene;

    // Respect native lyrics: if TIDAL already populated the array, do nothing.
    if (ylp_native_line_count(scenePtr) > 0) return NO;

    // ---- 1) Line-by-line (native [LyricsSubtitle]) ----
    NSUInteger count = result.lines.count;
    double *times = (double *)malloc(sizeof(double) * count);
    const char **texts = (const char **)malloc(sizeof(char *) * count);
    NSMutableArray<NSString *> *retain = [NSMutableArray arrayWithCapacity:count];
    NSUInteger i = 0;
    for (YLPLine *l in result.lines) {
        times[i] = l.startTime;
        NSString *t = l.text ?: @"";
        [retain addObject:t];
        texts[i] = [t UTF8String];
        i++;
    }
    BOOL synced = (result.syncType == YLPSyncTypeSynced);
    int32_t n = ylp_apply_lyrics(scenePtr, times, texts, (int32_t)count,
                                 synced ? 1 : 0, YLPFirstLineRTL(result) ? 1 : 0);
    free(times);
    free(texts);
    if (n > 0) NSLog(@"[YouLy+] Injected %d lines into LyricsScene (%@)", n, synced ? @"synced" : @"manual");

    // ---- 2) Syllable data (for word-by-word sync) ----
    if (result.hasSyllableData) {
        NSArray *packed = YLPPackSyllableData(result);
        ylp_store_syllable_data(scenePtr, (__bridge void *)packed);

        // Attach / update the syllable renderer
        YLPSyllableRenderer *renderer = [YLPSyllableRenderer attachToScene:scene];
        [renderer setSyllableData:packed];
        // Reapply to visible cells after a short delay (collection view may not
        // have laid out yet)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [renderer reapplyToVisibleCells];
        });
        NSLog(@"[YouLy+] Syllable data stored for word-by-word sync (%lu lines with syllables)",
              (unsigned long)[packed filteredArrayUsingPredicate:
               [NSPredicate predicateWithBlock:^BOOL(id obj, NSDictionary *b) {
                   return [obj isKindOfClass:[NSArray class]] && [(NSArray *)obj count] > 0;
               }]].count);
    }

    return n > 0;
}

/// Keep the native lyrics button visible when we have external lyrics.
static void YLPUpdateLyricsButton(id playerScene) {
    if (!playerScene) return;
    if (![[YLPController shared] hasLinesForCurrentTrack]) return;
    @try {
        Ivar iv = class_getInstanceVariable([playerScene class], "lyricsButton");
        UIButton *btn = nil;
        if (iv) {
            btn = object_getIvar(playerScene, iv);
        } else {
            void *raw = (__bridge void *)playerScene;
            btn = (__bridge UIButton *)(*(void **)((uint8_t *)raw + kPlayerSceneLyricsButtonOffset));
        }
        if ([btn isKindOfClass:[UIButton class]]) {
            if (btn.hidden) btn.hidden = NO;
            if (btn.alpha < 0.99) btn.alpha = 1.0;
            btn.enabled = YES;
            btn.userInteractionEnabled = YES;
        }
    } @catch (__unused NSException *e) {}
}

// ============================================================================
#pragma mark - Hook: LyricsScene
// ============================================================================

%hook _TtC4WiMP11LyricsScene

- (void)lyricsDidChange:(id)notification {
    %orig;
    YLPInjectIntoScene(self);
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    YLPInjectIntoScene(self);
}

// ---- Word-by-word syllable sync hooks ----

/// Post-process each cell to apply syllable-aware attributed strings.
- (id)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    id cell = %orig;
    // Apply syllable styling if a renderer is attached
    YLPSyllableRenderer *renderer = objc_getAssociatedObject(self, kYLPSyllableRendererKey);
    if (renderer && [renderer hasSyllableData]) {
        [renderer applySyllableStylingToCell:cell atIndex:ip.item];
    }
    return cell;
}

/// Drive syllable state updates during playback.
- (void)timeElapsedDidChangeWithScrolledToInitialPosition:(BOOL)scrolledToInitial {
    %orig;
    // Update the renderer's focused position from the scene's ivar
    YLPSyllableRenderer *renderer = objc_getAssociatedObject(self, kYLPSyllableRendererKey);
    if (renderer && [renderer hasSyllableData]) {
        int32_t fp = ylp_scene_focused_position((__bridge void *)self);
        renderer.focusedLineIndex = fp;
        // Get current playback time — we read it from a global or from the
        // scene's own timeElapsed timer. Since the scene doesn't expose
        // currentTime directly, we use the audio session / player.
        // Best-effort: read from the shared MPMusicPlayerController or
        // a cached last-known time.
        NSTimeInterval ct = 0;
        @try {
            // The scene has a timeElapsedTimer; we approximate by reading
            // the system player's current time.
            MPMusicPlayerController *player = [MPMusicPlayerController systemMusicPlayer];
            ct = player.currentPlaybackTime;
        } @catch (NSException *e) {
            ct = 0;
        }
        [renderer updateAtTime:ct];
    }
}

/// Reapply syllable styling after a layout pass.
- (void)viewDidLayoutSubviews {
    %orig;
    YLPSyllableRenderer *renderer = objc_getAssociatedObject(self, kYLPSyllableRendererKey);
    if (renderer && [renderer hasSyllableData]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [renderer reapplyToVisibleCells];
        });
    }
}

%end

// ============================================================================
#pragma mark - Hook: PlayerScene
// ============================================================================

%hook _TtC4WiMP11PlayerScene

- (void)mediaItemWillPlayNotification {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

- (void)didTapLyricsButton:(id)sender {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
            }
            if (win) break;
        }
        Class LyricsSceneCls = objc_getClass("_TtC4WiMP11LyricsScene");
        if (!LyricsSceneCls || !win) return;
        NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
        if (win.rootViewController) [stack addObject:win.rootViewController];
        while (stack.count) {
            UIViewController *vc = stack.lastObject;
            [stack removeLastObject];
            if ([vc isKindOfClass:LyricsSceneCls]) { YLPInjectIntoScene(vc); }
            for (UIViewController *child in vc.childViewControllers) [stack addObject:child];
            if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
        }
    });
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    YLPUpdateLyricsButton(self);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

%end

// ============================================================================
#pragma mark - Hook: PlayQueueManager
// ============================================================================

%hook _TtC4WiMP16PlayQueueManager

- (void)playWithItems:(id)items source:(id)source options:(id)options {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playCurrentItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playNextItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playPreviousItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

%end

// ============================================================================
#pragma mark - Hook: NowPlayingPremiumScene
// ============================================================================

%hook _TtC4WiMP22NowPlayingPremiumScene

- (void)viewDidLoad {
    %orig;
    __weak typeof(self) weakSelf = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kYLPLyricsReadyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        @try {
            id strongSelf = weakSelf;
            id ps = [strongSelf valueForKey:@"playerScene"];
            YLPUpdateLyricsButton(ps);
        } @catch (__unused NSException *e) {}
    }];
}

%end

// ============================================================================
#pragma mark - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        NSLog(@"[YouLy+] v10.1 (word-by-word syllable sync) initializing for %@",
              [NSBundle mainBundle].bundleIdentifier);
        [[YLPController shared] start];
    }
}