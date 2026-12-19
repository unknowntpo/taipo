import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 062 TG4, TG5, TG6, SP11 on the real keyboard view and model: the chip strip, the
/// 「分段上字」 switch, and the bundled Key2Text model.
@MainActor
final class IOSSegmentPrefixKeyboardTests: XCTestCase {
    private static let keys = "ji3q/6u.3cj;654jo3"
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let trials = GboardTrialSettings()
    private let settings = IOSKey2TextSettings()
    private var savedTrial: Any?
    private var savedKey2Text = true
    private var writes: [String] = []
    /// The field `show` opens the keyboard in.
    private var hostField: FakeHostField?

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        savedTrial = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        savedKey2Text = settings.key2textEnabled
        settings.key2textEnabled = true
        writes = []
    }

    override func tearDown() async throws {
        if vc != nil {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        KeyboardViewController.resetAttachedControllersForTesting()
        let key = GboardTrialFeature.segmentPrefixCommit.defaultsKey
        if let savedTrial { IOSAppGroup.defaults.set(savedTrial, forKey: key) } else { IOSAppGroup.defaults.removeObject(forKey: key) }
        settings.key2textEnabled = savedKey2Text
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
    }

    private func wait(_ what: String, _ condition: () -> Bool) throws {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(condition(), "timed out: \(what)")
        if !condition() { throw XCTSkip("no \(what)") }
    }

    /// The keyboard with the trial `on`, after the model answered for 我朋友黃志偉.
    private func show(trial on: Bool, width: CGFloat = 402, keys: String = keys, sentence: String = "我朋友黃志偉") throws -> KeyboardModel {
        try XCTSkipUnless(KeyboardModel.key2TextEngine.isModelBundled, "no bundled model")
        trials.setEnabled(.segmentPrefixCommit, on)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
        vc = KeyboardViewController()
        vc.hostProxyForTesting = hostField ?? FakeHostField()
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        model.switchPage(.zhuyin)
        vc.hostWriteObserverForTesting = { [weak self] in self?.writes.append($0) }
        for ch in keys { model.press(ch == " " ? .space : .char(ch)) }
        if keys.isEmpty { return model }
        try wait("model answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        if !sentence.isEmpty { XCTAssertEqual(model.bridge?.session.markedText, sentence) }
        return model
    }

    private func strip() throws -> ChipStripScrollView {
        func find(_ view: UIView) -> ChipStripScrollView? {
            (view as? ChipStripScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(vc.view), "no chip strip")
    }

    private func layout() {
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// Locks the longest prefix word the rail offers.
    private func lockFirst(_ model: KeyboardModel) throws {
        let prefix = try XCTUnwrap(model.segmentPrefixes.first)
        XCTAssertEqual(prefix.text, "我朋友黃")
        model.tapSegmentPrefix(prefix)
    }

    /// TG3: after the model's answer the rail offers what can be locked, with at most 3 homophones; a tap
    /// sends nothing, the rail then offers only the rest, and Backspace takes the lock back.
    func testTG3LockOnTheRealKeyboard() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        let started = CFAbsoluteTimeGetCurrent()
        let count = model.inlineDraft.homophones(of: try XCTUnwrap(model.bridge?.session.firstSegmentCharacter)).count
        print(String(format: "[IOS_062_HOMOPHONES] count=%d ms=%.2f", count, (CFAbsoluteTimeGetCurrent() - started) * 1000))
        XCTAssertEqual(model.segmentPrefixes.prefix(3).map(\.text), ["我朋友黃", "我朋友", "我"])
        let homophones = model.segmentPrefixes.dropFirst(3)
        XCTAssertTrue(homophones.allSatisfy { $0.replacesFirstCharacter && $0.text.count == 1 })
        XCTAssertTrue((1 ... 3).contains(homophones.count), "\(homophones.map(\.text))")
        writes = []
        try lockFirst(model)
        XCTAssertFalse(writes.contains { $0 == "insertText" || $0 == "unmarkText" }, "\(writes)")
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
        XCTAssertEqual(model.candidates.first, "志偉")
        XCTAssertFalse(model.segmentPrefixes.contains { $0.text.hasPrefix("我") }, "only the rest")
        model.press(.backspace)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
        XCTAssertEqual(model.candidates.first, "我朋友黃志偉")
        XCTAssertEqual(model.segmentPrefixes.prefix(3).map(\.text), ["我朋友黃", "我朋友", "我"])
    }

    /// TG4: a finger holds the prefix word 我朋友黃, another finger deletes a key, the first one
    /// lifts: nothing is locked and every key stays. Pressed again on the current list, it works.
    func testTG4HeldPrefixWordOfAnOlderDraftDoesNothing() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        layout()
        let strip = try strip()
        let chip = try XCTUnwrap(strip.chips.first { $0.item.text == "我朋友黃" })
        strip.chipTouchBegan(chip)
        model.press(.backspace)
        layout()
        let buffer = model.bridge?.session.buffer, marked = model.bridge?.session.markedText
        XCTAssertEqual(buffer, String(Self.keys.dropLast()))
        writes = []
        strip.chipTouchEnded(chip, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, buffer, "no key is lost")
        XCTAssertEqual(model.bridge?.session.markedText, marked)
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
        XCTAssertFalse(writes.contains("insertText"), "\(writes)")

        model.press(.char("3"))
        try wait("prefix words again") { !model.segmentPrefixes.isEmpty }
        layout()
        let fresh = try XCTUnwrap(strip.chips.first { $0.item.text == "我朋友黃" })
        strip.chipTouchBegan(fresh)
        strip.chipTouchEnded(fresh, travel: 0)
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 1)
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
    }

    /// TG4: a sentence chip held while a part is locked is ignored: it would repeat the locked part.
    /// The same for a chip held while Backspace takes the lock back.
    func testTG4HeldChipAcrossALockOrUnlockDoesNothing() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        layout()
        let strip = try strip()
        let sentence = try XCTUnwrap(strip.chips.first)
        strip.chipTouchBegan(sentence)
        try lockFirst(model)
        strip.chipTouchEnded(sentence, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys, "nothing was sent")
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 1)
        layout()
        let rest = try XCTUnwrap(strip.chips.first)
        XCTAssertEqual(rest.item.text, "志偉")
        strip.chipTouchBegan(rest)
        model.press(.backspace)
        strip.chipTouchEnded(rest, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys, "nothing was sent")
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
    }

    /// TG7: the forced decode after the lock failed; the sentence held from before would still repeat
    /// the locked part.
    func testTG7HeldSentenceAfterAFailedForcedDecodeSendsNothing() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        layout()
        let strip = try strip()
        let sentence = try XCTUnwrap(strip.chips.first)
        XCTAssertEqual(sentence.item.text, "我朋友黃志偉")
        strip.chipTouchBegan(sentence)
        try lockFirst(model)
        model.applyForcedDecode(nil, for: try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest))
        XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
        layout()
        writes = []
        strip.chipTouchEnded(sentence, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
        XCTAssertFalse(writes.contains("insertText"), "\(writes)")

        layout()
        let fresh = try XCTUnwrap(strip.chips.first { $0.item.text == "志偉" })
        strip.chipTouchBegan(fresh)
        strip.chipTouchEnded(fresh, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, "", "a tap on the current list sends the sentence")
    }

    /// TG7: whatever sent the text (Enter, punctuation, a candidate),
    /// a sentence or an ordinary candidate held since before is not sent into the next draft, trial on or off.
    func testTG7HeldCandidateAfterAnySendIsIgnored() throws {
        _ = try requireBundledKey2TextV4()
        let paths: [(String, (KeyboardModel) -> Void)] = [
            ("Enter", { $0.press(.enter) }),
            ("punctuation", { $0.press(.punctuation("，")) }),
            ("candidate", { $0.tapCandidate(snapshotIndex: 0, text: $0.candidates[0]) }),
        ]
        for (path, send) in paths {
            for (trial, index) in [(true, 0), (true, 1), (false, 0), (false, 1)] {
                let name = "\(path), trial \(trial)"
                let model = try show(trial: trial)
                layout()
                let strip = try strip()
                let held = strip.chips[index]
                strip.chipTouchBegan(held)
                send(model)
                XCTAssertEqual(model.bridge?.session.buffer, "", name)
                for ch in "su3" { model.press(.char(ch)) }
                layout()
                let marked = model.bridge?.session.markedText
                writes = []
                strip.chipTouchEnded(held, travel: 0)
                XCTAssertEqual(model.bridge?.session.buffer, "su3", "\(name) chip \(index)")
                XCTAssertEqual(model.bridge?.session.markedText, marked, "\(name) chip \(index)")
                XCTAssertFalse(writes.contains("insertText"), "\(name) chip \(index): \(writes)")
                window.isHidden = true
            }
        }
    }

    /// TG7: leaving for another app sends the draft; a chip held through it writes nothing.
    func testTG7HeldSentenceAfterTheKeyboardClosedSendsNothing() throws {
        _ = try requireBundledKey2TextV4()
        for (trial, commit) in [(true, true), (true, false), (false, true), (false, false)] {
            let model = try show(trial: trial)
            layout()
            let strip = try strip()
            let held = try XCTUnwrap(strip.chips.first)
            strip.chipTouchBegan(held)
            model.disappeared(commitToHost: commit)
            writes = []
            strip.chipTouchEnded(held, travel: 0)
            XCTAssertEqual(writes, [], "trial \(trial) commitToHost \(commit)")
            window.isHidden = true
        }
    }

    /// TG4: the strip itself. Bound: the handler of the pressed list. Not bound (trial off): the
    /// newest handler, as before this fix.
    func testTG4StripRunsTheHandlerOfThePressedList() {
        func item(_ text: String) -> ChipItem { ChipItem(text: text, style: .normal, accessibilityID: nil) }
        for bound in [true, false] {
            let strip = ChipStripScrollView(layout: .row)
            var fired: [String] = []
            strip.bindsTapAtPress = bound
            strip.onTap = { fired.append("old \($0) \($1)") }
            strip.offer([item("甲"), item("乙"), item("丙")])
            let chip = strip.chips[2]
            strip.chipTouchBegan(chip)
            strip.onTap = { fired.append("new \($0) \($1)") }
            strip.offer([item("丁")])
            strip.chipTouchEnded(chip, travel: 0)
            XCTAssertEqual(fired, [bound ? "old 2 丙" : "new 2 丙"])
            strip.chipTouchBegan(strip.chips[0])
            strip.chipTouchEnded(strip.chips[0], travel: 0)
            XCTAssertEqual(fired.last, "new 0 丁")
        }
    }

    /// TG7: the strip drops a tap whose press saw an older epoch, also for a second finger that lands on
    /// the list still shown for the first one.
    func testTG7StripDropsATapFromAnOlderEpoch() {
        func item(_ text: String) -> ChipItem { ChipItem(text: text, style: .normal, accessibilityID: nil) }
        var now = 1, fired: [String] = []
        let strip = ChipStripScrollView(layout: .row)
        strip.currentEpoch = { now }
        strip.epoch = 1
        strip.onTap = { fired.append($1) }
        strip.offer([item("甲"), item("乙")])
        let first = strip.chips[0], second = strip.chips[1]
        strip.chipTouchBegan(first)
        now = 2
        strip.epoch = 2
        strip.offer([item("丙")])
        strip.chipTouchBegan(second)
        strip.chipTouchEnded(second, travel: 0)
        strip.chipTouchEnded(first, travel: 0)
        XCTAssertEqual(fired, [])
        strip.chipTouchBegan(strip.chips[0])
        strip.chipTouchEnded(strip.chips[0], travel: 0)
        XCTAssertEqual(fired, ["丙"])
    }

    /// TG5: switched off while composing: the prefix words go at once, the draft stays, and no later
    /// decode is forced.
    func testTG5SwitchingTheTrialOffEndsPrefixWordsAndForcedDecodes() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first))
        XCTAssertFalse(model.segmentPrefixes.isEmpty)
        let request = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        let marked = model.bridge?.session.markedText

        trials.setEnabled(.segmentPrefixCommit, false)
        model.appeared()
        XCTAssertEqual(model.segmentPrefixes, [])
        XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
        XCTAssertEqual(model.bridge?.session.markedText, marked, "the draft does not change")
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
        XCTAssertEqual(model.candidates.first, marked, "the whole sentence again")
        model.applyForcedDecode(["錯的"], for: request)
        XCTAssertEqual(model.bridge?.session.markedText, marked, "a forced reply on its way is ignored")
        XCTAssertFalse(model.candidates.contains("錯的"))

        for ch in "u4" { model.press(.char(ch)) }
        try wait("ordinary answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(model.segmentPrefixes, [])
    }

    /// What was written to the host as final text.
    private var sends: [String] { writes.filter { $0 == "insertText" || $0 == "unmarkText" } }

    /// LK6: a memory warning stops the model while a part is locked: no later key sends anything, the lock can
    /// still be taken back, and Enter sends the sentence once.
    func testLK6MemoryWarningNeverSendsALockedDraftEarly() throws {
        _ = try requireBundledKey2TextV4()
        for unlocks in [false, true] {
            let model = try show(trial: true)
            try lockFirst(model)
            model.handleMemoryWarning()
            XCTAssertFalse(model.isKey2TextActive)
            writes = []
            let more = "ji3ji3ji3ji3"
            for ch in more {
                model.press(.char(ch))
                XCTAssertEqual(sends, [], "after \(model.bridge?.session.buffer ?? "")")
            }
            XCTAssertEqual(model.bridge?.session.buffer, Self.keys + more)
            XCTAssertEqual(model.bridge?.session.segmentLockCount, 1)
            if unlocks {
                for _ in more { model.press(.backspace) }
                XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
                model.press(.backspace)
                XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
                XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
            }
            XCTAssertEqual(sends, [])
            model.press(.enter)
            XCTAssertEqual(sends, ["unmarkText"], "sent once")
            XCTAssertEqual(model.bridge?.session.buffer, "")
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
            window.isHidden = true
        }
    }

    /// LK6: the forced decode that the memory warning cancelled is not a failed one: when the model may run
    /// again, the rest is decoded with the locked text forced.
    func testLK6TheModelComesBackForALockedDraft() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        try lockFirst(model)
        let request = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        model.handleMemoryWarning()
        model.applyForcedDecode(nil, for: request)
        for ch in "ji" { model.press(.char(ch)) }
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        model.press(.char("3"))
        XCTAssertEqual(model.bridge?.session.segmentForcedDecodeRequest?.prefix, "我朋友黃")
        try wait("forced answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(model.bridge?.session.markedText.hasPrefix("我朋友黃"), true)
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 1)
    }

    /// Without a lock the keyboard after a memory warning does what it did before this trial: the trial changes
    /// nothing there.
    func testLK6WithoutALockTheTrialChangesNothingAfterAMemoryWarning() throws {
        _ = try requireBundledKey2TextV4()
        var seen: [[String]] = []
        for trial in [true, false] {
            let model = try show(trial: trial)
            model.handleMemoryWarning()
            writes = []
            for ch in "ji3ji3ji3ji3" { model.press(.char(ch)) }
            print("[IOS_062_NO_LOCK] trial \(trial) sends \(sends) left \(model.bridge?.session.buffer ?? "")")
            seen.append(writes + [model.bridge?.session.buffer ?? ""])
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
            window.isHidden = true
        }
        XCTAssertEqual(seen[0], seen[1])
    }

    /// SP5: lock, change a character, delete everything, then a secure field: nothing of the old draft is left.
    func testSP5NothingOfAnOldDraftReachesASecureField() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        try lockFirst(model)
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(4)
        model.inlineDraft.pick("智")
        model.inlineDraft.showSentenceCandidates()
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃智偉")
        while model.bridge?.session.buffer.isEmpty == false { model.press(.backspace) }
        model.secureInputOverrideForTesting = true
        model.appeared()
        XCTAssertTrue(model.isSecureInput)
        let session = try XCTUnwrap(model.bridge?.session)
        XCTAssertFalse(session.hasSegmentLock)
        let names = ["inlineUndo", "inlineSplitCache", "segmentPrefixCache", "lastGenerated", "chunkCache", "deepenedBuffer", "lastPick"]
        let held = Mirror(reflecting: session).children.filter {
            names.contains($0.label ?? "") && !Mirror(reflecting: $0.value).children.isEmpty
        }.compactMap(\.label)
        XCTAssertEqual(held, [])
    }

    /// TG5: the forced decode failed, a character was changed, the trial goes off: ↩ brings the character back,
    /// not the lock.
    func testTG5UndoAfterSwitchingOffBringsNoLockBack() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        try lockFirst(model)
        model.applyForcedDecode(nil, for: try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest))
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(4)
        model.inlineDraft.pick("智")
        model.inlineDraft.showSentenceCandidates()
        trials.setEnabled(.segmentPrefixCommit, false)
        model.appeared()
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃智偉")
        XCTAssertTrue(model.inlineDraft.canUndo)
        model.inlineDraft.undo()
        XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
        model.press(.backspace)
        XCTAssertEqual(model.bridge?.session.buffer, String(Self.keys.dropLast()))
    }

    /// SP11: after a failed forced decode the locked text stays; the draft stays and is decoded as usual.
    func testSP11FailedForcedDecodeFallsBackToTheOrdinaryDecode() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first))
        for ch in "u4" { model.press(.char(ch)) }
        let request = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        let buffer = model.bridge?.session.buffer, marked = model.bridge?.session.markedText
        model.applyForcedDecode(nil, for: request)
        XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
        XCTAssertEqual(model.bridge?.session.buffer, buffer)
        XCTAssertEqual(model.bridge?.session.markedText, marked)
        try wait("ordinary answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(model.bridge?.session.buffer, buffer)
    }

    /// SP11: `SegmentForcedDecodeRequest.maxKeys` is the shipped model's limit: that many keys decode,
    /// one more does not.
    func testSP11KeyLimitMatchesTheShippedModel() throws {
        _ = try requireBundledKey2TextV4()
        let engine = KeyboardModel.key2TextEngine
        try XCTSkipUnless(engine.isModelBundled, "no bundled model")
        let limit = SegmentForcedDecodeRequest.maxKeys
        let keys = String(String(repeating: "ji3", count: limit / 3 + 1).prefix(limit))
        XCTAssertNotNil(engine.decodeWithForcedPrefixSync(keys: keys, softKeys: nil, forcedPrefix: "我", timeout: 30))
        XCTAssertNil(engine.decodeWithForcedPrefixSync(keys: keys + "j", softKeys: nil, forcedPrefix: "我", timeout: 30))
    }

    /// CX1: `⌃` takes exactly the place of `⌄`, portrait and landscape, with and without the
    /// homophone grid, and after closing again.
    func testCX1CollapseKeyStaysWhereTheExpandKeyWas() throws {
        _ = try requireBundledKey2TextV4()
        var frames: [Bool: CGRect] = [:]
        InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { frames[$0] = $1 }
        defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
        for width in [375.0, 402.0, 440.0, 874.0] {
            frames = [:]
            let model = try show(trial: false, width: width)
            layout()
            let expand = try XCTUnwrap(frames[false])
            model.inlineDraft.expand()
            layout()
            let collapse = try XCTUnwrap(frames[true])
            print("[CX1] width \(width): expand \(expand) collapse \(collapse)")
            XCTAssertGreaterThanOrEqual(collapse.width, 24)
            XCTAssertGreaterThanOrEqual(collapse.height, 24)
            func assertSame(_ a: CGRect, _ what: String) {
                for (x, y) in [(a.minX, expand.minX), (a.minY, expand.minY), (a.maxX, expand.maxX), (a.maxY, expand.maxY)] {
                    XCTAssertEqual(x, y, accuracy: 1, "\(what), width \(width)")
                }
            }
            assertSame(collapse, "draft grains")
            model.inlineDraft.tapGrain(0)
            layout()
            XCTAssertTrue(model.inlineDraft.isPicking)
            assertSame(try XCTUnwrap(frames[true]), "homophone grid")
            frames = [:]
            model.inlineDraft.showSentenceCandidates()
            layout()
            assertSame(try XCTUnwrap(frames[false]), "closed again")
            window.isHidden = true
        }
    }

    /// CX2: after a pick the grid stays open, so `⌃` stays too, in the place of `⌄`, and brings the keys
    /// back; with the trial off the pick closes the grid.
    func testCX2CollapseKeyStaysAfterAPick() throws {
        _ = try requireBundledKey2TextV4()
        var frames: [Bool: CGRect] = [:]
        InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { frames[$0] = $1 }
        defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
        let model = try show(trial: true)
        layout()
        let expand = try XCTUnwrap(frames[false])
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(4)
        model.inlineDraft.pick("智")
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertTrue(model.candidates.isEmpty, "the edit pins the whole draft")
        layout()
        XCTAssertTrue(InlineDraftAnchorBar.showsCollapseKey(model: model, coordinator: model.inlineDraft))
        XCTAssertEqual(try XCTUnwrap(frames[true]).maxX, expand.maxX, accuracy: 1)
        model.inlineDraft.showSentenceCandidates()
        XCTAssertFalse(model.inlineDraft.isPicking)
        window.isHidden = true

        let off = try show(trial: false)
        off.inlineDraft.expand()
        off.inlineDraft.tapGrain(4)
        off.inlineDraft.pick("智")
        XCTAssertFalse(off.inlineDraft.isPicking)
        XCTAssertFalse(InlineDraftAnchorBar.showsCollapseKey(model: off, coordinator: off.inlineDraft), "as before")
    }

    /// CX1, trial on: `⌄` opens the grid of the first character at once, sends nothing, and another character opens
    /// with one tap. Before the answer it waits on the single characters, and opens when the answer is there; a tap on
    /// another character or a key ends that.
    func testCX1ExpandOpensTheFirstCharacter() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: true)
        writes = []
        model.inlineDraft.expand()
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 0)
        XCTAssertFalse(model.inlineDraft.grid.isEmpty)
        model.inlineDraft.tapGrain(4)
        XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "志")
        XCTAssertEqual(sends, [])
        XCTAssertEqual(marked(model), "我朋友黃志偉")
        model.inlineDraft.showSentenceCandidates()

        let waits: [(String, (KeyboardModel) -> Void, Bool)] = [
            ("nothing", { _ in }, true), ("⌃", { $0.inlineDraft.showSentenceCandidates() }, false), ("a key", { $0.press(.char("u")) }, false),
            ("the trial goes off", { self.trials.setEnabled(.segmentPrefixCommit, false); $0.appeared() }, false),
        ]
        // The conversion was stopped by a grid the user opened and left: `⌄` asks for it again.
        model.press(.char("j"))
        model.inlineDraft.expand()
        model.inlineDraft.tapGrain(0)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.showSentenceCandidates()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(model.bridge?.session.hasGeneratedForCurrentBuffer, false)
        model.inlineDraft.expand()
        try wait("the first character after the answer") { model.inlineDraft.isPicking }
        XCTAssertEqual(model.bridge?.session.hasGeneratedForCurrentBuffer, true)
        model.inlineDraft.showSentenceCandidates()

        for (name, act, opens) in waits {
            model.press(.char("j"))
            XCTAssertEqual(model.bridge?.session.hasGeneratedForCurrentBuffer, false)
            model.inlineDraft.expand()
            XCTAssertFalse(model.inlineDraft.isPicking, name)
            act(model)
            try wait("the answer, \(name)") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
            XCTAssertEqual(model.inlineDraft.isPicking, opens, name)
            XCTAssertEqual(model.inlineDraft.selectedIndex, opens ? 0 : nil, name)
            model.inlineDraft.showSentenceCandidates()
        }
    }

    /// CX3, trial on: the last character of the draft is picked: the sentence is sent once with every picked
    /// character, and the keys are back. A pick before the end sends nothing.
    func testCX3PickingTheLastCharacterSendsOnce() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        hostField = field
        defer { hostField = nil }
        let model = try showMei(trial: true)
        model.inlineDraft.pick("沒")
        XCTAssertEqual(sends, [], "not the end")
        XCTAssertTrue(model.inlineDraft.isPicking)
        let request = try XCTUnwrap(model.recomputeForTesting)
        model.inlineDraft.openGridForTesting(2)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(sends.count, 1, "\(writes)")
        XCTAssertEqual(field.text, "前文沒但髮")
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)
        model.finishInlineRecompute(["辦法"], for: request)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(field.text, "前文沒但髮", "a late result writes nothing")
        XCTAssertEqual(sends.count, 1)
    }

    /// CX3: the last character of A's draft is picked while the focus is on its way to B, before the host reported it.
    /// B gets no line end, and its own waiting key is not sent. Back in A nothing was sent either, and the pick works.
    func testCX3NothingIsSentIntoAnotherField() throws {
        _ = try requireBundledKey2TextV4()
        for (key, returns) in [(false, false), (true, false), (false, true), (true, true)] {
            let what = "key \(key), returns \(returns)"
            let a = FakeHostField("甲欄"), id = a.id, b = FakeHostField()
            hostField = a
            defer { hostField = nil }
            let model = try showMei(trial: true)
            model.inlineDraft.openGridForTesting(2)
            let writesBefore = a.writes.count
            a.id = nil
            if key { model.press(.char("u")) }
            model.inlineDraft.pick("髮")
            XCTAssertEqual(a.sends, 0, what)
            XCTAssertEqual(a.writes.count, writesBefore, what)
            XCTAssertEqual(marked(model), "每但法", "\(what): the tap does not count")
            if returns { a.id = id } else { vc.hostProxyForTesting = b }
            model.hostChanged()
            XCTAssertEqual(b.sends, 0, what)
            XCTAssertFalse(b.writes.contains { $0.contains("\n") || $0.contains("法") || $0.contains("髮") }, "\(what): \(b.writes)")
            XCTAssertEqual(a.sends, 0, what)
            XCTAssertEqual(model.bridge?.session.buffer, (returns ? Self.meiKeys : "") + (key ? "u" : ""), what)
            if returns, !key {
                model.inlineDraft.expand()
                model.inlineDraft.openGridForTesting(2)
                model.inlineDraft.pick("髮")
                XCTAssertEqual(a.text, "甲欄每但髮", what)
                XCTAssertEqual(a.sends, 1, what)
            }
            window.isHidden = true
        }
    }

    /// CX3: the focus is in B already, and the host reported nothing: the pick sends nothing to either field.
    func testCX3NothingIsSentWhenTheMoveWasNotReported() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), b = FakeHostField()
        hostField = a
        defer { hostField = nil }
        let model = try showMei(trial: true)
        model.inlineDraft.openGridForTesting(2)
        vc.hostProxyForTesting = b
        model.inlineDraft.pick("髮")
        XCTAssertEqual(a.sends + b.sends, 0)
        XCTAssertEqual(b.writes, [])
        XCTAssertEqual(model.bridge?.session.buffer, "")
    }

    /// CX3: the draft began in a field without an identifier. Later the host may still have none, or tell one that can
    /// be of another field: the last character is not picked, and nothing is written or sent. Other characters still change.
    func testCX3NothingIsSentWhenTheDraftBeganWithoutAnIdentifier() throws {
        _ = try requireBundledKey2TextV4()
        let starts: [() -> FakeHostField] = [{ FakeHostField(id: nil) }, { NilIdentifierHostField() }]
        let nexts: [(String, () -> FakeHostField?)] = [
            ("same field", { nil }), ("no method", { FakeHostField(id: nil) }), ("answers nil", { NilIdentifierHostField() }),
            ("identifier", { FakeHostField() }), ("identifier and text", { FakeHostField("乙欄") }),
        ]
        for (index, start) in starts.enumerated() {
            for (name, next) in nexts {
                let what = "start \(index), then \(name)"
                let a = start(), b = next()
                hostField = a
                defer { hostField = nil }
                let model = try showMei(trial: true)
                model.inlineDraft.openGridForTesting(2)
                XCTAssertEqual(model.inlineDraft.selectedIndex, 2, what)
                let aText = a.text, aWrites = a.writes, bText = b?.text
                if let b { vc.hostProxyForTesting = b }
                model.inlineDraft.pick("髮")
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                XCTAssertEqual(marked(model), "每但法", what)
                XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys, what)
                XCTAssertEqual(a.text, aText, what)
                XCTAssertEqual(a.writes, aWrites, what)
                XCTAssertEqual(a.sends, 0, what)
                XCTAssertEqual(b?.text, bText, what)
                XCTAssertEqual(b?.writes ?? [], [], what)
                XCTAssertEqual(b?.sends ?? 0, 0, what)
                if b == nil {
                    model.inlineDraft.openGridForTesting(0)
                    model.inlineDraft.pick("沒")
                    XCTAssertEqual(marked(model), "沒但法", what)
                    XCTAssertEqual(a.sends, 0, what)
                }
                window.isHidden = true
            }
        }
    }

    /// CX3: the same field tells its identifier only after the first key: it is not taken for the one of the draft.
    /// The next draft in that field is sent as usual.
    func testCX3AnIdentifierThatComesLaterDoesNotCount() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(id: nil)
        hostField = field
        defer { hostField = nil }
        let model = try showMei(trial: true)
        field.id = UUID()
        model.hostChanged()
        XCTAssertEqual(marked(model), "每但法")
        model.inlineDraft.openGridForTesting(2)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(field.sends, 0)
        XCTAssertEqual(marked(model), "每但法")
        model.inlineDraft.collapse()
        model.press(.enter)
        XCTAssertEqual(field.text, "每但法")
        XCTAssertEqual(field.sends, 1)
        for ch in Self.meiKeys { model.press(.char(ch)) }
        try wait("second answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(2)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(field.sends, 2)
        XCTAssertTrue(field.text.hasSuffix("髮"), field.text)
    }

    /// CX3: a key waits, B has its identifier already and the host reported nothing. The pick lets the key go to B as
    /// the start of a new draft; nothing of A's draft is written or sent there.
    func testCX3NothingIsSentWhenAKeyWaitsAndTheMoveWasNotReported() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), b = FakeHostField("乙欄")
        hostField = a
        defer { hostField = nil }
        let model = try showMei(trial: true)
        model.inlineDraft.openGridForTesting(2)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
        let aText = a.text, aWrites = a.writes
        a.id = nil
        model.press(.char("u"))
        XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys, "the key waits")
        vc.hostProxyForTesting = b
        model.inlineDraft.pick("髮")
        XCTAssertEqual(a.text, aText)
        XCTAssertEqual(a.writes, aWrites)
        XCTAssertEqual(a.sends, 0)
        XCTAssertEqual(b.sends, 0)
        XCTAssertEqual(b.before, "乙欄")
        XCTAssertEqual(model.bridge?.session.buffer, "u")
        XCTAssertEqual(b.marked, marked(model))
        XCTAssertFalse(b.writes.contains { $0.contains("\n") || $0.contains("但") || $0.contains("法") || $0.contains("髮") }, "\(b.writes)")
    }

    /// CX3: B's identifier is gone for a moment while the only character of the draft is deleted in the grid.
    private func showEmptiedDraft(in b: FakeHostField) throws -> KeyboardModel {
        hostField = b
        let model = try show(trial: true, keys: "jo3", sentence: "")
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(0)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 0)
        b.id = nil
        model.inlineDraft.deleteSelected()
        XCTAssertEqual(model.bridge?.session.buffer, "")
        return model
    }

    /// The next draft, with its last character open.
    private func typeMei(_ model: KeyboardModel) throws {
        for ch in Self.meiKeys { model.press(.char(ch)) }
        try wait("second answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys)
        XCTAssertEqual(marked(model), "沒辦法")
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(2)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
    }

    /// CX3: the next draft belongs to the field it began in, not to the one of the emptied draft.
    func testCX3TheDraftAfterAnEmptiedOneIsSentInItsOwnField() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        let b = FakeHostField(), a = FakeHostField()
        let model = try showEmptiedDraft(in: b)
        let bWrites = b.writes
        vc.hostProxyForTesting = a
        model.hostChanged()
        try typeMei(model)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(a.text, "沒辦髮")
        XCTAssertEqual(a.sends, 1)
        XCTAssertEqual(b.writes, bWrites)
        XCTAssertEqual(b.sends, 0)
    }

    /// CX3: the next draft began in a field without an identifier; back in B, whose identifier the emptied draft had,
    /// nothing is written or sent.
    func testCX3TheDraftAfterAnEmptiedOneIsNotSentIntoTheOldField() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        let b = FakeHostField(), id = b.id, a = FakeHostField(id: nil)
        let model = try showEmptiedDraft(in: b)
        vc.hostProxyForTesting = a
        RunLoop.main.run(until: Date().addingTimeInterval(DraftFocusGate.limit + 0.2))
        try typeMei(model)
        let aText = a.text, bText = b.text, bWrites = b.writes
        b.id = id
        vc.hostProxyForTesting = b
        model.inlineDraft.pick("髮")
        XCTAssertEqual(marked(model), "沒辦法")
        XCTAssertEqual(a.text, aText)
        XCTAssertEqual(a.sends, 0)
        XCTAssertEqual(b.text, bText)
        XCTAssertEqual(b.writes, bWrites)
        XCTAssertEqual(b.sends, 0)
    }

    /// CX3: the focus moves to B while the first key is being written: the draft began in A, which had no identifier.
    func testCX3TheFieldIsTheOneBeforeTheFirstWrite() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        let a = FakeHostField(id: nil), b = FakeHostField()
        hostField = a
        let model = try show(trial: true, keys: "", sentence: "")
        let observe = vc.hostWriteObserverForTesting
        var moved = false
        vc.hostWriteObserverForTesting = { [weak self] name in
            observe?(name)
            guard !moved else { return }
            moved = true
            self?.vc.hostProxyForTesting = b
        }
        model.press(.char("a"))
        XCTAssertTrue(moved)
        XCTAssertEqual(a.writes.count, 1, "the first write was for A")
        XCTAssertEqual(b.writes, [])
        for ch in Self.meiKeys.dropFirst() { model.press(.char(ch)) }
        try wait("answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(2)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
        let bWrites = b.writes
        model.inlineDraft.pick("髮")
        XCTAssertEqual(marked(model), "沒辦法")
        XCTAssertEqual(a.sends, 0)
        XCTAssertEqual(b.writes, bWrites)
        XCTAssertEqual(b.sends, 0)
    }

    /// CX3: a full draft goes out with the key that begins the next one: the next one belongs to the field of that key.
    func testCX3TheDraftAfterAFullOneHasItsOwnField() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        let field = FakeHostField(id: nil)
        hostField = field
        let model = try show(trial: true, keys: "", sentence: "")
        let full = CompositionSession.wholeSentenceMaxKeys
        for index in 0 ..< full { model.press(.char(Array("jo3")[index % 3])) }
        XCTAssertEqual(model.bridge?.session.buffer.count, full)
        XCTAssertEqual(field.sends, 0)
        field.id = UUID()
        for ch in Self.meiKeys { model.press(.char(ch)) }
        XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys)
        XCTAssertEqual(field.sends, 1, "the full draft")
        try wait("answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(2)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(field.sends, 2)
        XCTAssertTrue(field.text.hasSuffix("沒辦髮"), field.text)
    }

    /// CX3, trial off: the same pick sends nothing, as before.
    func testCX3TrialOffSendsNothing() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: false)
        model.inlineDraft.openGridForTesting(2)
        model.inlineDraft.pick("髮")
        XCTAssertEqual(sends, [])
        XCTAssertEqual(marked(model), "每但髮")
        XCTAssertFalse(model.inlineDraft.isPicking)
    }

    // MARK: LK7

    private static let meiKeys = "ao6204z83"

    /// 每但法 on screen (the model answers 沒辦法 at once, so the wrong text is picked by hand), then the
    /// trial `on` and the first grain open.
    private func showMei(trial on: Bool) throws -> KeyboardModel {
        let model = try show(trial: on, keys: Self.meiKeys, sentence: "沒辦法")
        XCTAssertTrue(model.bridge?.insertGenerated(["每但法"], ifBuffer: Self.meiKeys) == true || marked(model) == "每但法")
        model.update()
        XCTAssertEqual(marked(model), "每但法")
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(0)
        writes = []
        return model
    }

    private func marked(_ model: KeyboardModel) -> String { model.bridge?.session.markedText ?? "" }

    private func waitForRecompute(_ model: KeyboardModel) throws {
        try wait("recompute") { model.recomputeForTesting == nil }
    }

    /// LK7: with the real model: 沒 is picked, 但法 becomes 辦法 in the host's marked text, the grid goes on to
    /// 辦, nothing is sent, and one undo brings 每但法 back.
    func testLK7PickRecomputesTheRight() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: true)
        let epoch = model.inlineDraft.gridEpoch
        model.inlineDraft.pick("沒")
        XCTAssertEqual(marked(model), "沒但法", "first only the picked character")
        XCTAssertTrue(model.inlineDraft.isPicking)
        let before = model.inlineDraft.grid.map(\.text)
        try waitForRecompute(model)
        XCTAssertEqual(marked(model), "沒辦法")
        XCTAssertEqual(sends, [])
        XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys)
        XCTAssertTrue(model.inlineDraft.isPicking, "the grid stays open")
        XCTAssertEqual(model.inlineDraft.selectedIndex, 1)
        XCTAssertNotEqual(model.inlineDraft.grid.map(\.text), before, "the grid follows the new character")
        XCTAssertGreaterThan(model.inlineDraft.gridEpoch, epoch + 1)
        model.inlineDraft.undo()
        XCTAssertEqual(marked(model), "每但法")
        XCTAssertFalse(model.inlineDraft.canUndo)
        XCTAssertEqual(model.bridge?.session.buffer, Self.meiKeys)
        // Picked again from the open rail: the grid still writes the current draft.
        model.inlineDraft.tapGrain(0)
        model.inlineDraft.pick("沒")
        try waitForRecompute(model)
        let first = try XCTUnwrap(model.inlineDraft.grid.first { $0.text != "辦" }).text
        model.inlineDraft.pick(first)
        XCTAssertEqual(marked(model), "沒\(first)法")
        model.press(.enter)
        XCTAssertEqual(sends, ["unmarkText"], "sent once")
    }

    /// LK7: with the trial off a pick changes one character and starts no decode (Spec 061 PK1).
    func testLK7TrialOffChangesOneCharacter() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: false)
        model.inlineDraft.pick("沒")
        XCTAssertNil(model.recomputeForTesting)
        XCTAssertEqual(marked(model), "沒但法")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(marked(model), "沒但法")
    }

    /// LK7: the result comes after another action of the user: that action wins.
    func testLK7ALateResultIsDropped() throws {
        _ = try requireBundledKey2TextV4()
        let moves: [(String, (KeyboardModel) -> Void)] = [
            ("key", { $0.press(.char("j")) }),
            ("backspace", { $0.press(.backspace) }),
            ("other grain", { $0.inlineDraft.tapGrain(2) }),
            ("undo", { $0.inlineDraft.undo() }),
            ("trial off", { self.trials.setEnabled(.segmentPrefixCommit, false); $0.appeared() }),
            ("secure field", { $0.secureInputOverrideForTesting = true; $0.appeared() }),
            ("enter", { $0.press(.enter) }),
        ]
        for (name, move) in moves {
            let model = try showMei(trial: true)
            model.inlineDraft.pick("沒")
            let request = try XCTUnwrap(model.recomputeForTesting, name)
            move(model)
            let shown = marked(model)
            model.finishInlineRecompute(["辦法"], for: request)
            XCTAssertEqual(marked(model), shown, name)
            XCTAssertFalse(shown.contains("辦"), name)
            window.isHidden = true
        }
    }

    /// Every case starts in A: 前文, then 每但法 as the draft, the pick 沒, and the result 辦法 comes after `move`.
    private func pickInFieldA(_ a: FakeHostField, before move: (KeyboardModel) -> Void) throws -> (KeyboardModel, InlineRecomputeRequest) {
        hostField = a
        defer { hostField = nil }
        let model = try showMei(trial: true)
        model.inlineDraft.pick("沒")
        KeyboardModel.key2TextEngine.cancelPending()  // the result is given by hand
        XCTAssertEqual(a.marked, "沒但法")
        let request = try XCTUnwrap(model.recomputeForTesting)
        move(model)
        return (model, request)
    }

    /// LK7: the keyboard stays open while the user goes from field A to field B, or moves the caret inside A: the
    /// result for A writes nothing, whether or not the host reported the change before it came, also while held.
    func testLK7NothingIsWrittenAfterTheFieldOrTheCaretChanged() throws {
        _ = try requireBundledKey2TextV4()
        let shared = UUID()
        // The name, A, and the field the host shows when the result comes.
        let cases: [(String, () -> FakeHostField, (FakeHostField) -> FakeHostField)] = [
            ("another field with text", { FakeHostField("前文") }, { _ in FakeHostField("乙欄的文字") }),
            ("another empty field", { FakeHostField("前文") }, { _ in FakeHostField() }),
            ("another field with the same text", { FakeHostField() }, { _ in FakeHostField("沒但法") }),
            ("no identifier and no text in both", { FakeHostField(id: nil) }, { _ in FakeHostField(id: nil) }),
            ("no identifier, the same end", { FakeHostField(id: nil, countsMarked: true) }, { _ in FakeHostField("沒但法", id: nil) }),
            ("one identifier, the same end", { FakeHostField("甲說", id: shared, countsMarked: true) }, { _ in FakeHostField("乙說沒但法", id: shared) }),
            ("one identifier, the same end, A was empty", { FakeHostField(id: shared, countsMarked: true) }, { _ in FakeHostField("乙說沒但法", id: shared) }),
            ("one identifier, other text", { FakeHostField("前文", id: shared) }, { _ in FakeHostField("其他", id: shared) }),
            ("the caret after the same words earlier", { FakeHostField("首段沒但法後段", id: shared, countsMarked: true) },
             { _ in FakeHostField("首段沒但法", after: "後段沒但法", id: shared) }),
            ("the same, no text after the caret told", { FakeHostField("首段沒但法後段", id: shared, countsMarked: true) },
             { _ in FakeHostField("首段沒但法", id: shared) }),
            ("the caret inside the draft", { FakeHostField("前文", id: shared, countsMarked: true) }, { _ in FakeHostField("前文沒", after: "但法", id: shared) }),
            ("the caret at the start", { FakeHostField("前文", id: shared) }, { _ in FakeHostField("", after: "前文沒但法", id: shared) }),
        ]
        for (name, first, next) in cases {
            for (reported, held) in [(true, false), (false, false), (false, true)] {
                let what = "\(name), reported \(reported), held \(held)"
                let a = first(), b = next(a)
                var requestWhenHeld: InlineRecomputeRequest?
                let (model, request) = try pickInFieldA(a) { model in
                    guard held else { return }
                    requestWhenHeld = model.recomputeForTesting
                    model.inlineDraft.cellPressChanged(true)
                    model.finishInlineRecompute(["辦法"], for: model.recomputeForTesting!)
                }
                a.loseFocus()
                vc.hostProxyForTesting = b
                if reported {
                    model.hostChanged()
                    model.hostSelectionChanged()
                    XCTAssertNil(model.recomputeForTesting, what)
                }
                if held { model.inlineDraft.cellPressChanged(false) } else { model.finishInlineRecompute(["辦法"], for: request) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                XCTAssertEqual(b.writes, [], what)
                XCTAssertEqual(a.writes, [], what)
                XCTAssertNil(model.recomputeForTesting, what)
                XCTAssertEqual(requestWhenHeld != nil, held)
                window.isHidden = true
            }
        }
    }

    /// LK7: in its own field the result is written: the host tells the old or the new text, late, cut short, without
    /// the marked text, or no text at all but the same identifier.
    func testLK7TheOwnEchoKeepsTheRecompute() throws {
        _ = try requireBundledKey2TextV4()
        let cases: [(String, Bool, (String) -> String?)] = [
            ("new text", true, { $0 }), ("old text", true, { _ in "前文每但法" }), ("cut short", true, { String($0.suffix(2)) }),
            ("the marked text is not counted", false, { $0 }),
        ]
        for (name, countsMarked, tells) in cases {
            for late in [true, false] {
                let a = FakeHostField("前文", countsMarked: countsMarked)
                let (model, request) = try pickInFieldA(a) { model in
                    a.tells = tells
                    if late { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
                    model.hostChanged()
                    model.hostSelectionChanged()
                    XCTAssertNotNil(model.recomputeForTesting, "\(name), late \(late)")
                    XCTAssertTrue(model.inlineDraft.isPicking, "\(name), late \(late)")
                }
                model.finishInlineRecompute(["辦法"], for: request)
                XCTAssertEqual(a.text, "前文沒辦法", "\(name), late \(late)")
                XCTAssertEqual(a.sends, 0)
                window.isHidden = true
            }
        }
        let silent = FakeHostField()
        silent.tells = { _ in nil }
        let (model, request) = try pickInFieldA(silent) { $0.hostChanged() }
        model.finishInlineRecompute(["辦法"], for: request)
        XCTAssertEqual(silent.text, "沒辦法")
    }

    /// LK7: the keys and the text of the old draft go at once when the field is secure, the draft is gone, or the
    /// model stops, also a result held under the finger. The engine never replies here.
    func testLK7NothingOfTheRecomputeStays() throws {
        _ = try requireBundledKey2TextV4()
        let ends: [(String, (KeyboardModel) -> Void)] = [
            ("secure field", { $0.secureInputOverrideForTesting = true; $0.hostChanged() }),
            ("secure field, on appear", { $0.secureInputOverrideForTesting = true; $0.appeared() }),
            ("deleted", { m in while m.bridge?.session.buffer.isEmpty == false { m.press(.backspace) } }),
            ("sent", { $0.press(.enter) }),
            ("escape", { $0.press(.escape); $0.press(.escape) }),
            ("memory warning", { $0.handleMemoryWarning() }),
            ("AI off", { self.settings.key2textEnabled = false; $0.appeared() }),
            ("closed", { $0.disappeared(commitToHost: true) }),
        ]
        for (name, end) in ends {
            for held in [true, false] {
                let model = try showMei(trial: true)
                model.inlineDraft.pick("沒")
                let request = try XCTUnwrap(model.recomputeForTesting, name)
                KeyboardModel.key2TextEngine.cancelPending()
                if held {
                    model.inlineDraft.cellPressChanged(true)
                    model.finishInlineRecompute(["辦法"], for: request)
                    XCTAssertNotNil(model.recomputeForTesting)
                }
                end(model)
                XCTAssertNil(model.recomputeForTesting, "\(name), held \(held)")
                model.inlineDraft.cellPressChanged(false)
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                XCTAssertFalse(marked(model).contains("辦"), "\(name), held \(held)")
                settings.key2textEnabled = true
                KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
                window.isHidden = true
            }
        }
    }

    /// LK7: a decode that never replies is forgotten when its time is up.
    func testLK7ARecomputeWithoutAReplyIsForgotten() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: true)
        model.inlineDraft.pick("沒")
        KeyboardModel.key2TextEngine.cancelPending()
        XCTAssertNotNil(model.recomputeForTesting)
        try wait("the time is up") { model.recomputeForTesting == nil }
        XCTAssertEqual(marked(model), "沒但法")
    }

    /// LK7: two quick picks: only the result of the second one is written.
    func testLK7TwoQuickPicks() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: true)
        model.inlineDraft.pick("沒")
        let old = try XCTUnwrap(model.recomputeForTesting)
        model.inlineDraft.pick("辦")
        let new = try XCTUnwrap(model.recomputeForTesting)
        XCTAssertNotEqual(old, new)
        model.finishInlineRecompute(["蛋法"], for: old)
        XCTAssertEqual(marked(model), "沒辦法")
        try waitForRecompute(model)
        XCTAssertTrue(marked(model).hasPrefix("沒辦"), marked(model))
    }

    /// LK7: a finger on a cell: the grid does not change under it; a tap on it picks what was pressed and the
    /// waiting result is dropped; lifted without a tap, the result is written. A cell of an older grid is dead.
    func testLK7TheGridWaitsForTheFinger() throws {
        _ = try requireBundledKey2TextV4()
        for taps in [true, false] {
            let model = try showMei(trial: true)
            model.inlineDraft.pick("沒")
            let request = try XCTUnwrap(model.recomputeForTesting)
            let epoch = model.inlineDraft.gridEpoch, grid = model.inlineDraft.grid.map(\.text)
            model.inlineDraft.cellPressChanged(true)
            model.finishInlineRecompute(["辦法"], for: request)
            XCTAssertEqual(marked(model), "沒但法")
            XCTAssertEqual(model.inlineDraft.grid.map(\.text), grid)
            model.inlineDraft.cellPressChanged(false)
            if taps { model.inlineDraft.pick("蛋", epoch: epoch) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            if taps {
                XCTAssertTrue(marked(model).hasPrefix("沒蛋"), marked(model))
            } else {
                XCTAssertEqual(marked(model), "沒辦法")
                model.inlineDraft.pick("蛋", epoch: epoch)
                XCTAssertEqual(marked(model), "沒辦法", "a cell of the old grid")
            }
            window.isHidden = true
        }
    }

    /// LK7, LK6: no lock, a pick, then the decode fails, is too late, or the memory warning stops the model:
    /// only the picked character changed, and no later key sends a part.
    func testLK7WithoutAResultOnlyThePickStays() throws {
        _ = try requireBundledKey2TextV4()
        for memoryWarning in [true, false] {
            let model = try showMei(trial: true)
            model.inlineDraft.pick("沒")
            let request = try XCTUnwrap(model.recomputeForTesting)
            if memoryWarning { model.handleMemoryWarning() }
            model.finishInlineRecompute(nil, for: request)
            XCTAssertNil(model.recomputeForTesting)
            XCTAssertEqual(marked(model), "沒但法")
            model.finishInlineRecompute(["辦法"], for: request)
            XCTAssertEqual(marked(model), "沒但法", "over")
            if memoryWarning {
                for ch in "ji3ji3ji3ji3ji3ji3ji3ji3" {
                    model.press(.char(ch))
                    XCTAssertEqual(sends, [], model.bridge?.session.buffer ?? "")
                }
                XCTAssertTrue(marked(model).hasPrefix("沒但法"))
            }
            model.press(.enter)
            XCTAssertEqual(sends, ["unmarkText"], "sent once")
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
            window.isHidden = true
        }
    }

    // MARK: TG8

    /// TG2, TG8 on the real keyboard, the owner's two sentences, on the narrowest phone and on this one: the order
    /// of the chips, the longest prefix word whole on screen and a part of the second one; a tap on the shortened
    /// sentence sends all of it. Off: the sentences only, nothing is shortened.
    func testTG8OwnersSentence() throws {
        _ = try requireBundledKey2TextV4()
        let rails = [("e; e; cji6tj reass d042l45k4ek7u vu;4m3", ["剛剛活出 reass 看到這個一項羽", "剛剛活出 reass", "剛剛活出", "剛剛"]),
                     ("rup wu0 vu8410 5 c.4dk3u3u fu3fm4bar", ["今天下班之後可以一起去 bar", "今天下班之後", "今天下班", "今天"])]
        for (rail, width, trial) in rails.flatMap({ r in [(CGFloat(375), true), (402, true), (402, false)].map { (r, $0.0, $0.1) } }) {
            let (keys, expected) = rail
            let sentence = expected[0]
            let model = try show(trial: trial, width: width, keys: keys, sentence: "")
            _ = model.bridge?.insertGenerated([sentence], ifBuffer: model.bridge?.session.key2TextInput ?? "")
            model.update()
            XCTAssertEqual(marked(model), sentence)
            layout()
            let strip = try strip()
            let first = strip.chips[0]
            XCTAssertEqual(first.item.text, sentence)
            XCTAssertEqual(first.accessibilityLabel, sentence)
            XCTAssertEqual(strip.contentOffset, .zero)
            print("[IOS_062_TG8] keyboard \(width) trial \(trial) \(strip.chips.map(\.drawnText)) \(strip.chips.map(\.frame)) in \(strip.bounds)")
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: picture)
            attachment.name = "tg8-\(Int(width))-\(trial)"
            attachment.lifetime = .keepAlways
            add(attachment)
            if trial {
                let texts = strip.chips.map(\.item.text)
                XCTAssertEqual(Array(texts.prefix(4)), expected)
                let character = try XCTUnwrap(texts.firstIndex(of: String(sentence.prefix(1))))
                XCTAssertEqual(Array(texts[4 ..< character]), Array(model.candidates.dropFirst()), "then the other sentences")
                XCTAssertLessThanOrEqual(texts.count - character - 1, 3, "then the first character and its homophones")
                XCTAssertEqual(Set(texts).count, texts.count)
                XCTAssertTrue(strip.bounds.contains(strip.chips[1].frame), "\(strip.chips[1].frame)")
                XCTAssertGreaterThan(strip.bounds.maxX - strip.chips[2].frame.minX, 12)
                XCTAssertTrue(first.isTagged && first.drawnText.first == "…" && first.drawnText.last == sentence.last, first.drawnText)
            } else {
                XCTAssertTrue(strip.chips.allSatisfy { $0.item.yieldsToNext == 0 && $0.drawnText == $0.item.text })
            }
            writes = []
            strip.chipTouchBegan(first)
            strip.chipTouchEnded(first, travel: 0)
            XCTAssertEqual(sends.count, 1, "\(writes)")
            XCTAssertEqual(model.bridge?.session.buffer, "")
            window.isHidden = true
        }
    }

    /// TG6: with the trial off there is no prefix word, no lock, no forced decode, and the
    /// rail is the sentences in the model's order with the old tap handling.
    func testTG6TrialOffIsTheOrdinaryKeyboard() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(trial: false)
        XCTAssertEqual(model.segmentPrefixes, [])
        XCTAssertEqual(model.bridge?.session.hasSegmentLock, false)
        XCTAssertFalse(model.inlineDraft.keepsPickerOpen())
        XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
        layout()
        let strip = try strip()
        XCTAssertFalse(strip.bindsTapAtPress)
        XCTAssertEqual(strip.chips.map(\.item.text), model.candidates)
        XCTAssertTrue(strip.chips.allSatisfy { $0.item.style != .prefix })
    }
}
