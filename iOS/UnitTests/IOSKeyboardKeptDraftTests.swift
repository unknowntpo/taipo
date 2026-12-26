import Foundation
@testable import Taipo
@testable import TaipoIME
@testable import TaipoIOSShared
import UIKit
import XCTest

/// Spec 065 DF24: another keyboard was chosen in the middle of a sentence. Back in the same field the sentence is there again,
/// once, not confirmed; never in another field, and never next to itself.
@MainActor
final class IOSKeyboardKeptDraftTests: XCTestCase {
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let settings = IOSKey2TextSettings()
    private var saved: (key2Text: Bool, english: Bool)!
    private static let keys = "ji3q/6u.3", sentence = "我朋友"

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.key2textEnabled, settings.enKey2TextEnabled)
        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
    }

    override func tearDown() async throws {
        hide()
        KeyboardViewController.resetAttachedControllersForTesting()
        (settings.key2textEnabled, settings.enKey2TextEnabled) = saved
    }

    private func show(_ field: UITextDocumentProxy) throws -> KeyboardModel {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        return try XCTUnwrap(vc.modelForLeakTest)
    }

    private func hide() {
        if vc != nil, window?.isHidden == false {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        vc = nil
    }

    /// A sentence with the answer of the model given by hand: what the bundled model says does not matter.
    private func type(_ model: KeyboardModel) {
        for key in Self.keys { model.press(.char(key)) }
        KeyboardModel.key2TextEngine.cancelPending()
        _ = model.bridge?.insertGenerated([Self.sentence], ifBuffer: Self.keys)
        model.update()
    }

    /// The user chooses another keyboard.
    private func leave(_ field: FakeHostField) {
        field.cutOff()
        hide()
        field.reconnect()
    }

    /// iOS frees a shown keyboard without `viewDidDisappear`, as in the MF15 tests. Nobody but the controller closes the model.
    private func showAndFree(_ field: UITextDocumentProxy, _ body: (KeyboardViewController, KeyboardModel) throws -> Void) throws {
        weak var freed: KeyboardViewController?
        try autoreleasepool {
            let shown = KeyboardViewController()
            shown.hostProxyForTesting = field
            shown.loadViewIfNeeded()
            shown.beginAppearanceTransition(true, animated: false)
            shown.endAppearanceTransition()
            freed = shown
            try body(shown, try XCTUnwrap(shown.modelForLeakTest))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(freed, "positive control: freed")
    }

    private func typeEnglish(_ model: KeyboardModel) {
        model.switchPage(.english)
        for key in "hello" { model.typeEnglishCharacter(String(key)) }
    }

    private func assertNoDraft(_ field: FakeHostField, _ text: String, _ what: String) throws {
        let model = try show(field)
        XCTAssertFalse(model.isDraftOpen, what)
        XCTAssertEqual(field.text, text, what)
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "\(what): gone for good")
        hide()
    }

    func testDF24TheSentenceIsBackOnceAndNotConfirmed() throws {
        _ = try requireBundledKey2TextV4()
        for (before, after, counts) in [("", "", false), ("前文", "", false), ("前文", "後文", false), ("前文\n", "", true)] {
            let what = "\(before)|\(after), counts marked text \(counts)"
            let field = FakeHostField(before, after: after, countsMarked: counts)
            type(try show(field))
            XCTAssertEqual(field.marked, Self.sentence, "\(what): positive control")
            leave(field)
            XCTAssertEqual(field.text, before + after, "\(what): while another keyboard is there")

            let model = try show(field)
            XCTAssertEqual(field.marked, Self.sentence, what)
            XCTAssertEqual(field.sends, 0, "\(what): not confirmed")
            XCTAssertEqual(model.bridge?.session.buffer, Self.keys, what)
            XCTAssertTrue(model.isComposing && !model.candidates.isEmpty, what)
            XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, what)
            model.press(.backspace)
            XCTAssertEqual(model.bridge?.session.buffer, String(Self.keys.dropLast()), "\(what): it can be changed")
            model.press(.char("3"))
            KeyboardModel.key2TextEngine.cancelPending()
            _ = model.bridge?.insertGenerated([Self.sentence], ifBuffer: Self.keys)
            model.press(.enter)
            XCTAssertEqual(field.text, before + Self.sentence + after, "\(what): once")
            leave(field)
            try assertNoDraft(field, before + Self.sentence + after, "\(what): after it was sent")
        }
    }

    func testDF24TheEnglishSentenceToo() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        let model = try show(field)
        model.switchPage(.english)
        for key in "hello" { model.typeEnglishCharacter(String(key)) }
        XCTAssertTrue(model.isEnglishComposing, "positive control")
        leave(field)
        XCTAssertEqual(field.text, "前文")
        let back = try show(field)
        XCTAssertEqual(back.activePage, .english)
        XCTAssertEqual(field.marked, "hello")
        XCTAssertEqual(back.englishComposition.keys, "hello")
        back.pressDirectReturn(confirming: true)  // what the return key of the English page does
        XCTAssertEqual(field.text.lowercased(), "前文hello")
    }

    /// The host kept the sentence, or the last write reached the field after all: giving it back would double it.
    func testDF24NeverTwice() throws {
        _ = try requireBundledKey2TextV4()
        for how in ["the app keeps the marked text", "the last write arrives"] {
            let field = FakeHostField("前文")
            type(try show(field))
            if how == "the app keeps the marked text" { field.before += field.marked; field.cutOff() }
            hide()
            field.reconnect()
            XCTAssertEqual(field.text, "前文" + Self.sentence, "\(how): positive control")
            try assertNoDraft(field, "前文" + Self.sentence, how)
        }
    }

    /// 傳送 empties the field while the draft is not confirmed. No key follows: the next thing is another keyboard, or iOS frees
    /// this one. What was sent must not come back.
    func testDF24NotAfterTheAppTookTheDraft() throws {
        _ = try requireBundledKey2TextV4()
        for (before, english) in [("", false), ("前文", false), ("", true), ("前文", true)] {
            for (isFreed, isUpdated) in [(false, false), (true, false), (false, true), (true, true)] {
                let what = "\(before)|, English \(english), freed \(isFreed), new candidates \(isUpdated)"
                let field = FakeHostField(before)
                func sends(_ vc: KeyboardViewController, _ model: KeyboardModel) {
                    if english { typeEnglish(model) } else { type(model) }
                    XCTAssertEqual(field.marked, english ? "hello" : Self.sentence, "\(what): positive control")
                    if before.isEmpty { field.empty() } else { field.emptyDraft() }
                    vc.textDidChange(nil)
                    if isUpdated { model.update() }  // an answer of the model: the same text, other candidates
                    XCTAssertTrue(model.isDraftOpen, "\(what): positive control, the keyboard still has it")
                    field.cutOff()
                }
                if isFreed {
                    try showAndFree(field, sends)
                } else {
                    let model = try show(field)
                    sends(vc, model)
                    hide()
                }
                field.reconnect()
                try assertNoDraft(field, before, what)
            }
        }
    }

    /// A host that does not say whether the field is a password field: nothing is kept there, given back there or recorded.
    func testDF24NotWhenTheHostDoesNotSayWhatFieldItIs() throws {
        _ = try requireBundledKey2TextV4()
        let unknown = UnknownSecurityHostProxy()
        let model = try show(unknown)
        type(model)
        XCTAssertTrue(model.isDraftOpen, "positive control")
        hide()
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "typed there")

        // The host stops saying it after the draft was typed.
        for isFreed in [false, true] {
            let field = FakeHostField("hello", id: unknown.id)
            unknown.before = "hello"
            if isFreed {
                try showAndFree(field) { vc, model in
                    type(model)
                    vc.hostProxyForTesting = unknown
                    vc.textDidChange(nil)
                }
            } else {
                type(try show(field))
                vc.hostProxyForTesting = unknown
                hide()
            }
            XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "at the end, freed \(isFreed)")
        }

        let field = FakeHostField("hello", id: unknown.id)
        unknown.before = "hello"
        type(try show(field))
        leave(field)
        XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "positive control")
        let back = try show(unknown)
        XCTAssertFalse(back.isDraftOpen, "when it is back")
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft)
        hide()
    }

    /// What the host does right after it told an identifier.
    private enum Change: CaseIterable { case otherText, sameText, password, noIdentifier, unknownKind }

    /// The host changes the field right after it told an identifier, at every place where the keyboard asks for one while it
    /// comes back: the draft of field A gets into no other field. One place is left, right after the last identifier before the
    /// write, for a field that shows the same text (Spec 065, known limits); the new keyboard has no draft then either.
    func testDF24NeverIntoAFieldThatCameInBetween() throws {
        _ = try requireBundledKey2TextV4()
        for english in [false, true] {
            for change in Change.allCases {
                var reads = 0, at = 0, lastRead: Int?, reached: [Int] = []  // at 0 nothing changes
                repeat {
                    try autoreleasepool {
                        let what = "English \(english), \(change), read \(at)"
                        let old = change == .noIdentifier ? "" : "甲欄", field = FakeHostField(old), unknown = UnknownSecurityHostProxy()
                        let first = try show(field)
                        if english { typeEnglish(first) } else { type(first) }
                        leave(field)
                        XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "\(what): positive control")
                        var hasChanged = false, wasThere = false
                        reads = 0
                        field.didTellIdentifier = { [unowned self, unowned field] in
                            reads += 1
                            guard reads == at else { return }
                            (hasChanged, wasThere) = (true, !field.marked.isEmpty)
                            if change == .unknownKind {
                                (unknown.id, unknown.before) = (field.id!, old)
                                vc.hostProxyForTesting = unknown
                            } else {
                                become(change, field)
                            }
                        }
                        field.didWrite = { [unowned field] in
                            if at == 0, lastRead == nil, !field.marked.isEmpty { lastRead = reads }
                        }
                        let model = try show(field)
                        (field.didTellIdentifier, field.didWrite) = (nil, nil)
                        if hasChanged {
                            if change == .unknownKind {
                                // Another proxy: what `field` got before the change was given back into its own field.
                                XCTAssertEqual(unknown.marks.filter { !$0.isEmpty }, [], what)
                                XCTAssertEqual(field.marked.isEmpty, !wasThere, "\(what): and nothing after it")
                            } else if field.writes.contains(where: { !$0.isEmpty }) {
                                reached.append(at)
                            } else {
                                XCTAssertEqual(field.text, change == .otherText ? "乙欄" : change == .sameText ? "甲欄" : "", what)
                            }
                            // It was given back into A before the change: then it is an open draft like any other.
                            if !wasThere { XCTAssertFalse(model.isDraftOpen, "\(what): the new keyboard has nothing left") }
                            if change != .unknownKind, change != .noIdentifier {
                                vc.textDidChange(nil)
                                XCTAssertFalse(model.isDraftOpen, "\(what): after the host reported")
                            }
                        } else {
                            XCTAssertEqual(field.marked, english ? "hello" : Self.sentence, "\(what): positive control, no change")
                            XCTAssertTrue(model.isDraftOpen, what)
                        }
                        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "\(what): gone for good")
                        hide()
                        KeyboardModel.draftKeeper.forget()
                    }
                    at += 1
                } while reads >= at - 1 && at < 80
                XCTAssertGreaterThan(at, 3, "positive control: the keyboard asked")
                XCTAssertLessThan(at, 80, "every read was tried")
                try assertReached(reached, change, lastRead, "English \(english)")
            }
        }
    }

    /// The same while the keyboard closes. Text that was inserted cannot be taken back, so one place is left: right after the
    /// very last identifier, a new field that shows the same text (Spec 065, known limits).
    func testDF24TheLastWriteGoesIntoNoFieldThatCameInBetween() throws {
        _ = try requireBundledKey2TextV4()
        for english in [false, true] {
            for change in Change.allCases where change != .unknownKind {
                var reads = 0, at = 0, lastRead: Int?, reached: [Int] = []  // at 0 nothing changes
                repeat {
                    try autoreleasepool {
                        let what = "English \(english), \(change), read \(at)"
                        let field = FakeHostField(change == .noIdentifier ? "" : "甲欄"), first = try show(field)
                        if english { typeEnglish(first) } else { type(first) }
                        XCTAssertFalse(field.marked.isEmpty, "\(what): positive control")
                        var hasChanged = false
                        reads = 0
                        field.didTellIdentifier = { [unowned self, unowned field] in
                            reads += 1
                            guard reads == at else { return }
                            hasChanged = true
                            become(change, field)
                        }
                        let old = field.writes.count
                        field.didWrite = { [unowned field] in
                            if at == 0, lastRead == nil, field.writes.dropFirst(old).contains(where: { !$0.isEmpty }) { lastRead = reads }
                        }
                        hide()
                        (field.didTellIdentifier, field.didWrite) = (nil, nil)
                        if hasChanged {
                            if field.writes.contains(where: { !$0.isEmpty }) { reached.append(at) }
                            // While the identifier is away the closed keyboard keeps it, as before; it wrote nothing.
                            if change != .noIdentifier { XCTAssertFalse(first.isDraftOpen, "\(what): nothing left to write") }
                        }
                        KeyboardModel.draftKeeper.forget()
                    }
                    at += 1
                } while reads >= at - 1 && at < 80
                XCTAssertGreaterThan(at, 3, "positive control: the keyboard asked")
                XCTAssertLessThan(at, 80, "every read was tried")
                try assertReached(reached, change, lastRead, "English \(english)")
            }
        }
    }

    /// `reached`: the reads after which the host changed the field and the draft was written there all the same. `lastRead`: the
    /// last one before the write, measured without a change.
    private func assertReached(_ reached: [Int], _ change: Change, _ lastRead: Int?, _ what: String) throws {
        let lastRead = try XCTUnwrap(lastRead, "\(what), \(change): positive control, it was written")
        XCTAssertGreaterThan(lastRead, 0, "\(what), \(change): positive control, the keyboard asked before it")
        let mayReach = change == .sameText || change == .noIdentifier ? [lastRead] : []
        XCTAssertEqual(reached.filter { !mayReach.contains($0) }, [], "\(what), \(change), the only place is \(mayReach)")
    }

    /// The draft went into field A, and inside that write the focus went to a field with marked text of its own, behind another
    /// proxy: that text is not touched.
    func testDF24TheMarkedTextOfAnotherFieldStays() throws {
        _ = try requireBundledKey2TextV4()
        for english in [false, true] {
            let field = FakeHostField("甲欄"), other = FakeHostField("甲欄")
            other.setMarkedText("組", selectedRange: NSRange(location: 1, length: 0))
            let first = try show(field)
            if english { typeEnglish(first) } else { type(first) }
            leave(field)
            var hasChanged = false
            field.didWrite = { [unowned self, unowned field] in
                guard !hasChanged, !field.marked.isEmpty else { return }
                hasChanged = true
                vc.hostProxyForTesting = other
            }
            let model = try show(field)
            field.didWrite = nil
            XCTAssertTrue(hasChanged, "positive control: it was written into its own field")
            XCTAssertEqual(field.marked, english ? "hello" : Self.sentence)
            XCTAssertFalse(model.isDraftOpen, "English \(english)")
            XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft)
            vc.textDidChange(nil)
            hide()
            XCTAssertEqual(other.marked, "組", "English \(english)")
            XCTAssertEqual(other.writes, ["組"], "English \(english): nothing was written there")
        }
    }

    private func become(_ change: Change, _ field: FakeHostField) {
        field.emptyDraft()
        field.id = change == .noIdentifier ? nil : UUID()
        if change == .otherText { field.before = "乙欄" }
        if change == .password { (field.before, field.isSecureTextEntry) = ("", true) }
    }

    func testDF24NotWhenAnythingElseHappened() throws {
        _ = try requireBundledKey2TextV4()
        let cases: [(String, (FakeHostField) -> Void)] = [
            ("another keyboard wrote", { $0.before += "好" }),
            ("the text before was deleted", { $0.before = "" }),
            ("text behind the caret", { $0.after = "好" }),
            ("another field", { $0.id = UUID() }),
            ("no identifier", { $0.id = nil }),
            ("a password field", { $0.isSecureTextEntry = true }),
            ("the records were cleared", { _ in IOSAppGroup.defaults.set(UUID().uuidString, forKey: IOSDeviceRecords.askedKey) }),
        ]
        let asked = IOSAppGroup.defaults.object(forKey: IOSDeviceRecords.askedKey)
        defer { IOSAppGroup.defaults.set(asked, forKey: IOSDeviceRecords.askedKey) }
        for (name, change) in cases {
            let field = FakeHostField("前文"), id = field.id
            type(try show(field))
            leave(field)
            XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "\(name): positive control")
            change(field)
            try assertNoDraft(field, field.text, name)
            (field.id, field.isSecureTextEntry, field.before, field.after) = (id, false, "前文", "")
            try assertNoDraft(field, "前文", "\(name): also not later in its own field")
        }
    }

    /// The draft of a password field is never kept, and a new draft is not touched.
    func testDF24PasswordFieldAndNewDraft() throws {
        _ = try requireBundledKey2TextV4()
        let secret = FakeHostField()
        secret.isSecureTextEntry = true
        let model = try show(secret)
        for key in "abc" { model.press(.char(key)) }
        hide()
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft)

        let field = FakeHostField("前文")
        type(try show(field))
        leave(field)
        let back = try show(field)
        back.press(.enter)
        XCTAssertEqual(field.text, "前文" + Self.sentence)
        back.press(.char("j"))
        back.appeared()
        XCTAssertEqual(back.bridge?.session.buffer, "j")
        XCTAssertEqual(field.text, "前文" + Self.sentence + field.marked)
    }

    func testDF24NothingAfterTheDraftWasDeleted() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        let model = try show(field)
        for key in "ji3" { model.press(.char(key)) }
        for _ in 0 ..< 3 { model.press(.backspace) }
        XCTAssertFalse(model.isDraftOpen)
        leave(field)
        try assertNoDraft(field, "前文", "deleted")
    }

    /// iOS freed the controller without `viewDidDisappear`: the draft is kept from there, and nothing is written.
    func testDF24AfterTheControllerIsGone() throws {
        _ = try requireBundledKey2TextV4()
        for secure in [false, true] {
            let field = FakeHostField("前文")
            var writes = 0
            try showAndFree(field) { _, model in
                if secure { field.isSecureTextEntry = true }
                type(model)
                writes = field.writes.count
            }
            XCTAssertEqual(field.writes.count, writes)
            XCTAssertEqual(KeyboardModel.draftKeeper.holdsDraft, !secure)
            field.cutOff()
            field.reconnect()
            field.isSecureTextEntry = false
            let before = field.text
            _ = try show(field)
            XCTAssertEqual(field.text, before + (secure ? "" : Self.sentence))
            hide()
        }
    }

    /// An older keyboard is freed while a newer one is in front: the newer one goes on, and the old draft does not come up later.
    func testDF24AnOlderKeyboardThatIsFreedChangesNothing() throws {
        _ = try requireBundledKey2TextV4()
        let old = FakeHostField("甲欄"), new = FakeHostField("乙欄")
        var front: KeyboardModel?
        try showAndFree(old) { _, model in
            type(model)
            front = try show(new)
            type(try XCTUnwrap(front))
        }
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft)
        XCTAssertEqual(front?.bridge?.session.buffer, Self.keys)
        XCTAssertEqual(new.text, "乙欄" + Self.sentence)
    }

    /// Spec 053 MF14: two newer keyboards evict this one while its field still shows the marked text. The newest is in the same
    /// field: it goes on with the sentence, once. Unless the app emptied the field meanwhile: then the sentence may have been
    /// sent. In another field the sentence is dropped, like any draft that does not fit.
    func testDF24AfterAnEviction() throws {
        _ = try requireBundledKey2TextV4()
        for (isTaken, isSameField) in [(false, true), (true, true), (false, false)] { try evicted(isTaken, isSameField) }
    }

    private func evicted(_ isTaken: Bool, _ isSameField: Bool) throws {
        let what = "emptied \(isTaken), same field \(isSameField)"
        KeyboardViewController.resetAttachedControllersForTesting()
        let field = FakeHostField(), other = FakeHostField("別欄")
        type(try show(field))
        let first = try XCTUnwrap(vc)
        var windows = [try XCTUnwrap(window)]
        vc = nil
        _ = try show(other)
        windows.append(window)
        vc = nil
        XCTAssertTrue(first.modelForLeakTest?.isDraftOpen == true, "\(what): positive control: not evicted yet")
        if isTaken { field.empty() }
        let model = try show(isSameField ? field : other)
        XCTAssertNil(first.modelForLeakTest, "\(what): positive control: evicted")
        let isBack = isSameField && !isTaken
        XCTAssertEqual(model.bridge?.session.buffer, isBack ? Self.keys : "", what)
        XCTAssertEqual(model.isDraftOpen, isBack, what)
        XCTAssertEqual(field.text, isTaken ? "" : Self.sentence, "\(what): once")
        XCTAssertEqual(field.sends, 0, "\(what): MF13: an eviction confirms nothing")
        XCTAssertEqual(other.text, "別欄", what)
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "\(what): gone for good")
        if isBack {
            model.press(.enter)
            XCTAssertEqual(field.text, Self.sentence, "\(what): once, also when it is confirmed")
        }
        hide()
        windows.forEach { $0.rootViewController = nil; $0.isHidden = true }
    }

    // MARK: - Spec 053 MF21: what the Developer Mode record says about it

    /// The rows about drafts that `body` adds, with a record that is empty and on.
    private func draftRows(developerMode: Bool = true, _ body: () throws -> Void) throws -> [IOSMemoryFlightEntry] {
        let wasOn = settings.developerModeEnabled
        defer { settings.developerModeEnabled = wasOn; IOSMemoryFlightRecorder.shared.clear() }
        settings.developerModeEnabled = developerMode
        IOSMemoryFlightRecorder.shared.clear()
        try body()
        return IOSMemoryFlightRecorder.shared.entries().filter { $0.draft != nil }
    }

    func testMF21ClosingAndComingBackAreRecorded() throws {
        _ = try requireBundledKey2TextV4()
        var rows = try draftRows {
            let field = FakeHostField("前文")
            type(try show(field)); leave(field)
            _ = try show(field)
            XCTAssertEqual(field.marked, Self.sentence, "positive control")
        }
        XCTAssertEqual(rows.map(\.event), [.draftClosed, .draftChecked])
        XCTAssertEqual(rows.map(\.draft?.outcome), [.keptAndWritten, .restoreCalled])
        XCTAssertEqual(rows.map(\.draft?.hasDraft), [true, true])
        XCTAssertNotNil(rows.first?.draft?.secondsSinceInput)
        XCTAssertNotNil(rows.last?.draft?.secondsSinceClose)
        hide()
        KeyboardModel.draftKeeper.forget()

        rows = try draftRows { let field = FakeHostField("前文"); _ = try show(field); leave(field); _ = try show(field) }
        XCTAssertEqual(rows.map(\.draft), [IOSDraftRecord(hasDraft: false, outcome: .noDraft)], "nothing typed")
        hide()

        rows = try draftRows {
            let field = FakeHostField("前文")
            type(try show(field)); leave(field)
            field.before += "好"
            _ = try show(field)
        }
        XCTAssertEqual(rows.map(\.draft?.outcome), [.keptAndWritten, .otherText])
    }

    /// The proxy takes the call but the text reaches no field, as measured in iOS: nothing tells, so the row says only that it
    /// was called.
    func testMF21RestoreCalledDoesNotSayThatTheTextIsThere() throws {
        _ = try requireBundledKey2TextV4()
        let rows = try draftRows {
            let field = FakeHostField("前文")
            type(try show(field)); leave(field)
            field.cutOff()
            _ = try show(field)
            XCTAssertEqual(field.text, "前文", "positive control: it did not arrive")
        }
        XCTAssertEqual(rows.map(\.draft?.outcome), [.keptAndWritten, .restoreCalled])
    }

    /// iOS freed the controller itself: the row is still written, by what was last sure about the field.
    func testMF21TheRowIsWrittenWhenTheControllerIsGone() throws {
        _ = try requireBundledKey2TextV4()
        for (name, developerMode, expected) in [("ordinary", true, 1), ("password", true, 0), ("no identifier", true, 0),
                                                ("Developer Mode off", false, 0)] {
            let rows = try draftRows(developerMode: developerMode) {
                _ = try show(FakeHostField())  // switches the record of this process on
                hide()
                IOSMemoryFlightRecorder.shared.clear()
                let field = FakeHostField("前文")
                if name == "password" { field.isSecureTextEntry = true }
                if name == "no identifier" { field.id = nil }
                try showAndFree(field) { _, model in type(model) }
            }
            XCTAssertEqual(rows.count, expected, name)
            XCTAssertEqual(rows.first?.draft?.outcome, expected == 1 ? .kept : nil, name)
            KeyboardModel.draftKeeper.forget()
        }
    }

    func testMF21NothingAboutPasswordAndUnknownFields() throws {
        _ = try requireBundledKey2TextV4()
        let unknown = UnknownSecurityHostProxy()
        for isThereFromTheStart in [true, false] {
            let rows = try draftRows {
                unknown.before = "hello"
                type(try show(isThereFromTheStart ? unknown : FakeHostField("hello", id: unknown.id)))
                vc.hostProxyForTesting = unknown
                hide()
                _ = try show(unknown)
            }
            XCTAssertEqual(rows, [], "the host does not say what field it is, from the start \(isThereFromTheStart)")
            hide()
            KeyboardModel.draftKeeper.forget()
        }
        for name in ["password", "no identifier"] {
            let rows = try draftRows {
                let field = FakeHostField("前文")
                if name == "password" { field.isSecureTextEntry = true } else { field.id = nil }
                let model = try show(field)
                for key in "ji3" { model.press(.char(key)) }
                leave(field)
                _ = try show(field)
            }
            XCTAssertEqual(rows, [], name)
            hide()
            KeyboardModel.draftKeeper.forget()
        }
    }
}
