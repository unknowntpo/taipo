import SwiftUI
import UIKit

/// 「隱私與授權」.
struct PrivacyPage: View {
    @ObservedObject var model: AppModel
    @State private var outcome: AppModel.ClearOutcome?
    @State private var keyboardCopyCleared = true
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Section {
                if let privacyURL = URL(string: "https://taipo.dev/privacy") {
                    Link(destination: privacyURL) {
                        HStack(spacing: 12) {
                            SettingsRowLabel(title: "隱私權政策", value: "taipo.dev")
                            Image(systemName: "arrow.up.right").accessibilityHidden(true)
                        }
                    }
                    .accessibilityIdentifier("privacyPolicyLink")
                }
                NavigationLink {
                    ThirdPartyNoticesPage()
                } label: {
                    SettingsRowLabel(title: "第三方開源授權")
                }
                .accessibilityIdentifier("thirdPartyNoticesButton")
            } footer: {
                SettingsCaption("App 原始碼採用 Apache-2.0；內建模型權重另有授權")
            }
            Section {
                ConfirmedButton(
                    title: "清除檢查與語音紀錄", question: "清除檢查與語音紀錄？", verb: "清除",
                    message: "鍵盤檢查結果、引擎狀態和還沒插入的語音文字會刪除，無法復原",
                    id: "clearDeviceRecordsButton") {
                        outcome = model.clearDeviceRecords()
                        refresh()
                        UIAccessibility.post(notification: .announcement, argument: Self.status(outcome, keyboardCopyCleared: keyboardCopyCleared) ?? "")
                    }
                if let status = Self.status(outcome, keyboardCopyCleared: keyboardCopyCleared) {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(outcome == .failed ? .settingsDestructive : .settingsSecondaryText)
                        .accessibilityIdentifier("clearDeviceRecordsStatus")
                }
            } footer: {
                SettingsCaption("清除鍵盤檢查結果、引擎狀態和還沒插入的語音文字。繼續使用後會有新的紀錄")
            }
        }
        .navigationTitle(SettingsPage.privacy.title)
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, new in if new == .active { refresh() } }
    }

    private func refresh() { keyboardCopyCleared = model.deviceRecords.isKeyboardCopyCleared }

    /// Says 「已清除」 only when the keyboard has confirmed its own copy too.
    static func status(_ outcome: AppModel.ClearOutcome?, keyboardCopyCleared: Bool) -> String? {
        switch outcome {
        case .voiceBusy: return "語音還在錄製或辨識，結束後再清除"
        case .failed: return "還有資料沒刪掉，再按一次「清除檢查與語音紀錄」"
        case .cleared where keyboardCopyCleared: return "已清除"
        case .cleared, nil:
            if keyboardCopyCleared { return nil }
            return "鍵盤那份檢查結果還沒確認清除。先開啟「允許完整取用」，再叫出 Taipo 鍵盤，回來就會更新"
        }
    }
}

/// The bundled THIRD_PARTY_NOTICES.md, readable offline.
private struct ThirdPartyNoticesPage: View {
    private static let onlineURL = URL(string: "https://github.com/unknowntpo/taipo/blob/main/THIRD_PARTY_NOTICES.md")

    private static var bundledText: String? {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsCaption("App 使用的第三方開源元件與語料授權")
                if let text = Self.bundledText {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("thirdPartyNoticesContent")
                } else {
                    Text("無法讀取內建授權檔案，改看線上版本")
                }
                if let url = Self.onlineURL {
                    Link("在 GitHub 檢視最新版本", destination: url)
                        .frame(minHeight: SettingsMetrics.minimumRowHeight)
                }
            }
            .padding()
        }
        .navigationTitle("第三方開源授權")
        .navigationBarTitleDisplayMode(.inline)
        .contentMargins(.top, nil, for: .scrollContent)
    }
}
