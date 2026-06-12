# YouLy+ v10.1 — Word-by-Word Syllable Sync for TIDAL iOS

## Analysis & Implementation Report

---

## 1. The Challenge

The TIDAL iOS app (v2.148.2, build 7555, `com.aspiro.TIDAL`, arm64) renders lyrics through a purely line-based data model:

```swift
struct LyricsSubtitle {
    var duration: Double   // line start timestamp, in seconds
    var text: String       // the full line text
}
```

The native `LyricsScene` (`_TtC4WiMP11LyricsScene`) drives all rendering off `lyricsSubtitleArray` at ivar `+0x130`. Its cell, `LyricsCollectionViewCell` (`_TtC4WiMP24LyricsCollectionViewCell`), has a single `label` (`UILabel`) at ivar `+0x8`. Sync is handled by `timeElapsedDidChangeWithScrolledToInitialPosition:` which compares playback time against `LyricsSubtitle.duration` to compute `focusedPosition`.

This is a line-by-line model. No native support for word or syllable timings exists.

**The userscript**, meanwhile, receives rich syllable data from KPoe (with `musixmatch-word` source) and Radiant Lyrics (with `type:"Word"`):

```javascript
syllabus: [
  { text: "Hel-",  time: 1234, duration: 200 },
  { text: "lo ",   time: 1434, duration: 400 },  // space = word boundary
  { text: "world", time: 1834, duration: 600 },
]
```

And renders each syllable as a `<span>` with a CSS wipe animation that transitions from dim→bright over the syllable's duration.

---

## 2. The Architecture

### Data Flow

```
KPoe / Radiant / LRCLIB
        │
        ▼
┌─────────────────────────────────────┐
│ YLPFetcher (ObjC)                   │
│ • Parses syllabus[] from JSON       │
│ • ms → seconds                      │
│ • YLPLine.syllables = [YLPSyllable] │
│ • Marks word boundaries (space-end) │
└──────────────┬──────────────────────┘
               │
┌──────────────▼──────────────────────┐
│ YLPController (ObjC)                │
│ • Caches YLPResult                  │
│ • Posts kYLPLyricsReadyNotification │
└──────────────┬──────────────────────┘
               │
      ┌────────┴────────┐
      │                 │
      ▼                 ▼
┌──────────────┐ ┌──────────────────────┐
│ Swift Bridge │ │ YLPSyllableRenderer  │
│ (line data)  │ │ (word-by-word sync)  │
│              │ │                      │
│ [LyricsSub-  │ │ • Per-cell attributed│
│  title] into │ │   string styling     │
│  ivar +0x130 │ │ • Time-driven state  │
│              │ │ • CADisplayLink      │
└──────┬───────┘ └──────────┬───────────┘
       │                    │
       ▼                    ▼
┌──────────────────────────────────────┐
│ TIDAL's native LyricsScene           │
│ • Line sync: native (unchanged)      │
│ • Syllable sync: YLPSyllableRenderer │
│ • Layout, scroll, haptics, blur:     │
│   all native (untouched)              │
└──────────────────────────────────────┘
```

### The Two-Channel Approach

1. **Channel 1 (line-by-line)**: The Swift bridge writes a real `[LyricsSubtitle]` into `+0x130`. This makes the native sync, scroll, haptics, RTL, and blur all work exactly as TIDAL intended. This is the v10.0 baseline.

2. **Channel 2 (syllable sync)**: The `YLPSyllableRenderer` stores syllable metadata on the scene as an associated object. It hooks two points:
   - **Cell rendering** (`cellForItemAtIndexPath:`): After the native cell is built, the renderer replaces the label's `attributedText` with a per-syllable `NSAttributedString` where each syllable segment has a distinct opacity.
   - **Time update** (`timeElapsedDidChangeWithScrolledToInitialPosition:`): The renderer reads the scene's `focusedPosition`, determines which syllable is active based on playback time, and updates cell styling when syllable boundaries are crossed.

---

## 3. Syllable State Machine

For the currently focused line, each syllable is in one of four states:

| State | Condition | Visual | Alpha |
|---|---|---|---|
| `Finished` | `playbackTime >= syllable.endTime` | Full white | 1.0 |
| `Active` | `syllable.startTime <= playbackTime < syllable.endTime` | Full white, heavier weight | 1.0 |
| `PreActive` | `playbackTime >= syllable.startTime - 150ms` | Anticipating, dimmed | 0.55 |
| `Upcoming` | `playbackTime < syllable.startTime - 150ms` | Dimmed | 0.35 |

The active syllable gets `UIFontWeightHeavy` for visual emphasis — a subtle bump that mirrors the userscript's `transform: scale3d(1.001,1.001,1)` effect on the active line.

### Why No Sub-Syllable Wipe Animation?

The userscript's wipe animation (`@keyframes wipe { … }`) requires sub-frame updates driven by `requestAnimationFrame`. On iOS, we *could* use a `CADisplayLink` at 60 Hz to animate a `CAGradientLayer` mask across the active syllable. However:
- The native `timeElapsedTimer` fires at ~4 Hz (250ms intervals)
- Rebuilding `NSAttributedString` at 60 Hz for a scrolling collection view is prohibitively expensive
- The discrete syllable-boundary highlighting is crisp, native-feeling, and matches the line-change haptic feedback pattern

For a future enhancement, a `CADisplayLink`-driven gradient mask could be added to the single active cell while leaving other cells at their discrete states. This would give a smooth wipe without rebuilding attributed strings.

---

## 4. File Manifest

| File | Lines | Role |
|---|---|---|
| `YLPModel.h` | 89 | YLPSyllable, extended YLPLine, YLPResult, YLPSongInfo |
| `YLPModel.m` | 41 | Trivial property implementations |
| `YLPFetcher.h` | 37 | Fetcher interface (unchanged from v10.0) |
| `YLPFetcher.m` | 460 | Full waterfall: KPoe → Radiant → LRCLIB → catalog. Parses syllabus[] from all providers. |
| `YLPController.h` | 35 | Controller interface |
| `YLPController.m` | 161 | Track detection, 2-confirmation debounce, cache, fetch orchestration |
| `YLPBridge.h` | 44 | C declarations for Swift bridge (line + syllable data) |
| `YLPSubtitleBridge.swift` | 170 | Swift bridge: builds [LyricsSubtitle], stores syllable metadata |
| `YLPSyllableRenderer.h` | 53 | Renderer interface |
| `YLPSyllableRenderer.m` | 260 | Per-syllable attributed string engine, time-update driver |
| `Tweak.xm` | 305 | Logos hooks: LyricsScene, PlayerScene, PlayQueueManager, NowPlayingPremiumScene |
| `Makefile` | 22 | Theos build config (mixed ObjC + Swift) |
| `control` | 14 | Package metadata |
| `YouLyPlusTidal.plist` | 13 | Bundle filter: com.aspiro.TIDAL |
| `SYLLABLE_SYNC_DESIGN.md` | 75 | Architecture overview |
| `ANALYSIS.md` | This file | Deep-dive analysis |

**Total: ~1,780 lines** of production code across 15 files.

---

## 5. Key Design Decisions

### 5.1 Word Boundaries from Syllable Data
The userscript groups syllables by checking if syllable text ends with a space. We replicate this: `YLPSyllable.wordBoundary = [text hasSuffix:@" "]`. The last syllable always closes a word. This groups "Hel-" + "lo " as one word and "world" as another.

### 5.2 Color Palette
All colors are white at varying alpha — matching TIDAL's native active/dimmed line look. No custom tinting. This ensures the syllable-synced text looks like it belongs in TIDAL's UI.

### 5.3 No Settings UI
Unlike the userscript, there's no settings panel for word-by-word toggle. When syllable data is available, it's used. When it isn't (LRCLIB, plain KPoe), we fall back to standard line rendering. This keeps the tweak minimal.

### 5.4 Associated Objects Over Ivyar Patching
We store syllable metadata as ObjC associated objects on the scene (`objc_setAssociatedObject`) rather than adding new ivars. This is safer across TIDAL updates — if the associated object key collides, the renderer simply doesn't activate.

### 5.5 Runtime Offset Resolution
The Swift bridge resolves `lyricsSubtitleArray` offset at runtime via `class_getInstanceVariable`. It falls back to the hardcoded 7555 offset. This survives minor layout shifts across TIDAL builds.

---

## 6. What You Get

### When syllable data IS available (KPoe with musixmatch-word, Radiant with type:"Word"):
- ✅ Line-level sync (native, untouched)
- ✅ Word-by-word highlighting on each visible line
- ✅ Syllable boundary transitions (active/pre-active/finished/upcoming)
- ✅ Heavier font weight on the active syllable
- ✅ Native layout, scroll, haptics, blur-inactive, RTL — all preserved

### When syllable data is NOT available (LRCLIB, plain KPoe):
- ✅ Standard line-by-line sync (v10.0 behavior)
- ✅ Native layout, scroll, haptics — all preserved
- ✅ No degradation in appearance

---

## 7. Build & Install

```bash
# Requires Theos (macOS or Dockerized) with iOS 15+ SDK
cd YouLyPlus_SyllableSync
make package          # Builds .deb
make package install  # Builds + installs to SSH-connected device
```

The tweak injects only into `com.aspiro.TIDAL` and requires no additional dependencies beyond `mobilesubstrate`.

---

## 8. Verified Against

- **TIDAL v2.148.2 (build 7555)** — `Payload/TIDAL.app/TIDAL`, 38 MB, Mach-O arm64, `LC_ENCRYPTION_INFO_64.cryptid = 0` (fully decrypted)
- All ivar offsets verified: `lyricsSubtitleArray @ +0x130`, `lyricsMode @ +0x122`, `isRightToLeft @ +0x121`, `collectionView @ +0xd8`, `focusedPosition @ +0x128`, `lyricsButton @ +0x270`
- All class names verified: `_TtC4WiMP11LyricsScene`, `_TtC4WiMP11PlayerScene`, `_TtC4WiMP16PlayQueueManager`, `_TtC4WiMP22NowPlayingPremiumScene`, `_TtC4WiMP24LyricsCollectionViewCell`
- Sweeper methods verified: `lyricsDidChange:`, `viewWillAppear:`, `timeElapsedDidChangeWithScrolledToInitialPosition:`, `cellForItemAtIndexPath:`, `viewDidLayoutSubviews`, `mediaItemWillPlayNotification`, `didTapLyricsButton:`, `playWithItems:source:options:`, `playCurrentItemWithInteraction:`, `playNextItemWithInteraction:`, `playPreviousItemWithInteraction:`