import Darwin
import Foundation
import TaipoCore

/// One check of the Rust core. `detail` holds numbers, error codes and fixed words only, never user text.
public struct RustCoreCheck: Codable, Equatable, Sendable {
    public var name: String
    public var passed: Bool
    public var detail: String

    public init(_ name: String, _ passed: Bool, _ detail: String) {
        (self.name, self.passed, self.detail) = (name, passed, detail)
    }
}

/// The stop signal of one probe run. It stays on after the first `true`, and any thread may read or set it.
public final class RustCoreProbeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let source: @Sendable () -> Bool
    private var cancelled = false

    public init(_ source: @escaping @Sendable () -> Bool = { false }) { self.source = source }

    public func cancel() { lock.withLock { cancelled = true } }

    public var isCancelled: Bool {
        if lock.withLock({ cancelled }) { return true }
        guard source() else { return false } // outside the lock: the source may take its own
        cancel()
        return true
    }

    func check() throws { if isCancelled { throw CancellationError() } }
}

/// Spec 062 Behavior 9: checks of the Rust core on the running device. Every check works on made-up data in a
/// folder of its own under `container` and deletes that folder; `user.json` is never opened.
public enum RustCoreProbe {
    public static let concurrentWrites = 20

    /// `errno` text such as `errno 1 (EPERM)`; the codes a sandbox gives are named.
    public static func errnoText(_ code: Int32) -> String {
        let names: [Int32: String] = [EPERM: "EPERM", EACCES: "EACCES", ENOENT: "ENOENT", EROFS: "EROFS",
                                      EWOULDBLOCK: "EWOULDBLOCK", ENOLCK: "ENOLCK", ENOTSUP: "ENOTSUP", EDEADLK: "EDEADLK"]
        return "errno \(code)" + (names[code].map { " (\($0))" } ?? "")
    }

    /// `flock` on a folder, without waiting. Names the call that failed.
    public static func flockCheck(_ directory: URL, isCancelled: () -> Bool = { false }) -> RustCoreCheck {
        let name = "flock"
        if isCancelled() { return cancelled(name) }
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return RustCoreCheck(name, false, "open \(errnoText(errno))") }
        defer { close(fd) }
        if isCancelled() { return cancelled(name) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return RustCoreCheck(name, false, "flock \(errnoText(errno))") }
        flock(fd, LOCK_UN)
        return RustCoreCheck(name, true, "ok")
    }

    private static func cancelled(_ name: String) -> RustCoreCheck { RustCoreCheck(name, false, "cancelled") }

    private static let notLinked = [RustCoreCheck("linked", false, "Rust library not in this build")]

    /// The short check the keyboard runs: lock the folder, then write, reopen and look up one made-up word.
    /// `isCancelled` works as in `appChecks`.
    public static func keyboardChecks(container: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [RustCoreCheck] {
        #if canImport(taipo_core_ffiFFI)
        let stop = RustCoreProbeCancellation(isCancelled)
        return inFolder("rust-core-probe-keyboard", of: container, ["flock", "dictionary", "lookup"], stop) { folder in
            let lock = flockCheck(folder) { stop.isCancelled }
            guard lock.passed || stop.isCancelled else { return [lock] } // without a lock the dictionary cannot save either
            return [lock] + dictionaryChecks(folder.appendingPathComponent("rust-phase1-keyboard-probe.json"), stop)
        }
        #else
        return notLinked
        #endif
    }

    /// The full check the host app runs. `isCancelled` is read before the folder is made and before every lock, open
    /// and write. After the first `true` only the folder is deleted, and every check not finished says "cancelled".
    public static func appChecks(container: URL, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [RustCoreCheck] {
        #if canImport(taipo_core_ffiFFI)
        let stop = RustCoreProbeCancellation(isCancelled)
        let names = ["flock", "concurrency", "tombstone", "dictionary", "lookup", "hsb"]
        return inFolder("rust-core-probe-app", of: container, names, stop) { folder in
            let lock = flockCheck(folder) { stop.isCancelled }
            let hsb = { attempt(["hsb"], stop) { [hsbCheck()] } }
            guard lock.passed || stop.isCancelled else { return [lock] + hsb() }
            let url = folder.appendingPathComponent("rust-phase1-app-probe.json")
            return [lock] + attempt(["concurrency"], stop) { [try concurrencyCheck(url, stop)] }
                + attempt(["tombstone"], stop) { [try tombstoneCheck(url, stop)] }
                + dictionaryChecks(url, stop) + hsb()
        }
        #else
        return notLinked
        #endif
    }

    #if canImport(taipo_core_ffiFFI)
    private static func code(_ error: Error) -> String {
        switch error {
        case let e as TaipoCoreError: return "\(e)" // Rust errors carry no user text
        default: return "\(type(of: error))"
        }
    }

    /// Runs `body` in a new folder `<container>/<name>` and deletes it. A folder left by a killed run is removed first.
    private static func inFolder(_ name: String, of container: URL, _ checks: [String], _ stop: RustCoreProbeCancellation,
                                 _ body: (URL) -> [RustCoreCheck]) -> [RustCoreCheck] {
        if stop.isCancelled { return checks.map(cancelled) }
        let folder = container.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard mkdir(folder.path, 0o700) == 0 else { return [RustCoreCheck("folder", false, "mkdir \(errnoText(errno))")] }
        return body(folder)
    }

    /// The checks `names`, or "cancelled" for each when the run stops before or during them. `body` throws only that.
    private static func attempt(_ names: [String], _ stop: RustCoreProbeCancellation, _ body: () throws -> [RustCoreCheck]) -> [RustCoreCheck] {
        do {
            try stop.check()
            return try body()
        } catch {
            return names.map(cancelled)
        }
    }

    /// Write, reopen, look up; then 1,000 lookups for the median and p95.
    private static func dictionaryChecks(_ url: URL, _ stop: RustCoreProbeCancellation) -> [RustCoreCheck] {
        attempt(["dictionary", "lookup"], stop) { try writeAndLookUp(url, stop) }
    }

    private static func writeAndLookUp(_ url: URL, _ stop: RustCoreProbeCancellation) throws -> [RustCoreCheck] {
        do {
            let d = try TaipoUserDict.open(path: url.path)
            for i in 0..<50 {
                try stop.check()
                _ = try d.record(keys: "probe\(i)", text: "probe-\(i)", precedingText: "", persist: false)
            }
            try stop.check()
            try d.save()
            try stop.check()
            let r = try TaipoUserDict.open(path: url.path)
            let found = r.lookupText(keys: "probe7", precedingText: "") == "probe-7"
            var micros: [Double] = []
            for i in 0..<1_000 {
                let key = "probe\(i % 50)"
                let start = DispatchTime.now().uptimeNanoseconds
                _ = r.lookupText(keys: key, precedingText: "")
                micros.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000)
            }
            micros.sort()
            return [RustCoreCheck("dictionary", found, found ? "ok" : "lookup after reopen failed"),
                    RustCoreCheck("lookup", true, String(format: "p50 %.1f µs, p95 %.1f µs", micros[500], micros[950]))]
        } catch let error as CancellationError {
            throw error
        } catch {
            return [RustCoreCheck("dictionary", false, code(error))]
        }
    }

    /// 4 threads, 5 writes each, one handle per thread on one path: all 20 survive and no other file is left.
    private static func concurrencyCheck(_ url: URL, _ stop: RustCoreProbeCancellation) throws -> RustCoreCheck {
        let name = "concurrency"
        let threads = 4
        let failures = ErrorList()
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            do {
                try stop.check()
                let d = try TaipoUserDict.open(path: url.path)
                for i in 0..<(concurrentWrites / threads) {
                    try stop.check()
                    _ = try d.record(keys: "t\(t)w\(i)", text: "t\(t)-w\(i)", precedingText: "", persist: true)
                }
            } catch {
                failures.add(code(error))
            }
        }
        try stop.check()
        let saved = (try? TaipoUserDict.open(path: url.path).entryCount()) ?? 0
        let files = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        let stray = files.filter { $0 != url.lastPathComponent }.count
        let errors = failures.list
        return RustCoreCheck(name, saved == UInt64(concurrentWrites) && stray == 0 && errors.isEmpty,
                             "\(saved)/\(concurrentWrites) saved, \(stray) stray files" + errors.prefix(1).map { ", \($0)" }.joined())
    }

    /// Forget `é` (one scalar) and the automatic record of `e` + U+0301 must be blocked.
    private static func tombstoneCheck(_ url: URL, _ stop: RustCoreProbeCancellation) throws -> RustCoreCheck {
        let name = "tombstone"
        do {
            let failed = RustCoreCheck(name, false, "could not record and forget")
            let d = try TaipoUserDict.open(path: url.path)
            try stop.check()
            guard case let .recorded(id) = try d.record(keys: "nfc", text: "\u{e9}", precedingText: "", persist: true) else { return failed }
            try stop.check()
            guard try d.forget(entryId: id, addTombstone: true) else { return failed }
            try stop.check()
            let reopened = try TaipoUserDict.open(path: url.path)
            try stop.check()
            let again = try reopened.record(keys: "nfc", text: "e\u{301}", precedingText: "", persist: true)
            return RustCoreCheck(name, again == .blockedByTombstone, again == .blockedByTombstone ? "blocked" : "not blocked")
        } catch let error as CancellationError {
            throw error
        } catch {
            return RustCoreCheck(name, false, code(error))
        }
    }

    /// Touch calibration math on this CPU, with made-up taps. The keyboard's own calibrator is not involved.
    private static func hsbCheck() -> RustCoreCheck {
        let name = "hsb"
        do {
            var frames = (0..<11).map { KeyRect(x: Double($0) * 38, y: 0, width: 36, height: 44) }
            for row in 1...3 {
                frames += (0..<10).map { KeyRect(x: Double($0) * 42, y: Double(row) * 48, width: 40, height: 44) }
            }
            let layout = try TaipoKeyLayout(frames: frames, gridWidth: 420)
            let cal = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: nil)
            let key = 14 // second row, left half
            let (cx, cy) = (frames[key].x + 20, frames[key].y + 22)
            for _ in 0..<200 { _ = cal.observeTap(rawX: cx, rawY: cy + 8, keyIndex: UInt32(key), layout: layout, isSecureInput: false) }
            let before = cal.memorySnapshotJson()
            _ = cal.observeTap(rawX: cx, rawY: cy + 8, keyIndex: UInt32(key), layout: layout, isSecureInput: true)
            let secureIgnored = cal.memorySnapshotJson() == before
            let dy = cal.keyOffset(layout: layout, index: UInt32(key))?.dy ?? .nan
            let hit = cal.decode(x: cx, y: cy + 8, layout: layout)?.index == UInt32(key)
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<1_000 { _ = cal.decode(x: cx, y: cy, layout: layout) }
            let micros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let learned = dy.isFinite && dy > 0 && cal.decode(x: .nan, y: 0, layout: layout) == nil
            return RustCoreCheck(name, learned && hit && secureIgnored, String(format: "offset %.3f, decode %.1f µs", dy, micros))
        } catch {
            return RustCoreCheck(name, false, code(error))
        }
    }

    private final class ErrorList: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var list: [String] { lock.withLock { items } }
    }
    #endif
}
