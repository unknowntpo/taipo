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

@Test("GboardEnglishGeometry: 5-row Number-Row QWERTY matches Zhuyin Y coordinates (ΔY=0), keeps M next to Backspace, and protects digits")
func englishNumberRowGeometryAndEnglishOnlyRescue() throws {
    let keys = GboardEnglishGeometry.makeKeys(keyboardWidth: 402.0)
    #expect(keys.count == 36)
    #expect(Set(keys.map(\.char)).count == 36)

    // Exact ΔY = 0 vertical parity across all 4 character rows with Zhuyin
    let zhKeys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402.0)
    for ch in [Character("1"), Character("q"), Character("a"), Character("z")] {
        let enFrame = try #require(keys.first(where: { $0.char == ch })?.frame)
        let zhFrame = try #require(zhKeys.first(where: { $0.char == ch })?.frame)
        #expect(abs(enFrame.minY - zhFrame.minY) < 0.001)
        #expect(abs(enFrame.height - zhFrame.height) < 0.001)
    }

    let shift = GboardEnglishGeometry.shiftFrame(forKeyboardWidth: 402.0)
    let backspace = GboardEnglishGeometry.backspaceFrame(forKeyboardWidth: 402.0)
    let zhBackspace = GboardZhuyinGeometry.backspaceFrame(forKeyboardWidth: 402.0)
    let zFrame = try #require(keys.first(where: { $0.char == "z" })?.frame)
    let mFrame = try #require(keys.first(where: { $0.char == "m" })?.frame)

    // Shift sits directly left of Z; M sits directly left of Backspace; Backspace Y matches Zhuyin ⌫
    #expect(abs((shift.maxX + GboardEnglishGeometry.modifierGap) - zFrame.minX) < 0.001)
    #expect(abs((mFrame.maxX + GboardEnglishGeometry.modifierGap) - backspace.minX) < 0.001)
    #expect(abs(mFrame.minY - backspace.minY) < 0.001)
    #expect(abs(backspace.minY - zhBackspace.minY) < 0.001)

    // English-only border rescue works on letters and never hijacks Number Row digits or Secure Input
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

    let fiveFrame = try #require(keys.first(where: { $0.char == "5" })?.frame)
    let digitEdge = try #require(resolver.resolve(
        x: fiveFrame.midX,
        y: fiveFrame.maxY - 1.0,
        keys: keys,
        rawBuffer: "tes",
        isSecureInput: false,
        mode: .englishOnly
    ))
    #expect(digitEdge.key == "5")
    #expect(!digitEdge.wasAdapted)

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
