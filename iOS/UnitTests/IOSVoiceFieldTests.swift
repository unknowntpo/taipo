import Foundation
import SwiftUI
@testable import Taipo
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

/// Spec 037 OD20 on the real keyboard controller, model and outlet: a voice result goes in by itself only into the field
/// where the user pressed 「完成」. Everywhere else the keyboard offers 「插入語音結果」.
@MainActor
final class IOSVoiceFieldTests: XCTestCase {
    private final class Files: VoiceContainer, @unchecked Sendable {
        var files: [String: Data] = [:]
        var didRemove: ((String) -> Void)?
        func read(_ name: String) -> Data? { files[name] }
        func write(_ name: String, _ data: Data) throws { files[name] = data }
        func remove(_ name: String) { files[name] = nil; didRemove?(name) }
        func names() -> [String] { Array(files.keys) }
    }

    private struct Keyboard {
        let field: FakeHostField, vc: KeyboardViewController, window: UIWindow, model: KeyboardModel
    }

    private var files: Files!
    private var store: VoiceStore!
    private var keyboards: [Keyboard] = []
    private let settings = IOSKey2TextSettings()
    private var saved: (key2Text: Any?, english: Any?)!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        let keys = IOSKey2TextSettings.Keys.self
        saved = (IOSAppGroup.defaults.object(forKey: keys.key2textEnabled), IOSAppGroup.defaults.object(forKey: keys.enKey2TextEnabled))
        settings.key2textEnabled = false
        settings.enKey2TextEnabled = false  // the direct-insert English board
        files = Files()
        store = VoiceStore(container: files)
        KeyboardModel.voiceStoreForTesting = store
    }

    override func tearDown() async throws {
        for keyboard in keyboards { remove(keyboard) }
        keyboards = []
        KeyboardModel.voiceStoreForTesting = nil
        KeyboardViewController.resetAttachedControllersForTesting()
        let keys = IOSKey2TextSettings.Keys.self
        IOSAppGroup.defaults.set(saved.key2Text, forKey: keys.key2textEnabled)
        IOSAppGroup.defaults.set(saved.english, forKey: keys.enKey2TextEnabled)
    }

    // MARK: - Helpers

    /// A keyboard on screen in `field`. Older ones stay up: iOS does not always tell them that they went away.
    private func open(_ field: FakeHostField? = nil) throws -> Keyboard {
        let field = field ?? FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400)), vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        appear(vc, true)
        let keyboard = Keyboard(field: field, vc: vc, window: window, model: try XCTUnwrap(vc.modelForLeakTest))
        keyboard.model.switchPage(.zhuyin)
        keyboards.append(keyboard)
        return keyboard
    }

    /// The keyboard goes away for good, and iOS tells it.
    private func close(_ keyboard: Keyboard) {
        appear(keyboard.vc, false)
        remove(keyboard)
        keyboards.removeAll { $0.vc === keyboard.vc }
    }

    private func remove(_ keyboard: Keyboard) {
        keyboard.window.rootViewController = nil
        keyboard.window.isHidden = true
    }

    private func appear(_ vc: KeyboardViewController, _ shows: Bool) {
        vc.beginAppearanceTransition(shows, animated: false)
        vc.endAppearanceTransition()
    }

    private func record(_ session: String) throws {
        try store.write(VoiceState(code: .recording, session: session, heartbeat: Date().timeIntervalSince1970))
    }

    /// The user presses 「完成」 on the keyboard, and the app leaves the result.
    private func finish(_ keyboard: Keyboard, _ session: String) throws -> VoiceResult {
        try record(session)
        keyboard.model.refreshStatus()
        keyboard.model.finishVoice()
        XCTAssertEqual(store.command?.action, .stop, "precondition: 「完成」 stopped the recording")
        XCTAssertEqual(store.command?.session, session)
        return try leaveResult(session)
    }

    private func leaveResult(_ session: String) throws -> VoiceResult {
        let now = Date().timeIntervalSince1970
        try store.write(VoiceState(code: .ready, session: session, heartbeat: now))
        let result = VoiceResult(session: session, text: "語音", createdAt: now)
        try store.write(result)
        return result
    }

    private func assertOnlyTheButton(_ keyboard: Keyboard, _ result: VoiceResult, _ what: String, line: UInt = #line) {
        XCTAssertEqual(keyboard.field.writes, [], what, line: line)
        XCTAssertEqual(store.result, result, what, line: line)
        XCTAssertEqual(keyboard.model.banner, .insertResult, what, line: line)
        keyboard.model.insertResult()
        XCTAssertEqual(keyboard.field.writes, ["語音"], "\(what): the button", line: line)
        XCTAssertNil(store.result, what, line: line)
        keyboard.model.insertResult()
        keyboard.model.resultReady()
        XCTAssertEqual(keyboard.field.writes, ["語音"], "\(what): once", line: line)
        XCTAssertEqual(keyboard.model.banner, .none, what, line: line)
    }

    // MARK: - IV75

    /// IV6, IV75: the same field takes the text by itself.
    func testIV75SameFieldTakesTheResultByItself() throws {
        let keyboard = try open()
        _ = try finish(keyboard, UUID().uuidString)
        keyboard.model.resultReady()
        keyboard.model.resultReady()
        XCTAssertEqual(keyboard.field.writes, ["語音"])
        XCTAssertNil(store.result)
        XCTAssertEqual(keyboard.model.banner, .none)
    }

    /// IV75: what iOS and the host tell a keyboard that stays in place, while the app recognizes, does not count as coming
    /// up again: the text still goes in by itself.
    func testIV75EventsInPlaceKeepTheField() throws {
        let events: [(String, (Keyboard) -> Void)] = [
            ("text changed", { $0.vc.textWillChange(nil); $0.vc.textDidChange(nil) }),
            ("selection changed", { $0.vc.selectionWillChange(nil); $0.vc.selectionDidChange(nil) }),
            ("status refresh", { for _ in 0 ..< 3 { $0.model.refreshStatus() } }),
            ("layout", { $0.vc.view.setNeedsLayout(); $0.vc.view.layoutIfNeeded() }),
            ("rotation", {
                $0.window.frame.size = CGSize(width: 874, height: 300)
                $0.window.layoutIfNeeded()
            }),
            ("host in front again", { _ in NotificationCenter.default.post(name: .NSExtensionHostWillEnterForeground, object: nil) }),
            ("memory warning", { $0.vc.didReceiveMemoryWarning() }),
            ("another page", { $0.model.switchPage(.english); $0.model.switchPage(.zhuyin) }),
            ("a second of the run loop", { _ in RunLoop.main.run(until: Date().addingTimeInterval(1.2)) }),
        ]
        for (what, event) in events {
            let keyboard = try open()
            _ = try finish(keyboard, UUID().uuidString)
            event(keyboard)
            XCTAssertTrue(keyboard.vc.modelForLeakTest === keyboard.model, "\(what): the same keyboard")
            keyboard.model.resultReady()
            XCTAssertEqual(keyboard.field.writes, ["語音"], what)
            XCTAssertNil(store.result, what)
            // One keyboard at a time: only two stay built, and older ones that are built again push this one out (MF14).
            close(keyboard)
        }
    }

    /// IV75: anything that leaves a doubt about the field leaves the text to the button.
    func testIV75AnyDoubtAboutTheFieldLeavesTheButton() throws {
        let known = UUID()
        let cases: [(what: String, opened: UUID?, finished: UUID?, now: UUID?)] = [
            ("another field", known, known, UUID()),
            ("no identifier now", known, known, nil),
            ("no identifier at the finish", known, nil, known),
            ("a host that never tells one", nil, nil, nil),
        ]
        for c in cases {
            let keyboard = try open(FakeHostField("前文", id: c.opened))
            keyboard.field.id = c.finished
            let result = try finish(keyboard, UUID().uuidString)
            keyboard.field.id = c.now
            keyboard.model.resultReady()
            XCTAssertEqual(keyboard.field.writes, [], c.what)
            XCTAssertEqual(keyboard.model.banner, .insertResult, c.what)
            // While the focus moves there is no field for the button either (Spec 065 Behavior 8): it works once one is back.
            if c.opened != nil, c.now == nil { keyboard.field.id = known }
            assertOnlyTheButton(keyboard, result, c.what)
        }
    }

    /// IV75: the keyboard went away and came back in the same field.
    func testIV75KeyboardThatCameBackLeavesTheButton() throws {
        let first = try open()
        let result = try finish(first, UUID().uuidString)
        appear(first.vc, false)
        appear(first.vc, true)
        let again = Keyboard(field: first.field, vc: first.vc, window: first.window, model: try XCTUnwrap(first.vc.modelForLeakTest))
        again.model.resultReady()
        assertOnlyTheButton(again, result, "came back")
    }

    /// IV75: the user did not press 「完成」 on the keyboard: the app stopped, at the limit or for a call.
    func testIV75EndedInTheAppLeavesTheButton() throws {
        let keyboard = try open(), session = UUID().uuidString
        // Before it, a finish on this keyboard in the same field.
        _ = try finish(keyboard, UUID().uuidString)
        store.removeResult()
        try store.write(VoiceState(code: .idle, session: nil, heartbeat: 0))
        let now = Date().timeIntervalSince1970
        try store.write(VoiceS2Session(session: session, startedAt: now, heartbeat: now))
        let voice = VoiceSettings(defaults: IOSAppGroup.defaults), hadStandby = voice.s2Enabled
        voice.s2Enabled = true
        defer { voice.s2Enabled = hadStandby }
        keyboard.model.voiceKey()
        XCTAssertEqual(store.command?.action, .start, "precondition: started in place")
        let result = try leaveResult(try XCTUnwrap(store.command?.session))
        keyboard.model.resultReady()
        assertOnlyTheButton(keyboard, result, "ended in the app")
    }

    // MARK: - IV76

    /// IV76: started in A, finished in B: the text goes into B once, whichever keyboard hears of it first.
    func testIV76TextGoesWhereTheUserFinished() throws {
        for olderFirst in [true, false] {
            let session = UUID().uuidString
            let a = try open()
            try record(session)
            a.model.refreshStatus()
            let b = try open()
            XCTAssertNotNil(a.vc.modelForLeakTest, "precondition: the older keyboard is still alive")
            _ = try finish(b, session)
            for keyboard in olderFirst ? [a, b, a] : [b, a, b] { keyboard.model.resultReady() }
            XCTAssertEqual(b.field.writes, ["語音"], "older first \(olderFirst)")
            XCTAssertEqual(a.field.writes, [], "older first \(olderFirst)")
            XCTAssertNil(store.result)
        }
    }

    /// IV76: finished in A, then B is on screen: nothing goes in by itself, not even into A.
    func testIV76FinishedInAThenBLeavesTheButton() throws {
        for olderFirst in [true, false] {
            let a = try open()
            let result = try finish(a, UUID().uuidString)
            let b = try open()
            XCTAssertNotNil(a.vc.modelForLeakTest, "precondition: the older keyboard is still alive")
            for keyboard in olderFirst ? [a, b] : [b, a] { keyboard.model.resultReady() }
            XCTAssertEqual(a.field.writes, [], "older first \(olderFirst)")
            assertOnlyTheButton(b, result, "older first \(olderFirst)")
            a.model.resultReady()
            XCTAssertEqual(a.field.writes, [])
        }
    }

    /// IV76: A, then B came up, and the user is back in A. iOS does not always tell A (Spec 053). Finished in A, two
    /// recordings go into A by themselves, once each.
    func testIV76FinishedInTheOlderKeyboard() throws {
        for olderFirst in [true, false] {
            let a = try open(), b = try open()
            XCTAssertNotNil(a.vc.modelForLeakTest, "precondition: the older keyboard is still alive")
            for round in 1 ... 2 {
                let what = "older first \(olderFirst), recording \(round)"
                _ = try finish(a, UUID().uuidString)
                for keyboard in olderFirst ? [a, b, a] : [b, a, b] { keyboard.model.resultReady() }
                XCTAssertEqual(a.field.writes, Array(repeating: "語音", count: round), what)
                XCTAssertEqual(b.field.writes, [], what)
                XCTAssertNil(store.result, what)
                XCTAssertEqual(a.model.banner, .none, what)
            }
        }
    }

    /// IV76: B comes up while A writes, and the field of A still answers with its identifier: A writes nothing, and the
    /// keyboard on screen offers the button.
    func testIV76KeyboardThatComesUpDuringTheWriteStopsTheOlderOne() throws {
        for moment in ["the result was taken", "the field told its identifier for the write"] {
            let a = try open()
            let result = try finish(a, UUID().uuidString)
            var b: Keyboard?
            let comesUp = { [self] in
                guard b == nil else { return }
                b = try? open(FakeHostField("別處"))
            }
            files.didRemove = { [files] name in
                guard name == VoiceStore.File.result else { return }
                if moment == "the result was taken" { comesUp() } else { a.field.didTellIdentifier = { _ = files; comesUp() } }
            }
            a.model.resultReady()
            files.didRemove = nil
            a.field.didTellIdentifier = nil
            let keyboard = try XCTUnwrap(b, "precondition: B came up, \(moment)")
            XCTAssertEqual(a.field.writes, [], moment)
            XCTAssertEqual(keyboard.field.writes, [], moment)
            XCTAssertEqual(store.result, result, moment)
            keyboard.model.refreshStatus()  // its timer
            assertOnlyTheButton(keyboard, result, moment)
            a.model.resultReady()
            XCTAssertEqual(a.field.writes, [], moment)
        }
    }

    /// IV76: B comes up while the host tells A its field for 「完成」.
    func testIV76KeyboardThatComesUpDuringTheFinish() throws {
        let a = try open(), session = UUID().uuidString
        try record(session)
        a.model.refreshStatus()
        var b: Keyboard?
        a.field.didTellIdentifier = { [self] in
            guard b == nil, store.command?.action == .stop else { return }
            b = try? open(FakeHostField("別處"))
        }
        a.model.finishVoice()
        a.field.didTellIdentifier = nil
        let keyboard = try XCTUnwrap(b, "precondition: B came up after the stop was written")
        let result = try leaveResult(session)
        a.model.resultReady()
        XCTAssertEqual(a.field.writes, [])
        keyboard.model.resultReady()
        assertOnlyTheButton(keyboard, result, "came up during the finish")
    }

    /// IV75: the 1 s refresh sees the result in another field; back in the first one it does not go in by itself.
    func testIV75RefreshInAnotherFieldLeavesTheButton() throws {
        for moves in [false, true] {
            let keyboard = try open(), first = keyboard.field.id
            let result = try finish(keyboard, UUID().uuidString)
            if moves { keyboard.field.id = UUID() }
            keyboard.model.refreshStatus()
            XCTAssertEqual(keyboard.field.writes, [])
            XCTAssertEqual(keyboard.model.banner, .insertResult)
            keyboard.field.id = first
            keyboard.model.resultReady()
            if moves { assertOnlyTheButton(keyboard, result, "seen elsewhere") } else { XCTAssertEqual(keyboard.field.writes, ["語音"]) }
        }
    }

    // MARK: - IV79

    /// The draft is in the field as marked text. The result waits, the draft goes out whole, then the button is there.
    private func assertDraftGoesFirst(_ keyboard: Keyboard, _ result: VoiceResult, _ what: String, send: () -> Void) {
        let model = keyboard.model, draft = keyboard.field.marked
        XCTAssertFalse(draft.isEmpty, "\(what), precondition: a draft")
        XCTAssertTrue(model.isDraftOpen, what)
        model.resultReady()
        model.insertResult()
        XCTAssertFalse(keyboard.field.writes.contains("語音"), what)
        XCTAssertEqual(keyboard.field.marked, draft, "\(what): the draft is as it was")
        XCTAssertEqual(store.result, result, what)
        send()
        XCTAssertFalse(model.isDraftOpen, "\(what), precondition: sent")
        model.resultReady()
        XCTAssertFalse(keyboard.field.writes.contains("語音"), "\(what): not by itself")
        XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .idle, "\(what): the row with the button")
        XCTAssertEqual(model.banner, .insertResult, what)
        let sent = keyboard.field.text
        XCTAssertTrue(sent.hasPrefix("前文" + draft), what)
        model.insertResult()
        XCTAssertEqual(keyboard.field.text, sent + "語音", "\(what): after the draft")
        XCTAssertNil(store.result, what)
    }

    /// IV79: a Zhuyin draft.
    func testIV79ZhuyinDraftGoesFirst() throws {
        let keyboard = try open(), model = keyboard.model
        let result = try finish(keyboard, UUID().uuidString)
        for key in "ji3" { model.press(.char(key)) }
        assertDraftGoesFirst(keyboard, result, "Zhuyin") { model.press(.enter, isControlTap: true, confirming: true) }
    }

    /// IV79: an English draft.
    func testIV79EnglishDraftGoesFirst() throws {
        _ = try requireBundledKey2TextV4()
        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
        let keyboard = try open(), model = keyboard.model
        model.switchPage(.english)
        let result = try finish(keyboard, UUID().uuidString)
        for key in "hello" { model.typeEnglishCharacter(String(key)) }
        KeyboardModel.key2TextEngine.cancelPending()
        assertDraftGoesFirst(keyboard, result, "English") { model.pressDirectReturn(isControlTap: true, confirming: true) }
    }

    /// IV79: keys wait while the host has no field. They come before the result: played again they are a draft, and when it
    /// is sent the button is there and works.
    func testIV79WaitingKeysGoFirst() throws {
        let keyboard = try open(), model = keyboard.model, id = keyboard.field.id
        let result = try finish(keyboard, UUID().uuidString)
        keyboard.field.id = nil
        for key in "ji3" { model.press(.char(key)) }
        XCTAssertEqual(keyboard.field.writes, [], "precondition: the keys wait")
        keyboard.field.id = id
        model.resultReady()
        XCTAssertFalse(keyboard.field.writes.contains("語音"))
        XCTAssertEqual(store.result, result)
        XCTAssertEqual(model.banner, .insertResult)
        XCTAssertFalse(model.isDraftOpen, "the keys still wait: a result does not let them go")
        model.refreshStatus()  // its timer: the field is back, so the keys go in
        assertDraftGoesFirst(keyboard, result, "waiting keys") { model.press(.enter, isControlTap: true, confirming: true) }
    }

    /// IV79, IV80: the host has told its field for the tap on the button, and then a draft begins or the user cancels.
    func testIV79LastMomentBeforeTheButtonWrites() throws {
        for cancels in [false, true] {
            let keyboard = try open(), model = keyboard.model
            let result = try finish(keyboard, UUID().uuidString)
            var isTaken = false, done = false
            files.didRemove = { if $0 == VoiceStore.File.result { isTaken = true } }
            keyboard.field.didTellIdentifier = {
                guard isTaken, !done else { return }
                done = true
                if cancels { model.cancelVoice() } else { model.press(.char("j")) }
            }
            model.insertResult()
            files.didRemove = nil
            keyboard.field.didTellIdentifier = nil
            XCTAssertTrue(done, "precondition, cancels \(cancels)")
            XCTAssertFalse(keyboard.field.writes.contains("語音"), "cancels \(cancels)")
            XCTAssertEqual(store.result, cancels ? nil : result, "cancels \(cancels)")
        }
    }

    // MARK: - IV77

    /// IV77: the field changes between the comparison and the write.
    func testIV77FieldThatChangesBeforeTheWriteGetsNothing() throws {
        let keyboard = try open()
        let result = try finish(keyboard, UUID().uuidString)
        // The result is removed after the comparison and before the write.
        var changes = 0
        files.didRemove = { name in
            guard name == VoiceStore.File.result else { return }
            changes += 1
            keyboard.field.id = UUID()
        }
        keyboard.model.resultReady()
        files.didRemove = nil
        XCTAssertEqual(changes, 1, "precondition: the comparison let it pass")
        assertOnlyTheButton(keyboard, result, "changed before the write")
    }

    /// IV77: the identifier of the field is in no file.
    func testIV77IdentifierIsInNoFile() throws {
        let keyboard = try open(), id = try XCTUnwrap(keyboard.field.id).uuidString.lowercased()
        _ = try finish(keyboard, UUID().uuidString)
        XCTAssertFalse(files.files.isEmpty)
        for (name, data) in files.files {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains(id), name)
        }
    }

    // MARK: - IV78

    /// IV78: word chips of the English page do not hide the button.
    func testIV78WordChipsDoNotHideTheButton() throws {
        let keyboard = try open(FakeHostField("I said ")), model = keyboard.model
        func row() -> InlineDraftAnchorBar.Row { InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft) }
        model.switchPage(.english)
        for ch in "dont" { model.insertDirect(String(ch)) }
        XCTAssertFalse(model.englishWordChips.isEmpty, "precondition: chips")
        XCTAssertEqual(row(), .wordChips)
        _ = try leaveResult(UUID().uuidString)
        model.resultReady()
        XCTAssertEqual(model.banner, .insertResult)
        XCTAssertEqual(row(), .idle, "the row with the button")
        model.insertResult()
        XCTAssertEqual(keyboard.field.writes.last, "語音")
        XCTAssertEqual(model.banner, .none)
    }

    /// IV78, IV81: word chips do not hide what went wrong with a later recording either. The button takes its place at once,
    /// however it goes away.
    func testIV78WordChipsDoNotHideWhatWentWrong() throws {
        XCTAssertEqual(VoiceTiming.problemNotice, KeyboardModel.bannerAutoDismissSeconds, "one time for both")
        let cases: [(code: VoiceStateCode, ends: String)] = [
            (.empty, "by itself"), (.modelUnavailable, "closed"), (.empty, "the next key"), (.empty, "closed, nothing waits"),
        ]
        for (code, ends) in cases {
            let what = "\(code), \(ends)", waits = ends != "closed, nothing waits"
            let keyboard = try open(FakeHostField("I said ")), model = keyboard.model, second = UUID().uuidString
            func row() -> InlineDraftAnchorBar.Row { InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft) }
            model.switchPage(.english)
            let first = waits ? try leaveResult(UUID().uuidString) : nil
            model.resultReady()
            try record(second)
            model.refreshStatus()
            model.finishVoice()
            XCTAssertEqual(store.command?.session, second, "\(what), precondition")
            for ch in "dont" { model.insertDirect(String(ch)) }
            XCTAssertEqual(row(), .wordChips, "\(what), precondition")
            try store.write(VoiceState(code: code, session: second, heartbeat: Date().timeIntervalSince1970))
            model.refreshStatus()
            XCTAssertFalse(model.englishWordChips.isEmpty, "\(what), precondition: chips")
            XCTAssertEqual(model.banner, .error(code), what)
            XCTAssertNotNil(model.bannerText, what)
            XCTAssertEqual(row(), .idle, "\(what): the row with the error")
            switch ends {
            case "by itself":
                let start = Date()
                while model.banner != .insertResult, Date().timeIntervalSince(start) < 6 {
                    XCTAssertNotNil(model.bannerText, "\(what): no gap")
                    XCTAssertEqual(row(), .idle, "\(what): no gap")
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                let seconds = Date().timeIntervalSince(start)
                XCTAssertTrue((3.5 ... 4.5).contains(seconds), "\(what): \(seconds) s")
            case "the next key": model.insertDirect("s")
            default: model.dismissBanner()
            }
            guard waits else {
                XCTAssertEqual(row(), .wordChips, what)
                model.refreshStatus()
                XCTAssertNil(model.bannerText, "\(what): it does not come back")
                // The same kind of error once more, and nothing in between: a notice of its own.
                try store.write(VoiceState(code: code, session: second, heartbeat: Date().timeIntervalSince1970))
                model.refreshStatus()
                XCTAssertNotNil(model.bannerText, "\(what): a new one")
                XCTAssertEqual(row(), .idle, "\(what): a new one")
                model.dismissBanner()
                model.refreshStatus()
                XCTAssertNil(model.bannerText, what)
                XCTAssertEqual(row(), .wordChips, what)
                continue
            }
            XCTAssertEqual(model.banner, .insertResult, what)
            XCTAssertEqual(row(), .idle, "\(what): the row with the button")
            XCTAssertEqual(store.result, first, what)
            model.insertResult()
            XCTAssertEqual(keyboard.field.writes.last, "語音", what)
            XCTAssertNil(store.result, what)
            model.refreshStatus()
            XCTAssertEqual(model.banner, .none, "\(what): the old error does not come back")
            XCTAssertNil(model.bannerText, what)
        }
    }
}
