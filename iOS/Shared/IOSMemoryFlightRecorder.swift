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

    static let fieldCount = 16

    var encoded: [Int] {
        func t(_ v: Double) -> Int { v.isFinite ? Int((max(v, 0) * 10).rounded()) : 0 }
        return [time, pid, event.rawValue,
                t(snapshot.physFootprintMB), t(snapshot.peakMB), t(snapshot.internalMB),
                t(snapshot.externalMB), t(snapshot.compressedMB), t(snapshot.reusableMB),
                t(snapshot.residentMB),
                liveVC, totalVCInits, liveModels, totalDecodes, modelLoaded ? 1 : 0, beamSize]
    }

    init(time: Int, pid: Int, event: IOSMemoryEvent, snapshot: IOSMemorySnapshot, liveVC: Int,
         totalVCInits: Int, liveModels: Int, totalDecodes: Int, modelLoaded: Bool, beamSize: Int) {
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
        guard v.count == Self.fieldCount, let event = IOSMemoryEvent(rawValue: v[2]) else { return nil }
        func mb(_ x: Int) -> Double { Double(x) / 10 }
        self.init(time: v[0], pid: v[1], event: event,
                  snapshot: IOSMemorySnapshot(physFootprintMB: mb(v[3]), peakMB: mb(v[4]),
                                              internalMB: mb(v[5]), externalMB: mb(v[6]),
                                              compressedMB: mb(v[7]), reusableMB: mb(v[8]),
                                              residentMB: mb(v[9])),
                  liveVC: v[10], totalVCInits: v[11], liveModels: v[12], totalDecodes: v[13],
                  modelLoaded: v[14] != 0, beamSize: v[15])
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
    /// Spec 053 Behavior 3: decodes are recorded every 5th, on a >= 4 MB jump, or on a new peak.
    public static let decodeStride = 5
    public static let decodeJumpMB = 4.0

    public static var defaultFileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)?
            .appendingPathComponent(fileName)
    }

    /// The keyboard extension's recorder. Inactive until `activate(state:)`.
    public static let shared = IOSMemoryFlightRecorder(
        fileURL: defaultFileURL,
        isEnabled: { IOSKey2TextSettings().developerModeEnabled }
    )

    private let fileURL: URL?
    private let isEnabled: () -> Bool
    private let sampler: () -> IOSMemorySnapshot?
    private let pid: Int
    private let now: () -> Int
    private let lock = NSLock()

    private var active = false
    /// Spec 058 SB27: while the keyboard serves a Secure Input field nothing is written (not even timings).
    /// Starts `true`: a cold keyboard is silent until the controller in front confirms a normal field.
    private var secureInputActive = true
    private var state: () -> (modelLoaded: Bool, beamSize: Int) = { (false, 1) }
    private var liveVC = 0
    private var totalVCInits = 0
    private var liveModels = 0
    private var totalDecodes = 0
    private var lastRecordedPhysMB = 0.0
    private var maxRecordedPhysMB = 0.0
    /// Disk writes this process performed (tests).
    public private(set) var writeCount = 0

    public init(fileURL: URL?,
                isEnabled: @escaping () -> Bool,
                sampler: @escaping () -> IOSMemorySnapshot? = IOSMemorySnapshot.current,
                pid: Int = Int(getpid()),
                now: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
        self.fileURL = fileURL
        self.isEnabled = isEnabled
        self.sampler = sampler
        self.pid = pid
        self.now = now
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
    public func viewControllerDidInit(record recordRow: Bool = true) {
        lock.withLock { liveVC += 1; totalVCInits += 1 }
        if recordRow { record(.vcInit) }
    }

    public func viewControllerDidDeinit() {
        lock.withLock { liveVC -= 1 }
        record(.vcDeinit)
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
    public func record(_ event: IOSMemoryEvent) {
        guard isRecording, let snapshot = sampler() else { return }
        write(event, snapshot: snapshot)
    }

    private var isRecording: Bool {
        lock.withLock { active && !secureInputActive } && fileURL != nil && isEnabled()
    }

    /// Spec 058 SB27: `true` suppresses every write until set back to `false`. It takes the write lock, so once
    /// it returns with `true`, no write that sampled before the call can still reach the file.
    public func setSecureInputActive(_ secure: Bool) {
        lock.withLock { secureInputActive = secure }
    }

    /// Spec 058 SB27: the current silence flag (tests).
    public var isSecureInputActiveForTesting: Bool { lock.withLock { secureInputActive } }

    private func write(_ event: IOSMemoryEvent, snapshot: IOSMemorySnapshot) {
        guard let fileURL else { return }
        let (loaded, beam) = lock.withLock { state }()
        lock.withLock {
            // Spec 058 SB27: checked again under the write lock; the field can change while sampling.
            guard active, !secureInputActive else { return }
            let entry = IOSMemoryFlightEntry(
                time: now(), pid: pid, event: event, snapshot: snapshot,
                liveVC: liveVC, totalVCInits: totalVCInits, liveModels: liveModels,
                totalDecodes: totalDecodes, modelLoaded: loaded, beamSize: beam)
            var rows = Self.readEncodedRows(fileURL)
            rows.append(entry.encoded)
            if rows.count > Self.capacity { rows.removeFirst(rows.count - Self.capacity) }
            let text = rows.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }
                .joined(separator: "\n") + "\n"
            do {
                try Data(text.utf8).write(to: fileURL, options: .atomic)
                writeCount += 1
                lastRecordedPhysMB = snapshot.physFootprintMB
                maxRecordedPhysMB = max(maxRecordedPhysMB, snapshot.physFootprintMB)
            } catch {}
        }
    }

    // MARK: Reading, clearing, report (host app)

    public func entries() -> [IOSMemoryFlightEntry] {
        guard let fileURL else { return [] }
        return lock.withLock { Self.readEncodedRows(fileURL).compactMap(IOSMemoryFlightEntry.init(encoded:)) }
    }

    public func clear() {
        guard let fileURL else { return }
        lock.withLock { try? FileManager.default.removeItem(at: fileURL) }
    }

    private static func readEncodedRows(_ url: URL) -> [[Int]] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [NSNumber],
                  row.count == IOSMemoryFlightEntry.fieldCount else { return nil }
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
            case .vcInit, .vcDeinit, .modelLoad, .modelUnload, .memoryWarning: continue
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
        return String(format: "%@ %6d %-9@ %5.1f %5.1f %5.1f %5.1f %5.1f %3d/%-3d %3d %5d %2d %d",
                      time as NSString, e.pid, e.event.tag as NSString, s.physFootprintMB, s.peakMB, s.internalMB,
                      s.externalMB, s.compressedMB, e.liveVC, e.totalVCInits, e.liveModels,
                      e.totalDecodes, e.modelLoaded ? 1 : 0, e.beamSize)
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
