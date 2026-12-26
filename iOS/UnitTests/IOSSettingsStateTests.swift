import Foundation
import TaipoVoiceIPC
import XCTest
#if canImport(Taipo)
@testable import Taipo
#endif

/// Spec 066: the pages a link leads to, and the state of 「手滑修正」. Foundation, TaipoVoiceIPC and
/// XCTest only: `scripts/ios/settings-mac-tests.sh` runs it on the Mac without a simulator.
final class IOSSettingsStateTests: XCTestCase {
    private let start = VoiceURL.start(session: "S")

    /// HP3: where the keyboard's voice link leaves the settings below the voice screen.
    func testHP3VoiceLinkLanding() {
        for page in SettingsPage.allCases where page != .tryOut {
            XCTAssertEqual(opened([page]).path, [], "\(page): the notice is on the home page")
        }
        XCTAssertEqual(opened([]).path, [])
        XCTAssertEqual(opened([.tryOut]).path, [.tryOut], "the field to insert into stays")
        XCTAssertEqual(opened([.tryOut, .voice]).path, [.tryOut], "back from the download to the field")
    }

    /// HP12: without the voice model the link leads to the download page, and 「試打」 is one step back.
    func testHP12NoModelLeadsToTheDownload() {
        for page in SettingsPage.allCases where page != .tryOut {
            XCTAssertEqual(opened([page], needsModel: true).path, [.voice])
        }
        XCTAssertEqual(opened([], needsModel: true).path, [.voice])
        XCTAssertEqual(opened([.tryOut], needsModel: true).path, [.tryOut, .voice])
        XCTAssertEqual(opened([.tryOut, .voice], needsModel: true).path, [.tryOut, .voice], "not twice")
    }

    /// HP3: any other link changes nothing and does not scroll; each voice link scrolls to the notice.
    func testHP3OtherLinksChangeNothing() throws {
        var before = MainScreen()
        before.path = [.look]
        before.showsTouchTest = true
        before.showsSettingsDuringVoice = true
        for text in ["taipo://settings", "taipo://voice", "taipo://voice/stop?session=S", "https://taipo.dev/voice/start?session=S"] {
            for needsModel in [true, false] {
                var screen = before
                screen.opened(try XCTUnwrap(URL(string: text)), needsModel: needsModel)
                XCTAssertEqual(screen, before, text)
            }
        }
        var screen = before
        screen.opened(start, needsModel: false)
        screen.opened(start, needsModel: false)
        XCTAssertEqual(screen.voiceLinks, 2, "also for the same link again")
    }

    /// HP13: nothing covers 「停止」 and 「取消」: neither the touch test nor the settings of a standby.
    func testHP13NothingCoversTheRecording() {
        for needsModel in [true, false] {
            let screen = opened([.slip], needsModel: needsModel, covered: true)
            XCTAssertFalse(screen.showsTouchTest)
            XCTAssertFalse(screen.showsSettingsDuringVoice)
        }
        // A recording that started in place has no link. The page below stays.
        var screen = MainScreen()
        screen.path = [.slip]
        screen.showsTouchTest = true
        screen.showsSettingsDuringVoice = true
        screen.showRecording()
        XCTAssertFalse(screen.showsTouchTest || screen.showsSettingsDuringVoice)
        XCTAssertEqual(screen.path, [.slip])
    }

    /// HP28, HP32: with a mail account 「回報問題」 opens the letter, without one the page to copy it. A recording
    /// closes that page, and keeps the letter with what the user wrote.
    func testHP32FeedbackAndRecording() {
        let cases: [(canSendMail: Bool, opens: MainScreen.Feedback, stays: MainScreen.Feedback?)] = [(true, .letter, .letter), (false, .copy, nil)]
        for (canSendMail, opens, stays) in cases {
            var screen = MainScreen()
            screen.openFeedback(canSendMail: canSendMail)
            XCTAssertEqual(screen.feedback, opens)
            screen.showRecording()
            XCTAssertEqual(screen.feedback, stays, "HP32-COPY-PAGE")
        }
    }

    /// HP32: the letter covers the notice of the page. A voice key that recorded nothing is told above the letter, also
    /// a second time after the user closed it. What happened before the letter opened is not.
    func testHP32VoiceFailureIsToldOnTheLetter() {
        var screen = MainScreen()
        screen.voiceChanged()
        XCTAssertFalse(screen.showsVoiceNoticeOnLetter, "no letter")
        screen.openFeedback(canSendMail: true)
        XCTAssertFalse(screen.showsVoiceNoticeOnLetter, "an old failure")
        for _ in 0 ..< 2 {
            screen.opened(start, needsModel: true)
            XCTAssertTrue(screen.showsVoiceNoticeOnLetter, "HP32-NOTICE")
            XCTAssertEqual(screen.feedback, .letter, "the letter is lost")
            screen.showsVoiceNoticeOnLetter = false
        }
        screen.voiceChanged()
        XCTAssertTrue(screen.showsVoiceNoticeOnLetter, "a voice key that did not open a link")
        screen.openFeedback(canSendMail: false)
        screen.voiceChanged()
        XCTAssertFalse(screen.showsVoiceNoticeOnLetter, "the copy page has no text field")
    }

    /// HP32: each failure says that the letter is safe; where the user has to leave Taipo or the letter, to save it first.
    func testHP32VoiceAdviceKeepsTheLetter() throws {
        for code in VoiceStateCode.allCases {
            let advice = LetterVoiceNotice.advice(code)
            if [.idle, .recording, .recognizing, .ready].contains(code) { XCTAssertNil(advice, code.rawValue); continue }
            XCTAssertTrue(try XCTUnwrap(advice, code.rawValue).hasPrefix("信還在"), code.rawValue)
            if [.modelUnavailable, .micDenied, .containerUnavailable].contains(code) {
                XCTAssertTrue(try XCTUnwrap(advice).contains("先寄出或存成草稿"), code.rawValue)
            }
        }
    }

    /// HP11: a rescue switch that cannot be used says why and how to get it back.
    func testHP11DisabledRescueSaysWhy() throws {
        XCTAssertNil(slip().rescueNote)
        XCTAssertNil(slip(developer: true).rescueNote)
        XCTAssertTrue(try XCTUnwrap(slip(model: false).rescueNote).contains("更新 Taipo"))
        let hidden = try XCTUnwrap(slip(key2Text: false).rescueNote)
        let shown = try XCTUnwrap(slip(key2Text: false, developer: true).rescueNote)
        XCTAssertTrue(hidden.contains("整句模型已關閉") && hidden.contains("「開發者／實驗功能」"), "the page is not on the home page yet")
        XCTAssertTrue(shown.contains("整句模型已關閉") && shown.contains("「開發者選項」") && !shown.contains("實驗功能"))
    }

    /// HP14: the home page says 「開」 only when something of 「手滑修正」 works on the keyboard.
    func testHP14SlipSummaryFollowsWhatWorks() {
        XCTAssertTrue(slip().isOn)
        XCTAssertTrue(slip(rescue: false, grip: true).isOn)
        XCTAssertFalse(slip(rescue: false).isOn)
        XCTAssertFalse(slip(key2Text: false).isOn, "the rescue is on but cannot work")
        XCTAssertFalse(slip(model: false).isOn)
        XCTAssertTrue(slip(key2Text: false, grip: true).isOn, "the grip calibration needs no model")
        XCTAssertTrue(slip(model: false, grip: true).isOn)
    }

    /// HP17: the cursor of 「試打」 moves only for a voice result, once; any other tap stays where it is.
    func testHP17CursorMovesOnlyForAVoiceResult() {
        var cursor = VoiceResultCursor()
        XCTAssertFalse(cursor.movesToEnd(pending: nil), "never used the voice input")
        XCTAssertTrue(cursor.movesToEnd(pending: "A"))
        XCTAssertFalse(cursor.movesToEnd(pending: "A"), "the user moved it since")
        XCTAssertFalse(cursor.movesToEnd(pending: nil))
        XCTAssertTrue(cursor.movesToEnd(pending: "B"), "the next recording")
    }

    /// HP18: the question before 「刪除模型」 names what is lost, and nothing else.
    func testHP18DeletionNamesWhatIsLost() {
        func message(_ recording: Bool, _ standby: Bool) -> [Bool] {
            let text = ModelDeletion.message(discardsRecording: recording, endsStandby: standby)
            XCTAssertTrue(text.contains("940 MB"))
            return [text.contains("錄音會捨棄，無法復原"), text.contains("語音待命會結束")]
        }
        XCTAssertEqual(message(false, false), [false, false])
        XCTAssertEqual(message(true, false), [true, false])
        XCTAssertEqual(message(false, true), [false, true])
        XCTAssertEqual(message(true, true), [true, true])
    }

    // MARK: - Helpers

    private func opened(_ path: [SettingsPage], needsModel: Bool = false, covered: Bool = false) -> MainScreen {
        var screen = MainScreen()
        screen.path = path
        screen.showsTouchTest = covered
        screen.showsSettingsDuringVoice = covered
        screen.opened(start, needsModel: needsModel)
        return screen
    }

    private func slip(rescue: Bool = true, model: Bool = true, key2Text: Bool = true, developer: Bool = false, grip: Bool = false) -> SlipStatus {
        SlipStatus(rescueSwitch: rescue, hasSoftKeyModel: model, key2TextEnabled: key2Text, developerMode: developer, gripCalibration: grip)
    }
}
