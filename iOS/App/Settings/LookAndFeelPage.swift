import SwiftUI
import TaipoIOSShared

struct LookAndFeelPage: View {
    @ObservedObject var model: AppModel
    @State private var preset = IOSKey2TextSettings().keyHapticPreset
    @State private var feedback: IOSKeyHapticFeedback?
    private let settings = IOSKey2TextSettings()

    var body: some View {
        Form {
            Section {
                SettingsChoiceRow(
                    title: "鍵帽顯示",
                    value: model.keycapLegendMode == .staticDualColor ? "注音＋英文" : "自動放大英文",
                    selection: $model.keycapLegendMode,
                    options: IOSKeycapLegendMode.allCases.map { ($0, Self.title($0)) })
                    .accessibilityIdentifier("keycapLegendModePicker")
            } header: {
                SettingsCaption("外觀")
            }
            Section {
                Toggle("按鍵震動", isOn: $model.hapticsEnabled)
                SettingsChoiceRow(
                    title: "按鍵震感",
                    value: Self.title(preset),
                    selection: Binding(get: { preset }, set: { selected in
                        preset = selected
                        settings.keyHapticPreset = selected
                        playPreview()
                    }),
                    options: IOSKeyHapticPreset.allCases.map { ($0, Self.title($0)) }
                )
                .accessibilityLabel("按鍵震感")
                .accessibilityValue(Self.title(preset))
                .accessibilityIdentifier("keyHapticPresetPicker")
                Toggle(isOn: $model.homingHapticsEnabled) {
                    SettingsRowLabel(title: "定位鍵加強震動", caption: "ㄑ 和 ㄨ 的震動比其他鍵強")
                }
                .accessibilityIdentifier("homingHapticsToggle")
                .disabled(!model.hapticsEnabled)
                Button { playPreview() } label: {
                    SettingsRowLabel(title: "試按一般鍵")
                        .frame(minHeight: SettingsMetrics.minimumRowHeight)
                }
                .accessibilityIdentifier("keyHapticPreviewRegular")
                .disabled(!model.hapticsEnabled)
                Button { playPreview("f") } label: {
                    SettingsRowLabel(title: "試按定位鍵")
                        .frame(minHeight: SettingsMetrics.minimumRowHeight)
                }
                .accessibilityIdentifier("keyHapticPreviewHoming")
                .disabled(!model.hapticsEnabled || !model.homingHapticsEnabled)
            } header: {
                SettingsCaption("震動")
            }
        }
        .navigationTitle(SettingsPage.look.title)
        .onAppear {
            preset = settings.keyHapticPreset
            if feedback == nil { feedback = IOSKeyHapticFeedback() }
            if model.hapticsEnabled {
                feedback?.prepare(preset.regular)
                if model.homingHapticsEnabled { feedback?.prepare(preset.homing) }
            }
        }
    }

    private func playPreview(_ key: Character? = nil) {
        guard let pulse = preset.pulse(for: key, enabled: model.hapticsEnabled,
                                      homingEnabled: model.homingHapticsEnabled) else { return }
        feedback?.play(pulse)
    }

    private static func title(_ preset: IOSKeyHapticPreset) -> String {
        switch preset {
        case .c: "細緻刻度（預設）"
        case .a: "輕快"
        case .b: "溫潤"
        case .d: "紮實"
        }
    }

    private static func title(_ mode: IOSKeycapLegendMode) -> String {
        switch mode {
        case .staticDualColor: "注音＋英文（雙色高對比，推薦）"
        case .dynamicAutoSwap: "自動放大英文（打英文時切換主角）"
        }
    }
}
