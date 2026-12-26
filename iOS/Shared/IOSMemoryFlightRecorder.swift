import Darwin
import Foundation

// Spec 053: Developer Mode offline memory flight recorder for the Taipo keyboard extension.
//
// Privacy red line: every stored field is a number or an enum code. The recording API takes no
// `String`, so typed text, keys, bundle IDs and host-app identities cannot reach the file. No
// network. When Developer Mode is off the recorder never reads `task_info` and never touches disk.

/// Milestone events the keyboard records (Spec 053 Behavior 3). Stored as the integer raw value.
public enum IOSMemoryEvent: Int, CaseIterable, Sendable {
    case vcInit = 1
    case vcDeinit = 2
    case appear = 3
    case disappear = 4
    case modelLoad = 5
    case modelUnload = 6
    case segmentEditOpen = 7
    case memoryWarning = 8
    case decodeDone = 9
    /// The keyboard is on screen (`viewDidAppear`). `appear` without it, then a new pid: it died while showing.
    case shown = 10
    /// Spec 053 MF21: the keyboard went away, with or without a draft.
    case draftClosed = 11
    /// Spec 053 MF21: the keyboard is back and a draft was waiting.
    case draftChecked = 12

    /// Short fixed English tag for the report (never user text).
    public var tag: String {
        switch self {
        case .vcInit: "vcInit"
        case .vcDeinit: "vcDeinit"
        case .appear: "appear"
        case .disappear: "disappear"
        case .modelLoad: "modelLoad"
        case .modelUnload: "modelUnload"
        case .segmentEditOpen: "segEdit"
        case .memoryWarning: "memWarn"
        case .decodeDone: "decode"
        case .shown: "shown"
        case .draftClosed: "draftEnd"
        case .draftChecked: "draftBack"
        }
    }
}

/// One `task_vm_info` sample in decimal MB (10^6 bytes, matching the keyboard pill).
/// Public Mach API only: `task_info(mach_task_self_, TASK_VM_INFO, ...)`.
public struct IOSMemorySnapshot: Equatable, Sendable {
    public var physFootprintMB: Double
    public var peakMB: Double
    public var internalMB: Double
    public var externalMB: Double
    public var compressedMB: Double
    public var reusableMB: Double
    public var residentMB: Double

    public init(physFootprintMB: Double, peakMB: Double, internalMB: Double, externalMB: Double,
                compressedMB: Double, reusableMB: Double, residentMB: Double) {
        self.physFootprintMB = physFootprintMB
        self.peakMB = peakMB
        self.internalMB = internalMB
        self.externalMB = externalMB
        self.compressedMB = compressedMB
        self.reusableMB = reusableMB
        self.residentMB = residentMB
    }

    /// `nil` when `task_info` fails.
    public static func current() -> IOSMemorySnapshot? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        func mb<T: BinaryInteger>(_ bytes: T) -> Double { Double(bytes) / 1_000_000 }
        return IOSMemorySnapshot(
            physFootprintMB: mb(info.phys_footprint),
            peakMB: mb(info.ledger_phys_footprint_peak),
            internalMB: mb(info.internal),
            externalMB: mb(info.external),
            compressedMB: mb(info.compressed),
            reusableMB: mb(info.reusable),
            residentMB: mb(info.resident_size)
        )
    }
}

public enum IOSKeyboardClosePath: Int, Sendable {
    case afterDisappear = 1
    case evicted
    case unexpectedNoDisappear

    var tag: String {
        switch self {
        case .afterDisappear: "afterDisappear"
        case .evicted: "evicted"
        case .unexpectedNoDisappear: "unexpectedNoDisappear"
        }
    }
}

public struct IOSKeyboardLifecycle: Equatable, Sendable {
    public var vcID: Int
    public var mountID: Int
    public var hadModel: Bool
    public var inPool: Bool
    public var closePath: IOSKeyboardClosePath

    public init(vcID: Int = 0, mountID: Int = 0, hadModel: Bool = false, inPool: Bool = false,
                closePath: IOSKeyboardClosePath = .unexpectedNoDisappear) {
        self.vcID = vcID
        self.mountID = mountID
        self.hadModel = hadModel
        self.inPool = inPool
        self.closePath = closePath
    }
}

/// Spec 053 MF21: what became of the text that was not confirmed. Codes only: never the text, its length or an identifier.
public enum IOSDraftOutcome: Int, CaseIterable, Sendable {
    // The keyboard goes away. A write may still have reached no field: nothing tells (Spec 065 Evidence).
    case noDraft = 1, kept, keptAndWritten, written, lost
    // The keyboard is back. A field without an identifier is an unknown field: no row. `restoreCalled`: every check passed and
    // the proxy was called with the draft; also here nothing tells whether it reached the field.
    case restoreCalled = 10, otherField, cleared, tooLate, otherText, selection, unsure, newDraft

    var tag: String { "\(self)" }
}

public struct IOSDraftRecord: Equatable, Sendable {
    public var hasDraft: Bool
    public var outcome: IOSDraftOutcome
    /// Whole seconds, nil when not known.
    public var secondsSinceInput: Int?
    public var secondsSinceClose: Int?

    public init(hasDraft: Bool, outcome: IOSDraftOutcome, secondsSinceInput: Int? = nil, secondsSinceClose: Int? = nil) {
        self.hasDraft = hasDraft
        self.outcome = outcome
        self.secondsSinceInput = secondsSinceInput
        self.secondsSinceClose = secondsSinceClose
    }

    static let fieldCount = 4
    var encoded: [Int] { [hasDraft ? 1 : 0, outcome.rawValue, secondsSinceInput.map { max(0, $0) } ?? -1, secondsSinceClose.map { max(0, $0) } ?? -1] }
    init?(encoded v: ArraySlice<Int>) {
        let v = Array(v)
        guard v.count == Self.fieldCount, let outcome = IOSDraftOutcome(rawValue: v[1]) else { return nil }
        self.init(hasDraft: v[0] != 0, outcome: outcome, secondsSinceInput: v[2] < 0 ? nil : v[2], secondsSinceClose: v[3] < 0 ? nil : v[3])
    }
}

/// One stored row. On disk it is a positional JSON array of integers (MB values in tenths),
/// about 70 bytes, so 200 rows stay under 24 KB.
public struct IOSMemoryFlightEntry: Equatable, Sendable {
    public var time: Int
    public var pid: Int
    public var event: IOSMemoryEvent
    public var snapshot: IOSMemorySnapshot
    public var liveVC: Int
    public var totalVCInits: Int
    public var liveModels: Int
    public var totalDecodes: Int
    public var modelLoaded: Bool
    public var beamSize: Int

    public var lifecycle: IOSKeyboardLifecycle?
    /// Only with a `lifecycle`.
    public var draft: IOSDraftRecord?
    static let fieldCount = 16
    static let lifecycleFieldCount = fieldCount + 5
    static let draftFieldCount = lifecycleFieldCount + IOSDraftRecord.fieldCount
    /// The lengths a row may have; a row of another length is not read.
    static let rowLengths: Set<Int> = [fieldCount, lifecycleFieldCount, draftFieldCount]

    var encoded: [Int] {
        func t(_ v: Double) -> Int {
            guard v.isFinite, v > 0 else { return 0 }
            let scaled = (v * 10).rounded()
            if !scaled.isFinite || scaled >= Double(Int.max) { return Int.max }
            return Int(scaled)
        }
        let fields = [time, pid, event.rawValue,
                t(snapshot.physFootprintMB), t(snapshot.peakMB), t(snapshot.internalMB),
                t(snapshot.externalMB), t(snapshot.compressedMB), t(snapshot.reusableMB),
                t(snapshot.residentMB),
                liveVC, totalVCInits, liveModels, totalDecodes, modelLoaded ? 1 : 0, beamSize]
        guard let lifecycle else { return fields }
        return fields + [lifecycle.vcID, lifecycle.mountID, lifecycle.hadModel ? 1 : 0,
                         lifecycle.inPool ? 1 : 0, lifecycle.closePath.rawValue] + (draft?.encoded ?? [])
    }

    init(time: Int, pid: Int, event: IOSMemoryEvent, snapshot: IOSMemorySnapshot, liveVC: Int,
         totalVCInits: Int, liveModels: Int, totalDecodes: Int, modelLoaded: Bool, beamSize: Int, lifecycle: IOSKeyboardLifecycle? = nil,
         draft: IOSDraftRecord? = nil) {
        self.lifecycle = lifecycle
        self.draft = draft
        self.time = time
        self.pid = pid
        self.event = event
        self.snapshot = snapshot
        self.liveVC = liveVC
        self.totalVCInits = totalVCInits
        self.liveModels = liveModels
        self.totalDecodes = totalDecodes
        self.modelLoaded = modelLoaded
        self.beamSize = beamSize
    }

    init?(encoded v: [Int]) {
        guard Self.rowLengths.contains(v.count),
              let event = IOSMemoryEvent(rawValue: v[2]) else { return nil }
        let lifecycle: IOSKeyboardLifecycle?
        if v.count >= Self.lifecycleFieldCount, let path = IOSKeyboardClosePath(rawValue: v[20]) {
            lifecycle = IOSKeyboardLifecycle(vcID: v[16], mountID: v[17], hadModel: v[18] != 0,
                                             inPool: v[19] != 0, closePath: path)
        } else {
            lifecycle = nil
        }
        func mb(_ x: Int) -> Double { Double(x) / 10 }
        self.init(time: v[0], pid: v[1], event: event,
                  snapshot: IOSMemorySnapshot(physFootprintMB: mb(v[3]), peakMB: mb(v[4]),
                                              internalMB: mb(v[5]), externalMB: mb(v[6]),
                                              compressedMB: mb(v[7]), reusableMB: mb(v[8]),
                                              residentMB: mb(v[9])),
                  liveVC: v[10], totalVCInits: v[11], liveModels: v[12], totalDecodes: v[13],
                  modelLoaded: v[14] != 0, beamSize: v[15], lifecycle: lifecycle,
                  draft: lifecycle == nil ? nil : IOSDraftRecord(encoded: v.dropFirst(Self.lifecycleFieldCount)))
    }
}

/// Spec 053: rolling (last 200 rows) memory flight recorder in the App Group container.
///
/// - Liveness counters are always-on in-memory integers, so toggling Developer Mode mid-process
///   never drives `liveVC` negative. Only `task_info` reads and disk writes are gated.
/// - Each record is a synchronous read-modify-write with an atomic replace, so a row written
///   before a Jetsam `SIGKILL` survives, rows from earlier PIDs are kept, and 清除紀錄 from the
///   host app is not undone by an in-memory copy.
/// - Only an `activate(state:)`d recorder records (the keyboard extension); the host app only reads.
public final class IOSMemoryFlightRecorder: @unchecked Sendable {
    public static let capacity = 200
    public static let fileName = "dev_memory_flight_recorder.jsonl"
    /// Bounded read limits to protect the 52 MB keyboard extension memory ceiling against corrupt/oversized files.
    public static let maxMemoryLogBytes = 128 * 1024
    public static let maxInputSnapshotBytes = 128 * 1024
    private static let maxClearGenBytes = 64
    /// Auto-freeze anonymous counts when sentence-start backspace is ignored this many times in one mount.
    public static let backspaceAtStartFreezeThreshold = 3
    /// Spec 053 Behavior 3: decodes are recorded every 5th, on a >= 4 MB jump, or on a new peak.
    public static let decodeStride = 5
    public static let decodeJumpMB = 4.0

    public static var defaultFileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)?
            .appendingPathComponent(fileName)
    }

    /// The keyboard extension's recorder. Inactive until `activate(state:)`.
    public static var shared: IOSMemoryFlightRecorder { sharedForTesting ?? keyboard }
    private static let keyboard = IOSMemoryFlightRecorder(
        fileURL: defaultFileURL,
        isEnabled: { IOSKey2TextSettings().developerModeEnabled }
    )
    /// Unit-test seam: a recorder in a temporary folder for the whole keyboard. Without a signature there is no App Group folder.
    static var sharedForTesting: IOSMemoryFlightRecorder?

    private let fileURL: URL?
    private let isEnabled: () -> Bool
    private let sampler: () -> IOSMemorySnapshot?
    private let pid: Int
    private let now: () -> Int
    private let uptime: () -> TimeInterval
    /// Serializes disk commits, clear(), and eligibility revocation. Always acquired OUTSIDE `lock`.
    private let commitLock = NSLock()
    private let lock = NSLock()

    private let inputQueue = DispatchQueue(label: "taipo.input-pipeline-diagnostics", qos: .utility)
    private var inputMountSequence = 0
    private var inputSnapshot = IOSInputPipelineSnapshot()
    private var inputEnabled = false
    private var inputDirty = false
    private var inputEpoch = 0
    private var inputWritePending = false
    private var inputFlushScheduled = false
    /// What changed since the last look at the files that found no clear, and `inputSnapshot` as it was then. When a look finds a
    /// clear by another process, only what came after it stays. In memory only, and gone with the next look.
    private var sinceCheck: [Change] = []
    private var atCheck = IOSInputPipelineSnapshot()
    private struct Change { let time: UInt64, update: (inout IOSInputPipelineSnapshot) -> Bool }
    private static let maxSinceCheck = 1_000
    private var checkQueued = false
    private var inputMountStart: TimeInterval = 0
    private var knownClearGeneration: UInt64 = 0
    private var processSeq: Int?

    private var inputURL: URL? { fileURL?.appendingPathExtension("input.json") }
    private var appVoiceURL: URL? { fileURL?.appendingPathExtension("voice_app.json") }
    private var clearGenURL: URL? { fileURL?.appendingPathExtension("clear_gen") }
    private var procSeqURL: URL? { fileURL?.appendingPathExtension("proc_seq") }
    private var lockURL: URL? { fileURL?.appendingPathExtension("lock") }

    private var active = false
    /// Spec 058 SB27: while the keyboard serves a Secure Input field nothing is written (not even timings).
    /// Starts `true`: a cold keyboard is silent until the controller in front confirms a normal field.
    private var secureInputActive = true
    /// Single diagnostic focus gate: starts `false` (unknown = ineligible until confirmed).
    private var focusConfirmed = false
    private var state: () -> (modelLoaded: Bool, beamSize: Int) = { (false, 1) }
    private var liveVC = 0
    private var totalVCInits = 0
    private var liveModels = 0
    private var totalDecodes = 0
    private var lastRecordedPhysMB = 0.0
    private var maxRecordedPhysMB = 0.0
    /// Disk writes this process performed to the memory log (tests).
    public private(set) var writeCount = 0
    /// Disk writes this process performed to `input.json` (tests).
    public private(set) var inputWriteCount = 0
    /// Unit-test seam invoked on `inputQueue` right before entering `commitLock` to exercise revocation/clear races.
    var beforeInputDiskWriteForTesting: (() -> Void)?
    /// Unit-test seam: every row that passes the eligibility check. An unsigned simulator build has no App Group folder,
    /// so `shared` writes no file there.
    var eligibleRowObserverForTesting: ((IOSMemoryEvent) -> Void)?

    public init(fileURL: URL?,
                isEnabled: @escaping () -> Bool,
                sampler: @escaping () -> IOSMemorySnapshot? = IOSMemorySnapshot.current,
                pid: Int = Int(getpid()),
                now: @escaping () -> Int = { Int(Date().timeIntervalSince1970) },
                uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.fileURL = fileURL
        self.isEnabled = isEnabled
        self.sampler = sampler
        self.pid = pid
        self.now = now
        self.uptime = uptime
    }

    /// Turns recording on for this process; `state` reports Key2Text load state and beam size.
    public func activate(state: @escaping () -> (modelLoaded: Bool, beamSize: Int)) {
        lock.withLock {
            active = true
            self.state = state
        }
    }

    public var counters: (liveVC: Int, totalVCInits: Int, liveModels: Int, totalDecodes: Int) {
        lock.withLock { (liveVC, totalVCInits, liveModels, totalDecodes) }
    }

    // MARK: Keyboard hooks (numbers and enum codes only)

    /// `record: false` only counts; the keyboard records `.vcInit` after its first Secure Input check.
    @discardableResult
    public func viewControllerDidInit(record recordRow: Bool = true) -> Int {
        let id = lock.withLock {
            liveVC += 1
            totalVCInits += 1
            return totalVCInits
        }
        if recordRow { record(.vcInit, lifecycle: IOSKeyboardLifecycle(vcID: id)) }
        return id
    }

    /// `isInWindow`: the container was still in a window (nil: freed off the main thread, not known).
    public func viewControllerDidDeinit(lifecycle: IOSKeyboardLifecycle? = nil, recordRow: Bool = true,
                                        isInWindow: Bool? = nil) {
        lock.withLock { liveVC -= 1 }
        guard recordRow else { return }
        if let lifecycle {
            if lifecycle.closePath == .unexpectedNoDisappear, lifecycle.hadModel {
                recordUnexpectedNoDisappear(lifecycle: lifecycle, isInWindow: isInWindow)
            }
            inputUnmounted(mountID: lifecycle.mountID, controllerAlive: false, isInWindow: isInWindow)
        }
        record(.vcDeinit, lifecycle: lifecycle)
    }

    /// Reserves an ID before the appear row, even if attaching the keyboard never returns.
    public func nextMountID() -> Int? {
        guard isEnabled() else { return nil }
        return lock.withLock {
            guard active, !secureInputActive, focusConfirmed else { return nil }
            inputMountSequence += 1
            return inputMountSequence
        }
    }

    public func modelDidInit() { lock.withLock { liveModels += 1 } }

    public func modelDidDeinit() { lock.withLock { liveModels -= 1 } }

    /// Counts every Key2Text decode; records only every 5th, a >= 4 MB jump, or a new peak.
    public func decodeDidFinish() {
        let decodes: Int = lock.withLock {
            totalDecodes += 1
            return totalDecodes
        }
        guard isRecording else { return }
        guard let snapshot = sampler() else { return }
        let due: Bool = lock.withLock {
            decodes % Self.decodeStride == 0
                || abs(snapshot.physFootprintMB - lastRecordedPhysMB) >= Self.decodeJumpMB
                || snapshot.physFootprintMB >= maxRecordedPhysMB + 1
        }
        guard due else { return }
        write(.decodeDone, snapshot: snapshot)
    }

    /// Records a milestone now (synchronously) when active and Developer Mode is on.
    public func record(_ event: IOSMemoryEvent, lifecycle: IOSKeyboardLifecycle? = nil, draft: IOSDraftRecord? = nil) {
        switch event {
        case .shown, .disappear, .vcDeinit: flushInputPipeline()
        default: break
        }
        if let observer = eligibleRowObserverForTesting, isDiagnosticEligibleForTesting { observer(event) }
        guard isRecording, let snapshot = sampler() else { return }
        write(event, snapshot: snapshot, lifecycle: lifecycle, draft: draft)
    }

    private var isRecording: Bool {
        lock.withLock { active && !secureInputActive && focusConfirmed } && fileURL != nil && isEnabled()
    }

    /// Single diagnostic eligibility gate (1.1 (29) R2): requires an explicitly ordinary field AND
    /// confirmed settled focus AND live Developer Mode enabled. Revoking increments `inputEpoch` and
    /// serializes with `commitLock` so queued and in-flight disk writes are invalidated.
    public func setDiagnosticEligibility(isSecure: Bool, focusConfirmed: Bool) {
        let effectiveFocus = !isSecure && focusConfirmed
        let shouldSerialize = lock.withLock { () -> Bool in
            let wasEligible = !secureInputActive && self.focusConfirmed
            let nowEligible = !isSecure && effectiveFocus
            let enteringSecure = !secureInputActive && isSecure
            secureInputActive = isSecure
            self.focusConfirmed = effectiveFocus
            if !nowEligible {
                inputEpoch &+= 1
            }
            return enteringSecure || (wasEligible && !nowEligible)
        }
        if shouldSerialize {
            commitLock.withLock {}
        }
    }

    /// Spec 058 SB27: `true` suppresses every write until set back to `false`. It serializes with the
    /// write lock, so once it returns with `true`, no write that sampled before the call can still reach the file.
    public func setSecureInputActive(_ secure: Bool) {
        setDiagnosticEligibility(isSecure: secure, focusConfirmed: !secure)
    }

    /// Spec 058 SB27: the current silence flag (tests).
    public var isSecureInputActiveForTesting: Bool { lock.withLock { secureInputActive } }

    /// Current combined diagnostic eligibility (tests).
    public var isDiagnosticEligibleForTesting: Bool {
        lock.withLock { active && !secureInputActive && focusConfirmed } && isEnabled()
    }

    private func write(_ event: IOSMemoryEvent, snapshot: IOSMemorySnapshot, lifecycle: IOSKeyboardLifecycle? = nil,
                       draft: IOSDraftRecord? = nil) {
        guard let fileURL else { return }
        let (loaded, beam) = lock.withLock { state }()
        commitLock.withLock {
            _ = withCrossProcessLock(createLockFile: true) {
                // Spec 058 SB27 + R2: re-checked under commitLock + lock right before writing. A field that turns secure
                // after this waits for `commitLock`, so the write is over when `setDiagnosticEligibility` returns.
                // `lock` is not held during the write: every count of a key takes it.
                let entry: IOSMemoryFlightEntry? = lock.withLock {
                    guard active, !secureInputActive, focusConfirmed, isEnabled() else { return nil }
                    return IOSMemoryFlightEntry(
                        time: now(), pid: pid, event: event, snapshot: snapshot,
                        liveVC: liveVC, totalVCInits: totalVCInits, liveModels: liveModels,
                        totalDecodes: totalDecodes, modelLoaded: loaded, beamSize: beam, lifecycle: lifecycle, draft: draft)
                }
                guard let entry else { return }
                var rows = Self.readEncodedRows(fileURL)
                rows.append(entry.encoded)
                if rows.count > Self.capacity { rows.removeFirst(rows.count - Self.capacity) }
                let text = rows.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }
                    .joined(separator: "\n") + "\n"
                guard (try? Data(text.utf8).write(to: fileURL, options: .atomic)) != nil else { return }
                lock.withLock {
                    writeCount += 1
                    lastRecordedPhysMB = snapshot.physFootprintMB
                    maxRecordedPhysMB = max(maxRecordedPhysMB, snapshot.physFootprintMB)
                }
            }
        }
    }

    // MARK: Bounded I/O & Cross-Process Clear Coordination

    private enum BoundedFileRead {
        case data(Data)
        case missing
        case oversized
        case failed
    }

    private enum SnapshotReadResult {
        case decoded(IOSInputPipelineSnapshot)
        case missing
        case corruptOrOversized
        case transientFailure
    }

    private static func readBounded(_ url: URL, maxBytes: Int) -> BoundedFileRead {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if data.count > maxBytes { return .oversized }
            return .data(data)
        } catch let error as NSError {
            if (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)) {
                return .missing
            }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) {
                return .missing
            }
            return .failed
        }
    }

    private static func decodeInputSnapshot(from url: URL) -> SnapshotReadResult {
        switch readBounded(url, maxBytes: maxInputSnapshotBytes) {
        case .missing:
            return .missing
        case .failed:
            return .transientFailure
        case .oversized:
            return .corruptOrOversized
        case let .data(data):
            guard let decoded = try? JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: data) else {
                return .corruptOrOversized
            }
            return .decoded(decoded.sanitized())
        }
    }

    /// The one clock of every process of this phone: it is never set, unlike the time of day.
    private static func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// How often the files were cleared, and when last by `clock`. An older version wrote no time.
    private struct Clear {
        var generation: UInt64 = 0, time: UInt64?
        var data: Data { Data(([generation] + [time].compactMap { $0 }).map { "\($0)" }.joined(separator: " ").appending("\n").utf8) }
    }
    private enum ClearGenRead { case value(Clear), missing, failed }

    private func withCrossProcessLock<T>(createLockFile: Bool, _ body: () -> T) -> T? {
        guard let lockURL else { return body() }
        let parentExists = FileManager.default.fileExists(atPath: lockURL.deletingLastPathComponent().path)
        guard parentExists else { return createLockFile ? nil : body() }
        let fd = open(lockURL.path, createLockFile ? (O_CREAT | O_RDWR) : O_RDWR, 0o600)
        if fd < 0 {
            if !createLockFile && errno == ENOENT { return body() }
            return nil
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            return nil
        }
        return body()
    }

    private func readClearGenerationUnlocked() -> ClearGenRead {
        guard let clearGenURL else { return .missing }
        switch Self.readBounded(clearGenURL, maxBytes: Self.maxClearGenBytes) {
        case .missing: return .missing
        case .oversized, .failed: return .failed
        case let .data(data):
            guard let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return .failed }
            let numbers = text.split(separator: " ").map { UInt64($0) }
            guard (1 ... 2).contains(numbers.count), let generation = numbers[0] else { return .failed }
            return .value(Clear(generation: generation, time: numbers.count == 2 ? numbers[1] : nil))
        }
    }

    /// Spec 065 Behavior 14: grows with every `clear()` of any process. Nil when it cannot be read.
    var clearCount: UInt64? {
        switch readClearGenerationUnlocked() {
        case let .value(clear): clear.generation
        case .missing: 0
        case .failed: nil
        }
    }

    private func readProcSequenceUnlocked() -> Int? {
        guard let procSeqURL else { return nil }
        guard case let .data(data) = Self.readBounded(procSeqURL, maxBytes: Self.maxClearGenBytes),
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let seq = Int(text),
              seq >= 1, seq <= IOSInputPipelineSnapshot.maxProcSeq else { return nil }
        return seq
    }

    /// True while this recorder holds an active mounted snapshot (becomes `false` after a cross-process clear).
    public var hasActiveMount: Bool {
        lock.withLock { inputSnapshot.mountID != nil && inputSnapshot.mountState == .mounted }
    }

    // MARK: Anonymous input pipeline

    private func currentUptimeSec() -> Int {
        let u = uptime()
        guard u.isFinite, u > 0 else { return 0 }
        let floored = u.rounded(.down)
        if !floored.isFinite || floored >= Double(Int.max) { return Int.max }
        return Int(floored)
    }

    private var currentProcessSeq: Int? { lock.withLock { processSeq } }

    private func currentMountSecond() -> Int {
        let delta = uptime() - lock.withLock { inputMountStart }
        guard delta.isFinite, delta > 0 else { return 0 }
        let floored = delta.rounded(.down)
        if !floored.isFinite || floored >= Double(Int.max) { return Int.max }
        return Int(floored)
    }

    public func configureInputPipeline(enabled: Bool) {
        if !enabled {
            let disabledNow = lock.withLock { () -> Bool in
                guard active, !secureInputActive, inputEnabled != false else { return false }
                inputEnabled = false
                forgetInput()
                return true
            }
            if disabledNow { commitLock.withLock {} }
            return
        }
        guard isEnabled() else { return }
        let eligible = lock.withLock { () -> Bool in
            guard active, !secureInputActive, focusConfirmed else { return false }
            inputEnabled = true
            return true
        }
        guard eligible else { return }
        syncClearAndDiskState()
    }

    /// `configureInputPipeline(enabled: true)` for the main thread of the keyboard: with a mount registered, the files are
    /// read on `inputQueue`, so nothing waits for them or for another process that holds the lock. Without one they are
    /// read first, as a clear must not wipe the mount that is registered next. `onKey` false: a clear by another process
    /// is looked for at once, with one small read and no lock, so that the caller can register its mount again.
    /// A look that finds a clear keeps the mount and what was counted after the clear, whenever the look was queued.
    public func refreshInputPipeline(onKey: Bool) {
        guard isEnabled() else { return }
        let known: UInt64? = lock.withLock {
            guard active, inputEnabled, !secureInputActive, focusConfirmed, processSeq != nil,
                  inputSnapshot.mountID != nil, inputSnapshot.mountState == .mounted else { return nil }
            return knownClearGeneration
        }
        guard let known else { return configureInputPipeline(enabled: true) }
        if !onKey, case let .value(clear) = readClearGenerationUnlocked(), clear.generation != known { return configureInputPipeline(enabled: true) }
        let isDue = lock.withLock { () -> Bool in
            defer { checkQueued = true }
            return !checkQueued
        }
        guard isDue else { return }
        inputQueue.async {
            self.lock.withLock { self.checkQueued = false }
            self.syncClearAndDiskState()
        }
    }

    /// Under `lock`: what changed until `time` is part of `atCheck`, and goes with the next clear.
    private func settle(until time: UInt64) {
        let count = sinceCheck.prefix { $0.time <= time }.count
        for change in sinceCheck.prefix(count) { _ = change.update(&atCheck) }
        sinceCheck.removeFirst(count)
    }

    /// Under `lock`: another process made `clear`. What came before it goes, and what came after it stays. The mount stays too, so
    /// that no key has to register it again. Without a time of the clear all of it goes. A time after now is from before the phone
    /// started again: all of it came later.
    private func startOver(after clear: Clear) {
        let now = Self.clock(), time = clear.time.map { $0 > now ? 0 : $0 } ?? now
        settle(until: time)
        atCheck.procSeq = processSeq
        let ago = Int((now - time) / 1_000_000_000)
        atCheck = atCheck.startedOver(wallClockSec: self.now() - ago, uptimeSec: max(0, currentUptimeSec() - ago))
        inputSnapshot = atCheck
        for change in sinceCheck { _ = change.update(&inputSnapshot) }
        inputDirty = !sinceCheck.isEmpty
        knownClearGeneration = clear.generation
        inputEpoch &+= 1
    }

    /// Under `lock`: every change of the numbers goes through here.
    private func change(_ update: @escaping (inout IOSInputPipelineSnapshot) -> Bool) -> Bool {
        if sinceCheck.count >= Self.maxSinceCheck { settle(until: sinceCheck[Self.maxSinceCheck / 2].time) }
        sinceCheck.append(Change(time: Self.clock(), update: update))
        inputDirty = true
        return update(&inputSnapshot)
    }

    /// Synchronizes `.clear_gen`, persisted anonymous `processSeq`, and existing frozen/timeline state from disk
    /// before starting or resuming a mount so a clear never wipes a new mount and concurrent processes never share a seq.
    private func syncClearAndDiskState() {
        guard let inputURL, isEnabled() else { return }
        commitLock.withLock {
            let _: Void? = withCrossProcessLock(createLockFile: true) {
                let lookedAt = Self.clock(), clear: Clear
                switch readClearGenerationUnlocked() {
                case let .value(found): clear = found
                case .missing: clear = Clear()
                case .failed: return
                }
                let readResult = Self.decodeInputSnapshot(from: inputURL)
                let wallNow = now()
                let upSec = currentUptimeSec()
                // `sanitized()` already dropped out-of-range numbers.
                var diskSeqs: [Int] = []
                if case let .decoded(disk) = readResult {
                    diskSeqs = ([disk.procSeq] + (disk.crossMountTimeline ?? []).map(\.procSeq)).compactMap { $0 }
                }
                let needsSeq = lock.withLock {
                    active && inputEnabled && !secureInputActive && focusConfirmed && isEnabled() && processSeq == nil
                }
                var allocatedSeq: Int?
                if needsSeq {
                    let base = max(readProcSequenceUnlocked() ?? 0, diskSeqs.max() ?? 0)
                    let next = (base >= IOSInputPipelineSnapshot.maxProcSeq) ? 1 : (base + 1)
                    // A number that was not kept could be handed out twice: then there is none, and the next call tries again.
                    if let procSeqURL, (try? Data("\(next)\n".utf8).write(to: procSeqURL, options: .atomic)) != nil {
                        allocatedSeq = next
                    }
                }
                lock.withLock {
                    guard active, inputEnabled, !secureInputActive, focusConfirmed else { return }
                    if let allocatedSeq, processSeq == nil {
                        processSeq = allocatedSeq
                    }
                    if clear.generation != knownClearGeneration { startOver(after: clear) }
                    settle(until: lookedAt)
                    if case let .decoded(disk) = readResult {
                        Self.mergeDiskSnapshot(disk, into: &inputSnapshot, wallNow: wallNow, upSec: upSec)
                    } else {
                        let pruned = IOSInputPipelineSnapshot.pruneTimeline(
                            inputSnapshot.crossMountTimeline ?? [],
                            referenceWallClockSec: wallNow,
                            referenceUptimeSec: upSec
                        )
                        inputSnapshot.crossMountTimeline = pruned.isEmpty ? nil : pruned
                    }
                    inputSnapshot.procSeq = processSeq
                }
            }
        }
    }

    private static func mergeFrozen(_ local: IOSFrozenBlackbox?, _ disk: IOSFrozenBlackbox?) -> IOSFrozenBlackbox? {
        switch (local, disk) {
        case (nil, let d): return d
        case (let l, nil): return l
        case let (l?, d?):
            if l.triggeredAtSec != d.triggeredAtSec { return l.triggeredAtSec >= d.triggeredAtSec ? l : d }
            return (l.uptimeSec ?? 0) >= (d.uptimeSec ?? 0) ? l : d
        }
    }

    /// Spec 053 MF22: an interruption of the app is ordinary; it never takes the place of a keyboard that was lost.
    private static func mergeLoss(_ local: IOSFrozenBlackbox?, _ disk: IOSFrozenBlackbox?) -> IOSFrozenBlackbox? {
        guard let local, let disk, (local.reason == .hostInterrupted) != (disk.reason == .hostInterrupted) else {
            return mergeFrozen(local, disk)
        }
        return local.reason == .hostInterrupted ? disk : local
    }

    private static func mergeDiskSnapshot(_ disk: IOSInputPipelineSnapshot,
                                          into target: inout IOSInputPipelineSnapshot,
                                          wallNow: Int,
                                          upSec: Int) {
        target.frozenHardAnomaly = mergeFrozen(target.frozenHardAnomaly, disk.frozenHardAnomaly)
        target.frozenSuspectedInsert = mergeFrozen(target.frozenSuspectedInsert, disk.frozenSuspectedInsert)
        target.frozenKeyboardLoss = mergeLoss(target.frozenKeyboardLoss, disk.frozenKeyboardLoss)
        let combined = IOSInputPipelineSnapshot.mergeTimelines(
            disk.crossMountTimeline ?? [],
            target.crossMountTimeline ?? [],
            referenceWallClockSec: wallNow,
            referenceUptimeSec: upSec
        )
        target.crossMountTimeline = combined.isEmpty ? nil : combined
    }

    /// `update` may run again on another snapshot: it takes the time and everything else of the recorder from outside.
    private func updateInputPipelineReturningFlush(mountID: Int? = nil, flushNow: Bool = false, _ update: @escaping (inout IOSInputPipelineSnapshot) -> Bool) {
        guard isEnabled() else { return }
        let shouldFlushNow = lock.withLock { () -> Bool in
            guard active, inputEnabled, !secureInputActive, focusConfirmed else { return false }
            if let mountID, mountID != inputSnapshot.mountID { return false }
            let extraFlush = change(update)
            if flushNow || extraFlush { return true }
            // A background flush can persist the last completed hook even if the main thread stops.
            guard !inputFlushScheduled else { return false }
            inputFlushScheduled = true
            inputQueue.asyncAfter(deadline: .now() + 1) {
                self.lock.withLock { self.inputFlushScheduled = false }
                self.flushInputPipeline()
            }
            return false
        }
        if shouldFlushNow { flushInputPipeline() }
    }

    private func updateInputPipeline(mountID: Int? = nil, flushNow: Bool = false, _ update: @escaping (inout IOSInputPipelineSnapshot) -> Void) {
        updateInputPipelineReturningFlush(mountID: mountID, flushNow: flushNow) { snapshot in
            update(&snapshot)
            return false
        }
    }

    private static func freezeHardBlackbox(
        in snapshot: inout IOSInputPipelineSnapshot,
        reason: IOSFrozenAnomalyReason,
        wallClockSec: Int, uptimeSec: Int, vcID: Int, mountID: Int,
        validity: IOSInputMountValidity?
    ) {
        snapshot.frozenHardAnomaly = IOSFrozenBlackbox(
            reason: reason, triggeredAtSec: wallClockSec, uptimeSec: uptimeSec,
            vcID: vcID, mountID: mountID,
            mountValidity: validity ?? snapshot.mountValidity,
            events: IOSInputPipelineSnapshot.frozenWindowEvents(
                from: snapshot.crossMountTimeline ?? [],
                triggeredAtSec: wallClockSec, triggeredUptimeSec: uptimeSec
            )
        )
    }

    public func inputMounted(vcID: Int, mountID: Int, opaque: Bool, hasFullAccess: Bool,
                             bridgeReady: Bool, rustMemoryEnabled: Bool) {
        guard isEnabled() else { return }
        syncClearAndDiskState()
        let wall = now()
        let upSec = currentUptimeSec()
        let start = uptime()
        // Without a kept number this mount could not be told from one of another process: the next tick registers it.
        let kept: Int? = lock.withLock {
            guard active, inputEnabled, !secureInputActive, focusConfirmed, let processSeq else { return nil }
            inputMountStart = start
            return processSeq
        }
        guard let seq = kept else { return }
        updateInputPipeline {
            $0.procSeq = seq
            $0.mountCount += 1
            $0.mountSeq = mountID
            $0.mountID = mountID
            $0.snapshotVersion = 4
            $0.mountValidity = nil
            $0.vcID = vcID
            $0.pid = self.pid
            $0.mountState = .mounted
            $0.background = opaque ? .opaqueE : .transparentD
            $0.mountCounts = [:]
            $0.mountCaretKeyOutcomeCounts = [:]
            $0.buckets = Array(repeating: nil, count: IOSInputPipelineSnapshot.bucketCount)
            $0.mainThreadHeartbeatLastSec = nil
            $0.mainThreadMaxLagMs = 0
            $0.width = 0
            $0.height = 0
            $0.keyLayoutCount = 0
            $0.hasFullAccess = hasFullAccess
            $0.bridgeReady = bridgeReady
            $0.rustMemoryEnabled = rustMemoryEnabled
            // Cross-mount timeline and frozen blackbox slots are NEVER cleared on a new mount.
            $0.appendTimelineEvent(IOSTimelineEvent(
                wallClockSec: wall,
                uptimeSec: upSec,
                procSeq: seq,
                vcID: vcID,
                mountID: mountID,
                kind: .mounted,
                isActiveMount: true
            ))
        }
    }

    /// Spec 053 MF22: one row about the keyboard on screen or the app around it. With `reason` the last 30 s are kept in
    /// `frozenKeyboardLoss`, so the report still has them long after the 60 s of the timeline.
    public func keyboardState(_ kind: IOSTimelineEventKind, vcID: Int? = nil, mountID: Int? = nil, isVisible: Bool? = nil,
                              heldCount: Int? = nil, keep reason: IOSFrozenAnomalyReason? = nil) {
        let wall = now()
        let upSec = currentUptimeSec()
        // Read now: the change can run again later, on another queue.
        let (seq, controllers, models) = lock.withLock { (processSeq, liveVC, liveModels) }
        // iOS can stop the process right after these.
        let isLast = reason != nil || kind == .windowLeft || kind == .hostInactive || kind == .hostBackground
        updateInputPipeline(flushNow: isLast) {
            let event = IOSTimelineEvent(
                wallClockSec: wall, uptimeSec: upSec, procSeq: seq,
                vcID: vcID ?? $0.vcID ?? 0, mountID: mountID ?? $0.mountID ?? 0,
                kind: kind, isActiveMount: $0.mountState == .mounted, isVisible: isVisible,
                heldCount: heldCount, liveVC: controllers, liveModels: models
            )
            // Every host of this process sends the same notice.
            if $0.crossMountTimeline?.last != event { $0.appendTimelineEvent(event) }
            if let reason { Self.freezeLoss(in: &$0, reason: reason, event: event) }
        }
    }

    private static func freezeLoss(in snapshot: inout IOSInputPipelineSnapshot, reason: IOSFrozenAnomalyReason, event: IOSTimelineEvent) {
        let loss = IOSFrozenBlackbox(
            reason: reason, triggeredAtSec: event.wallClockSec, uptimeSec: event.uptimeSec, vcID: event.vcID, mountID: event.mountID,
            mountValidity: snapshot.mountValidity,
            events: IOSInputPipelineSnapshot.frozenWindowEvents(
                from: snapshot.crossMountTimeline ?? [],
                triggeredAtSec: event.wallClockSec, triggeredUptimeSec: event.uptimeSec ?? 0
            )
        )
        snapshot.frozenKeyboardLoss = mergeLoss(loss, snapshot.frozenKeyboardLoss)
    }

    public func inputUnmounted(mountID: Int, controllerAlive: Bool = true, isInWindow: Bool? = nil) {
        let wall = now(), seq = currentProcessSeq
        let upSec = currentUptimeSec()
        updateInputPipeline(mountID: mountID) {
            $0.mountState = .unmounted
            $0.mountValidity = IOSInputMountValidity(isActiveMount: false, controllerAlive: controllerAlive, inPool: false)
            $0.appendTimelineEvent(IOSTimelineEvent(
                wallClockSec: wall,
                uptimeSec: upSec,
                procSeq: seq,
                vcID: $0.vcID ?? 0,
                mountID: mountID,
                kind: .unmounted,
                isActiveMount: false,
                isVisible: isInWindow
            ))
        }
    }

    private func recordUnexpectedNoDisappear(lifecycle: IOSKeyboardLifecycle, isInWindow: Bool?) {
        let wall = now()
        let upSec = currentUptimeSec()
        let validity = IOSInputMountValidity(isActiveMount: false, controllerAlive: false, inPool: lifecycle.inPool), seq = currentProcessSeq
        updateInputPipeline(flushNow: true) {
            $0.snapshotVersion = 4
            let event = IOSTimelineEvent(
                wallClockSec: wall,
                uptimeSec: upSec,
                procSeq: seq,
                vcID: lifecycle.vcID,
                mountID: lifecycle.mountID,
                kind: .unexpectedNoDisappear,
                isActiveMount: false,
                isVisible: isInWindow
            )
            $0.appendTimelineEvent(event)
            if isInWindow == true { Self.freezeLoss(in: &$0, reason: .freedOnScreen, event: event) }
            Self.freezeHardBlackbox(
                in: &$0, reason: .unexpectedNoDisappear,
                wallClockSec: wall, uptimeSec: upSec,
                vcID: lifecycle.vcID, mountID: lifecycle.mountID, validity: validity
            )
        }
    }

    public func inputMountValidity(_ validity: IOSInputMountValidity, mountID: Int) {
        updateInputPipeline(mountID: mountID) { $0.mountValidity = validity }
    }

    public func inputHeartbeat(mountID: Int, lagMs: Int) {
        let wall = now(), second = currentMountSecond()
        updateInputPipeline(mountID: mountID) {
            guard $0.mountState == .mounted else { return }
            $0.mainThreadHeartbeatLastSec = wall
            $0.mainThreadMaxLagMs = max($0.mainThreadMaxLagMs ?? 0, lagMs)
            $0.advanceBucket(to: second)
        }
    }

    public func inputCaptureLayout(width: Int, height: Int, keyLayoutCount: Int, mountID: Int) {
        updateInputPipeline(mountID: mountID) {
            guard $0.mountState == .mounted else { return }
            $0.width = width
            $0.height = height
            $0.keyLayoutCount = keyLayoutCount
        }
    }

    public func countInput(_ event: IOSInputPipelineEvent, count: Int = 1, elapsedMs: Int = 0, mountID: Int? = nil,
                           vcID: Int? = nil, validity: IOSInputMountValidity? = nil) {
        let hardReason = event.hardAnomalyReason
        let wall = now(), seq = currentProcessSeq, second = currentMountSecond()
        let upSec = currentUptimeSec()
        updateInputPipeline(flushNow: hardReason != nil) {
            $0.counts[event.rawValue, default: 0] += count
            let current = mountID != nil && mountID == $0.mountID && $0.mountState == .mounted
            if current { $0.mountCounts?[event.rawValue, default: 0] += count }
            if current, let validity { $0.mountValidity = validity }

            let eventInBucket = current ? event.bucketEvent : nil
            let boundary = event.recordsSendBoundary ? validity : nil
            if $0.mountID != nil, eventInBucket != nil || boundary != nil {
                $0.advanceBucket(to: second)
                let slot = second % IOSInputPipelineSnapshot.bucketCount
                if let eventInBucket {
                    $0.buckets?[slot]?.counts[eventInBucket.rawValue, default: 0] += count
                }
                if let boundary {
                    $0.buckets?[slot]?.addBoundary(event, count: count, vcID: vcID, mountID: mountID, validity: boundary)
                }
            }
            if event == .hapticCallCount { $0.hapticMaxMs = max($0.hapticMaxMs, elapsedMs) }
            if event == .bridgePressCount { $0.bridgePressMaxMs = max($0.bridgePressMaxMs, elapsedMs) }
            if let kind = event.timelineKind {
                let resolvedVCID = vcID ?? $0.vcID ?? 0
                let resolvedMountID = mountID ?? $0.mountID ?? 0
                let activeMount = validity?.isActiveMount ?? ($0.mountValidity?.isActiveMount ?? current)
                $0.appendTimelineEvent(IOSTimelineEvent(
                    wallClockSec: wall,
                    uptimeSec: upSec,
                    procSeq: seq,
                    vcID: resolvedVCID,
                    mountID: resolvedMountID,
                    kind: kind,
                    isActiveMount: activeMount
                ))
                if let hardReason {
                    $0.snapshotVersion = 4
                    Self.freezeHardBlackbox(
                        in: &$0, reason: hardReason,
                        wallClockSec: wall, uptimeSec: upSec,
                        vcID: resolvedVCID, mountID: resolvedMountID, validity: validity
                    )
                }
            }
        }
    }

    /// Spec 053 MF20: adds one time to its range.
    public func recordDelay(_ delay: IOSInputDelay, ms: Int) {
        updateInputPipeline { $0.delays[delay.rawValue, default: IOSDelayHistogram()].add(ms) }
    }

    /// Records a key-agnostic send-succeeded timeline event (zero key/source/length/millisecond timing info).
    public func recordSendSucceeded(
        mountID: Int?,
        vcID: Int?,
        validity: IOSInputMountValidity?
    ) {
        let wall = now(), seq = currentProcessSeq
        let upSec = currentUptimeSec()
        updateInputPipeline {
            $0.snapshotVersion = 4
            let resolvedVCID = vcID ?? $0.vcID ?? 0
            let resolvedMountID = mountID ?? $0.mountID ?? 0
            let current = mountID != nil && mountID == $0.mountID && $0.mountState == .mounted
            let activeMount = validity?.isActiveMount ?? ($0.mountValidity?.isActiveMount ?? current)
            $0.appendTimelineEvent(IOSTimelineEvent(
                wallClockSec: wall,
                uptimeSec: upSec,
                procSeq: seq,
                vcID: resolvedVCID,
                mountID: resolvedMountID,
                kind: .sendSucceeded,
                isActiveMount: activeMount
            ))
        }
    }

    /// Records an anonymous keyboard-side voice lifecycle event (zero text, length, audio, or session ID).
    public func recordVoiceEvent(
        _ kind: IOSTimelineEventKind,
        mountID: Int?,
        vcID: Int?,
        validity: IOSInputMountValidity?,
        isVisible: Bool? = nil,
        voiceReason: IOSVoiceCheckReason? = nil,
        voiceAgeSec: Int? = nil,
        voiceClaimMode: IOSVoiceClaimMode? = nil
    ) {
        let hardReason = kind.hardAnomalyReason
        let wall = now(), seq = currentProcessSeq
        let upSec = currentUptimeSec()
        updateInputPipeline(flushNow: hardReason != nil) {
            $0.snapshotVersion = 4
            let resolvedVCID = vcID ?? $0.vcID ?? 0
            let resolvedMountID = mountID ?? $0.mountID ?? 0
            let current = mountID != nil && mountID == $0.mountID && $0.mountState == .mounted
            let activeMount = validity?.isActiveMount ?? ($0.mountValidity?.isActiveMount ?? current)
            $0.appendTimelineEvent(IOSTimelineEvent(
                wallClockSec: wall,
                uptimeSec: upSec,
                procSeq: seq,
                vcID: resolvedVCID,
                mountID: resolvedMountID,
                kind: kind,
                isActiveMount: activeMount,
                voiceAgeSec: voiceAgeSec,
                voiceReason: voiceReason,
                voiceClaimMode: voiceClaimMode,
                isVisible: isVisible
            ))
            if let hardReason {
                Self.freezeHardBlackbox(
                    in: &$0, reason: hardReason,
                    wallClockSec: wall, uptimeSec: upSec,
                    vcID: resolvedVCID, mountID: resolvedMountID, validity: validity
                )
            }
        }
    }

    /// Records cumulative and per-mount anonymous outcomes of `handleDraftCaretKey` (counts only;
    /// NEVER enters the per-event timeline or frozen event lists). Auto-freezes existing anonymous
    /// counts when sentence-start backspace is ignored 3 times within the same mount.
    public func recordCaretKeyOutcome(
        _ outcome: IOSCaretKeyOutcome,
        mountID: Int?,
        vcID: Int?,
        validity: IOSInputMountValidity?
    ) {
        let wall = now()
        let upSec = currentUptimeSec()
        updateInputPipelineReturningFlush { snapshot -> Bool in
            snapshot.snapshotVersion = 4
            var totals = snapshot.caretKeyOutcomeCounts ?? [:]
            totals[outcome.rawValue, default: 0] += 1
            snapshot.caretKeyOutcomeCounts = totals
            let current = mountID != nil && mountID == snapshot.mountID && snapshot.mountState == .mounted
            if current {
                var mountTotals = snapshot.mountCaretKeyOutcomeCounts ?? [:]
                let newCount = mountTotals[outcome.rawValue, default: 0] + 1
                mountTotals[outcome.rawValue] = newCount
                snapshot.mountCaretKeyOutcomeCounts = mountTotals
                if outcome == .backspaceAtStart, newCount == Self.backspaceAtStartFreezeThreshold {
                    let resolvedVCID = vcID ?? snapshot.vcID ?? 0
                    let resolvedMountID = mountID ?? snapshot.mountID ?? 0
                    // Freeze anonymous counts ONLY (zero per-keystroke events); never overwrites frozenHardAnomaly.
                    snapshot.frozenSuspectedInsert = IOSFrozenBlackbox(
                        reason: .repeatedBackspaceAtStart,
                        triggeredAtSec: wall,
                        uptimeSec: upSec,
                        vcID: resolvedVCID,
                        mountID: resolvedMountID,
                        mountValidity: validity ?? snapshot.mountValidity,
                        events: [],
                        mountCounts: snapshot.mountCounts,
                        mountCaretKeyOutcomeCounts: mountTotals,
                        totalCaretKeyOutcomeCounts: totals
                    )
                    return true
                }
            }
            return false
        }
    }

    public func inputPreloadStarted() -> Int? {
        guard isEnabled() else { return nil }
        return lock.withLock {
            guard active, inputEnabled, !secureInputActive, focusConfirmed else { return nil }
            _ = change {
                $0.counts[IOSInputPipelineEvent.preloadAttemptCount.rawValue, default: 0] += 1
                return false
            }
            return inputEpoch
        }
    }

    public func inputPreloadFinished(_ outcome: IOSInputPreloadOutcome, epoch: Int) {
        guard isEnabled() else { return }
        lock.withLock {
            guard active, inputEnabled, !secureInputActive, focusConfirmed, inputEpoch == epoch else { return }
            _ = change {
                $0.preloadLastOutcome = outcome
                if outcome == .loaded { $0.counts[IOSInputPipelineEvent.preloadSuccessCount.rawValue, default: 0] += 1 }
                return false
            }
        }
    }

    /// Called by lifecycle milestones and the existing one-second keyboard status timer.
    public func flushInputPipeline() {
        guard let inputURL, isEnabled() else { return }
        lock.withLock {
            guard active, inputEnabled, !secureInputActive, focusConfirmed, inputDirty, !inputWritePending else { return }
            inputWritePending = true
            let epoch = inputEpoch
            inputQueue.async {
                let prepared: (snapshot: IOSInputPipelineSnapshot, expectedGen: UInt64, wallNow: Int, upSec: Int)? = self.lock.withLock {
                    self.inputWritePending = false
                    guard self.active, self.inputEnabled, !self.secureInputActive, self.focusConfirmed,
                          self.inputEpoch == epoch, self.isEnabled() else { return nil }
                    self.inputDirty = false
                    let wallNow = self.now()
                    var snapshot = self.inputSnapshot
                    snapshot.snapshotTimestamp = wallNow
                    return (snapshot, self.knownClearGeneration, wallNow, self.currentUptimeSec())
                }
                guard var work = prepared else { return }
                self.beforeInputDiskWriteForTesting?()
                self.commitLock.withLock {
                    let locked: Void? = self.withCrossProcessLock(createLockFile: true) {
                        let lookedAt = Self.clock(), clear: Clear
                        switch self.readClearGenerationUnlocked() {
                        case let .value(found): clear = found
                        case .missing: clear = Clear()
                        case .failed:
                            self.lock.withLock { if self.inputEpoch == epoch { self.inputDirty = true } }
                            return
                        }
                        let diskGen = clear.generation
                        if diskGen != work.expectedGen {
                            // Another process/instance cleared after this snapshot was built: discard stale write only. What
                            // came after the clear is written next.
                            let hasMore = self.lock.withLock { () -> Bool in
                                guard self.knownClearGeneration == work.expectedGen else { return false }
                                self.startOver(after: clear)
                                self.settle(until: lookedAt)
                                return self.inputDirty
                            }
                            if hasMore { self.flushInputPipeline() }
                            return
                        }
                        self.lock.withLock { if self.knownClearGeneration == diskGen { self.settle(until: lookedAt) } }
                        // A clear that failed keeps the generation: only the epoch shows that this snapshot is old.
                        guard self.lock.withLock({ self.inputEpoch == epoch }) else { return }
                        switch Self.decodeInputSnapshot(from: inputURL) {
                        case .transientFailure:
                            // Transient read failure: NEVER overwrite the existing file until a read succeeds.
                            self.lock.withLock { if self.inputEpoch == epoch { self.inputDirty = true } }
                            return
                        case let .decoded(disk):
                            Self.mergeDiskSnapshot(disk, into: &work.snapshot, wallNow: work.wallNow, upSec: work.upSec)
                            self.lock.withLock {
                                if self.inputEpoch == epoch, self.knownClearGeneration == diskGen {
                                    Self.mergeDiskSnapshot(disk, into: &self.inputSnapshot, wallNow: work.wallNow, upSec: work.upSec)
                                }
                            }
                        case .missing, .corruptOrOversized:
                            let pruned = IOSInputPipelineSnapshot.pruneTimeline(
                                work.snapshot.crossMountTimeline ?? [],
                                referenceWallClockSec: work.wallNow,
                                referenceUptimeSec: work.upSec
                            )
                            work.snapshot.crossMountTimeline = pruned.isEmpty ? nil : pruned
                            self.lock.withLock {
                                if self.inputEpoch == epoch, self.knownClearGeneration == diskGen {
                                    let memPruned = IOSInputPipelineSnapshot.pruneTimeline(
                                        self.inputSnapshot.crossMountTimeline ?? [],
                                        referenceWallClockSec: work.wallNow,
                                        referenceUptimeSec: work.upSec
                                    )
                                    self.inputSnapshot.crossMountTimeline = memPruned.isEmpty ? nil : memPruned
                                }
                            }
                        }
                        let stillEligible = self.lock.withLock { () -> Bool in
                            self.active && self.inputEnabled && !self.secureInputActive && self.focusConfirmed
                                && self.inputEpoch == epoch && self.isEnabled()
                        }
                        guard stillEligible else { return }
                        do {
                            try JSONEncoder().encode(work.snapshot).write(to: inputURL, options: .atomic)
                            self.lock.withLock { self.inputWriteCount += 1 }
                        } catch {
                            self.lock.withLock { if self.inputEpoch == epoch { self.inputDirty = true } }
                        }
                    }
                    if locked == nil {
                        self.lock.withLock { if self.inputEpoch == epoch { self.inputDirty = true } }
                    }
                }
            }
        }
    }

    public func report(build: String) -> String {
        let wallNow = now()
        let upSec = currentUptimeSec()
        let (rows, snapshot): ([IOSMemoryFlightEntry], IOSInputPipelineSnapshot?) = withCrossProcessLock(createLockFile: false) {
            let mem = fileURL.map { Self.readEncodedRows($0).compactMap(IOSMemoryFlightEntry.init(encoded:)) } ?? []
            let input: IOSInputPipelineSnapshot?
            if let inputURL, case let .decoded(decoded) = Self.decodeInputSnapshot(from: inputURL) {
                var filtered = decoded
                let pruned = IOSInputPipelineSnapshot.pruneTimeline(
                    filtered.crossMountTimeline ?? [],
                    referenceWallClockSec: wallNow,
                    referenceUptimeSec: upSec
                )
                filtered.crossMountTimeline = pruned.isEmpty ? nil : pruned
                input = filtered
            } else {
                input = nil
            }
            return (mem, input)
        } ?? ([], nil)
        let memory = IOSMemoryFlightSummary.report(rows, build: build)
        guard let snapshot else { return memory }
        return memory + "\n" + snapshot.report
    }

    public var hasInputDiagnostics: Bool {
        inputURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    public var frozenBlackboxStatus: (hard: IOSFrozenAnomalyReason?, suspected: IOSFrozenAnomalyReason?) {
        guard let inputURL, case let .decoded(snapshot) = Self.decodeInputSnapshot(from: inputURL) else {
            return (nil, nil)
        }
        return (snapshot.frozenHardAnomaly?.reason, snapshot.frozenSuspectedInsert?.reason)
    }

    var inputSnapshotForTesting: IOSInputPipelineSnapshot { lock.withLock { inputSnapshot } }

    func drainInputWritesForTesting() { inputQueue.sync {} }

    // MARK: Reading, clearing, report (host app)

    public func entries() -> [IOSMemoryFlightEntry] {
        guard let fileURL else { return [] }
        return lock.withLock { Self.readEncodedRows(fileURL).compactMap(IOSMemoryFlightEntry.init(encoded:)) }
    }

    /// Spec 053 MF18: the record in memory always goes. `true` only when no file is left: without the App Group folder nobody
    /// knows whether one is.
    @discardableResult
    public func clear() -> Bool {
        guard let fileURL else {
            lock.withLock { forgetInput() }
            return false
        }
        let fm = FileManager.default
        // `fileExists` also says no when there is no permission to look.
        var info = stat()
        if stat(fileURL.deletingLastPathComponent().path, &info) != 0, errno == ENOENT {
            lock.withLock { forgetInput() }
            return true
        }
        return commitLock.withLock {
            defer { lock.withLock { forgetInput() } }
            return withCrossProcessLock(createLockFile: true) {
                let genRead = readClearGenerationUnlocked()
                let current: Clear
                switch genRead {
                case let .value(found): current = found
                case .missing: current = Clear()
                case .failed: return false
                }
                guard let clearGenURL else { return false }
                let targets = [fileURL, inputURL, appVoiceURL].compactMap { $0 }
                var staged: [(original: URL, temp: URL, backup: Data?)] = []
                // Puts every file back, also one whose temp name was already deleted.
                func rollback() -> Bool {
                    for item in staged where (try? fm.moveItem(at: item.temp, to: item.original)) == nil {
                        try? item.backup?.write(to: item.original, options: .atomic)
                    }
                    return false
                }
                for target in targets {
                    let temp = target.appendingPathExtension("clearing")
                    try? fm.removeItem(at: temp) // left by a process that ended in the middle of a clear
                    do {
                        try fm.moveItem(at: target, to: temp)
                        staged.append((target, temp, try? Data(contentsOf: temp)))
                    } catch CocoaError.fileNoSuchFile {
                        continue
                    } catch {
                        return rollback()
                    }
                }
                let next = Clear(generation: max(1, current.generation &+ 1), time: Self.clock())
                do {
                    try next.data.write(to: clearGenURL, options: .atomic)
                } catch {
                    return rollback()
                }
                do {
                    for item in staged { try fm.removeItem(at: item.temp) }
                } catch {
                    if case .value = genRead {
                        try? current.data.write(to: clearGenURL, options: .atomic)
                    } else {
                        try? fm.removeItem(at: clearGenURL)
                    }
                    return rollback()
                }
                lock.withLock { knownClearGeneration = next.generation }
                return true
            } ?? false
        }
    }

    /// Under `lock`.
    private func forgetInput() {
        inputEpoch &+= 1
        inputDirty = false
        inputSnapshot = IOSInputPipelineSnapshot()
        (sinceCheck, atCheck) = ([], inputSnapshot)
    }

    private static func readEncodedRows(_ url: URL) -> [[Int]] {
        guard case let .data(data) = readBounded(url, maxBytes: maxMemoryLogBytes),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [NSNumber],
                  IOSMemoryFlightEntry.rowLengths.contains(row.count) else { return nil }
            return row.map(\.intValue)
        }
    }
}

/// Spec 053 Behavior 4: summary shown in the host app and the plain-text report.
public struct IOSMemoryFlightSummary: Equatable, Sendable {
    public var latest: IOSMemoryFlightEntry?
    /// The row with the highest `phys_footprint`.
    public var peak: IOSMemoryFlightEntry?
    public var maxLedgerPeakMB: Double
    /// Consecutive rows whose PID differs: each is a new keyboard process (respawn or Jetsam).
    public var pidChanges: Int
    public var count: Int
    /// Spec 063 US4: the last row of the keyboard process before the latest one.
    public var previousEnd: IOSMemoryFlightEntry?
    /// Spec 063 US4: that process has no row for closing its keyboard: it ended abnormally, or the
    /// keyboard was closed in a password field, where nothing is recorded (Spec 058 SB27).
    public var previousHasNoCloseRow = false

    public init(_ entries: [IOSMemoryFlightEntry]) {
        latest = entries.last
        peak = entries.max { $0.snapshot.physFootprintMB < $1.snapshot.physFootprintMB }
        maxLedgerPeakMB = entries.map(\.snapshot.peakMB).max() ?? 0
        pidChanges = zip(entries, entries.dropFirst()).filter { $0.pid != $1.pid }.count
        count = entries.count
        if let pid = latest?.pid, let end = entries.lastIndex(where: { $0.pid != pid }) {
            previousEnd = entries[end]
            let previous = entries[...end].reversed().prefix { $0.pid == entries[end].pid }
            previousHasNoCloseRow = Self.isOpen(previous.reversed())
        }
    }

    /// `true` when the last thing that says anything about visibility says "on screen". Decodes and
    /// the picker only happen on screen; a warning or an unload says nothing.
    static func isOpen(_ rows: [IOSMemoryFlightEntry]) -> Bool {
        for row in rows.reversed() {
            switch row.event {
            case .appear, .shown, .decodeDone, .segmentEditOpen: return true
            case .disappear: return false
            case .vcInit, .vcDeinit, .modelLoad, .modelUnload, .memoryWarning, .draftClosed, .draftChecked: continue
            }
        }
        return false
    }

    public static let columns = "time     pid    event       phys  peak   int   ext   cmp  vc/tot  mdl  dec  ml b"

    public static func row(_ e: IOSMemoryFlightEntry) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(e.time))
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let time = String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let s = e.snapshot
        let line = String(format: "%@ %6d %-9@ %5.1f %5.1f %5.1f %5.1f %5.1f %3d/%-3d %3d %5d %2d %d",
                      time as NSString, e.pid, e.event.tag as NSString, s.physFootprintMB, s.peakMB, s.internalMB,
                      s.externalMB, s.compressedMB, e.liveVC, e.totalVCInits, e.liveModels,
                      e.totalDecodes, e.modelLoaded ? 1 : 0, e.beamSize)
        guard let lifecycle = e.lifecycle else { return line }
        let ids = " vcID=\(lifecycle.vcID) mountID=\(lifecycle.mountID)"
        if let draft = e.draft {
            func seconds(_ value: Int?) -> String { value.map { "\($0)s" } ?? "?" }
            return line + ids + " draft=\(draft.hasDraft ? 1 : 0) \(draft.outcome.tag) sinceInput=\(seconds(draft.secondsSinceInput)) sinceClose=\(seconds(draft.secondsSinceClose))"
        }
        guard e.event == .vcDeinit else { return line + ids }
        return line + ids + " hadModel=\(lifecycle.hadModel) inPool=\(lifecycle.inPool) closePath=\(lifecycle.closePath.tag)"
    }

    /// Plain-text numeric report: summary plus the last `lastRows` rows. No user text.
    public static func report(_ entries: [IOSMemoryFlightEntry], build: String, lastRows: Int = 30) -> String {
        let summary = IOSMemoryFlightSummary(entries)
        var lines = ["Taipo memory flight recorder (Spec 053)",
                     "build \(build) · rows \(summary.count) · pidChanges \(summary.pidChanges)",
                     String(format: "ledgerPeakMax %.1f MB", summary.maxLedgerPeakMB)]
        func describe(_ label: String, _ e: IOSMemoryFlightEntry?) {
            guard let e else { lines.append("\(label): none"); return }
            let s = e.snapshot
            lines.append(String(format: "%@: phys %.1f MB · peak %.1f · internal %.1f · external %.1f · compressed %.1f · reusable %.1f · resident %.1f",
                                label as NSString, s.physFootprintMB, s.peakMB, s.internalMB, s.externalMB,
                                s.compressedMB, s.reusableMB, s.residentMB))
            lines.append("\(label): liveVC \(e.liveVC) / totalVCInits \(e.totalVCInits) · liveModels \(e.liveModels) · totalDecodes \(e.totalDecodes) · modelLoaded \(e.modelLoaded ? 1 : 0) · beam \(e.beamSize) · pid \(e.pid)")
        }
        describe("latest", summary.latest)
        describe("peak", summary.peak)
        if let end = summary.previousEnd {
            lines.append("previous process: \(summary.previousHasNoCloseRow ? "no close row (abnormal end, or closed in a password field)" : "closed normally")")
            describe("previousLast", end)
        }
        lines.append("--- last \(min(lastRows, entries.count)) rows (MB)")
        lines.append(columns)
        lines.append(contentsOf: entries.suffix(lastRows).map(row))
        return lines.joined(separator: "\n")
    }
}

/// Spec 053 input milestones. The recording API accepts only fixed event codes and numbers.
/// No longer recorded, kept to read the snapshot of an older build: hit tests, touches, resolves and haptic calls
/// of the touch layer. They come before the field of the key is known (SB27).
public enum IOSInputPipelineEvent: String, CaseIterable, Codable, Sendable {
    case hitTestCount, hitTestMissCount, touchesBeganCount, resolveOKCount, resolveNilCount
    case hapticCallCount, touchesEndedCount, touchesCancelledCount, commitCharCount
    case gridBackspace, gridShift
    case controlButtonTapCount, focusWaitCount, bridgePressCount, draftNonEmptyCount, hostInsertCount
    case preloadAttemptCount, preloadSuccessCount
    case captureHit, bridgeEnter, bridgeExit, insertExit, setMarkedEnter, setMarkedExit
    case unmarkText, deleteBackward, adjustTextPosition
    case confirmKeyEnter, confirmChipTap, directPunctTap, commitEmptyDraft, proxyMissing
    case dropFocusMismatch, dropFocusTimeout, dropDocChanged, dropSecureSwitch, dropOther
    case rejectOutletNotOrdinary, rejectOutletEpoch, rejectOutletDocMismatch
    case proxyMutationAttempt
    /// Spec 053 MF20: a finger that left the letters before it lifted; a key that its field did not take; a key that would
    /// have sent the draft where no field is known; a spacebar that went down and sent nothing.
    case touchSlidOutCount, keyDroppedCount, sendKeptCount, spaceNotSentCount

    public var recordsSendBoundary: Bool {
        switch self {
        case .hostInsertCount, .insertExit, .setMarkedEnter, .setMarkedExit,
             .bridgeEnter, .bridgeExit, .proxyMissing,
             .dropFocusMismatch, .dropFocusTimeout, .dropDocChanged, .dropSecureSwitch, .dropOther,
             .rejectOutletNotOrdinary, .rejectOutletEpoch, .rejectOutletDocMismatch, .proxyMutationAttempt: true
        default: false
        }
    }

    var bucketEvent: IOSInputBucketEvent? {
        switch self {
        case .captureHit: .captureHit
        case .touchesBeganCount: .began
        case .touchesEndedCount: .ended
        case .touchesCancelledCount: .cancel
        case .commitCharCount: .commit
        case .controlButtonTapCount: .controlTap
        case .bridgeEnter: .bridgeEnter
        case .bridgeExit: .bridgeExit
        case .hostInsertCount: .insertEnter
        case .insertExit: .insertExit
        case .setMarkedEnter: .setMarkedEnter
        case .setMarkedExit: .setMarkedExit
        case .proxyMissing: .proxyMissing
        case .dropFocusMismatch: .dropFocusMismatch
        case .dropFocusTimeout: .dropFocusTimeout
        case .dropDocChanged: .dropDocChanged
        case .dropSecureSwitch: .dropSecureSwitch
        case .dropOther: .dropOther
        case .rejectOutletNotOrdinary: .rejectOutletNotOrdinary
        case .rejectOutletEpoch: .rejectOutletEpoch
        case .rejectOutletDocMismatch: .rejectOutletDocMismatch
        case .proxyMutationAttempt: .proxyMutationAttempt
        default: nil
        }
    }

    var timelineKind: IOSTimelineEventKind? {
        switch self {
        case .proxyMissing, .dropFocusMismatch, .dropFocusTimeout, .dropDocChanged, .dropOther,
             .rejectOutletNotOrdinary, .rejectOutletEpoch, .rejectOutletDocMismatch:
            IOSTimelineEventKind(rawValue: rawValue)
        default: nil
        }
    }

    var hardAnomalyReason: IOSFrozenAnomalyReason? { timelineKind?.hardAnomalyReason }
}

/// Spec 053 MF20: what is timed. `touchToKeyboard`: from the time the system gives a touch on the letters until the keyboard
/// gets it. `liftToScreen`: from the event that sends a letter until the next screen update after its work. The host draws
/// the text in its own process, so that is not in it.
public enum IOSInputDelay: String, CaseIterable, Codable, Sendable { case touchToKeyboard, liftToScreen }

/// How long something took, as the count of each range and the longest one. No single time is kept.
struct IOSDelayHistogram: Codable, Equatable, Sendable {
    static let boundsMs = [8, 16, 33, 50, 100, 200, 500]
    static let limitMs = 600_000
    /// One for each bound (up to and with it), and the last for everything longer.
    private(set) var counts = Array(repeating: 0, count: boundsMs.count + 1)
    private(set) var maxMs = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let read = try c.decode([Int].self, forKey: .counts)
        guard read.count == counts.count, read.allSatisfy({ $0 >= 0 }) else {
            throw DecodingError.dataCorruptedError(forKey: .counts, in: c, debugDescription: "not the ranges of this build")
        }
        counts = read
        maxMs = min(max(try c.decode(Int.self, forKey: .maxMs), 0), Self.limitMs)
    }

    mutating func add(_ ms: Int) {
        let ms = min(max(ms, 0), Self.limitMs)
        counts[Self.boundsMs.firstIndex { ms <= $0 } ?? Self.boundsMs.count] += 1
        maxMs = max(maxMs, ms)
    }

    var report: String {
        let ranges = zip(Self.boundsMs, counts).map { "le\($0)=\($1)" } + ["gt\(Self.boundsMs.last ?? 0)=\(counts.last ?? 0)"]
        return "maxMs=\(maxMs) " + ranges.joined(separator: " ")
    }
}

enum IOSInputBucketEvent: String, CaseIterable {
    case captureHit, began, ended, cancel, commit, controlTap, bridgeEnter, bridgeExit
    case insertEnter, insertExit, setMarkedEnter, setMarkedExit
    case proxyMissing
    case dropFocusMismatch, dropFocusTimeout, dropDocChanged, dropSecureSwitch, dropOther
    case rejectOutletNotOrdinary, rejectOutletEpoch, rejectOutletDocMismatch, proxyMutationAttempt
}

private struct AnyDecodableSkip: Decodable {}

private extension KeyedDecodingContainer {
    func decodeLossyArrayIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) -> [T]? {
        guard var container = try? nestedUnkeyedContainer(forKey: key) else { return nil }
        var result: [T] = []
        while !container.isAtEnd {
            if let item = try? container.decode(T.self) {
                result.append(item)
            } else {
                _ = try? container.decode(AnyDecodableSkip.self)
            }
        }
        return result
    }
}

public enum IOSVoiceCheckReason: String, Codable, Equatable, Sendable {
    case noFile, staleExpired, alreadyInserted, deferredToButton
    case autoClaiming, manualClaiming, skippedSecure, skippedNoFullAccess
}

public enum IOSVoiceClaimMode: String, Codable, Equatable, Sendable {
    case auto, manual
}

public enum IOSCaretKeyOutcome: String, CaseIterable, Codable, Equatable, Sendable {
    case backspaceAtStart, deleteRefusedInvalid, deleteRefusedStale, reopenPrefixRefused
    case mayEditFalse, reopenedPrefix, deleted, retypeKey, retypeBlocked, closed
}

public enum IOSTimelineEventKind: String, Codable, Equatable, Sendable {
    case mounted, unmounted, unexpectedNoDisappear, sendSucceeded
    /// Spec 053 MF22: the keyboard on screen had no keys and was built again. The name tells what was wrong.
    case rebuiltAfterDisappear, rebuiltAfterEviction, rebuiltMissingView, rebuiltNeverAppeared, rebuiltNotDrawn
    /// Spec 053 MF22: the app around the keyboard, a screenshot, the keyboard's window, and what the keyboard found then.
    case hostInactive, hostActive, hostBackground, hostForeground, screenshot
    case windowEntered, windowLeft, drawn, notDrawn
    case containerReturned, containerReplaced, hostTold, hostSilent, linkCut
    case proxyMissing, dropFocusMismatch, dropFocusTimeout, dropDocChanged, dropOther
    case rejectOutletNotOrdinary, rejectOutletEpoch, rejectOutletDocMismatch
    case voiceNotifyReceived, voiceCheckResult, voiceResultRemoved
    case voiceInsertAttempt, voiceInsertReturned, voiceInsertRejected
    case voiceRestoreSucceeded, voiceRestoreFailed, voiceProxyMissing, voiceDeletedWithoutInsert

    var hardAnomalyReason: IOSFrozenAnomalyReason? { IOSFrozenAnomalyReason(rawValue: rawValue) }
}

public enum IOSFrozenAnomalyReason: String, Codable, Equatable, Sendable {
    case proxyMissing, dropFocusTimeout, dropFocusMismatch, dropDocChanged
    case rejectOutletNotOrdinary, rejectOutletEpoch, rejectOutletDocMismatch
    case unexpectedNoDisappear, voiceRestoreFailed, voiceProxyMissing, voiceDeletedWithoutInsert
    case repeatedBackspaceAtStart
    /// Spec 053 MF22, only in `frozenKeyboardLoss`.
    case blankAfterDisappear, blankAfterEviction, blankMissingView, blankNeverAppeared, blankNotDrawn
    case freedOnScreen, hostLinkLost, containerReturned, hostInterrupted
}

/// Strictly anonymous cross-mount timeline event (whole-second timestamps and fixed enum codes only;
/// zero text, length, key names, or millisecond typing cadence).
public struct IOSTimelineEvent: Codable, Equatable, Hashable, Sendable {
    public var wallClockSec: Int
    public var uptimeSec: Int? = nil
    public var procSeq: Int? = nil
    public var vcID: Int
    public var mountID: Int
    public var kind: IOSTimelineEventKind
    public var isActiveMount: Bool
    public var voiceAgeSec: Int? = nil
    public var voiceReason: IOSVoiceCheckReason? = nil
    public var voiceClaimMode: IOSVoiceClaimMode? = nil
    public var isVisible: Bool? = nil
    /// Spec 053 MF22: keyboards held while off screen, live controllers and live models at that moment.
    public var heldCount: Int? = nil
    public var liveVC: Int? = nil
    public var liveModels: Int? = nil

    var isValid: Bool {
        guard wallClockSec >= 0, (uptimeSec ?? 0) >= 0, vcID >= 0, mountID >= 0 else { return false }
        if let procSeq, procSeq < 1 || procSeq > IOSInputPipelineSnapshot.maxProcSeq { return false }
        return (voiceAgeSec ?? 0) >= 0
    }

    var reportLine: String {
        var parts = ["t=\(wallClockSec)"]
        if let procSeq { parts.append("proc=\(procSeq)") }
        parts.append(contentsOf: ["vcID=\(vcID)", "mountID=\(mountID)", "active=\(isActiveMount)", "kind=\(kind.rawValue)"])
        if let voiceAgeSec { parts.append("ageSec=\(voiceAgeSec)") }
        if let voiceReason { parts.append("reason=\(voiceReason.rawValue)") }
        if let voiceClaimMode { parts.append("mode=\(voiceClaimMode.rawValue)") }
        if let isVisible { parts.append("visible=\(isVisible)") }
        if let heldCount { parts.append("held=\(heldCount)") }
        if let liveVC { parts.append("liveVC=\(liveVC)") }
        if let liveModels { parts.append("liveModels=\(liveModels)") }
        return parts.joined(separator: " ")
    }
}

/// Independent frozen blackbox slot preserved across normal typing, field switches, and new mounts.
public struct IOSFrozenBlackbox: Codable, Equatable, Sendable {
    public var reason: IOSFrozenAnomalyReason
    public var triggeredAtSec: Int
    public var uptimeSec: Int? = nil
    public var vcID: Int
    public var mountID: Int
    public var mountValidity: IOSInputMountValidity?
    public var events: [IOSTimelineEvent]
    public var mountCounts: [String: Int]? = nil
    public var mountCaretKeyOutcomeCounts: [String: Int]? = nil
    public var totalCaretKeyOutcomeCounts: [String: Int]? = nil

    public init(
        reason: IOSFrozenAnomalyReason,
        triggeredAtSec: Int,
        uptimeSec: Int? = nil,
        vcID: Int,
        mountID: Int,
        mountValidity: IOSInputMountValidity?,
        events: [IOSTimelineEvent],
        mountCounts: [String: Int]? = nil,
        mountCaretKeyOutcomeCounts: [String: Int]? = nil,
        totalCaretKeyOutcomeCounts: [String: Int]? = nil
    ) {
        self.reason = reason
        self.triggeredAtSec = triggeredAtSec
        self.uptimeSec = uptimeSec
        self.vcID = vcID
        self.mountID = mountID
        self.mountValidity = mountValidity
        self.events = events
        self.mountCounts = mountCounts
        self.mountCaretKeyOutcomeCounts = mountCaretKeyOutcomeCounts
        self.totalCaretKeyOutcomeCounts = totalCaretKeyOutcomeCounts
    }

    private enum CodingKeys: String, CodingKey {
        case reason, triggeredAtSec, uptimeSec, vcID, mountID, mountValidity, events
        case mountCounts, mountCaretKeyOutcomeCounts, totalCaretKeyOutcomeCounts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reason = try c.decode(IOSFrozenAnomalyReason.self, forKey: .reason)
        triggeredAtSec = try c.decode(Int.self, forKey: .triggeredAtSec)
        uptimeSec = try c.decodeIfPresent(Int.self, forKey: .uptimeSec)
        vcID = try c.decode(Int.self, forKey: .vcID)
        mountID = try c.decode(Int.self, forKey: .mountID)
        mountValidity = try c.decodeIfPresent(IOSInputMountValidity.self, forKey: .mountValidity)
        events = c.decodeLossyArrayIfPresent(IOSTimelineEvent.self, forKey: .events) ?? []
        mountCounts = try c.decodeIfPresent([String: Int].self, forKey: .mountCounts)
        mountCaretKeyOutcomeCounts = try c.decodeIfPresent([String: Int].self, forKey: .mountCaretKeyOutcomeCounts)
        totalCaretKeyOutcomeCounts = try c.decodeIfPresent([String: Int].self, forKey: .totalCaretKeyOutcomeCounts)
    }

    var isValid: Bool {
        triggeredAtSec >= 0 && (uptimeSec ?? 0) >= 0 && vcID >= 0 && mountID >= 0
    }

    func sanitized() -> IOSFrozenBlackbox? {
        guard isValid else { return nil }
        var copy = self
        copy.events = Array(events.filter(\.isValid).suffix(IOSInputPipelineSnapshot.frozenMaxEvents))
        return copy
    }

    var reportLines: [String] {
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(triggeredAtSec)))
        let validity = mountValidity?.report ?? "unavailable"
        var lines = [
            "reason=\(reason.rawValue) at=\(iso) t=\(triggeredAtSec) vcID=\(vcID) mountID=\(mountID) \(validity) events=\(events.count)"
        ]
        if let mountCaret = mountCaretKeyOutcomeCounts {
            let summary = IOSCaretKeyOutcome.allCases.map { "\($0.rawValue)=\(mountCaret[$0.rawValue, default: 0])" }.joined(separator: " ")
            lines.append("  frozenMountCaretKeyOutcome \(summary)")
        }
        if let totalCaret = totalCaretKeyOutcomeCounts {
            let summary = IOSCaretKeyOutcome.allCases.map { "\($0.rawValue)=\(totalCaret[$0.rawValue, default: 0])" }.joined(separator: " ")
            lines.append("  frozenTotalCaretKeyOutcome \(summary)")
        }
        if let mountCounts, !mountCounts.isEmpty {
            let summary = IOSInputPipelineEvent.allCases
                .compactMap { event -> String? in
                    let v = mountCounts[event.rawValue, default: 0]
                    return v > 0 ? "\(event.rawValue)=\(v)" : nil
                }
                .joined(separator: " ")
            if !summary.isEmpty {
                lines.append("  frozenMountCounts \(summary)")
            }
        }
        for event in events {
            lines.append("  \(event.reportLine)")
        }
        return lines
    }
}

public struct IOSInputMountValidity: Codable, Equatable, Sendable {
    public let isActiveMount: Bool
    public let controllerAlive: Bool
    public let inPool: Bool

    public init(isActiveMount: Bool, controllerAlive: Bool, inPool: Bool) {
        self.isActiveMount = isActiveMount
        self.controllerAlive = controllerAlive
        self.inPool = inPool
    }

    var report: String {
        "isActiveMount=\(isActiveMount) controllerAlive=\(controllerAlive) inPool=\(inPool)"
    }
}

struct IOSInputBoundarySample: Codable, Equatable, Sendable {
    var event: IOSInputPipelineEvent
    var vcID: Int?
    var mountID: Int?
    var validity: IOSInputMountValidity
    var count: Int
}

struct IOSInputBucket: Codable, Equatable, Sendable {
    var second: Int
    var counts: [String: Int] = [:]
    var boundaries: [IOSInputBoundarySample]?
    var omittedBoundaries: Int?

    init(second: Int, counts: [String: Int] = [:], boundaries: [IOSInputBoundarySample]? = nil, omittedBoundaries: Int? = nil) {
        self.second = second
        self.counts = counts
        self.boundaries = boundaries
        self.omittedBoundaries = omittedBoundaries
    }

    private enum CodingKeys: String, CodingKey { case second, counts, boundaries, omittedBoundaries }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        second = try c.decode(Int.self, forKey: .second)
        counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
        boundaries = c.decodeLossyArrayIfPresent(IOSInputBoundarySample.self, forKey: .boundaries)
        omittedBoundaries = try c.decodeIfPresent(Int.self, forKey: .omittedBoundaries)
    }

    mutating func addBoundary(_ event: IOSInputPipelineEvent, count: Int, vcID: Int?, mountID: Int?,
                              validity: IOSInputMountValidity) {
        if boundaries == nil { boundaries = [] }
        if let index = boundaries?.firstIndex(where: {
            $0.event == event && $0.vcID == vcID && $0.mountID == mountID && $0.validity == validity
        }) {
            boundaries?[index].count += count
        } else if let size = boundaries?.count, size < 64 {
            boundaries?.append(IOSInputBoundarySample(event: event, vcID: vcID, mountID: mountID,
                                                       validity: validity, count: count))
        } else {
            omittedBoundaries = (omittedBoundaries ?? 0) + count
        }
    }
}

public enum IOSInputPreloadOutcome: String, Sendable, Codable {
    case none, loaded, missingModel, memWarn, error, alreadyLoaded, loading, superseded
}

struct IOSInputPipelineSnapshot: Codable, Equatable, Sendable {
    enum Background: String, Codable, Sendable { case transparentD = "transparent-d", opaqueE = "opaque-e" }
    enum MountState: String, Codable, Sendable { case mounted, unmounted }
    static let bucketCount = 8
    static let timelineMaxMounts = 5
    static let timelineMaxWindowSeconds = 60
    static let timelineCapacity = 80
    static let frozenWindowSeconds = 30
    static let frozenMaxEvents = 40
    static let maxProcSeq = 1_000_000_000

    // Optional fields allow reports saved by older builds to load unchanged.
    var procSeq: Int?
    var vcID: Int?
    var mountID: Int?
    var pid: Int?
    var snapshotTimestamp: Int?
    var mountState: MountState?
    var mountValidity: IOSInputMountValidity?
    var background: Background?
    var buckets: [IOSInputBucket?]?
    var mainThreadHeartbeatLastSec: Int?
    var mainThreadMaxLagMs: Int?
    var caretKeyOutcomeCounts: [String: Int]?
    var mountCaretKeyOutcomeCounts: [String: Int]?
    var crossMountTimeline: [IOSTimelineEvent]?
    var frozenHardAnomaly: IOSFrozenBlackbox?
    var frozenSuspectedInsert: IOSFrozenBlackbox?
    /// Spec 053 MF22: the last time the keyboard on screen was blank, freed or cut off; otherwise the last interruption of the app.
    var frozenKeyboardLoss: IOSFrozenBlackbox?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case procSeq, vcID, mountID, pid, snapshotTimestamp, mountState, mountValidity, background
        case buckets, mainThreadHeartbeatLastSec, mainThreadMaxLagMs
        case caretKeyOutcomeCounts, mountCaretKeyOutcomeCounts, crossMountTimeline
        case frozenHardAnomaly, frozenSuspectedInsert, frozenKeyboardLoss
        case mountCount, snapshotVersion, mountSeq, mountCounts, width, height, keyLayoutCount
        case hasFullAccess, bridgeReady, rustMemoryEnabled, counts, hapticMaxMs, bridgePressMaxMs, preloadLastOutcome
        case delays
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        procSeq = try c.decodeIfPresent(Int.self, forKey: .procSeq)
        vcID = try c.decodeIfPresent(Int.self, forKey: .vcID)
        mountID = try c.decodeIfPresent(Int.self, forKey: .mountID)
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        snapshotTimestamp = try c.decodeIfPresent(Int.self, forKey: .snapshotTimestamp)
        mountState = try? c.decode(MountState.self, forKey: .mountState)
        mountValidity = try c.decodeIfPresent(IOSInputMountValidity.self, forKey: .mountValidity)
        background = try? c.decode(Background.self, forKey: .background)
        buckets = try c.decodeIfPresent([IOSInputBucket?].self, forKey: .buckets)
        mainThreadHeartbeatLastSec = try c.decodeIfPresent(Int.self, forKey: .mainThreadHeartbeatLastSec)
        mainThreadMaxLagMs = try c.decodeIfPresent(Int.self, forKey: .mainThreadMaxLagMs)
        caretKeyOutcomeCounts = try c.decodeIfPresent([String: Int].self, forKey: .caretKeyOutcomeCounts)
        mountCaretKeyOutcomeCounts = try c.decodeIfPresent([String: Int].self, forKey: .mountCaretKeyOutcomeCounts)
        crossMountTimeline = c.decodeLossyArrayIfPresent(IOSTimelineEvent.self, forKey: .crossMountTimeline)
        frozenHardAnomaly = try? c.decode(IOSFrozenBlackbox.self, forKey: .frozenHardAnomaly)
        frozenSuspectedInsert = try? c.decode(IOSFrozenBlackbox.self, forKey: .frozenSuspectedInsert)
        frozenKeyboardLoss = try? c.decode(IOSFrozenBlackbox.self, forKey: .frozenKeyboardLoss)
        mountCount = try c.decodeIfPresent(Int.self, forKey: .mountCount) ?? 0
        snapshotVersion = try c.decodeIfPresent(Int.self, forKey: .snapshotVersion)
        mountSeq = try c.decodeIfPresent(Int.self, forKey: .mountSeq)
        mountCounts = try c.decodeIfPresent([String: Int].self, forKey: .mountCounts)
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        keyLayoutCount = try c.decodeIfPresent(Int.self, forKey: .keyLayoutCount) ?? 0
        hasFullAccess = try c.decodeIfPresent(Bool.self, forKey: .hasFullAccess) ?? false
        bridgeReady = try c.decodeIfPresent(Bool.self, forKey: .bridgeReady) ?? false
        rustMemoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .rustMemoryEnabled) ?? false
        counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
        hapticMaxMs = try c.decodeIfPresent(Int.self, forKey: .hapticMaxMs) ?? 0
        bridgePressMaxMs = try c.decodeIfPresent(Int.self, forKey: .bridgePressMaxMs) ?? 0
        preloadLastOutcome = (try? c.decode(IOSInputPreloadOutcome.self, forKey: .preloadLastOutcome)) ?? .none
        delays = ((try? c.decode([String: IOSDelayHistogram].self, forKey: .delays)) ?? [:])
            .filter { IOSInputDelay(rawValue: $0.key) != nil }
    }

    func sanitized() -> IOSInputPipelineSnapshot {
        var copy = self
        if let seq = copy.procSeq, seq < 1 || seq > Self.maxProcSeq { copy.procSeq = nil }
        if let ts = copy.snapshotTimestamp, ts < 0 { copy.snapshotTimestamp = nil }
        if let hb = copy.mainThreadHeartbeatLastSec, hb < 0 { copy.mainThreadHeartbeatLastSec = nil }
        let allowedBucketKeys = Set(IOSInputBucketEvent.allCases.map(\.rawValue))
        if let rawBuckets = copy.buckets {
            var clean: [IOSInputBucket?] = Array(repeating: nil, count: Self.bucketCount)
            for item in rawBuckets.prefix(Self.bucketCount) {
                guard var bucket = item, bucket.second >= 0 else { continue }
                bucket.counts = bucket.counts.filter { allowedBucketKeys.contains($0.key) }
                if let boundaries = bucket.boundaries {
                    let filtered = boundaries.filter(\.event.recordsSendBoundary)
                    bucket.boundaries = filtered.isEmpty ? nil : Array(filtered.prefix(64))
                }
                clean[bucket.second % Self.bucketCount] = bucket
            }
            copy.buckets = clean
        }
        if let rawTimeline = copy.crossMountTimeline {
            let valid = rawTimeline.filter(\.isValid)
            copy.crossMountTimeline = valid.isEmpty ? nil : Array(valid.suffix(Self.timelineCapacity))
        }
        copy.frozenHardAnomaly = copy.frozenHardAnomaly?.sanitized()
        copy.frozenSuspectedInsert = copy.frozenSuspectedInsert?.sanitized()
        copy.frozenKeyboardLoss = copy.frozenKeyboardLoss?.sanitized()
        return copy
    }

    private static func isWithinWindow(
        event: IOSTimelineEvent,
        refWallClockSec: Int,
        refUptimeSec: Int,
        windowSec: Int
    ) -> Bool {
        guard event.isValid, refWallClockSec >= 0, refUptimeSec >= 0, windowSec >= 0 else { return false }
        let (wallDelta, wallOverflow) = refWallClockSec.subtractingReportingOverflow(event.wallClockSec)
        if wallOverflow || wallDelta > windowSec { return false }
        if let eventUp = event.uptimeSec, refUptimeSec >= eventUp {
            let (upDelta, upOverflow) = refUptimeSec.subtractingReportingOverflow(eventUp)
            if upOverflow || upDelta > windowSec { return false }
        }
        return true
    }

    mutating func appendTimelineEvent(_ event: IOSTimelineEvent) {
        guard event.isValid else { return }
        var list = crossMountTimeline ?? []
        list.append(event)
        let pruned = Self.pruneTimeline(
            list,
            referenceWallClockSec: event.wallClockSec,
            referenceUptimeSec: event.uptimeSec ?? 0,
            capacity: Self.timelineCapacity
        )
        crossMountTimeline = pruned.isEmpty ? nil : pruned
    }

    static func pruneTimeline(
        _ events: [IOSTimelineEvent],
        referenceWallClockSec: Int,
        referenceUptimeSec: Int,
        capacity: Int = timelineCapacity
    ) -> [IOSTimelineEvent] {
        var filtered = events.filter {
            isWithinWindow(event: $0, refWallClockSec: referenceWallClockSec,
                           refUptimeSec: referenceUptimeSec, windowSec: timelineMaxWindowSeconds)
        }
        // Keep at most the 5 most recent distinct non-zero (procSeq, mountID) pairs across processes.
        struct MountKey: Hashable { let procSeq: Int; let mountID: Int }
        var recentMounts: [MountKey] = []
        for event in filtered.reversed() where event.mountID > 0 {
            let key = MountKey(procSeq: event.procSeq ?? 0, mountID: event.mountID)
            if !recentMounts.contains(key) {
                recentMounts.append(key)
                if recentMounts.count == timelineMaxMounts { break }
            }
        }
        if recentMounts.count == timelineMaxMounts {
            let kept = Set(recentMounts)
            filtered.removeAll { $0.mountID > 0 && !kept.contains(MountKey(procSeq: $0.procSeq ?? 0, mountID: $0.mountID)) }
        }
        if filtered.count > capacity {
            filtered.removeFirst(filtered.count - capacity)
        }
        return filtered
    }

    static func mergeTimelines(
        _ first: [IOSTimelineEvent],
        _ second: [IOSTimelineEvent],
        referenceWallClockSec: Int,
        referenceUptimeSec: Int
    ) -> [IOSTimelineEvent] {
        guard !second.isEmpty else {
            return pruneTimeline(first, referenceWallClockSec: referenceWallClockSec, referenceUptimeSec: referenceUptimeSec)
        }
        // Multiset union keeps all events from `first` plus only excess occurrences from `second`.
        var remainingFromFirst: [IOSTimelineEvent: Int] = [:]
        for event in first { remainingFromFirst[event, default: 0] += 1 }
        var combined: [(order: Int, event: IOSTimelineEvent)] = first.enumerated().map { ($0.offset, $0.element) }
        var nextOrder = combined.count
        for event in second {
            if let count = remainingFromFirst[event], count > 0 {
                remainingFromFirst[event] = count - 1
            } else {
                combined.append((nextOrder, event))
                nextOrder += 1
            }
        }
        combined.sort {
            if $0.event.wallClockSec != $1.event.wallClockSec { return $0.event.wallClockSec < $1.event.wallClockSec }
            let lhsUp = $0.event.uptimeSec ?? 0, rhsUp = $1.event.uptimeSec ?? 0
            if lhsUp != rhsUp { return lhsUp < rhsUp }
            return $0.order < $1.order
        }
        return pruneTimeline(
            combined.map(\.event),
            referenceWallClockSec: referenceWallClockSec,
            referenceUptimeSec: referenceUptimeSec
        )
    }

    static func frozenWindowEvents(
        from timeline: [IOSTimelineEvent],
        triggeredAtSec: Int,
        triggeredUptimeSec: Int
    ) -> [IOSTimelineEvent] {
        let windowed = timeline.filter {
            isWithinWindow(event: $0, refWallClockSec: triggeredAtSec,
                           refUptimeSec: triggeredUptimeSec, windowSec: frozenWindowSeconds)
        }
        return Array(windowed.suffix(frozenMaxEvents))
    }

    mutating func advanceBucket(to second: Int) {
        guard second >= 0 else { return }
        if buckets == nil || buckets?.count != Self.bucketCount {
            buckets = Array(repeating: nil, count: Self.bucketCount)
        }
        let index = second % Self.bucketCount
        guard buckets?[index]?.second != second else { return }
        for slot in 0..<Self.bucketCount {
            if let stored = buckets?[slot] {
                let (diff, overflow) = second.subtractingReportingOverflow(stored.second)
                if stored.second < 0 || overflow || diff >= Self.bucketCount {
                    buckets?[slot] = nil
                }
            }
        }
        buckets?[index] = IOSInputBucket(second: second)
    }

    var recentBuckets: [IOSInputBucket] {
        let recorded = (buckets?.compactMap { $0 } ?? []).filter { $0.second >= 0 }
        guard let last = recorded.map(\.second).max(), last >= 0 else { return [] }
        let (rawStart, overflow) = last.subtractingReportingOverflow(Self.bucketCount - 1)
        let start = overflow ? 0 : max(0, rawStart)
        guard start <= last else { return [] }
        return (start...last).map { second in
            recorded.first { $0.second == second } ?? IOSInputBucket(second: second)
        }
    }

    var mountCount = 0
    var snapshotVersion: Int?
    var mountSeq: Int?
    var mountCounts: [String: Int]?
    var width = 0
    var height = 0
    var keyLayoutCount = 0
    var hasFullAccess = false
    var bridgeReady = false
    var rustMemoryEnabled = false
    var counts: [String: Int] = [:]
    var hapticMaxMs = 0
    var bridgePressMaxMs = 0
    var preloadLastOutcome: IOSInputPreloadOutcome = .none
    /// By `IOSInputDelay`, for the whole process.
    var delays: [String: IOSDelayHistogram] = [:]

    /// The mount that is on the screen, as if it was registered now, and nothing that was counted.
    func startedOver(wallClockSec: Int, uptimeSec: Int) -> IOSInputPipelineSnapshot {
        var new = IOSInputPipelineSnapshot()
        guard mountState == .mounted, let mountID else { return new }
        (new.procSeq, new.vcID, new.mountID, new.pid, new.mountSeq) = (procSeq, vcID, mountID, pid, mountSeq)
        (new.mountState, new.mountValidity, new.background, new.snapshotVersion) = (.mounted, mountValidity, background, snapshotVersion)
        (new.width, new.height, new.keyLayoutCount) = (width, height, keyLayoutCount)
        (new.hasFullAccess, new.bridgeReady, new.rustMemoryEnabled) = (hasFullAccess, bridgeReady, rustMemoryEnabled)
        (new.mountCount, new.mountCounts, new.mountCaretKeyOutcomeCounts) = (1, [:], [:])
        new.buckets = Array(repeating: nil, count: Self.bucketCount)
        new.mainThreadMaxLagMs = 0
        new.appendTimelineEvent(IOSTimelineEvent(wallClockSec: wallClockSec, uptimeSec: uptimeSec, procSeq: procSeq, vcID: vcID ?? 0,
                                                 mountID: mountID, kind: .mounted, isActiveMount: true))
        return new
    }

    var report: String {
        let mountEvents: [(String, IOSInputPipelineEvent)] = [
            ("lastMountHitTest", .hitTestCount),
            ("lastMountHitTestMiss", .hitTestMissCount),
            ("lastMountBegan", .touchesBeganCount),
            ("lastMountCommit", .commitCharCount),
            ("lastMountGridBackspace", .gridBackspace),
            ("lastMountGridShift", .gridShift),
            ("lastMountControlTap", .controlButtonTapCount),
            ("lastMountBridgePress", .bridgePressCount),
            ("lastMountHostInsert", .hostInsertCount),
        ]
        let mountAggregateKeyEvents: [IOSInputPipelineEvent] = [
            .unmarkText, .deleteBackward, .adjustTextPosition,
            .confirmKeyEnter, .confirmChipTap, .directPunctTap, .commitEmptyDraft,
            .touchesCancelledCount, .touchSlidOutCount, .resolveNilCount, .focusWaitCount,
            .keyDroppedCount, .sendKeptCount, .spaceNotSentCount,
        ]
        let mounted = mountCounts.map { counters in
            let counts = mountEvents.map { "\($0.0)=\(counters[$0.1.rawValue, default: 0])" }
            let extra = (mountAggregateKeyEvents + IOSInputPipelineEvent.allCases.filter(\.recordsSendBoundary)).map {
                "\($0.rawValue)=\(counters[$0.rawValue, default: 0])"
            }
            return (counts + extra).joined(separator: " ")
        } ?? "unavailable"
        let counts = IOSInputPipelineEvent.allCases.map { event in
            "\(event.rawValue)=\(self.counts[event.rawValue, default: 0])"
        }.joined(separator: " ")
        let delays = IOSInputDelay.allCases.map {
            "\($0.rawValue) \((self.delays[$0.rawValue] ?? IOSDelayHistogram()).report)"
        }.joined(separator: "\n")
        let timestamp = snapshotTimestamp.map {
            ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval($0)))
        } ?? "unavailable"
        let recent = recentBuckets.map { bucket in
            let counts = IOSInputBucketEvent.allCases.map {
                "\($0.rawValue)=\(bucket.counts[$0.rawValue, default: 0])"
            }.joined(separator: " ")
            var lines = ["mountSec=\(bucket.second) \(counts)"]
            for sample in bucket.boundaries ?? [] {
                let event = sample.event.bucketEvent?.rawValue ?? sample.event.rawValue
                lines.append("boundary mountSec=\(bucket.second) event=\(event) vcID=\(sample.vcID ?? 0) mountID=\(sample.mountID ?? 0) \(sample.validity.report) count=\(sample.count)")
            }
            if let omitted = bucket.omittedBoundaries {
                lines.append("boundary mountSec=\(bucket.second) omitted=\(omitted)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
        let timelineSection: String
        if let timeline = crossMountTimeline, !timeline.isEmpty {
            timelineSection = timeline.map(\.reportLine).joined(separator: "\n")
        } else {
            timelineSection = "none"
        }
        let hardSection = frozenHardAnomaly.map { "frozenHardAnomaly: " + $0.reportLines.joined(separator: "\n") } ?? "frozenHardAnomaly: none"
        let suspectedSection = frozenSuspectedInsert.map { "frozenSuspectedInsert: " + $0.reportLines.joined(separator: "\n") } ?? "frozenSuspectedInsert: none"
        let lossSection = frozenKeyboardLoss.map { "frozenKeyboardLoss: " + $0.reportLines.joined(separator: "\n") } ?? "frozenKeyboardLoss: none"
        let mountCaretOutcomes = mountCaretKeyOutcomeCounts.map { counters in
            IOSCaretKeyOutcome.allCases.map { "\($0.rawValue)=\(counters[$0.rawValue, default: 0])" }.joined(separator: " ")
        } ?? "unavailable"
        let totalCaretOutcomes = IOSCaretKeyOutcome.allCases.map {
            "\($0.rawValue)=\(caretKeyOutcomeCounts?[$0.rawValue, default: 0] ?? 0)"
        }.joined(separator: " ")
        return """
        --- Input Pipeline Diagnostics
        snapshotVersion=\(snapshotVersion ?? 0) mountSeq=\(mountSeq ?? 0) mountCount=\(mountCount) captureBounds=\(width)x\(height) keyLayoutCount=\(keyLayoutCount)
        pid=\(pid ?? 0) vcID=\(vcID ?? 0) mountID=\(mountID ?? mountSeq ?? 0) snapshotTimestamp=\(timestamp) state=\(mountState?.rawValue ?? "unavailable") background=\(background?.rawValue ?? "unavailable") proc=\(procSeq ?? 0)
        mountValidity \(mountValidity?.report ?? "unavailable")
        mainThreadHeartbeatLastSec=\(mainThreadHeartbeatLastSec ?? 0) mainThreadMaxLagMs=\(mainThreadMaxLagMs ?? 0)
        hasFullAccess=\(hasFullAccess) bridgeReady=\(bridgeReady) rustMemoryEnabled=\(rustMemoryEnabled)
        本次掛載 \(mounted)
        程序累計 \(counts)
        本次掛載 caretKeyOutcome \(mountCaretOutcomes)
        程序累計 caretKeyOutcome \(totalCaretOutcomes)
        hapticMaxMs=\(hapticMaxMs) bridgePressMaxMs=\(bridgePressMaxMs) preloadLastOutcome=\(preloadLastOutcome.rawValue)
        \(delays)
        \(recent)
        --- Cross-Mount Timeline (60s / 5 mounts / max 80)
        \(timelineSection)
        --- Frozen Blackbox
        \(hardSection)
        \(suspectedSection)
        \(lossSection)
        """
    }
}
