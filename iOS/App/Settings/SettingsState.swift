import Foundation
import TaipoVoiceIPC

// Which page the main app shows and what its rows say. No SwiftUI and no app model, so
// `IOSSettingsStateTests` also runs on the Mac.

/// Spec 066: one page per category.
enum SettingsPage: String, CaseIterable, Hashable {
    case tryOut, setup, look, slip, voice, trial, privacy, developer

    var title: String {
        switch self {
        case .tryOut: "試打"
        case .setup: "啟用鍵盤"
        case .look: "外觀與手感"
        case .slip: "手滑修正"
        case .voice: "語音輸入"
        case .trial: "試用功能"
        case .privacy: "隱私與授權"
        case .developer: "開發者選項"
        }
    }

    var icon: String {
        switch self {
        case .tryOut: "keyboard"
        case .setup: "power"
        case .look: "circle.lefthalf.filled"
        case .slip: "scope"
        case .voice: "mic"
        case .trial: "flask"
        case .privacy: "lock"
        case .developer: "chevron.left.forwardslash.chevron.right"
        }
    }
}

/// What the main app shows. The voice screen and the touch test are not settings pages.
struct MainScreen: Equatable {
    var path: [SettingsPage] = []
    /// The touch test covers the whole app, also the voice screen.
    var showsTouchTest = false
    /// Spec 061 UX1: during a voice session the voice screen replaces the settings; this shows them.
    var showsSettingsDuringVoice = false
    /// 「回報問題」: the mail sheet, or the page to copy the letter.
    enum Feedback: Identifiable {
        case letter, copy
        var id: Self { self }
    }
    var feedback: Feedback?
    /// The voice state changed while the letter covers the page with the voice notice. `FeedbackSheet` then says
    /// above the letter what went wrong, until the user closes it.
    var showsVoiceNoticeOnLetter = false
    /// How many voice links arrived: each one scrolls the page to its notice.
    private(set) var voiceLinks = 0

    /// The keyboard's voice link covers the settings with the voice screen. Below it they go home, where
    /// a microphone problem is shown; 「試打」 stays: it shows the same notice and has the field the
    /// result goes into. Without the voice model nothing was recorded, and the download page opens.
    /// Any other link changes nothing.
    mutating func opened(_ url: URL, needsModel: Bool) {
        guard VoiceURL.startSession(in: url) != nil else { return }
        path = path.first == .tryOut ? [.tryOut] : []
        if needsModel { path.append(.voice) }
        showRecording()
        voiceChanged()
        voiceLinks += 1
    }

    mutating func openFeedback(canSendMail: Bool) {
        feedback = canSendMail ? .letter : .copy
        showsVoiceNoticeOnLetter = false // what went wrong before is on the home page
    }

    mutating func voiceChanged() {
        if feedback == .letter { showsVoiceNoticeOnLetter = true }
    }

    /// 「停止」 and 「取消」 are on the voice screen: nothing may cover it. The letter stays, because closing it
    /// loses what the user wrote; `FeedbackSheet` shows the two buttons above it.
    mutating func showRecording() {
        if feedback == .copy { feedback = nil }
        showsTouchTest = false
        showsSettingsDuringVoice = false
    }
}

/// The voice key recorded nothing while the letter was open: how to go on without losing the letter. There is no
/// 「前往設定」 here: iOS may stop the app when the microphone permission changes, and the letter would be gone.
enum LetterVoiceNotice {
    /// nil: nothing went wrong.
    static func advice(_ code: VoiceStateCode) -> String? {
        switch code {
        case .idle, .recording, .recognizing, .ready: nil
        case .modelUnavailable: "信還在。先寄出或存成草稿，再到「語音輸入」下載模型"
        case .micDenied: "信還在。先寄出或存成草稿，再按 Taipo 裡的「前往設定」。改權限時，iOS 可能會關閉 Taipo"
        case .containerUnavailable: "信還在。先寄出或存成草稿，再重新打開 Taipo"
        case .cannotStartInBackground, .interrupted, .empty, .tooShort: "信還在，可以繼續寫"
        }
    }
}

/// 「手滑修正」: what really works on the keyboard, for the page and for the home page's 「開／關」.
struct SlipStatus: Equatable {
    var rescueSwitch: Bool
    var hasSoftKeyModel: Bool
    var key2TextEnabled: Bool
    var developerMode: Bool
    var gripCalibration: Bool

    /// Spec 050 Behavior 11: the rescue needs a soft-key model and Key2Text on. Why it is off and how
    /// to get it back; nil when it works.
    var rescueNote: String? {
        if !hasSoftKeyModel { return "這個版本沒有需要的模型，更新 Taipo 後就能用" }
        if key2TextEnabled { return nil }
        return developerMode
            ? "整句模型已關閉。到「開發者選項」打開「Key2Text 整句模型」"
            : "整句模型已關閉。先在首頁打開「開發者／實驗功能」，再到「開發者選項」打開「Key2Text 整句模型」"
    }

    /// A rescue switch that is on but cannot work does not count. The grip calibration needs no model.
    var isOn: Bool { (rescueSwitch && rescueNote == nil) || gripCalibration }
}

/// 「試打」: the keyboard inserts a voice result at the cursor, and the result goes after the text. The
/// cursor moves once per voice session. Without one the user's tap decides.
struct VoiceResultCursor {
    private var movedFor: String?

    /// Asked when the editing begins.
    mutating func movesToEnd(pending session: String?) -> Bool {
        guard let session, session != movedFor else { return false }
        movedFor = session
        return true
    }
}

/// What 「刪除模型」 takes away, for the question before it.
enum ModelDeletion {
    static func message(discardsRecording: Bool, endsStandby: Bool) -> String {
        var parts: [String] = []
        if discardsRecording { parts.append("這段錄音會捨棄，無法復原") }
        if endsStandby { parts.append("語音待命會結束") }
        return (parts + ["要用語音輸入時，再下載約 940 MB"]).joined(separator: "。")
    }
}
