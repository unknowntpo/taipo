import UIKit

/// Key feedback presets. Raw values match the existing App Group settings.
public enum IOSKeyHapticPreset: String, CaseIterable {
    case c = "C", a = "A", b = "B", d = "D"

    public static let defaultPreset: Self = .c

    public enum ImpactStyle: Equatable {
        case light, medium, soft, heavy
    }

    public enum Pulse: Equatable {
        case impact(ImpactStyle, CGFloat)
        case selection
    }

    public var regular: Pulse {
        switch self {
        case .a: .impact(.light, 0.80)
        case .b: .impact(.soft, 0.85)
        case .c: .selection
        case .d: .impact(.soft, 1.00)
        }
    }

    public var homing: Pulse {
        switch self {
        case .a: .impact(.medium, 0.80)
        case .b: .impact(.medium, 0.85)
        case .c: .impact(.soft, 0.95)
        case .d: .impact(.heavy, 0.75)
        }
    }

    public func pulse(for key: Character?, enabled: Bool, homingEnabled: Bool) -> Pulse? {
        guard enabled else { return nil }
        if homingEnabled, let key, IOSKeyboardHomingKey.isHomingKey(key) {
            return homing
        }
        return regular
    }
}

/// Keeps every generator for the life of its owner. Profile changes only select and prepare it.
@MainActor
public final class IOSKeyHapticFeedback {
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let soft = UIImpactFeedbackGenerator(style: .soft)
    private let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private let selection = UISelectionFeedbackGenerator()

    public init() {}

    public func prepare(_ pulse: IOSKeyHapticPreset.Pulse) {
        switch pulse {
        case let .impact(style, _): impactGenerator(for: style).prepare()
        case .selection: selection.prepare()
        }
    }

    public func play(_ pulse: IOSKeyHapticPreset.Pulse) {
        switch pulse {
        case let .impact(style, intensity): impactGenerator(for: style).impactOccurred(intensity: intensity)
        case .selection: selection.selectionChanged()
        }
        prepare(pulse)
    }

    private func impactGenerator(for style: IOSKeyHapticPreset.ImpactStyle) -> UIImpactFeedbackGenerator {
        switch style {
        case .light: light
        case .medium: medium
        case .soft: soft
        case .heavy: heavy
        }
    }
}
