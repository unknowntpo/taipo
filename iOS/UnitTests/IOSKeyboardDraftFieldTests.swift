import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 065 on the real keyboard controller and model: a draft never follows the focus into another field, and
/// never disappears while the user types on in its own field.
@MainActor
final class IOSKeyboardDraftFieldTests: XCTestCase {
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let settings = IOSKey2TextSettings()
    private let trials = GboardTrialSettings()
    private var saved: (key2Text: Bool, english: Bool, trial: Any?)!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.key2textEnabled, settings.enKey2TextEnabled,
                 IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey))
        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
    }

    override func tearDown() async throws {
        close()
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.key2textEnabled = saved.key2Text
        settings.enKey2TextEnabled = saved.english
        IOSAppGroup.defaults.set(saved.trial, forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
    }

    private func close() {
        if vc != nil, window?.isHidden == false {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        vc = nil
    }

    private func open(_ field: FakeHostField, trial: Bool = false, page: KeyboardPage = .zhuyin) throws -> KeyboardModel {
        try XCTSkipUnless(KeyboardModel.key2TextEngine.isModelBundled, "no bundled model")
        return try show(field, trial: trial, page: page)
    }

    /// The keyboard on `field`, with or without the bundled model.
    private func show(_ field: FakeHostField, trial: Bool = false, page: KeyboardPage = .zhuyin) throws -> KeyboardModel {
        close()
        trials.setEnabled(.segmentPrefixCommit, trial)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        model.switchPage(page)
        return model
    }

    /// `told`: the host calls the keyboard back, first while no field has the focus, as measured in UIKit fields.
    private func go(to b: FakeHostField, from a: FakeHostField, told: Bool, _ model: KeyboardModel) {
        a.loseFocus()
        if told {
            vc.hostProxyForTesting = FakeHostField(id: nil)
            model.hostChanged()
        }
        vc.hostProxyForTesting = b
        if told {
            model.hostChanged()
            model.hostSelectionChanged()
        }
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ what: String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { run(0.02) }
        XCTAssertTrue(condition(), "timed out: \(what)")
    }

    private static let moves: [(name: String, act: (KeyboardModel) -> Void, b: String)] = [
        ("u", { $0.press(.char("u")) }, "一"),
        ("Enter", { $0.press(.enter) }, "\n"),
        ("return key", { $0.pressDirectReturn() }, "\n"),
        ("space key", { $0.pressDirectSpace() }, " "),
        ("punctuation", { $0.press(.punctuation("，")) }, "，"),
        ("symbol", { $0.insertDirect("1") }, "1"),
        ("candidate", { $0.tap(0) }, ""),
        ("candidate by text", { $0.tapCandidate(snapshotIndex: 0, text: $0.candidates.first ?? "我朋友") }, ""),
        ("grain", { $0.inlineDraft.expand(); $0.inlineDraft.openGridForTesting(0); $0.inlineDraft.pick("窩") }, ""),
        ("prefix word", { m in m.segmentPrefixes.first.map { m.tapSegmentPrefix($0) } }, ""),
        ("settings timer", { $0.refreshStatus() }, ""),
        ("keyboard closes", { $0.disappeared(commitToHost: true) }, ""),
        ("nothing, a late answer", { _ in }, ""),
    ]

    /// DF1: A holds 「我朋友」 unsent, the keyboard stays, the focus goes to B. Whatever is done next, B gets only its
    /// own key and A nothing, with the trial on and off, also when the host told the keyboard nothing about the move.
    func testDF1NothingOfTheOldDraftIsWrittenInAnotherField() throws {
        _ = try requireBundledKey2TextV4()
        for trial in [false, true] {
            for told in [true, false] {
                for (name, act, expected) in Self.moves {
                    let what = "\(name), trial \(trial), told \(told)"
                    let a = FakeHostField("甲欄"), b = FakeHostField()
                    let model = try open(a, trial: trial)
                    for key in "ji3q/6u.3" { model.press(.char(key)) }
                    if name != "nothing, a late answer" {
                        wait("the answer, \(what)") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
                        XCTAssertEqual(a.marked, "我朋友", what)
                    }
                    go(to: b, from: a, told: told, model)
                    if told { XCTAssertFalse(model.isComposing, what) }
                    act(model)
                    run(0.4)
                    XCTAssertEqual(b.text, expected, what)
                    XCTAssertFalse(b.writes.contains { $0.contains("我") || $0.contains("窩") || $0.contains("友") || $0.isEmpty }, "\(what): \(b.writes)")
                    XCTAssertEqual(a.writes, [], what)
                }
            }
        }
    }

    /// DF1: the same on the English page: the new field gets neither the sentence nor an empty marked text.
    func testDF1TheEnglishDraftStaysToo() throws {
        _ = try requireBundledKey2TextV4()
        for told in [true, false] {
            for secure in [false, true] {
                let a = FakeHostField("A "), b = FakeHostField()
                let model = try open(a, page: .english)
                for key in "hello" { model.typeEnglishCharacter(String(key)) }
                try XCTSkipUnless(model.isEnglishComposing, "no English model")
                a.loseFocus()
                vc.hostProxyForTesting = b
                model.secureInputOverrideForTesting = secure
                if told { model.hostChanged() }
                model.typeEnglishCharacter("x")
                run(0.4)
                XCTAssertEqual(b.text, "x", "told \(told), secure \(secure)")
                XCTAssertFalse(b.writes.contains { $0.isEmpty || $0.contains("h") }, "\(b.writes)")
                XCTAssertEqual(a.writes, [])
            }
        }
    }

    /// DF2: typing on in one field keeps the whole draft, whatever the host tells: its echo late, cut short, empty or
    /// missing, no identifier, or one that comes late. Enter sends the sentence once.
    func testDF2TheDraftStaysWhileTypingInItsField() throws {
        _ = try requireBundledKey2TextV4()
        var shown = ""
        let hosts: [(String, ((String) -> String?)?)] = [
            ("real", nil), ("late", { _ in shown }), ("cut short", { String($0.suffix(2)) }), ("empty", { _ in "" }),
            ("missing", { _ in nil }), ("only line ends", { _ in "\n" }),
        ]
        for (name, tells) in hosts {
            for id in ["own", "none", "late"] {
                for countsMarked in [true, false] {
                    let what = "\(name), identifier \(id), counts marked \(countsMarked)"
                    let field = FakeHostField("前文", id: id == "own" ? UUID() : nil, countsMarked: countsMarked)
                    shown = "前文"
                    field.tells = tells
                    let model = try open(field)
                    var typed = ""
                    for key in "ji3q/6u.3" {
                        let before = countsMarked ? field.before + field.marked : field.before
                        model.press(.char(key))
                        typed.append(key)
                        // The host answers after the window in which the keyboard ignores its own echo.
                        if typed.count % 3 == 0 { run(0.17) }
                        if id == "late", typed.count == 3 { field.id = UUID() }
                        model.hostChanged()
                        model.hostSelectionChanged()
                        XCTAssertEqual(model.bridge?.session.buffer, typed, what)
                        shown = before
                    }
                    model.press(.enter)
                    XCTAssertEqual(field.before, "前文我朋友", what)
                    XCTAssertEqual(field.sends, 1, what)
                }
            }
        }
    }

    /// DF2: a host without identifier and text still gets the model's answer after a pause.
    func testDF2TheAnswerIsWrittenInAHostThatTellsNothing() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(id: nil)
        field.tells = { _ in nil }
        let model = try open(field)
        for key in "ji3q/6u.3" { model.press(.char(key)) }
        wait("the answer") { field.marked == "我朋友" && model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(field.sends, 0)
    }

    /// A holds 「我朋友」, the host reports that the focus left, and has no identifier yet.
    private func draftThenNoIdentifier(_ a: FakeHostField, trial: Bool = false) throws -> KeyboardModel {
        let model = try open(a, trial: trial)
        for key in "ji3q/6u.3" { model.press(.char(key)) }
        wait("the answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(a.marked, "我朋友")
        return model
    }

    /// DF5: keys typed while the host has no identifier wait. In another field the first of them is its first key;
    /// nothing else writes meanwhile.
    func testDF5KeysDuringTheMoveGoToTheNewField() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), nowhere = FakeHostField(id: nil), b = FakeHostField()
        let model = try draftThenNoIdentifier(a)
        a.loseFocus()
        vc.hostProxyForTesting = nowhere
        model.hostChanged()
        model.tap(0)
        model.tapCandidate(snapshotIndex: 0, text: model.candidates.first ?? "")
        for key in "ji3" { model.press(.char(key)) }
        XCTAssertEqual(nowhere.writes, [])
        vc.hostProxyForTesting = b
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "ji3")
        model.press(.enter)
        XCTAssertEqual(b.text, "我")
        XCTAssertEqual(nowhere.writes + a.writes, [])
        XCTAssertFalse(b.writes.contains { $0.contains("友") || $0.isEmpty }, "\(b.writes)")
    }

    /// DF5: the same when the next key comes after the new identifier but before the host reports it.
    func testDF5TheNextKeyFindsTheNewField() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField(), b = FakeHostField()
        let model = try draftThenNoIdentifier(a)
        a.loseFocus()
        vc.hostProxyForTesting = FakeHostField(id: nil)
        model.hostChanged()
        model.press(.char("j"))
        vc.hostProxyForTesting = b
        for key in "i3" { model.press(.char(key)) }
        XCTAssertEqual(model.bridge?.session.buffer, "ji3")
        XCTAssertEqual(b.marked, "我")
    }

    /// DF8: a finger holds a candidate of A while a key waits, and lifts when B has the focus but is not reported. The
    /// check before the tap lets the key go into B; the tap is void. The same for a word of the segment trial and a grain.
    func testDF8AHeldCandidateDoesNotReplaceTheNewKey() throws {
        _ = try requireBundledKey2TextV4()
        let taps: [(String, (KeyboardModel) -> () -> Void)] = [
            ("candidate", { m in { m.tap(0) } }),
            ("candidate by text", { m in let text = m.candidates.first ?? ""; return { m.tapCandidate(snapshotIndex: 0, text: text) } }),
            ("prefix word", { m in let word = m.segmentPrefixes.first; return { word.map { m.tapSegmentPrefix($0) } } }),
            ("grain", { m in m.inlineDraft.expand(); m.inlineDraft.openGridForTesting(0); return { m.inlineDraft.pick("窩") } }),
        ]
        for (name, press) in taps {
            let a = FakeHostField("甲欄"), nowhere = FakeHostField(id: nil), b = FakeHostField()
            let model = try draftThenNoIdentifier(a, trial: true)
            let lift = press(model)
            a.loseFocus()
            vc.hostProxyForTesting = nowhere
            model.hostChanged()
            model.press(.char("u"))
            vc.hostProxyForTesting = b
            lift()
            XCTAssertEqual(model.bridge?.session.buffer, "u", name)
            XCTAssertEqual(b.sends, 0, name)
            XCTAssertFalse(b.writes.contains { $0.contains("我") || $0.contains("窩") || $0.contains("友") }, "\(name): \(b.writes)")
            XCTAssertEqual(nowhere.writes + a.writes, [], name)
        }
    }

    /// DF8: after a send the host tells its text late and cut on the left. The next draft keeps every key.
    func testDF8LateTextThatIsCutKeepsTheDraft() throws {
        _ = try requireBundledKey2TextV4()
        for (old, window) in [("甲乙丙", 3), ("甲" + String(repeating: "乙", count: 199), 200)] {
            for after in 0 ... 3 {
                let field = FakeHostField(old)
                var isLate = true
                field.tells = { isLate ? old : String($0.suffix(window)) }
                let model = try open(field)
                model.insertDirect("丁")
                for (i, key) in "ji3".enumerated() {
                    if i == after { isLate = false }
                    model.press(.char(key))
                }
                isLate = false
                model.hostChanged()
                XCTAssertEqual(model.bridge?.session.buffer, "ji3", "\(window) characters, after \(after) keys")
                XCTAssertEqual(field.before, old + "丁")
            }
        }
    }

    /// DF8: the wait for B ran out, a key then finds B without a report, and the focus goes on to C: that key waits too.
    func testDF8TheNextMoveHasItsOwnWait() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), nowhere = FakeHostField(id: nil), b = FakeHostField(), c = FakeHostField()
        let model = try draftThenNoIdentifier(a)
        a.loseFocus()
        vc.hostProxyForTesting = nowhere
        model.hostChanged()
        run(DraftFocusGate.limit + 0.1)
        vc.hostProxyForTesting = b
        model.press(.char("u"))
        XCTAssertEqual(model.bridge?.session.buffer, "u")
        b.loseFocus()
        vc.hostProxyForTesting = nowhere
        model.hostChanged()
        model.press(.char("u"))
        XCTAssertEqual(nowhere.writes + c.writes, [], "not before C is known")
        vc.hostProxyForTesting = c
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "u")
        XCTAssertEqual(nowhere.writes + a.writes + b.writes, [])
        wait("its own key, after the pause") { c.marked == "一" }
    }

    /// DF8: the identifier is gone and nothing was reported: the key waits, Enter and a candidate write nothing.
    func testDF8AKeyWaitsBeforeTheReport() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), nowhere = FakeHostField(id: nil), b = FakeHostField()
        let model = try draftThenNoIdentifier(a)
        a.loseFocus()
        vc.hostProxyForTesting = nowhere
        model.tap(0)
        model.press(.char("u"))
        XCTAssertEqual(nowhere.writes, [])
        vc.hostProxyForTesting = b
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "u")
        wait("its own key, after the pause") { b.marked == "一" }
    }

    /// Spec 062 TG5 while Spec 065 waits: the trial is switched off while the host has no identifier. The lock goes at
    /// once, nothing is written; back in the field the draft goes on whole.
    func testDF5SwitchingTheTrialOffDuringTheMoveEndsTheLock() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), id = a.id
        let model = try draftThenNoIdentifier(a, trial: true)
        model.tapSegmentPrefix(try XCTUnwrap(model.segmentPrefixes.first))
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 1)
        a.id = nil
        model.hostChanged()
        let before = a.writes
        trials.setEnabled(.segmentPrefixCommit, false)
        model.refreshStatus()
        XCTAssertEqual(model.bridge?.session.segmentLockCount, 0)
        XCTAssertEqual(model.segmentPrefixes, [])
        XCTAssertEqual(a.writes, before, "nothing while the field is not known")
        a.id = id
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "ji3q/6u.3")
        XCTAssertEqual(a.marked, "我朋友")
        model.press(.enter)
        XCTAssertEqual(a.text, "甲欄我朋友")
        XCTAssertEqual(a.sends, 1)
    }

    /// DF5: the same identifier comes back: the keys join the old draft, in order, and Enter sends it once.
    func testDF5BackInTheSameField() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), id = a.id
        let model = try draftThenNoIdentifier(a)
        a.id = nil
        model.hostChanged()
        let before = a.writes
        for key in "ji3" { model.press(.char(key)) }
        XCTAssertEqual(a.writes, before, "nothing yet")
        a.id = id
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "ji3q/6u.3ji3")
        wait("the answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        let sentence = a.marked
        XCTAssertTrue(sentence.hasPrefix("我朋友"), sentence)
        model.press(.enter)
        XCTAssertEqual(a.text, "甲欄" + sentence)
        XCTAssertEqual(a.sends, 1)
    }

    /// DF5: no identifier comes: after the limit the keys join the old draft, and later keys do not wait again.
    func testDF5TheWaitEnds() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄")
        let model = try draftThenNoIdentifier(a)
        a.id = nil
        model.hostChanged()
        let start = Date()
        model.press(.char("j"))
        XCTAssertEqual(model.bridge?.session.buffer, "ji3q/6u.3")
        wait("the limit") { model.bridge?.session.buffer == "ji3q/6u.3j" }
        XCTAssertGreaterThan(Date().timeIntervalSince(start), DraftFocusGate.limit * 0.8)
        XCTAssertTrue(a.marked.hasPrefix("我朋友"), a.marked)
        model.hostChanged()
        model.press(.char("i"))
        XCTAssertEqual(model.bridge?.session.buffer, "ji3q/6u.3ji", "at once")
    }

    /// DF5, seen in `testHX8e`: the host reports right after a write, inside the window in which the keyboard ignores
    /// its own echo, and has no identifier for longer than the limit. Without a key nothing is written meanwhile: not
    /// the draft again, not the answer, not by closing the keyboard.
    func testDF5NoLateResultAfterTheWaitEnded() throws {
        _ = try requireBundledKey2TextV4()
        for closes in [false, true] {
            let a = FakeHostField("甲欄"), nowhere = FakeHostField(id: nil), b = FakeHostField()
            let model = try draftThenNoIdentifier(a)
            model.press(.char("u"))
            a.loseFocus()
            vc.hostProxyForTesting = nowhere
            model.hostChanged()
            run(DraftFocusGate.limit + 0.8)
            XCTAssertEqual(nowhere.writes, [])
            if closes {
                model.disappeared(commitToHost: true)
                XCTAssertEqual(nowhere.writes + a.writes, [])
                continue
            }
            vc.hostProxyForTesting = b
            model.hostChanged()
            run(0.4)
            XCTAssertEqual(b.writes, [])
            model.press(.char("u"))
            wait("its own key, after the pause") { b.text == "一" }
            XCTAssertEqual(b.text, "一")
            XCTAssertEqual(nowhere.writes + a.writes, [])
        }
    }

    /// DF5: the same field comes back after the limit: the draft is still there and gets its answer.
    func testDF5TheAnswerComesWhenTheFieldIsBackLate() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), id = a.id
        let model = try draftThenNoIdentifier(a)
        model.press(.char("u"))
        a.id = nil
        model.hostChanged()
        let before = a.writes
        run(DraftFocusGate.limit + 0.4)
        XCTAssertEqual(a.writes, before)
        a.id = id
        model.hostChanged()
        wait("the answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        XCTAssertEqual(model.bridge?.session.buffer, "ji3q/6u.3u")
        XCTAssertTrue(a.marked.hasPrefix("我朋友"), a.marked)
    }

    /// DF5: the keyboard closes while the focus moves: nothing is written, also not by a key that waited.
    func testDF5ClosingDuringTheMoveWritesNothing() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField(), nowhere = FakeHostField(id: nil)
        let model = try draftThenNoIdentifier(a)
        a.loseFocus()
        vc.hostProxyForTesting = nowhere
        model.hostChanged()
        model.press(.char("j"))
        model.disappeared(commitToHost: true)
        run(DraftFocusGate.limit + 0.1)
        XCTAssertEqual(nowhere.writes + a.writes, [])
    }

    /// DF5: a host that never has an identifier: every key is written at once, whatever it reports.
    func testDF5NoWaitInAHostWithoutIdentifier() throws {
        let field = FakeHostField("前文", id: nil)
        let model = try show(field)
        var typed = ""
        for key in "ji3q/6u.3" {
            model.hostChanged()
            model.press(.char(key))
            typed.append(key)
            XCTAssertEqual(model.bridge?.session.buffer, typed)
            XCTAssertEqual(field.marked, model.bridge?.session.markedText)
        }
    }

    /// DF6: the host answers nil, lacks the method, or is the system's own proxy without a field. Nothing traps before
    /// the keyboard appears, while it shows, and after it is hidden; what is typed while it shows is kept.
    func testDF6NoIdentifierNeverTraps() throws {
        let selector = FakeHostField.identifierSelector
        XCTAssertTrue(NilIdentifierHostField().responds(to: selector))
        XCTAssertNil(NilIdentifierHostField().perform(selector), "the method is there and answers nil")
        XCTAssertFalse(FakeHostField(id: nil).responds(to: selector))
        for (name, field) in [("answers nil", NilIdentifierHostField()), ("no method", FakeHostField(id: nil)), ("system proxy", nil)] as [(String, FakeHostField?)] {
            func everyRead(_ model: KeyboardModel) {
                model.hostChanged()
                model.hostSelectionChanged()
                model.refreshStatus()
                model.resultReady()
            }
            func systemCallsBack() {
                vc.textWillChange(nil)
                vc.textDidChange(nil)
                vc.selectionDidChange(nil)
            }
            close()
            vc = KeyboardViewController()
            vc.hostProxyForTesting = field
            vc.loadViewIfNeeded()
            systemCallsBack()  // loaded, not on screen
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            window.rootViewController = vc
            window.isHidden = false
            vc.beginAppearanceTransition(true, animated: false)
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.secureInputOverrideForTesting = false
            systemCallsBack()  // about to appear, not attached to a field yet
            everyRead(model)
            vc.endAppearanceTransition()
            everyRead(model)
            for key in "ji3" {
                model.press(.char(key))
                everyRead(model)
            }
            XCTAssertEqual(model.bridge?.session.buffer, "ji3", name)
            run(0.4)
            model.press(.enter)
            if let field { XCTAssertEqual(field.text, "我", name) }
            model.press(.char("j"))
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.isHidden = true
            for _ in 0 ..< 2 {  // hidden: at once, and after what was still pending
                systemCallsBack()
                everyRead(model)
                run(0.4)
            }
        }
    }

    /// DF1, DF2: back in A the old draft does not come back, and typing starts after the text A kept.
    func testDF1BackInTheFirstField() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField(), b = FakeHostField()
        let model = try open(a)
        for key in "ji3" { model.press(.char(key)) }
        go(to: b, from: a, told: true, model)
        for key in "ji3" { model.press(.char(key)) }
        model.press(.enter)
        XCTAssertEqual(b.text, "我")
        b.loseFocus()
        a.id = UUID()
        vc.hostProxyForTesting = a
        model.hostChanged()
        for key in "ji3" { model.press(.char(key)) }
        model.press(.enter)
        XCTAssertEqual(a.text, "我我")
        XCTAssertEqual(b.text, "我")
    }
}
