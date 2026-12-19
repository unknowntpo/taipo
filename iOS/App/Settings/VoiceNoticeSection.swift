import SwiftUI
import TaipoVoiceIPC

/// What the user must see after the keyboard's voice key opened the app and no voice screen is up:
/// the way back to a live session, the missing model, the microphone permission, or why nothing was
/// recorded.
struct VoiceNoticeSection: View {
    @ObservedObject var model: AppModel
    let isVoiceSessionActive: Bool
    /// The voice page has the download itself, and also shows a finished recognition.
    var isVoicePage = false
    let onBackToSession: () -> Void
    /// On the last row, so scrolling to it shows the reason and the button.
    static let rowID = "voiceNotice"

    var body: some View {
        if isVoiceSessionActive {
            Section {
                Button("回到語音畫面", action: onBackToSession)
                    .accessibilityIdentifier("voiceBackToSession")
            }
        }
        if model.code == .modelUnavailable {
            Section {
                let reason = SettingsRowLabel(title: model.statusText, caption: "沒有模型不能辨識。下載完，再按一次語音鍵", icon: "arrow.down.circle")
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("voiceNeedsModel")
                if isVoicePage {
                    reason.id(Self.rowID)
                } else {
                    reason
                    NavigationLink("前往下載", value: SettingsPage.voice)
                        .id(Self.rowID)
                        .accessibilityIdentifier("openVoicePageButton")
                }
            }
        } else if model.code == .micDenied {
            Section {
                SettingsRowLabel(title: model.statusText, caption: "語音輸入無法錄音", icon: "mic.slash")
                    .accessibilityElement(children: .combine)
                Button("前往設定") { MainView.openSystemSettings() }
                    .id(Self.rowID)
                    .accessibilityIdentifier("openMicSettingsButton")
            }
        } else if !isVoiceSessionActive, model.code != .idle, isVoicePage || model.code != .ready {
            Section {
                Text(model.statusText).id(Self.rowID).accessibilityIdentifier("voiceStatus")
            } header: {
                SettingsCaption("語音狀態")
            }
        }
    }
}

private struct ShowsVoiceNotice: ViewModifier {
    @ObservedObject var model: AppModel
    let voiceLinks: Int

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onChange(of: voiceLinks) { show(proxy) }
                .onChange(of: model.code) { show(proxy) }
        }
    }

    private func show(_ proxy: ScrollViewProxy) {
        Task { proxy.scrollTo(VoiceNoticeSection.rowID, anchor: .bottom) }
    }
}

extension View {
    /// Scrolls to the notice when a voice link or a new voice state arrives: a page scrolled down would
    /// hide why nothing was recorded.
    func showsVoiceNotice(model: AppModel, voiceLinks: Int) -> some View {
        modifier(ShowsVoiceNotice(model: model, voiceLinks: voiceLinks))
    }
}
