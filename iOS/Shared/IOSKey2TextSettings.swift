import Darwin
import Foundation
import TaipoIME

/// Shared App Group identifier and defaults used by both the host app and the keyboard extension.
public enum IOSAppGroup {
    public static let id = "group.com.unknowntpo.taipo.ios"

    public static var defaults: UserDefaults {
        UserDefaults(suiteName: id) ?? .standard
    }
}

/// Current status of the in-process iOS Key2Text v2.0 CoreML engine.
/// Privacy invariant (Spec 037 IV29): enum codes only, never typed or converted text.
public enum IOSKey2TextEngineState: String, Sendable, Equatable {
    case unloaded
    case loading
    case ready
    case fallback
    case memoryWarning = "memory_warning"
    case missingModel = "missing_model"
    case disabled

    public var displayTitle: String {
        switch self {
        case .ready: return "Key2Text v2.0 就緒"
        case .loading: return "Key2Text v2.0 載入中"
        case .unloaded: return "Key2Text v2.0 待命（懶載入）"
        case .fallback: return "規則備援"
        case .memoryWarning: return "規則備援（記憶體釋放）"
        case .missingModel: return "規則備援（未內建模型）"
        case .disabled: return "規則引擎（已關閉模型）"
        }
    }
}

/// Numeric-only telemetry snapshot shared from the keyboard extension to the host app via App Group.
/// Strictly preserves Spec 037 IV29: contains ONLY status codes, counts, latencies, and MB.
public struct IOSKey2TextTelemetry: Equatable, Sendable {
    public var state: IOSKey2TextEngineState
    public var lastLatencyMs: Double
    public var lastFootprintMB: Double
    public var lastBeamSize: Int
    public var lastCandidateCount: Int
    public var updatedAt: TimeInterval

    public init(
        state: IOSKey2TextEngineState = .unloaded,
        lastLatencyMs: Double = 0,
        lastFootprintMB: Double = 0,
        lastBeamSize: Int = 1,
        lastCandidateCount: Int = 0,
        updatedAt: TimeInterval = 0
    ) {
        self.state = state
        self.lastLatencyMs = lastLatencyMs
        self.lastFootprintMB = lastFootprintMB
        self.lastBeamSize = lastBeamSize
        self.lastCandidateCount = lastCandidateCount
        self.updatedAt = updatedAt
    }
}

/// Keycap visual legend mode for A/B comparison on the iOS Gboard Taiwan Zhuyin board (Item #136).
public enum IOSKeycapLegendMode: String, CaseIterable, Equatable, Sendable {
    /// Static high-contrast dual-color keycaps (white Zhuyin + sky-blue uppercase English, zero flicker).
    case staticDualColor = "static_dual_color"
    /// Dynamic Scheme B auto-enlarge English protagonist during continuous English typing.
    case dynamicAutoSwap = "dynamic_auto_swap"

    public var displayTitle: String {
        switch self {
        case .staticDualColor: return "靜態雙色高對比（零閃爍，推薦）"
        case .dynamicAutoSwap: return "動態放大英文（自動切換主角）"
        }
    }
}

/// User settings & numeric-only telemetry stored in `group.com.unknowntpo.taipo.ios`.
public final class IOSKey2TextSettings {
    public enum Keys {
        public static let key2textEnabled = "ios.key2text.enabled"
        public static let key2textBeamSize = "ios.key2text.beamSize"
        public static let hapticsEnabled = "ios.keyboard.hapticsEnabled"
        public static let keycapLegendMode = "ios.keyboard.keycapLegendMode"
        public static let invisibleTouchEnabled = "ios.keyboard.invisibleTouchEnabled"
        /// Strictly numeric counter of invisible touch-target rescues (Spec 037 IV29: zero text/keys).
        public static let invisibleTouchRescueCount = "ios.keyboard.invisibleTouchRescueCount"
        /// Tier 1 two-thumb EWMA grip-offset calibration toggle (defaults to `true`).
        public static let gripCalibrationEnabled = "ios.keyboard.gripCalibrationEnabled"
        /// Strictly numeric Tier 1 two-thumb grip-offset snapshot (4 Doubles + 2 Ints, zero text).
        public static let gripCalibrationLeftDx = "ios.keyboard.gripCalibration.leftDx"
        public static let gripCalibrationLeftDy = "ios.keyboard.gripCalibration.leftDy"
        public static let gripCalibrationRightDx = "ios.keyboard.gripCalibration.rightDx"
        public static let gripCalibrationRightDy = "ios.keyboard.gripCalibration.rightDy"
        public static let gripCalibrationLeftCount = "ios.keyboard.gripCalibration.leftCount"
        public static let gripCalibrationRightCount = "ios.keyboard.gripCalibration.rightCount"
        public static let gripCalibrationResetGeneration = "ios.keyboard.gripCalibration.resetGeneration"

        public static let telemetryState = "ios.key2text.telemetry.state"
        public static let telemetryLatencyMs = "ios.key2text.telemetry.latencyMs"
        public static let telemetryFootprintMB = "ios.key2text.telemetry.footprintMB"
        public static let telemetryBeamSize = "ios.key2text.telemetry.beamSize"
        public static let telemetryCandidateCount = "ios.key2text.telemetry.candidateCount"
        public static let telemetryUpdatedAt = "ios.key2text.telemetry.updatedAt"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = IOSAppGroup.defaults) {
        self.defaults = defaults
    }

    /// Enable Key2Text v2.0 whole-sentence CoreML decoding (defaults to `true`).
    public var key2textEnabled: Bool {
        get { defaults.object(forKey: Keys.key2textEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.key2textEnabled) }
    }

    /// Beam search width on iOS: `1` (Greedy, default, ~22.5 MiB peak) or `2` (opt-in).
    public var key2textBeamSize: Int {
        get {
            let stored = defaults.object(forKey: Keys.key2textBeamSize) as? Int ?? 1
            return min(max(stored, 1), 2)
        }
        set {
            defaults.set(min(max(newValue, 1), 2), forKey: Keys.key2textBeamSize)
        }
    }

    /// Tactile key haptic feedback (defaults to `true`).
    public var hapticsEnabled: Bool {
        get { defaults.object(forKey: Keys.hapticsEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.hapticsEnabled) }
    }

    /// Keycap visual legend A/B mode (defaults to `.staticDualColor`: zero flicker).
    public var keycapLegendMode: IOSKeycapLegendMode {
        get {
            guard let raw = defaults.string(forKey: Keys.keycapLegendMode),
                  let mode = IOSKeycapLegendMode(rawValue: raw) else {
                return .staticDualColor
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.keycapLegendMode)
        }
    }

    /// Spatial-LM invisible bilingual touch-target resizing (defaults to `true`).
    public var invisibleTouchEnabled: Bool {
        get { defaults.object(forKey: Keys.invisibleTouchEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.invisibleTouchEnabled) }
    }

    /// Strictly numeric counter of border/gap touch adaptations (Spec 037 IV29: zero text logged).
    public var invisibleTouchRescueCount: Int {
        get { max(defaults.integer(forKey: Keys.invisibleTouchRescueCount), 0) }
        set { defaults.set(max(newValue, 0), forKey: Keys.invisibleTouchRescueCount) }
    }

    @discardableResult
    public func incrementInvisibleTouchRescueCount() -> Int {
        let next = invisibleTouchRescueCount + 1
        invisibleTouchRescueCount = next
        return next
    }

    public func resetInvisibleTouchRescueCount() {
        invisibleTouchRescueCount = 0
    }

    /// Tier 1 two-thumb EWMA grip-offset calibration toggle (defaults to `true`).
    public var gripCalibrationEnabled: Bool {
        get { defaults.object(forKey: Keys.gripCalibrationEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.gripCalibrationEnabled) }
    }

    /// Monotonic counter incremented by `resetGripCalibration()` so a live keyboard extension
    /// recognizes an external reset and never overwrites it with stale in-memory offsets.
    public var gripCalibrationResetGeneration: Int {
        max(defaults.integer(forKey: Keys.gripCalibrationResetGeneration), 0)
    }

    /// Reads the numeric-only Tier 1 grip-offset snapshot (4 relative `Double`s + 2 `Int` counts).
    public func readGripCalibrationSnapshot() -> TouchOffsetCalibrator.Snapshot {
        TouchOffsetCalibrator.Snapshot(
            leftDx: defaults.double(forKey: Keys.gripCalibrationLeftDx),
            leftDy: defaults.double(forKey: Keys.gripCalibrationLeftDy),
            rightDx: defaults.double(forKey: Keys.gripCalibrationRightDx),
            rightDy: defaults.double(forKey: Keys.gripCalibrationRightDy),
            leftCount: defaults.integer(forKey: Keys.gripCalibrationLeftCount),
            rightCount: defaults.integer(forKey: Keys.gripCalibrationRightCount)
        ).sanitized()
    }

    /// Persists ONLY the 4 relative `Double` offsets + 2 `Int` counts (zero user text).
    public func writeGripCalibrationSnapshot(_ snapshot: TouchOffsetCalibrator.Snapshot) {
        let clean = snapshot.sanitized()
        defaults.set(clean.leftDx, forKey: Keys.gripCalibrationLeftDx)
        defaults.set(clean.leftDy, forKey: Keys.gripCalibrationLeftDy)
        defaults.set(clean.rightDx, forKey: Keys.gripCalibrationRightDx)
        defaults.set(clean.rightDy, forKey: Keys.gripCalibrationRightDy)
        defaults.set(clean.leftCount, forKey: Keys.gripCalibrationLeftCount)
        defaults.set(clean.rightCount, forKey: Keys.gripCalibrationRightCount)
    }

    /// Resets both thumb calibration offsets & counts to zero and bumps the reset generation.
    public func resetGripCalibration() {
        writeGripCalibrationSnapshot(.zero)
        defaults.set(gripCalibrationResetGeneration + 1, forKey: Keys.gripCalibrationResetGeneration)
    }

    public func readTelemetry() -> IOSKey2TextTelemetry {
        let rawState = defaults.string(forKey: Keys.telemetryState) ?? IOSKey2TextEngineState.unloaded.rawValue
        let state = IOSKey2TextEngineState(rawValue: rawState) ?? .unloaded
        let beam = defaults.object(forKey: Keys.telemetryBeamSize) as? Int ?? key2textBeamSize
        return IOSKey2TextTelemetry(
            state: state,
            lastLatencyMs: defaults.double(forKey: Keys.telemetryLatencyMs),
            lastFootprintMB: defaults.double(forKey: Keys.telemetryFootprintMB),
            lastBeamSize: min(max(beam, 1), 2),
            lastCandidateCount: defaults.integer(forKey: Keys.telemetryCandidateCount),
            updatedAt: defaults.double(forKey: Keys.telemetryUpdatedAt)
        )
    }

    public func writeTelemetry(_ snapshot: IOSKey2TextTelemetry) {
        defaults.set(snapshot.state.rawValue, forKey: Keys.telemetryState)
        defaults.set(snapshot.lastLatencyMs, forKey: Keys.telemetryLatencyMs)
        defaults.set(snapshot.lastFootprintMB, forKey: Keys.telemetryFootprintMB)
        defaults.set(snapshot.lastBeamSize, forKey: Keys.telemetryBeamSize)
        defaults.set(snapshot.lastCandidateCount, forKey: Keys.telemetryCandidateCount)
        defaults.set(snapshot.updatedAt, forKey: Keys.telemetryUpdatedAt)
    }
}

/// Current process `phys_footprint` in MiB (1024^2 bytes) for iOS memory safety telemetry (IV29).
public func iosPhysFootprintMiB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / (1024.0 * 1024.0) : -1
}

/// Current process `phys_footprint` in decimal MB (10^6 bytes), matching Spec 037 IV29 display.
public func iosPhysFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1e6 : -1
}
