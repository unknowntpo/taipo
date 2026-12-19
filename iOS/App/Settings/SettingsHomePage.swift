import SwiftUI
import TaipoIOSShared

/// The first page: categories with a short summary, the version, and the developer switch.
struct SettingsHomePage: View {
    static let groups: [[SettingsPage]] = [[.tryOut, .setup], [.look, .slip, .voice, .trial], [.privacy]]

    @ObservedObject var model: AppModel
    @ObservedObject var voiceModel: IOSQwen3ASRModelManager
    let trialCount: Int
    let showsDeveloper: Bool
    let isVoiceSessionActive: Bool
    let onBackToSession: () -> Void

    var body: some View {
        Form {
            VoiceNoticeSection(model: model, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: onBackToSession)
            ForEach(Self.groups, id: \.self) { pages in
                Section {
                    ForEach(pages, id: \.self) { row($0) }
                    if pages.contains(.privacy) {
                        SettingsRowLabel(
                            title: "版本",
                            value: AppModel.versionText(info: Bundle.main.infoDictionary ?? [:], developerMode: model.developerModeEnabled),
                            icon: "info.circle")
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("versionFooter")
                    }
                }
            }
            Section {
                Toggle("開發者／實驗功能", isOn: $model.developerModeEnabled)
                    .accessibilityIdentifier("developerModeToggle")
                if showsDeveloper { row(.developer) }
            } footer: {
                SettingsCaption("關閉只會隱藏選項，已套用的設定會保留")
            }
        }
    }

    private func row(_ page: SettingsPage) -> some View {
        NavigationLink(value: page) {
            SettingsRowLabel(title: page.title, value: summary(page), icon: page.icon)
        }
        .accessibilityIdentifier("settings-\(page.rawValue)")
    }

    private func summary(_ page: SettingsPage) -> String? {
        switch page {
        case .slip: SlipStatus(model).isOn ? "開" : "關"
        case .voice: VoiceInputPage.summary(voiceModel.state)
        case .trial: "開 \(trialCount) 項"
        default: nil
        }
    }
}
