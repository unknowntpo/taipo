import TaipoCore
import TaipoIME
import TaipoRustCore
import TaipoVoiceIPC
import XCTest
@testable import TaipoIOSShared

/// Spec 062 Behaviors 8 and 9 on iOS. Runs with and without the Rust library: the public CI job has none.
@MainActor
final class IOSRustCoreDiagnosticsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var dir: URL!

    override func setUpWithError() throws {
        suite = "taipo.uf27.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func diagnostics(_ container: URL?) -> IOSRustKeyboardDiagnostics {
        IOSRustKeyboardDiagnostics(container: { container }, defaults: defaults, own: defaults)
    }

    func testUF20SwitchIsOffByDefaultAndNeedsDeveloperMode() {
        // "UF20: off by default; on needs Developer Mode and the switch; the store follows"
        let url = dir.appendingPathComponent("user.json")
        let provider = IOSRustPersonalMemory.provider(defaults: defaults, isSecureInput: { false })
        XCTAssertFalse(IOSRustPersonalMemory.isEnabled(in: defaults))
        RustPersonalMemorySettings.setEnabled(true, in: defaults)
        XCTAssertFalse(IOSRustPersonalMemory.isEnabled(in: defaults), "hidden switch")
        XCTAssertTrue(provider.open(url: url) is UserDictionary)
        IOSKey2TextSettings(defaults: defaults).developerModeEnabled = true
        XCTAssertTrue(IOSRustPersonalMemory.isEnabled(in: defaults))
        XCTAssertEqual(provider.open(url: url) is UserDictionary, !TaipoRustCoreInfo.isLinked, "without Rust the switch does nothing")
        XCTAssertEqual(TaipoRustCoreInfo.rustVersion != nil, TaipoRustCoreInfo.isLinked)
    }

    func testUF22SecureFieldBlocksRustRecord() throws {
        // "UF22: while the host field is secure, record throws and no file appears"
        let controller = KeyboardViewController()
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
        let url = dir.appendingPathComponent("user.json")
        RustPersonalMemorySettings.setEnabled(true, in: defaults)
        IOSKey2TextSettings(defaults: defaults).developerModeEnabled = true
        var store = IOSRustPersonalMemory.provider(defaults: defaults, isSecureInput: { model.isSecureInput }).open(url: url)
        try whenRustIsLinked(usesSwift: store is UserDictionary) {
            model.secureInputOverrideForTesting = true
            model.hostChanged()
            XCTAssertThrowsError(try store.record(keys: "up ", text: "音", precedingText: "", language: .zh, newWord: nil, persist: true)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    /// Without Rust the guard never wraps the store (UF28); RustPersonalMemoryGuardTests covers it with a fake one.
    private func whenRustIsLinked(usesSwift noRust: Bool, _ body: () throws -> Void) throws {
        XCTAssertEqual(noRust, !TaipoRustCoreInfo.isLinked)
        if !noRust { try body() }
    }

    func testUF27NoFullAccessRecordsTheErrorAndKeepsTheReport() throws {
        // "UF27: no container → a status, no crash; with Full Access back, the kept report is handed over"
        let off = diagnostics(nil).run(hasFullAccess: false, rustActive: false)
        XCTAssertEqual(off.checks.first, RustCoreCheck("folder", false, "no App Group container"))
        XCTAssertEqual(off.checks.last, RustCoreCheck("report", false, "Cocoa error \(CocoaError.fileNoSuchFile.rawValue)"))
        XCTAssertNil(IOSRustKeyboardDiagnosticFile.read(container: nil))

        let on = diagnostics(dir).run(hasFullAccess: true, rustActive: true)
        XCTAssertTrue(on.hasFullAccess)
        let file = try XCTUnwrap(IOSRustKeyboardDiagnosticFile.read(container: dir))
        XCTAssertEqual(file.latest.checks, on.checks)
        XCTAssertEqual(file.withoutFullAccess?.checks, off.checks)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [IOSRustKeyboardDiagnosticFile.name], "the test folder is gone")
        if TaipoRustCoreInfo.isLinked { XCTAssertEqual(on.checks.filter { !$0.passed }, []) }
    }

    func testUF27ReadOnlyContainerGivesAnErrno() throws {
        // "UF27: a container that cannot be written gives the errno in the report"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        let report = diagnostics(dir).run(hasFullAccess: false, rustActive: false)
        XCTAssertEqual(report.checks.last, RustCoreCheck("report", false, "errno 13 (EACCES)"))
    }

    func testUF27RunsOnlyInDeveloperModeAndAtMostOnceAMinute() {
        // "UF27: nothing runs outside Developer Mode; then once a minute, or when Full Access or the store changes"
        let d = diagnostics(dir)
        XCTAssertFalse(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: false, now: 0))
        IOSKey2TextSettings(defaults: defaults).developerModeEnabled = true
        XCTAssertFalse(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: true, now: 0), "never in a secure field")
        XCTAssertTrue(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: false, now: 0))
        XCTAssertFalse(d.claim(hasFullAccess: true, rustActive: false, isSecureInput: false, now: 59))
        XCTAssertTrue(d.claim(hasFullAccess: false, rustActive: false, isSecureInput: false, now: 59))
        XCTAssertTrue(d.claim(hasFullAccess: false, rustActive: true, isSecureInput: false, now: 59))
        XCTAssertTrue(d.claim(hasFullAccess: false, rustActive: true, isSecureInput: false, now: 119))
    }

    func testUF27ACancelledRunWritesNothingAndKeepsTheLastReport() throws {
        // "UF27: cancelled before it starts → no file; cancelled later → the last complete report stays"
        _ = diagnostics(dir).run(hasFullAccess: false, rustActive: false) { true }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        XCTAssertNil(defaults.data(forKey: IOSRustKeyboardDiagnostics.keptReportKey))
        _ = diagnostics(dir).run(hasFullAccess: true, rustActive: false)
        let before = IOSRustKeyboardDiagnosticFile.read(container: dir)
        _ = diagnostics(dir).run(hasFullAccess: true, rustActive: true) { true }
        XCTAssertNotNil(before)
        XCTAssertEqual(IOSRustKeyboardDiagnosticFile.read(container: dir), before)
    }

    func testUF27AppSelfTestAndCopiedReport() async throws {
        // "UF27: the self-test passes with Rust, says so without it, and the copied text has no path or typed text"
        let checks = await IOSRustAppDiagnostics.run(container: dir)
        if TaipoRustCoreInfo.isLinked {
            XCTAssertEqual(checks.map(\.name), ["flock", "concurrency", "tombstone", "dictionary", "lookup", "hsb"])
            XCTAssertEqual(checks.filter { !$0.passed }, [])
        } else {
            XCTAssertEqual(checks.map(\.passed), [false])
        }
        let missing = await IOSRustAppDiagnostics.run(container: nil)
        XCTAssertEqual(missing, [RustCoreCheck("folder", false, "no App Group container")])

        _ = diagnostics(nil).run(hasFullAccess: false, rustActive: false)
        _ = diagnostics(dir).run(hasFullAccess: true, rustActive: false)
        let text = IOSRustAppDiagnostics.report(keyboard: IOSRustKeyboardDiagnosticFile.read(container: dir), app: checks, appFootprintMB: 20,
                                                version: "1.0", build: "1", system: "18.0", hardware: "iPhone17,1")
        for part in ["[鍵盤]", "[鍵盤，完整取用關閉時]", "[主 App]", "完整取用：開", "完整取用：關", "記憶體：20.0 MB"] {
            XCTAssertTrue(text.contains(part), part)
        }
        for part in ["/Users", "/private", "/var", "file:", dir.lastPathComponent, "user.json"] { XCTAssertFalse(text.contains(part), part) }
        let empty = IOSRustAppDiagnostics.report(keyboard: nil, app: [], appFootprintMB: 1, version: "1", build: "1", system: "1", hardware: "x")
        XCTAssertTrue(empty.contains("尚無紀錄") && empty.contains("尚未自測"))
    }
}
