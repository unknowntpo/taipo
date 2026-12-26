@testable import Taipo
@testable import TaipoIME
@testable import TaipoIOSShared
import SwiftUI
import UIKit
import XCTest

/// Spec 055 TP19 on the real keyboard controller: taps are recorded in the test field only, also when the app of the
/// recording is gone and its lock has not expired yet.
@MainActor
final class IOSTouchProfilingFieldTests: XCTestCase {
    private var folder: URL!
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private var bridge: TouchProfilingAppGroupBridge {
        TouchProfilingAppGroupBridge(directory: folder.appendingPathComponent("group", isDirectory: true))
    }

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tp19-\(UUID().uuidString)", isDirectory: true)
        KeyboardModel.profilingBridgeForTesting = bridge
        KeyboardModel.fullAccessForTesting = true
    }

    override func tearDown() async throws {
        KeyboardModel.profilingBridgeForTesting = nil
        KeyboardModel.fullAccessForTesting = nil
        if vc != nil {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        (window, vc) = (nil, nil)
        KeyboardViewController.resetAttachedControllersForTesting()
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeSession() throws -> TouchProfilingSessionModel {
        // The system's temporary folder always exists; without it 「清除結果」 reports files that are left.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        return TouchProfilingSessionModel(
            bridge: bridge,
            reportFiles: TouchProfilingReportFiles(temporaryDirectory: folder.appendingPathComponent("tmp"),
                                                   documentsDirectory: folder.appendingPathComponent("Documents")),
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp19-\(UUID().uuidString)"))))
    }

    private func showKeyboard(on field: FakeHostField, page: KeyboardPage = .zhuyin) throws -> KeyboardModel {
        // With a scene, as every real keyboard: without one SwiftUI does not draw the next page, and the letters stay Zhuyin.
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 400)
        vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(page)
        return model
    }

    /// A finger on the key `char` of the page on the screen, through the touch layer.
    private func tap(_ char: Character, _ model: KeyboardModel) throws {
        run(0.06) // the page may have changed
        window.layoutIfNeeded()
        try LetterFinger(on: char, in: vc.view, page: model.activePage).lift()
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func recorded(_ sessionID: String) -> [String] { bridge.readTaps(sessionID: sessionID).map(\.key) }

    func testTP19AfterACrashNothingOfAnotherFieldIsRecorded() throws {
        var session: TouchProfilingSessionModel? = try makeSession()
        session?.startRecording()
        let id = try XCTUnwrap(session?.lock?.sessionID)
        session = nil // the app is gone: no Stop, no more heartbeat, and the lock file stays

        let model = try showKeyboard(on: FakeHostField("別的 App"))
        for key in "ji3" { try tap(key, model) }
        run(0.5)
        XCTAssertNotNil(bridge.activeLock(now: Date().timeIntervalSince1970), "the lock is still valid, so it proves nothing")
        XCTAssertEqual(recorded(id), [])
    }

    /// Waits for `keys`, which are written a moment after the taps, later on a busy Mac. What was refused never comes, and the
    /// touch counts in the message say so.
    private func expectRecorded(_ keys: [String], _ id: String, line: UInt = #line) {
        run(0.3)
        let end = Date().addingTimeInterval(5)
        while recorded(id).count < keys.count, Date() < end { run(0.02) }
        XCTAssertEqual(recorded(id), keys, "touch counts \(bridge.readTouchCounts(sessionID: id) ?? [:])", line: line)
    }

    // MARK: The same tap in other fields

    private func testField(_ session: TouchProfilingSessionModel) -> FakeHostField {
        let field = FakeHostField()
        field.textContentType = UITextContentType(rawValue: TouchProfilingField.contentType(id: session.testFieldID))
        return field
    }

    /// The control: without it, "nothing is recorded" would prove nothing.
    func testTP19TheTestFieldIsRecordedOnBothBoards() throws {
        let session = try makeSession()
        session.startRecording()
        let id = try XCTUnwrap(session.lock?.sessionID)
        let model = try showKeyboard(on: testField(session))
        try tap("j", model)
        XCTAssertEqual(recorded(id), [], "not before the field is confirmed")
        for key in "i3" { try tap(key, model) }
        expectRecorded(["j", "i", "3"], id)

        model.switchPage(.english)
        try tap("a", model)
        expectRecorded(["j", "i", "3", "a"], id)
        session.teardown()
    }

    func testTP19EveryOtherFieldIsNotRecorded() throws {
        let session = try makeSession()
        session.startRecording()
        let id = try XCTUnwrap(session.lock?.sessionID)
        let mark = TouchProfilingField.contentType(id: session.testFieldID)
        let others: [(String, (FakeHostField) -> Void)] = [
            ("no kind", { _ in }),
            ("a system kind", { $0.textContentType = .emailAddress }),
            ("the test field of another page", { $0.textContentType = UITextContentType(rawValue: TouchProfilingField.contentType(id: UUID().uuidString)) }),
            ("an empty number", { $0.textContentType = UITextContentType(rawValue: TouchProfilingField.contentType(id: "")) }),
            ("no identifier", { $0.textContentType = UITextContentType(rawValue: mark); $0.id = nil }),
            ("a password field", { $0.textContentType = UITextContentType(rawValue: mark); $0.isSecureTextEntry = true }),
        ]
        let model = try showKeyboard(on: FakeHostField())
        for (what, change) in others {
            let field = FakeHostField()
            change(field)
            vc.hostProxyForTesting = field
            model.hostChanged()
            try tap("j", model)
            run(0.5)
            XCTAssertEqual(recorded(id), [], what)
        }
        XCTAssertNotNil(bridge.activeLock(now: Date().timeIntervalSince1970))
        session.teardown()
    }

    /// The keyboard still holds the old field when the tap comes; the news arrives a moment later.
    func testTP19AChangeRightAfterTheTapDropsIt() throws {
        let session = try makeSession()
        let field = testField(session)
        let model = try showKeyboard(on: field)
        let changes: [(String, () -> Void)] = [
            ("another field", { self.vc.hostProxyForTesting = FakeHostField() }),
            ("focus on its way", { field.id = nil }),
            ("became a password field", { field.isSecureTextEntry = true }),
            ("Stop", { session.stopRecording() }),
            ("a new recording", { session.stopRecording(); session.startRecording() }),
        ]
        for (what, change) in changes {
            field.id = UUID()
            field.isSecureTextEntry = false
            vc.hostProxyForTesting = field
            model.hostChanged()
            session.stopRecording()
            session.startRecording()
            try tap("j", model)
            run(0.02)
            change()
            run(0.3)
            XCTAssertEqual(session.lock.map { recorded($0.sessionID) } ?? [], [], what)
            let files = (try? FileManager.default.contentsOfDirectory(at: bridge.directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix("events") {
                XCTAssertEqual(try Data(contentsOf: file), Data(), what)
            }
        }
        session.teardown()
    }

    /// TP6: without Full Access the keyboard neither reads the lock nor writes, in the test field of a running recording.
    func testTP6WithoutFullAccessNothingIsReadOrWritten() throws {
        final class Count: @unchecked Sendable { var reads = 0 }  // the main thread only
        let count = Count()
        var counting = bridge
        counting.onReadLock = { count.reads += 1 }
        KeyboardModel.profilingBridgeForTesting = counting
        for hasAccess in [false, true] {
            KeyboardModel.fullAccessForTesting = hasAccess
            let session = try makeSession()
            session.startRecording()
            let id = try XCTUnwrap(session.lock?.sessionID)
            let model = try showKeyboard(on: testField(session))
            count.reads = 0
            try tap("j", model)
            run(0.3)
            XCTAssertEqual(recorded(id), hasAccess ? ["j"] : [])
            if hasAccess { XCTAssertGreaterThan(count.reads, 0, "positive control: the counter counts") } else { XCTAssertEqual(count.reads, 0) }
            session.teardown()
        }
    }

    // MARK: TP25 Touch counts

    func testTP25TouchesOfTheTestFieldAreCounted() throws {
        let session = try makeSession()
        session.startRecording()
        let id = try XCTUnwrap(session.lock?.sessionID)
        let model = try showKeyboard(on: testField(session))
        func counts() -> [String: Int]? { bridge.readTouchCounts(sessionID: id) }

        for key in "ji" { try tap(key, model) }
        run(0.3)
        XCTAssertEqual(counts(), ["down": 2, "sent": 2, "cancelled": 0, "not_recorded": 0, "slid_out": 0])

        try LetterFinger(on: "j", in: vc.view, page: model.activePage).cancel()
        let out = try LetterFinger(on: "j", in: vc.view, page: model.activePage)
        out.slideOut()
        out.lift()
        run(0.3)
        XCTAssertEqual(counts(), ["down": 4, "sent": 3, "cancelled": 1, "not_recorded": 0, "slid_out": 1], "TP25-SLID-OUT")

        model.switchPage(.english)
        try tap("a", model)
        run(0.3)
        XCTAssertEqual(counts(), ["down": 5, "sent": 4, "cancelled": 1, "not_recorded": 0, "slid_out": 1])

        // The field changes before the tap is confirmed: the letter went in, and no line is written.
        try tap("a", model)
        vc.hostProxyForTesting = FakeHostField()
        run(0.4)
        let last = ["down": 6, "sent": 5, "cancelled": 1, "not_recorded": 1, "slid_out": 1]
        XCTAssertEqual(counts(), last)
        XCTAssertEqual(recorded(id).count, 4, "sent, but for the one that is not recorded")

        session.stopRecording()
        let export = try session.makeExport()
        XCTAssertEqual(export.session.touchCounts, last)
        XCTAssertTrue(export.report.body.contains("\n觸控次數：按下 6 · 送出 5 · 系統取消 1 · 沒錄到 1 · 滑出範圍 1\n停止原因：使用者按停止 (user_stop)\n"),
                      export.report.body)
        XCTAssertNil(counts(), "deleted after reading")
        session.teardown()
    }

    func testTP25NothingOfAnotherFieldIsCounted() throws {
        let session = try makeSession()
        session.startRecording()
        let id = try XCTUnwrap(session.lock?.sessionID)
        let model = try showKeyboard(on: FakeHostField())
        for isSecure in [false, true] {
            let field = isSecure ? testField(session) : FakeHostField()
            field.isSecureTextEntry = isSecure
            vc.hostProxyForTesting = field
            model.hostChanged()
            try tap("j", model)
            try LetterFinger(on: "j", in: vc.view, page: model.activePage).cancel()
            run(0.4)
            XCTAssertEqual(try Data(contentsOf: bridge.countsURL(id)), Data(), "password field: \(isSecure)")
        }
        session.teardown()
    }

    /// Counts wait a moment in memory. A password field that comes before they are written stops them, also when nobody told the
    /// keyboard, and when it is an ordinary field again by then.
    func testTP25APasswordFieldStopsCountsThatWait() throws {
        for isTold in [true, false] {
            let session = try makeSession()
            session.startRecording()
            let id = try XCTUnwrap(session.lock?.sessionID), field = testField(session), model = try showKeyboard(on: field)
            try tap("j", model)
            run(0.3)
            XCTAssertEqual(bridge.readTouchCounts(sessionID: id)?["down"], 1, "TP25 control: the same key is counted")
            let before = try Data(contentsOf: bridge.countsURL(id))

            let finger = try LetterFinger(on: "j", in: vc.view, page: model.activePage)
            field.isSecureTextEntry = true
            if isTold {
                model.hostChanged()
                field.isSecureTextEntry = false
                model.hostChanged()
                finger.cancel()
            }
            run(0.4)
            XCTAssertEqual(try Data(contentsOf: bridge.countsURL(id)), before, "TP25-COUNTED-IN-PASSWORD-FIELD: told \(isTold)")
            session.teardown()
        }
    }

    /// The host gives no identifier when the counts are about to be written: nobody knows the field. They are gone, not put off.
    func testTP25CountsAreNotWrittenWithoutAField() throws {
        let session = try makeSession()
        session.startRecording()
        let id = try XCTUnwrap(session.lock?.sessionID), field = testField(session), model = try showKeyboard(on: field)
        let document = field.id
        try tap("j", model)
        run(0.3)
        XCTAssertEqual(bridge.readTouchCounts(sessionID: id)?["down"], 1, "TP25 control: the same key is counted")

        let finger = try LetterFinger(on: "j", in: vc.view, page: model.activePage)
        field.id = nil
        run(0.4)
        XCTAssertEqual(bridge.readTouchCounts(sessionID: id)?["down"], 1, "TP25-COUNTED-WITHOUT-A-FIELD")
        field.id = document
        model.hostChanged()
        finger.cancel()
        try tap("j", model)
        run(0.4)
        XCTAssertEqual(bridge.readTouchCounts(sessionID: id)?["down"], 2, "only the last key")
        session.teardown()
    }

    func testTP19ALockWithoutAFieldAllowsNothing() throws {
        let old = #"{"session_id":"s","started_at":1,"heartbeat_at":1,"expires_at":4}"#
        let lock = try JSONDecoder().decode(TouchProfilingRecordingLock.self, from: Data(old.utf8))
        for type in [nil, "", TouchProfilingField.contentType(id: ""), TouchProfilingField.contentType(id: "x")] {
            let field = TouchProfilingField(hasFullAccess: true, isSecureInput: false, contentType: type, document: UUID())
            XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field, lock: lock, now: 2))
        }
    }

    // MARK: TP20 The page itself

    private func views<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    func testTP20OnlyTheTestFieldTakesTextWhileRecording() throws {
        let session = try makeSession()
        session.typingHabit = .custom
        session.setTextMode(.custom)
        // The page is empty in a window without a scene.
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 1600)
        window.rootViewController = UIHostingController(rootView: TouchProfilingSandboxSheet(session: session))
        window.isHidden = false
        func fields() -> [UITextField] { views(UITextField.self, in: window) }
        run(0.5)
        XCTAssertEqual(fields().map(\.isEnabled), [true, true], "typing habit and intended text")
        let habits = try XCTUnwrap(views(UISegmentedControl.self, in: window).first {
            $0.titleForSegment(at: 0) == TouchProfilingTypingHabit.allCases.first?.displayName
        }, "the typing habit picker")
        XCTAssertTrue(habits.isEnabled && habits.isUserInteractionEnabled)

        session.startRecording()
        run(0.3)
        XCTAssertEqual(fields().map(\.isEnabled), [false, false])
        XCTAssertFalse(fields().contains { $0.becomeFirstResponder() })
        XCTAssertFalse(habits.isEnabled && habits.isUserInteractionEnabled, "the typing habit can still be changed")
        let test = try XCTUnwrap(views(UITextView.self, in: window).first { $0.isEditable })
        XCTAssertEqual(test.textContentType?.rawValue, TouchProfilingField.contentType(id: session.testFieldID))
        XCTAssertEqual(bridge.readLock()?.fieldID, session.testFieldID)

        session.stopRecording()
        run(0.3)
        XCTAssertEqual(fields().map(\.isEnabled), [true, true])
    }

    // MARK: TP21 Copy

    func testTP21ReportTextStaysOnThisPhoneAndExpires() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let options = TouchProfilingClipboard.options(now: now)
        XCTAssertEqual(options[.localOnly] as? Bool, true)
        XCTAssertEqual(options[.expirationDate] as? Date, now.addingTimeInterval(600))
        XCTAssertEqual(options.count, 2)

        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        TouchProfilingClipboard.copy("收件人\n原意：測試", to: board)
        XCTAssertEqual(board.string, "收件人\n原意：測試")

        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        func source(_ path: String) throws -> String { try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8) }
        let page = try source("TouchProfilingSandboxView.swift")
        XCTAssertFalse(page.contains("UIPasteboard.general"), "only through TouchProfilingClipboard")
        let body = try XCTUnwrap(page.components(separatedBy: "Text(export.report.body)").last?.components(separatedBy: "profilingReportBody").first)
        XCTAssertFalse(body.contains("textSelection"), "the system's Copy would go to nearby devices")
        // The owner pastes these two on the Mac; they hold no typed text.
        XCTAssertTrue(try source("Settings/MemoryFlightRecorderPage.swift").contains("UIPasteboard.general.string = recorder.report("))
        XCTAssertTrue(try source("RustCoreDiagnosticSection.swift").contains("UIPasteboard.general.string = IOSRustAppDiagnostics.report("))
    }

    // MARK: TP22 「清除結果」 and the text of the user

    func testTP22ClearedTextIsNotInTheNextReport() throws {
        let typed = ["清除測試原意", "清除測試習慣", "清除測試內容", "清除測試備註"]
        for preset in [false, true] { // true: the own sentence waits behind a built-in one
            let session = try makeSession()
            session.gripMode = try XCTUnwrap(TouchProfilingGripMode.allCases.last)
            session.selectPreset(1)
            session.setTextMode(.custom)
            session.intendedText = typed[0]
            session.typingHabit = .custom
            session.customTypingHabit = typed[1]
            session.testText = typed[2]
            session.userNote = typed[3]
            func report() throws -> String {
                let export = try session.makeExport()
                return try XCTUnwrap(String(data: export.jsonData, encoding: .utf8)) + export.report.subject + export.report.body
            }
            for text in [typed[0], typed[1], typed[3]] { XCTAssertTrue(try report().contains(text), text) }
            if preset { session.setTextMode(.preset) }

            session.clearResult()
            XCTAssertNil(session.clearError)
            XCTAssertNil(session.typingHabit)
            XCTAssertEqual(session.presetIndex, 1)
            XCTAssertEqual(session.gripMode, TouchProfilingGripMode.allCases.last)
            if preset {
                XCTAssertEqual(session.intendedText, TouchProfilingPresets.sentences[1])
                session.setTextMode(.custom)
            }
            session.typingHabit = .custom // the field shows again, empty
            XCTAssertEqual([session.intendedText, session.customTypingHabit, session.testText, session.userNote], ["", "", "", ""])
            for text in typed { XCTAssertFalse(try report().contains(text), text) }
        }
    }
}
