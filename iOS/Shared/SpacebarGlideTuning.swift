import Foundation

// Spec 061 GL1–GL3: developer trial flags for the idle spacebar cursor glide, stored in the App Group
// through `IOSKey2TextSettings`. Only `UIFeedbackGenerator` styles are used (no CoreHaptics engine).

/// GL1: how far the finger travels per cursor or grain step.
public enum SpacebarGlideSpeedMode: String, CaseIterable, Equatable, Sendable {
    /// The Spec 057 glide: 14 pt threshold, 14 pt per step.
    case fixed14
    /// 12 pt threshold (a spacebar tap never glides), then 9 pt per step.
    case fixed9
    /// 12 pt threshold; 10 pt per step when slow, down to 5 pt when fast; edge auto-scroll.
    case accelerated

    public static let defaultMode: SpacebarGlideSpeedMode = .accelerated

    public var displayTitle: String {
        switch self {
        case .fixed14: "原版固定（14 pt）"
        case .fixed9: "快速固定（9 pt）"
        case .accelerated: "智慧加速（10→5 pt ＋ 邊緣連捲）"
        }
    }

    /// The drag distance before a spacebar touch becomes a glide.
    public var activationThreshold: Double {
        switch self {
        case .fixed14: 14
        case .fixed9, .accelerated: 12
        }
    }

    public var autoScrollsAtEdges: Bool { self == .accelerated }
}

/// GL2: the haptic for each glide step.
public enum SpacebarGlideHapticStyle: String, CaseIterable, Equatable, Sendable {
    /// Spec 060: `.rigid` at 0.45.
    case rigidSoft
    /// `.soft` at 0.85.
    case softFirm
    /// `.medium` at 0.65.
    case mediumFirm
    /// `UISelectionFeedbackGenerator`.
    case selection

    public static let defaultStyle: SpacebarGlideHapticStyle = .mediumFirm

    public var displayTitle: String {
        switch self {
        case .rigidSoft: "原本 .rigid（0.45）"
        case .softFirm: "厚實 .soft（0.85）"
        case .mediumFirm: "紮實 .medium（0.65）"
        case .selection: "系統滾輪 .selection"
        }
    }

    /// The impact intensity; `nil` for the selection generator.
    public var intensity: Double? {
        switch self {
        case .rigidSoft: 0.45
        case .softFirm: 0.85
        case .mediumFirm: 0.65
        case .selection: nil
        }
    }
}

/// Tracks one spacebar touch while composing (when cursor glide is disabled).
/// Any flick or slide whose 2D travel reaches `tapRadius` in any direction suppresses the release
/// tap so it neither edits the draft nor inserts a stray space / first tone.
public struct SpacebarComposingTouch: Equatable, Sendable {
    public static let defaultTapRadius: Double = 12
    public let tapRadius: Double
    public private(set) var exceededTapRadius = false

    public init(tapRadius: Double = Self.defaultTapRadius) {
        self.tapRadius = tapRadius
    }

    public mutating func update(dx: Double, dy: Double) {
        if hypot(dx, dy) >= tapRadius { exceededTapRadius = true }
    }

    public var shouldTapOnRelease: Bool { !exceededTapRadius }
}

/// GL1: turns the horizontal drag of one spacebar touch into signed steps. Pure value type so the
/// keyboard and the unit tests share the same math.
public struct SpacebarGlideStepper: Equatable, Sendable {
    public let mode: SpacebarGlideSpeedMode
    public private(set) var isGliding = false
    private var lastX: Double = 0
    private var lastTime: Double = 0
    private var residual: Double = 0
    private var velocity: Double = 0

    /// `accelerated`: at or below this speed (pt/s) a step is `slowStep`; at or above `fastSpeed` it
    /// is `fastStep`; in between it shrinks linearly.
    public static let slowSpeed: Double = 150
    public static let fastSpeed: Double = 900
    public static let slowStep: Double = 10
    public static let fastStep: Double = 5
    /// GL1 edge auto-scroll: the edge band and the repeat interval.
    public static let edgeBand: Double = 20
    public static let edgeRepeatInterval: Double = 0.1

    public init(mode: SpacebarGlideSpeedMode) {
        self.mode = mode
    }

    /// Distance per step at `speed` pt/s.
    public static func stepPoints(mode: SpacebarGlideSpeedMode, speed: Double) -> Double {
        switch mode {
        case .fixed14: return 14
        case .fixed9: return 9
        case .accelerated:
            let v = abs(speed)
            if v <= slowSpeed { return slowStep }
            if v >= fastSpeed { return fastStep }
            let t = (v - slowSpeed) / (fastSpeed - slowSpeed)
            return slowStep - t * (slowStep - fastStep)
        }
    }

    /// Feeds the drag translation `x` (pt, from touch-down) at `time` (s). Returns the signed steps
    /// to take now. The first call past the threshold sets `isGliding` and counts the steps the
    /// whole translation already covers, like the Spec 057 glide.
    public mutating func update(translation x: Double, time: Double) -> Int {
        if !isGliding {
            guard abs(x) >= mode.activationThreshold else {
                lastX = x
                lastTime = time
                return 0
            }
            isGliding = true
            residual = x
            lastX = x
            lastTime = time
            return drainSteps(stepPoints: Self.stepPoints(mode: mode, speed: 0))
        }
        let dx = x - lastX
        let dt = max(time - lastTime, 0.001)
        lastX = x
        lastTime = time
        guard dx != 0 else { return 0 }
        // A smoothed speed so one jittery sample does not flip the step size.
        velocity = velocity == 0 ? dx / dt : velocity * 0.5 + (dx / dt) * 0.5
        // A turn starts a fresh step in the new direction.
        if residual != 0, (residual > 0) != (dx > 0) { residual = 0 }
        residual += dx
        return drainSteps(stepPoints: Self.stepPoints(mode: mode, speed: velocity))
    }

    private mutating func drainSteps(stepPoints: Double) -> Int {
        let count = Int((abs(residual) / stepPoints).rounded(.towardZero))
        guard count > 0 else { return 0 }
        let sign = residual > 0 ? 1 : -1
        residual -= Double(sign * count) * stepPoints
        return sign * count
    }

    /// GL1 edge auto-scroll: -1 / +1 while the finger is within `edgeBand` of the keyboard's left or
    /// right edge during a glide, else 0. Only `accelerated` scrolls.
    public func edgeDirection(fingerX: Double, keyboardWidth: Double) -> Int {
        guard isGliding, mode.autoScrollsAtEdges, keyboardWidth > Self.edgeBand * 2 else { return 0 }
        if fingerX <= Self.edgeBand { return -1 }
        if fingerX >= keyboardWidth - Self.edgeBand { return 1 }
        return 0
    }
}

/// GL3: at most one glide tick per `interval` (30 ms) so a fast flick does not blur into a buzz.
public struct GlideHapticThrottle: Equatable, Sendable {
    public static let interval: Double = 0.03
    public var isEnabled: Bool
    private var lastFire: Double?

    public init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    /// True when a tick may fire at `time` (and records it).
    public mutating func shouldFire(at time: Double) -> Bool {
        if isEnabled, let lastFire, time - lastFire < Self.interval { return false }
        lastFire = time
        return true
    }
}
