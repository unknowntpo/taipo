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
    /// The random number of the test field (`TouchProfilingField.contentType(id:)`). Nil in locks of older versions.
    public let fieldID: String?

    public init(sessionID: String, startedAt: TimeInterval, heartbeatAt: TimeInterval, expiresAt: TimeInterval, fieldID: String?) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.heartbeatAt = heartbeatAt
        self.expiresAt = expiresAt
        self.fieldID = fieldID
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case startedAt = "started_at"
        case heartbeatAt = "heartbeat_at"
        case expiresAt = "expires_at"
        case fieldID = "field_id"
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

/// What the keyboard knows about the field it types into at one moment (Spec 055 Behavior 15).
public struct TouchProfilingField: Equatable, Sendable {
    public let hasFullAccess: Bool
    public let isSecureInput: Bool
    /// The host's `textContentType`. The app marks its test field with it; no other field has that value.
    public let contentType: String?
    /// The host's identifier of the field; nil while the focus moves or the keyboard is hidden.
    public let document: UUID?

    public init(hasFullAccess: Bool, isSecureInput: Bool, contentType: String?, document: UUID?) {
        self.hasFullAccess = hasFullAccess
        self.isSecureInput = isSecureInput
        self.contentType = contentType
        self.document = document
    }

    private static let mark = "dev.taipo.touch-test."

    /// The `textContentType` of the test field with the random number `id`.
    public static func contentType(id: String) -> String { mark + id }

    /// Whether this can be the test field at all. Asked before any file is read.
    var mayBeTestField: Bool {
        hasFullAccess && !isSecureInput && document != nil && contentType?.hasPrefix(Self.mark) == true
    }
}

/// The keyboard-side recording gate (Spec 055 Behavior 4). All must hold: Full Access, not a secure (password)
/// field, the test field of this very recording, and an unexpired lock with a session ID. What is unknown is a no.
public enum TouchProfilingRecordingGate {
    public static func allows(field: TouchProfilingField, lock: TouchProfilingRecordingLock?, now: TimeInterval) -> Bool {
        guard field.mayBeTestField, let lock, !lock.sessionID.isEmpty, let fieldID = lock.fieldID, !fieldID.isEmpty,
              field.contentType == TouchProfilingField.contentType(id: fieldID) else { return false }
        return now <= lock.expiresAt
    }
}

extension FileManager {
    /// Deletes `url`. Nothing there is fine; every other failure throws.
    public func removeItemIfPresent(at url: URL) throws {
        do { try removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

/// Reads and writes `touch-profiling/lock.json` and `touch-profiling/events-<session>.jsonl` in the App Group. The app
/// creates and deletes both; the keyboard only appends to an events file that is there.
public struct TouchProfilingAppGroupBridge: Sendable {
    /// Lock lifetime after each heartbeat; the app refreshes it every `heartbeatInterval`.
    public static let lockLifetime: TimeInterval = 3.0
    public static let heartbeatInterval: TimeInterval = 1.2
    /// The keyboard learns 7.6–16.6 ms late that the focus moved (Spec 065), so a tap is written only when the field
    /// is still the same after this time.
    public static let fieldConfirmDelay: TimeInterval = 0.1
    /// Upper bound on an events file (about 3000 lines); further taps are dropped.
    public static let maxEventsFileBytes: UInt64 = 512 * 1024

    public let directory: URL
    /// Unit-test seam: the lock file is read.
    var onReadLock: (@Sendable () -> Void)?

    public init(directory: URL) {
        self.directory = directory
    }

    /// The App Group bridge, or `nil` when the container is unavailable (e.g. no Full Access).
    public static func appGroup() -> TouchProfilingAppGroupBridge? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
            .map { TouchProfilingAppGroupBridge(directory: $0.appendingPathComponent("touch-profiling", isDirectory: true)) }
    }

    var lockURL: URL { directory.appendingPathComponent("lock.json") }
    private static let eventsPrefix = "events"
    func eventsURL(_ sessionID: String) -> URL { directory.appendingPathComponent("\(Self.eventsPrefix)-\(sessionID).jsonl") }

    // MARK: App side (lock owner)

    /// Starts a new session: clears old events, creates the events file and writes a fresh lock.
    @discardableResult
    public func startSession(now: TimeInterval, sessionID: String = UUID().uuidString, fieldID: String) throws -> TouchProfilingRecordingLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        deleteEvents()
        try Data().write(to: eventsURL(sessionID))
        let lock = TouchProfilingRecordingLock(
            sessionID: sessionID,
            startedAt: now,
            heartbeatAt: now,
            expiresAt: now + Self.lockLifetime,
            fieldID: fieldID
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
            expiresAt: now + Self.lockLifetime,
            fieldID: current.fieldID
        )
        do {
            try writeLock(next)
            return next
        } catch {
            return nil
        }
    }

    /// Ends recording immediately (Stop, sheet disappear, scene not active). False when the lock may still be there.
    @discardableResult
    public func clearLock() -> Bool {
        (try? FileManager.default.removeItemIfPresent(at: lockURL)) != nil
    }

    /// The taps of every recording.
    public func deleteEvents() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.eventsPrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Deletes the whole folder: lock, taps, and what an interrupted write left behind (Spec 055 Behavior 12).
    /// Throws when something is still there.
    public func deleteAllFiles() throws {
        try FileManager.default.removeItemIfPresent(at: directory)
    }

    /// A folder that is there and cannot be read counts as one with files.
    public var hasFiles: Bool {
        do { return try !FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty }
        catch CocoaError.fileReadNoSuchFile { return false } catch { return true }
    }

    /// Taps of `sessionID`, skipping other sessions and partial or malformed lines.
    public func readTaps(sessionID: String) -> [TouchProfilingKeyboardTap] {
        guard let data = try? Data(contentsOf: eventsURL(sessionID)) else { return [] }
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
        onReadLock?()
        guard let data = try? Data(contentsOf: lockURL) else { return nil }
        return try? JSONDecoder().decode(TouchProfilingRecordingLock.self, from: data)
    }

    /// The lock when it is still valid at `now`.
    public func activeLock(now: TimeInterval) -> TouchProfilingRecordingLock? {
        guard let lock = readLock(), !lock.sessionID.isEmpty, now <= lock.expiresAt else { return nil }
        return lock
    }

    // MARK: Keyboard side (single entry point)

    /// The recording that runs in `field` now. Asked when the finger goes down; no file is read outside a test field.
    public func recording(in field: TouchProfilingField, now: TimeInterval = Date().timeIntervalSince1970) -> String? {
        guard field.mayBeTestField, let lock = readLock(),
              TouchProfilingRecordingGate.allows(field: field, lock: lock, now: now) else { return nil }
        return lock.sessionID
    }

    /// Records one tap when `recording`, the one of the moment the finger went down, still runs in the field now and again
    /// after `fieldConfirmDelay`. `field` is asked both times; nil (the keyboard is gone, or it is another field) is a no.
    @MainActor
    public func recordKeyboardTap(
        in field: @escaping @MainActor () -> TouchProfilingField?,
        recording: String,
        clock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        mode: String,
        key: String,
        x: Double,
        y: Double,
        keyCenterX: Double,
        keyCenterY: Double,
        keyboardWidth: Double,
        calibrationMode: TouchProfilingCalibrationMode
    ) {
        guard let before = field() else { return }
        let time = clock()
        guard self.recording(in: before, now: time) == recording else { return }
        let tap = TouchProfilingKeyboardTap(
            sessionID: recording,
            time: time,
            mode: mode,
            key: key,
            x: Self.round2(x),
            y: Self.round2(y),
            keyCenterX: Self.round2(keyCenterX),
            keyCenterY: Self.round2(keyCenterY),
            keyboardWidth: Self.round2(keyboardWidth),
            calibrationMode: calibrationMode
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fieldConfirmDelay) {
            MainActor.assumeIsolated { _ = confirm(tap, tappedIn: before, now: field(), at: clock()) }
        }
    }

    /// Writes `tap` when nothing changed since: same field, same recording, lock still valid.
    @discardableResult
    func confirm(_ tap: TouchProfilingKeyboardTap, tappedIn before: TouchProfilingField, now after: TouchProfilingField?,
                 at time: TimeInterval) -> Bool {
        guard let after, after == before, let lock = readLock(), lock.sessionID == tap.sessionID,
              TouchProfilingRecordingGate.allows(field: after, lock: lock, now: time) else { return false }
        return append(tap)
    }

    /// Never creates the file or the folder: when the app has deleted them, a late tap must not bring them back.
    private func append(_ tap: TouchProfilingKeyboardTap) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var line = try? encoder.encode(tap) else { return false }
        line.append(UInt8(ascii: "\n"))
        guard let handle = try? FileHandle(forWritingTo: eventsURL(tap.sessionID)) else { return false }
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
