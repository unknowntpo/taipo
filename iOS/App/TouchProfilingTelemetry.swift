import CoreGraphics
import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import UIKit

// MARK: - Touch Profiling Telemetry Schema (Strictly inside Taipo main app — ZERO system keyboard logging)

/// Active keyboard layout mode inside the main-app Touch Profiling Sandbox.
enum TouchProfilingKeyboardMode: String, Codable, Equatable, Sendable {
    case zh
    case en

    var displayName: String {
        switch self {
        case .zh: return "中文注音"
        case .en: return "英文 QWERTY"
        }
    }
}

/// Recorded event types for freeform blind-typing touch diagnostics.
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

struct TouchProfilingSoftKeyProb: Codable, Equatable, Sendable {
    let key: String
    let prob: Double
}

/// One recorded event inside a Touch Profiling Sandbox session.
struct TouchProfilingEvent: Codable, Equatable, Sendable, Identifiable {
    let seq: Int
    let tMs: Int
    let dtMs: Int
    let eventType: TouchProfilingEventType
    let keyboardMode: TouchProfilingKeyboardMode

    // `key_tap` fields
    let touchPt: TouchProfilingPoint?
    let touchNorm: TouchProfilingPoint?
    let primaryKey: String?
    let keyCenterPt: TouchProfilingPoint?
    let offsetPt: TouchProfilingOffset?
    let distancePt: Double?
    let top3Probs: [TouchProfilingSoftKeyProb]?

    // Live decoder state fields
    var composingKeysAfter: String?
    var decodedTop1After: String?
    var decodedCandidatesAfter: [String]?

    // State transition fields (`backspace` / `commit` / `candidate_select` / `mode_switch`)
    let deletedKey: String?
    let beforeText: String?
    let afterText: String?
    let selectedCandidate: String?
    let newMode: TouchProfilingKeyboardMode?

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
        case top3Probs = "top3_probs"
        case composingKeysAfter = "composing_keys_after"
        case decodedTop1After = "decoded_top1_after"
        case decodedCandidatesAfter = "decoded_candidates_after"
        case deletedKey = "deleted_key"
        case beforeText = "before_text"
        case afterText = "after_text"
        case selectedCandidate = "selected_candidate"
        case newMode = "new_mode"
    }
}

/// Complete JSON-serializable Touch Profiling session exported on user tap.
struct TouchProfilingSession: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let recordedAtISO: String
    let appVersion: String
    let buildNumber: String
    let deviceModel: String
    let screenSizePt: TouchProfilingSize
    let screenScale: Double
    let orientation: String
    let keyboardSizePt: TouchProfilingSize
    let activeModel: String
    let intendedText: String?
    let events: [TouchProfilingEvent]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case recordedAtISO = "recorded_at_iso"
        case appVersion = "app_version"
        case buildNumber = "build_number"
        case deviceModel = "device_model"
        case screenSizePt = "screen_size_pt"
        case screenScale = "screen_scale"
        case orientation
        case keyboardSizePt = "keyboard_size_pt"
        case activeModel = "active_model"
        case intendedText = "intended_text"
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

/// Metadata snapshot collected once when a recording session starts.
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
        keyboardWidth: CGFloat,
        activeModel: IOSKey2TextModelVariant,
        now: Date = Date()
    ) -> TouchProfilingSessionMetadata {
        let screenBounds = UIScreen.main.bounds
        let scale = Double(UIScreen.main.scale)
        let orientation: String
        if screenBounds.width > screenBounds.height {
            orientation = "landscape"
        } else {
            orientation = "portrait"
        }
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let kbWidth = keyboardWidth > 0 ? Double(keyboardWidth) : Double(screenBounds.width)
        return TouchProfilingSessionMetadata(
            recordedAtISO: Self.iso8601String(from: now),
            appVersion: appVersion,
            buildNumber: buildNumber,
            deviceModel: Self.hardwareModelIdentifier(),
            screenSizePt: TouchProfilingSize(
                width: TouchProfilingRecorder.round2(Double(screenBounds.width)),
                height: TouchProfilingRecorder.round2(Double(screenBounds.height))
            ),
            screenScale: TouchProfilingRecorder.round2(scale),
            orientation: orientation,
            keyboardSizePt: TouchProfilingSize(
                width: TouchProfilingRecorder.round2(kbWidth),
                height: TouchProfilingRecorder.round2(Double(GboardKeyboardMetrics.height))
            ),
            activeModel: activeModel.rawValue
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

// MARK: - Overlay Point & Summary Statistics

/// Visual plot descriptor for one recorded tap on the red-dot keyboard overlay.
struct TouchOverlayDot: Equatable, Sendable, Identifiable {
    let seq: Int
    let keyboardMode: TouchProfilingKeyboardMode
    let primaryKey: String
    let touchPt: TouchProfilingPoint
    let keyCenterPt: TouchProfilingPoint
    let offsetPt: TouchProfilingOffset
    let distancePt: Double
    let isFarFromCenter: Bool
    let followedByBackspace: Bool

    var id: Int { seq }
}

/// Per-key aggregated offset stats for the Top-5 off-center summary.
struct TouchProfilingKeyBias: Equatable, Sendable, Identifiable {
    let key: String
    let displayLabel: String
    let tapCount: Int
    let meanDxPt: Double
    let meanDyPt: Double
    let meanDistancePt: Double

    var id: String { "\(key)-\(displayLabel)" }
}

/// Compact summary computed from recorded events for the single-screenshot banner and clipboard report.
struct TouchProfilingSummary: Equatable, Sendable {
    static let farOffsetThresholdPt: Double = 10.0

    let totalEvents: Int
    let totalTaps: Int
    let backspaceCount: Int
    let retypedTapCount: Int
    let farTapCount: Int
    let meanDxPt: Double
    let meanDyPt: Double
    let meanDistancePt: Double
    let topOffCenterKeys: [TouchProfilingKeyBias]

    static let empty = TouchProfilingSummary(
        totalEvents: 0,
        totalTaps: 0,
        backspaceCount: 0,
        retypedTapCount: 0,
        farTapCount: 0,
        meanDxPt: 0,
        meanDyPt: 0,
        meanDistancePt: 0,
        topOffCenterKeys: []
    )
}

// MARK: - Deterministic In-Memory Touch Profiling Recorder

/// Pure in-memory recorder for the Taipo main-app Touch Profiling Sandbox.
/// Deterministic clock injection (`nowSeconds`) makes unit tests fast and exact.
struct TouchProfilingRecorder: Sendable {
    private let clock: @Sendable () -> TimeInterval

    private(set) var isRecording = false
    private(set) var metadata: TouchProfilingSessionMetadata?
    private(set) var events: [TouchProfilingEvent] = []
    private var startedAt: TimeInterval?
    private var lastEventAt: TimeInterval?

    init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    var eventCount: Int { events.count }
    var tapCount: Int { events.filter { $0.eventType == .keyTap }.count }

    mutating func start(metadata: TouchProfilingSessionMetadata) {
        self.metadata = metadata
        self.events.removeAll(keepingCapacity: true)
        let now = clock()
        self.startedAt = now
        self.lastEventAt = now
        self.isRecording = true
    }

    mutating func stop() {
        isRecording = false
    }

    mutating func clear() {
        isRecording = false
        events.removeAll(keepingCapacity: false)
        metadata = nil
        startedAt = nil
        lastEventAt = nil
    }

    mutating func updateKeyboardWidth(_ width: Double) {
        guard width > 0, let current = metadata else { return }
        metadata = TouchProfilingSessionMetadata(
            recordedAtISO: current.recordedAtISO,
            appVersion: current.appVersion,
            buildNumber: current.buildNumber,
            deviceModel: current.deviceModel,
            screenSizePt: current.screenSizePt,
            screenScale: current.screenScale,
            orientation: current.orientation,
            keyboardSizePt: TouchProfilingSize(
                width: Self.round2(width),
                height: current.keyboardSizePt.height
            ),
            activeModel: current.activeModel
        )
    }

    /// Computes normalized Top-3 probabilities from a `Key2TextSoftKey` using the exact same
    /// `SpatialTouchNormalizer.computeTopKSoftKeys` distribution used during Key2Text inference.
    static func softKeyProbs(from softKey: Key2TextSoftKey?) -> [TouchProfilingSoftKeyProb] {
        guard let softKey else { return [] }
        return softKey.candidates.map { candidate in
            TouchProfilingSoftKeyProb(
                key: String(candidate.key),
                prob: round4(Double(candidate.probability))
            )
        }
    }

    @discardableResult
    mutating func recordKeyTap(
        mode: TouchProfilingKeyboardMode,
        touchX: Double,
        touchY: Double,
        gridWidth: Double,
        gridHeight: Double,
        primaryKey: Character,
        keyCenterX: Double,
        keyCenterY: Double,
        softKey: Key2TextSoftKey?,
        composingKeysAfter: String,
        decodedTop1After: String,
        decodedCandidatesAfter: [String]
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let dx = touchX - keyCenterX
        let dy = touchY - keyCenterY
        let dist = hypot(dx, dy)
        let normX = gridWidth > 0 ? min(max(touchX / gridWidth, 0.0), 1.0) : 0.0
        let normY = gridHeight > 0 ? min(max(touchY / gridHeight, 0.0), 1.0) : 0.0

        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .keyTap,
            keyboardMode: mode,
            touchPt: TouchProfilingPoint(x: Self.round2(touchX), y: Self.round2(touchY)),
            touchNorm: TouchProfilingPoint(x: Self.round4(normX), y: Self.round4(normY)),
            primaryKey: String(primaryKey),
            keyCenterPt: TouchProfilingPoint(x: Self.round2(keyCenterX), y: Self.round2(keyCenterY)),
            offsetPt: TouchProfilingOffset(dx: Self.round2(dx), dy: Self.round2(dy)),
            distancePt: Self.round2(dist),
            top3Probs: Self.softKeyProbs(from: softKey),
            composingKeysAfter: composingKeysAfter,
            decodedTop1After: decodedTop1After,
            decodedCandidatesAfter: Array(decodedCandidatesAfter.prefix(3)),
            deletedKey: nil,
            beforeText: nil,
            afterText: nil,
            selectedCandidate: nil,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordBackspace(
        mode: TouchProfilingKeyboardMode,
        deletedKey: String?,
        beforeText: String,
        afterText: String,
        composingKeysAfter: String,
        decodedTop1After: String,
        decodedCandidatesAfter: [String]
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .backspace,
            keyboardMode: mode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: composingKeysAfter,
            decodedTop1After: decodedTop1After,
            decodedCandidatesAfter: Array(decodedCandidatesAfter.prefix(3)),
            deletedKey: deletedKey,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: nil,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordSpace(
        mode: TouchProfilingKeyboardMode,
        beforeText: String,
        afterText: String,
        composingKeysAfter: String,
        decodedTop1After: String,
        decodedCandidatesAfter: [String]
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .space,
            keyboardMode: mode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: composingKeysAfter,
            decodedTop1After: decodedTop1After,
            decodedCandidatesAfter: Array(decodedCandidatesAfter.prefix(3)),
            deletedKey: nil,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: nil,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordEnter(
        mode: TouchProfilingKeyboardMode,
        beforeText: String,
        afterText: String
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .enter,
            keyboardMode: mode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: "",
            decodedTop1After: nil,
            decodedCandidatesAfter: nil,
            deletedKey: nil,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: nil,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordCommit(
        mode: TouchProfilingKeyboardMode,
        beforeText: String,
        afterText: String
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .commit,
            keyboardMode: mode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: "",
            decodedTop1After: nil,
            decodedCandidatesAfter: nil,
            deletedKey: nil,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: nil,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordCandidateSelect(
        mode: TouchProfilingKeyboardMode,
        selectedCandidate: String,
        beforeText: String,
        afterText: String,
        composingKeysAfter: String
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .candidateSelect,
            keyboardMode: mode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: composingKeysAfter,
            decodedTop1After: nil,
            decodedCandidatesAfter: nil,
            deletedKey: nil,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: selectedCandidate,
            newMode: nil
        )
        events.append(event)
        return event
    }

    @discardableResult
    mutating func recordModeSwitch(
        from previousMode: TouchProfilingKeyboardMode,
        to newMode: TouchProfilingKeyboardMode,
        beforeText: String,
        afterText: String
    ) -> TouchProfilingEvent? {
        guard isRecording else { return nil }
        let timing = nextTiming()
        let event = TouchProfilingEvent(
            seq: timing.seq,
            tMs: timing.tMs,
            dtMs: timing.dtMs,
            eventType: .modeSwitch,
            keyboardMode: previousMode,
            touchPt: nil,
            touchNorm: nil,
            primaryKey: nil,
            keyCenterPt: nil,
            offsetPt: nil,
            distancePt: nil,
            top3Probs: nil,
            composingKeysAfter: "",
            decodedTop1After: nil,
            decodedCandidatesAfter: nil,
            deletedKey: nil,
            beforeText: beforeText,
            afterText: afterText,
            selectedCandidate: nil,
            newMode: newMode
        )
        events.append(event)
        return event
    }

    /// Backfills async neural Key2Text decode results onto the latest event whose `composingKeysAfter`
    /// matches `keys` so both immediate rule-engine and v4 CoreML outputs are captured faithfully.
    mutating func annotateLatestDecode(
        forComposingKeys keys: String,
        top1: String,
        candidates: [String]
    ) {
        guard !keys.isEmpty else { return }
        for index in events.indices.reversed() {
            let ev = events[index]
            if ev.eventType == .keyTap || ev.eventType == .space || ev.eventType == .backspace {
                if ev.composingKeysAfter == keys {
                    events[index].decodedTop1After = top1
                    events[index].decodedCandidatesAfter = Array(candidates.prefix(3))
                }
                break
            }
        }
    }

    /// Builds the full serializable `TouchProfilingSession` snapshot.
    func buildSession(intendedText: String?) -> TouchProfilingSession? {
        guard let metadata else { return nil }
        let trimmed = intendedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedIntended = (trimmed?.isEmpty == false) ? trimmed : nil
        return TouchProfilingSession(
            schemaVersion: TouchProfilingSession.currentSchemaVersion,
            recordedAtISO: metadata.recordedAtISO,
            appVersion: metadata.appVersion,
            buildNumber: metadata.buildNumber,
            deviceModel: metadata.deviceModel,
            screenSizePt: metadata.screenSizePt,
            screenScale: metadata.screenScale,
            orientation: metadata.orientation,
            keyboardSizePt: metadata.keyboardSizePt,
            activeModel: metadata.activeModel,
            intendedText: normalizedIntended,
            events: events
        )
    }

    /// Computes overlay dots for `mode` (or all modes if `nil`), accurately marking taps that landed
    /// far from key center or were deleted by subsequent backspace(s).
    func overlayDots(
        for mode: TouchProfilingKeyboardMode? = nil,
        farThresholdPt: Double = TouchProfilingSummary.farOffsetThresholdPt
    ) -> [TouchOverlayDot] {
        let retypedSeqs = Self.retypedTapSequences(in: events)
        var result: [TouchOverlayDot] = []
        result.reserveCapacity(events.count)
        for event in events {
            guard event.eventType == .keyTap,
                  let touchPt = event.touchPt,
                  let centerPt = event.keyCenterPt,
                  let offsetPt = event.offsetPt,
                  let distancePt = event.distancePt,
                  let primaryKey = event.primaryKey else { continue }
            if let mode, event.keyboardMode != mode { continue }
            result.append(
                TouchOverlayDot(
                    seq: event.seq,
                    keyboardMode: event.keyboardMode,
                    primaryKey: primaryKey,
                    touchPt: touchPt,
                    keyCenterPt: centerPt,
                    offsetPt: offsetPt,
                    distancePt: distancePt,
                    isFarFromCenter: distancePt >= farThresholdPt,
                    followedByBackspace: retypedSeqs.contains(event.seq)
                )
            )
        }
        return result
    }

    /// Computes compact summary stats (total taps, backspace count, mean dx/dy, Top-5 off-center keys).
    func summary(
        for mode: TouchProfilingKeyboardMode? = nil,
        farThresholdPt: Double = TouchProfilingSummary.farOffsetThresholdPt
    ) -> TouchProfilingSummary {
        let dots = overlayDots(for: mode, farThresholdPt: farThresholdPt)
        let relevantEvents = mode == nil ? events : events.filter { $0.keyboardMode == mode }
        let backspaceCount = relevantEvents.filter { $0.eventType == .backspace }.count

        guard !dots.isEmpty else {
            return TouchProfilingSummary(
                totalEvents: relevantEvents.count,
                totalTaps: 0,
                backspaceCount: backspaceCount,
                retypedTapCount: 0,
                farTapCount: 0,
                meanDxPt: 0,
                meanDyPt: 0,
                meanDistancePt: 0,
                topOffCenterKeys: []
            )
        }

        let count = Double(dots.count)
        let sumDx = dots.reduce(0.0) { $0 + $1.offsetPt.dx }
        let sumDy = dots.reduce(0.0) { $0 + $1.offsetPt.dy }
        let sumDist = dots.reduce(0.0) { $0 + $1.distancePt }
        let retypedCount = dots.filter(\.followedByBackspace).count
        let farCount = dots.filter(\.isFarFromCenter).count

        struct Accumulator {
            let key: String
            let mode: TouchProfilingKeyboardMode
            var count: Int = 0
            var sumDx: Double = 0
            var sumDy: Double = 0
            var sumDist: Double = 0
        }

        var grouped: [String: Accumulator] = [:]
        for dot in dots {
            let groupKey = "\(dot.keyboardMode.rawValue):\(dot.primaryKey)"
            var acc = grouped[groupKey] ?? Accumulator(key: dot.primaryKey, mode: dot.keyboardMode)
            acc.count += 1
            acc.sumDx += dot.offsetPt.dx
            acc.sumDy += dot.offsetPt.dy
            acc.sumDist += dot.distancePt
            grouped[groupKey] = acc
        }

        let topKeys = grouped.values
            .map { acc -> TouchProfilingKeyBias in
                let n = Double(acc.count)
                let display = Self.displayLabel(forKey: acc.key, mode: acc.mode)
                return TouchProfilingKeyBias(
                    key: acc.key,
                    displayLabel: display,
                    tapCount: acc.count,
                    meanDxPt: Self.round2(acc.sumDx / n),
                    meanDyPt: Self.round2(acc.sumDy / n),
                    meanDistancePt: Self.round2(acc.sumDist / n)
                )
            }
            .sorted { lhs, rhs in
                if lhs.meanDistancePt != rhs.meanDistancePt { return lhs.meanDistancePt > rhs.meanDistancePt }
                if lhs.tapCount != rhs.tapCount { return lhs.tapCount > rhs.tapCount }
                return lhs.key < rhs.key
            }

        return TouchProfilingSummary(
            totalEvents: relevantEvents.count,
            totalTaps: dots.count,
            backspaceCount: backspaceCount,
            retypedTapCount: retypedCount,
            farTapCount: farCount,
            meanDxPt: Self.round2(sumDx / count),
            meanDyPt: Self.round2(sumDy / count),
            meanDistancePt: Self.round2(sumDist / count),
            topOffCenterKeys: Array(topKeys.prefix(5))
        )
    }

    /// Concise copyable diagnostic summary in Taiwanese Mandarin for pasting into LINE/chat.
    func diagnosticSummaryText(intendedText: String?) -> String {
        let overall = summary(for: nil)
        let meta = metadata
        var lines: [String] = []
        lines.append("【Taipo 觸控落點診斷摘要】")
        if let meta {
            lines.append("版本：v\(meta.appVersion) (\(meta.buildNumber)) · 模型：\(meta.activeModel)")
            lines.append("裝置：\(meta.deviceModel) · 螢幕 \(Int(meta.screenSizePt.width))×\(Int(meta.screenSizePt.height)) pt @\(Int(meta.screenScale))x · 鍵盤寬 \(Int(meta.keyboardSizePt.width)) pt")
        }
        lines.append("總點擊：\(overall.totalTaps) 次 · 退格：\(overall.backspaceCount) 次（重打 \(overall.retypedTapCount) 次）· 偏離中心：\(overall.farTapCount) 次")
        lines.append(String(
            format: "平均偏移：dx %@ pt, dy %@ pt（平均距離 %.1f pt）",
            Self.signedPt(overall.meanDxPt),
            Self.signedPt(overall.meanDyPt),
            overall.meanDistancePt
        ))
        if !overall.topOffCenterKeys.isEmpty {
            let formatted = overall.topOffCenterKeys.map { item in
                String(
                    format: "%@(%d次: %@,%@)",
                    item.displayLabel,
                    item.tapCount,
                    Self.signedPt(item.meanDxPt),
                    Self.signedPt(item.meanDyPt)
                )
            }.joined(separator: "、")
            lines.append("Top-5 最偏鍵：\(formatted)")
        }
        if let intended = intendedText?.trimmingCharacters(in: .whitespacesAndNewlines), !intended.isEmpty {
            lines.append("原本想打：\(intended)")
        }
        return lines.joined(separator: "\n")
    }

    static func signedPt(_ value: Double) -> String {
        if value > 0.05 { return String(format: "+%.1f", value) }
        if value < -0.05 { return String(format: "%.1f", value) }
        return "0.0"
    }

    static func displayLabel(forKey key: String, mode: TouchProfilingKeyboardMode) -> String {
        if mode == .zh, key.count == 1, let ch = key.first, let zh = Layout.zhuyinSymbol(for: ch) {
            return zh
        }
        return key.uppercased()
    }

    /// Identifies `key_tap` event sequences that were undone by subsequent `.backspace` events
    /// within the same composing run (stack-based so consecutive backspaces tag each retyped key).
    static func retypedTapSequences(in events: [TouchProfilingEvent]) -> Set<Int> {
        var retyped = Set<Int>()
        var tapStack: [Int] = []
        for event in events {
            switch event.eventType {
            case .keyTap:
                tapStack.append(event.seq)
            case .backspace:
                if let lastSeq = tapStack.popLast() {
                    retyped.insert(lastSeq)
                }
            case .enter, .commit, .candidateSelect, .modeSwitch:
                tapStack.removeAll(keepingCapacity: true)
            case .space:
                // Space in English or Zhuyin Tone-1 stays inside composition; keep stack intact.
                break
            }
        }
        return retyped
    }

    private mutating func nextTiming() -> (seq: Int, tMs: Int, dtMs: Int) {
        let now = clock()
        let start = startedAt ?? now
        let prev = lastEventAt ?? start
        let tMs = max(0, Int(((now - start) * 1000.0).rounded()))
        let dtMs = events.isEmpty ? 0 : max(0, Int(((now - prev) * 1000.0).rounded()))
        lastEventAt = now
        return (events.count + 1, tMs, dtMs)
    }

    static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 100.0).rounded() / 100.0
    }

    static func round4(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10_000.0).rounded() / 10_000.0
    }
}

/// On-demand temporary JSON exporter strictly for the Taipo main-app Touch Profiling Sandbox.
enum TouchProfilingFileExporter {
    static func writeSessionJSON(
        _ session: TouchProfilingSession,
        directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let data = try session.encodedJSONData(prettyPrinted: true)
        let stamp = session.recordedAtISO
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ".", with: "")
            .prefix(15)
        let url = directory.appendingPathComponent("taipo-touch-profile-\(stamp).json")
        try data.write(to: url, options: .atomic)
        return url
    }
}
