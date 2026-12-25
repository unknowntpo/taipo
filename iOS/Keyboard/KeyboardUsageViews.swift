import SwiftUI
import TaipoIOSShared

/// Spec 063 colors; contrast is computed in `IOSKeyboardUsageTests`.
enum KeyboardUsageColors {
    /// The usage line on the spacebar keycap.
    static func line(_ level: KeyboardUsage.Level, dark: Bool) -> UInt32 {
        switch level {
        case .normal: dark ? 0xC7CCD4 : 0x475569
        case .warning: dark ? 0xFDBA74 : 0xB45309
        case .critical: dark ? 0xFCA5A5 : 0xB91C1C
        }
    }

    /// The status dot on the draft rail (a graphic, ≥ 3:1).
    static func dot(_ state: IOSKey2TextEngineState, key2TextEnabled: Bool, secureInput: Bool, dark: Bool) -> UInt32 {
        let green: UInt32 = dark ? 0x4ADE80 : 0x15803D
        let gray: UInt32 = dark ? 0x9CA3AF : 0x6B7280
        if secureInput { return green }
        guard key2TextEnabled else { return gray }
        switch state {
        case .ready: return green
        case .loading: return dark ? 0xFB923C : 0xC2410C
        case .unloaded: return dark ? 0x60A5FA : 0x2563EB
        default: return gray
        }
    }
}

/// Spec 063 US1: 「●」, the switch for the usage line; 「● v4.2」 while the line is on. Developer Mode only, idle row only.
struct KeyboardUsageBadge: View {
    static let hitSize = CGSize(width: 36, height: 36)
    static func label(showing: Bool) -> String { showing ? "隱藏鍵盤用量" : "顯示鍵盤用量" }

    @ObservedObject var model: KeyboardModel
    let palette: DraftRailPalette

    var body: some View {
        Button { model.toggleUsage() } label: {
            HStack(spacing: 3) {
                Circle()
                    .fill(Color(hex: KeyboardUsageColors.dot(
                        model.engineState, key2TextEnabled: model.key2TextEnabled,
                        secureInput: model.isSecureInput, dark: palette.colorScheme == .dark)))
                    .frame(width: 5, height: 5)
                if model.showsUsage, !model.modelVariantTag.isEmpty {
                    Text(model.modelVariantTag)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            // Leading: the dot stays where it is when the name comes and goes.
            .frame(minWidth: Self.hitSize.width, minHeight: Self.hitSize.height, alignment: .leading)
            // As wide as the name: the row would otherwise give it half of the free space, and the name would run into the punctuation.
            .fixedSize(horizontal: true, vertical: false)
            .background(Color.black.opacity(1.0 / 255.0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.label(showing: model.showsUsage))
        .accessibilityIdentifier("usageBadge")
    }
}

/// Spec 063 US2: the usage line in the lower left corner of the spacebar. It takes no touches and
/// VoiceOver skips it.
struct KeyboardUsageLine: View {
    static let fontSize: CGFloat = 9

    @ObservedObject var monitor: KeyboardUsageMonitor
    let colorScheme: ColorScheme

    var body: some View {
        if let usage = monitor.usage {
            Text(usage.text)
                .font(.system(size: Self.fontSize, weight: usage.level == .critical ? .bold : .regular).monospacedDigit())
                .foregroundStyle(Color(hex: KeyboardUsageColors.line(usage.level, dark: colorScheme == .dark)))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.leading, 5)
                .padding(.trailing, 2)
                .padding(.bottom, 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
