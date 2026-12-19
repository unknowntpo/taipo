import Foundation

/// Left or right horizontal thumb zone on a two-thumb phone keyboard split at `keyboardWidth / 2.0`.
public enum ThumbZone: String, Codable, Equatable, Sendable {
    case left
    case right
}

/// Pure-Swift Tier 1 online two-thumb EWMA grip-offset calibrator (Item #141 Step 1).
///
/// Sits strictly in front of `InvisibleTouchResolver` in the Unix pipeline:
/// `[Raw UIKit Multi-Touch (x, y)] -> [TouchOffsetCalibrator] -> [InvisibleTouchResolver] -> [Key2Text v2.0]`
///
/// Privacy & safety invariants:
/// - ZERO user text or key labels stored anywhere (only 4 relative `Double` offsets + 2 `Int` counts).
/// - Counts saturate at `Int.max` and are never negative (decode, init and update).
/// - Secure Input red line (`isSecureInput == true`): never shifts coordinates and never updates state.
/// - Hard anti-drift clamp (`[-0.25, +0.25]` key-size units) + outlier rejection (`<= 0.65` key-size units)
///   + warmup ramp (`min(1.0, count / 10.0)`) + pending-tap Backspace-undo guard.
public struct TouchOffsetCalibrator: Equatable, Sendable {
    /// Tunable EWMA & safety parameters.
    public struct Config: Equatable, Sendable {
        /// Exponential moving average step size (default `0.04`: adapts within ~25–40 confirmed taps).
        public let alpha: Double
        /// Hard symmetric safety clamp on relative `(dx, dy)` in key-size units (default `0.25`).
        public let maxOffsetClamp: Double
        /// Maximum accepted raw distance from resolved key center in key-size units (default `0.65`).
        /// Taps further away are ignored as wild typos / stray hits so they never poison calibration.
        public let maxAcceptedRelativeDelta: Double
        /// Number of confirmed taps per thumb zone before full compensation (`scale = 1.0`) applies.
        public let warmupTaps: Int

        public static let `default` = Config()

        public init(
            alpha: Double = 0.04,
            maxOffsetClamp: Double = 0.25,
            maxAcceptedRelativeDelta: Double = 0.65,
            warmupTaps: Int = 10
        ) {
            self.alpha = max(min(alpha, 1.0), 0.0)
            self.maxOffsetClamp = max(maxOffsetClamp, 0.0)
            self.maxAcceptedRelativeDelta = max(maxAcceptedRelativeDelta, 0.0)
            self.warmupTaps = max(warmupTaps, 1)
        }
    }

    /// Persistable numeric-only calibration state (4 relative `Double` offsets + 2 `Int` counts, ZERO text).
    public struct Snapshot: Codable, Equatable, Sendable {
        public var leftDx: Double
        public var leftDy: Double
        public var rightDx: Double
        public var rightDy: Double
        public var leftCount: Int
        public var rightCount: Int

        public static let zero = Snapshot()

        public init(
            leftDx: Double = 0.0,
            leftDy: Double = 0.0,
            rightDx: Double = 0.0,
            rightDy: Double = 0.0,
            leftCount: Int = 0,
            rightCount: Int = 0
        ) {
            self.leftDx = leftDx
            self.leftDy = leftDy
            self.rightDx = rightDx
            self.rightDy = rightDy
            self.leftCount = max(leftCount, 0)
            self.rightCount = max(rightCount, 0)
        }

        private enum CodingKeys: String, CodingKey {
            case leftDx, leftDy, rightDx, rightDy, leftCount, rightCount
        }

        /// Decoding goes through the memberwise `init`, so a negative persisted count becomes 0.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                leftDx: try c.decode(Double.self, forKey: .leftDx),
                leftDy: try c.decode(Double.self, forKey: .leftDy),
                rightDx: try c.decode(Double.self, forKey: .rightDx),
                rightDy: try c.decode(Double.self, forKey: .rightDy),
                leftCount: try c.decode(Int.self, forKey: .leftCount),
                rightCount: try c.decode(Int.self, forKey: .rightCount)
            )
        }

        /// `count + 1` that stops at `Int.max` (a loaded `Int.max` count never overflows).
        @inline(__always)
        static func incremented(_ count: Int) -> Int { count < Int.max ? count + 1 : Int.max }

        /// Returns a copy guaranteed to have finite, clamped offsets and non-negative counts.
        public func sanitized(maxOffsetClamp: Double = 0.25) -> Snapshot {
            let limit = max(maxOffsetClamp, 0.0)
            func clean(_ v: Double) -> Double {
                guard v.isFinite else { return 0.0 }
                return min(max(v, -limit), limit)
            }
            return Snapshot(
                leftDx: clean(leftDx),
                leftDy: clean(leftDy),
                rightDx: clean(rightDx),
                rightDy: clean(rightDy),
                leftCount: max(leftCount, 0),
                rightCount: max(rightCount, 0)
            )
        }
    }

    /// Transient, numeric-only in-memory record of a committed character tap waiting for confirmation
    /// (confirmed when the next non-backspace event arrives, discarded immediately on Backspace).
    /// Contains ZERO characters or user text.
    public struct PendingTap: Equatable, Sendable {
        public let rawX: Double
        public let rawY: Double
        public let keyCenterX: Double
        public let keyCenterY: Double
        public let keyboardWidth: Double
        public let unitKeyWidth: Double
        public let keyHeight: Double

        public init(
            rawX: Double,
            rawY: Double,
            keyCenterX: Double,
            keyCenterY: Double,
            keyboardWidth: Double,
            unitKeyWidth: Double,
            keyHeight: Double
        ) {
            self.rawX = rawX
            self.rawY = rawY
            self.keyCenterX = keyCenterX
            self.keyCenterY = keyCenterY
            self.keyboardWidth = keyboardWidth
            self.unitKeyWidth = unitKeyWidth
            self.keyHeight = keyHeight
        }
    }

    public let config: Config
    public private(set) var snapshot: Snapshot
    public private(set) var pendingTap: PendingTap?

    public init(snapshot: Snapshot = .zero, config: Config = .default) {
        self.config = config
        self.snapshot = snapshot.sanitized(maxOffsetClamp: config.maxOffsetClamp)
        self.pendingTap = nil
    }

    /// Splits the keyboard horizontally at `midX = keyboardWidth / 2.0`:
    /// `x < midX` -> `.left`, `x >= midX` -> `.right`.
    @inline(__always)
    public static func zone(forX x: Double, keyboardWidth: Double) -> ThumbZone {
        x < (keyboardWidth * 0.5) ? .left : .right
    }

    /// Smooth linear warmup factor in `[0, 1]`: `min(1.0, Double(sampleCount) / Double(config.warmupTaps))`.
    @inline(__always)
    public func warmupScale(for zone: ThumbZone) -> Double {
        let count = zone == .left ? snapshot.leftCount : snapshot.rightCount
        guard count > 0 else { return 0.0 }
        return min(1.0, Double(count) / Double(config.warmupTaps))
    }

    /// Effective warmup-scaled relative offset `(dx, dy)` currently applied to `zone`.
    public func effectiveOffset(for zone: ThumbZone) -> (dx: Double, dy: Double) {
        let scale = warmupScale(for: zone)
        switch zone {
        case .left:
            return (dx: snapshot.leftDx * scale, dy: snapshot.leftDy * scale)
        case .right:
            return (dx: snapshot.rightDx * scale, dy: snapshot.rightDy * scale)
        }
    }

    /// Subtracts the learned two-thumb systematic bias from raw `(x, y)` before passing to
    /// `InvisibleTouchResolver`.
    ///
    /// When `isSecureInput == true` (or geometry inputs are invalid), returns `(x, y)` unchanged.
    public func compensatedPoint(
        x: Double,
        y: Double,
        keyboardWidth: Double,
        unitKeyWidth: Double,
        keyHeight: Double,
        isSecureInput: Bool = false
    ) -> (x: Double, y: Double) {
        guard !isSecureInput,
              x.isFinite, y.isFinite,
              keyboardWidth.isFinite, keyboardWidth > 0,
              unitKeyWidth.isFinite, unitKeyWidth > 0,
              keyHeight.isFinite, keyHeight > 0 else {
            return (x: x, y: y)
        }

        let zone = Self.zone(forX: x, keyboardWidth: keyboardWidth)
        let offset = effectiveOffset(for: zone)
        return (
            x: x - offset.dx * unitKeyWidth,
            y: y - offset.dy * keyHeight
        )
    }

    /// Feeds one confirmed, high-confidence tap into the appropriate thumb zone's EWMA estimator.
    ///
    /// Returns `true` iff the tap passed all safety gates and updated `snapshot`.
    @discardableResult
    public mutating func observeConfirmedTap(
        rawX: Double,
        rawY: Double,
        keyCenterX: Double,
        keyCenterY: Double,
        keyboardWidth: Double,
        unitKeyWidth: Double,
        keyHeight: Double,
        isSecureInput: Bool = false
    ) -> Bool {
        guard !isSecureInput,
              rawX.isFinite, rawY.isFinite,
              keyCenterX.isFinite, keyCenterY.isFinite,
              keyboardWidth.isFinite, keyboardWidth > 0,
              unitKeyWidth.isFinite, unitKeyWidth > 0,
              keyHeight.isFinite, keyHeight > 0 else {
            return false
        }

        let relDx = (rawX - keyCenterX) / unitKeyWidth
        let relDy = (rawY - keyCenterY) / keyHeight

        // Anti-drift outlier rejection: ignore wild typos / stray touches beyond ±0.65 key sizes.
        guard abs(relDx) <= config.maxAcceptedRelativeDelta,
              abs(relDy) <= config.maxAcceptedRelativeDelta else {
            return false
        }

        let alpha = config.alpha
        let clampLimit = config.maxOffsetClamp
        @inline(__always)
        func clamped(_ value: Double) -> Double {
            min(max(value, -clampLimit), clampLimit)
        }

        switch Self.zone(forX: rawX, keyboardWidth: keyboardWidth) {
        case .left:
            snapshot.leftDx = clamped((1.0 - alpha) * snapshot.leftDx + alpha * relDx)
            snapshot.leftDy = clamped((1.0 - alpha) * snapshot.leftDy + alpha * relDy)
            snapshot.leftCount = Snapshot.incremented(snapshot.leftCount)
        case .right:
            snapshot.rightDx = clamped((1.0 - alpha) * snapshot.rightDx + alpha * relDx)
            snapshot.rightDy = clamped((1.0 - alpha) * snapshot.rightDy + alpha * relDy)
            snapshot.rightCount = Snapshot.incremented(snapshot.rightCount)
        }
        return true
    }

    /// Convenience overload accepting a `PendingTap`.
    @discardableResult
    public mutating func observeConfirmedTap(_ tap: PendingTap, isSecureInput: Bool = false) -> Bool {
        observeConfirmedTap(
            rawX: tap.rawX,
            rawY: tap.rawY,
            keyCenterX: tap.keyCenterX,
            keyCenterY: tap.keyCenterY,
            keyboardWidth: tap.keyboardWidth,
            unitKeyWidth: tap.unitKeyWidth,
            keyHeight: tap.keyHeight,
            isSecureInput: isSecureInput
        )
    }

    /// Stages a newly committed character tap in the 1-tap pending buffer while confirming any prior
    /// un-backspaced pending tap.
    ///
    /// When `isSecureInput == true`, clears any pending tap and performs zero updates.
    /// Returns `true` iff a prior pending tap was confirmed and updated `snapshot`.
    @discardableResult
    public mutating func recordTap(_ tap: PendingTap, isSecureInput: Bool = false) -> Bool {
        if isSecureInput {
            pendingTap = nil
            return false
        }
        let priorUpdated: Bool
        if let prior = pendingTap {
            priorUpdated = observeConfirmedTap(prior, isSecureInput: false)
        } else {
            priorUpdated = false
        }
        pendingTap = tap
        return priorUpdated
    }

    /// Discards the staged pending tap (called on Backspace or Secure Input transition) so a
    /// corrected typo NEVER poisons the EWMA grip offset.
    public mutating func cancelPendingTap() {
        pendingTap = nil
    }

    /// Confirms and clears the staged pending tap (called on Space / Enter / Punctuation /
    /// Candidate commit / View disappear when not preceded by Backspace).
    ///
    /// Returns `true` iff a pending tap existed, passed safety gates, and updated `snapshot`.
    @discardableResult
    public mutating func confirmPendingTap(isSecureInput: Bool = false) -> Bool {
        guard let tap = pendingTap else { return false }
        pendingTap = nil
        return observeConfirmedTap(tap, isSecureInput: isSecureInput)
    }

    /// Resets both thumb zones to zero offset / zero count and clears any pending tap.
    public mutating func reset() {
        snapshot = .zero
        pendingTap = nil
    }
}
