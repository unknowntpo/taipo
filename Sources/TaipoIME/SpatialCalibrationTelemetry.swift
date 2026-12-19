import Foundation

/// Spec 058 SB28: numeric-only trial telemetry for the `SpatialCalibrationVariant` switch.
///
/// Holds three saturating counts for ONE variant (`SpatialCalibrationTelemetryPair` keeps one per variant):
/// committed character taps, Backspaces, and taps where the
/// selected (foreground) calibrator and the other (background) one would pick different geometric keys.
/// The last one is a divergence rate: both calibrators learn from the foreground's labels, so it is NOT a
/// counterfactual error rate. Zero characters, zero key labels, zero timestamps. Secure Input never counts.
public struct SpatialCalibrationTelemetry: Equatable, Sendable {
    public private(set) var variant: SpatialCalibrationVariant
    public private(set) var taps: Int
    public private(set) var backspaces: Int
    public private(set) var divergences: Int

    public init(variant: SpatialCalibrationVariant, taps: Int = 0, backspaces: Int = 0, divergences: Int = 0) {
        self.variant = variant
        self.taps = max(taps, 0)
        self.backspaces = max(backspaces, 0)
        self.divergences = min(max(divergences, 0), self.taps)
    }

    /// Backspaces per committed tap (`0` before the first tap).
    public var backspaceRate: Double { taps > 0 ? Double(backspaces) / Double(taps) : 0 }
    /// Foreground–background divergences per committed tap (`0` before the first tap).
    public var divergenceRate: Double { taps > 0 ? Double(divergences) / Double(taps) : 0 }

    @inline(__always)
    private static func incremented(_ n: Int) -> Int { n < Int.max ? n + 1 : Int.max }

    /// Counts one committed tap. Returns `false` (no change) in Secure Input.
    @discardableResult
    public mutating func recordTap(diverged: Bool, isSecureInput: Bool) -> Bool {
        guard !isSecureInput else { return false }
        taps = Self.incremented(taps)
        if diverged { divergences = min(Self.incremented(divergences), taps) }
        return true
    }

    /// Counts one Backspace. Returns `false` (no change) in Secure Input.
    @discardableResult
    public mutating func recordBackspace(isSecureInput: Bool) -> Bool {
        guard !isSecureInput else { return false }
        backspaces = Self.incremented(backspaces)
        return true
    }

}

/// Spec 059 TC1: the trial telemetry of BOTH variants, side by side. Each variant counts only the taps
/// and Backspaces made while it was the selected (foreground) calibrator, so the two rates never mix and
/// switching the variant never clears the other side. Numbers only; Secure Input never counts.
public struct SpatialCalibrationTelemetryPair: Equatable, Sendable {
    public private(set) var twoZone: SpatialCalibrationTelemetry
    public private(set) var hierarchical: SpatialCalibrationTelemetry

    public init(twoZone: SpatialCalibrationTelemetry? = nil, hierarchical: SpatialCalibrationTelemetry? = nil) {
        // Each slot always carries its own variant, whatever the caller passed.
        let a = twoZone ?? SpatialCalibrationTelemetry(variant: .twoZone)
        let b = hierarchical ?? SpatialCalibrationTelemetry(variant: .hierarchical)
        self.twoZone = SpatialCalibrationTelemetry(variant: .twoZone, taps: a.taps, backspaces: a.backspaces,
                                                   divergences: a.divergences)
        self.hierarchical = SpatialCalibrationTelemetry(variant: .hierarchical, taps: b.taps, backspaces: b.backspaces,
                                                        divergences: b.divergences)
    }

    public subscript(variant: SpatialCalibrationVariant) -> SpatialCalibrationTelemetry {
        variant == .twoZone ? twoZone : hierarchical
    }

    /// `true` when no count is stored on either side.
    public var isEmpty: Bool {
        [twoZone, hierarchical].allSatisfy { $0.taps == 0 && $0.backspaces == 0 && $0.divergences == 0 }
    }

    /// Counts one committed tap for `variant`. Returns `false` (no change) in Secure Input.
    @discardableResult
    public mutating func recordTap(variant: SpatialCalibrationVariant, diverged: Bool, isSecureInput: Bool) -> Bool {
        variant == .twoZone
            ? twoZone.recordTap(diverged: diverged, isSecureInput: isSecureInput)
            : hierarchical.recordTap(diverged: diverged, isSecureInput: isSecureInput)
    }

    /// Counts one Backspace for `variant`. Returns `false` (no change) in Secure Input.
    @discardableResult
    public mutating func recordBackspace(variant: SpatialCalibrationVariant, isSecureInput: Bool) -> Bool {
        variant == .twoZone
            ? twoZone.recordBackspace(isSecureInput: isSecureInput)
            : hierarchical.recordBackspace(isSecureInput: isSecureInput)
    }

    // MARK: Stored record (Spec 059 TC2)

    private struct Counts: Codable {
        var taps: Int
        var backspaces: Int
        var divergences: Int
    }

    /// One JSON value: the reset generation and both slots. The single-slot fields are the Spec 058 record
    /// (`variant` + its counts); they are only read, never written.
    private struct Record: Codable {
        var generation: Int
        var twoZone: Counts?
        var hierarchical: Counts?
        var variant: String?
        var taps: Int?
        var backspaces: Int?
        var divergences: Int?
    }

    /// The stored record: `{"generation":…,"twoZone":{…},"hierarchical":{…}}`.
    public func encodedRecord(generation: Int) throws -> Data {
        func counts(_ t: SpatialCalibrationTelemetry) -> Counts {
            Counts(taps: t.taps, backspaces: t.backspaces, divergences: t.divergences)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(Record(generation: generation, twoZone: counts(twoZone),
                                         hierarchical: counts(hierarchical)))
    }

    /// Reads a stored record: both slots, or a Spec 058 single-slot record, whose counts go to its own
    /// variant's slot (the other slot starts at zero). `nil` when the data is unreadable.
    public static func decodeRecord(_ data: Data) -> (generation: Int, telemetry: SpatialCalibrationTelemetryPair)? {
        guard let r = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        func slot(_ variant: SpatialCalibrationVariant, _ c: Counts?) -> SpatialCalibrationTelemetry? {
            c.map { SpatialCalibrationTelemetry(variant: variant, taps: $0.taps, backspaces: $0.backspaces,
                                                divergences: $0.divergences) }
        }
        if r.twoZone != nil || r.hierarchical != nil {
            return (r.generation, SpatialCalibrationTelemetryPair(twoZone: slot(.twoZone, r.twoZone),
                                                                  hierarchical: slot(.hierarchical, r.hierarchical)))
        }
        guard let raw = r.variant, let variant = SpatialCalibrationVariant(rawValue: raw) else {
            return (r.generation, SpatialCalibrationTelemetryPair())
        }
        let legacy = SpatialCalibrationTelemetry(variant: variant, taps: r.taps ?? 0, backspaces: r.backspaces ?? 0,
                                                 divergences: r.divergences ?? 0)
        return (r.generation, variant == .twoZone ? SpatialCalibrationTelemetryPair(twoZone: legacy)
                                                  : SpatialCalibrationTelemetryPair(hierarchical: legacy))
    }
}

extension SwitchableSpatialCalibrator {
    /// Spec 058 SB27/SB28: the touch point shifted by the selected (foreground) calibrator, plus whether the
    /// other (background) calibrator's point lands on a different geometric key. Secure Input returns the raw
    /// point and `diverged == false`.
    public func resolvePoint(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        layout: HSBKeyLayout,
        unitKeyWidth: Double,
        keyHeight: Double
    ) -> (point: (x: Double, y: Double), diverged: Bool) {
        let foreground = compensatedPoint(x: x, y: y, layout: layout, unitKeyWidth: unitKeyWidth, keyHeight: keyHeight)
        guard !isSecureInput else { return (foreground, false) }
        var other = self
        other.variant = variant == .twoZone ? .hierarchical : .twoZone
        let background = other.compensatedPoint(x: x, y: y, layout: layout, unitKeyWidth: unitKeyWidth, keyHeight: keyHeight)
        let a = InvisibleTouchResolver.geometricKey(atX: foreground.x, y: foreground.y, keys: keys)?.char
        let b = InvisibleTouchResolver.geometricKey(atX: background.x, y: background.y, keys: keys)?.char
        return (foreground, a != b)
    }
}
