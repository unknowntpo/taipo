@testable import Taipo
@testable import TaipoIOSShared
import TaipoRustCore
import TaipoVoiceIPC
import XCTest

/// Spec 066 HP26 and HP27: 「清除檢查與語音紀錄」.
@MainActor
final class IOSDeviceRecordsTests: XCTestCase {
    private final class Recorder: VoiceAudioRecorder {
        func start() throws {}
        func prepareStandby() throws {}
        func stop() -> [Float] { [] }
        func endSession() {}
    }
    /// Never answers, so a recognition stays open.
    private final class Transcriber: UnloadableVoiceTranscriber {
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {}
        func unload() {}
    }
    /// Keeps every recognition open until the test ends it.
    private final class HeldTranscriber: UnloadableVoiceTranscriber {
        var open: [(Result<String, VoiceRecognitionError>) -> Void] = []
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) { open.append(completion) }
        func unload() {}
    }
    private final class Notifier: VoiceNotifier { func post(_ signal: VoiceSignal) {} }
    private final class Resolver: ReturnTargetResolver { func target() -> ReturnTarget { .none } }
    /// A file that cannot be deleted.
    private final class StuckContainer: VoiceContainer {
        func read(_ name: String) -> Data? { name == VoiceStore.File.result ? Data("{}".utf8) : nil }
        func write(_ name: String, _ data: Data) throws {}
        func remove(_ name: String) {}
        func names() -> [String] { [VoiceStore.File.result] }
    }

    private var suites: [String] = []
    private var group: UserDefaults!
    private var keyboardOwn: UserDefaults!
    private var dir: URL!

    private func defaults() throws -> UserDefaults {
        suites.append("taipo.hp27.\(UUID().uuidString)")
        return try XCTUnwrap(UserDefaults(suiteName: suites.last))
    }

    override func setUpWithError() throws {
        (group, keyboardOwn) = (try defaults(), try defaults())
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hp27-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        suites = []
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func keyboard(_ container: URL?) -> IOSRustKeyboardDiagnostics {
        IOSRustKeyboardDiagnostics(container: { container }, defaults: group, own: keyboardOwn)
    }

    private func app(voice: VoiceContainer? = nil, transcriber: any UnloadableVoiceTranscriber = Transcriber()) -> AppModel {
        let model = AppModel(
            settings: TaipoVoiceIPC.VoiceSettings(defaults: group), key2TextSettings: IOSKey2TextSettings(defaults: group),
            store: VoiceStore(container: voice ?? DirectoryContainer(url: dir.appendingPathComponent("voice"))),
            recorder: Recorder(), transcriber: transcriber, notifier: Notifier(), resolver: Resolver())
        model.deviceRecords = IOSDeviceRecords(container: dir, defaults: group)
        return model
    }

    private var voice: VoiceStore { VoiceStore(container: DirectoryContainer(url: dir.appendingPathComponent("voice"))) }
    private var check: IOSRustKeyboardDiagnosticFile? { IOSRustKeyboardDiagnosticFile.read(container: dir) }
    private var ownCopy: Data? { keyboardOwn.data(forKey: IOSRustKeyboardDiagnostics.keptReportKey) }

    func testHP27ClearsTheThreeKindsAndNothingElse() throws {
        keyboard(dir).run(hasFullAccess: false, rustActive: false)
        let settings = IOSKey2TextSettings(defaults: group)
        settings.writeTelemetry(IOSKey2TextTelemetry(state: .ready, lastLatencyMs: 12, activeVariantCode: 5))
        settings.developerModeEnabled = true
        try voice.write(VoiceResult(session: "A", text: "測試", createdAt: Date().timeIntervalSince1970))
        try voice.write(VoicePreview(session: "A", text: "測", level: 0, updatedAt: 1))
        let other = dir.appendingPathComponent("dev_memory_flight_recorder.jsonl")
        try Data("x".utf8).write(to: other)
        let model = app()
        XCTAssertNotNil(check)
        XCTAssertNotNil(ownCopy)
        XCTAssertEqual(settings.readTelemetry().lastLatencyMs, 12)

        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        XCTAssertNil(check)
        XCTAssertNil(voice.result)
        XCTAssertNil(voice.preview)
        for key in IOSKey2TextSettings.telemetryKeys { XCTAssertNil(group.object(forKey: key), key) }
        XCTAssertEqual(model.key2TextTelemetry.lastLatencyMs, 0, "the page shows it too")
        XCTAssertTrue(settings.developerModeEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(model.clearDeviceRecords(), .cleared, "nothing left is fine")
    }

    /// Every value the engine writes is in the list that is cleared.
    func testHP27TheListOfEngineValuesIsComplete() throws {
        let suite = try XCTUnwrap(suites.first)
        IOSKey2TextSettings(defaults: group).writeTelemetry(IOSKey2TextTelemetry(state: .ready, activeVariantCode: 5))
        XCTAssertEqual(Set(try XCTUnwrap(group.persistentDomain(forName: suite)).keys), Set(IOSKey2TextSettings.telemetryKeys))
    }

    func testHP27TheKeyboardCopyCountsAsClearedOnlyWhenTheKeyboardSaysSo() throws {
        keyboard(nil).run(hasFullAccess: false, rustActive: false)
        let model = app()
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared, "nothing was asked yet")
        let outcome = model.clearDeviceRecords()
        XCTAssertEqual(outcome, .cleared)
        XCTAssertNotNil(ownCopy, "out of reach of the app")
        XCTAssertFalse(model.deviceRecords.isKeyboardCopyCleared)
        let status = try XCTUnwrap(PrivacyPage.status(outcome, keyboardCopyCleared: false))
        XCTAssertTrue(status.contains("還沒確認清除"))
        XCTAssertFalse(status.contains("已清除"))
        XCTAssertEqual(PrivacyPage.status(nil, keyboardCopyCleared: false), status, "also after the page is opened again")

        // A keyboard that cannot read the request changes nothing.
        keyboard(nil).clearIfAsked()
        XCTAssertNotNil(ownCopy)
        XCTAssertFalse(model.deviceRecords.isKeyboardCopyCleared)

        // The keyboard appears, Developer Mode is off, even in a password field.
        XCTAssertFalse(IOSKey2TextSettings(defaults: group).developerModeEnabled)
        _ = keyboard(dir).runIfDue(hasFullAccess: true, rustActive: false, isSecureInput: { true })
        let end = Date().addingTimeInterval(5)
        while !model.deviceRecords.isKeyboardCopyCleared, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertNil(ownCopy)
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)
        XCTAssertEqual(PrivacyPage.status(outcome, keyboardCopyCleared: true), "已清除")
    }

    /// Without Full Access the request may be readable and the answer not writable.
    func testHP27ARequestDeletesOnceAndWaitsForItsAnswer() throws {
        keyboard(nil).run(hasFullAccess: false, rustActive: false)
        let model = app()
        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        keyboard(dir).clearIfAsked()
        XCTAssertNil(ownCopy)
        XCTAssertFalse(model.deviceRecords.isKeyboardCopyCleared, "the app has no answer, so it does not say cleared")

        keyboard(dir).run(hasFullAccess: false, rustActive: false)
        XCTAssertNotNil(ownCopy, "a result after the clear is a new one")
        keyboard(dir).clearIfAsked()
        XCTAssertNotNil(ownCopy, "the old request does not delete it")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        keyboard(dir).clearIfAsked()
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)
        XCTAssertNotNil(ownCopy)
    }

    func testHP27AClearDuringACheckLeavesNoResult() throws {
        final class Once: @unchecked Sendable { var done = false }
        let once = Once(), records = IOSDeviceRecords(container: dir, defaults: group)
        keyboard(dir).run(hasFullAccess: false, rustActive: false) {
            if !once.done { once.done = true; _ = records.clear() }
            return false
        }
        XCTAssertTrue(once.done)
        XCTAssertNil(check)
        XCTAssertNil(ownCopy)
        XCTAssertTrue(records.isKeyboardCopyCleared)
    }

    func testHP27NotWhileVoiceIsBusyAndNoFalseSuccess() throws {
        let model = app()
        model.open(VoiceURL.start(session: "A"), inForeground: true)
        XCTAssertTrue(model.isRecording)
        XCTAssertEqual(model.clearDeviceRecords(), .voiceBusy)
        model.stop()
        XCTAssertEqual(model.code, .recognizing)
        XCTAssertEqual(model.clearDeviceRecords(), .voiceBusy)

        XCTAssertEqual(app(voice: StuckContainer()).clearDeviceRecords(), .failed)
        let none = app()
        none.deviceRecords = IOSDeviceRecords(container: nil, defaults: group)
        XCTAssertEqual(none.clearDeviceRecords(), .failed)
        for outcome in [AppModel.ClearOutcome.failed, .voiceBusy] {
            for keyboard in [true, false] {
                XCTAssertFalse(try XCTUnwrap(PrivacyPage.status(outcome, keyboardCopyCleared: keyboard)).contains("已清除"))
            }
        }
    }

    /// Two recordings overlap: the first text is ready while the second is still recognized.
    func testHP27NotWhileAnyRecognitionIsOpen() throws {
        let held = HeldTranscriber()
        let model = app(transcriber: held)
        for session in ["A", "B"] {
            model.open(VoiceURL.start(session: session), inForeground: true)
            XCTAssertTrue(model.isRecording, session)
            model.stop()
        }
        XCTAssertEqual(held.open.count, 2)
        held.open[0](.success("一"))
        model.commandReady(inForeground: true) // no command: only refreshes the state
        XCTAssertEqual(model.code, .ready, "setup: the last state says done")
        XCTAssertEqual(model.clearDeviceRecords(), .voiceBusy)
        XCTAssertNotNil(voice.result)

        held.open[1](.success("二"))
        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        XCTAssertNil(voice.result)
    }

    /// The folder cannot be listed or read: nobody knows whether the text is gone.
    func testHP27AVoiceFolderThatCannotBeReadIsNotCleared() throws {
        let folder = dir.appendingPathComponent("voice")
        try voice.write(VoiceResult(session: "A", text: "測試", createdAt: Date().timeIntervalSince1970))
        try voice.write(VoicePreview(session: "A", text: "測", level: 0, updatedAt: 1))
        let model = app()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        let outcome = model.clearDeviceRecords()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(voice.result?.text, "測試", "setup: the text was deleted")
        XCTAssertEqual(outcome, .failed)

        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        XCTAssertNil(voice.result)
        XCTAssertNil(voice.preview)
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(model.clearDeviceRecords(), .cleared, "no folder: nothing is there")
    }

    /// The app cannot read its own request any more: only the answer to this very request counts.
    func testHP27OnlyTheAnswerToThisRequestCounts() throws {
        let request = dir.appendingPathComponent(IOSKeyboardClearRequest.requestName)
        let done = dir.appendingPathComponent(IOSKeyboardClearRequest.doneName)
        let model = app()
        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        keyboard(dir).clearIfAsked()
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)
        let oldAnswer = try Data(contentsOf: done)

        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        let asked = try Data(contentsOf: request)
        func waits(_ what: String) {
            XCTAssertFalse(model.deviceRecords.isKeyboardCopyCleared, what)
            XCTAssertFalse(IOSDeviceRecords(container: dir, defaults: group).isKeyboardCopyCleared, "\(what), the app starts again")
        }
        waits("no answer yet")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: request.path)
        waits("unreadable")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: request.path)
        try Data([0xFF, 0xFE, 0xFF]).write(to: request)
        waits("damaged")
        try oldAnswer.write(to: request)
        waits("the old request and its answer are back")
        try FileManager.default.removeItem(at: request)
        waits("gone")

        try asked.write(to: request)
        keyboard(dir).clearIfAsked()
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)
    }

    /// The keyboard was stopped right after it wrote an old result into the shared folder.
    func testHP27AnOldResultInTheSharedFolderGoesBeforeTheAnswer() throws {
        keyboard(dir).run(hasFullAccess: true, rustActive: false)
        let file = dir.appendingPathComponent(IOSRustKeyboardDiagnosticFile.name)
        let old = try Data(contentsOf: file)
        let model = app()
        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        try old.write(to: file)
        keyboard(dir).clearIfAsked()
        XCTAssertNil(check)
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)

        // The same, and the old result cannot be deleted.
        XCTAssertEqual(model.clearDeviceRecords(), .cleared)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try old.write(to: file.appendingPathComponent("stuck"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        keyboard(dir).clearIfAsked()
        XCTAssertFalse(model.deviceRecords.isKeyboardCopyCleared)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        keyboard(dir).clearIfAsked()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(model.deviceRecords.isKeyboardCopyCleared)

        // A check that starts after the clear is new and stays.
        keyboard(dir).run(hasFullAccess: true, rustActive: false)
        keyboard(dir).clearIfAsked()
        XCTAssertNotNil(check)
    }

    /// HP26: what the note under the developer switch promises.
    func testHP26DeveloperModeOffStopsChecksAndKeepsOldResults() throws {
        let settings = IOSKey2TextSettings(defaults: group)
        let d = keyboard(dir)
        settings.developerModeEnabled = true
        XCTAssertTrue(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: false, now: 0))
        d.run(hasFullAccess: true, rustActive: false)
        settings.developerModeEnabled = false
        XCTAssertFalse(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: false, now: 1000))
        XCTAssertNotNil(check)
    }
}
