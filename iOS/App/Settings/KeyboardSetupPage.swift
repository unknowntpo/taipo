import SwiftUI

/// 「啟用鍵盤」: the two steps in the iPhone settings.
struct KeyboardSetupPage: View {
    var body: some View {
        Form {
            Section {
                SettingsRowLabel(title: "1. 新增 Taipo 鍵盤", caption: "設定 → 一般 → 鍵盤 → 新增鍵盤")
                    .accessibilityElement(children: .combine)
                SettingsRowLabel(title: "2. 開啟「允許完整取用」", caption: "語音輸入和觸控落點測試需要，一般打字不用")
                    .accessibilityElement(children: .combine)
                Button("前往系統設定") { MainView.openSystemSettings() }
                    .accessibilityIdentifier("openSystemSettingsButton")
            } footer: {
                SettingsCaption("本地 AI 在 iPhone 上執行，不上傳")
            }
        }
        .navigationTitle(SettingsPage.setup.title)
    }
}
