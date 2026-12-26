import Darwin
import Foundation
import TaipoIME

/// Shared App Group identifier and defaults used by both the host app and the keyboard extension.
public enum IOSAppGroup {
    public static let id = "group.com.unknowntpo.taipo.ios"

    public static var defaults: UserDefaults {
        defaultsForTesting ?? UserDefaults(suiteName: id) ?? .standard
    }
    /// Unit-test seam: the settings of the whole process, away from those of the App Group.
    static var defaultsForTesting: UserDefaults?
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
        displayTitle(variant: nil)
    }

    public func displayTitle(variant: IOSKey2TextModelVariant?) -> String {
        let model = variant.map { "Key2Text \($0.displayTag)" } ?? "Key2Text"
        switch self {
        case .ready: return "\(model) 就緒"
        case .loading: return "\(model) 載入中…"
        case .unloaded: return "\(model) 待命（懶載入）"
        case .fallback: return "規則備援"
        case .memoryWarning: return "規則備援（記憶體釋放）"
        case .missingModel: return "規則備援（未內建模型）"
        case .disabled: return "規則引擎（已關閉模型）"
        }
    }
}

/// A Key2Text model the iPhone app can bundle, in the order of 「整句模型版本」 (Spec 054 Behavior 15–17).
public enum IOSKey2TextModelVariant: String, CaseIterable, Equatable, Sendable {
    /// Clean-Room v2p9a-30k, the default. A stored "v2p5-30k", "v2p6-30k", "v2p7-30k" or "l2c" (earlier
    /// builds) reads as unset.
    case v2p9a = "v2p9a-30k"
    /// Key2Text v4.2, the fallback for whoever chose it. `rawValue` stays `v4`: the stored setting, the folder name and
    /// the telemetry code depend on it.
    case v4 = "v4"
    /// Temporary TestFlight experiment: Key2Text v5, bundled only when the archive is built with
    /// `TAIPO_BUNDLE_V5_EXP=1`. Default builds have no `key2text-v5` folder, so it never resolves.
    case v5 = "v5"

    /// The model for everyone who did not choose another one.
    public static let defaultVariant: IOSKey2TextModelVariant = .v2p9a

    /// Folder inside `TaipoKey2TextCoreML.framework`.
    public var bundledFolderName: String {
        switch self {
        case .v2p9a: return "key2text-v2p9a-30k"
        case .v4: return "key2text-v4"
        case .v5: return "key2text-v5"
        }
    }

    /// Short tag for the usage line of the keyboard, 「引擎狀態」 and Touch Profiling reports.
    public var displayTag: String {
        switch self {
        case .v2p9a: return "Clean-Room v2p9a-30k"
        case .v4: return "v4.2"
        case .v5: return "v5"
        }
    }

    /// The option in 「整句模型版本」.
    public var optionTitle: String {
        if self == .defaultVariant { return "\(displayTag)（預設）" }
        return self == .v4 ? "\(displayTag)（備援）" : "\(displayTag)（實驗）"
    }

    /// Spec 054 Behavior 18: the English board sends its letters through this model.
    public var correctsEnglish: Bool { self != .v5 }

    /// Numeric telemetry code (IV29: codes only); 0 means no model loaded. 6 was build 27's L2C,
    /// 7 v2p5-30k, 8 v2p6-30k, 9 v2p7-30k.
    public var telemetryCode: Int {
        switch self {
        case .v2p9a: return 10
        case .v4: return 4
        case .v5: return 5
        }
    }

    public init?(telemetryCode: Int) {
        guard let variant = Self.allCases.first(where: { $0.telemetryCode == telemetryCode }) else { return nil }
        self = variant
    }

    /// Spec 054 Behavior 15: the stored choice when this build has it, else the default model. `nil` when the default is
    /// not bundled either: another model never takes its place unnoticed.
    public static func resolve(stored: IOSKey2TextModelVariant?, bundled: Set<IOSKey2TextModelVariant>) -> IOSKey2TextModelVariant? {
        if let stored, bundled.contains(stored) { return stored }
        return bundled.contains(defaultVariant) ? defaultVariant : nil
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

/// Temporary experiment (TestFlight 1.0.1): color of the small English letter on Zhuyin keycaps.
public enum IOSEnglishLegendStyle: String, CaseIterable, Equatable, Sendable {
    /// Spec 061 KC2 (default): system blue at regular weight, no shadow (`KeyboardColorTokens.englishBlue`);
    /// Increased Contrast switches to a value ≥ 4.5:1 on the keycap.
    case systemBlue = "system_blue"
    /// Neutral gray: white 56 % on dark, `#4B5563` 68 % on light.
    case neutralGray = "neutral_gray"
    /// Fainter gray for testers who want the Zhuyin symbol to dominate.
    case faintGray = "faint_gray"
    /// No English letter on Zhuyin keycaps.
    case zhuyinOnly = "zhuyin_only"
    /// The iOS 1.0.0 sky blue (`#7CC4FF` dark / `#1A6FE0` light).
    case originalBlue = "original_blue"

    public static let `default`: IOSEnglishLegendStyle = .systemBlue

    public var displayTitle: String {
        switch self {
        case .systemBlue: return "系統藍（預設）"
        case .neutralGray: return "中性灰"
        case .faintGray: return "極淡灰"
        case .zhuyinOnly: return "純注音"
        case .originalBlue: return "原版藍"
        }
    }

    /// Opacity of the gray legend: white on dark, `#4B5563` on light. Increased Contrast
    /// (`colorSchemeContrast == .increased`) deepens it. `nil` for `zhuyinOnly` (hidden) and the
    /// blue styles (not gray).
    public func grayOpacity(dark: Bool, increasedContrast: Bool) -> Double? {
        switch self {
        case .neutralGray:
            return dark ? (increasedContrast ? 0.80 : 0.56) : (increasedContrast ? 0.92 : 0.68)
        case .faintGray:
            return dark ? (increasedContrast ? 0.60 : 0.38) : (increasedContrast ? 0.75 : 0.45)
        case .systemBlue, .zhuyinOnly, .originalBlue:
            return nil
        }
    }

    public var showsEnglishLetter: Bool { self != .zhuyinOnly }
}

/// Temporary experiment (TestFlight 1.0.1): how Zhuyin Rows 2 and 3 sit under Row 1.
public enum IOSZhuyinLayoutAlignment: String, CaseIterable, Equatable, Sendable {
    /// Rows 2 and 3 inset by half a column pitch, as Apple's Zhuyin keyboard draws them.
    case standard
    /// Every row starts at column 0, so each Dachen column (ㄅㄆㄇㄈ …) is one straight line.
    case grid

    public var displayTitle: String {
        switch self {
        case .standard: return "標準錯位"
        case .grid: return "Grid 對齊直列"
        }
    }

    /// Leading inset of Rows 2 and 3, in column pitches.
    public var rowInsetPitchFraction: Double {
        switch self {
        case .standard: return GboardZhuyinGeometry.row2LeadingPitchFraction
        case .grid: return 0
        }
    }
}

/// Physical-keyboard style homing anchors (F / J) for two-thumb touch typing on glass.
/// Stateless and text-free: it only classifies a single pressed key (Spec 037 IV29).
public enum IOSKeyboardHomingKey {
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
        /// Homing feedback and bottom ridge on F (ㄑ) / J (ㄨ) (defaults to `true`).
        public static let homingHapticsEnabled = "ios.keyboard.homingHapticsEnabled"
        public static let keyHapticPreset = "ios.keyboard.keyHapticTrial"
        public static let keycapLegendMode = "ios.keyboard.keycapLegendMode"
        public static let englishLegendStyle = "ios.keyboard.englishLegendStyle"
        public static let zhuyinLayoutAlignment = "ios.keyboard.zhuyinLayoutAlignment"
        /// Spec 061 GL1–GL3: spacebar cursor-glide developer trial flags (idle only).
        public static let glideSpeedMode = "ios.keyboard.glide.speedMode"
        public static let glideHapticStyle = "ios.keyboard.glide.hapticStyle"
        public static let glideHapticCooldown = "ios.keyboard.glide.hapticCooldown"
        // Retired 2026-12-22 (Spec 061 GL4 / Spec 072 withdrawn): `ios.keyboard.glide.composingBehavior`
        // and `ios.keyboard.spacebarFlickDistance` are no longer read; legacy values on disk are ignored.
        /// Retired by Spec 059 PL1 (the rule-based border rewrite is gone): never read, removed by a reset.
        public static let invisibleTouchEnabled = "ios.keyboard.invisibleTouchEnabled"
        public static let invisibleTouchRescueCount = "ios.keyboard.invisibleTouchRescueCount"
        /// Tier 1 two-thumb EWMA grip-offset calibration toggle (defaults to `true`).
        public static let gripCalibrationEnabled = "ios.keyboard.gripCalibrationEnabled"
        /// Spec 058 SB32: the two-zone snapshot and the reset generation it was written under, as ONE JSON value
        /// (`{"generation", "snapshot"}`; 4 Doubles + 2 Ints, zero text). One `set` writes it whole.
        public static let gripCalibrationRecord = "ios.keyboard.gripCalibration.record"
        /// Before `gripCalibrationRecord`: the same 4 Doubles + 2 Ints as separate keys (read only when no record
        /// exists; cleared by a reset).
        public static let gripCalibrationLeftDx = "ios.keyboard.gripCalibration.leftDx"
        public static let gripCalibrationLeftDy = "ios.keyboard.gripCalibration.leftDy"
        public static let gripCalibrationRightDx = "ios.keyboard.gripCalibration.rightDx"
        public static let gripCalibrationRightDy = "ios.keyboard.gripCalibration.rightDy"
        public static let gripCalibrationLeftCount = "ios.keyboard.gripCalibration.leftCount"
        public static let gripCalibrationRightCount = "ios.keyboard.gripCalibration.rightCount"
        public static let gripCalibrationResetGeneration = "ios.keyboard.gripCalibration.resetGeneration"
        /// Spec 058 SB27: `SpatialCalibrationVariant.rawValue` of the trial switch (defaults to `twoZone`).
        public static let spatialCalibrationVariant = "ios.keyboard.spatialCalibration.variant"
        /// Spec 058 SB27/SB32: `HierarchicalSpatialCalibrator.persistedData()` bytes and their reset generation as
        /// ONE JSON value (`{"generation", "data"}`; numbers, no text).
        public static let hierarchicalCalibrationRecord = "ios.keyboard.spatialCalibration.hierarchicalRecord"
        /// Spec 058 SB28/SB32: numeric-only trial telemetry (counts; rates are derived) and its reset generation
        /// as ONE JSON value (`{"generation", "variant", "taps", "backspaces", "divergences"}`).
        public static let spatialTelemetryRecord = "ios.keyboard.spatialCalibration.telemetryRecord"
        /// Earlier unshipped split keys of the HSB data and trial telemetry: never read, removed by a reset.
        public static let hierarchicalCalibrationData = "ios.keyboard.spatialCalibration.hierarchicalData"
        public static let spatialTelemetryVariant = "ios.keyboard.spatialCalibration.telemetry.variant"
        public static let spatialTelemetryTaps = "ios.keyboard.spatialCalibration.telemetry.taps"
        public static let spatialTelemetryBackspaces = "ios.keyboard.spatialCalibration.telemetry.backspaces"
        public static let spatialTelemetryDivergences = "ios.keyboard.spatialCalibration.telemetry.divergences"
        /// Earlier split generation stamps. Only `gripCalibrationDataGeneration` is still read, for split two-zone
        /// keys (a missing stamp there means data from before Spec 058, which stays valid).
        public static let gripCalibrationDataGeneration = "ios.keyboard.gripCalibration.dataGeneration"
        public static let hierarchicalCalibrationGeneration = "ios.keyboard.spatialCalibration.hierarchicalData.generation"
        public static let spatialTelemetryGeneration = "ios.keyboard.spatialCalibration.telemetry.generation"
        /// Spec 050 Behavior 10: reveals engineering sections and the keyboard telemetry pill (defaults to `false`).
        public static let opaqueKeyboardCompatibility = "ios.opaqueKeyboardCompatibility"
        public static let developerModeEnabled = "ios.developerModeEnabled"
        /// Spec 063 US1: the model name and the usage on the spacebar (defaults to `false`).
        public static let keyboardUsageShown = "ios.keyboard.usageShown"
        /// Developer Mode A/B switch for 2D touch-slip tolerance (Key2Text v3 soft keys; defaults to `true`).
        public static let softKeyMixEnabled = "ios.key2text.softKeyMixEnabled"
        /// Spec 054 Behavior 15: the model chosen in 「開發者選項」 (`IOSKey2TextModelVariant.rawValue`).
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

    /// Spec 063 US1: the model name and the usage on the spacebar, the switch in 「開發者選項」 (defaults to `false`).
    public var keyboardUsageShown: Bool {
        get { defaults.object(forKey: Keys.keyboardUsageShown) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.keyboardUsageShown) }
    }

    /// Single shared default for 1.1 opaque keyboard background, read by both the host app and keyboard extension.
    public static let defaultOpaqueKeyboardCompatibility = true

    /// Opaque keyboard background (1.1 default ON; user may switch back to transparent), read when the keyboard next mounts.
    public var opaqueKeyboardCompatibility: Bool {
        get { defaults.object(forKey: Keys.opaqueKeyboardCompatibility) as? Bool ?? Self.defaultOpaqueKeyboardCompatibility }
        set { defaults.set(newValue, forKey: Keys.opaqueKeyboardCompatibility) }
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

    /// Spec 054 Behavior 15: the model the user chose (`nil` when never chosen or unknown).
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

    /// Spec 054 Behavior 15: the variant to load given which model folders are bundled.
    public func modelVariant(bundled: Set<IOSKey2TextModelVariant>) -> IOSKey2TextModelVariant? {
        IOSKey2TextModelVariant.resolve(stored: storedModelVariant, bundled: bundled)
    }

    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue (defaults to `true`).
    public var enKey2TextEnabled: Bool {
        get { defaults.object(forKey: Keys.enKey2TextEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.enKey2TextEnabled) }
    }

    /// Default pause-time beam width: `2` (sequential batch=1 steps, no `SharedDecoderStepB4`),
    /// so the sentence candidate row shows the model's top 2. Commit paths stay at beam 1.
    public static let defaultBeamSize = 2

    /// Beam search width for the pause-time (async) decode on iOS: `2` (default) or `1` (Greedy).
    public var key2textBeamSize: Int {
        get {
            let stored = defaults.object(forKey: Keys.key2textBeamSize) as? Int ?? Self.defaultBeamSize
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

    /// Virtual homing bumps on F (ㄑ) / J (ㄨ): distinct feedback and a keycap ridge
    /// (defaults to `true`; only effective while `hapticsEnabled` is on for the haptic part).
    public var homingHapticsEnabled: Bool {
        get { defaults.object(forKey: Keys.homingHapticsEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.homingHapticsEnabled) }
    }

    public var keyHapticPreset: IOSKeyHapticPreset {
        get {
            let stored = defaults.dictionary(forKey: Keys.keyHapticPreset)
            return (stored?["preset"] as? String).flatMap(IOSKeyHapticPreset.init(rawValue:)) ?? .defaultPreset
        }
        set { defaults.set(["preset": newValue.rawValue], forKey: Keys.keyHapticPreset) }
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

    /// Temporary experiment: English letter color on Zhuyin keycaps (defaults to `.neutralGray`).
    public var englishLegendStyle: IOSEnglishLegendStyle {
        get { defaults.string(forKey: Keys.englishLegendStyle).flatMap(IOSEnglishLegendStyle.init(rawValue:)) ?? .default }
        set { defaults.set(newValue.rawValue, forKey: Keys.englishLegendStyle) }
    }

    /// Temporary experiment: Zhuyin row alignment (defaults to `.standard`).
    /// Spec 061 GL1: spacebar glide speed (defaults to `accelerated`).
    public var glideSpeedMode: SpacebarGlideSpeedMode {
        get { defaults.string(forKey: Keys.glideSpeedMode).flatMap(SpacebarGlideSpeedMode.init(rawValue:)) ?? .defaultMode }
        set { defaults.set(newValue.rawValue, forKey: Keys.glideSpeedMode) }
    }

    /// Spec 061 GL2: the haptic for each glide step (defaults to `mediumFirm`).
    public var glideHapticStyle: SpacebarGlideHapticStyle {
        get { defaults.string(forKey: Keys.glideHapticStyle).flatMap(SpacebarGlideHapticStyle.init(rawValue:)) ?? .defaultStyle }
        set { defaults.set(newValue.rawValue, forKey: Keys.glideHapticStyle) }
    }

    /// Spec 061 GL3: at most one glide tick per 30 ms (defaults to `true`).
    public var glideHapticCooldownEnabled: Bool {
        get { defaults.object(forKey: Keys.glideHapticCooldown) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.glideHapticCooldown) }
    }

    public var zhuyinLayoutAlignment: IOSZhuyinLayoutAlignment {
        get { defaults.string(forKey: Keys.zhuyinLayoutAlignment).flatMap(IOSZhuyinLayoutAlignment.init(rawValue:)) ?? .standard }
        set { defaults.set(newValue.rawValue, forKey: Keys.zhuyinLayoutAlignment) }
    }

    /// Spec 058 SB27: number of successful calibration and trial-telemetry writes in this process (two-zone
    /// snapshot, hierarchical data, trial telemetry). Tests assert it stays
    /// unchanged in Secure Input; a write that bypasses the keyboard's single write entry is still counted.
    public static var calibrationWriteCountForTesting = 0

    /// Spec 058 SB32 test seam: runs after a calibration writer passed its generation check and before its
    /// single `UserDefaults.set` (a reset can land in between).
    public static var beforeCalibrationStoreForTesting: (() -> Void)?

    /// Spec 058 SB32: each calibration value and the reset generation its writer knew are ONE stored value. A
    /// writer stamps the generation it checked (never a later one), so a write that raced a reset carries the
    /// old generation; readers drop a record whose generation is not current. No reader writes.
    private struct GripCalibrationRecord: Codable {
        var generation: Int
        var snapshot: TouchOffsetCalibrator.Snapshot
    }

    private struct HierarchicalCalibrationRecord: Codable {
        var generation: Int
        var data: Data
    }

    /// Writes `record` with one `set`, only if `generation` (`nil` = current) is the current reset generation.
    private func storeRecord<T: Encodable>(_ key: String, generation: Int?, _ make: (Int) -> T?) -> Bool {
        storeData(key, generation: generation) { make($0).flatMap { try? JSONEncoder().encode($0) } }
    }

    /// Writes the encoded record with one `set`, only if `generation` (`nil` = current) is current.
    private func storeData(_ key: String, generation: Int?, _ make: (Int) -> Data?) -> Bool {
        let current = gripCalibrationResetGeneration
        let stamp = generation ?? current
        guard stamp == current, let data = make(stamp) else { return false }
        Self.beforeCalibrationStoreForTesting?()
        defaults.set(data, forKey: key)
        Self.calibrationWriteCountForTesting += 1
        return true
    }

    /// `nil` when nothing is stored under `key`; `.some(nil)` when the stored record is unreadable or of an
    /// older reset generation.
    private func loadRecord<T: Decodable>(_ type: T.Type, _ key: String, generation: (T) -> Int) -> T?? {
        guard let data = defaults.data(forKey: key) else { return nil }
        guard let record = try? JSONDecoder().decode(T.self, from: data),
              generation(record) == gripCalibrationResetGeneration else { return .some(nil) }
        return .some(record)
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
    /// A value written under an older reset generation reads as `.zero` (Spec 058 SB32).
    public func readGripCalibrationSnapshot() -> TouchOffsetCalibrator.Snapshot {
        if let record = loadRecord(GripCalibrationRecord.self, Keys.gripCalibrationRecord, generation: \.generation) {
            return record?.snapshot.sanitized() ?? .zero
        }
        // Split keys from before the record. A missing stamp is data from before Spec 058 (valid).
        if let stamp = defaults.object(forKey: Keys.gripCalibrationDataGeneration) as? Int,
           stamp != gripCalibrationResetGeneration { return .zero }
        return TouchOffsetCalibrator.Snapshot(
            leftDx: defaults.double(forKey: Keys.gripCalibrationLeftDx),
            leftDy: defaults.double(forKey: Keys.gripCalibrationLeftDy),
            rightDx: defaults.double(forKey: Keys.gripCalibrationRightDx),
            rightDy: defaults.double(forKey: Keys.gripCalibrationRightDy),
            leftCount: defaults.integer(forKey: Keys.gripCalibrationLeftCount),
            rightCount: defaults.integer(forKey: Keys.gripCalibrationRightCount)
        ).sanitized()
    }

    /// Persists ONLY the 4 relative `Double` offsets + 2 `Int` counts (zero user text), stamped with
    /// `generation` (the writer's known reset generation; `nil` = current). A writer whose generation is no
    /// longer current writes nothing and gets `false` (Spec 058 SB32).
    @discardableResult
    public func writeGripCalibrationSnapshot(_ snapshot: TouchOffsetCalibrator.Snapshot, generation: Int? = nil) -> Bool {
        storeRecord(Keys.gripCalibrationRecord, generation: generation) {
            GripCalibrationRecord(generation: $0, snapshot: snapshot.sanitized())
        }
    }

    /// Spec 058 SB27: which touch-offset calibrator shifts touches. Unknown or missing values give `.twoZone`.
    public var spatialCalibrationVariant: SpatialCalibrationVariant {
        get { defaults.string(forKey: Keys.spatialCalibrationVariant).flatMap(SpatialCalibrationVariant.init(rawValue:)) ?? .twoZone }
        set { defaults.set(newValue.rawValue, forKey: Keys.spatialCalibrationVariant) }
    }

    /// Reads the hierarchical calibrator state through `Snapshot.decode` (sanitized; corrupt data gives empty).
    public func readHierarchicalCalibrationSnapshot(
        config: HierarchicalSpatialCalibrator.Config = .default
    ) -> HierarchicalSpatialCalibrator.Snapshot {
        guard let data = storedHierarchicalCalibrationData else { return .empty }
        return HierarchicalSpatialCalibrator.Snapshot.decode(data, config: config)
    }

    /// The stored `persistedData()` bytes of the current reset generation (`nil` when none).
    public var storedHierarchicalCalibrationData: Data? {
        loadRecord(HierarchicalCalibrationRecord.self, Keys.hierarchicalCalibrationRecord,
                   generation: \.generation)??.data
    }

    /// `true` when a hierarchical calibrator state of the current reset generation is on disk.
    public var hasHierarchicalCalibrationData: Bool { storedHierarchicalCalibrationData != nil }

    /// Writes ONLY `calibrator.persistedData()` (sanitized, sparse cells dropped, bucketed weights, 1/32-key
    /// means; Spec 058 SB25, SB29), stamped with `generation` (`nil` = current). Takes the calibrator, not a raw
    /// `Snapshot`, so no caller can encode unsanitized state. A stale generation writes nothing (`false`).
    @discardableResult
    public func writeHierarchicalCalibration(_ calibrator: HierarchicalSpatialCalibrator, generation: Int? = nil) -> Bool {
        storeRecord(Keys.hierarchicalCalibrationRecord, generation: generation) { stamp in
            (try? calibrator.persistedData()).map { HierarchicalCalibrationRecord(generation: stamp, data: $0) }
        }
    }

    /// Spec 058 SB28 / Spec 059 TC1–TC2: numeric-only trial telemetry of both variants (one JSON record with
    /// its reset generation; a Spec 058 single-slot record reads into its own slot). Empty when nothing of
    /// the current generation is stored.
    public func readSpatialCalibrationTelemetry() -> SpatialCalibrationTelemetryPair {
        guard let data = defaults.data(forKey: Keys.spatialTelemetryRecord),
              let record = SpatialCalibrationTelemetryPair.decodeRecord(data),
              record.generation == gripCalibrationResetGeneration else { return SpatialCalibrationTelemetryPair() }
        return record.telemetry
    }

    /// Both slots in one `set`, stamped with `generation` (`nil` = current); a stale generation writes
    /// nothing (`false`).
    @discardableResult
    public func writeSpatialCalibrationTelemetry(_ telemetry: SpatialCalibrationTelemetryPair, generation: Int? = nil) -> Bool {
        storeData(Keys.spatialTelemetryRecord, generation: generation) { try? telemetry.encodedRecord(generation: $0) }
    }

    /// `true` when any trial telemetry count of either variant of the current generation is stored.
    public var hasSpatialCalibrationTelemetry: Bool { !readSpatialCalibrationTelemetry().isEmpty }

    /// Resets BOTH calibrators (two-zone offsets and counts, hierarchical data) and the trial telemetry, and
    /// bumps the reset generation so a live keyboard calls `SwitchableSpatialCalibrator.reset()`.
    /// Spec 058 SB32: the generation is bumped FIRST, then a zero two-zone record of the NEW generation is
    /// written and the other records are removed. A keyboard write that passed its check before the bump lands
    /// whole, stamped with the old generation, so readers drop it; the reset never stamps old data as new.
    public func resetGripCalibration() {
        let next = gripCalibrationResetGeneration + 1
        defaults.set(next, forKey: Keys.gripCalibrationResetGeneration)
        writeGripCalibrationSnapshot(.zero, generation: next)
        for key in [Keys.hierarchicalCalibrationRecord, Keys.spatialTelemetryRecord,
                    Keys.gripCalibrationLeftDx, Keys.gripCalibrationLeftDy, Keys.gripCalibrationRightDx,
                    Keys.gripCalibrationRightDy, Keys.gripCalibrationLeftCount, Keys.gripCalibrationRightCount,
                    Keys.gripCalibrationDataGeneration, Keys.hierarchicalCalibrationData,
                    Keys.hierarchicalCalibrationGeneration, Keys.spatialTelemetryVariant, Keys.spatialTelemetryTaps,
                    Keys.spatialTelemetryBackspaces, Keys.spatialTelemetryDivergences, Keys.spatialTelemetryGeneration,
                    Keys.invisibleTouchEnabled, Keys.invisibleTouchRescueCount] {
            defaults.removeObject(forKey: key)
        }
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

    static let telemetryKeys = [
        Keys.telemetryState, Keys.telemetryLatencyMs, Keys.telemetryFootprintMB, Keys.telemetryBeamSize,
        Keys.telemetryCandidateCount, Keys.telemetrySupportsSoftKeyMix, Keys.telemetryLastSoftKeyCount,
        Keys.telemetryActiveVariantCode, Keys.telemetryUpdatedAt,
    ]

    /// Spec 066 Behavior 17. False when a value is still there.
    public func clearTelemetry() -> Bool {
        Self.telemetryKeys.forEach { defaults.removeObject(forKey: $0) }
        return Self.telemetryKeys.allSatisfy { defaults.object(forKey: $0) == nil }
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
