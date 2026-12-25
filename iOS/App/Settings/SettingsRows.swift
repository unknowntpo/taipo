import SwiftUI
import TaipoIOSShared
import UIKit

// Spec 066: the colours of the main app, and the row and single-choice row of the settings pages.

/// Colours by purpose. Each pair is computed against the system grouped backgrounds in
/// `IOSSettingsCategoriesTests` (HP4): text ≥ 4.5:1, the switch ≥ 3:1.
extension Color {
    /// The only accent: actions, icons and links.
    static let settingsAccent = Color(light: 0x0A5FD0, dark: 0x6AAEFF)
    /// Captions, values, headers and footers. The system secondary colour is 3.44:1 on white.
    static let settingsSecondaryText = Color(light: 0x5F5F67, dark: 0xA9A9B2)
    /// Errors, and actions that cannot be undone.
    static let settingsDestructive = Color(light: 0xC4271C, dark: 0xFF7B70)
    /// A warning the user can fix now. System orange is 2.20:1 on white.
    static let settingsWarning = Color(light: 0x9A4A00, dark: 0xFFB454)
    /// Filled buttons with white text, the same in both modes: the accent is too light for it in dark mode.
    static let settingsPrimaryButton = Color(light: 0x0A5FD0, dark: 0x0A5FD0)
    static let settingsRecordingButton = Color(light: 0xC4271C, dark: 0xC4271C)
    /// The keys of the touch-test heatmap, as on the keyboard.
    static let settingsKeycap = Color(light: KeyboardColorTokens.lightKeyBackground, dark: KeyboardColorTokens.darkKeyBackground)
    /// A switch that is on. White text never sits on it.
    static let settingsSwitchOn = Color(light: 0x1F8A3D, dark: 0x2F9E50)

    private init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension ShapeStyle where Self == Color {
    static var settingsAccent: Color { Color.settingsAccent }
    static var settingsSecondaryText: Color { Color.settingsSecondaryText }
    static var settingsDestructive: Color { Color.settingsDestructive }
    static var settingsWarning: Color { Color.settingsWarning }
}

enum SettingsMetrics {
    static let minimumRowHeight: CGFloat = 52
    static let largeTitleScrollMargin: CGFloat = 12
}

extension View {
    func settingsLargeTitleSpacing() -> some View {
        contentMargins(.top, SettingsMetrics.largeTitleScrollMargin, for: .scrollContent)
    }
}

/// The system switch with the switch colour, so the accent of the page does not change it.
struct SettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(Color.settingsSwitchOn)
    }
}

/// Title, optional caption below it, optional value on the right. At accessibility text sizes the
/// value goes below the title, so nothing is cut (WCAG 1.4.4).
struct SettingsRowLabel: View {
    let title: String
    var caption: String?
    var value: String?
    var icon: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// One width for every icon, so the titles line up at every text size.
    @ScaledMetric(relativeTo: .body) private var iconWidth = 28

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        HStack(spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(.settingsAccent)
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
            }
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.primary)
                    if let caption { SettingsCaption(caption) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let value {
                    Text(value)
                        .foregroundStyle(.settingsSecondaryText)
                        .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                }
            }
        }
    }
}

extension View {
    /// The row's divider starts where the other dividers start, not at the row's first text.
    func fullWidthRowDivider() -> some View { alignmentGuide(.listRowSeparatorLeading) { _ in 0 } }
}

/// Small explanatory text: captions, footers and headers.
struct SettingsCaption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.settingsSecondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A button for what cannot be undone: it asks first (ADR 007). The dialog's button has the verb of the question.
struct ConfirmedButton: View {
    let title: String
    let question: String
    let verb: String
    let message: String
    let id: String
    let action: () -> Void
    @State private var asks = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button { asks = true } label: {
            Text(title).foregroundStyle(isEnabled ? .settingsDestructive : .settingsSecondaryText)
        }
        .accessibilityIdentifier(id)
        .confirmationDialog(question, isPresented: $asks, titleVisibility: .visible) {
            Button(verb, role: .destructive, action: action)
            Button("取消", role: .cancel) {}
        } message: {
            Text(message)
        }
    }
}

/// One choice out of a few: the row shows the current one and pushes a page with the native list.
struct SettingsChoiceRow<Value: Hashable>: View {
    let title: String
    /// The current choice on the row; nil when the row is already long.
    var value: String?
    var note: String?
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    /// An option's title without its closing 「（…）」, short enough for the row.
    static func short(_ title: String) -> String {
        guard title.hasSuffix("）"), let start = title.lastIndex(of: "（") else { return title }
        return String(title[..<start])
    }

    var body: some View {
        NavigationLink {
            Form {
                Section {
                    Picker(title, selection: $selection) {
                        ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } footer: {
                    if let note { SettingsCaption(note) }
                }
            }
            .navigationTitle(title)
        } label: {
            SettingsRowLabel(title: title, value: value)
        }
    }
}
