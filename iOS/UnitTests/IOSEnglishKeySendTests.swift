import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

/// Spec 080 Behavior 9: a page change sends the draft into the field of the tap, or it does not happen. Real controller
/// and model on fake fields that change at every moment the keyboard asks for them.
@MainActor
final class IOSEnglishKeySendTests: XCTestCase {
    private let settings = IOSKey2TextSettings()
    private static let trials: [GboardTrialFeature] = [.segmentPrefixCommit, .punctuationStays]
    private var saved: (key2Text: Bool, english: Bool, trials: [Any?])!
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.key2textEnabled, settings.enKey2TextEnabled,
                 Self.trials.map { IOSAppGroup.defaults.object(forKey: $0.defaultsKey) })
        settings.key2textEnabled = false
        settings.enKey2TextEnabled = true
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
        for (trial, value) in zip(Self.trials, saved.trials) { IOSAppGroup.defaults.set(value, forKey: trial.defaultsKey) }
    }

    private struct Draft {
        let page: KeyboardPage
        let keys: String
        var isEnglish: Bool { page == .english }
    }

    private static let zhuyin = Draft(page: .zhuyin, keys: "ji3"), english = Draft(page: .english, keys: "hel")

    /// An English draft needs the model: such a test asks for it in its first line, and has its Zhuyin half in a test of its own.
    private func show(_ field: FakeHostField, _ draft: Draft) throws -> (vc: KeyboardViewController, model: KeyboardModel) {
        settings.enKey2TextEnabled = true
        if draft.isEnglish {
            settings.key2textEnabled = true
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        windows.append(window)
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(draft.page)
        for key in draft.keys {
            if draft.isEnglish { model.typeEnglishCharacter(String(key)) } else { model.press(.char(key)) }
        }
        XCTAssertTrue(model.isComposing, "positive control: a draft on \(draft.page)")
        XCTAssertEqual(model.isEnglishComposing, draft.isEnglish)
        return (vc, model)
    }

    private func targets(_ draft: Draft) -> [KeyboardPage] { [draft.isEnglish ? .zhuyin : .english, .symbols1] }

    /// EK13: the field becomes a password field while the English draft waits for the model.
    func testEK13APasswordFieldDuringTheModelWaitNeverGetsTheZhuyinPage() throws {
        _ = try requireBundledKey2TextV4()
        for another in [false, true] {
            let a = FakeHostField("前文"), b = FakeHostField(), (vc, model) = try show(a, Self.english)
            KeyboardModel.key2TextEngine.cancelPending()
            let writes = a.writes
            var waits = 0
            model.modelWaitEndedForTesting = {
                waits += 1
                guard waits == 1 else { return }
                if another {
                    b.isSecureTextEntry = true
                    vc.hostProxyForTesting = b
                } else {
                    a.isSecureTextEntry = true
                }
            }
            model.switchPage(.zhuyin)
            XCTAssertEqual(waits, 1, "positive control: it waited")
            XCTAssertTrue(model.isSecureInput)
            XCTAssertEqual(model.activePage, .english, "another \(another)")
            XCTAssertEqual(a.writes, writes)
            XCTAssertEqual(b.writes, [])
            XCTAssertFalse(model.isDraftOpen)
        }
    }

    /// EK13: found before anything is sent, on both pages.
    func testEK13APasswordFieldFoundAtTheTap() throws {
        try passwordFieldFoundAtTheTap(Self.zhuyin)
    }

    func testEK13APasswordFieldFoundAtTheTapEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try passwordFieldFoundAtTheTap(Self.english)
    }

    private func passwordFieldFoundAtTheTap(_ draft: Draft) throws {
        let a = FakeHostField("前文"), (_, model) = try show(a, draft), writes = a.writes
        a.isSecureTextEntry = true
        model.switchPage(.zhuyin)
        XCTAssertEqual(model.activePage, .english, "\(draft.page)")
        XCTAssertEqual(a.writes, writes, "\(draft.page)")
        XCTAssertEqual(a.sends, 0)
    }

    /// EK14: a field that stays, and a host that never tells an identifier: once, no line break.
    func testEK14AStableFieldGetsTheDraftOnce() throws {
        try stableFieldGetsTheDraftOnce(Self.zhuyin)
    }

    func testEK14AStableFieldGetsTheDraftOnceEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try stableFieldGetsTheDraftOnce(Self.english)
    }

    private func stableFieldGetsTheDraftOnce(_ draft: Draft) throws {
        for page in targets(draft) { for hasID in [true, false] {
            let what = "\(draft.page) to \(page), identifier \(hasID)"
            let a = FakeHostField("前文", id: hasID ? UUID() : nil), (_, model) = try show(a, draft)
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page, what)
            XCTAssertEqual(a.sends, 1, what)
            XCTAssertEqual(a.marked, "", what)
            XCTAssertGreaterThan(a.text.count, 2, what)
            XCTAssertFalse(a.text.contains("\n"), what)
            XCTAssertFalse(model.isDraftOpen, what)
            let text = a.text
            model.switchPage(draft.page)
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            XCTAssertEqual(a.text, text, "\(what): a late answer writes nothing")
            XCTAssertEqual(a.sends, 1, what)
        } }
    }

    /// EK14: every kind of draft goes out whole, once, without a line break: Chinese next to English and digits, a mark
    /// that stays in the draft or sends it, a changed character, a locked first part.
    func testEK14EveryKindOfDraftIsSentWhole() throws {
        let trials = GboardTrialSettings()
        for page in [KeyboardPage.english, .symbols1] { for stays in [true, false] {
            let what = "to \(page), the mark stays \(stays)"
            trials.setEnabled(.punctuationStays, stays)
            trials.setEnabled(.segmentPrefixCommit, false)
            let a = FakeHostField("前文"), (_, model) = try show(a, Draft(page: .zhuyin, keys: "ji3ul42026"))
            let bridge = try XCTUnwrap(model.bridge)
            _ = bridge.insertGenerated(["我要2026"], ifBuffer: bridge.session.key2TextInput)
            model.update()
            XCTAssertEqual(a.marked, "我要2026", what)
            let change = try XCTUnwrap(model.inlineDraft.tokens.firstIndex { $0.text == "要" })
            model.inlineDraft.openGridForTesting(change)
            model.inlineDraft.pick("耀")
            XCTAssertEqual(a.marked, "我耀2026", what)
            model.pressPunctuation("，")
            XCTAssertEqual(a.sends, stays ? 0 : 1, what)
            for key in "ji3" { model.press(.char(key)) }
            let whole = a.text, sends = a.sends
            XCTAssertTrue(whole.hasPrefix("前文我耀2026，"), "\(what): \(whole)")
            XCTAssertFalse(a.marked.isEmpty, what)
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page, what)
            XCTAssertEqual(a.text, whole, what)
            XCTAssertEqual(a.marked, "", what)
            XCTAssertEqual(a.sends, sends + 1, what)
        } }
    }

    /// Spec 084 ZS21: 「英」 sends what the draft shows: the English word with its spaces, once.
    func testZS21EnglishKeySendsTheSpacedText() throws {
        let a = FakeHostField("前文"), (_, model) = try show(a, Draft(page: .zhuyin, keys: "5k4ek7bugcp3s06"))
        let bridge = try XCTUnwrap(model.bridge)
        _ = bridge.insertGenerated(["這個bug很難"], ifBuffer: bridge.session.key2TextInput)
        model.update()
        XCTAssertEqual(a.marked, "這個 bug 很難")
        model.switchPage(.english)
        XCTAssertEqual(model.activePage, .english)
        XCTAssertEqual(a.text, "前文這個 bug 很難")
        XCTAssertEqual(a.marked, "")
        XCTAssertEqual(a.sends, 1)
    }

    /// EK14: a locked first part and the rest go out together.
    func testEK14ALockedPrefixGoesWithTheRest() throws {
        _ = try requireBundledKey2TextV4()
        settings.key2textEnabled = true
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        GboardTrialSettings().setEnabled(.segmentPrefixCommit, true)
        for page in [KeyboardPage.english, .symbols1] {
            let a = FakeHostField("前文"), (_, model) = try show(a, Draft(page: .zhuyin, keys: "ji3q/6u.3cj;654jo3"))
            let bridge = try XCTUnwrap(model.bridge), end = Date().addingTimeInterval(30)
            while !bridge.session.hasGeneratedForCurrentBuffer, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            _ = bridge.insertGenerated(["我朋友黃志偉"], ifBuffer: bridge.session.key2TextInput)
            model.keepSpacebarScores([.init(index: 4, margin: 0)], in: bridge.session)
            model.update(railTyping: false)
            model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first))
            XCTAssertEqual(model.candidates.first, "志偉", "positive control: the first part is locked")
            XCTAssertEqual(a.sends, 0)
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page)
            XCTAssertEqual(a.text, "前文我朋友黃志偉")
            XCTAssertEqual(a.marked, "")
            XCTAssertEqual(a.sends, 1)
        }
    }

    /// EK14: `change` happens at every answer of the host before the write, except the last one: nothing can be asked
    /// between that and the write. `check` gets true when the field had changed before the keyboard read the field of the
    /// tap: then it was a tap in the new field. `switchPage` calls `after` right after that read.
    private func atEveryQuestion(_ draft: Draft, to page: KeyboardPage, ready: () -> Void = {},
                                 change: @escaping (FakeHostField, KeyboardViewController) -> Void,
                                 check: (FakeHostField, _ changedBeforeTap: Bool, KeyboardModel, String) throws -> Void) throws {
        var asked = 0, last = 0
        let stable = FakeHostField("前文"), (_, calm) = try show(stable, draft)
        ready()
        stable.didTellIdentifier = { asked += 1 }
        stable.didWrite = { if last == 0 { last = asked } }
        calm.switchPage(page)
        XCTAssertGreaterThan(last, 1, "the field is asked before the write")
        for n in 1 ..< max(last, 2) {
            let a = FakeHostField("前文"), (vc, model) = try show(a, draft)
            ready()
            var count = 0, newFieldAsked = 0, changedBeforeTap = false
            a.didTellIdentifier = {
                count += 1
                guard count == n else { return }
                change(a, vc)
                if let b = vc.hostProxyForTesting as? FakeHostField, b !== a { b.didTellIdentifier = { newFieldAsked += 1 } }
            }
            model.switchPage(page, after: {
                changedBeforeTap = newFieldAsked > 0
                return true
            })
            a.didTellIdentifier = nil
            XCTAssertGreaterThanOrEqual(count, n, "positive control")
            try check(a, changedBeforeTap, model, "\(draft.page) to \(page), question \(n) of \(last)")
        }
    }

    /// EK14: another field: neither gets the draft.
    func testEK14AnotherFieldBeforeTheWriteGetsNothing() throws {
        try anotherFieldBeforeTheWriteGetsNothing(Self.zhuyin)
    }

    func testEK14AnotherFieldBeforeTheWriteGetsNothingEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try anotherFieldBeforeTheWriteGetsNothing(Self.english)
    }

    private func anotherFieldBeforeTheWriteGetsNothing(_ draft: Draft) throws {
        for page in targets(draft) {
            var b = FakeHostField()
            try atEveryQuestion(draft, to: page, change: { _, vc in
                b = FakeHostField()
                vc.hostProxyForTesting = b
            }, check: { a, changedBeforeTap, model, what in
                XCTAssertEqual(b.sends, 0, what)
                XCTAssertEqual(b.text, "", what)
                XCTAssertEqual(a.sends, 0, what)
                XCTAssertEqual(model.activePage, changedBeforeTap ? page : draft.page, "\(what): the tap was for the page of its field")
                model.hostChanged()
                XCTAssertFalse(model.isDraftOpen, "\(what): the draft ends with its field")
                XCTAssertEqual(b.text, "", what)
            })
        }
    }

    /// EK14: the field had changed before the tap: the old draft ends, and the page changes.
    func testEK14AFieldThatChangedBeforeTheTapStillGetsThePage() throws {
        try fieldThatChangedBeforeTheTapStillGetsThePage(Self.zhuyin)
    }

    func testEK14AFieldThatChangedBeforeTheTapStillGetsThePageEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try fieldThatChangedBeforeTheTapStillGetsThePage(Self.english)
    }

    private func fieldThatChangedBeforeTheTapStillGetsThePage(_ draft: Draft, ready: () -> Void = {}) throws {
        for page in targets(draft) {
            let a = FakeHostField("前文"), b = FakeHostField(), (vc, model) = try show(a, draft)
            ready()
            let shown = a.text
            vc.hostProxyForTesting = b
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page, "\(draft.page)")
            XCTAssertFalse(model.isDraftOpen)
            XCTAssertEqual(b.writes, [])
            XCTAssertEqual(a.sends, 0)
            XCTAssertEqual(a.text, shown, "the old field keeps what it shows")
        }
    }

    // MARK: EK20 The settings

    /// Turned off in the app; the keyboard may read its settings again at the next event.
    private func turnOffEnglishSentences() {
        settings.enKey2TextEnabled = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }

    /// EK20: the English sentences are turned off in the middle of one, and the field changes during the page change:
    /// another field gets nothing, and the old one keeps the letters. The page stays, but for a change before the keyboard
    /// read the field of the tap. After the wait there is one question before that: is the field emptied (Spec 065 Behavior 13)?
    func testEK20TurningTheSentencesOffOpensNoOtherWayOut() throws {
        _ = try requireBundledKey2TextV4()
        for page in targets(Self.english) {
            var b = FakeHostField(), before = 0, during = 0
            try atEveryQuestion(Self.english, to: page, ready: turnOffEnglishSentences, change: { _, vc in
                b = FakeHostField()
                vc.hostProxyForTesting = b
            }, check: { a, changedBeforeTap, model, what in
                XCTAssertEqual(b.writes, [], what)
                XCTAssertEqual(b.sends, 0, what)
                XCTAssertEqual(a.sends, 0, what)
                XCTAssertEqual(a.text, "前文hel", what)
                if changedBeforeTap {
                    before += 1
                    XCTAssertEqual(model.activePage, page, "\(what): a tap in the new field")
                    XCTAssertFalse(model.isDraftOpen, what)
                } else {
                    during += 1
                    XCTAssertEqual(model.activePage, .english, what)
                }
            })
            XCTAssertLessThanOrEqual(before, 1, "\(page)")
            XCTAssertGreaterThan(during, 1, "\(page): positive control")
        }
    }

    /// EK20: the same with a field that had changed before the tap, as in EK14.
    func testEK20AFieldThatChangedBeforeTheTapStillGetsThePage() throws {
        _ = try requireBundledKey2TextV4()
        try fieldThatChangedBeforeTheTapStillGetsThePage(Self.english, ready: turnOffEnglishSentences)
    }

    /// EK20: the setting counts from the next draft on; this one goes on and is sent once.
    func testEK20TheSettingWaitsForTheEndOfTheDraft() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("前文"), (_, model) = try show(a, Self.english)
        turnOffEnglishSentences()
        model.typeEnglishCharacter("p")
        XCTAssertEqual(model.englishComposition.keys, "help")
        XCTAssertEqual(a.sends, 0, "a letter does not send the draft")
        model.switchPage(.symbols1)
        XCTAssertEqual(model.activePage, .symbols1)
        XCTAssertEqual(a.sends, 1)
        model.switchPage(.english)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        model.typeEnglishCharacter("h")
        XCTAssertFalse(model.isComposing, "the next letter goes in as it is")
        XCTAssertEqual(a.sends, 2)
        XCTAssertEqual(a.marked, "")
    }

    /// EK14: the identifier goes away: the page and the draft stay; the next tap in the same field sends it once.
    func testEK14ALostIdentifierKeepsThePageAndTheDraft() throws {
        try lostIdentifierKeepsThePageAndTheDraft(Self.zhuyin)
    }

    func testEK14ALostIdentifierKeepsThePageAndTheDraftEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try lostIdentifierKeepsThePageAndTheDraft(Self.english)
    }

    private func lostIdentifierKeepsThePageAndTheDraft(_ draft: Draft) throws {
        for page in targets(draft) {
            var own: UUID?
            try atEveryQuestion(draft, to: page, change: { a, _ in
                own = a.id
                a.id = nil
            }, check: { a, _, model, what in
                XCTAssertEqual(model.activePage, draft.page, what)
                XCTAssertTrue(model.isDraftOpen, what)
                XCTAssertEqual(a.sends, 0, what)
                a.id = own
                model.hostChanged()
                XCTAssertEqual(a.sends, 0, "\(what): not sent by itself")
                model.switchPage(page)
                XCTAssertEqual(model.activePage, page, what)
                XCTAssertEqual(a.sends, 1, what)
                XCTAssertFalse(a.text.contains("\n"), what)
            })
        }
    }

    /// EK14: the keyboard has no controller any more: a write would vanish. The draft and the page stay.
    func testEK14WithoutAControllerTheDraftStays() throws {
        weak var gone: KeyboardViewController?
        let field = FakeHostField("前文", id: nil)
        let model: KeyboardModel = autoreleasepool {
            let controller = KeyboardViewController()
            controller.hostProxyForTesting = field
            gone = controller
            let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
            model.switchPage(.zhuyin)
            for key in "ji3" { model.press(.char(key)) }
            return model
        }
        XCTAssertNil(gone, "positive control")
        XCTAssertTrue(model.isComposing)
        model.switchPage(.english)
        XCTAssertEqual(model.activePage, .zhuyin)
        XCTAssertEqual(model.bridge?.session.buffer, "ji3")
        XCTAssertEqual(field.sends, 0)
    }
}
