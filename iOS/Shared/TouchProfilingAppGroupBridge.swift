import Foundation
import TaipoIME

// Spec 055: the Touch Profiling recording session shared by the Taipo app (writer of the lock)
// and the Taipo keyboard (appender of tap lines). This file is the only reader and writer of
// `touch-profiling/` inside the App Group container.

/// Heartbeat lock written by the app while the Touch Profiling sandbox records (Spec 055 Behavior 3).
public struct TouchProfilingRecordingLock: Codable, Equatable, Sendable {
    public let sessionID: String
    public let startedAt: TimeInterval
    public let heartbeatAt: TimeInterval
    public let expiresAt: TimeInterval

    public init(sessionID: String, startedAt: TimeInterval, heartbeatAt: TimeInterval, expiresAt: TimeInterval) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.heartbeatAt = heartbeatAt
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case startedAt = "started_at"
        case heartbeatAt = "heartbeat_at"
        case expiresAt = "expires_at"
    }
}

public enum TouchProfilingCalibrationMode: String, Codable, Sendable {
    case off
    case twoZone = "two_zone"
    case hierarchical
    case mixed

    public init(appliedVariant: SpatialCalibrationVariant?) {
        switch appliedVariant {
        case nil: self = .off
        case .twoZone: self = .twoZone
        case .hierarchical: self = .hierarchical
        }
    }
}

/// One tap line appended by the keyboard: key, position, time, keyboard mode, and calibration mode.
/// The order of the keys shows what was typed. The sandbox explains this before recording (Spec 055 Behavior 13).
public struct TouchProfilingKeyboardTap: Codable, Equatable, Sendable {
    public let sessionID: String
    /// Wall-clock seconds since 1970.
    public let time: TimeInterval
    /// `zh` (Zhuyin board) or `en` (26-key English board).
    public let mode: String
    public let key: String
    /// Touch point in the letter-grid coordinate space (origin at the grid's top-left).
    public let x: Double
    public let y: Double
    public let keyCenterX: Double
    public let keyCenterY: Double
    /// Full keyboard width, the input of `GboardKeyboardMetrics.*KeyGeometries(forKeyboardWidth:)`.
    public let keyboardWidth: Double
    /// Absent in taps written by older keyboards.
    public let calibrationMode: TouchProfilingCalibrationMode?

    public init(sessionID: String, time: TimeInterval, mode: String, key: String, x: Double, y: Double,
                keyCenterX: Double, keyCenterY: Double, keyboardWidth: Double,
                calibrationMode: TouchProfilingCalibrationMode? = nil) {
        self.sessionID = sessionID
        self.time = time
        self.mode = mode
        self.key = key
        self.x = x
        self.y = y
        self.keyCenterX = keyCenterX
        self.keyCenterY = keyCenterY
        self.keyboardWidth = keyboardWidth
        self.calibrationMode = calibrationMode
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "sid"
        case time = "t"
        case mode
        case key
        case x
        case y
        case keyCenterX = "cx"
        case keyCenterY = "cy"
        case keyboardWidth = "kw"
        case calibrationMode = "calibration_mode"
    }
}

/// The keyboard-side recording gate (Spec 055 Behavior 4). All three must hold:
/// Full Access, not a secure (password) field, and an unexpired lock with a session ID.
public enum TouchProfilingRecordingGate {
    public static func allows(
        hasFullAccess: Bool,
        isSecureInput: Bool,
        lock: TouchProfilingRecordingLock?,
        now: TimeInterval
    ) -> Bool {
        guard hasFullAccess, !isSecureInput, let lock, !lock.sessionID.isEmpty else { return false }
        return now <= lock.expiresAt
    }
}

extension FileManager {
    /// Deletes `url`. Nothing there is fine; every other failure throws.
    public func removeItemIfPresent(at url: URL) throws {
        do { try removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

/// Reads and writes `touch-profiling/lock.json` and `touch-profiling/events.jsonl` in the App Group.
public struct TouchProfilingAppGroupBridge: Sendable {
    /// Lock lifetime after each heartbeat; the app refreshes it every `heartbeatInterval`.
    public static let lockLifetime: TimeInterval = 3.0
    public static let heartbeatInterval: TimeInterval = 1.2
    /// Upper bound on `events.jsonl` (about 3000 lines); further taps are dropped.
    public static let maxEventsFileBytes: UInt64 = 512 * 1024

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The App Group bridge, or `nil` when the container is unavailable (e.g. no Full Access).
    public static func appGroup() -> TouchProfilingAppGroupBridge? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
            .map { TouchProfilingAppGroupBridge(directory: $0.appendingPathComponent("touch-profiling", isDirectory: true)) }
    }

    var lockURL: URL { directory.appendingPathComponent("lock.json") }
    var eventsURL: URL { directory.appendingPathComponent("events.jsonl") }

    // MARK: App side (lock owner)

    /// Starts a new session: clears old events and writes a fresh lock.
    @discardableResult
    public func startSession(now: TimeInterval, sessionID: String = UUID().uuidString) throws -> TouchProfilingRecordingLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        deleteEvents()
        let lock = TouchProfilingRecordingLock(
            sessionID: sessionID,
            startedAt: now,
            heartbeatAt: now,
            expiresAt: now + Self.lockLifetime
        )
        try writeLock(lock)
        return lock
    }

    /// Extends the lock of `sessionID`; returns `nil` when that session's lock is gone.
    @discardableResult
    public func heartbeat(sessionID: String, now: TimeInterval) -> TouchProfilingRecordingLock? {
        guard let current = readLock(), current.sessionID == sessionID else { return nil }
        let next = TouchProfilingRecordingLock(
            sessionID: sessionID,
            startedAt: current.startedAt,
            heartbeatAt: now,
            expiresAt: now + Self.lockLifetime
        )
        do {
            try writeLock(next)
            return next
        } catch {
            return nil
        }
    }

    /// Ends recording immediately (Stop, sheet disappear, scene not active).
    public func clearLock() {
        try? FileManager.default.removeItem(at: lockURL)
    }

    public func deleteEvents() {
        try? FileManager.default.removeItem(at: eventsURL)
    }

    /// Deletes the whole folder: lock, taps, and what an interrupted write left behind (Spec 055 Behavior 12).
    /// Throws when something is still there.
    public func deleteAllFiles() throws {
        try FileManager.default.removeItemIfPresent(at: directory)
    }

    public var hasFiles: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.isEmpty == false
    }

    /// Taps of `sessionID`, skipping other sessions and partial or malformed lines.
    public func readTaps(sessionID: String) -> [TouchProfilingKeyboardTap] {
        guard let data = try? Data(contentsOf: eventsURL) else { return [] }
        let decoder = JSONDecoder()
        var taps: [TouchProfilingKeyboardTap] = []
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard let tap = try? decoder.decode(TouchProfilingKeyboardTap.self, from: Data(line)),
                  tap.sessionID == sessionID else { continue }
            taps.append(tap)
        }
        return taps
    }

    // MARK: Shared

    public func readLock() -> TouchProfilingRecordingLock? {
        guard let data = try? Data(contentsOf: lockURL) else { return nil }
        return try? JSONDecoder().decode(TouchProfilingRecordingLock.self, from: data)
    }

    /// The lock when it is still valid at `now`.
    public func activeLock(now: TimeInterval) -> TouchProfilingRecordingLock? {
        guard let lock = readLock(), !lock.sessionID.isEmpty, now <= lock.expiresAt else { return nil }
        return lock
    }

    // MARK: Keyboard side (single entry point)

    /// Appends one tap line when `TouchProfilingRecordingGate` allows it. Full Access and secure
    /// input are checked before any file is touched. Returns `true` when a line was written.
    @discardableResult
    public func recordKeyboardTap(
        hasFullAccess: Bool,
        isSecureInput: Bool,
        now: TimeInterval,
        mode: String,
        key: String,
        x: Double,
        y: Double,
        keyCenterX: Double,
        keyCenterY: Double,
        keyboardWidth: Double,
        calibrationMode: TouchProfilingCalibrationMode
    ) -> Bool {
        guard hasFullAccess, !isSecureInput else { return false }
        let lock = readLock()
        guard TouchProfilingRecordingGate.allows(
            hasFullAccess: hasFullAccess,
            isSecureInput: isSecureInput,
            lock: lock,
            now: now
        ), let lock else { return false }
        let tap = TouchProfilingKeyboardTap(
            sessionID: lock.sessionID,
            time: now,
            mode: mode,
            key: key,
            x: Self.round2(x),
            y: Self.round2(y),
            keyCenterX: Self.round2(keyCenterX),
            keyCenterY: Self.round2(keyCenterY),
            keyboardWidth: Self.round2(keyboardWidth),
            calibrationMode: calibrationMode
        )
        return append(tap)
    }

    private func append(_ tap: TouchProfilingKeyboardTap) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var line = try? encoder.encode(tap) else { return false }
        line.append(UInt8(ascii: "\n"))
        let fm = FileManager.default
        if !fm.fileExists(atPath: eventsURL.path) {
            guard (try? fm.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
                  fm.createFile(atPath: eventsURL.path, contents: nil) else { return false }
        }
        guard let handle = try? FileHandle(forWritingTo: eventsURL) else { return false }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            guard size + UInt64(line.count) <= Self.maxEventsFileBytes else { return false }
            try handle.write(contentsOf: line)
            return true
        } catch {
            return false
        }
    }

    private func writeLock(_ lock: TouchProfilingRecordingLock) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(lock).write(to: lockURL, options: .atomic)
    }

    static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100).rounded() / 100
    }
}
