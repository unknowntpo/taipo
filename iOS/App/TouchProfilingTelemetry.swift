import CoreGraphics
import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit

// MARK: - Touch Profiling Telemetry Schema (Spec 055)
//
// Taps come from the real Taipo system keyboard, and only while the app's sandbox holds the
// heartbeat lock (`TouchProfilingAppGroupBridge`). This file turns those taps into the exported
// JSON session, the summary statistics, and the fixed-template email report.

/// Keyboard board that produced a tap.
enum TouchProfilingKeyboardMode: String, Codable, Equatable, Sendable {
    case zh
    case en

    var displayName: String {
        switch self {
        case .zh: return "注音"
        case .en: return "英文"
        }
    }
}

/// How the user holds the phone while profiling (Spec 055 Behavior 7).
enum TouchProfilingGripMode: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
    case twoThumb = "two_thumb"
    case oneHandRight = "one_hand_right"
    case oneHandLeft = "one_hand_left"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .twoThumb: return "雙手拇指"
        case .oneHandRight: return "右手單手"
        case .oneHandLeft: return "左手單手"
        }
    }
}

/// How much the user looks at the keys while typing (Spec 055 Behavior 7b). `custom` carries
/// the user's own words in `TouchProfilingSession.typingHabitCustom`.
enum TouchProfilingTypingHabit: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
    case blind
    case semiBlind = "semi_blind"
    case lookAtKeys = "look_at_keys"
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .blind: return "幾乎盲打"
        case .semiBlind: return "偶爾看鍵"
        case .lookAtKeys: return "常看鍵找字"
        case .custom: return "自訂"
        }
    }
}

/// Spec 055 Behavior 7c: the built-in quick-test pack. Together the three sentences reach all
/// four rows of the Dachen layout, the tone keys, and mixed English.
enum TouchProfilingPresets {
    static let sentences = [
        "今天天氣很好我們下午三點去捷運站附近喝咖啡",
        "我明天要跟朋友去宜蘭泡溫泉順便吃海鮮",
        "這個 API 的 delay 有點高先幫我測一下吧",
    ]

    /// `第 2/3 句` for index 1.
    static func label(at index: Int) -> String { "第 \(index + 1)/\(sentences.count) 句" }
}

/// Recorded event types. The system keyboard records only `key_tap`; the other cases keep
/// schema 1 files decodable.
enum TouchProfilingEventType: String, Codable, Equatable, Sendable {
    case keyTap = "key_tap"
    case backspace
    case space
    case enter
    case commit
    case modeSwitch = "mode_switch"
    case candidateSelect = "candidate_select"
}

struct TouchProfilingPoint: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
}

struct TouchProfilingOffset: Codable, Equatable, Sendable {
    let dx: Double
    let dy: Double
}

struct TouchProfilingSize: Codable, Equatable, Sendable {
    let width: Double
    let height: Double
}

/// One recorded tap inside a Touch Profiling session.
struct TouchProfilingEvent: Codable, Equatable, Sendable, Identifiable {
    let seq: Int
    let tMs: Int
    let dtMs: Int
    let eventType: TouchProfilingEventType
    let keyboardMode: TouchProfilingKeyboardMode
    let touchPt: TouchProfilingPoint?
    let touchNorm: TouchProfilingPoint?
    let primaryKey: String?
    let keyCenterPt: TouchProfilingPoint?
    let offsetPt: TouchProfilingOffset?
    let distancePt: Double?
    /// Full keyboard width the tap was measured on.
    let keyboardWidthPt: Double?
    var calibrationMode: TouchProfilingCalibrationMode? = nil

    var id: Int { seq }

    enum CodingKeys: String, CodingKey {
        case seq
        case tMs = "t_ms"
        case dtMs = "dt_ms"
        case eventType = "event_type"
        case keyboardMode = "keyboard_mode"
        case touchPt = "touch_pt"
        case touchNorm = "touch_norm"
        case primaryKey = "primary_key"
        case keyCenterPt = "key_center_pt"
        case offsetPt = "offset_pt"
        case distancePt = "distance_pt"
        case keyboardWidthPt = "keyboard_width_pt"
        case calibrationMode = "calibration_mode"
    }
}

/// Complete JSON session attached to the report.
struct TouchProfilingSession: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2
    static let systemKeyboardSource = "system_keyboard"

    let schemaVersion: Int
    let source: String
    let recordedAtISO: String
    let appVersion: String
    let buildNumber: String
    let deviceModel: String
    let screenSizePt: TouchProfilingSize
    let screenScale: Double
    let orientation: String
    let keyboardSizePt: TouchProfilingSize
    let activeModel: String
    let gripMode: TouchProfilingGripMode
    /// Absent in files written before Spec 055 Behavior 7b; decodes as nil.
    var typingHabit: TouchProfilingTypingHabit? = nil
    /// The user's own words, only when `typingHabit == .custom`.
    var typingHabitCustom: String? = nil
    /// `standard` or `grid` (temporary Zhuyin alignment experiment); absent in older files.
    var layoutAlignment: String? = nil
    var calibrationMode: TouchProfilingCalibrationMode? = nil
    /// By `TouchProfilingTouchCode`; absent in older files, like `stopReason` (Spec 055 Behavior 17).
    var touchCounts: [String: Int]? = nil
    var stopReason: TouchProfilingStopReason? = nil
    let intendedText: String?
    let userNote: String?
    let events: [TouchProfilingEvent]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case recordedAtISO = "recorded_at_iso"
        case appVersion = "app_version"
        case buildNumber = "build_number"
        case deviceModel = "device_model"
        case screenSizePt = "screen_size_pt"
        case screenScale = "screen_scale"
        case orientation
        case keyboardSizePt = "keyboard_size_pt"
        case activeModel = "active_model"
        case gripMode = "grip_mode"
        case typingHabit = "typing_habit"
        case typingHabitCustom = "typing_habit_custom"
        case layoutAlignment = "layout_alignment"
        case calibrationMode = "calibration_mode"
        case touchCounts = "touch_counts"
        case stopReason = "stop_reason"
        case intendedText = "intended_text"
        case userNote = "user_note"
        case events
    }

    func encodedJSONData(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(from data: Data) throws -> TouchProfilingSession {
        try JSONDecoder().decode(TouchProfilingSession.self, from: data)
    }
}

/// Device and build snapshot collected when a session starts.
struct TouchProfilingSessionMetadata: Equatable, Sendable {
    let recordedAtISO: String
    let appVersion: String
    let buildNumber: String
    let deviceModel: String
    let screenSizePt: TouchProfilingSize
    let screenScale: Double
    let orientation: String
    let keyboardSizePt: TouchProfilingSize
    let activeModel: String

    @MainActor
    static func current(
        activeModel: IOSKey2TextModelVariant,
        now: Date = Date()
    ) -> TouchProfilingSessionMetadata {
        let screenBounds = UIScreen.main.bounds
        let orientation = screenBounds.width > screenBounds.height ? "landscape" : "portrait"
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return TouchProfilingSessionMetadata(
            recordedAtISO: iso8601String(from: now),
            appVersion: appVersion,
            buildNumber: buildNumber,
            deviceModel: hardwareModelIdentifier(),
            screenSizePt: TouchProfilingSize(
                width: TouchProfilingMath.round2(Double(screenBounds.width)),
                height: TouchProfilingMath.round2(Double(screenBounds.height))
            ),
            screenScale: TouchProfilingMath.round2(Double(UIScreen.main.scale)),
            orientation: orientation,
            keyboardSizePt: TouchProfilingSize(
                width: TouchProfilingMath.round2(Double(screenBounds.width)),
                height: TouchProfilingMath.round2(Double(GboardKeyboardMetrics.height))
            ),
            activeModel: activeModel.displayTag
        )
    }

    /// The same snapshot with the keyboard width measured by the keyboard itself.
    func withKeyboardWidth(_ width: Double) -> TouchProfilingSessionMetadata {
        guard width > 0 else { return self }
        return TouchProfilingSessionMetadata(
            recordedAtISO: recordedAtISO,
            appVersion: appVersion,
            buildNumber: buildNumber,
            deviceModel: deviceModel,
            screenSizePt: screenSizePt,
            screenScale: screenScale,
            orientation: orientation,
            keyboardSizePt: TouchProfilingSize(width: TouchProfilingMath.round2(width), height: keyboardSizePt.height),
            activeModel: activeModel
        )
    }

    static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func hardwareModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        if let simModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simModel.isEmpty {
            return "\(simModel) (\(machine))"
        }
        return machine.isEmpty ? UIDevice.current.model : machine
    }
}

/// Single-source geometry accessor so the heatmap draws exactly what `TaipoKeyboard` lays out.
enum TouchProfilingKeyboardGeometry {
    static func zhuyinKeys(forKeyboardWidth width: CGFloat, alignment: IOSZhuyinLayoutAlignment = .standard) -> [KeyGeometry] {
        GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: alignment)
    }

    static func englishKeys(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: width)
    }

    static func keys(
        for mode: TouchProfilingKeyboardMode,
        keyboardWidth width: CGFloat,
        alignment: IOSZhuyinLayoutAlignment = .standard
    ) -> [KeyGeometry] {
        switch mode {
        case .zh: return zhuyinKeys(forKeyboardWidth: width, alignment: alignment)
        case .en: return englishKeys(forKeyboardWidth: width)
        }
    }

    /// Letter-grid size, the coordinate space of every recorded touch.
    static func gridSize(for mode: TouchProfilingKeyboardMode, keyboardWidth width: CGFloat) -> CGSize {
        switch mode {
        case .zh:
            return CGSize(width: GboardKeyboardMetrics.usableWidth(forKeyboardWidth: width),
                          height: GboardKeyboardMetrics.fourRowGridHeight)
        case .en:
            return CGSize(width: max(width - GboardKeyboardMetrics.englishHorizontalPadding * 2, 200),
                          height: GboardKeyboardMetrics.englishThreeRowGridHeight)
        }
    }

    /// Row index (0-based) of `key` on `mode`'s board.
    static func rowIndex(of key: String, mode: TouchProfilingKeyboardMode) -> Int? {
        guard key.count == 1, let ch = key.first else { return nil }
        let rows = mode == .zh ? KeyboardLayout.rows : GboardEnglishGeometry.rows
        return rows.firstIndex { $0.contains(ch) }
    }
}

// MARK: - Overlay Point & Statistics

/// One red dot on the static heatmap.
struct TouchOverlayDot: Equatable, Sendable, Identifiable {
    let seq: Int
    let keyboardMode: TouchProfilingKeyboardMode
    let primaryKey: String
    let touchPt: TouchProfilingPoint
    let keyCenterPt: TouchProfilingPoint
    let offsetPt: TouchProfilingOffset
    let distancePt: Double
    let isFarFromCenter: Bool
    let keyboardWidthPt: Double

    var id: Int { seq }
}

/// Per-key mean offset for the Top 5 off-center keys.
struct TouchProfilingKeyBias: Equatable, Sendable, Identifiable {
    let key: String
    let displayLabel: String
    let tapCount: Int
    let meanDxPt: Double
    let meanDyPt: Double
    let meanDistancePt: Double

    var id: String { "\(key)-\(displayLabel)" }
}

/// Mean offset of one row or one left/middle/right zone.
struct TouchProfilingGroupBias: Equatable, Sendable, Identifiable {
    let label: String
    let tapCount: Int
    let meanDxPt: Double
    let meanDyPt: Double

    var id: String { label }
}

/// Summary statistics of one session (Spec 055 Behavior 9).
struct TouchProfilingStats: Equatable, Sendable {
    static let farOffsetThresholdPt: Double = 10.0

    let tapCount: Int
    let durationSeconds: Double
    /// Words per minute, counting 5 taps as one word.
    let wpm: Double
    let medianDtMs: Double
    let meanDxPt: Double
    let meanDyPt: Double
    let meanDistancePt: Double
    let medianDistancePt: Double
    let p90DistancePt: Double
    let maxDistancePt: Double
    let farTapCount: Int
    let rows: [TouchProfilingGroupBias]
    let zones: [TouchProfilingGroupBias]
    let topOffCenterKeys: [TouchProfilingKeyBias]

    static let empty = TouchProfilingStats(
        tapCount: 0, durationSeconds: 0, wpm: 0, medianDtMs: 0,
        meanDxPt: 0, meanDyPt: 0, meanDistancePt: 0, medianDistancePt: 0, p90DistancePt: 0, maxDistancePt: 0,
        farTapCount: 0, rows: [], zones: [], topOffCenterKeys: []
    )
}

enum TouchProfilingMath {
    static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100.0).rounded() / 100.0
    }

    static func round4(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10_000.0).rounded() / 10_000.0
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    /// Nearest-rank percentile (`p` in 0...1).
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank - 1, 0), sorted.count - 1)]
    }

    static func signedPt(_ value: Double) -> String {
        if value > 0.05 { return String(format: "+%.1f", value) }
        if value < -0.05 { return String(format: "%.1f", value) }
        return "0.0"
    }
}

// MARK: - Analysis

/// Converts keyboard taps into session events and computes statistics. Pure and deterministic.
struct TouchProfilingAnalysis: Equatable, Sendable {
    let events: [TouchProfilingEvent]

    init(events: [TouchProfilingEvent]) {
        self.events = events
    }

    /// Builds events from the keyboard's App Group taps, sorted by time. `t_ms` counts from
    /// `startedAt` (the lock's start); `dt_ms` from the previous tap.
    init(taps: [TouchProfilingKeyboardTap], startedAt: TimeInterval) {
        let sorted = taps.sorted { $0.time < $1.time }
        var events: [TouchProfilingEvent] = []
        events.reserveCapacity(sorted.count)
        var previous: TimeInterval?
        for tap in sorted {
            guard let mode = TouchProfilingKeyboardMode(rawValue: tap.mode) else { continue }
            let dx = tap.x - tap.keyCenterX
            let dy = tap.y - tap.keyCenterY
            let grid = TouchProfilingKeyboardGeometry.gridSize(for: mode, keyboardWidth: CGFloat(tap.keyboardWidth))
            let normX = grid.width > 0 ? min(max(tap.x / Double(grid.width), 0), 1) : 0
            let normY = grid.height > 0 ? min(max(tap.y / Double(grid.height), 0), 1) : 0
            events.append(TouchProfilingEvent(
                seq: events.count + 1,
                tMs: max(0, Int(((tap.time - startedAt) * 1000).rounded())),
                dtMs: previous.map { max(0, Int(((tap.time - $0) * 1000).rounded())) } ?? 0,
                eventType: .keyTap,
                keyboardMode: mode,
                touchPt: TouchProfilingPoint(x: TouchProfilingMath.round2(tap.x), y: TouchProfilingMath.round2(tap.y)),
                touchNorm: TouchProfilingPoint(x: TouchProfilingMath.round4(normX), y: TouchProfilingMath.round4(normY)),
                primaryKey: tap.key,
                keyCenterPt: TouchProfilingPoint(x: TouchProfilingMath.round2(tap.keyCenterX),
                                                 y: TouchProfilingMath.round2(tap.keyCenterY)),
                offsetPt: TouchProfilingOffset(dx: TouchProfilingMath.round2(dx), dy: TouchProfilingMath.round2(dy)),
                distancePt: TouchProfilingMath.round2(hypot(dx, dy)),
                keyboardWidthPt: TouchProfilingMath.round2(tap.keyboardWidth),
                calibrationMode: tap.calibrationMode
            ))
            previous = tap.time
        }
        self.events = events
    }

    var tapCount: Int { dots().count }

    /// Most recent keyboard width reported by the keyboard, or `nil` before any tap.
    var keyboardWidthPt: Double? { events.last(where: { $0.keyboardWidthPt != nil })?.keyboardWidthPt }

    /// Modes that have at least one tap, in board order.
    var modes: [TouchProfilingKeyboardMode] {
        let present = Set(events.map(\.keyboardMode))
        return [.zh, .en].filter { present.contains($0) }
    }

    func dots(
        for mode: TouchProfilingKeyboardMode? = nil,
        farThresholdPt: Double = TouchProfilingStats.farOffsetThresholdPt
    ) -> [TouchOverlayDot] {
        events.compactMap { event in
            guard event.eventType == .keyTap,
                  let touchPt = event.touchPt,
                  let centerPt = event.keyCenterPt,
                  let offsetPt = event.offsetPt,
                  let distancePt = event.distancePt,
                  let primaryKey = event.primaryKey else { return nil }
            if let mode, event.keyboardMode != mode { return nil }
            return TouchOverlayDot(
                seq: event.seq,
                keyboardMode: event.keyboardMode,
                primaryKey: primaryKey,
                touchPt: touchPt,
                keyCenterPt: centerPt,
                offsetPt: offsetPt,
                distancePt: distancePt,
                isFarFromCenter: distancePt >= farThresholdPt,
                keyboardWidthPt: event.keyboardWidthPt ?? 402
            )
        }
    }

    func stats(farThresholdPt: Double = TouchProfilingStats.farOffsetThresholdPt) -> TouchProfilingStats {
        let dots = dots(farThresholdPt: farThresholdPt)
        guard !dots.isEmpty else { return .empty }
        let taps = events.filter { $0.eventType == .keyTap }
        let n = Double(dots.count)
        let distances = dots.map(\.distancePt)
        let durationMs = Double((taps.last?.tMs ?? 0) - (taps.first?.tMs ?? 0))
        let durationSeconds = durationMs / 1000
        let wpm = durationSeconds > 0 ? (n / 5.0) / (durationSeconds / 60.0) : 0
        let dts = taps.dropFirst().map { Double($0.dtMs) }

        return TouchProfilingStats(
            tapCount: dots.count,
            durationSeconds: TouchProfilingMath.round2(durationSeconds),
            wpm: TouchProfilingMath.round2(wpm),
            medianDtMs: TouchProfilingMath.round2(TouchProfilingMath.median(dts)),
            meanDxPt: TouchProfilingMath.round2(dots.reduce(0) { $0 + $1.offsetPt.dx } / n),
            meanDyPt: TouchProfilingMath.round2(dots.reduce(0) { $0 + $1.offsetPt.dy } / n),
            meanDistancePt: TouchProfilingMath.round2(distances.reduce(0, +) / n),
            medianDistancePt: TouchProfilingMath.round2(TouchProfilingMath.median(distances)),
            p90DistancePt: TouchProfilingMath.round2(TouchProfilingMath.percentile(distances, 0.9)),
            maxDistancePt: TouchProfilingMath.round2(distances.max() ?? 0),
            farTapCount: dots.filter(\.isFarFromCenter).count,
            rows: rowBiases(dots),
            zones: zoneBiases(dots),
            topOffCenterKeys: topKeys(dots)
        )
    }

    private func rowBiases(_ dots: [TouchOverlayDot]) -> [TouchProfilingGroupBias] {
        var order: [String] = []
        var groups: [String: [TouchOverlayDot]] = [:]
        let keyed = dots.compactMap { dot -> (String, Int, TouchOverlayDot)? in
            guard let row = TouchProfilingKeyboardGeometry.rowIndex(of: dot.primaryKey, mode: dot.keyboardMode) else { return nil }
            return ("\(dot.keyboardMode.displayName)第\(row + 1)列", (dot.keyboardMode == .zh ? 0 : 10) + row, dot)
        }.sorted { $0.1 < $1.1 }
        for (label, _, dot) in keyed {
            if groups[label] == nil { order.append(label) }
            groups[label, default: []].append(dot)
        }
        return order.map { Self.bias(label: $0, dots: groups[$0] ?? []) }
    }

    private func zoneBiases(_ dots: [TouchOverlayDot]) -> [TouchProfilingGroupBias] {
        var left: [TouchOverlayDot] = []
        var middle: [TouchOverlayDot] = []
        var right: [TouchOverlayDot] = []
        for dot in dots {
            let width = Double(TouchProfilingKeyboardGeometry.gridSize(
                for: dot.keyboardMode,
                keyboardWidth: CGFloat(dot.keyboardWidthPt)
            ).width)
            let fraction = width > 0 ? dot.touchPt.x / width : 0
            if fraction < 1.0 / 3.0 { left.append(dot) } else if fraction < 2.0 / 3.0 { middle.append(dot) } else { right.append(dot) }
        }
        return [("左", left), ("中", middle), ("右", right)]
            .filter { !$0.1.isEmpty }
            .map { Self.bias(label: $0.0, dots: $0.1) }
    }

    private func topKeys(_ dots: [TouchOverlayDot]) -> [TouchProfilingKeyBias] {
        var grouped: [String: (key: String, mode: TouchProfilingKeyboardMode, dots: [TouchOverlayDot])] = [:]
        for dot in dots {
            let groupKey = "\(dot.keyboardMode.rawValue):\(dot.primaryKey)"
            grouped[groupKey, default: (dot.primaryKey, dot.keyboardMode, [])].dots.append(dot)
        }
        return grouped.values
            .map { group -> TouchProfilingKeyBias in
                let n = Double(group.dots.count)
                return TouchProfilingKeyBias(
                    key: group.key,
                    displayLabel: Self.displayLabel(forKey: group.key, mode: group.mode),
                    tapCount: group.dots.count,
                    meanDxPt: TouchProfilingMath.round2(group.dots.reduce(0) { $0 + $1.offsetPt.dx } / n),
                    meanDyPt: TouchProfilingMath.round2(group.dots.reduce(0) { $0 + $1.offsetPt.dy } / n),
                    meanDistancePt: TouchProfilingMath.round2(group.dots.reduce(0) { $0 + $1.distancePt } / n)
                )
            }
            .sorted { lhs, rhs in
                if lhs.meanDistancePt != rhs.meanDistancePt { return lhs.meanDistancePt > rhs.meanDistancePt }
                if lhs.tapCount != rhs.tapCount { return lhs.tapCount > rhs.tapCount }
                return lhs.id < rhs.id
            }
            .prefix(5)
            .map { $0 }
    }

    private static func bias(label: String, dots: [TouchOverlayDot]) -> TouchProfilingGroupBias {
        let n = Double(max(dots.count, 1))
        return TouchProfilingGroupBias(
            label: label,
            tapCount: dots.count,
            meanDxPt: TouchProfilingMath.round2(dots.reduce(0) { $0 + $1.offsetPt.dx } / n),
            meanDyPt: TouchProfilingMath.round2(dots.reduce(0) { $0 + $1.offsetPt.dy } / n)
        )
    }

    static func displayLabel(forKey key: String, mode: TouchProfilingKeyboardMode) -> String {
        if mode == .zh, key.count == 1, let ch = key.first, let zh = Layout.zhuyinSymbol(for: ch) {
            return zh
        }
        return key.uppercased()
    }

    /// The JSON session attached to the report.
    func buildSession(
        metadata: TouchProfilingSessionMetadata,
        gripMode: TouchProfilingGripMode,
        typingHabit: TouchProfilingTypingHabit? = nil,
        typingHabitCustom: String? = nil,
        layoutAlignment: IOSZhuyinLayoutAlignment? = nil,
        touchCounts: [String: Int]? = nil,
        stopReason: TouchProfilingStopReason? = nil,
        intendedText: String?,
        userNote: String?
    ) -> TouchProfilingSession {
        let meta = metadata.withKeyboardWidth(keyboardWidthPt ?? 0)
        return TouchProfilingSession(
            schemaVersion: TouchProfilingSession.currentSchemaVersion,
            source: TouchProfilingSession.systemKeyboardSource,
            recordedAtISO: meta.recordedAtISO,
            appVersion: meta.appVersion,
            buildNumber: meta.buildNumber,
            deviceModel: meta.deviceModel,
            screenSizePt: meta.screenSizePt,
            screenScale: meta.screenScale,
            orientation: meta.orientation,
            keyboardSizePt: meta.keyboardSizePt,
            activeModel: meta.activeModel,
            gripMode: gripMode,
            typingHabit: typingHabit,
            typingHabitCustom: typingHabit == .custom ? Self.trimmedOrNil(typingHabitCustom) : nil,
            layoutAlignment: layoutAlignment?.rawValue,
            calibrationMode: calibrationMode,
            touchCounts: touchCounts,
            stopReason: stopReason,
            intendedText: Self.trimmedOrNil(intendedText),
            userNote: Self.trimmedOrNil(userNote),
            events: events
        )
    }

    private var calibrationMode: TouchProfilingCalibrationMode? {
        // A legacy tap leaves part of the session unknown.
        let modes = events.compactMap(\.calibrationMode)
        guard modes.count == events.count, let first = modes.first else { return nil }
        return modes.allSatisfy { $0 == first } ? first : .mixed
    }

    static func trimmedOrNil(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Fixed-Template Email Report (Spec 055 Behavior 10)

/// One builder for the subject and plain-text body, so the preview shows every byte the mail sends.
struct TouchProfilingReport: Equatable, Sendable {
    static let recipient = "support@taipo.dev"
    static let attachmentMimeType = "application/json"

    let subject: String
    let body: String

    init(session: TouchProfilingSession, stats: TouchProfilingStats, attachmentFileName: String) {
        let width = Int(session.keyboardSizePt.width.rounded())
        let mode = session.calibrationMode?.rawValue ?? "未記錄"
        subject = "[Taipo Touch Profile] \(width)pt / \(session.gripMode.rawValue) / \(mode) / \(stats.tapCount) taps"
        body = Self.body(session: session, stats: stats, attachmentFileName: attachmentFileName)
    }

    private static func calibrationModeText(_ mode: TouchProfilingCalibrationMode?) -> String {
        switch mode {
        case .off: return "關閉（未啟用握姿校準）"
        case .twoZone: return "標準（2 區）"
        case .hierarchical: return "進階分層（3 層，試用）"
        case .mixed: return "混用（錄製途中曾切換）"
        case nil: return "未記錄（舊版）"
        }
    }

    private static func touchCodeText(_ code: TouchProfilingTouchCode) -> String {
        switch code {
        case .down: return "按下"
        case .sent: return "送出"
        case .cancelled: return "系統取消"
        case .notRecorded: return "沒錄到"
        case .slidOut: return "滑出範圍"
        }
    }

    private static func stopReasonText(_ reason: TouchProfilingStopReason) -> String {
        switch reason {
        case .user: return "使用者按停止"
        case .appInactive, .appBackground: return "App 離開前景"
        case .lockMissing, .lockUnreadable, .lockReplaced, .lockWriteFailed: return "錄製鎖檔不見或不能用"
        case .pageClosed, .other: return "其他"
        }
    }

    static func body(session: TouchProfilingSession, stats: TouchProfilingStats, attachmentFileName: String) -> String {
        let s = TouchProfilingMath.signedPt
        var lines: [String] = []
        lines.append("Taipo 觸控落點報告")
        lines.append("")
        lines.append("裝置：\(session.deviceModel) · 螢幕 \(Int(session.screenSizePt.width))×\(Int(session.screenSizePt.height)) pt @\(Int(session.screenScale))x · 鍵盤寬 \(Int(session.keyboardSizePt.width.rounded())) pt")
        lines.append("版本：App \(session.appVersion) (\(session.buildNumber)) · 模型 \(session.activeModel)")
        lines.append("握法：\(session.gripMode.displayName) (\(session.gripMode.rawValue))")
        lines.append("校準方式：\(Self.calibrationModeText(session.calibrationMode))")
        switch session.layoutAlignment.flatMap(IOSZhuyinLayoutAlignment.init(rawValue:)) {
        case .grid: lines.append("排列：對齊 (grid)")
        case .standard: lines.append("排列：標準 (standard)")
        case nil: break
        }
        lines.append("打字習慣：\(Self.typingHabitText(session))")
        lines.append("原意：\(session.intendedText ?? "（未填）")")
        lines.append(String(
            format: "點擊：%d 次 · 時長 %.1f 秒 · 速度 %.1f WPM · dt 中位數 %.0f ms",
            stats.tapCount, stats.durationSeconds, stats.wpm, stats.medianDtMs
        ))
        lines.append(String(
            format: "偏移距離（pt）：平均 %.1f · 中位數 %.1f · p90 %.1f · 最大 %.1f",
            stats.meanDistancePt, stats.medianDistancePt, stats.p90DistancePt, stats.maxDistancePt
        ))
        lines.append("平均偏移方向：dx \(s(stats.meanDxPt)), dy \(s(stats.meanDyPt)) pt")
        lines.append("")
        lines.append("各列 dx/dy（pt）：")
        if stats.rows.isEmpty { lines.append("- （無）") }
        for row in stats.rows {
            lines.append("- \(row.label)：\(row.tapCount) 次 · dx \(s(row.meanDxPt)), dy \(s(row.meanDyPt))")
        }
        lines.append("")
        lines.append("左／中／右區 dx/dy（pt）：")
        if stats.zones.isEmpty { lines.append("- （無）") }
        for zone in stats.zones {
            lines.append("- \(zone.label)：\(zone.tapCount) 次 · dx \(s(zone.meanDxPt)), dy \(s(zone.meanDyPt))")
        }
        lines.append("")
        lines.append("Top 5 偏離最多的按鍵：")
        if stats.topOffCenterKeys.isEmpty { lines.append("- （無）") }
        for (index, item) in stats.topOffCenterKeys.enumerated() {
            lines.append(String(
                format: "%d. %@：%d 次 · 距離 %.1f · dx %@, dy %@",
                index + 1, item.displayLabel, item.tapCount, item.meanDistancePt, s(item.meanDxPt), s(item.meanDyPt)
            ))
        }
        lines.append("")
        if let counts = session.touchCounts {
            let parts = TouchProfilingTouchCode.allCases.map { "\(Self.touchCodeText($0)) \(counts[$0.rawValue] ?? 0)" }
            lines.append("觸控次數：" + parts.joined(separator: " · "))
        }
        if let reason = session.stopReason { lines.append("停止原因：\(Self.stopReasonText(reason)) (\(reason.rawValue))") }
        lines.append("使用者備註：\(session.userNote ?? "（無）")")
        lines.append("")
        lines.append("附檔：\(attachmentFileName)（完整點擊紀錄 JSON）")
        lines.append("此報告由使用者手動寄出；Taipo 不會自動上傳任何資料。")
        return lines.joined(separator: "\n")
    }
}

extension TouchProfilingReport {
    /// `幾乎盲打 (blind)`, `自訂：單手看鍵 (custom)`, or `（未填）`.
    static func typingHabitText(_ session: TouchProfilingSession) -> String {
        guard let habit = session.typingHabit else { return "（未填）" }
        if habit == .custom, let custom = session.typingHabitCustom {
            return "\(habit.displayName)：\(custom) (\(habit.rawValue))"
        }
        return "\(habit.displayName) (\(habit.rawValue))"
    }
}

/// The touch-test files outside the App Group (Spec 055 Behavior 12). The preview and the mail sheet use the data
/// in memory; only the system share sheet needs a file, and it exists only while the share runs.
struct TouchProfilingReportFiles: Sendable {
    private static let namePrefix = "taipo-touch-profile-"

    let temporaryDirectory: URL
    /// The app's Documents. Only `oldSamples` in it is ours to delete.
    let documentsDirectory: URL

    init(temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         documentsDirectory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) {
        self.temporaryDirectory = temporaryDirectory
        self.documentsDirectory = documentsDirectory
    }

    /// Its own folder, so a write that was cut short leaves nothing outside it.
    var sharedFolder: URL { temporaryDirectory.appendingPathComponent("touch-profiling-report", isDirectory: true) }

    static func fileName(for session: TouchProfilingSession) -> String {
        let stamp = session.recordedAtISO
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ".", with: "")
            .prefix(15)
        return "\(namePrefix)\(stamp).json"
    }

    func writeShared(_ data: Data, fileName: String) throws -> URL {
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        let url = sharedFolder.appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
        return url
    }

    func deleteShared() throws {
        try FileManager.default.removeItemIfPresent(at: sharedFolder)
    }

    /// The tap samples of the practice sentences in 1.0.0 and 1.0.1. Nothing else reads or deletes them since 1.1.
    var oldSamples: URL { documentsDirectory.appendingPathComponent("touch_cov_samples.jsonl") }

    /// Up to 1.1 (6) every preview wrote its report next to the other temporary files.
    private func oldPreviews() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path)
            .filter { $0.hasPrefix(Self.namePrefix) }.map { temporaryDirectory.appendingPathComponent($0) }
    }

    func deleteOldVersionFiles() throws {
        try FileManager.default.removeItemIfPresent(at: oldSamples)
        for url in try oldPreviews() { try FileManager.default.removeItemIfPresent(at: url) }
    }

    var hasFiles: Bool {
        [sharedFolder, oldSamples].contains { FileManager.default.fileExists(atPath: $0.path) }
            || (try? oldPreviews())?.isEmpty == false
    }
}
