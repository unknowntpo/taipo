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

/// Current status of the in-process iOS Key2Text CoreML engine.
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
        displayTitle(supportsSoftKeyMix: false)
    }

    public func displayTitle(supportsSoftKeyMix: Bool) -> String {
        switch self {
        case .ready: return supportsSoftKeyMix ? "Key2Text v3 軟鍵就緒" : "Key2Text v2.0 就緒"
        case .loading: return supportsSoftKeyMix ? "Key2Text v3 載入中" : "Key2Text v2.0 載入中"
        case .unloaded: return supportsSoftKeyMix ? "Key2Text v3 待命（懶載入）" : "Key2Text v2.0 待命（懶載入）"
        case .fallback: return "規則備援"
        case .memoryWarning: return "規則備援（記憶體釋放）"
        case .missingModel: return "規則備援（未內建模型）"
        case .disabled: return "規則引擎（已關閉模型）"
        }
    }
}

/// Bundled iOS Key2Text model variant (iOS 1.0.0 ships `v4` exclusively; legacy `v3.1` removed).
public enum IOSKey2TextModelVariant: String, CaseIterable, Equatable, Sendable {
    case v4 = "v4"

    /// Folder inside `TaipoKey2TextCoreML.framework`.
    public var bundledFolderName: String {
        switch self {
        case .v4: return "key2text-v4"
        }
    }

    /// Short tag for the Developer Mode pill.
    public var displayTag: String { rawValue }

    /// Numeric telemetry code (IV29: codes only): 4 for v4; 0 means no model loaded.
    public var telemetryCode: Int {
        switch self {
        case .v4: return 4
        }
    }

    public init?(telemetryCode: Int) {
        switch telemetryCode {
        case 4: self = .v4
        default: return nil
        }
    }

    /// Default and sole shipped iOS Key2Text model variant.
    public static let defaultVariant: IOSKey2TextModelVariant = .v4

    /// Resolves the active variant from bundled models (always `v4` when bundled; `nil` otherwise).
    public static func resolve(stored: IOSKey2TextModelVariant?, bundled: Set<IOSKey2TextModelVariant>) -> IOSKey2TextModelVariant? {
        if let stored, bundled.contains(stored) { return stored }
        if bundled.contains(.v4) { return .v4 }
        return nil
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
    public var supportsSoftKeyMix: Bool
    public var lastSoftKeyCount: Int
    /// Spec 054 Behavior 4: `IOSKey2TextModelVariant.telemetryCode` of the loaded model, `0` when none.
    public var activeVariantCode: Int
    public var updatedAt: TimeInterval

    public init(
        state: IOSKey2TextEngineState = .unloaded,
        lastLatencyMs: Double = 0,
        lastFootprintMB: Double = 0,
        lastBeamSize: Int = 1,
        lastCandidateCount: Int = 0,
        supportsSoftKeyMix: Bool = false,
        lastSoftKeyCount: Int = 0,
        activeVariantCode: Int = 0,
        updatedAt: TimeInterval = 0
    ) {
        self.state = state
        self.lastLatencyMs = lastLatencyMs
        self.lastFootprintMB = lastFootprintMB
        self.lastBeamSize = lastBeamSize
        self.lastCandidateCount = lastCandidateCount
        self.supportsSoftKeyMix = supportsSoftKeyMix
        self.lastSoftKeyCount = max(lastSoftKeyCount, 0)
        self.activeVariantCode = IOSKey2TextModelVariant(telemetryCode: activeVariantCode) == nil ? 0 : activeVariantCode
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

/// Which Taptic feedback a key press should fire.
public enum IOSKeyHapticKind: Equatable, Sendable {
    /// Haptics disabled: silent.
    case none
    /// Regular keys: `.light` impact at intensity 0.55.
    case standardLight
    /// Homing anchor keys F (ㄑ) / J (ㄨ): crisp `.rigid` impact at intensity 0.95.
    case homingRigid
}

/// Physical-keyboard style homing anchors (F / J) for two-thumb touch typing on glass.
/// Stateless and text-free: it only classifies a single pressed key (Spec 037 IV29).
public enum IOSKeyboardHomingKey {
    public static let standardIntensity: Double = 0.55
    public static let homingIntensity: Double = 0.95

    /// `true` only for ASCII `f`, `F`, `j`, `J`.
    public static func isHomingKey(_ character: Character) -> Bool {
        switch character {
        case "f", "F", "j", "J": return true
        default: return false
        }
    }

    /// `true` only when `text` is exactly one homing character.
    public static func isHomingKey(_ text: String) -> Bool {
        guard text.count == 1, let first = text.first else { return false }
        return isHomingKey(first)
    }

    /// Pure haptic selection for a pressed key (`nil` = non-character key such as space or ⌫).
    public static func hapticKind(
        for key: Character?,
        hapticsEnabled: Bool,
        homingHapticsEnabled: Bool
    ) -> IOSKeyHapticKind {
        guard hapticsEnabled else { return .none }
        if homingHapticsEnabled, let key, isHomingKey(key) {
            return .homingRigid
        }
        return .standardLight
    }

    /// `String` convenience: only a single homing character selects `.homingRigid`.
    public static func hapticKind(
        for text: String,
        hapticsEnabled: Bool,
        homingHapticsEnabled: Bool
    ) -> IOSKeyHapticKind {
        hapticKind(
            for: text.count == 1 ? text.first : nil,
            hapticsEnabled: hapticsEnabled,
            homingHapticsEnabled: homingHapticsEnabled
        )
    }
}

/// Throttle for re-reading App Group settings inside the keyboard extension on keystrokes,
/// so Host App toggles apply on the next key press without re-reading defaults on every tap.
public struct IOSSettingsReloadThrottle: Sendable {
    public static let defaultMinInterval: TimeInterval = 0.35

    public let minInterval: TimeInterval
    public private(set) var lastReloadUptime: TimeInterval?

    public init(minInterval: TimeInterval = IOSSettingsReloadThrottle.defaultMinInterval) {
        self.minInterval = minInterval
    }

    /// Returns `true` (and records `now`) when at least `minInterval` passed since the last reload.
    public mutating func shouldReload(now: TimeInterval) -> Bool {
        if let last = lastReloadUptime, now - last < minInterval, now >= last {
            return false
        }
        lastReloadUptime = now
        return true
    }

    /// Records an unconditional reload (appear / status timer) so keystrokes right after it skip.
    public mutating func markReloaded(now: TimeInterval) {
        lastReloadUptime = now
    }
}

/// User settings & numeric-only telemetry stored in `group.com.unknowntpo.taipo.ios`.
public final class IOSKey2TextSettings {
    public enum Keys {
        public static let key2textEnabled = "ios.key2text.enabled"
        public static let key2textBeamSize = "ios.key2text.beamSize"
        public static let hapticsEnabled = "ios.keyboard.hapticsEnabled"
        /// Crisp `.rigid` homing bump + bottom ridge on F (ㄑ) / J (ㄨ) (defaults to `true`).
        public static let homingHapticsEnabled = "ios.keyboard.homingHapticsEnabled"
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
        /// Spec 050 Behavior 10: reveals engineering sections and the keyboard telemetry pill (defaults to `false`).
        public static let developerModeEnabled = "ios.developerModeEnabled"
        /// Developer Mode A/B switch for 2D touch-slip tolerance (Key2Text v3 soft keys; defaults to `true`).
        public static let softKeyMixEnabled = "ios.key2text.softKeyMixEnabled"
        /// Spec 054 Behavior 1: Developer Mode A/B model choice (`IOSKey2TextModelVariant.rawValue`).
        public static let modelVariant = "ios.key2text.modelVariant"
        /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue (defaults to `true`).
        public static let enKey2TextEnabled = "ios.key2text.enKey2TextEnabled"

        public static let telemetryState = "ios.key2text.telemetry.state"
        public static let telemetryLatencyMs = "ios.key2text.telemetry.latencyMs"
        public static let telemetryFootprintMB = "ios.key2text.telemetry.footprintMB"
        public static let telemetryBeamSize = "ios.key2text.telemetry.beamSize"
        public static let telemetryCandidateCount = "ios.key2text.telemetry.candidateCount"
        public static let telemetrySupportsSoftKeyMix = "ios.key2text.telemetry.supportsSoftKeyMix"
        public static let telemetryLastSoftKeyCount = "ios.key2text.telemetry.lastSoftKeyCount"
        public static let telemetryActiveVariantCode = "ios.key2text.telemetry.activeVariantCode"
        public static let telemetryUpdatedAt = "ios.key2text.telemetry.updatedAt"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = IOSAppGroup.defaults) {
        self.defaults = defaults
    }

    /// Enable Key2Text whole-sentence CoreML decoding (defaults to `true`).
    public var key2textEnabled: Bool {
        get { defaults.object(forKey: Keys.key2textEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.key2textEnabled) }
    }

    /// Default-off Developer / Experimental Features mode, controlled by the explicit toggle
    /// at the bottom of iOS Settings (`開發者／實驗功能`).
    public var developerModeEnabled: Bool {
        get { defaults.object(forKey: Keys.developerModeEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.developerModeEnabled) }
    }

    /// 2D touch-slip tolerance: send Top-3 soft keys to a SoftKeyMix-capable Key2Text model (defaults to `true`).
    /// When `false`, the keyboard keeps Key2Text active but sends discrete top-1 keys only.
    public var softKeyMixEnabled: Bool {
        get { defaults.object(forKey: Keys.softKeyMixEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.softKeyMixEnabled) }
    }

    /// Spec 054 Behavior 1: the user's stored A/B choice (`nil` when never chosen or unknown).
    public var storedModelVariant: IOSKey2TextModelVariant? {
        get { defaults.string(forKey: Keys.modelVariant).flatMap(IOSKey2TextModelVariant.init(rawValue:)) }
        set {
            if let newValue {
                defaults.set(newValue.rawValue, forKey: Keys.modelVariant)
            } else {
                defaults.removeObject(forKey: Keys.modelVariant)
            }
        }
    }

    /// Spec 054 Behavior 1: the variant to load given which model folders are bundled.
    public func modelVariant(bundled: Set<IOSKey2TextModelVariant>) -> IOSKey2TextModelVariant? {
        IOSKey2TextModelVariant.resolve(stored: storedModelVariant, bundled: bundled)
    }

    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue (defaults to `true`).
    public var enKey2TextEnabled: Bool {
        get { defaults.object(forKey: Keys.enKey2TextEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.enKey2TextEnabled) }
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

    /// Virtual homing bumps on F (ㄑ) / J (ㄨ): distinct `.rigid` Taptic click + keycap ridge
    /// (defaults to `true`; only effective while `hapticsEnabled` is on for the haptic part).
    public var homingHapticsEnabled: Bool {
        get { defaults.object(forKey: Keys.homingHapticsEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.homingHapticsEnabled) }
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
            supportsSoftKeyMix: defaults.bool(forKey: Keys.telemetrySupportsSoftKeyMix),
            lastSoftKeyCount: max(defaults.integer(forKey: Keys.telemetryLastSoftKeyCount), 0),
            activeVariantCode: defaults.integer(forKey: Keys.telemetryActiveVariantCode),
            updatedAt: defaults.double(forKey: Keys.telemetryUpdatedAt)
        )
    }

    public func writeTelemetry(_ snapshot: IOSKey2TextTelemetry) {
        defaults.set(snapshot.state.rawValue, forKey: Keys.telemetryState)
        defaults.set(snapshot.lastLatencyMs, forKey: Keys.telemetryLatencyMs)
        defaults.set(snapshot.lastFootprintMB, forKey: Keys.telemetryFootprintMB)
        defaults.set(snapshot.lastBeamSize, forKey: Keys.telemetryBeamSize)
        defaults.set(snapshot.lastCandidateCount, forKey: Keys.telemetryCandidateCount)
        defaults.set(snapshot.supportsSoftKeyMix, forKey: Keys.telemetrySupportsSoftKeyMix)
        defaults.set(max(snapshot.lastSoftKeyCount, 0), forKey: Keys.telemetryLastSoftKeyCount)
        defaults.set(snapshot.activeVariantCode, forKey: Keys.telemetryActiveVariantCode)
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
