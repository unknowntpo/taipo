import SwiftUI

/// 「隱私與授權」.
struct PrivacyPage: View {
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
        }
        .navigationTitle(SettingsPage.privacy.title)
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
    }
}
