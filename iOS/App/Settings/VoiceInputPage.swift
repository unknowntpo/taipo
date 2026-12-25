import SwiftUI
import TaipoIOSShared

/// 「語音輸入」: the offline model and the standby switch.
struct VoiceInputPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var manager: IOSQwen3ASRModelManager
    let isVoiceSessionActive: Bool
    let onBackToSession: () -> Void

    private var developerMode: Bool { model.developerModeEnabled }

    /// The state in a few words, also on the home page.
    static func summary(_ state: IOSQwen3ASRModelManager.State) -> String {
        switch state {
        case .notInstalled: "未下載"
        case let .downloading(progress, _, _, _): "下載中 \(Int((progress * 100).rounded()))%"
        case .verifying: "檢查中"
        case .ready: "已下載"
        case .failed: "下載失敗"
        }
    }

    var body: some View {
        Form {
            VoiceNoticeSection(model: model, isVoiceSessionActive: isVoiceSessionActive, isVoicePage: true, onBackToSession: onBackToSession)
            Section {
                modelRows
            } footer: {
                if case .ready = manager.state {
                    MicKeyHint(text: "語音鍵：開始離線語音。錄音中可切回原 App 繼續講，說完按「完成」上字")
                        .font(.footnote)
                        .foregroundStyle(.settingsSecondaryText)
                }
            }
            Section {
                Toggle("跨 App 語音待命", isOn: $model.s2Enabled)
                    .accessibilityIdentifier("s2Toggle")
            } footer: {
                SettingsCaption("第一次喚醒麥克風後，10 分鐘內可在各 App 直接講。閒置 2 分鐘自動關閉")
            }
        }
        .navigationTitle(SettingsPage.voice.title)
    }

    private func status(_ caption: String) -> some View {
        SettingsRowLabel(title: "離線語音模型", caption: caption, value: Self.summary(manager.state))
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var modelRows: some View {
        switch manager.state {
        case .notInstalled:
            status("約 940 MB，下載後不用網路")
            if developerMode { SettingsCaption("Qwen3-ASR 0.6B · Apache-2.0 · 純 CPU · 6 檔 SHA-256") }
            Button("下載模型") { manager.startDownload() }
                .accessibilityIdentifier("qwen3DownloadButton")

        case let .downloading(progress, currentFile, completedBytes, totalBytes):
            status(String(format: "%.1f / %.1f MB", Self.megabytes(completedBytes), Self.megabytes(totalBytes)))
            ProgressView(value: min(max(progress, 0), 1))
                .accessibilityLabel("下載進度")
            if developerMode { SettingsCaption("檔案：\(currentFile)") }
            cancelButton

        case let .verifying(currentFile):
            status("正在檢查下載的檔案")
            if developerMode { SettingsCaption("SHA-256：\(currentFile)") }
            cancelButton

        case let .ready(totalBytes):
            status(String(format: "佔用 %.0f MB，不佔 iCloud 備份空間", Self.megabytes(totalBytes)))
                .accessibilityIdentifier("qwen3ModelReadyLabel")
            if developerMode { SettingsCaption("Qwen3-ASR 0.6B · Apache-2.0 · 6 檔 SHA-256 相符") }
            ConfirmedButton(
                title: "刪除模型", question: "刪除模型？", verb: "刪除",
                message: ModelDeletion.message(
                    discardsRecording: model.isRecording || model.code == .recognizing, endsStandby: model.s2Active),
                id: "qwen3DeleteButton") { manager.deleteModel() }

        case let .failed(message):
            status(message)
            SettingsCaption("約 940 MB，接著上次進度下載")
            Button("重新下載") { manager.startDownload() }
                .accessibilityIdentifier("qwen3DownloadButton")
        }
    }

    private var cancelButton: some View {
        Button("取消下載") { manager.cancelDownload() }
            .accessibilityIdentifier("qwen3CancelDownloadButton")
    }

    private static func megabytes(_ bytes: Int64) -> Double { Double(bytes) / 1_048_576 }
}
