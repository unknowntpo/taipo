import Foundation
import TaipoCore
import TaipoIME
import TaipoRustCore
import UIKit

/// Spec 062 Behavior 8: the iOS side of the developer switch 「Rust 個人詞庫底層（實驗）」.
public enum IOSRustPersonalMemory {
    /// On only while Developer Mode is on too, because the switch is hidden without it.
    public static func isEnabled(in defaults: UserDefaults = IOSAppGroup.defaults) -> Bool {
        IOSKey2TextSettings(defaults: defaults).developerModeEnabled && RustPersonalMemorySettings.isEnabled(in: defaults)
    }

    public static func provider(defaults: UserDefaults = IOSAppGroup.defaults,
                                isSecureInput: @escaping () -> Bool) -> PersonalMemoryProvider {
        .rust(isEnabled: { isEnabled(in: defaults) }, isSecureInput: isSecureInput)
    }
}

/// What the keyboard process found (Spec 062 Behavior 9). Numbers, fixed words and error codes only.
public struct IOSRustKeyboardReport: Codable, Equatable, Sendable {
    public var time: Double
    public var rustLinked: Bool
    public var switchOn: Bool
    public var rustActive: Bool
    public var hasFullAccess: Bool
    public var footprintMB: Double
    public var checks: [RustCoreCheck]
}

/// `rust-phase1-keyboard-diag.json`. Without Full Access the keyboard may not be able to write to the App Group;
/// then it keeps the report in its own container and hands it over the next time a write works.
public struct IOSRustKeyboardDiagnosticFile: Codable, Equatable, Sendable {
    public static let name = "rust-phase1-keyboard-diag.json"
    public var latest: IOSRustKeyboardReport
    public var withoutFullAccess: IOSRustKeyboardReport?

    public static func read(container: URL? = IOSRustKeyboardDiagnostics.appGroupContainer) -> Self? {
        guard let url = container?.appendingPathComponent(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Runs in the keyboard, only in Developer Mode, off the main thread, at most once a minute.
public final class IOSRustKeyboardDiagnostics: @unchecked Sendable {
    public static let shared = IOSRustKeyboardDiagnostics()
    public static let interval: TimeInterval = 60
    static let keptReportKey = "ios.rustCore.reportWithoutFullAccess"
    static let clearedRequestKey = "ios.rustCore.clearedRequest"

    public static var appGroupContainer: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
    }

    private let container: () -> URL?
    private let defaults: UserDefaults
    private let own: UserDefaults
    private let lock = NSLock()
    /// A clear and the write of a result do not mix inside the keyboard.
    private let files = NSRecursiveLock()
    private var last: (time: TimeInterval, hasFullAccess: Bool, rustActive: Bool)?

    public init(container: @escaping () -> URL? = { IOSRustKeyboardDiagnostics.appGroupContainer },
                defaults: UserDefaults = IOSAppGroup.defaults, own: UserDefaults = .standard) {
        (self.container, self.defaults, self.own) = (container, defaults, own)
    }

    /// Whether a run is due now; `true` also books it. Never in a secure field: the check calls Rust `record`.
    func claim(hasFullAccess: Bool, rustActive: Bool, isSecureInput: Bool, now: TimeInterval) -> Bool {
        guard !isSecureInput, IOSKey2TextSettings(defaults: defaults).developerModeEnabled else { return false }
        return lock.withLock {
            if let last, last.hasFullAccess == hasFullAccess, last.rustActive == rustActive, now - last.time < Self.interval {
                return false
            }
            last = (now, hasFullAccess, rustActive)
            return true
        }
    }

    /// Spec 066 Behavior 17: deletes the keyboard's own copy once per request of the app and confirms it. The shared
    /// file goes too: a check that was cut off may have written it after the app deleted it. Confirms only when both
    /// are gone. The keyboard remembers the request: without Full Access the answer may not get out, and later results
    /// must stay. Returns the request that is dealt with.
    @discardableResult
    func clearIfAsked() -> String? {
        files.lock()
        defer { files.unlock() }
        guard let clear = container().map(IOSKeyboardClearRequest.init(folder:)), let request = clear.request else { return nil }
        if own.string(forKey: Self.clearedRequestKey) != request {
            own.removeObject(forKey: Self.keptReportKey)
            let shared = clear.folder.appendingPathComponent(IOSRustKeyboardDiagnosticFile.name)
            guard own.object(forKey: Self.keptReportKey) == nil,
                  (try? FileManager.default.removeItemIfPresent(at: shared)) != nil else { return nil }
            own.set(request, forKey: Self.clearedRequestKey)
        }
        if clear.answer != request { try? clear.finish(request) }
        return request
    }

    /// Called when the keyboard appears. Waits a moment so the footprint includes the loaded keyboard.
    /// `isSecureInput` is read on the main thread when the run is booked and again just before it starts, because the
    /// field can change while it waits. The caller cancels the returned signal when the field turns secure or the
    /// keyboard goes away; the run then takes no further lock and writes no further file.
    public func runIfDue(hasFullAccess: Bool, rustActive: Bool,
                         isSecureInput: @escaping @MainActor @Sendable () -> Bool) -> RustCoreProbeCancellation {
        let stop = RustCoreProbeCancellation()
        DispatchQueue.global(qos: .utility).async { [self] in clearIfAsked() } // also with Developer Mode off
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
            guard !stop.isCancelled,
                  claim(hasFullAccess: hasFullAccess, rustActive: rustActive,
                        isSecureInput: MainActor.assumeIsolated { isSecureInput() },
                        now: ProcessInfo.processInfo.systemUptime) else { return }
            DispatchQueue.global(qos: .utility).async {
                // The activity keeps the process awake while a lock in the App Group is held (TN2408).
                ProcessInfo.processInfo.performExpiringActivity(withReason: "taipo.rust.probe") { expired in
                    if expired { return stop.cancel() } // on another thread while the run goes on
                    if stop.isCancelled { return }
                    if DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { isSecureInput() } }) { stop.cancel() }
                    self.run(hasFullAccess: hasFullAccess, rustActive: rustActive) { stop.isCancelled }
                }
            }
        }
        return stop
    }

    /// A cancelled run writes no report, so the last complete one stays.
    @discardableResult
    func run(hasFullAccess: Bool, rustActive: Bool, isCancelled: @escaping @Sendable () -> Bool = { false }) -> IOSRustKeyboardReport {
        let folder = container()
        let cleared = clearIfAsked()
        var report = IOSRustKeyboardReport(
            time: Date().timeIntervalSince1970, rustLinked: TaipoRustCoreInfo.isLinked,
            switchOn: IOSRustPersonalMemory.isEnabled(in: defaults), rustActive: rustActive,
            hasFullAccess: hasFullAccess, footprintMB: iosPhysFootprintMB(), checks: [])
        report.checks = folder.map { RustCoreProbe.keyboardChecks(container: $0, isCancelled: isCancelled) }
            ?? [RustCoreCheck("folder", false, "no App Group container")]
        if isCancelled() { return report }
        files.lock()
        defer { files.unlock() }
        // The user cleared while this check ran: its result is not written.
        func isOutdated() -> Bool { folder.map { IOSKeyboardClearRequest(folder: $0).request != cleared } ?? false }
        if isOutdated() { clearIfAsked(); return report }
        let kept = own.data(forKey: Self.keptReportKey).flatMap { try? JSONDecoder().decode(IOSRustKeyboardReport.self, from: $0) }
        let file = IOSRustKeyboardDiagnosticFile(latest: report, withoutFullAccess: hasFullAccess ? kept : report)
        do {
            guard let folder else { throw CocoaError(.fileNoSuchFile) }
            try JSONEncoder().encode(file).write(to: folder.appendingPathComponent(IOSRustKeyboardDiagnosticFile.name), options: .atomic)
        } catch {
            var detail = "Cocoa error \((error as NSError).code)"
            if let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain {
                detail = RustCoreProbe.errnoText(Int32(clamping: posix.code))
            }
            report.checks.append(RustCoreCheck("report", false, detail))
        }
        if !hasFullAccess { own.set(try? JSONEncoder().encode(report), forKey: Self.keptReportKey) }
        // Cleared during the write. Another keyboard process may have confirmed already, so delete here too.
        if let folder, isOutdated() {
            try? FileManager.default.removeItemIfPresent(at: folder.appendingPathComponent(IOSRustKeyboardDiagnosticFile.name))
            own.removeObject(forKey: Self.keptReportKey)
            clearIfAsked()
        }
        return report
    }
}

/// The host app's self-test and the text 「複製診斷報告」 copies.
public enum IOSRustAppDiagnostics {
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var expired = false
        var isExpired: Bool { lock.withLock { expired } }
        /// `true` when the work has not started and never will.
        func expire() -> Bool { lock.withLock { expired = true; return !started } }
        func start() { lock.withLock { started = true } }
    }

    /// Runs off the main thread and keeps the app awake until the last lock is released. When iOS is about to
    /// suspend the app, the remaining writes are dropped.
    public static func run(container: URL? = IOSRustKeyboardDiagnostics.appGroupContainer) async -> [RustCoreCheck] {
        guard let container else { return [RustCoreCheck("folder", false, "no App Group container")] }
        let progress = Progress()
        return await withCheckedContinuation { done in
            ProcessInfo.processInfo.performExpiringActivity(withReason: "taipo.rust.selftest") { expired in
                if expired {
                    if progress.expire() { done.resume(returning: [RustCoreCheck("folder", false, "suspended before start")]) }
                    return
                }
                progress.start()
                done.resume(returning: RustCoreProbe.appChecks(container: container) { progress.isExpired })
            }
        }
    }

    public static func title(_ check: RustCoreCheck) -> String {
        switch check.name {
        case "linked": return "Rust 函式庫"
        case "folder": return "測試資料夾"
        case "flock": return "資料夾鎖"
        case "concurrency": return "20 筆同時寫入"
        case "tombstone": return "不再學習"
        case "dictionary": return "寫入後重讀"
        case "lookup": return "查詢延遲"
        case "hsb": return "觸控校準運算"
        case "report": return "寫入共享容器"
        default: return check.name
        }
    }

    /// Plain text with versions, numbers, fixed words and error codes. No typed text, no names, no identifiers.
    public static func report(keyboard: IOSRustKeyboardDiagnosticFile?, app: [RustCoreCheck], appFootprintMB: Double,
                              version: String, build: String, system: String, hardware: String) -> String {
        func rows(_ checks: [RustCoreCheck]) -> [String] {
            checks.map { "- \(title($0))：\($0.passed ? "通過" : "失敗")（\($0.detail)）" }
        }
        func rows(_ r: IOSRustKeyboardReport) -> [String] {
            ["- 開關：\(r.switchOn ? "開" : "關")；鍵盤使用：\(r.rustActive ? "Rust" : "Swift")；完整取用：\(r.hasFullAccess ? "開" : "關")",
             String(format: "- 記憶體：%.1f MB", r.footprintMB)] + rows(r.checks)
        }
        var lines = ["Taipo Rust 底層真機體檢", "版本 \(version) (\(build))，iOS \(system)，\(hardware)，Rust \(TaipoRustCoreInfo.rustVersion ?? "無")"]
        lines.append("[鍵盤]")
        lines += keyboard.map { rows($0.latest) } ?? ["- 尚無紀錄"]
        if let old = keyboard?.withoutFullAccess, old != keyboard?.latest {
            lines.append("[鍵盤，完整取用關閉時]")
            lines += rows(old)
        }
        lines.append("[主 App]")
        lines.append(String(format: "- 記憶體：%.1f MB", appFootprintMB))
        lines += app.isEmpty ? ["- 尚未自測"] : rows(app)
        return lines.joined(separator: "\n")
    }

    /// Hardware model such as `iPhone17,1`.
    public static var hardware: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
