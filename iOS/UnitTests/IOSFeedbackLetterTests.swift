import XCTest
#if os(iOS)
@testable import Taipo
#endif

/// Spec 066 Behavior 18: the text of the letter. Foundation only, so it also runs on the Mac.
final class IOSFeedbackLetterTests: XCTestCase {
    private func letter(build: String? = "32", tag: String? = "Clean-Room v2p9a-30k") -> FeedbackLetter {
        FeedbackLetter(version: "1.1.0", build: build, system: "26.2", hardware: "iPhone17,1", modelTag: tag)
    }

    private static let approved = """
        我打的是：

        我想要的是：

        結果變成：

        （三格可以不填，直接寫問題也可以）

        ———
        找問題用的資訊，不想附可以刪掉
        App 版本：1.1.0
        建置編號：32
        iOS 版本：26.2
        機型：iPhone17,1
        模型版本：v2p9a-30k

        Taipo 沒有自動附上打過的字、個人詞庫、錄音或辨識文字。
        信件怎麼處理：taipo.dev/privacy
        """

    /// HP28: the whole letter, so nothing can be added without this test.
    func testHP28LetterIsTheApprovedText() {
        XCTAssertEqual(letter().subject, "[Taipo 回報] iPhone 1.1.0 (32)")
        XCTAssertEqual(letter().body.components(separatedBy: "\n"), Self.approved.components(separatedBy: "\n"), "HP28-LETTER")
    }

    /// HP28: the model row has the plain version, and a missing value is said.
    func testHP28ModelNameAndMissingValues() {
        for (tag, name) in [("Clean-Room v2p9a-30k", "v2p9a-30k"), ("v4.2", "v4.2"), ("v5", "v5")] {
            XCTAssertEqual(letter(tag: tag).model, name)
        }
        XCTAssertTrue(letter(tag: nil).body.contains("\n模型版本：未內建\n"))
        XCTAssertTrue(letter(build: nil).body.contains("\n建置編號：未知\n"))
        XCTAssertEqual(letter(build: nil).subject, "[Taipo 回報] iPhone 1.1.0 (未知)")
    }

    /// HP29: five device values are all the letter can take, and no page of 「回報問題」 reads anything else.
    func testHP29LetterTakesNoTypedText() throws {
        XCTAssertEqual(Mirror(reflecting: letter()).children.compactMap { $0.label }, ["version", "build", "system", "hardware", "model"])
        let page = try code("iOS/App/Settings/FeedbackPage.swift")
        for source in [page, try code("iOS/App/Settings/FeedbackLetter.swift")] {
            for reader in ["UserDefaults", "FileManager", "contentsOf", "UIPasteboard", "AppStorage", "previewText", "debugLines",
                           "draft", "UserDictionary", "VoiceResult", "attachment", "fileName", "Telemetry"] {
                XCTAssertFalse(source.contains(reader), reader)
            }
        }
        // What the page takes from the app model: the model version, the state of a running recording, and why none started.
        let regex = try NSRegularExpression(pattern: "\\bmodel\\.([A-Za-z0-9]+)")
        let names = regex.matches(in: page, range: NSRange(page.startIndex..., in: page))
            .compactMap { Range($0.range(at: 1), in: page).map { String(page[$0]) } }
        XCTAssertEqual(Set(names), ["bundledModelVariants", "modelVariant", "isRecording", "code", "voiceElapsedSeconds",
                                    "statusText", "audioLevel", "cancel", "stop"])
    }

    /// HP30: the default mail app gets the same letter, with CR LF line breaks and nothing left unencoded.
    func testHP30MailtoHasTheSameLetter() throws {
        let url = try XCTUnwrap(letter().mailto("support@taipo.dev"))
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:support@taipo.dev?subject=%5BTaipo%20"), url.absoluteString)
        XCTAssertTrue(url.absoluteString.contains("%0D%0A"))
        let parts = try XCTUnwrap(url.absoluteString.components(separatedBy: "?subject=").last).components(separatedBy: "&body=")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.removingPercentEncoding, letter().subject)
        XCTAssertEqual(parts.last?.removingPercentEncoding?.components(separatedBy: "\r\n"), Self.approved.components(separatedBy: "\n"), "HP30-MAILTO")
        // A value with separators stays one value.
        let odd = FeedbackLetter(version: "1&body=x", build: "2?#+%", system: "", hardware: "", modelTag: nil)
        let text = try XCTUnwrap(odd.mailto("support@taipo.dev")).absoluteString
        XCTAssertEqual(text.components(separatedBy: "&").count, 2)
        XCTAssertFalse(text.contains("#") || text.contains("+"))
    }

    /// HP30: 「用預設郵件 App 開啟」 hands over the letter, and says so when no app takes it.
    func testHP30MailAppThatDoesNotOpenIsReported() {
        for opened in [true, false] {
            var urls: [URL] = []
            var failures = 0
            letter().openInMailApp("support@taipo.dev", with: { url, done in
                urls.append(url)
                done(opened)
            }, failed: { failures += 1 })
            XCTAssertEqual(urls, [letter().mailto("support@taipo.dev")])
            XCTAssertEqual(failures, opened ? 0 : 1, "HP30-MAIL-FAILS")
        }
    }

    /// HP30: the views do it: every mail result closes the letter, and a mail app that does not open is shown and read out.
    func testHP30ResultsReachTheScreen() throws {
        let app = try code("iOS/App/TaipoApp.swift")
        XCTAssertTrue(app.contains("""
            FeedbackSheet(kind: kind, model: model, showsVoiceNotice: $screen.showsVoiceNoticeOnLetter) { outcome in \
            feedbackOutcome = outcome screen.feedback = nil }
            """), "HP30-CLOSE")
        let page = try code("iOS/App/Settings/FeedbackPage.swift")
        XCTAssertTrue(page.contains("with: { openURL($0, completion: $1) }, failed: mailAppDidNotOpen)"), "HP30-MAIL-WIRED")
        XCTAssertTrue(page.contains("""
            private func mailAppDidNotOpen() { mailAppFailed = true \
            UIAccessibility.post(notification: .announcement, argument: Self.mailAppFailure) }
            """), "HP30-MAIL-SAID")
        XCTAssertTrue(page.contains("if mailAppFailed { Text(Self.mailAppFailure).foregroundStyle(.settingsDestructive) }"), "HP30-MAIL-SHOWN")
    }

    /// HP32: a voice key that recorded nothing is told above the letter, and the user can close it.
    func testHP32VoiceNoticeIsAboveTheLetter() throws {
        let app = try code("iOS/App/TaipoApp.swift")
        XCTAssertTrue(app.contains(".onChange(of: model.code) { screen.voiceChanged() }"), "HP32-NOTICE-WIRED")
        let page = try code("iOS/App/Settings/FeedbackPage.swift")
        XCTAssertTrue(page.contains("""
            else if showsVoiceNotice, let advice = LetterVoiceNotice.advice(model.code) { \
            FeedbackVoiceNotice(reason: model.statusText, advice: advice) { showsVoiceNotice = false } }
            """), "HP32-NOTICE-SHOWN")
        XCTAssertFalse(page.contains("openSystemSettings"), "a changed permission can stop the app, and the letter is gone")
    }

    /// Swift source without comments, with every run of white space as one space.
    private func code(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .replacingOccurrences(of: "//[^\n]*", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}
