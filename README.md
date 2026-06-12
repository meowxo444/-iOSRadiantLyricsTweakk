# YouLy+ v10.1 — Word-by-Word Syllable Sync for TIDAL iOS

## What This Is

A jailbreak/sideload tweak (`.dylib`, Theos) that ports the **YouLy+ TIDAL userscript v4.3.0-tidal3**'s word-by-word and syllable-level sync into TIDAL's **native iOS layout** — no custom UI, no tinting, no new views.

**Target:** TIDAL iOS v2.148.2 (build 7555), `com.aspiro.TIDAL`, arm64, iOS 15+

---

## What Makes This Special

The v10.0 tweak (in `iOSRadiantLyricsTweak/`) only does **line-by-line** sync. That's because the native TIDAL `LyricsSubtitle` model is purely line-based:

```swift
struct LyricsSubtitle {
    var duration: Double  // seconds
    var text: String
}
```

v10.1 extends this with a **second channel**: syllable metadata stored as ObjC associated objects on the `LyricsScene`, rendered by a `YLPSyllableRenderer` that post-processes the native `LyricsCollectionViewCell`'s `UILabel` with per-syllable `NSAttributedString` styling.

### The Result

| Feature | v10.0 (baseline) | v10.1 (this) |
|---|---|---|
| Line sync | ✅ | ✅ |
| Native layout | ✅ | ✅ |
| Word-by-word highlight | ❌ | ✅ |
| Syllable state transitions | ❌ | ✅ |
| Active syllable emphasis | ❌ | ✅ |
| Smooth degrade (no syllable data) | ✅ | ✅ |

---

## Architecture

```
┌──────────────────────────────────────────────────┐
│  KPoe / Radiant / LRCLIB  (API waterfall)        │
└──────────────────────┬───────────────────────────┘
                       │
┌──────────────────────▼───────────────────────────┐
│  YLPFetcher.m  —  Parses syllabus[] from JSON    │
│  • KPoe: /v2/lyrics/get (4 mirrors, source order)│
│  • Radiant: api.atomix.one + kineticsand.net     │
│  • LRCLIB: LRC parser + scored search            │
│  • ms → seconds, featuring-strip retry, abort    │
└──────────────────────┬───────────────────────────┘
                       │
┌──────────────────────▼───────────────────────────┐
│  YLPController.m  —  Track detection, cache,     │
│  debounce, fetch orchestration                   │
└──────┬──────────────────────┬────────────────────┘
       │                      │
       ▼                      ▼
┌───────────────┐    ┌─────────────────────────────┐
│ Swift Bridge  │    │  YLPSyllableRenderer         │
│ (line data)   │    │  (word-by-word engine)       │
│               │    │                              │
│ [LyricsSub-   │    │  • NSAttributedString with   │
│  title] @     │    │    per-syllable opacities    │
│  +0x130       │    │  • 4-state machine:          │
│               │    │    finished/active/preActive/ │
│               │    │    upcoming                  │
│               │    │  • Time-driven via native     │
│               │    │    timeElapsed timer          │
└───────┬───────┘    └──────────────┬──────────────┘
        │                           │
        ▼                           ▼
┌──────────────────────────────────────────────────┐
│  TIDAL's native LyricsScene                      │
│  • CollectionView, scroll, haptics, blur, RTL    │
│    — all untouched, all native                   │
│  • Cells: native UILabel → attributedText        │
│    styled per-syllable by the renderer           │
└──────────────────────────────────────────────────┘
```

---

## Four-State Syllable Machine

For the currently focused line, each syllable:

| State | Condition | Opacity | Font Weight |
|---|---|---|---|
| `Finished` | `time >= syllable.endTime` | 1.0 | Regular |
| `Active` | `syllable.start <= time < syllable.end` | 1.0 | **Heavy** |
| `PreActive` | `time >= syllable.start - 150ms` | 0.55 | Regular |
| `Upcoming` | `time < syllable.start - 150ms` | 0.35 | Regular |

This mirrors the userscript's visual hierarchy:
- `--lyplus-text-primary` (active) → full white
- `--lyplus-text-secondary` (upcoming) → dimmed white

---

## Files

| File | Lines | What It Does |
|---|---|---|
| `YLPModel.h` | 90 | YLPSyllable, extended YLPLine with syllable array |
| `YLPModel.m` | 35 | Property implementations |
| `YLPFetcher.h` | 31 | Fetcher interface |
| `YLPFetcher.m` | 662 | Full waterfall: KPoe→Radiant→LRCLIB→catalog. Parses syllabus[] |
| `YLPController.h` | 31 | Controller interface |
| `YLPController.m` | 188 | Track detection, debounce, cache, orchestration |
| `YLPBridge.h` | 39 | C declarations for Swift bridge |
| `YLPSubtitleBridge.swift` | 199 | Builds [LyricsSubtitle], stores syllable metadata |
| `YLPSyllableRenderer.h` | 51 | Renderer interface |
| `YLPSyllableRenderer.m` | 276 | Per-syllable NSAttributedString engine, time updates |
| `Tweak.xm` | 340 | Logos hooks: LyricsScene, PlayerScene, PlayQueueManager |
| `SYLLABLE_SYNC_DESIGN.md` | 77 | Architecture overview |
| `ANALYSIS.md` | 192 | Deep-dive analysis |
| `Makefile` | 24 | Theos build config (mixed ObjC + Swift) |
| `control` | 14 | Package metadata |
| `YouLyPlusTidal.plist` | 13 | Bundle filter: com.aspiro.TIDAL |

**Total: 2,235 lines across 16 files**

---

## Build

```bash
# Requires Theos with iOS 15+ SDK
make package          # → .deb
make package install  # → .deb + install to device
```

---

## How It Was Verified

- **TIDAL binary:** `Payload/TIDAL.app/TIDAL`, 38 MB, arm64, fully decrypted (`cryptid=0`)
- **All hooks verified present:** `lyricsDidChange:`, `timeElapsedDidChangeWithScrolledToInitialPosition:`, `cellForItemAtIndexPath:`, `mediaItemWillPlayNotification`, `didTapLyricsButton:`, `playWithItems:source:options:`, `playCurrentItemWithInteraction:`, `playNextItemWithInteraction:`, `playPreviousItemWithInteraction:`
- **All ivar offsets verified:** `lyricsSubtitleArray @ +0x130`, `lyricsMode @ +0x122`, `isRightToLeft @ +0x121`, `collectionView @ +0xd8`, `focusedPosition @ +0x128`
- **All class names verified:** `_TtC4WiMP11LyricsScene`, `_TtC4WiMP11PlayerScene`, `_TtC4WiMP16PlayQueueManager`, `_TtC4WiMP22NowPlayingPremiumScene`, `_TtC4WiMP24LyricsCollectionViewCell`
- **Userscript fidelity:** Same provider waterfall, same source order, same featuring-strip retry, same abort-on-change, same metadata guards, same 2-confirmation debounce