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

/// What happened to a letter finger of the recording. Only how often is written (Spec 055 Behavior 17).
public enum TouchProfilingTouchCode: String, CaseIterable, Sendable {
    /// The finger went down on the letters.
    case down
    /// The keyboard took its letter.
    case sent
    /// The system or the keyboard took the finger away before its letter went in.
    case cancelled
    /// No tap line: no key under the finger, the letter had to wait for its field, or the field or the lock did not fit.
    case notRecorded = "not_recorded"
    /// It was lifted outside the letters. Its last letter still goes in, so it also counts as `sent`.
    case slidOut = "slid_out"
}

/// Why a recording ended (Spec 055 Behavior 17).
public enum TouchProfilingStopReason: String, Codable, CaseIterable, Error, Sendable {
    case user = "user_stop"
    /// Not in front, but not in the background either: Control Center, Notification Center, a system alert.
    case appInactive = "app_inactive"
    case appBackground = "app_background"
    case lockMissing = "lock_missing"
    case lockUnreadable = "lock_unreadable"
    /// The lock is that of another recording.
    case lockReplaced = "lock_replaced"
    case lockWriteFailed = "lock_write_failed"
    case pageClosed = "page_closed"
    case other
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

/// Reads and writes `touch-profiling/lock.json`, `touch-profiling/events-<session>.jsonl` and
/// `touch-profiling/counts-<session>.jsonl` in the App Group. The app creates and deletes them; the keyboard only appends to
/// an events or counts file that is there.
public struct TouchProfilingAppGroupBridge: Sendable {
    /// Lock lifetime after each heartbeat; the app refreshes it every `heartbeatInterval`.
    public static let lockLifetime: TimeInterval = 3.0
    public static let heartbeatInterval: TimeInterval = 1.2
    /// How long after it expired a lock can still be extended, by a page whose timer came late. Until then its recording is
    /// nobody's leftover.
    static let renewalLimit: TimeInterval = 60
    /// The keyboard learns 7.6–16.6 ms late that the focus moved (Spec 065), so a tap is written only when the field
    /// is still the same after this time.
    public static let fieldConfirmDelay: TimeInterval = 0.1
    /// Upper bound on an events file (about 3000 lines) and on a counts file; further lines are dropped.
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
    private static let countsPrefix = "counts"
    func countsURL(_ sessionID: String) -> URL { directory.appendingPathComponent("\(Self.countsPrefix)-\(sessionID).jsonl") }

    // MARK: App side (lock owner)

    /// Starts a new session: clears old events, creates the events and counts files and writes a fresh lock.
    @discardableResult
    public func startSession(now: TimeInterval, sessionID: String = UUID().uuidString, fieldID: String) throws -> TouchProfilingRecordingLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        deleteEvents()
        try Data().write(to: eventsURL(sessionID))
        try Data().write(to: countsURL(sessionID))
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
        try? refreshLock(sessionID: sessionID, now: now).get()
    }

    /// As `heartbeat`, with the reason when the recording cannot go on.
    public func refreshLock(sessionID: String, now: TimeInterval) -> Result<TouchProfilingRecordingLock, TouchProfilingStopReason> {
        let current: TouchProfilingRecordingLock
        switch readLockFile() {
        case let .lock(lock): current = lock
        case .missing: return .failure(.lockMissing)
        case .broken, .unreadable: return .failure(.lockUnreadable)
        }
        guard current.sessionID == sessionID else { return .failure(.lockReplaced) }
        guard Self.mayBeExtended(current, now: now) else { return .failure(.other) }
        let next = TouchProfilingRecordingLock(
            sessionID: sessionID,
            startedAt: current.startedAt,
            heartbeatAt: now,
            expiresAt: now + Self.lockLifetime,
            fieldID: current.fieldID
        )
        do {
            try writeLock(next)
            return .success(next)
        } catch {
            return .failure(.lockWriteFailed)
        }
    }

    // The app changes the lock and the files on its main thread only, so no recording can start between a look at the lock and
    // the deletion after it.

    private enum LockFile { case lock(TouchProfilingRecordingLock), missing, broken, unreadable }

    /// `broken` was read and lets nobody record. Of `unreadable` nobody knows whose it is.
    private func readLockFile() -> LockFile {
        let data: Data
        do { data = try Data(contentsOf: lockURL) }
        catch CocoaError.fileReadNoSuchFile { return .missing } catch { return .unreadable }
        guard let lock = try? JSONDecoder().decode(TouchProfilingRecordingLock.self, from: data) else { return .broken }
        return .lock(lock)
    }

    private static func mayBeExtended(_ lock: TouchProfilingRecordingLock, now: TimeInterval) -> Bool {
        now <= lock.expiresAt + renewalLimit
    }

    /// Ends the recording `sessionID` immediately (Stop, sheet disappear, scene not active). Deletes the lock only when it was
    /// read and is the one of `sessionID`. False when that lock may still be there.
    public func clearLock(of sessionID: String) -> Bool {
        switch readLockFile() {
        case let .lock(lock) where lock.sessionID == sessionID: return clearLock()
        case .lock, .missing, .broken: return true
        case .unreadable: return false
        }
    }

    /// Whoever it belongs to. False when the lock may still be there.
    @discardableResult
    public func clearLock() -> Bool {
        (try? FileManager.default.removeItemIfPresent(at: lockURL)) != nil
    }

    /// The taps and touch counts of every recording.
    public func deleteEvents() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.eventsPrefix) || name.hasPrefix(Self.countsPrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The taps and touch counts of `sessionID` only.
    public func deleteEvents(of sessionID: String) {
        for url in [eventsURL(sessionID), countsURL(sessionID)] { try? FileManager.default.removeItem(at: url) }
    }

    /// The names of the files of a recording that runs at `now`, or that its page can still extend, and is not `own`. Throws when
    /// nobody knows: the lock is there and cannot be read.
    private func filesOfAnotherRecording(than own: String?, now: TimeInterval) throws -> Set<String> {
        switch readLockFile() {
        case let .lock(lock) where lock.sessionID != own && Self.mayBeExtended(lock, now: now):
            return Set([lockURL, eventsURL(lock.sessionID), countsURL(lock.sessionID)].map(\.lastPathComponent))
        case .lock, .missing, .broken: return []
        case .unreadable: throw CocoaError(.fileReadNoPermission)
        }
    }

    /// Deletes the whole folder: lock, taps, and what an interrupted write left behind (Spec 055 Behavior 12). Another
    /// recording than `own` that runs at `now` or can go on keeps its files. Throws when something else is still there, and
    /// deletes nothing when the lock cannot be read.
    public func deleteAllFiles(own: String?, now: TimeInterval) throws {
        let kept = try filesOfAnotherRecording(than: own, now: now)
        guard !kept.isEmpty else { return try FileManager.default.removeItemIfPresent(at: directory) }
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where !kept.contains(name) {
            try FileManager.default.removeItemIfPresent(at: directory.appendingPathComponent(name))
        }
    }

    /// Whether `deleteAllFiles` has something to delete. A folder that is there and cannot be read counts as one with files.
    public func hasFiles(own: String?, now: TimeInterval) -> Bool {
        do {
            return try !Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
                .isSubset(of: filesOfAnotherRecording(than: own, now: now))
        } catch CocoaError.fileReadNoSuchFile { return false } catch { return true }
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

    /// The sums of `sessionID` by `TouchProfilingTouchCode`, 0 for what did not happen; nil without the file. Unknown codes,
    /// torn lines and impossible numbers are skipped.
    public func readTouchCounts(sessionID: String) -> [String: Int]? {
        guard let data = try? Data(contentsOf: countsURL(sessionID)) else { return nil }
        var sums = Dictionary(uniqueKeysWithValues: TouchProfilingTouchCode.allCases.map { ($0.rawValue, 0) })
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let counts = try? JSONDecoder().decode([String: Int].self, from: Data(line)) else { continue }
            for (code, count) in counts where (1 ... 10_000).contains(count) { sums[code]? += count }
        }
        return sums
    }

    // MARK: Shared

    public func readLock() -> TouchProfilingRecordingLock? {
        onReadLock?()
        guard case let .lock(lock) = readLockFile() else { return nil }
        return lock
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
    /// `onNotRecorded`: the tap was not written.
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
        calibrationMode: TouchProfilingCalibrationMode,
        onNotRecorded: @escaping @MainActor () -> Void = {}
    ) {
        guard let before = field() else { return onNotRecorded() }
        let time = clock()
        guard self.recording(in: before, now: time) == recording else { return onNotRecorded() }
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
            MainActor.assumeIsolated {
                if !confirm(tap, tappedIn: before, now: field(), at: clock()) { onNotRecorded() }
            }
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

    private func append(_ tap: TouchProfilingKeyboardTap) -> Bool { append(tap, to: eventsURL(tap.sessionID)) }

    /// One line of numbers by `TouchProfilingTouchCode`: no key, no position, no time.
    @discardableResult
    func appendTouchCounts(_ counts: [String: Int], sessionID: String) -> Bool { append(counts, to: countsURL(sessionID)) }

    /// Never creates the file or the folder: when the app has deleted them, a late line must not bring them back.
    private func append(_ value: some Encodable, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var line = try? encoder.encode(value) else { return false }
        line.append(UInt8(ascii: "\n"))
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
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

/// The keyboard's touch counts of a recording, written together a moment later (Spec 055 Behavior 17). What is not written
/// when the app reads the file is lost.
@MainActor
public final class TouchProfilingTouchCounter {
    private struct Count { let code: String, recording: String, due: DispatchTime }
    private var pending: [Count] = []

    public init() {}

    /// `mayWrite` is asked right before the write, at least `fieldConfirmDelay` after every count in it: the keyboard learns a
    /// moment late that the field became a password field. A no drops all that waits.
    public func count(_ code: TouchProfilingTouchCode, recording: String, in bridge: TouchProfilingAppGroupBridge,
                      mayWrite: @escaping @MainActor () -> Bool) {
        let due = DispatchTime.now() + TouchProfilingAppGroupBridge.fieldConfirmDelay
        if pending.isEmpty { writeLater(at: due, in: bridge, mayWrite: mayWrite) }
        pending.append(Count(code: code.rawValue, recording: recording, due: due))
    }

    /// The field became a password field.
    public func forget() { pending = [] }

    private func writeLater(at due: DispatchTime, in bridge: TouchProfilingAppGroupBridge, mayWrite: @escaping @MainActor () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: due) {
            MainActor.assumeIsolated { self.write(in: bridge, mayWrite: mayWrite) }
        }
    }

    private func write(in bridge: TouchProfilingAppGroupBridge, mayWrite: @escaping @MainActor () -> Bool) {
        guard !pending.isEmpty else { return }
        guard mayWrite() else { return forget() }
        let now = DispatchTime.now()
        var sums: [String: [String: Int]] = [:]
        for count in pending where count.due <= now { sums[count.recording, default: [:]][count.code, default: 0] += 1 }
        pending.removeAll { $0.due <= now }
        for (recording, counts) in sums { bridge.appendTouchCounts(counts, sessionID: recording) }
        if let next = pending.first { writeLater(at: next.due, in: bridge, mayWrite: mayWrite) }
    }
}
