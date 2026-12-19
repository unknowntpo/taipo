import SwiftUI
import TaipoIOSShared

/// 「外觀與震動」: keycaps and haptics.
struct LookAndFeelPage: View {
    @ObservedObject var model: AppModel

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
                Toggle(isOn: $model.homingHapticsEnabled) {
                    SettingsRowLabel(title: "定位鍵加強震動", caption: "ㄑ 和 ㄨ 的震動比其他鍵強")
                }
                .accessibilityIdentifier("homingHapticsToggle")
                .disabled(!model.hapticsEnabled)
            } header: {
                SettingsCaption("震動")
            }
        }
        .navigationTitle(SettingsPage.look.title)
    }

    private static func title(_ mode: IOSKeycapLegendMode) -> String {
        switch mode {
        case .staticDualColor: "注音＋英文（雙色高對比，推薦）"
        case .dynamicAutoSwap: "自動放大英文（打英文時切換主角）"
        }
    }
}
