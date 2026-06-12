# YouLy+ Syllable Sync — Word-by-Word for TIDAL iOS

## Architecture: Fusing the Userscript's Syllable Engine into TIDAL's Native Layout

```
                           ┌──────────────────────────────────────────────┐
  KPoe / Radiant / LRCLIB  │  YLPFetcher (ObjC)                           │
  ─────────────────────────►  • Parses syllabus[] from KPoe/Radiant        │
                           │  • Converts ms→seconds                        │
                            │  • YLPLine.syllables = [YLPSyllable]         │
                           └──────────────┬───────────────────────────────┘
                                          │
                           ┌──────────────▼───────────────────────────────┐
                           │  YLPController (ObjC)                        │
                           │  • Caches YLPResult (lines + syllables)      │
                           │  • Posts kYLPLyricsReadyNotification         │
                           └──────────────┬───────────────────────────────┘
                                          │
              ┌───────────────────────────▼──────────────────────────────────┐
              │  YLPSubtitleBridge.swift (Swift)                             │
              │  • ylp_apply_lyrics(): writes [LyricsSubtitle] for native    │
              │    line-by-line rendering (backward compatible)              │
              │  • ylp_store_syllable_data(): stores syllable metadata       │
              │    as an associated object on the LyricsScene               │
              └──────────────┬──────────────────────────────────────────────┘
                             │
       ┌─────────────────────▼──────────────────────────────────────┐
       │  YLPSyllableRenderer (ObjC)                                │
       │  • Attached to LyricsScene via associated object           │
       │  • Owns CADisplayLink for smooth per-frame updates          │
       │  • Hooks cellForItemAtIndexPath: to build attributedText    │
       │  • Hooks timeElapsedDidChange… to drive syllable state      │
       │                                                             │
       │  Syllable states:                                           │
       │    .finished   → full white (matching native active color)  │
       │    .active     → white with subtle glow                     │
       │    .preActive  → transitioning from dim→white               │
       │    .upcoming   → dimmed (matches native blur-inactive)      │
       └─────────────────────────────────────────────────────────────┘
```

## Key Design Decisions

### 1. WORDS, not characters
The userscript groups syllables into `<span class="lyrics-word">` blocks. We do the same:
syllables that end with a space finish a word. A word gets a single `lyrics-word` span
so the visual grouping matches the userscript's behavior.

### 2. No sub-frame wipe animation
The native `timeElapsedTimer` fires at ~4 Hz. We could drive a CADisplayLink at 60 Hz,
but updating `NSAttributedString` on every frame is heavy. Instead we use a hybrid:
- The **active syllable** gets a bright white color immediately (no sub-syllable wipe)
- The **transition** from upcoming→active happens at syllable boundaries
- This looks crisp and native, matching the line-change haptic feel

### 3. Native color palette (NO tinting)
- Finished syllables: `UIColor.white` (alpha 1.0) — the native active-line color
- Active syllable: `UIColor.white` (alpha 1.0) — bright, prominent
- Pre-active syllable: white at alpha 0.55 — subtle anticipation
- Upcoming syllables: white at alpha 0.35 — dimmed, matching native blur
- This reproduces the userscript's `--lyplus-text-primary` vs `--lyplus-text-secondary` split

### 4. Associated objects for syllable metadata
We store an `NSDictionary<NSNumber*, NSArray<YLPSyllable*>*>` on the LyricsScene
keyed by line index. This avoids modifying the Swift struct and keeps the bridge clean.

## File Map

| File | Role |
|---|---|
| `YLPModel.h/m` | YLPSyllable, extended YLPLine with syllables array |
| `YLPFetcher.h/m` | Updated parsers to extract syllabus[] from KPoe/Radiant |
| `YLPBridge.h` | C declarations for syllable bridge functions |
| `YLPSubtitleBridge.swift` | Swift bridge: stores syllable metadata on scene |
| `YLPSyllableRenderer.h/m` | Drives per-syllable attributed string updates |
| `Tweak.xm` | Updated hooks: LyricsScene + PlayerScene |
| `SYLLABLE_SYNC_DESIGN.md` | This document |
