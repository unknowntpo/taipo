import SwiftUI
import TaipoIOSShared
import UIKit

// Spec 066 Behavior 18, 「回報問題」: the system mail sheet, or a page to copy the letter on an iPhone without a
// mail account. The mail sheet, the recipient and the clipboard are the ones of the touch test.

extension FeedbackLetter {
    /// The letter for this app on this iPhone.
    @MainActor static func current(_ model: AppModel) -> FeedbackLetter {
        let details = SettingsVersionDetails(info: Bundle.main.infoDictionary ?? [:])
        let hasModel = model.bundledModelVariants.contains(model.modelVariant)
        return FeedbackLetter(version: details.version, build: details.build, system: UIDevice.current.systemVersion,
                              hardware: TouchProfilingSessionMetadata.hardwareModelIdentifier(),
                              modelTag: hasModel ? model.modelVariant.displayTag : nil)
    }
}

extension TouchProfilingMailOutcome {
    /// For a letter. `banner` is for a touch-test report. `.sent` only means that the mail app has the letter.
    var letterNotice: String {
        switch self {
        case .sent: "已交給郵件 App 寄出，謝謝回報"
        case .saved: "已存成草稿，可以到郵件 App 寄出"
        case .cancelled: "已取消，信件沒有寄出"
        case .failed: "信件沒有寄出，再按一次「回報問題」"
        }
    }
}

struct FeedbackSheet: View {
    let kind: MainScreen.Feedback
    @ObservedObject var model: AppModel
    @Binding var showsVoiceNotice: Bool
    let onFinish: (TouchProfilingMailOutcome) -> Void

    var body: some View {
        let letter = FeedbackLetter.current(model)
        switch kind {
        case .letter:
            VStack(spacing: 0) {
                // Closing the letter would lose what the user wrote, so a recording has its controls here.
                if model.isRecording || model.code == .recognizing { FeedbackRecordingControls(model: model) }
                else if showsVoiceNotice, let advice = LetterVoiceNotice.advice(model.code) {
                    FeedbackVoiceNotice(reason: model.statusText, advice: advice) { showsVoiceNotice = false }
                }
                TouchProfilingMailComposer(subject: letter.subject, body: letter.body) { result, error in
                    onFinish(TouchProfilingMailOutcome(result: result, error: error))
                }
                .ignoresSafeArea()
            }
            .interactiveDismissDisabled()
        case .copy:
            FeedbackPage(letter: letter)
        }
    }
}

/// 「完成」 and 「取消」 of the voice screen, above the letter that covers it.
private struct FeedbackRecordingControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = VoiceRecordingPalette(dark: colorScheme == .dark, increasedContrast: contrast == .increased)
        VoiceRecordingControls(
            placement: .app, recognizing: model.code == .recognizing, elapsedSeconds: model.voiceElapsedSeconds,
            level: model.audioLevel, preview: "",
            cancel: { model.cancel() }, finish: { model.stop() }
        )
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .background(VoiceRecordingPalette.color(palette.canvas))
    }
}

/// Why the voice key recorded nothing, above the letter that covers the notice of the page (`VoiceNoticeSection`).
struct FeedbackVoiceNotice: View {
    let reason: String
    let advice: String
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            // With large text and the keyboard up the words scroll, so the button and the letter stay on the screen.
            ViewThatFits(in: .vertical) {
                words
                ScrollView { words }
            }
            Button("關閉提示", action: onClose)
                .buttonStyle(VoiceCapsuleButtonStyle(icon: "xmark", outlineInIncreasedContrast: true))
                .accessibilityIdentifier("feedbackVoiceClose")
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .onChange(of: reason, initial: true) {
            UIAccessibility.post(notification: .announcement, argument: "\(reason)。\(advice)")
        }
    }

    private var words: some View {
        SettingsRowLabel(title: reason, caption: advice, icon: "mic.slash")
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("feedbackVoiceNotice")
    }
}

/// What the page can copy.
enum FeedbackCopy: CaseIterable {
    case letter, address

    var title: String {
        switch self {
        case .letter: "複製信件內容"
        case .address: "複製信箱地址"
        }
    }

    /// On the button afterwards, and read by VoiceOver. It names what was copied, so the buttons stay apart.
    var copiedTitle: String {
        switch self {
        case .letter: "已複製信件內容"
        case .address: "已複製信箱地址"
        }
    }

    func text(_ letter: FeedbackLetter) -> String {
        switch self {
        case .letter: letter.body
        case .address: TouchProfilingReport.recipient
        }
    }
}

struct FeedbackCopyLabel: View {
    let item: FeedbackCopy
    let copied: Bool

    var body: some View {
        Label(copied ? item.copiedTitle : item.title, systemImage: copied ? "checkmark" : "doc.on.doc")
            .labelStyle(.titleAndIcon)
            .frame(maxWidth: .infinity, minHeight: 44)
    }
}

/// The last copy, until the clipboard drops it.
struct FeedbackCopied: Equatable {
    let item: FeedbackCopy
    let expires: Date

    init(_ item: FeedbackCopy, now: Date = Date()) {
        self.item = item
        expires = now.addingTimeInterval(TouchProfilingClipboard.lifetime)
    }

    func secondsLeft(now: Date = Date()) -> TimeInterval { max(0, expires.timeIntervalSince(now)) }
}

/// The iPhone has no mail account in the system mail app: copy the letter, or open the default mail app.
struct FeedbackPage: View {
    let letter: FeedbackLetter
    @State private var copied: FeedbackCopied?
    @State private var mailAppFailed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack { form }
            .environment(\.defaultMinListRowHeight, SettingsMetrics.minimumRowHeight)
            .onAppear {
                copied = nil
                mailAppFailed = false
            }
            .task(id: copied) { await forgetExpiredCopy() }
    }

    /// The button says 「已複製…」 only while the clipboard has it. A new copy starts this again.
    private func forgetExpiredCopy() async {
        guard let copied else { return }
        do { try await Task.sleep(for: .seconds(copied.secondsLeft())) } catch { return }
        self.copied = nil
    }

    private var form: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("沒有設定郵件帳號").font(.headline)
                    SettingsCaption("複製後，貼到常用的郵件 App 寄出")
                }
                .accessibilityElement(children: .combine)
                copyButton(.letter)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.settingsPrimaryButton)
                    .accessibilityIdentifier("feedbackCopyLetter")
                copyButton(.address)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("feedbackCopyAddress")
            } footer: {
                SettingsCaption(TouchProfilingClipboard.note)
            }
            Section {
                Button(action: openMailApp) { SettingsRowLabel(title: "用預設郵件 App 開啟", icon: "envelope") }
                    .accessibilityIdentifier("feedbackOpenMailApp")
                if mailAppFailed {
                    Text(Self.mailAppFailure).foregroundStyle(.settingsDestructive)
                }
            } footer: {
                SettingsCaption("收件人、主旨和內容會先填好，寄出前可以修改")
            }
            Section {
                SettingsRowLabel(title: "收件人", caption: TouchProfilingReport.recipient)
                SettingsRowLabel(title: "主旨", caption: letter.subject)
                Text(letter.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("feedbackLetterBody")
            } header: {
                SettingsCaption("信件內容")
            }
        }
        .navigationTitle("回報問題")
        .navigationBarTitleDisplayMode(.inline)
        .contentMargins(.top, nil, for: .scrollContent)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("關閉") { dismiss() }
                    .accessibilityIdentifier("feedbackClose")
            }
        }
    }

    static let mailAppFailure = "打不開郵件 App，改按「複製信件內容」"

    private func copyButton(_ item: FeedbackCopy) -> some View {
        Button {
            TouchProfilingClipboard.copy(item.text(letter))
            copied = FeedbackCopied(item)
            UIAccessibility.post(notification: .announcement, argument: item.copiedTitle)
        } label: {
            FeedbackCopyLabel(item: item, copied: copied?.item == item)
        }
    }

    private func openMailApp() {
        mailAppFailed = false
        letter.openInMailApp(TouchProfilingReport.recipient, with: { openURL($0, completion: $1) }, failed: mailAppDidNotOpen)
    }

    private func mailAppDidNotOpen() {
        mailAppFailed = true
        UIAccessibility.post(notification: .announcement, argument: Self.mailAppFailure)
    }
}
