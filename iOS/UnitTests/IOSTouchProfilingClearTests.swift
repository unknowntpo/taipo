@testable import Taipo
@testable import TaipoIOSShared
import UIKit
import XCTest

/// Spec 055 TP23, TP24 and the write of TP21: what is deleted stays deleted, and what cannot be checked is not 「清除」.
@MainActor
final class IOSTouchProfilingClearTests: XCTestCase {
    private var folder: URL!
    private var group: URL { folder.appendingPathComponent("group", isDirectory: true) }
    private var tmp: URL { folder.appendingPathComponent("tmp", isDirectory: true) }
    private var bridge: TouchProfilingAppGroupBridge { TouchProfilingAppGroupBridge(directory: group) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tp23-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        permissions(0o700)
        try? FileManager.default.removeItem(at: folder)
    }

    private func permissions(_ value: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: value], ofItemAtPath: group.path)
    }

    private func makeSession(_ bridge: TouchProfilingAppGroupBridge?) throws -> TouchProfilingSessionModel {
        TouchProfilingSessionModel(
            bridge: bridge,
            reportFiles: TouchProfilingReportFiles(temporaryDirectory: tmp, documentsDirectory: folder.appendingPathComponent("Documents")),
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp23-\(UUID().uuidString)"))))
    }

    private static let document = UUID()

    /// One key in the field with the mark `id`, as the keyboard records it.
    private func tap(_ id: String) {
        let field = TouchProfilingField(hasFullAccess: true, isSecureInput: false,
                                        contentType: TouchProfilingField.contentType(id: id), document: Self.document)
        guard let recording = bridge.recording(in: field) else { return }
        bridge.recordKeyboardTap(in: { field }, recording: recording, mode: "zh", key: "j", x: 1, y: 1, keyCenterX: 1, keyCenterY: 1,
                                 keyboardWidth: 402, calibrationMode: .twoZone)
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private var eventFiles: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("events") }
    }
    private var recordedLines: Int {
        eventFiles.compactMap { try? Data(contentsOf: $0) }.reduce(0) { $0 + $1.split(separator: UInt8(ascii: "\n")).count }
    }

    // MARK: TP23

    /// The keyboard has seen a valid lock, then the app deletes the file: the write comes too late.
    func testTP23ALateWriteDoesNotBringTheFileBack() throws {
        try bridge.startSession(now: Date().timeIntervalSince1970, sessionID: "s1", fieldID: "f1")
        tap("f1")
        run(0.3)
        XCTAssertEqual(recordedLines, 1, "control: the same key is recorded while the file is there")

        tap("f1")
        bridge.deleteEvents()
        run(0.3)
        XCTAssertNotNil(bridge.activeLock(now: Date().timeIntervalSince1970), "the lock did not stop it")
        XCTAssertEqual(eventFiles, [])
    }

    func testTP23ALockThatStaysIsReportedAndRecordsNothing() throws {
        let session = try makeSession(bridge)
        session.startRecording()
        let before = session.testFieldID
        tap(before)
        run(0.3)
        XCTAssertEqual(recordedLines, 1, "control")

        permissions(0o500)
        session.stopRecording()
        XCTAssertNotNil(bridge.readLock(), "setup: the lock could be deleted")
        XCTAssertNotNil(session.errorMessage)
        XCTAssertNotEqual(session.testFieldID, before)
        tap(session.testFieldID)
        run(0.3)
        XCTAssertEqual(recordedLines, 1, "typed after Stop")
        XCTAssertTrue(session.canClear)

        permissions(0o700)
        session.clearResult()
        XCTAssertNil(session.clearError)
        XCTAssertNil(session.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: group.path))
    }

    // MARK: TP24

    private func fill(_ session: TouchProfilingSessionModel) {
        session.setTextMode(.custom)
        session.intendedText = "原意"
        session.typingHabit = .custom
        session.customTypingHabit = "習慣"
        session.testText = "內容"
        session.userNote = "備註"
    }

    private func assertNotCleared(_ session: TouchProfilingSessionModel, line: UInt = #line) {
        XCTAssertNotNil(session.clearError, line: line)
        XCTAssertTrue(session.canClear, "the button stays", line: line)
        XCTAssertEqual([session.intendedText, session.customTypingHabit, session.testText, session.userNote],
                       ["原意", "習慣", "內容", "備註"], line: line)
        XCTAssertEqual(session.typingHabit, .custom, line: line)
    }

    func testTP24WithoutTheSharedFolderNothingCountsAsCleared() throws {
        let old = tmp.appendingPathComponent("taipo-touch-profile-20261130T010203.json")
        try Data("{}".utf8).write(to: old)
        let session = try makeSession(nil)
        session.findLeftoverFiles()
        XCTAssertTrue(session.canClear)
        fill(session)
        session.clearResult()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "what can be deleted is deleted")
        assertNotCleared(session)
        session.clearResult()
        assertNotCleared(session)
    }

    func testTP24AnUnreadableSharedFolderCountsAsLeftover() throws {
        try bridge.startSession(now: 1, sessionID: "crashed", fieldID: "f1")
        permissions(0)
        let session = try makeSession(bridge)
        session.findLeftoverFiles()
        XCTAssertTrue(session.canClear)
        fill(session)
        session.clearResult()
        assertNotCleared(session)

        permissions(0o700)
        XCTAssertNotNil(bridge.readLock(), "it was really still there")
        session.clearResult()
        XCTAssertNil(session.clearError)
        XCTAssertFalse(session.canClear)
        XCTAssertEqual(session.intendedText, "")
    }

    // MARK: TP21

    /// Catches what really goes to `UIPasteboard.general`. Nothing is put on the clipboard.
    func testTP21TheWriteItselfIsLocalAndExpires() throws {
        let selector = #selector(UIPasteboard.setItems(_:options:))
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: UIPasteboard.general), selector))
        var writes: [(items: NSArray, options: NSDictionary)] = []
        let catcher: @convention(block) (AnyObject, NSArray, NSDictionary) -> Void = { _, items, options in writes.append((items, options)) }
        let original = method_setImplementation(method, imp_implementationWithBlock(catcher))
        defer { method_setImplementation(method, original) }

        let start = Date()
        TouchProfilingClipboard.copy("原意：測試")
        XCTAssertEqual(writes.count, 1)
        let write = try XCTUnwrap(writes.first)
        XCTAssertEqual((write.items as? [[String: String]])?.map { Array($0.values) }, [["原意：測試"]])
        XCTAssertEqual(write.options[UIPasteboard.OptionsKey.localOnly.rawValue] as? Bool, true)
        let expiry = try XCTUnwrap(write.options[UIPasteboard.OptionsKey.expirationDate.rawValue] as? Date)
        XCTAssertEqual(expiry.timeIntervalSince(start), 600, accuracy: 5)
    }
}
