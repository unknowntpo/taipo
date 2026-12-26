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
    /// What the last letter ended with, below 「回報問題」.
    let feedbackOutcome: TouchProfilingMailOutcome?
    let onFeedback: () -> Void

    var body: some View {
        Form {
            VoiceNoticeSection(model: model, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: onBackToSession)
            ForEach(Self.groups, id: \.self) { pages in
                Section {
                    if pages.contains(.privacy) { feedbackRows }
                    ForEach(pages, id: \.self) { row($0) }
                    if pages.contains(.privacy) {
                        SettingsVersionRow(details: SettingsVersionDetails(info: Bundle.main.infoDictionary ?? [:]))
                            .accessibilityIdentifier("versionFooter")
                    }
                }
            }
            Section {
                Toggle("開發者／實驗功能", isOn: $model.developerModeEnabled)
                    .accessibilityIdentifier("developerModeToggle")
                if showsDeveloper { row(.developer) }
            } footer: {
                SettingsCaption("開啟後，鍵盤會記錄記憶體用量、操作次數、時間和檢查結果，不含打的字。關閉後停止記錄，部分實驗功能也會停用；設定和舊紀錄會保留")
            }
        }
    }

    /// Opens the letter with one tap, so it has no arrow.
    @ViewBuilder private var feedbackRows: some View {
        Button(action: onFeedback) { SettingsRowLabel(title: "回報問題", icon: "envelope") }
            .accessibilityHint("寫信給 Taipo")
            .accessibilityIdentifier("feedbackButton")
        if let feedbackOutcome {
            Label(feedbackOutcome.letterNotice, systemImage: feedbackOutcome.systemImage)
                .font(.footnote)
                .foregroundStyle(feedbackOutcome.isFailure ? .settingsDestructive : .settingsSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("feedbackOutcome")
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
