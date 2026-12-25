import Foundation
import TaipoCore
import TaipoIME
import Testing

private func res(_ ch: Character, geometric: Character? = nil) -> TouchResolution {
    let geo = geometric ?? ch
    return TouchResolution(key: ch, geometricKey: geo, wasAdapted: ch != geo)
}

private func committedChars(from result: RolloverStepResult) -> [Character] {
    result.events.compactMap { event in
        if case let .commitChar(r) = event { return r.key }
        return nil
    }
}

@Test("MultiTouchRolloverTracker: rapid two-thumb rollover (t down -> e down -> t up -> e up) emits [t, e] with zero drops")
func rapidTwoThumbRolloverExactOrder() {
    var tracker = MultiTouchRolloverTracker()
    var emitted: [Character] = []

    let s1 = tracker.touchBegan(id: 1, kind: .char(res("t")))
    emitted += committedChars(from: s1)
    #expect(s1.events.isEmpty)
    #expect(s1.highlightedChar?.key == "t")

    // Finger 2 lands on 'e' BEFORE Finger 1 lifts off 't' -> immediately commits 't'
    let s2 = tracker.touchBegan(id: 2, kind: .char(res("e")))
    emitted += committedChars(from: s2)
    #expect(committedChars(from: s2) == ["t"])
    #expect(s2.highlightedChar?.key == "e")

    // Finger 1 lifts -> already committed, clean no-op; 'e' stays highlighted
    let s3 = tracker.touchEnded(id: 1, resolution: res("t"))
    emitted += committedChars(from: s3)
    #expect(s3.events.isEmpty)
    #expect(s3.highlightedChar?.key == "e")

    // Finger 2 lifts -> commits 'e' and clears highlight
    let s4 = tracker.touchEnded(id: 2, resolution: res("e"))
    emitted += committedChars(from: s4)
    #expect(committedChars(from: s4) == ["e"])
    #expect(s4.highlightedChar == nil)
    #expect(tracker.activeTouchCount == 0)

    #expect(emitted == ["t", "e"])
}

@Test("MultiTouchRolloverTracker: reverse lift order (t down -> e down -> e up -> t up) still emits [t, e] once")
func reverseLiftOrderEmitsOnceInExactOrder() {
    var tracker = MultiTouchRolloverTracker()
    var emitted: [Character] = []

    emitted += committedChars(from: tracker.touchBegan(id: 1, kind: .char(res("t"))))
    emitted += committedChars(from: tracker.touchBegan(id: 2, kind: .char(res("e"))))
    let end2 = tracker.touchEnded(id: 2, resolution: res("e"))
    emitted += committedChars(from: end2)
    #expect(end2.highlightedChar == nil)

    // Finger 1 wiggles and lifts late -> completely ignored
    let move1 = tracker.touchMoved(id: 1, resolution: res("y"))
    #expect(move1.events.isEmpty)
    #expect(move1.highlightedChar == nil)

    let end1 = tracker.touchEnded(id: 1, resolution: res("y"))
    emitted += committedChars(from: end1)
    #expect(end1.events.isEmpty)
    #expect(tracker.activeTouchCount == 0)

    #expect(emitted == ["t", "e"])
}

@Test("MultiTouchRolloverTracker: three-key fast chain (t -> e -> s) commits [t, e, s] with zero double-fires")
func threeKeyFastChainZeroDoubleFires() {
    var tracker = MultiTouchRolloverTracker()
    var emitted: [Character] = []

    let b1 = tracker.touchBegan(id: 10, kind: .char(res("t")))
    emitted += committedChars(from: b1)
    #expect(b1.highlightedChar?.key == "t")

    let b2 = tracker.touchBegan(id: 20, kind: .char(res("e")))
    emitted += committedChars(from: b2)
    #expect(committedChars(from: b2) == ["t"])
    #expect(b2.highlightedChar?.key == "e")

    let b3 = tracker.touchBegan(id: 30, kind: .char(res("s")))
    emitted += committedChars(from: b3)
    #expect(committedChars(from: b3) == ["e"])
    #expect(b3.highlightedChar?.key == "s")

    let e1 = tracker.touchEnded(id: 10, resolution: res("t"))
    let e2 = tracker.touchEnded(id: 20, resolution: res("e"))
    let e3 = tracker.touchEnded(id: 30, resolution: res("s"))
    emitted += committedChars(from: e1)
    emitted += committedChars(from: e2)
    emitted += committedChars(from: e3)

    #expect(e1.events.isEmpty)
    #expect(e2.events.isEmpty)
    #expect(committedChars(from: e3) == ["s"])
    #expect(e3.highlightedChar == nil)
    #expect(tracker.activeTouchCount == 0)
    #expect(emitted == ["t", "e", "s"])
}

@Test("MultiTouchRolloverTracker: slide-to-correct before lift commits final key [r]")
func slideToCorrectBeforeLift() {
    var tracker = MultiTouchRolloverTracker()

    let b = tracker.touchBegan(id: 1, kind: .char(res("e")))
    #expect(b.highlightedChar?.key == "e")

    let m = tracker.touchMoved(id: 1, resolution: res("r"))
    #expect(m.events.isEmpty)
    #expect(m.highlightedChar?.key == "r")

    let e = tracker.touchEnded(id: 1, resolution: res("r"))
    #expect(committedChars(from: e) == ["r"])
    #expect(e.highlightedChar == nil)
}

@Test("MultiTouchRolloverTracker: touchEnded with nil resolution falls back to lastResolution")
func touchEndedNilFallsBackToLastResolution() {
    var tracker = MultiTouchRolloverTracker()

    _ = tracker.touchBegan(id: 7, kind: .char(res("m")))
    let offBounds = tracker.touchMoved(id: 7, resolution: nil)
    #expect(offBounds.highlightedChar == nil)

    let ended = tracker.touchEnded(id: 7, resolution: nil)
    #expect(committedChars(from: ended) == ["m"])
    #expect(tracker.activeTouchCount == 0)
}

@Test("MultiTouchRolloverTracker: touchCancelled does NOT commit and cancels backspace repeat")
func touchCancelledDoesNotCommit() {
    var tracker = MultiTouchRolloverTracker()

    _ = tracker.touchBegan(id: 1, kind: .char(res("q")))
    let cancelChar = tracker.touchCancelled(id: 1)
    #expect(cancelChar.events.isEmpty)
    #expect(cancelChar.highlightedChar == nil)
    #expect(tracker.activeTouchCount == 0)

    let bsBegan = tracker.touchBegan(id: 2, kind: .backspace)
    #expect(bsBegan.events == [.backspaceDelete, .startBackspaceRepeat])
    #expect(bsBegan.isBackspacePressed)

    let bsCancel = tracker.touchCancelled(id: 2)
    #expect(bsCancel.events == [.stopBackspaceRepeat])
    #expect(!bsCancel.isBackspacePressed)
    #expect(tracker.activeTouchCount == 0)
}

@Test("MultiTouchRolloverTracker: backspace simultaneous with char touch does NOT corrupt char rollover")
func backspaceSimultaneousWithCharDoesNotCorruptRollover() {
    var tracker = MultiTouchRolloverTracker()
    var emitted: [Character] = []

    // Finger 1 down on 't'
    let charBegan = tracker.touchBegan(id: 1, kind: .char(res("t")))
    #expect(charBegan.highlightedChar?.key == "t")

    // Finger 2 hits backspace while Finger 1 is still down -> fires delete + repeat, leaves 't' intact
    let bsBegan = tracker.touchBegan(id: 2, kind: .backspace)
    #expect(bsBegan.events == [.backspaceDelete, .startBackspaceRepeat])
    #expect(bsBegan.isBackspacePressed)
    #expect(bsBegan.highlightedChar?.key == "t")

    // Finger 3 rolls onto 'e' while backspace is still held -> commits 't', highlights 'e', backspace stays pressed
    let char2Began = tracker.touchBegan(id: 3, kind: .char(res("e")))
    emitted += committedChars(from: char2Began)
    #expect(committedChars(from: char2Began) == ["t"])
    #expect(char2Began.highlightedChar?.key == "e")
    #expect(char2Began.isBackspacePressed)

    // Backspace lifts -> stops repeat, leaves 'e' highlighted
    let bsEnded = tracker.touchEnded(id: 2)
    #expect(bsEnded.events == [.stopBackspaceRepeat])
    #expect(!bsEnded.isBackspacePressed)
    #expect(bsEnded.highlightedChar?.key == "e")

    // Finger 1 lifts (already committed) and Finger 3 lifts -> commits 'e'
    emitted += committedChars(from: tracker.touchEnded(id: 1, resolution: res("t")))
    emitted += committedChars(from: tracker.touchEnded(id: 3, resolution: res("e")))
    #expect(emitted == ["t", "e"])
    #expect(tracker.activeTouchCount == 0)
}

@Test("MultiTouchRolloverTracker: Shift simultaneous with char touch and Row 5 pending flush preserve exact order")
func shiftAndRow5FlushPreserveOrder() {
    var tracker = MultiTouchRolloverTracker()
    var emitted: [Character] = []

    let shiftDown = tracker.touchBegan(id: 100, kind: .shift)
    #expect(shiftDown.events == [.triggerShift])
    #expect(shiftDown.isShiftPressed)

    let charDown = tracker.touchBegan(id: 101, kind: .char(res("t")))
    #expect(charDown.events.isEmpty)
    #expect(charDown.highlightedChar?.key == "t")
    #expect(charDown.isShiftPressed)

    // Row 5 Spacebar flushes pending char touches before finger lifts
    let flushed = tracker.commitPendingCharTouches()
    emitted += committedChars(from: flushed)
    #expect(committedChars(from: flushed) == ["t"])
    #expect(flushed.highlightedChar == nil)
    #expect(flushed.isShiftPressed)

    // Subsequent lifts emit nothing extra
    let charUp = tracker.touchEnded(id: 101, resolution: res("t"))
    let shiftUp = tracker.touchEnded(id: 100)
    #expect(charUp.events.isEmpty)
    #expect(shiftUp.events.isEmpty)
    #expect(!shiftUp.isShiftPressed)
    #expect(emitted == ["t"])
}

@Test("GboardEnglishGeometry: 1:1 Gboard iOS 26-key giant-keycap QWERTY keeps ΔY = 0 total height with Zhuyin and ⇧/⌫ on the Z..M row")
func englishGiantKeycapGeometryAndEnglishOnlyRescue() throws {
    let keys = GboardEnglishGeometry.makeKeys(keyboardWidth: 402.0)
    #expect(keys.count == 26)
    #expect(Set(keys.map(\.char)) == Set("abcdefghijklmnopqrstuvwxyz"))
    #expect(GboardEnglishGeometry.keyHeight == 46.25)
    #expect(GboardEnglishGeometry.rowSpacing == 11.0)
    #expect(GboardEnglishGeometry.keySpacing == 6.0)
    #expect(GboardEnglishGeometry.modifierGap == 16.0)
    #expect(GboardEnglishGeometry.horizontalPadding == GboardZhuyinGeometry.horizontalPadding)
    #expect(abs(GboardEnglishGeometry.threeRowGridHeight - 160.75) < 1e-9)

    // 3 letter rows + utility row == 5 Zhuyin rows (218 pt): switching 注 <-> EN never jumps.
    let zhFiveRowHeight = 5.0 * GboardZhuyinGeometry.keyHeight + 4.0 * GboardZhuyinGeometry.rowSpacing
    #expect(abs(GboardEnglishGeometry.fourRowBoardHeight - zhFiveRowHeight) < 1e-9)
    #expect(abs(GboardEnglishGeometry.fourRowBoardHeight - 218.0) < 1e-9)

    // Row Y origins and leading insets: Q..P at 0, A..L at 0.5 × pitch, Z..M at 1.5 × pitch.
    let pitch = GboardEnglishGeometry.columnPitch(forKeyboardWidth: 402.0)
    let rowPitch = GboardEnglishGeometry.keyHeight + GboardEnglishGeometry.rowSpacing
    for (ch, x, y) in [(Character("q"), 0.0, 0.0), (Character("a"), 0.5 * pitch, rowPitch), (Character("z"), 1.5 * pitch, 2 * rowPitch)] {
        let frame = try #require(keys.first(where: { $0.char == ch })?.frame)
        #expect(abs(frame.minX - x) < 1e-9)
        #expect(abs(frame.minY - y) < 1e-9)
        #expect(abs(frame.height - 46.25) < 1e-9)
    }

    // Shift sits one modifierGap left of Z; M sits one modifierGap left of Backspace, all on the Z..M row.
    for width in [320.0, 375.0, 390.0, 402.0, 420.0, 430.0] {
        let wKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: width)
        let shift = GboardEnglishGeometry.shiftFrame(forKeyboardWidth: width)
        let backspace = GboardEnglishGeometry.backspaceFrame(forKeyboardWidth: width)
        let zFrame = try #require(wKeys.first(where: { $0.char == "z" })?.frame)
        let mFrame = try #require(wKeys.first(where: { $0.char == "m" })?.frame)
        let pFrame = try #require(wKeys.first(where: { $0.char == "p" })?.frame)
        let usable = GboardEnglishGeometry.usableWidth(forKeyboardWidth: width)
        let unitW = GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: width)
        let modW = GboardEnglishGeometry.modifierWidth(forKeyboardWidth: width)
        #expect(abs((shift.maxX + GboardEnglishGeometry.modifierGap) - zFrame.minX) < 0.001)
        #expect(abs((mFrame.maxX + GboardEnglishGeometry.modifierGap) - backspace.minX) < 0.001)
        #expect(abs(mFrame.minY - backspace.minY) < 0.001 && abs(zFrame.minY - shift.minY) < 0.001)
        #expect(abs(backspace.maxX - usable) < 1e-6 && abs(pFrame.maxX - usable) < 1e-6)
        #expect(modW >= unitW && modW > 0 && unitW > 20, "@\(width)")
    }

    // Measured 420 pt Gboard reference: usable 414, unit 36, pitch 42, ⇧/⌫ 47 pt + 16 pt gap.
    #expect(abs(GboardEnglishGeometry.usableWidth(forKeyboardWidth: 420) - 414) < 1e-9)
    #expect(abs(GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: 420) - 36) < 1e-9)
    #expect(abs(GboardEnglishGeometry.columnPitch(forKeyboardWidth: 420) - 42) < 1e-9)
    #expect(abs(GboardEnglishGeometry.modifierWidth(forKeyboardWidth: 420) - 47) < 1e-9)

    // English-only border rescue works on letters and never in Secure Input
    let resolver = try InvisibleTouchResolver(lexicon: Lexicon.bundled())
    let iFrame = try #require(keys.first(where: { $0.char == "i" })?.frame)
    let slipTowardO = iFrame.midX + 0.42 * iFrame.width

    let rescued = try #require(resolver.resolve(
        x: slipTowardO,
        y: iFrame.midY,
        keys: keys,
        rawBuffer: "depl",
        isSecureInput: false,
        mode: .englishOnly
    ))
    #expect(rescued.key == "o")
    #expect(rescued.wasAdapted)

    let secure = try #require(resolver.resolve(
        x: slipTowardO,
        y: iFrame.midY,
        keys: keys,
        rawBuffer: "depl",
        isSecureInput: true,
        mode: .englishOnly
    ))
    #expect(secure.key == "i")
    #expect(!secure.wasAdapted)
}

@MainActor
@Test("EK19: a touch keeps the field of its first key, however it goes on and whoever commits it")
func aTouchKeepsItsOrigin() {
    func pressed(_ ch: Character, _ name: String) -> TouchResolution {
        // No owner: only the recording tells the two apart here.
        var origin = DraftFocusGate(owner: NoOwner()) { _, _ in }.touchOrigin()
        origin.recording = name
        var resolution = res(ch)
        resolution.origin = origin
        return resolution
    }
    func committed(_ result: RolloverStepResult) -> [String?] {
        result.events.compactMap { if case let .commitChar(r) = $0 { "\(r.key) \(r.origin?.recording ?? "-")" } else { nil } }
    }
    var tracker = MultiTouchRolloverTracker()
    tracker.touchBegan(id: 1, kind: .char(pressed("a", "first")))
    tracker.touchMoved(id: 1, resolution: res("s"))
    #expect(committed(tracker.touchEnded(id: 1, resolution: pressed("d", "late"))) == ["d first"])
    tracker.touchBegan(id: 2, kind: .char(pressed("a", "first")))
    tracker.touchMoved(id: 2, resolution: pressed("s", "late"))
    #expect(committed(tracker.commitPendingCharTouches()) == ["s first"])
    tracker.touchBegan(id: 3, kind: .char(res("a")))
    #expect(committed(tracker.touchEnded(id: 3, resolution: pressed("s", "late"))) == ["s -"])
}

@MainActor
private final class NoOwner: DraftFocusOwner {
    var hostDocument: UUID? { nil }
    var hostField: HostFieldSnapshot { fatalError("not asked") }
    var isFieldSecure: Bool { false }
    var isDraftOpen: Bool { false }
    var shownDrafts: [String] { [] }
    var railEpoch = 0
    func dropDraft() {}
    func fieldBecameSecure() {}
    func fieldBecameOrdinary() {}
    func resumeDraft(rewrite: Bool) {}
}
