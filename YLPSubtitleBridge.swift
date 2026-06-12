// YLPSubtitleBridge.swift
//
// The single piece that MUST be Swift: TIDAL's lyric line model
//   struct LyricsSubtitle { duration: Double /* seconds */; text: String }
// is a Swift value type that is NOT exposed to the Objective-C runtime, so a
// real `[LyricsSubtitle]` can only be built from Swift.
//
// `YLPSubtitle` is declared with the identical stored-property layout
// (8-byte Double, then 16-byte Swift String). Under Swift 5's stable ABI
// (iOS 15+, which this binary targets) `[YLPSubtitle]` is bit-compatible with
// `[LyricsSubtitle]`: the native collection-view code reads `arr[i].duration`
// and `arr[i].text` and gets exactly our values.
//
// NEW in v10.1 (syllable sync):
//   ylp_store_syllable_data() stores per-line syllable metadata on the scene
//   via an associated object bridge. The YLPSyllableRenderer (ObjC) reads
//   this back to drive per-word highlighting on the native cells.
//
// We export plain C entry points via `@_cdecl` (instead of @objc class methods).
// `Tweak.xm` calls these as C functions — declared in YLPBridge.h.

import Foundation
import ObjectiveC
import UIKit

// Layout-identical mirror of TIDAL's LyricsSubtitle.
struct YLPSubtitle {
    var duration: Double   // line start time, in SECONDS (native field is literally named `duration`)
    var text: String
}

// ============================================================================
// Ivar offsets — resolved once from the runtime (fallbacks = verified 7555)
// ============================================================================
private var offSubtitleArray: Int  = 0x130
private var offLyricsMode: Int     = 0x122
private var offIsRTL: Int          = 0x121
private var offCollectionView: Int = 0xd8
private var offFocusedPosition: Int = 0x128
private var offsetsResolved = false

private func ivarOffset(_ cls: AnyClass, _ name: String, _ fallback: Int) -> Int {
    if let iv = class_getInstanceVariable(cls, name) {
        return ivar_getOffset(iv)
    }
    return fallback
}

private func resolveOffsets() {
    if offsetsResolved { return }
    offsetsResolved = true
    guard let cls = NSClassFromString("_TtC4WiMP11LyricsScene") else { return }
    offSubtitleArray   = ivarOffset(cls, "lyricsSubtitleArray", 0x130)
    offLyricsMode      = ivarOffset(cls, "lyricsMode",          0x122)
    offIsRTL           = ivarOffset(cls, "isRightToLeft",       0x121)
    offCollectionView  = ivarOffset(cls, "collectionView",      0xd8)
    offFocusedPosition = ivarOffset(cls, "focusedPosition",     0x128)
}

// ============================================================================
// ylp_apply_lyrics — write [LyricsSubtitle] to the scene (line-by-line)
// ============================================================================
@_cdecl("ylp_apply_lyrics")
public func ylp_apply_lyrics(_ scenePtr: UnsafeMutableRawPointer,
                             _ times: UnsafePointer<Double>,
                             _ texts: UnsafePointer<UnsafePointer<CChar>?>,
                             _ count: Int32,
                             _ timeSynced: Int32,
                             _ rtl: Int32) -> Int32 {
    resolveOffsets()
    let n = Int(count)
    guard n > 0 else { return 0 }

    // 1) Build the bit-compatible array.
    var arr = [YLPSubtitle]()
    arr.reserveCapacity(n)
    for i in 0..<n {
        let t = (texts[i] != nil) ? String(cString: texts[i]!) : ""
        arr.append(YLPSubtitle(duration: times[i], text: t))
    }

    let b = scenePtr

    // 2) Assign into the ivar slot with correct ARC ownership.
    let raw = b.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    if word == 0 {
        slot.initialize(to: arr)              // uninitialized ivar: retain new only
    } else {
        slot.pointee = arr                    // valid old array: release-old + retain-new
    }

    // 3) lyricsMode: 0 = timeSynced, 1 = manual  (1-byte enum)
    b.advanced(by: offLyricsMode).storeBytes(of: (timeSynced != 0) ? 0 : 1, as: UInt8.self)
    // 4) isRightToLeft (1-byte bool)
    b.advanced(by: offIsRTL).storeBytes(of: (rtl != 0) ? 1 : 0, as: UInt8.self)
    // 5) Reset focusedPosition to 0 (start of new lyrics)
    b.advanced(by: offFocusedPosition).storeBytes(of: 0, as: Int.self)

    // 6) reloadData on the collection view if it exists.
    let cvWord = b.advanced(by: offCollectionView).load(as: UInt.self)
    if cvWord != 0, let cvPtr = UnsafeRawPointer(bitPattern: cvWord) {
        let cv = Unmanaged<AnyObject>.fromOpaque(cvPtr).takeUnretainedValue()
        if let collectionView = cv as? UICollectionView {
            if Thread.isMainThread {
                collectionView.reloadData()
            } else {
                DispatchQueue.main.async { collectionView.reloadData() }
            }
        }
    }
    return Int32(n)
}

/// Best-effort count of the scene's current lyricsSubtitleArray.
@_cdecl("ylp_native_line_count")
public func ylp_native_line_count(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    let raw = scenePtr.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    if word == 0 { return 0 }
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    return Int32(slot.pointee.count)
}

// ============================================================================
// ylp_store_syllable_data — store per-line syllable metadata (NEW v10.1)
// ============================================================================
// We use Objective-C associated objects through a Swift wrapper class.
// Each line's syllables are packed as [NSDictionary] with keys:
//   "text", "startTime", "duration", "endTime", "isBackground", "wordBoundary"
// The YLPSyllableRenderer reads this back to build NSAttributedStrings.

/// Reads the focusedPosition ivar from the scene (used by the renderer).
@_cdecl("ylp_read_focused_position")
public func ylp_read_focused_position(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    return Int32(scenePtr.advanced(by: offFocusedPosition).load(as: Int.self))
}

/// Pack an array of YLPSyllable-like data for storage.
private struct PackedSyllable {
    var text: String
    var startTime: Double
    var duration: Double
    var endTime: Double
    var isBackground: Bool
    var wordBoundary: Bool
}

/// Store syllable arrays on the scene. Called from ObjC via the bridge.
/// `syllableArrays` is an NSArray where each element is either an NSArray
/// of NSDictionary (syllable data) or NSNull (no syllables for that line).
/// We store it as an associated object on the scene so the ObjC renderer can
/// read it back.
@_cdecl("ylp_store_syllable_data")
public func ylp_store_syllable_data(_ scenePtr: UnsafeMutableRawPointer,
                                    _ syllableArrays: UnsafeMutableRawPointer) {
    resolveOffsets()
    // The scene is passed as an opaque pointer; bridge to AnyObject
    let scene = Unmanaged<AnyObject>.fromOpaque(scenePtr).takeUnretainedValue()
    let data = Unmanaged<NSArray>.fromOpaque(syllableArrays).takeUnretainedValue()

    // Store as associated object — the YLPSyllableRenderer reads this back
    // with objc_getAssociatedObject(scene, "ylp_syllableData")
    let key = UnsafeRawPointer(bitPattern: "ylp_syllableData".hashValue)!
    objc_setAssociatedObject(scene, key, data, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

    // Also notify the YLPSyllableRenderer if one is attached
    let rendererKey = UnsafeRawPointer(bitPattern: "ylp_renderer".hashValue)!
    if let renderer = objc_getAssociatedObject(scene, rendererKey) as? NSObject {
        // Call setSyllableData: on the renderer
        let sel = NSSelectorFromString("setSyllableData:")
        if renderer.responds(to: sel) {
            renderer.perform(sel, with: data)
        }
    } else {
        // Renderer not yet attached; the Tweak.xm will attach it and call setSyllableData:
        // when it processes the data. We store the data on the scene as a fallback.
        let dataKey = UnsafeRawPointer(bitPattern: "ylp_syllableData".hashValue)!
        objc_setAssociatedObject(scene, dataKey, data, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    let count = data.count
    var hasAny = false
    for item in data {
        if let arr = item as? NSArray, arr.count > 0 { hasAny = true; break }
    }
    NSLog("[YouLy+] Stored syllable data for %lu lines on scene %@ (hasSyllables: %@)",
          UInt(count), scene, hasAny ? "YES" : "NO")
}

/// Get the focusedPosition from the scene (for the renderer).
@_cdecl("ylp_scene_focused_position")
public func ylp_scene_focused_position(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    return Int32(scenePtr.advanced(by: offFocusedPosition).load(as: Int.self))
}
