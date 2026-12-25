import Foundation
@testable import Taipo
@testable import TaipoIME
@testable import TaipoIOSShared
import UIKit
import XCTest

/// Spec 065 DF16, Item #376: the keyboard takes every key, and no text shows up in the field. The real keyboard
/// controller and model run on fake host fields. Only fixed test keys are typed.
@MainActor
final class IOSKeyboardNoTextTests: XCTestCase {
    /// A field whose calls return as usual and that never shows anything. It keeps its identifier.
    private final class SilentField: FakeHostField {
        private(set) var calls: [String] = []
        override func setMarkedText(_ text: String, selectedRange: NSRange) { calls.append("mark") }
        override func insertText(_ text: String) { calls.append("insert") }
        override func deleteBackward() { calls.append("delete") }
        override func unmarkText() { calls.append("unmark") }
    }

    private var windows: [UIWindow] = []
    private let settings = IOSKey2TextSettings()
    private var saved: (key2Text: Bool, english: Bool, developer: Bool, trials: [(String, Any?)])!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        let trials = [GboardTrialFeature.segmentPrefixCommit, .punctuationStays].map(\.defaultsKey)
        saved = (settings.key2textEnabled, settings.enKey2TextEnabled, settings.developerModeEnabled,
                 trials.map { ($0, IOSAppGroup.defaults.object(forKey: $0)) })
        trials.forEach { IOSAppGroup.defaults.set(false, forKey: $0) }
        // The rule engine alone: no late answer changes the text between two checks.
        settings.key2textEnabled = false
        settings.enKey2TextEnabled = true
        settings.developerModeEnabled = true
    }

    override func tearDown() async throws {
        for window in windows {
            window.rootViewController = nil
            window.isHidden = true
        }
        windows = []
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.key2textEnabled = saved.key2Text
        settings.enKey2TextEnabled = saved.english
        settings.developerModeEnabled = saved.developer
        for (key, value) in saved.trials { IOSAppGroup.defaults.set(value, forKey: key) }
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func appear(_ vc: KeyboardViewController, _ isAppearing: Bool) {
        vc.beginAppearanceTransition(isAppearing, animated: false)
        vc.endAppearanceTransition()
    }

    private func show(_ field: FakeHostField, page: KeyboardPage = .zhuyin) throws -> (vc: KeyboardViewController, model: KeyboardModel) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        windows.append(window)
        vc.loadViewIfNeeded()
        appear(vc, true)
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.switchPage(page)
        return (vc, model)
    }

    private func type(_ keys: String, _ model: KeyboardModel) { for key in keys { model.press(.char(key)) } }

    /// The proxy no longer has a field: no identifier, for longer than the keyboard waits. Its writes go nowhere.
    private func loseField(_ vc: KeyboardViewController, _ model: KeyboardModel) -> FakeHostField {
        let nowhere = FakeHostField(id: nil)
        vc.hostProxyForTesting = nowhere
        model.hostChanged()
        run(DraftFocusGate.limit + 0.1)
        return nowhere
    }

    private func recorded(_ event: IOSInputPipelineEvent) -> Int {
        IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[event.rawValue] ?? 0
    }

    // MARK: - The proxy has no field, the keyboard still takes keys

    private static let sends: [(name: String, act: (KeyboardModel) -> Void)] = [
        ("Enter", { $0.press(.enter) }),
        ("the return key", { $0.pressDirectReturn() }),
        ("punctuation", { $0.pressPunctuation("，") }),
        ("a symbol", { $0.insertDirect("1") }),
        ("a candidate by number", { $0.tap(0) }),
        ("a candidate by text", { $0.tapCandidate(snapshotIndex: 0, text: $0.candidates.first ?? "") }),
        ("the current draft", { $0.tapCurrentDraft(from: $0.currentDraftTapOrigin) }),
    ]

    /// The keys go on into the draft and the candidates change. Sending it there would only delete it.
    func testDF16_aDraftIsNotSentWhereNoFieldIsKnown() throws {
        for (name, send) in Self.sends {
            let a = FakeHostField("前文"), (vc, model) = try show(a)
            type("ji3", model)
            XCTAssertFalse(a.marked.isEmpty, "\(name): positive control: the field shows the draft")
            let nowhere = loseField(vc, model)
            type("ji3", model)
            let keys = try XCTUnwrap(model.bridge?.session.buffer)
            XCTAssertEqual(keys, "ji3ji3", "\(name): the keyboard takes the keys")
            XCTAssertFalse(model.candidates.isEmpty, "\(name): and shows candidates")

            for _ in 0 ..< 2 { send(model) }
            XCTAssertEqual(model.bridge?.session.buffer, keys, "\(name): what was typed is still there")
            XCTAssertTrue(model.isComposing && !model.candidates.isEmpty, name)
            XCTAssertEqual(nowhere.sends, 0, "\(name): nothing was sent to no field")

            // The same field again: it shows the whole draft, and one more send puts it in once.
            vc.hostProxyForTesting = a
            model.hostChanged()
            let draft = try XCTUnwrap(model.bridge?.session.markedText)
            XCTAssertEqual(a.marked, draft, "\(name): shown at the caret again")
            XCTAssertEqual(a.sends, 0, "\(name): it does not send itself")
            model.press(.enter)
            XCTAssertEqual(a.text, "前文" + draft, name)
            XCTAssertEqual(a.sends, 1, name)
            appear(vc, false)
        }
    }

    /// The field that comes back is another one: it gets nothing of the draft, also after a refused send.
    func testDF16_aRefusedSendDoesNotGoIntoAnotherField() throws {
        for (name, send) in Self.sends {
            let a = FakeHostField("前文"), b = FakeHostField(), (vc, model) = try show(a)
            type("ji3", model)
            _ = loseField(vc, model)
            type("ji3", model)
            send(model)
            vc.hostProxyForTesting = b
            model.hostChanged()
            run(0.3)
            XCTAssertEqual(b.writes, [], name)
            type("ji3", model)
            XCTAssertEqual(model.bridge?.session.buffer, "ji3", name)
            appear(vc, false)
        }
    }

    /// The field is fine and shows every key; only its identifier is away, longer than the 1.6 s once measured. Nothing is sent
    /// meanwhile. As soon as it is back, reported or not, the first send goes through once, and so does the next draft.
    func testDF16_aFieldThatOnlyLostItsIdentifierTakesTheDraftWhenItIsBack() throws {
        for (index, (name, send)) in Self.sends.enumerated() {
            for isReported in [true, false] {
                let what = "\(name), reported \(isReported)"
                let a = FakeHostField("前文"), id = a.id, (vc, model) = try show(a)
                type("ji3", model)
                a.id = nil
                model.hostChanged()
                run(index == 0 ? 1.8 : DraftFocusGate.limit + 0.1)
                type("ji3", model)
                let draft = try XCTUnwrap(model.bridge?.session.markedText)
                XCTAssertEqual(a.marked, draft, "\(what): positive control: the field still shows the keys")
                for _ in 0 ..< 2 { send(model) }
                XCTAssertEqual(a.sends, 0, what)
                XCTAssertEqual(a.text, "前文" + draft, "\(what): nothing disappears")
                a.id = id
                if isReported { model.hostChanged() }
                send(model)
                XCTAssertEqual(model.bridge?.session.buffer, "", "\(what): sent")
                XCTAssertEqual(a.text, "前文" + draft + (["a symbol": "1", "punctuation": "，"][name] ?? ""), "\(what): once")
                XCTAssertEqual(a.marked, "", what)
                let sent = a.text
                type("ji3", model)
                let next = try XCTUnwrap(model.bridge?.session.markedText)
                model.press(.enter)
                XCTAssertEqual(a.text, sent + next, "\(what): the next draft")
                appear(vc, false)
            }
        }
    }

    /// Another page ends the draft too. While it cannot be sent the page stays; back in the field the change sends it once.
    func testDF18_thePageStaysWhileTheDraftCannotBeSent() throws {
        for page in [KeyboardPage.symbols1, .english] {
            let a = FakeHostField("前文"), (vc, model) = try show(a)
            type("ji3", model)
            let nowhere = loseField(vc, model)
            model.switchPage(page)
            XCTAssertEqual(model.activePage, .zhuyin)
            type("ji3", model)
            XCTAssertEqual(model.bridge?.session.buffer, "ji3ji3")
            XCTAssertEqual(nowhere.sends, 0)
            vc.hostProxyForTesting = a
            model.hostChanged()
            let draft = try XCTUnwrap(model.bridge?.session.markedText)
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page)
            XCTAssertEqual(a.text, "前文" + draft)
            XCTAssertEqual(a.sends, 1)
            appear(vc, false)
        }
    }

    /// The English draft, and 「注」 while its field is away, before and after the wait: ✓ sends the English text, no line break.
    func testDF18_anEnglishDraftDoesNotTurnIntoALineBreak() throws {
        _ = try requireBundledKey2TextV4()
        settings.key2textEnabled = true
        for waits in [false, true] {
            let a = FakeHostField(), id = a.id, (vc, model) = try show(a, page: .english)
            for key in "hel" { model.typeEnglishCharacter(String(key)) }
            XCTAssertTrue(model.isEnglishComposing, "positive control: the model composes")
            a.id = nil
            model.hostChanged()
            if waits { run(DraftFocusGate.limit + 0.1) }
            model.toggleZhuyinEnglish()
            XCTAssertEqual(model.activePage, .english, "waits \(waits)")
            a.id = id
            model.hostChanged()
            model.pressDirectReturn()
            XCTAssertEqual(a.sends, 1, "waits \(waits)")
            XCTAssertFalse(a.text.isEmpty || a.text.contains("\n"), "waits \(waits): \(a.text)")
            XCTAssertTrue(model.englishComposition.isEmpty && model.bridge?.session.buffer == "", "waits \(waits)")
            model.toggleZhuyinEnglish()
            XCTAssertEqual(model.activePage, .zhuyin)
            appear(vc, false)
        }
    }

    /// The rule engine sends with Space, with a digit after an English word, and by itself when the draft is long.
    func testDF18_theRuleEngineKeepsTheDraftToo() throws {
        let cases: [(first: String, then: [Key], kept: String)] = [
            ("j", [.char("i"), .char("3"), .space, .space], "ji3"),
            ("u", [.char("p"), .space], "up "),  // the first tone: no send
            ("hell", [.char("o"), .char("1")], "hello"),
            ("ji3", (0 ..< 30).map { .char(Array("ji3")[$0 % 3]) }, "ji3ji3ji3ji3ji3ji3ji3"),
        ]
        for (first, then, kept) in cases {
            let a = FakeHostField("前文"), (vc, model) = try show(a)
            type(first, model)
            let nowhere = loseField(vc, model)
            then.forEach { model.press($0) }
            let keys = try XCTUnwrap(model.bridge?.session.buffer)
            XCTAssertTrue(keys.hasPrefix(kept), "\(kept): \(keys)")
            XCTAssertEqual(nowhere.sends, 0, kept)
            vc.hostProxyForTesting = a
            model.hostChanged()
            let draft = try XCTUnwrap(model.bridge?.session.markedText)
            XCTAssertEqual(a.marked, draft, "\(kept): shown again")
            model.press(.enter)
            XCTAssertEqual(a.text, "前文" + draft, kept)
            XCTAssertEqual(a.sends, 1, kept)
            appear(vc, false)
        }
    }

    /// Without a draft Enter goes to the host as before, and a host that never told an identifier gets every send at once.
    func testDF16_controlsAreUnchanged() throws {
        let a = FakeHostField("前文"), (vc, model) = try show(a)
        type("ji3", model)
        model.press(.enter)
        XCTAssertEqual(a.sends, 1)
        let nowhere = loseField(vc, model)
        model.press(.enter)
        run(DraftFocusGate.limit + 0.1)
        XCTAssertEqual(nowhere.writes, ["\n"], "no draft: the key itself")
        appear(vc, false)

        for (name, send) in Self.sends {
            let field = FakeHostField("前文", id: nil), (vc, model) = try show(field)
            type("ji3", model)
            send(model)
            XCTAssertGreaterThanOrEqual(field.sends, 1, "\(name): this host never had an identifier")
            XCTAssertEqual(model.bridge?.session.buffer, "", name)
            appear(vc, false)
        }
    }

    /// The same on the English page, where the model composes a sentence.
    func testDF16_theEnglishDraftStaysToo() throws {
        _ = try requireBundledKey2TextV4()
        let variant = IOSAppGroup.defaults.object(forKey: IOSKey2TextSettings.Keys.modelVariant)
        defer { IOSAppGroup.defaults.set(variant, forKey: IOSKey2TextSettings.Keys.modelVariant) }
        IOSAppGroup.defaults.set(IOSKey2TextModelVariant.v4.rawValue, forKey: IOSKey2TextSettings.Keys.modelVariant)
        settings.key2textEnabled = true
        let sends: [(name: String, act: (KeyboardModel) -> Void)] = [
            ("the return key", { $0.pressDirectReturn() }), ("a candidate", { $0.tap(0) }),
            ("a word chip", { m in m.englishWordChips.first.map { m.tapEnglishWordChip($0) } }),
        ]
        for (name, send) in sends {
            let a = FakeHostField("A "), (vc, model) = try show(a, page: .english)
            for key in "hel" { model.typeEnglishCharacter(String(key)) }
            XCTAssertTrue(model.isEnglishComposing, "positive control: the model composes")
            let nowhere = loseField(vc, model)
            for key in "lo" { model.typeEnglishCharacter(String(key)) }
            XCTAssertFalse(model.englishWordChips.isEmpty, "positive control: there is a chip to tap")
            send(model)
            XCTAssertEqual(model.englishComposition.keys, "hello", name)
            XCTAssertEqual(nowhere.sends, 0, name)
            vc.hostProxyForTesting = a
            model.hostChanged()
            XCTAssertEqual(a.marked, model.englishComposition.markedText, name)
            appear(vc, false)
        }
    }

    // MARK: - Why the recorder froze nothing

    /// Item #376: the recorder needs a confirmed field. While the proxy has none it counts no key, no send and no
    /// anomaly, so the report shows only a gap.
    func testNothingIsRecordedWhileTheProxyHasNoField() throws {
        IOSMemoryFlightRecorder.shared.clear()
        let a = FakeHostField("前文"), (vc, model) = try show(a)
        model.appeared()
        type("ji3", model)
        XCTAssertGreaterThan(recorded(.proxyMutationAttempt), 0, "positive control: a confirmed field is recorded")
        let nowhere = loseField(vc, model)
        let before = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting
        type("ji3", model)
        model.press(.enter)
        let after = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting
        XCTAssertFalse(nowhere.writes.isEmpty, "positive control: the keyboard wrote")
        XCTAssertEqual(after.counts, before.counts)
        XCTAssertEqual(after.crossMountTimeline?.count, before.crossMountTimeline?.count)
        XCTAssertEqual(after.frozenHardAnomaly, before.frozenHardAnomaly)
        XCTAssertEqual(after.frozenSuspectedInsert, before.frozenSuspectedInsert)
    }

    /// Known limit (Spec 065): the calls return, the identifier stays, and the field shows nothing. The keyboard cannot tell
    /// this from a good write: the draft is gone, the insert is recorded as usual and nothing is frozen.
    func testAFieldThatSilentlyIgnoresWritesLooksLikeAGoodOne() throws {
        IOSMemoryFlightRecorder.shared.clear()
        let field = SilentField(), (_, model) = try show(field)
        model.appeared()
        type("ji3", model)
        XCTAssertTrue(model.isComposing && !model.candidates.isEmpty)
        let before = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting
        model.tap(0)
        XCTAssertEqual(field.text, "")
        XCTAssertEqual(field.calls.last, "insert")
        XCTAssertFalse(model.isComposing)
        let after = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting
        let inserts = [after, before].map { $0.counts[IOSInputPipelineEvent.insertExit.rawValue] ?? 0 }
        XCTAssertEqual(inserts[0], inserts[1] + 1, "recorded as a write that returned")
        XCTAssertEqual(after.crossMountTimeline?.last?.kind, .sendSucceeded)
        XCTAssertEqual(after.frozenHardAnomaly, before.frozenHardAnomaly)
        XCTAssertEqual(after.frozenSuspectedInsert, before.frozenSuspectedInsert)
    }

    // MARK: - Two keyboards

    /// The old keyboard got no `viewDidDisappear` and stays alive: the new one types, sends and is the one in the report.
    func testANewKeyboardTypesWhileTheOldOneWasNeverClosed() throws {
        let a = FakeHostField("甲欄"), b = FakeHostField("乙欄")
        let old = try show(a)
        type("ji3", old.model)
        let aText = a.text, aWrites = a.writes
        let new = try show(b)
        XCTAssertTrue(old.vc.isKeyboardAttachedForTesting, "positive control: both keyboards are alive")
        type("ji3", new.model)
        XCTAssertFalse(b.marked.isEmpty)
        let draft = b.marked
        new.model.press(.enter)
        XCTAssertEqual(b.text, "乙欄" + draft)
        XCTAssertEqual(b.sends, 1)
        XCTAssertEqual(a.text, aText)
        XCTAssertEqual(a.writes, aWrites, "nothing more in the old field")
    }

    /// The old keyboard closes late, while the new one composes: with a draft of its own and without one, in another field
    /// and in the same one. Its cancel ends the new keyboard's pending decode (Spec 053 MF18), but not its text.
    func testTheLateCloseOfTheOldKeyboardLeavesTheNewDraft() throws {
        for (hasDraft, isSameField) in [(true, false), (false, false), (true, true), (false, true)] {
            let what = "old draft \(hasDraft), same field \(isSameField)"
            let a = FakeHostField("甲欄"), b = isSameField ? a : FakeHostField("乙欄")
            let old = try show(a)
            if hasDraft { type("ji3", old.model) }
            let oldDraft = old.model.bridge?.session.markedText ?? ""
            let new = try show(b)
            type("ji3", new.model)
            appear(old.vc, false)
            XCTAssertEqual(new.model.bridge?.session.buffer, "ji3", what)
            type("ji3", new.model)
            let draft = try XCTUnwrap(new.model.bridge?.session.markedText)
            XCTAssertEqual(b.marked, draft, "\(what): shown")
            new.model.press(.enter)
            XCTAssertEqual(b.text, (isSameField ? "甲欄" + oldDraft : "乙欄") + draft, what)
            if !isSameField { XCTAssertEqual(a.text, "甲欄" + oldDraft, "\(what): the old field keeps its own draft") }
            appear(new.vc, false)
        }
    }
}
