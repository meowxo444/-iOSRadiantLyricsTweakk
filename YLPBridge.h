// YLPBridge.h — C declarations for the Swift @_cdecl bridge (YLPSubtitleBridge.swift).
#ifndef YLP_BRIDGE_H
#define YLP_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Line-by-line (v10.0 baseline) ----

/// Build a real Swift [LyricsSubtitle] from parallel arrays and write it into the
/// scene (an _TtC4WiMP11LyricsScene*). Returns lines written.
int32_t ylp_apply_lyrics(void *scene,
                         const double *times,
                         const char *const *texts,
                         int32_t count,
                         int32_t timeSynced,
                         int32_t rtl);

/// Current native lyricsSubtitleArray count for the scene (0 if empty).
int32_t ylp_native_line_count(void *scene);

// ---- Syllable data (v10.1, word-by-word sync) ----

/// Store per-line syllable metadata on the scene via associated objects.
/// `syllableArrays` is an NSArray* where each element is either an NSArray*
/// of NSDictionary* (syllable data) or NSNull* (no syllables for that line).
/// Each syllable dict has keys: text, startTime, duration, endTime, isBackground, wordBoundary.
void ylp_store_syllable_data(void *scene, void *syllableArrays);

/// Read the focusedPosition ivar from the scene.
int32_t ylp_scene_focused_position(void *scene);

#ifdef __cplusplus
}
#endif

#endif /* YLP_BRIDGE_H */