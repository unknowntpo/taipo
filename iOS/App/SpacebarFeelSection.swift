import SwiftUI
import TaipoIOSShared
import UIKit

/// Spec 061 GL1–GL4 + HT1: the developer page「空白鍵手感」 for the spacebar glide. The four trial flags are
/// stored in the App Group and read by the keyboard; the try-out strip plays the chosen haptic.
struct SpacebarFeelSection: View {
    static let hapticNote = "滑空白鍵移動游標時，每移一格震一下"

    private let settings: IOSKey2TextSettings
    @State private var speedMode: SpacebarGlideSpeedMode
    @State private var hapticStyle: SpacebarGlideHapticStyle
    @State private var cooldown: Bool
    @State private var composingBehavior: ComposingGlideBehavior

    init(settings: IOSKey2TextSettings = IOSKey2TextSettings()) {
        self.settings = settings
        _speedMode = State(initialValue: settings.glideSpeedMode)
        _hapticStyle = State(initialValue: settings.glideHapticStyle)
        _cooldown = State(initialValue: settings.glideHapticCooldownEnabled)
        _composingBehavior = State(initialValue: settings.composingGlideBehavior)
    }

    var body: some View {
        Section {
            SettingsChoiceRow(
                title: "滑移速度", value: SettingsChoiceRow<SpacebarGlideSpeedMode>.short(speedMode.displayTitle), selection: Binding(get: { speedMode }, set: { speedMode = $0; settings.glideSpeedMode = $0 }),
                options: SpacebarGlideSpeedMode.allCases.map { ($0, $0.displayTitle) })
            .accessibilityIdentifier("glideSpeedModePicker")

            SettingsChoiceRow(
                title: "滑移震動", value: SettingsChoiceRow<SpacebarGlideHapticStyle>.short(hapticStyle.displayTitle), selection: Binding(get: { hapticStyle }, set: { hapticStyle = $0; settings.glideHapticStyle = $0 }),
                options: SpacebarGlideHapticStyle.allCases.map { ($0, $0.displayTitle) })
            .accessibilityIdentifier("glideHapticStylePicker")
            SettingsCaption(Self.hapticNote)
                .accessibilityIdentifier("glideHapticNote")

            Toggle("防連震（30 ms）", isOn: $cooldown)
                .onChange(of: cooldown) { _, new in settings.glideHapticCooldownEnabled = new }
                .accessibilityIdentifier("glideHapticCooldownToggle")

            SettingsChoiceRow(
                title: "組字中滑空白鍵", value: SettingsChoiceRow<ComposingGlideBehavior>.short(composingBehavior.displayTitle), selection: Binding(get: { composingBehavior }, set: { composingBehavior = $0; settings.composingGlideBehavior = $0 }),
                options: ComposingGlideBehavior.allCases.map { ($0, $0.displayTitle) })
            .accessibilityIdentifier("composingGlideBehaviorPicker")

            SpacebarHapticTryOutView(speedMode: speedMode, hapticStyle: hapticStyle)
        } footer: {
            SettingsCaption("鍵盤下次讀取設定時生效。試震條用上面選的滑移震動")
        }
    }
}

/// HT1: a mock spacebar that plays the haptic chosen in 「滑移震動」.
@MainActor
final class SpacebarHapticTryOut: ObservableObject {
    @Published private(set) var steps = 0
    private(set) var impact: (style: SpacebarGlideHapticStyle, generator: UIImpactFeedbackGenerator)?
    private let selection = UISelectionFeedbackGenerator()

    func resetCount() { steps = 0 }

    func step(_ count: Int, style: SpacebarGlideHapticStyle) {
        steps += count
        guard let intensity = style.intensity else {
            selection.selectionChanged()
            selection.prepare()
            return
        }
        if impact?.style != style { impact = (style, UIImpactFeedbackGenerator(style: Self.impactStyle(for: style))) }
        impact?.generator.impactOccurred(intensity: intensity)
        impact?.generator.prepare()
    }

    /// The same mapping as the keyboard (`KeyboardModel.impactStyle(for:)`).
    static func impactStyle(for style: SpacebarGlideHapticStyle) -> UIImpactFeedbackGenerator.FeedbackStyle {
        switch style {
        case .rigidSoft: .rigid
        case .softFirm: .soft
        case .mediumFirm, .selection: .medium
        }
    }
}

struct SpacebarHapticTryOutView: View {
    let speedMode: SpacebarGlideSpeedMode
    let hapticStyle: SpacebarGlideHapticStyle
    @StateObject private var tryOut = SpacebarHapticTryOut()
    @State private var stepper = SpacebarGlideStepper(mode: .defaultMode)
    @State private var dragging = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("試震").font(.subheadline.weight(.semibold))
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(dragging ? Color.settingsAccent.opacity(0.18) : Color(.tertiarySystemFill))
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").accessibilityHidden(true)
                    Text("左右滑動 · \(tryOut.steps) 步").font(.subheadline.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                }
                .foregroundStyle(.settingsSecondaryText)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !dragging {
                            dragging = true
                            stepper = SpacebarGlideStepper(mode: speedMode)
                        }
                        let steps = stepper.update(translation: Double(value.translation.width),
                                                   time: ProcessInfo.processInfo.systemUptime)
                        if steps != 0 { tryOut.step(abs(steps), style: hapticStyle) }
                    }
                    .onEnded { _ in dragging = false }
            )
            .accessibilityElement()
            .accessibilityLabel("模擬空白鍵，\(tryOut.steps) 步")
            .accessibilityAction(named: "試震一次") { tryOut.step(1, style: hapticStyle) }
            .accessibilityIdentifier("hapticTryOutStrip")

            Button("歸零") { tryOut.resetCount() }
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("hapticTryOutReset")
        }
        .padding(.vertical, 4)
    }
}
