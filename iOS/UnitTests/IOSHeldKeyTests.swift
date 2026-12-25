import SwiftUI
@testable import Taipo
@testable import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

/// Spec 080 EK19: a letter belongs to the field where the finger went down, and is recorded only if a recording ran in
/// that field at that moment. Real keyboard and touch layer on fake fields; the buttons are tapped as VoiceOver does.
@MainActor
final class IOSHeldKeyTests: XCTestCase {
    /// What ends the touch: the finger leaves, or another key takes the letter first.
    private enum Way: CaseIterable { case lift, language, symbols }
    private struct Board {
        let page: KeyboardPage, key: Character, language: String
        var other: KeyboardPage { page == .zhuyin ? .english : .zhuyin }
    }

    private static let boards = [Board(page: .zhuyin, key: "j", language: "切換到英文鍵盤"),
                                 Board(page: .english, key: "a", language: "切換到注音鍵盤")]
    private static let fieldID = "held-key"

    private let settings = IOSKey2TextSettings()
    private var saved: (key2Text: Bool, alignment: IOSZhuyinLayoutAlignment)!
    private var savedSwipe: Any?
    private var savedTree = false
    private var folder: URL!
    private var window: UIWindow?
    private var keep: [AnyObject] = []
    private var bridge: TouchProfilingAppGroupBridge { TouchProfilingAppGroupBridge(directory: folder) }

    override func setUp() async throws {
        savedTree = AccessibilityTree.turn(on: true)
        saved = (settings.key2textEnabled, settings.zhuyinLayoutAlignment)
        savedSwipe = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.backspaceSwipeDelete.defaultsKey)
        settings.key2textEnabled = false
        settings.zhuyinLayoutAlignment = .standard
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ek19-\(UUID().uuidString)", isDirectory: true)
        KeyboardModel.profilingBridgeForTesting = bridge
        KeyboardModel.fullAccessForTesting = true
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    override func tearDown() async throws {
        close()
        AccessibilityTree.turn(on: savedTree)
        KeyboardModel.profilingBridgeForTesting = nil
        KeyboardModel.fullAccessForTesting = nil
        settings.key2textEnabled = saved.key2Text
        settings.zhuyinLayoutAlignment = saved.alignment
        IOSAppGroup.defaults.set(savedSwipe, forKey: GboardTrialFeature.backspaceSwipeDelete.defaultsKey)
        KeyboardViewController.resetAttachedControllersForTesting()
        try? FileManager.default.removeItem(at: folder)
    }

    private func close() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        keep = []
    }

    // MARK: The keyboard

    @MainActor
    private struct Keyboard {
        let controller: KeyboardViewController, model: KeyboardModel, view: UIView, board: Board
        private let language: NSObject, symbols: NSObject

        init(_ controller: KeyboardViewController, _ model: KeyboardModel, _ view: UIView, _ board: Board) throws {
            (self.controller, self.model, self.view, self.board) = (controller, model, view, board)
            language = try XCTUnwrap(Self.find(board.language, in: view))
            symbols = try XCTUnwrap(Self.find("切換到數字符號", in: view))
        }

        func hold(_ key: Character? = nil) throws -> LetterFinger { try LetterFinger(on: key ?? board.key, in: view, page: board.page) }

        func go(to field: FakeHostField, told: Bool) {
            controller.hostProxyForTesting = field
            if told { model.hostChanged() }
        }

        /// The finger leaves at the end in any case: a letter that is over must not come back.
        func end(_ finger: LetterFinger, by way: Way) {
            switch way {
            case .lift: break
            case .language: _ = language.accessibilityActivate()
            case .symbols: _ = symbols.accessibilityActivate()
            }
            finger.lift()
        }

        static func find(_ label: String, in root: UIView) -> NSObject? {
            var seen: Set<ObjectIdentifier> = []
            func walk(_ any: Any) -> NSObject? {
                guard let node = any as? NSObject, seen.insert(ObjectIdentifier(node)).inserted else { return nil }
                if node.accessibilityLabel == label { return node }
                let count = node.accessibilityElementCount()
                let children = (node.accessibilityElements ?? [])
                    + (count != NSNotFound && count > 0 ? (0 ..< count).compactMap { node.accessibilityElement(at: $0) } : [])
                    + ((node as? UIView)?.subviews ?? [])
                // Not `lazy.compactMap(walk).first`: it calls `walk` twice for the match, and the second time the node is seen.
                for child in children { if let found = walk(child) { return found } }
                return nil
            }
            return walk(root)
        }
    }

    private func show(_ board: Board, on field: FakeHostField, type keys: String = "") throws -> Keyboard {
        close()
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
        model.appeared()
        model.switchPage(board.page)
        for key in keys { if board.page == .english { model.typeEnglishCharacter(String(key)) } else { model.press(.char(key)) } }
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: nil))
        host.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 600)), root = UIViewController()
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: 402, height: GboardKeyboardMetrics.totalHeight)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        self.window = window
        keep = [controller, field, host, model]
        for _ in 0 ..< 2 {
            window.layoutIfNeeded()
            host.view.layoutIfNeeded()
            run(0.06)
        }
        model.hostChanged()
        return try Keyboard(controller, model, host.view, board)
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func testField() -> FakeHostField {
        let field = FakeHostField()
        field.textContentType = UITextContentType(rawValue: TouchProfilingField.contentType(id: Self.fieldID))
        return field
    }

    private func startRecording(_ id: String = "s") throws {
        try bridge.startSession(now: Date().timeIntervalSince1970, sessionID: id, fieldID: Self.fieldID)
    }

    /// Any tap of any recording. An empty events file is none.
    private var hasEvents: Bool {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.contains { $0.lastPathComponent.hasPrefix("events") && (try? Data(contentsOf: $0))?.isEmpty != true }
    }

    private func each(_ body: (Board, Way, String) throws -> Void) rethrows {
        for board in Self.boards { for way in Way.allCases { try body(board, way, "\(board.page), \(way)") } }
    }

    // MARK: The letter

    /// The control: in the same field the letter goes in once, before the page changes.
    func testEK19TheSameFieldGetsTheLetterOnce() throws {
        try each { board, way, what in
            let a = FakeHostField(), keyboard = try show(board, on: a)
            keyboard.end(try keyboard.hold(), by: way)
            run(0.1)
            let isDraft = board.page == .zhuyin && way == .lift
            XCTAssertEqual(a.sends, isDraft ? 0 : 1, what)
            XCTAssertEqual(a.writes.count, isDraft || board.page == .english ? 1 : 2, "\(what): \(a.writes)")
            XCTAssertEqual(a.text.count, 1, what)
            XCTAssertEqual(keyboard.model.activePage, way == .lift ? board.page : way == .symbols ? .symbols1 : board.other, what)
        }
    }

    /// The field changes under the finger, whether the keyboard was told or not: the letter goes nowhere.
    func testEK19AnotherFieldGetsNothing() throws {
        for isSecure in [false, true] { for told in [false, true] {
            try each { board, way, step in
                let what = "\(step), secure \(isSecure), told \(told)"
                let a = testField(), b = testField(), keyboard = try show(board, on: a)
                try startRecording()
                b.isSecureTextEntry = isSecure
                let finger = try keyboard.hold()
                XCTAssertEqual(a.writes, [], "\(what): the letter is not in yet")
                keyboard.go(to: b, told: told)
                keyboard.end(finger, by: way)
                run(0.25)
                keyboard.model.hostChanged()
                XCTAssertEqual(b.writes, [], what)
                XCTAssertEqual(b.sends, 0, what)
                XCTAssertEqual(a.writes, [], what)
                XCTAssertFalse(keyboard.model.isDraftOpen, what)
                XCTAssertFalse(hasEvents, what)
                if isSecure { XCTAssertNotEqual(keyboard.model.activePage, .zhuyin, what) }
            }
        } }
    }

    /// The same field became a password field under the finger, or stopped being one.
    func testEK19AFieldThatChangesItsKindGetsNothing() throws {
        for wasSecure in [false, true] {
            try each { board, way, step in
                let what = "\(step), was secure \(wasSecure)"
                guard !(wasSecure && board.page == .zhuyin) else { return }
                let a = FakeHostField()
                a.isSecureTextEntry = wasSecure
                let keyboard = try show(board, on: a), finger = try keyboard.hold()
                a.isSecureTextEntry = !wasSecure
                keyboard.end(finger, by: way)
                run(0.1)
                XCTAssertEqual(a.writes, [], what)
                XCTAssertFalse(keyboard.model.isDraftOpen, what)
            }
        }
    }

    /// A draft of the old field and the held letter: the new field gets neither.
    func testEK19AnotherFieldDoesNotGetTheDraftEither() throws {
        for told in [false, true] { for way in Way.allCases {
            let what = "\(way), told \(told)", board = Self.boards[0]
            let a = FakeHostField(), b = FakeHostField(), keyboard = try show(board, on: a, type: "ji"), writes = a.writes
            let finger = try keyboard.hold()
            keyboard.go(to: b, told: told)
            keyboard.end(finger, by: way)
            run(0.1)
            XCTAssertEqual(b.writes, [], what)
            XCTAssertEqual(a.writes, writes, what)
            XCTAssertFalse(keyboard.model.isDraftOpen, what)
        } }
    }

    /// The finger slides to the next key in another field: still the letter of the first field.
    func testEK19SlidingInAnotherFieldDoesNotMoveTheLetterThere() throws {
        let a = FakeHostField(), b = FakeHostField(), keyboard = try show(Self.boards[0], on: a)
        let finger = try keyboard.hold()
        keyboard.go(to: b, told: true)
        try finger.slide(to: "u")
        finger.lift()
        run(0.1)
        XCTAssertEqual(a.writes + b.writes, [])
        // The control: the same slide in one field types the second key.
        let same = FakeHostField(), other = try show(Self.boards[0], on: same), sliding = try other.hold()
        try sliding.slide(to: "u")
        sliding.lift()
        XCTAssertEqual(other.model.bridge?.session.buffer, "u")
    }

    /// Another field takes the place of the first at every question the keyboard asks before it writes the letter: whatever
    /// the last answer was, that field gets nothing. Without a draft, with one, and with an English sentence of the model.
    func testEK19AnotherFieldAtEveryQuestionGetsNothing() throws {
        let zhuyin = Self.boards[0], plain = Self.boards[1]
        try anotherFieldAtEveryQuestion([(zhuyin, "", .lift), (zhuyin, "ji", .lift), (zhuyin, "ji", .language),
                                         (plain, "", .lift), (plain, "", .language)], usesModel: false)
    }

    func testEK19AnotherFieldAtEveryQuestionGetsNothingEnglish() throws {
        _ = try requireBundledKey2TextV4()
        try anotherFieldAtEveryQuestion([(Self.boards[1], "hel", .lift), (Self.boards[1], "hel", .language)], usesModel: true)
    }

    private func anotherFieldAtEveryQuestion(_ cases: [(Board, String, Way)], usesModel: Bool) throws {
        let english = settings.enKey2TextEnabled
        defer { settings.enKey2TextEnabled = english }
        settings.enKey2TextEnabled = true
        for (board, keys, way) in cases {
            settings.key2textEnabled = usesModel
            if usesModel {
                KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
            }
            let what = "\(board.page) \(keys), \(way)"
            func start() throws -> (FakeHostField, Keyboard, LetterFinger) {
                let a = FakeHostField(), keyboard = try show(board, on: a, type: keys)
                XCTAssertEqual(keyboard.model.isEnglishComposing, usesModel, what)
                return (a, keyboard, try keyboard.hold())
            }
            var asked = 0, last = 0
            let (stable, calm, finger) = try start(), before = stable.writes.count
            stable.didTellIdentifier = { asked += 1 }
            stable.didWrite = { if last == 0 { last = asked } }
            calm.end(finger, by: way)
            XCTAssertGreaterThan(stable.writes.count, before, "\(what): positive control")
            XCTAssertGreaterThan(last, 1, what)
            for isSecure in [false, true] { for n in 1 ..< max(last, 2) {
                let (a, keyboard, finger) = try start(), writes = a.writes, b = FakeHostField()
                b.isSecureTextEntry = isSecure
                var count = 0
                a.didTellIdentifier = {
                    count += 1
                    if count == n { keyboard.controller.hostProxyForTesting = b }
                }
                keyboard.end(finger, by: way)
                a.didTellIdentifier = nil
                XCTAssertEqual(b.writes, [], "\(what), secure \(isSecure), question \(n) of \(last)")
                XCTAssertEqual(a.writes, writes, "\(what), question \(n) of \(last)")
                keyboard.model.hostChanged()
                run(0.02)
                XCTAssertEqual(b.writes, [], "\(what), secure \(isSecure), question \(n) of \(last), told")
            } }
        }
    }

    // MARK: EK21 Two fingers

    /// A code field: the first letter fills it and the focus moves on. The second finger is down already: its letter goes
    /// into the next field, once (this part holds on the old code too), and is not recorded there.
    func testEK21TheSecondLetterFollowsTheFocusAndIsNotRecorded() throws {
        for told in [false, true] { for isRecordedField in [false, true] {
            let what = "told \(told), from a test field \(isRecordedField)"
            bridge.clearLock()
            let a = isRecordedField ? testField() : FakeHostField(), b = testField(), keyboard = try show(Self.boards[1], on: a)
            try startRecording()
            let first = try keyboard.hold()
            a.didWrite = {
                a.didWrite = nil
                keyboard.go(to: b, told: told)
            }
            let second = try keyboard.hold("s")
            second.lift()
            first.lift()
            run(0.3)
            XCTAssertEqual(a.writes, ["a"], what)
            XCTAssertEqual(b.writes, ["s"], what)
            XCTAssertFalse(hasEvents, "\(what): the first field is gone, and the second letter began before the next one")
        } }
    }

    private enum Leaves: CaseIterable { case atOnce, identifierGoesFirst, liftedWithoutIdentifier }

    /// The host moves the focus a moment after the write: the second finger is down by then, in the field that was filled.
    func testEK21TheFocusMovesOnUnderTheSecondFinger() throws {
        for told in [false, true] { for leaves in Leaves.allCases {
            let what = "told \(told), \(leaves)"
            let a = FakeHostField(), b = FakeHostField(), keyboard = try show(Self.boards[1], on: a)
            let first = try keyboard.hold(), second = try keyboard.hold("s")
            XCTAssertEqual(a.writes, ["a"], what)
            if leaves != .atOnce {
                a.id = nil
                if told { keyboard.model.hostChanged() }
                run(0.02)
                if leaves == .liftedWithoutIdentifier { second.lift() }
            }
            keyboard.go(to: b, told: told)
            if leaves != .liftedWithoutIdentifier { second.lift() }
            first.lift()
            run(0.45)
            XCTAssertEqual(a.writes, ["a"], what)
            XCTAssertEqual(b.writes, ["s"], what)
        } }
    }

    func testEK21TheLetterThatMovedOnIsNotRecorded() throws {
        for isRecordedField in [false, true] {
            let what = "from a test field \(isRecordedField)"
            bridge.clearLock()
            let a = isRecordedField ? testField() : FakeHostField(), b = testField(), keyboard = try show(Self.boards[1], on: a)
            try startRecording()
            let first = try keyboard.hold(), second = try keyboard.hold("s")
            keyboard.go(to: b, told: true)
            second.lift()
            first.lift()
            run(0.3)
            XCTAssertEqual(b.writes, ["s"], what)
            XCTAssertFalse(hasEvents, what)
        }
    }

    /// Not into or past a password field. Guards what holds before the second letter may move on, too.
    func testEK21TheSecondLetterGoesIntoNoPasswordField() throws {
        for isPassedThrough in [false, true] { for told in [false, true] {
            let what = "passed through \(isPassedThrough), told \(told)"
            let a = FakeHostField(), secret = FakeHostField(), b = FakeHostField(), keyboard = try show(Self.boards[1], on: a)
            secret.isSecureTextEntry = true
            let first = try keyboard.hold(), second = try keyboard.hold("s")
            keyboard.go(to: secret, told: told || isPassedThrough)
            if isPassedThrough { keyboard.go(to: b, told: told) }
            second.lift()
            first.lift()
            run(0.1)
            XCTAssertEqual(a.writes, ["a"], what)
            XCTAssertEqual(secret.writes, [], what)
            XCTAssertEqual(b.writes, [], what)
        } }
    }

    /// The first letter went into a draft, or nowhere: it moved no focus. A guard, as above.
    func testEK21WithoutALetterInTheFieldTheSecondOneStays() throws {
        for told in [false, true] {
            let a = FakeHostField(), b = FakeHostField(), keyboard = try show(Self.boards[0], on: a)
            let first = try keyboard.hold(), second = try keyboard.hold("s")
            XCTAssertNotEqual(a.marked, "", "told \(told): the first letter is a draft")
            keyboard.go(to: b, told: told)
            second.lift()
            first.lift()
            run(0.1)
            XCTAssertEqual(b.writes, [], "a draft, told \(told)")

            let c = FakeHostField(), d = FakeHostField(), e = FakeHostField(), english = try show(Self.boards[1], on: c)
            let lost = try english.hold()
            english.go(to: d, told: told)
            let next = try english.hold("s")
            XCTAssertEqual(c.writes + d.writes, [], "told \(told): the first letter went nowhere")
            english.go(to: e, told: told)
            next.lift()
            lost.lift()
            run(0.1)
            XCTAssertEqual(d.writes + e.writes, [], "no letter, told \(told)")
        }
    }

    /// Fast typing, with an identifier and in an app that never tells one: every letter once and in order. Holds on the old
    /// code too.
    func testEK21FastTypingLosesAndRepeatsNothing() throws {
        for hasID in [true, false] { for board in Self.boards {
            let what = "\(board.page), identifier \(hasID)", keys = Array(board.page == .zhuyin ? "ji3" : "asd")
            let typed = FakeHostField(id: hasID ? UUID() : nil), slow = try show(board, on: typed)
            for key in keys { try slow.hold(key).lift() }
            let expected = typed.text
            XCTAssertFalse(expected.isEmpty, what)

            let field = FakeHostField(id: hasID ? UUID() : nil), keyboard = try show(board, on: field)
            let first = try keyboard.hold(keys[0]), second = try keyboard.hold(keys[1])
            second.lift()
            first.lift()
            let third = try keyboard.hold(keys[2])
            keyboard.end(third, by: .language)
            run(0.1)
            XCTAssertEqual(field.text, expected, what)
            XCTAssertEqual(field.marked, "", what)
            XCTAssertEqual(field.sends, board.page == .zhuyin ? 1 : 3, what)
            if board.page == .english { XCTAssertEqual(field.writes, ["a", "s", "d"], what) }
            XCTAssertEqual(keyboard.model.activePage, board.other, what)
        } }
    }

    // MARK: EK22 Holding ⌫

    private static let long = "abcdefghijklmnopqrstuvwxyz"

    /// `⌫` goes down in `a`, `change` comes after the first deletion, and the finger stays for some repeats. `onTheWay`: the
    /// identifier of `a` is gone before the finger comes, so nothing is deleted yet; before it leaves, the finger slides.
    private func holdBackspace(_ page: KeyboardPage, in a: FakeHostField, onTheWay: Bool = false, change: (Keyboard) -> Void) throws {
        let first = onTheWay ? [] : ["⌫"]
        let board = Board(page: page, key: "a", language: page == .symbols1 ? "切換到注音鍵盤" : page == .zhuyin ? "切換到英文鍵盤" : "切換到注音鍵盤")
        if page == .symbols1 {
            // Its ⌫ is a SwiftUI key: only a touch on the screen holds it.
            let model = try showPage(page, on: a), window = try XCTUnwrap(window)
            window.windowScene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            run(0.1)
            let root = try XCTUnwrap(window.rootViewController?.view)
            let frame = try XCTUnwrap(Keyboard.find("刪除", in: root)).accessibilityFrame
            if onTheWay { a.id = nil }
            try ScreenFinger.tap(CGPoint(x: frame.midX, y: frame.midY), in: window, hold: 0.05) {
                XCTAssertEqual(a.writes, first, "\(page): the first deletion")
                change(model)
                run(0.7)
            }
        } else {
            let keyboard = try show(board, on: a)
            if onTheWay { a.id = nil }
            let finger = try LetterFinger(onBackspaceIn: keyboard.view)
            XCTAssertEqual(a.writes, first, "\(page): the first deletion")
            change(keyboard)
            run(0.7)
            if onTheWay {
                finger.slide(by: -30)
                finger.slide(by: -30)
            }
            finger.lift()
        }
    }

    private func showPage(_ page: KeyboardPage, on field: FakeHostField) throws -> Keyboard {
        let keyboard = try show(Self.boards[0], on: field)
        keyboard.model.switchPage(page)
        run(0.1)
        return keyboard
    }

    func testEK22HoldingBackspaceStopsAtItsField() throws {
        for page in [KeyboardPage.zhuyin, .english, .symbols1] {
            for isSecure in [false, true] { for how in ["not told", "told", "the identifier goes first"] {
                let what = "\(page), secure \(isSecure), \(how)"
                let a = FakeHostField(Self.long), b = FakeHostField(Self.long)
                b.isSecureTextEntry = isSecure
                var writes = 0
                try holdBackspace(page, in: a) { keyboard in
                    if how == "the identifier goes first" {
                        a.id = nil
                        keyboard.model.hostChanged()
                        run(0.45) // some repeats wait now
                    }
                    writes = a.writes.count
                    keyboard.go(to: b, told: how != "not told")
                }
                XCTAssertEqual(b.writes, [], what)
                XCTAssertEqual(b.text, Self.long, what)
                XCTAssertEqual(a.writes.count, writes, what)
            } }
        }
    }

    /// The control; in an app without identifiers it is as before.
    func testEK22HoldingBackspaceGoesOnInItsField() throws {
        for page in [KeyboardPage.zhuyin, .english, .symbols1] { for hasID in [true, false] {
            let a = FakeHostField(Self.long, id: hasID ? UUID() : nil)
            try holdBackspace(page, in: a) { _ in }
            XCTAssertGreaterThanOrEqual(a.writes.count, 3, "\(page), identifier \(hasID)")
            XCTAssertTrue(Self.long.hasPrefix(a.text), "\(page)")
            let after = a.writes.count
            run(0.2)
            XCTAssertEqual(a.writes.count, after, "\(page): the finger is gone")
        } }
    }

    /// The finger comes while the focus moves: it deletes once in the next field, and nothing in any field after that. An app
    /// that never tells an identifier is in the control above.
    func testEK22BackspacePressedWhileTheFocusMovesDeletesOnce() throws {
        GboardTrialSettings().setEnabled(.backspaceSwipeDelete, true)
        for page in [KeyboardPage.zhuyin, .english, .symbols1] { for told in [false, true] {
            let what = "\(page), told \(told)", words = "one two three four"
            let a = FakeHostField(words), own = a.id, b = FakeHostField(words)
            try holdBackspace(page, in: a, onTheWay: true) { keyboard in
                if told { keyboard.model.hostChanged() }
                run(0.05)
                keyboard.go(to: b, told: told)
                run(0.9)
                XCTAssertEqual(b.writes, ["⌫"], what)
                a.id = own
                keyboard.go(to: a, told: told)
            }
            run(0.1)
            XCTAssertEqual(a.writes, [], what)
            XCTAssertEqual(a.text, words, what)
            XCTAssertEqual(b.writes, ["⌫"], what)

            let again = FakeHostField(Self.long)
            try holdBackspace(page, in: again) { _ in }
            XCTAssertGreaterThanOrEqual(again.writes.count, 3, "\(what): pressed again")
        } }
    }

    /// Each finger has its own field: the first stops, the second deletes where it went down.
    func testEK22ASecondFingerDeletesInTheNewField() throws {
        for board in Self.boards {
            let a = FakeHostField(Self.long), b = FakeHostField(Self.long), keyboard = try show(board, on: a)
            let first = try LetterFinger(onBackspaceIn: keyboard.view)
            keyboard.go(to: b, told: true)
            run(0.5)
            XCTAssertEqual(b.writes, [], "\(board.page)")
            let second = try LetterFinger(onBackspaceIn: keyboard.view)
            run(0.7)
            let count = b.writes.count
            XCTAssertGreaterThanOrEqual(count, 3, "\(board.page)")
            second.lift()
            run(0.3)
            XCTAssertEqual(b.writes.count, count, "\(board.page): only the first finger is left")
            first.lift()
            XCTAssertEqual(a.writes, ["⌫"], "\(board.page)")
        }
    }

    func testEK22SlidingOverWordsStopsAtItsField() throws {
        GboardTrialSettings().setEnabled(.backspaceSwipeDelete, true)
        for board in Self.boards { for told in [false, true] { for leaves in [true, false] {
            let what = "\(board.page), told \(told), leaves \(leaves)", words = "one two three four"
            let a = FakeHostField(words), b = FakeHostField(words), keyboard = try show(board, on: a)
            let finger = try LetterFinger(onBackspaceIn: keyboard.view)
            finger.slide(by: -30)
            if leaves { keyboard.go(to: b, told: told) }
            finger.slide(by: -30)
            finger.lift()
            run(0.1)
            XCTAssertEqual(b.writes, [], what)
            if leaves { XCTAssertEqual(a.writes, ["⌫"], what) } else { XCTAssertGreaterThan(a.writes.count, 3, "\(what): positive control") }
        } } }
    }

    // MARK: While the identifier is away

    /// It goes away under the finger: back in the field the letter goes in once; another field gets nothing.
    func testEK19ALetterThatWaitsGoesOnlyIntoItsField() throws {
        for comesBack in [true, false] {
            try each { board, way, step in
                let what = "\(step), comes back \(comesBack)"
                let a = testField(), own = a.id, b = testField(), keyboard = try show(board, on: a)
                try startRecording()
                let finger = try keyboard.hold()
                a.id = nil
                keyboard.model.hostChanged()
                keyboard.end(finger, by: way)
                XCTAssertEqual(a.writes, [], "\(what): it waits")
                XCTAssertEqual(keyboard.model.activePage, board.page, "\(what): the page does not overtake it")
                a.id = own
                keyboard.go(to: comesBack ? a : b, told: true)
                run(0.25)
                XCTAssertEqual(a.writes.count, comesBack ? 1 : 0, "\(what): \(a.writes)")
                XCTAssertEqual(b.writes, [], what)
                XCTAssertFalse(hasEvents, "\(what): a letter that waited is never recorded")
            }
        }
    }

    /// The wait ends and no field is known: the letter joins the draft of its field, or is dropped without one.
    func testEK19AfterTheWaitTheLetterStaysWithItsField() throws {
        for keys in ["", "ji"] { for comesBack in [true, false] {
            let what = "draft \(keys), comes back \(comesBack)"
            let a = FakeHostField(), own = a.id, b = FakeHostField(), keyboard = try show(Self.boards[0], on: a, type: keys)
            let finger = try keyboard.hold()
            a.id = nil
            keyboard.model.hostChanged()
            finger.lift()
            run(0.5)
            a.id = own
            keyboard.go(to: comesBack ? a : b, told: true)
            run(0.1)
            XCTAssertEqual(b.writes, [], what)
            XCTAssertEqual(keyboard.model.bridge?.session.buffer, comesBack && !keys.isEmpty ? keys + "j" : "", what)
            if keys.isEmpty { XCTAssertEqual(a.writes, [], what) }
        } }
    }

    /// Pressed while no identifier is known: the letter goes into the next field (Spec 065 Behavior 8), and is not recorded.
    func testEK19ALetterOfAnUnknownFieldIsNeverRecorded() throws {
        for way in [Way.lift, .symbols] { for board in Self.boards {
            let what = "\(board.page), \(way)"
            let a = FakeHostField(), b = testField(), keyboard = try show(board, on: a)
            try startRecording()
            a.id = nil
            keyboard.model.hostChanged()
            keyboard.end(try keyboard.hold(), by: way)
            keyboard.go(to: b, told: true)
            run(0.3)
            XCTAssertEqual(b.writes.count, 1, "\(what): \(b.writes)")
            XCTAssertEqual(a.writes, [], what)
            XCTAssertFalse(hasEvents, what)
        } }
    }

    // MARK: The recording

    /// A field that tells its identifier only from a later question on.
    private final class LateField: FakeHostField {
        var unanswered = 0
        override func responds(to selector: Selector!) -> Bool {
            guard selector == FakeHostField.identifierSelector, unanswered > 0 else { return super.responds(to: selector) }
            unanswered -= 1
            return false
        }
    }

    /// The identifier comes while the finger goes down: the letter goes in as usual, and is never recorded.
    func testEK19ALetterPressedBeforeTheIdentifierCameIsNotRecorded() throws {
        for board in Self.boards { for unanswered in 1 ... 4 {
            let what = "\(board.page), \(unanswered)"
            let a = LateField(), keyboard = try show(board, on: a)
            a.textContentType = testField().textContentType
            try startRecording()
            a.unanswered = unanswered
            let finger = try keyboard.hold()
            a.unanswered = 0
            finger.lift()
            run(0.3)
            XCTAssertFalse(hasEvents, what)
            XCTAssertEqual(a.text.count, 1, what)
        } }
    }

    /// The control: the finger goes down in the test field while a recording runs.
    func testEK19ALetterOfTheTestFieldIsRecordedOnce() throws {
        try each { board, way, what in
            let keyboard = try show(board, on: testField())
            try startRecording(what)
            keyboard.end(try keyboard.hold(), by: way)
            run(0.3)
            XCTAssertEqual(bridge.readTaps(sessionID: what).map(\.key), [String(board.key)], what)
        }
    }

    /// The recording starts under the finger, in 「原意」 or in the test field itself, or another one takes its place.
    func testEK19ARecordingThatStartsUnderTheFingerGetsNothing() throws {
        for start in ["原意", "test field", "a new recording"] {
            try each { board, way, step in
                let what = "\(step), \(start)"
                bridge.clearLock()
                let a = start == "原意" ? FakeHostField() : testField(), b = testField(), keyboard = try show(board, on: a)
                if start == "a new recording" { try startRecording("old") }
                let finger = try keyboard.hold()
                try startRecording("new")
                if start == "原意" { keyboard.go(to: b, told: true) }
                keyboard.end(finger, by: way)
                run(0.3)
                XCTAssertFalse(hasEvents, what)
                XCTAssertEqual(b.writes, [], what)
                if start != "原意" { XCTAssertEqual(a.text.count, 1, "\(what): the letter itself goes in") }
            }
        }
    }

    // MARK: The page

    /// The field changes after the tap, with or without a held letter: the page stays, and nothing goes in. Before the tap:
    /// the page changes.
    func testEK19AFieldThatChangesAfterTheTapKeepsThePage() throws {
        for isHeld in [false, true] { for way in [Way.language, .symbols] { for board in Self.boards { for before in [false, true] {
            let what = "\(board.page), \(way), held \(isHeld), before the tap \(before)"
            let a = FakeHostField(), b = FakeHostField(), keyboard = try show(board, on: a)
            let finger = isHeld ? try keyboard.hold() : nil
            if before {
                keyboard.go(to: b, told: false)
            } else {
                a.didTellIdentifier = {
                    a.didTellIdentifier = nil
                    keyboard.controller.hostProxyForTesting = b
                }
            }
            if let finger {
                keyboard.end(finger, by: way)
            } else {
                keyboard.model.switchPage(way == .symbols ? .symbols1 : board.other, isControlTap: true)
            }
            XCTAssertEqual(keyboard.model.activePage, !before ? board.page : way == .symbols ? .symbols1 : board.other, what)
            run(0.1)
            XCTAssertEqual(a.writes + b.writes, [], what)
        } } } }
    }
}
