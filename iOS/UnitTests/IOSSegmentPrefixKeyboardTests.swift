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
        // Seed the displayed sentence explicitly for tests of a particular segment or host write.
        if !sentence.isEmpty, let bridge = model.bridge {
            _ = bridge.insertGenerated([sentence], ifBuffer: bridge.session.key2TextInput)
            if on, sentence == "我朋友黃志偉" {
                model.keepSpacebarScores([.init(index: 4, margin: 0)], in: bridge.session)
            }
            model.update(railTyping: false)
            XCTAssertEqual(bridge.session.markedText, sentence)
        }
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

    /// Locks the safe prefix before the fixture's least certain grain.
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
        XCTAssertEqual(model.segmentPrefixes.filter { !$0.replacesFirstCharacter }.map(\.text), ["我朋友黃", "我"])
        let homophones = model.segmentPrefixes.filter(\.replacesFirstCharacter)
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
        XCTAssertEqual(model.segmentPrefixes.filter { !$0.replacesFirstCharacter }.map(\.text), ["我"])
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
        let session = try XCTUnwrap(model.bridge?.session)
        _ = model.bridge?.insertGenerated(["我朋友黃志偉"], ifBuffer: session.key2TextInput)
        model.keepSpacebarScores([.init(index: 4, margin: 0)], in: session)
        model.update(railTyping: false)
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
        XCTAssertEqual(rest.item.text, model.bridge?.session.unconfirmedDraftText)
        strip.chipTouchBegan(rest)
        model.press(.backspace)
        strip.chipTouchEnded(rest, travel: 0)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys, "nothing was sent")
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
    }

    /// TG7: neither the current result nor an alternative held before a failed forced decode can send.
    func testTG7HeldSentenceAfterAFailedForcedDecodeSendsNothing() throws {
        _ = try requireBundledKey2TextV4()
        for heldID in ["currentDraftResult", "candidate-"] {
            let model = try show(trial: true)
            layout()
            let strip = try strip()
            let sentence = try XCTUnwrap(strip.chips.first { $0.item.accessibilityID?.hasPrefix(heldID) == true })
            strip.chipTouchBegan(sentence)
            try lockFirst(model)
            model.applyForcedDecode(nil, for: try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest))
            XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
            layout()
            writes = []
            strip.chipTouchEnded(sentence, travel: 0)
            XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
            XCTAssertEqual(model.bridge?.session.markedText, "我朋友黃志偉")
            XCTAssertFalse(writes.contains("insertText"), "\(heldID): \(writes)")

            layout()
            XCTAssertEqual(strip.chips.first?.item.accessibilityID, "currentDraftResult")
            XCTAssertEqual(strip.chips.first?.item.text, "志偉", "SC20 keeps the visible unconfirmed suffix")
            XCTAssertEqual(strip.chips.filter { $0.item.text == "志偉" }.count, 1)
            model.press(.enter)
            XCTAssertEqual(model.bridge?.session.buffer, "", "Return sends the shown sentence")
            XCTAssertEqual(writes.filter { $0 == "insertText" }, ["insertText"])
        }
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

    /// TG7: a key beside the held candidate changes the keys and the candidate is of the keys before it: lifting sends
    /// nothing and the new key stays, with both switches on and off. 「，」 stays in the draft with 「打標點先不送出」 on.
    func testTG7HeldCandidateAfterAnotherKeyIsIgnored() throws {
        _ = try requireBundledKey2TextV4()
        let key = GboardTrialFeature.punctuationStays.defaultsKey, saved = IOSAppGroup.defaults.object(forKey: key)
        defer { if let saved { IOSAppGroup.defaults.set(saved, forKey: key) } else { IOSAppGroup.defaults.removeObject(forKey: key) } }
        trials.setEnabled(.punctuationStays, true)
        let others: [(String, (KeyboardModel) -> Void)] = [
            ("a mark", { $0.press(.punctuation("，")) }),
            ("a key", { $0.press(.char("j")) }),
            ("Backspace", { $0.press(.backspace) }),
        ]
        for trial in [true, false] {
            for isLocked in trial ? [false, true] : [false] {
                for (name, other) in others {
                    let what = "\(name), trial \(trial), locked \(isLocked)"
                    let model = try showThings(trial: trial)
                    if isLocked {
                        model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first { $0.text == "之前的東西" }))
                        KeyboardModel.key2TextEngine.cancelPending()
                        // Keys after the lock: Backspace takes the last of them, not the lock.
                        for ch in "ji3" { model.press(.char(ch)) }
                    }
                    layout()
                    let strip = try strip(), held = try XCTUnwrap(strip.chips.first)
                    let before = model.bridge?.session.buffer, locks = model.bridge?.session.segmentLockCount
                    strip.chipTouchBegan(held)
                    other(model)
                    layout()
                    let keys = try XCTUnwrap(model.bridge?.session.buffer), shown = marked(model)
                    XCTAssertNotEqual(keys, before, what)
                    XCTAssertFalse(keys.isEmpty, what)
                    XCTAssertEqual(model.bridge?.session.segmentLockCount, locks, what)
                    writes = []
                    strip.chipTouchEnded(held, travel: 0)
                    XCTAssertEqual(sends, [], what)
                    XCTAssertEqual(model.bridge?.session.buffer, keys, "\(what): no key is lost")
                    XCTAssertEqual(marked(model), shown, what)
                    // The candidates on screen now work.
                    layout()
                    if let fresh = strip.chips.first(where: { $0.item.accessibilityID?.hasPrefix("candidate-") == true }) {
                        strip.chipTouchBegan(fresh)
                        strip.chipTouchEnded(fresh, travel: 0)
                        XCTAssertFalse(sends.isEmpty, "\(what): the alternate sentence")
                    }
                    window.isHidden = true
                }
            }
        }
    }

    /// Spec 051 Behavior 10: only the model's order changed, not the keys: the held candidate is sent.
    func testTG7HeldCandidateAfterANewOrderIsSent() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        for trial in [true, false] {
            let field = FakeHostField()
            hostField = field
            let model = try showThings(trial: trial)
            layout()
            let strip = try strip()
            let held = try XCTUnwrap(strip.chips.first { $0.item.text == Self.otherThings }), epoch = model.railEpoch
            strip.chipTouchBegan(held)
            _ = model.bridge?.insertGenerated([Self.otherThings, Self.things], ifBuffer: Self.thingsKeys)
            model.update()
            layout()
            XCTAssertEqual(marked(model), Self.otherThings, "trial \(trial)")
            XCTAssertEqual(model.railEpoch, epoch, "trial \(trial)")
            strip.chipTouchEnded(held, travel: 0)
            XCTAssertEqual(field.text, Self.otherThings, "trial \(trial)")
            XCTAssertEqual(field.sends, 1, "trial \(trial)")
            window.isHidden = true
        }
    }

    /// TG7 on the English board: a letter typed beside the held candidate is not lost.
    func testTG7HeldEnglishCandidateAfterALetterIsIgnored() throws {
        _ = try requireBundledKey2TextV4()
        let savedEnglish = settings.enKey2TextEnabled
        settings.enKey2TextEnabled = true
        defer { settings.enKey2TextEnabled = savedEnglish }
        let model = try show(trial: true, keys: "", sentence: "")
        model.switchPage(.english)
        for ch in "hell" { model.typeEnglishCharacter(String(ch)) }
        XCTAssertEqual(model.englishComposition.keys, "hell")
        try wait("candidates") { !model.candidates.isEmpty }
        layout()
        let strip = try strip(), held = try XCTUnwrap(strip.chips.first)
        strip.chipTouchBegan(held)
        model.typeEnglishCharacter("o")
        layout()
        writes = []
        strip.chipTouchEnded(held, travel: 0)
        XCTAssertEqual(sends, [])
        XCTAssertEqual(model.englishComposition.keys, "hello")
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
            XCTAssertEqual(sends, ["insertText"], "sent once")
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

    /// CX2: after a pick the picker stays open, so `⌃` stays too and brings the keys back; with the trial off the pick
    /// closes the grid. Spec 069 SH14: nothing is right of `⌃`: the sentence has the place of `EN`.
    func testCX2CollapseKeyStaysAfterAPick() throws {
        _ = try requireBundledKey2TextV4()
        var frames: [Bool: CGRect] = [:]
        InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { frames[$0] = $1 }
        defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
        let model = try showThings()
        layout()
        let expand = try XCTUnwrap(frames[false])
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(6)
        model.inlineDraft.pick("納")
        XCTAssertTrue(model.inlineDraft.isPicking)
        layout()
        XCTAssertTrue(InlineDraftAnchorBar.showsCollapseKey(model: model, coordinator: model.inlineDraft))
        let collapse = try XCTUnwrap(frames[true])
        XCTAssertEqual(collapse.maxX, 402 - 6, accuracy: 1)
        XCTAssertGreaterThan(collapse.maxX, expand.maxX)
        XCTAssertGreaterThanOrEqual(min(collapse.width, collapse.height), 24)
        model.inlineDraft.showSentenceCandidates()
        XCTAssertFalse(model.candidates.isEmpty, "Spec 069 SH18: the sentences of the rest")
        XCTAssertFalse(model.inlineDraft.isPicking)
        window.isHidden = true

        let off = try showThings(trial: false)
        off.inlineDraft.expand()
        off.inlineDraft.tapGrain(6)
        off.inlineDraft.pick("納")
        XCTAssertFalse(off.inlineDraft.isPicking)
        XCTAssertEqual(marked(off), "之前的東西在納沒有上線")
        XCTAssertTrue(sends.isEmpty)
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
        writes = []
        model.inlineDraft.pick("髮")
        XCTAssertEqual(writes, ["insertText"])
        XCTAssertEqual(field.text, "前文沒但髮")
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)
        model.finishInlineRecompute(["辦法"], for: request)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(field.text, "前文沒但髮", "a late result writes nothing")
        XCTAssertEqual(writes, ["insertText"])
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

    /// CX3: B's identifier is gone for a moment while the only character of the draft is deleted. `emptied`: the trial then.
    /// Off: 「刪除」 of the grid takes the character. On: it takes the keys one by one (Spec 069 SH16), and Backspace the
    /// rest once the syllable is not complete and the picker is closed.
    private func showEmptiedDraft(in b: FakeHostField, emptied isOn: Bool) throws -> KeyboardModel {
        hostField = b
        let model = try show(trial: isOn, keys: "jo3", sentence: "")
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(0)
        XCTAssertEqual(model.inlineDraft.selectedIndex, 0)
        b.id = nil
        for left in isOn ? ["jo", "j", ""] : [""] {
            if model.inlineDraft.isPicking { model.inlineDraft.deleteSelected() } else { model.press(.backspace) }
            // Without an identifier a key of the keyboard waits for a moment.
            try wait("「\(left)」") { model.bridge?.session.buffer == left }
        }
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertTrue(model.inlineDraft.picker.header.isEmpty && model.inlineDraft.grid.isEmpty && model.lockedText == nil)
        XCTAssertEqual(b.sends, 0)
        trials.setEnabled(.segmentPrefixCommit, true)
        model.appeared()
        XCTAssertTrue(model.isTrialEnabled(.segmentPrefixCommit))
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
        for isOn in [false, true] {
            let what = "emptied with the trial \(isOn)", b = FakeHostField(), a = FakeHostField()
            let model = try showEmptiedDraft(in: b, emptied: isOn)
            let bWrites = b.writes
            vc.hostProxyForTesting = a
            model.hostChanged()
            try typeMei(model)
            model.inlineDraft.pick("髮")
            XCTAssertEqual(a.text, "沒辦髮", what)
            XCTAssertEqual(a.sends, 1, what)
            XCTAssertEqual(b.writes, bWrites, what)
            XCTAssertEqual(b.sends, 0, what)
            window.isHidden = true
        }
    }

    /// CX3: the next draft began in a field without an identifier; back in B, whose identifier the emptied draft had,
    /// nothing is written or sent.
    func testCX3TheDraftAfterAnEmptiedOneIsNotSentIntoTheOldField() throws {
        _ = try requireBundledKey2TextV4()
        defer { hostField = nil }
        for isOn in [false, true] {
            let what = "emptied with the trial \(isOn)", b = FakeHostField(), id = b.id, a = FakeHostField(id: nil)
            let model = try showEmptiedDraft(in: b, emptied: isOn)
            vc.hostProxyForTesting = a
            RunLoop.main.run(until: Date().addingTimeInterval(DraftFocusGate.limit + 0.2))
            try typeMei(model)
            let aText = a.text, bText = b.text, bWrites = b.writes
            b.id = id
            vc.hostProxyForTesting = b
            model.inlineDraft.pick("髮")
            XCTAssertEqual(marked(model), "沒辦法", what)
            XCTAssertEqual(a.text, aText, what)
            XCTAssertEqual(a.sends, 0, what)
            XCTAssertEqual(b.text, bText, what)
            XCTAssertEqual(b.writes, bWrites, what)
            XCTAssertEqual(b.sends, 0, what)
            window.isHidden = true
        }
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
        // The first whole `jo3` from which the next key sends the draft (Spec 043 Behavior 10).
        let full = (CompositionSession.wholeSentenceSendFrom + 2) / 3 * 3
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
        let first = try XCTUnwrap(model.inlineDraft.picker.cells.first { !$0.isPhrase && $0.text != "辦" }).text
        model.inlineDraft.pick(first)
        XCTAssertEqual(marked(model), "沒\(first)法")
        model.press(.enter)
        XCTAssertEqual(sends, ["insertText"], "sent once")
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

    /// LK7: the result needs the identifier the host told before the first key. Without one another field can look the
    /// same: then nothing is written anywhere, also when the result came under a finger in A and the finger left in B.
    /// The pick itself stays. In a field that kept its identifier the same steps write the result.
    func testLK7TheRecomputeNeedsTheIdentifierOfTheFirstKey() throws {
        _ = try requireBundledKey2TextV4()
        let cases: [(String, () -> FakeHostField, (() -> FakeHostField)?)] = [
            ("none, then an empty field with one", { FakeHostField(id: nil) }, { FakeHostField() }),
            ("none in both, the same text before", { FakeHostField("前文", id: nil) }, { FakeHostField("前文", id: nil) }),
            ("none, the same field", { FakeHostField("前文", id: nil) }, nil),
            ("one, then another empty field", { FakeHostField() }, { FakeHostField() }),
            ("the same field with one", { FakeHostField("前文") }, nil),
            ("the same empty field with one", { FakeHostField() }, nil),
        ]
        for (name, first, next) in cases {
            for held in [true, false] {
                let what = "\(name), held \(held)", a = first(), b = next?(), stays = a.id != nil && b == nil
                let (model, request) = try pickInFieldA(a) { model in
                    guard held, let request = model.recomputeForTesting else { return }
                    model.inlineDraft.cellPressChanged(true)
                    model.finishInlineRecompute(["辦法"], for: request)
                }
                let revision = model.bridge?.session.draftRevision
                if let b {
                    a.loseFocus()
                    vc.hostProxyForTesting = b
                }
                let aWrites = a.writes
                if held { model.inlineDraft.cellPressChanged(false) } else { model.finishInlineRecompute(["辦法"], for: request) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                XCTAssertEqual(a.sends + (b?.sends ?? 0), 0, what)
                XCTAssertEqual(b?.writes ?? [], [], what)
                XCTAssertNil(model.recomputeForTesting, what)
                if stays {
                    XCTAssertEqual(marked(model), "沒辦法", what)
                    XCTAssertEqual(a.marked, "沒辦法", what)
                } else {
                    XCTAssertEqual(a.writes, aWrites, what)
                    XCTAssertFalse(marked(model).contains("辦"), what)
                    // A field that has another identifier drops the draft; the others keep it as it was.
                    if a.id == nil {
                        XCTAssertEqual(marked(model), "沒但法", what)
                        XCTAssertEqual(model.bridge?.session.draftRevision, revision, what)
                    }
                }
                window.isHidden = true
            }
        }
    }

    /// LK7: the field became a password field and the host has not told the keyboard yet: nothing is written and the draft
    /// ends, also when the result came under a finger before the field changed.
    func testLK7NothingIsWrittenIntoASecureFieldNotYetReported() throws {
        _ = try requireBundledKey2TextV4()
        for held in [true, false] {
            let field = FakeHostField()
            let (model, request) = try pickInFieldA(field) { model in
                guard held, let request = model.recomputeForTesting else { return }
                model.inlineDraft.cellPressChanged(true)
                model.finishInlineRecompute(["辦法"], for: request)
            }
            let writes = field.writes
            model.secureInputOverrideForTesting = true
            XCTAssertFalse(model.isSecureInput, "not told yet")
            if held { model.inlineDraft.cellPressChanged(false) } else { model.finishInlineRecompute(["辦法"], for: request) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            for told in [false, true] {
                if told { model.hostChanged() }
                XCTAssertEqual(field.writes, writes, "held \(held), told \(told)")
                XCTAssertEqual(field.sends, 0, "held \(held), told \(told)")
                XCTAssertTrue(model.isSecureInput, "held \(held), told \(told)")
                XCTAssertEqual(model.bridge?.session.buffer, "", "held \(held), told \(told)")
                XCTAssertFalse(model.inlineDraft.isPicking, "held \(held), told \(told)")
                XCTAssertNil(model.recomputeForTesting, "held \(held), told \(told)")
            }
            window.isHidden = true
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
        // Before the first recompute returns, the second cell still has the reading of 但.
        XCTAssertTrue(model.inlineDraft.grid.contains { $0.text == "淡" })
        model.inlineDraft.pick("淡")
        let new = try XCTUnwrap(model.recomputeForTesting)
        XCTAssertNotEqual(old, new)
        model.finishInlineRecompute(["蛋法"], for: old)
        XCTAssertEqual(marked(model), "沒淡法")
        try waitForRecompute(model)
        XCTAssertTrue(marked(model).hasPrefix("沒淡"), marked(model))
    }

    /// LK7: a slipped initial can be corrected from the second character's grid after the answer arrives.
    func testLK7PicksTheModelCorrectionAfterItArrives() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showMei(trial: true)
        model.inlineDraft.pick("沒")
        XCTAssertEqual(marked(model), "沒但法")
        XCTAssertEqual(model.inlineDraft.selectedIndex, 1)
        try waitForRecompute(model)
        try wait("辦 in the grid") { model.inlineDraft.grid.contains { $0.text == "辦" } }
        XCTAssertEqual(model.inlineDraft.selectedIndex, 1)
        model.inlineDraft.pick("辦")
        XCTAssertEqual(marked(model), "沒辦法")
        XCTAssertTrue(sends.isEmpty)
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
            XCTAssertEqual(sends, ["insertText"], "sent once")
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
            window.isHidden = true
        }
    }

    // MARK: TG8

    /// TG8: the longest prefix follows the current draft at all four widths. Tapping a different
    /// sentence still sends that exact candidate.
    func testTG8OwnersSentence() throws {
        _ = try requireBundledKey2TextV4()
        let rails = [("e; e; cji6tj reass d042l45k4ek7u vu;4m3", "剛剛活出 reass 看到這個一項羽",
                      ["剛剛活出 reass", "剛剛活出", "剛剛"], "剛剛活出 reass 看到這個一項雨"),
                     ("rup wu0 vu8410 5 c.4dk3u3u fu3fm4bar", "今天下班之後可以一起去 bar",
                      ["今天下班之後", "今天下班", "今天"], "今天下班之後可以一起趣 bar")]
        for (rail, width, trial) in rails.flatMap({ r in [(CGFloat(375), true), (390, true), (402, true), (440, true), (402, false)].map { (r, $0.0, $0.1) } }) {
            let (keys, sentence, words, another) = rail
            let model = try show(trial: trial, width: width, keys: keys, sentence: "")
            _ = model.bridge?.insertGenerated([sentence, another], ifBuffer: model.bridge?.session.key2TextInput ?? "")
            let session = try XCTUnwrap(model.bridge?.session)
            model.keepSpacebarScores([.init(index: InlineDraftToken.tokens(of: words[0]).count, margin: 0)], in: session)
            model.update(railTyping: false)
            XCTAssertEqual(marked(model), sentence)
            layout()
            let strip = try strip()
            let texts = strip.chips.map(\.item.text)
            XCTAssertEqual(texts.first, sentence)
            XCTAssertEqual(texts.filter { $0 == sentence }.count, 1)
            XCTAssertTrue(strip.chips.allSatisfy { !$0.isTagged })
            XCTAssertLessThanOrEqual(strip.chips[0].frame.maxX, strip.bounds.maxX)
            if trial {
                XCTAssertEqual(Array(texts.dropFirst().prefix(3)), [words[0], words[2], String(sentence.prefix(1))])
                let firstPrefix = try XCTUnwrap(strip.chips.dropFirst().first)
                XCTAssertTrue(strip.bounds.intersects(firstPrefix.frame))
                XCTAssertEqual(firstPrefix.drawnText, words[0])
            }
            let alternate = try XCTUnwrap(strip.chips.first { $0.item.text == another })
            XCTAssertEqual(alternate.accessibilityLabel, "送出「\(another)」")
            writes = []
            strip.chipTouchBegan(alternate)
            strip.chipTouchEnded(alternate, travel: 0)
            XCTAssertEqual(sends.count, 1)
            XCTAssertEqual(model.bridge?.session.buffer, "")
            window.isHidden = true
        }
    }

    func testSC8UnframedBackspaceAtTheEndDeletesOneKeyAfterFramedPunctuation() throws {
        _ = try requireBundledKey2TextV4()
        let feature = GboardTrialFeature.punctuationStays
        let previous = IOSAppGroup.defaults.object(forKey: feature.defaultsKey)
        let previousCaret = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.spacebarCorrection.defaultsKey)
        defer {
            IOSAppGroup.defaults.set(previous, forKey: feature.defaultsKey)
            IOSAppGroup.defaults.set(previousCaret, forKey: GboardTrialFeature.spacebarCorrection.defaultsKey)
        }
        trials.setEnabled(feature, true)
        trials.setEnabled(.spacebarCorrection, true)

        for (keys, original, afterSecond) in [
            ("2026", "2026", "202"), ("lunch", "lunch", nil), ("ji3", "我", nil)
        ] as [(String, String, String?)] {
            let field = FakeHostField()
            hostField = field
            let model = try show(trial: false, keys: "", sentence: "")
            let bridge = try XCTUnwrap(model.bridge)
            for key in keys { model.press(.char(key)) }
            _ = bridge.insertGenerated([original], ifBuffer: bridge.session.key2TextInput)
            model.update()
            model.pressPunctuation("。")
            XCTAssertEqual(field.marked, original + "。")
            model.slideDraftCaret(by: 0)
            XCTAssertEqual(model.draftCaret?.isFramed, true)
            model.press(.backspace)
            XCTAssertEqual(field.marked, original)
            XCTAssertNotEqual(model.draftCaret?.isFramed, true)

            model.press(.backspace)

            XCTAssertEqual(bridge.session.buffer, String(keys.dropLast()), original)
            if let afterSecond { XCTAssertEqual(field.marked, afterSecond) }
            XCTAssertNil(model.draftCaret)
            window.isHidden = true
        }
    }

    func testSC21SwitchingSegmentsOffClearsCachedPrefixesBeforeTheNextTap() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showThings()
        let text = marked(model)
        layout()
        let row = try strip()
        let prefix = try XCTUnwrap(row.chips.first { $0.item.accessibilityID?.hasPrefix("segmentPrefix-") == true })
        row.chipTouchBegan(prefix)
        trials.setEnabled(.segmentPrefixCommit, false)
        model.refreshStatus()
        row.chipTouchEnded(prefix, travel: 0)

        XCTAssertFalse(model.railCandidates.contains {
            if case .prefix = $0.action { return true }
            return false
        })
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
        XCTAssertEqual(marked(model), text)
    }

    func testSC18HeldCurrentResultDoesNotReplayReturnInTheNewField() throws {
        _ = try requireBundledKey2TextV4()
        let first = FakeHostField("甲欄"), second = FakeHostField("乙欄", id: nil)
        hostField = first
        let model = try showThings()
        layout()
        let row = try strip()
        let current = try XCTUnwrap(row.chips.first { $0.item.accessibilityID == "currentDraftResult" })
        row.chipTouchBegan(current)
        vc.hostProxyForTesting = second
        row.chipTouchEnded(current, travel: 0)
        second.id = UUID()
        model.hostChanged()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        XCTAssertEqual(second.text, "乙欄")
        XCTAssertTrue(second.writes.isEmpty, "\(second.writes)")
        XCTAssertEqual(second.sends, 0)
    }

    func testSC20LockedPrefixKeepsTheCaretAndTapOnTheUnconfirmedText() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField()
        hostField = field
        let model = try showThings()
        let prefix = try XCTUnwrap(model.segmentPrefixes.first { $0.text == "之前的東西" })
        model.tapSegmentPrefix(prefix)
        XCTAssertEqual(model.lockedText, "之前的東西")
        XCTAssertEqual(model.candidateRailCurrentDraft, "在那沒有上線")
        XCTAssertEqual(field.sends, 0)
        if model.isTrialEnabled(.spacebarCorrection) {
            model.slideDraftCaret(by: -30)
            XCTAssertEqual(model.draftCaret?.position, 5)
            XCTAssertNil(model.draftCaret?.leftIndex)
            model.press(.backspace)
            XCTAssertNil(model.lockedText, "Backspace reopens the confirmed prefix")
            XCTAssertEqual(model.draftCaret?.position, 5, "Backspace does not move the caret")
            XCTAssertEqual(model.draftCaret?.lowerBound, 0)
            XCTAssertEqual(field.marked, Self.things)
            XCTAssertEqual(model.bridge?.session.buffer, Self.thingsKeys)
            XCTAssertEqual(field.sends, 0)
        }
    }

    func testSC20BackspaceAtTheBoundaryOnlyReopensTheLatestSegment() throws {
        _ = try requireBundledKey2TextV4()
        let key = GboardTrialFeature.spacebarCorrection.defaultsKey
        let setting = IOSAppGroup.defaults.object(forKey: key)
        defer { IOSAppGroup.defaults.set(setting, forKey: key) }
        trials.setEnabled(.spacebarCorrection, true)
        let field = FakeHostField()
        hostField = field
        let model = try showThings()
        let first = try XCTUnwrap(model.segmentPrefixes.first { $0.text == "之前的東西" })
        model.tapSegmentPrefix(first)
        let next = try XCTUnwrap(model.segmentPrefixes.first { !$0.replacesFirstCharacter && !$0.tailText.isEmpty })
        model.tapSegmentPrefix(next)
        let session = try XCTUnwrap(model.bridge?.session)
        let reopenedBoundary = session.confirmedDraftPrefixCount
        XCTAssertGreaterThan(reopenedBoundary, 5)
        model.slideDraftCaret(by: -30)
        XCTAssertEqual(model.draftCaret?.position, reopenedBoundary)

        model.press(.backspace)

        XCTAssertEqual(session.confirmedDraftText, first.text)
        XCTAssertEqual(model.draftCaret?.lowerBound, 5)
        XCTAssertEqual(model.draftCaret?.position, reopenedBoundary)
        XCTAssertFalse(model.draftCaret?.isFramed ?? true)
        XCTAssertEqual(field.marked, Self.things)
        XCTAssertEqual(session.buffer, Self.thingsKeys)
        XCTAssertEqual(field.sends, 0)
    }

    func testSC20ReopeningEnglishPrefixKeepsTheCaretAfterItsSeparator() throws {
        _ = try requireBundledKey2TextV4()
        let key = GboardTrialFeature.spacebarCorrection.defaultsKey
        let setting = IOSAppGroup.defaults.object(forKey: key)
        defer { IOSAppGroup.defaults.set(setting, forKey: key) }
        trials.setEnabled(.spacebarCorrection, true)
        let field = FakeHostField()
        hostField = field
        let model = try show(trial: true, keys: "taipo u vu84", sentence: "taipo 一下")
        let prefix = try XCTUnwrap(model.segmentPrefixes.first { $0.text == "taipo" })
        model.tapSegmentPrefix(prefix)
        model.slideDraftCaret(by: -30)
        let selection = field.lastMarkedSelection
        XCTAssertEqual(selection, NSRange(location: 6, length: 0))

        model.press(.backspace)

        XCTAssertEqual(model.draftCaret?.position, 1)
        XCTAssertEqual(model.draftCaret?.lowerBound, 0)
        XCTAssertEqual(field.lastMarkedSelection, selection)
        XCTAssertEqual(field.marked, "taipo 一下")
        XCTAssertEqual(field.sends, 0)
    }

    func testSC21PauseShowsTheLongModelSentenceAndConfirmationSendsItOnce() throws {
        _ = try requireBundledKey2TextV4()
        let keys = "rup wu0 wu0 fu4cp3cl3ji3ap7vu84j3ul41j6ul4u fu3fm4ej/ m06y.3y.3"
        let expected = "今天天氣很好我們下午要不要一起去公園走走"
        let field = FakeHostField()
        hostField = field
        let model = try show(trial: true, keys: "", sentence: "")
        for key in keys { model.press(key == " " ? .space : .char(key)) }

        try wait("model result for the long draft") {
            model.bridge?.session.hasGeneratedForCurrentBuffer == true
        }
        XCTAssertEqual(field.marked, expected)
        XCTAssertEqual(model.railCandidates.first?.text, expected)
        XCTAssertEqual(field.sends, 0)

        model.press(.enter)
        XCTAssertEqual(field.text, expected)
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(field.sends, 1)
    }

    func testSC21PauseUpdatesTheHostAndRejectsCaretReplacementAndFieldChanges() throws {
        _ = try requireBundledKey2TextV4()
        let key = GboardTrialFeature.spacebarCorrection.defaultsKey
        let saved = IOSAppGroup.defaults.object(forKey: key)
        defer { IOSAppGroup.defaults.set(saved, forKey: key) }
        trials.setEnabled(.spacebarCorrection, true)
        let field = FakeHostField()
        hostField = field
        let keys = "e; y94 xj4 g;4"
        let model = try show(trial: true, keys: keys, sentence: "剛在陸上")
        let answer = IOSKey2TextConversion(keys: keys, candidates: [.init(text: "剛在路上", score: 0)],
                                           latencyMs: 0, footprintMiB: 0, beamSize: 1)
        let origin = try XCTUnwrap(model.currentDraftTapOrigin)

        model.applyPauseConversion(answer, from: origin)

        XCTAssertEqual(field.marked, "剛在路上")
        XCTAssertEqual(model.railCandidates.first?.text, field.marked)
        let newer = try XCTUnwrap(model.currentDraftTapOrigin)
        let alternate = IOSKey2TextConversion(keys: keys, candidates: [.init(text: "剛在陸上", score: 0)],
                                              latencyMs: 0, footprintMiB: 0, beamSize: 1)
        model.slideDraftCaret(by: -1)
        XCTAssertEqual(model.draftCaret?.isFramed, true)
        model.applyPauseConversion(alternate, from: newer)
        XCTAssertEqual(field.marked, "剛在路上")

        model.press(.char("m"))
        XCTAssertEqual(model.bridge?.session.isDraftRetyping, true)
        let retyping = field.marked
        model.applyPauseConversion(alternate, from: newer)
        XCTAssertEqual(field.marked, retyping)

        model.cancelDraftReplacement()
        model.press(.space)
        XCTAssertEqual(field.marked, "剛在路上")
        let beforeSwitch = try XCTUnwrap(model.currentDraftTapOrigin)
        let second = FakeHostField("乙欄")
        vc.hostProxyForTesting = second
        model.applyPauseConversion(alternate, from: beforeSwitch)
        model.hostChanged()
        XCTAssertEqual(second.text, "乙欄")
        XCTAssertTrue(second.writes.isEmpty)
    }

    func testSC21FastAndSlowTypingHaveTheSameSettledCandidates() throws {
        _ = try requireBundledKey2TextV4()
        let opening = "rup wu0 "
        let keys = opening + "wu0 fu4cp3cl3ji3ap7vu84j3ul41j6ul4u fu3fm4ej/ m06y.3y.3"
        let text = "今天天氣很好我們下午要不要一起去公園走走"
        let cut = "今天天氣很好我們下午要不要一起去"
        let alternative = "今天天氣很好我們下午要不要一起去宮原走走"
        let margins: [Float] = text.indices.map { text.distance(from: text.startIndex, to: $0) == cut.count ? 0 : 1 }
        let final = IOSKey2TextConversion(
            keys: keys, candidates: [.init(text: text, score: 0, characterMargins: margins),
                                     .init(text: alternative, score: -1)],
            latencyMs: 0, footprintMiB: 0, beamSize: 2
        )
        let firstField = FakeHostField()
        hostField = firstField
        let model = try show(trial: true, keys: "", sentence: "")

        func type(_ keys: String) {
            for key in keys { model.press(key == " " ? .space : .char(key)) }
            model.pendingPauseForTesting?.cancel()
        }
        func answer(_ conversion: IOSKey2TextConversion) throws {
            model.applyPauseConversion(conversion, from: try XCTUnwrap(model.currentDraftTapOrigin))
        }
        func checkSettled(in field: FakeHostField) -> [String] {
            let chips = model.railCandidates.map(\.text)
            XCTAssertEqual(field.marked, text)
            XCTAssertEqual(Array(chips.prefix(4)), [text, cut, "今天", "今"])
            XCTAssertEqual(chips.last, alternative)
            return chips
        }

        type(opening)
        let early = IOSKey2TextConversion(keys: opening, candidates: [.init(text: "今天", score: 0)],
                                          latencyMs: 0, footprintMiB: 0, beamSize: 1)
        try answer(early)
        var previous = model.railCandidates.dropFirst().map(\.text)
        XCTAssertTrue(previous.contains("今"))
        for key in keys.dropFirst(opening.count) {
            type(String(key))
            let current = model.railCandidates.dropFirst().map(\.text)
            XCTAssertEqual(current, previous.filter(current.contains), "a key can only remove stale candidates")
            XCTAssertEqual(model.railCandidates.first?.text, firstField.marked)
            previous = current
        }
        try answer(final)
        let slow = checkSettled(in: firstField)

        model.press(.enter)
        let secondField = FakeHostField()
        vc.hostProxyForTesting = secondField
        model.hostChanged()
        type(keys)
        try answer(final)
        XCTAssertEqual(checkSettled(in: secondField), slow)
        model.update()
        XCTAssertEqual(model.railCandidates.map(\.text), slow)
    }

    func testSC18CurrentDraftChipConfirmsOnce() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        hostField = field
        let model = try show(trial: true)
        try lockFirst(model)
        let late = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        KeyboardModel.key2TextEngine.cancelPending()
        layout()
        let strip = try strip()
        let result = try XCTUnwrap(strip.chips.first)
        XCTAssertEqual(result.item.accessibilityID, "currentDraftResult")
        XCTAssertEqual(result.item.text, "志偉")
        let text = marked(model)
        writes = []
        strip.chipTouchBegan(result)
        strip.chipTouchEnded(result, travel: 0)
        model.applyForcedDecode(["智偉"], for: late)
        XCTAssertEqual(writes, ["insertText"])
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertEqual(field.text, "前文" + text)
        XCTAssertEqual(field.marked, "")
    }

    func testSC25FinalSegmentHomophoneSendsWithoutMarking() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        hostField = field
        let model = try show(trial: true)
        try lockFirst(model)
        let first = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        KeyboardModel.key2TextEngine.cancelPending()
        model.applyForcedDecode(["志偉"], for: first)
        let prefix = try XCTUnwrap(model.segmentPrefixes.first { $0.text == "志" })
        model.tapSegmentPrefix(prefix)
        let late = try XCTUnwrap(model.bridge?.session.segmentForcedDecodeRequest)
        KeyboardModel.key2TextEngine.cancelPending()
        let last = try XCTUnwrap(model.segmentPrefixes.first { $0.tailText.isEmpty && $0.replacesFirstCharacter })
        XCTAssertNotEqual(last.text, "偉")
        writes = []
        model.tapSegmentPrefix(last)
        XCTAssertEqual(writes, ["insertText"])
        model.applyForcedDecode(["尾"], for: late)
        XCTAssertEqual(writes, ["insertText"])
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertEqual(field.text, "前文我朋友黃志" + last.text)
        XCTAssertEqual(field.marked, "")
    }

    func testSC25ReturnAfterReplacingOrFlickingOnlyInserts() throws {
        _ = try requireBundledKey2TextV4()
        let setting = GboardTrialFeature.spacebarCorrection.defaultsKey
        let saved = IOSAppGroup.defaults.object(forKey: setting)
        defer { IOSAppGroup.defaults.set(saved, forKey: setting) }
        IOSAppGroup.defaults.set(true, forKey: setting)
        for replace in [false, true] {
            let field = FakeHostField("前文")
            hostField = field
            let model = try show(trial: true, keys: "e; y94 xj4 g;4", sentence: "剛在陸上")
            let session = try XCTUnwrap(model.bridge?.session)
            model.keepSpacebarScores([.init(index: 2, margin: 0)], in: session)
            if replace {
                model.flickSpacebar(.left)
                model.press(.char("2"))
                XCTAssertTrue(session.isDraftRetyping)
            } else {
                model.flickSpacebar(.up)
                XCTAssertEqual(field.marked, "剛在路上")
            }
            let displayed = field.marked
            writes = []
            model.pressDirectReturn()
            XCTAssertEqual(writes, ["insertText"])
            XCTAssertEqual(field.text, "前文" + displayed)
            XCTAssertEqual(field.marked, "")
        }
    }

    func testSC25PunctuationAndEnglishSwitchOnlyInsert() throws {
        _ = try requireBundledKey2TextV4()
        let setting = GboardTrialFeature.punctuationStays.defaultsKey
        let saved = IOSAppGroup.defaults.object(forKey: setting)
        defer { IOSAppGroup.defaults.set(saved, forKey: setting) }
        IOSAppGroup.defaults.set(false, forKey: setting)
        for punctuate in [false, true] {
            let field = FakeHostField("前文")
            hostField = field
            let model = try show(trial: true, keys: "ji3", sentence: "我")
            writes = []
            if punctuate {
                model.pressPunctuation("。")
            } else {
                model.switchPage(.english)
            }
            XCTAssertEqual(writes, ["insertText"])
            XCTAssertEqual(field.text, punctuate ? "前文我。" : "前文我")
            XCTAssertEqual(field.marked, "")
        }
    }

    func testSC25ReturnWaitsForTheUnconvertedTailWithoutMarking() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        hostField = field
        let model = try show(trial: true, keys: "", sentence: "")
        for key in "ji3q/6u.3q" { model.press(.char(key)) }
        KeyboardModel.key2TextEngine.cancelPending()
        let request = try XCTUnwrap(model.bridge?.session.draftCompletionRequest)
        var waits = 0
        model.modelWaitEndedForTesting = { waits += 1 }
        writes = []
        model.pressDirectReturn()
        XCTAssertEqual(waits, 1)
        XCTAssertEqual(writes, ["insertText"])
        XCTAssertTrue(field.text.hasPrefix("前文" + request.prefix))
        XCTAssertEqual(field.marked, "")
    }

    func testSC22RecentCharacterKeyTurnsAFlickIntoSpace() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showThings()
        let session = try XCTUnwrap(model.bridge?.session)
        let original = session.buffer
        model.lastDraftCharacterKeyAt = 10
        for direction in SpacebarFlickDirection.allCases {
            XCTAssertFalse(model.handleSpacebarShortFlick(direction, now: 10.39))
            XCTAssertNil(model.draftCaret)
            XCTAssertEqual(session.buffer, original)
        }
        model.press(.space)
        XCTAssertEqual(session.buffer, original + " ")
        XCTAssertEqual(model.lastDraftCharacterKeyAt, 10)
        XCTAssertTrue(model.handleSpacebarShortFlick(.left, now: 10.41))
        XCTAssertNotNil(model.draftCaret)
    }

    func testSC24LastHomophoneCommitsTheWholeDraftOnce() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField()
        hostField = field
        let model = try show(trial: true, keys: "cj;6", sentence: "黃")
        let homophone = try XCTUnwrap(model.segmentPrefixes.first(where: \.replacesFirstCharacter))
        XCTAssertEqual(homophone.tailText, "")
        model.tapSegmentPrefix(homophone)
        XCTAssertEqual(field.text, homophone.text)
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(model.bridge?.session.buffer, "")
        model.press(.backspace)
        XCTAssertEqual(field.text, "")
        XCTAssertEqual(field.sends, 1)
    }

    /// TG6: with the trial off there is no prefix word, no lock, no forced decode, and the
    /// rail is the sentences in the model's order with the old tap handling.
    func testTG6TrialOffIsTheOrdinaryKeyboard() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showThings(trial: false)
        XCTAssertEqual(model.segmentPrefixes, [])
        XCTAssertEqual(model.bridge?.session.hasSegmentLock, false)
        XCTAssertFalse(model.inlineDraft.keepsPickerOpen())
        XCTAssertNil(model.bridge?.session.segmentForcedDecodeRequest)
        layout()
        let strip = try strip()
        XCTAssertTrue(strip.bindsTapAtPress)
        // Spec 072: once both model results arrive, the settled rail drops the interim rule-engine guess.
        XCTAssertEqual(strip.chips.map(\.item.text), [Self.things, Self.otherThings])
        XCTAssertTrue(strip.chips.allSatisfy { $0.item.tag == nil && !$0.isTagged })
        XCTAssertNil(model.lockedText)
    }

    // MARK: Spec 069

    /// 「之前的東西在那沒有上線」, and 「…上限」 as the second sentence.
    private static let thingsKeys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04"
    private static let things = "之前的東西在那沒有上線", otherThings = "之前的東西在那沒有上限"

    private func showThings(trial: Bool = true, width: CGFloat = 402) throws -> KeyboardModel {
        let model = try show(trial: trial, width: width, keys: Self.thingsKeys, sentence: "")
        _ = model.bridge?.insertGenerated([Self.things, Self.otherThings], ifBuffer: Self.thingsKeys)
        if trial, let session = model.bridge?.session {
            model.keepSpacebarScores([.init(index: 5, margin: 0)], in: session)
        }
        model.update(railTyping: false)
        XCTAssertEqual(marked(model), Self.things)
        writes = []
        return model
    }

    /// SH11: `⌄`, a phrase, a jump to the end, the last character: the host has the whole sentence as marked text all
    /// the time and gets it once.
    func testSH11APhraseAJumpAndTheEnd() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        hostField = field
        defer { hostField = nil }
        let model = try showThings()
        model.inlineDraft.expand()
        model.inlineDraft.pick("之前的東西", epoch: model.inlineDraft.gridEpoch)
        XCTAssertEqual(field.marked, Self.things)
        XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "在")
        XCTAssertEqual(model.lockedText, "之前的東西")
        model.inlineDraft.tapGrain(10)
        XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "線")
        XCTAssertEqual(field.marked, Self.things)
        XCTAssertEqual(sends, [])
        model.inlineDraft.pick("限", epoch: model.inlineDraft.gridEpoch)
        XCTAssertEqual(field.text, "前文" + Self.otherThings)
        XCTAssertEqual(field.sends, 1)
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertNil(model.lockedText)
    }

    /// CR6, SH19 on the keyboard, on four widths: 之前的東西 is locked: the first chip shows the end of the sentence, and `⌄`
    /// opens 在. The end of the sentence still shows after a pick.
    func testCR6TheLockedRailAndExpand() throws {
        _ = try requireBundledKey2TextV4()
        for width in [375, 390, 402, 440] as [CGFloat] {
            let model = try show(trial: true, width: width, keys: Self.thingsKeys, sentence: "")
            _ = model.bridge?.insertGenerated([Self.things, Self.otherThings], ifBuffer: Self.thingsKeys)
            let session = try XCTUnwrap(model.bridge?.session)
            model.keepSpacebarScores([.init(index: 5, margin: 0)], in: session)
            model.update(railTyping: false)
            model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first { $0.text == "之前的東西" }))
            KeyboardModel.key2TextEngine.cancelPending()
            func assertTheEndShows(_ what: String) throws {
                layout()
                let strip = try strip(), first = strip.chips[0]
                print("[IOS_069_CR6] keyboard \(width) \(what): \(strip.chips.map(\.drawnText)) \(strip.chips.map(\.frame)) in \(strip.bounds)")
                let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let attachment = XCTAttachment(image: picture)
                attachment.name = "cr6-\(Int(width))-\(what)"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTAssertTrue(first.drawnText.hasSuffix(String(first.item.text.suffix(2))), "\(width), \(what): \(first.drawnText)")
                XCTAssertLessThanOrEqual(first.frame.maxX, strip.bounds.maxX, "\(width), \(what)")
            }
            XCTAssertEqual(model.lockedText, "之前的東西")
            var expand = CGRect.zero
            InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { if !$0 { expand = $1 } }
            defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
            try assertTheEndShows("locked")
            model.inlineDraft.expand()
            XCTAssertEqual(model.inlineDraft.selectedIndex, 5, "在")
            model.inlineDraft.pick(try XCTUnwrap(model.inlineDraft.selectedGrain).text)
            model.inlineDraft.showSentenceCandidates()
            XCTAssertTrue(model.inlineDraft.canUndo)
            try assertTheEndShows("picked")
            let candidates = try strip()
            XCTAssertLessThanOrEqual(candidates.convert(candidates.bounds, to: nil).maxX, expand.minX, "\(width)")
            model.inlineDraft.expand()
            XCTAssertEqual(model.inlineDraft.selectedIndex, 6)
            XCTAssertEqual(sends, [])
            window.isHidden = true
        }
    }

    /// SH20: the phone turns while the picker is open: the same place, page and list, the top starts at a character and
    /// shows the open one, and the next pick is written once.
    func testSH20TurningThePhoneKeepsThePicker() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField()
        hostField = field
        defer { hostField = nil }
        let model = try showThings()
        model.inlineDraft.expand()
        model.inlineDraft.pick("之前的東西")
        KeyboardModel.key2TextEngine.cancelPending()
        // Keep the grid data fixed while testing the layout change.
        model.inlineDraft.askNext = { _, _ in }
        // 線 has more characters than one page.
        model.inlineDraft.tapGrain(10)
        model.inlineDraft.turnPage(by: 1)
        XCTAssertEqual(model.inlineDraft.picker.pageIndex, 1)
        let epoch = model.inlineDraft.gridEpoch, cells = model.inlineDraft.grid, rows = model.inlineDraft.rows
        func header(_ view: UIView) -> DraftGrainScrollView? { (view as? DraftGrainScrollView) ?? view.subviews.lazy.compactMap(header).first }
        for (what, size) in [("landscape", CGSize(width: 874, height: 402)), ("portrait", CGSize(width: 402, height: 874))] {
            window.frame = CGRect(origin: .zero, size: size)
            layout()
            XCTAssertTrue(model.inlineDraft.isPicking, what)
            XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "線", what)
            XCTAssertEqual(model.inlineDraft.picker.pageIndex, 1, what)
            XCTAssertEqual(model.inlineDraft.gridEpoch, epoch, what)
            XCTAssertEqual(model.inlineDraft.grid, cells, what)
            XCTAssertEqual(model.inlineDraft.rows, rows, what)
            let top = try XCTUnwrap(header(vc.view), what)
            XCTAssertEqual(top.grains.map(\.token.text).joined(), Self.things, what)
            XCTAssertTrue(top.grains[10].isDrawn && top.grains[10].isSelectedGrain, what)
            XCTAssertTrue(top.grains.contains { abs($0.frame.minX - top.contentOffset.x) < 0.5 }, what)
            if size.width > 800 { XCTAssertTrue(top.grains.allSatisfy(\.isDrawn), "all of it fits") }
            XCTAssertEqual(field.marked, Self.things, what)
        }
        XCTAssertEqual(field.sends, 0)
        model.inlineDraft.tapGrain(9)
        model.inlineDraft.pick("上限", epoch: model.inlineDraft.gridEpoch)
        XCTAssertEqual(field.text, Self.otherThings)
        XCTAssertEqual(field.sends, 1)
    }

    /// SH17: 「刪除」 of the picker and Backspace take the same steps back; the host's text and the keys stay until none is left.
    func testSH17BothDeleteKeysStepBack() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showThings()
        model.inlineDraft.expand()
        model.inlineDraft.pick("之前的")
        model.inlineDraft.pick("東西")
        XCTAssertEqual(model.lockedText, "之前的東西")
        model.inlineDraft.deleteSelected()
        XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "東")
        XCTAssertEqual(model.lockedText, "之前的")
        model.inlineDraft.showSentenceCandidates()
        model.press(.backspace)
        XCTAssertNil(model.lockedText)
        XCTAssertEqual(marked(model), Self.things)
        XCTAssertEqual(model.bridge?.session.buffer, Self.thingsKeys)
        XCTAssertEqual(sends, [])
        model.press(.backspace)
        XCTAssertEqual(model.bridge?.session.buffer, String(Self.thingsKeys.dropLast()))
    }

    /// SH9, SH18, TG7: a lock, a pick, a step back and the text decoded again each make a chip pressed before them dead.
    /// The result of the recompute is the draft and the first chip; the old text stays offered.
    func testSH18EveryChangeEndsTheOldRail() throws {
        _ = try requireBundledKey2TextV4()
        let model = try showThings()
        var epoch = model.railEpoch
        func assertNewer(_ what: String) {
            XCTAssertGreaterThan(model.railEpoch, epoch, what)
            epoch = model.railEpoch
        }
        let session = try XCTUnwrap(model.bridge?.session)
        model.keepSpacebarScores([.init(index: 3, margin: 0)], in: session)
        model.update(railTyping: false)
        model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first { $0.text == "之前的" }))
        assertNewer("a lock")
        model.press(.backspace)
        assertNewer("Backspace")
        model.inlineDraft.expand()
        model.inlineDraft.pick("之前的東西")
        assertNewer("a pick")
        let request = try XCTUnwrap(model.recomputeForTesting)
        KeyboardModel.key2TextEngine.cancelPending()
        model.finishInlineRecompute(["在那沒有上限"], for: request)
        assertNewer("the text decoded again")
        XCTAssertEqual(marked(model), Self.otherThings)
        model.inlineDraft.showSentenceCandidates()
        XCTAssertFalse(model.railCandidates.contains { $0.text == "在那沒有上限" && $0.action != .currentDraft })
        XCTAssertTrue(model.candidates.contains("在那沒有上線"))
        XCTAssertTrue(model.segmentPrefixes.contains { $0.text.hasPrefix("在") }, "prefix words of the rest")
        layout()
        let held = try XCTUnwrap(strip().chips.first)
        try strip().chipTouchBegan(held)
        model.press(.backspace)
        assertNewer("a step back")
        writes = []
        try strip().chipTouchEnded(held, travel: 0)
        XCTAssertEqual(sends, [])
        XCTAssertEqual(marked(model), Self.things, "the pick and what came of it are gone")
        XCTAssertEqual(model.bridge?.session.buffer, Self.thingsKeys)
    }

    /// Spec 071 Behavior 8 with both switches on: after a mark the rail offers the last clause, also when the pick was
    /// before the mark, and a tap sends the whole sentence once.
    func testSH18WithTheMarkSwitchOn() throws {
        _ = try requireBundledKey2TextV4()
        let key = GboardTrialFeature.punctuationStays.defaultsKey, saved = IOSAppGroup.defaults.object(forKey: key)
        defer { if let saved { IOSAppGroup.defaults.set(saved, forKey: key) } else { IOSAppGroup.defaults.removeObject(forKey: key) } }
        trials.setEnabled(.punctuationStays, true)
        let field = FakeHostField()
        hostField = field
        defer { hostField = nil }
        let model = try showThings()
        model.press(.punctuation("，"))
        for ch in "ji3" { model.press(.char(ch)) }
        _ = model.bridge?.insertGenerated(["我"], ifBuffer: "ji3")
        model.update()
        XCTAssertEqual(field.marked, Self.things + "，我")
        model.inlineDraft.expand()
        model.inlineDraft.openGridForTesting(0)
        model.inlineDraft.pick("之前的東西")
        model.inlineDraft.showSentenceCandidates()
        XCTAssertEqual(model.lockedText, "之前的東西")
        XCTAssertEqual(model.candidates.first, "我")
        XCTAssertEqual(field.sends, 0)
        model.tapCandidate(snapshotIndex: 0, text: "我")
        XCTAssertEqual(field.text, Self.things + "，我")
        XCTAssertEqual(field.sends, 1)
    }
}
