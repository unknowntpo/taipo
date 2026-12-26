import MessageUI
import SwiftUI
import TaipoIOSShared
import UIKit
import XCTest
@testable import Taipo

/// Spec 066 Behavior 18: the mail sheet, the page to copy the letter, and what is said afterwards.
@MainActor
final class IOSFeedbackTests: XCTestCase {
    private let letter = FeedbackLetter(version: "1.1.0", build: "32", system: "26.2", hardware: "iPhone17,1",
                                        modelTag: IOSKey2TextModelVariant.v2p9a.displayTag)

    /// HP28: no internal name in the letter, whichever model is in the build.
    func testHP28EveryModelHasAPlainName() {
        for variant in IOSKey2TextModelVariant.allCases {
            let name = FeedbackLetter(version: "1", build: "1", system: "1", hardware: "1", modelTag: variant.displayTag).model
            XCTAssertNotNil(name.range(of: "^v[0-9][0-9a-z.-]*$", options: .regularExpression), name)
            XCTAssertTrue(variant.displayTag.hasSuffix(name))
        }
    }

    /// HP30: the texts of a letter, not of a report.
    func testHP30OutcomeTexts() {
        let texts: [(MFMailComposeResult, String)] = [
            (.sent, "已交給郵件 App 寄出，謝謝回報"), (.saved, "已存成草稿，可以到郵件 App 寄出"),
            (.cancelled, "已取消，信件沒有寄出"), (.failed, "信件沒有寄出，再按一次「回報問題」"),
        ]
        for (result, text) in texts {
            let outcome = TouchProfilingMailOutcome(result: result, error: nil)
            XCTAssertEqual(outcome.letterNotice, text)
            XCTAssertFalse(outcome.letterNotice.contains("報告"))
        }
    }

    /// HP30: 「複製信件內容」 copies the letter and 「複製信箱地址」 the address, only through the 10-minute clipboard.
    func testHP30CopyTexts() throws {
        XCTAssertEqual(FeedbackCopy.letter.text(letter), letter.body)
        XCTAssertEqual(FeedbackCopy.address.text(letter), "support@taipo.dev")
        XCTAssertEqual(FeedbackCopy.allCases.map(\.title), ["複製信件內容", "複製信箱地址"])
        XCTAssertEqual(FeedbackCopy.allCases.map(\.copiedTitle), ["已複製信件內容", "已複製信箱地址"])
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        TouchProfilingClipboard.copy(FeedbackCopy.letter.text(letter), to: board)
        XCTAssertEqual(board.string, letter.body)
        let page = try source("iOS/App/Settings/FeedbackPage.swift")
        XCTAssertTrue(page.contains("TouchProfilingClipboard.copy(item.text(letter))\n            copied = FeedbackCopied(item)\n"))
        XCTAssertTrue(page.contains("SettingsCaption(TouchProfilingClipboard.note)"))
        XCTAssertFalse(page.contains("textSelection"), "the system's Copy would go to nearby devices")
    }

    /// HP30: the button says 「已複製…」 only while the clipboard has the text; each opening of the page starts without it.
    func testHP30CopiedStateExpiresWithTheClipboard() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let copied = FeedbackCopied(.address, now: now)
        XCTAssertEqual(copied.secondsLeft(now: now), TouchProfilingClipboard.lifetime)
        XCTAssertEqual(copied.secondsLeft(now: now.addingTimeInterval(601)), 0, "back in the app after it expired")
        XCTAssertNotEqual(copied, FeedbackCopied(.address, now: now.addingTimeInterval(1)), "a new copy starts the time again")
        let page = try source("iOS/App/Settings/FeedbackPage.swift")
        XCTAssertTrue(page.contains(".task(id: copied) { await forgetExpiredCopy() }"))
        XCTAssertTrue(page.contains(".onAppear {\n                copied = nil\n"))
    }

    /// HP28: the letter has no attachment; the touch-test report keeps its own.
    func testHP28OnlyTheReportHasAnAttachment() throws {
        let plain = TouchProfilingMailComposer(subject: "a", body: "b") { _, _ in }
        XCTAssertNil(plain.attachment)
        XCTAssertNil(plain.fileName)
        let sandbox = try source("iOS/App/TouchProfilingSandboxView.swift")
        XCTAssertTrue(sandbox.contains("attachment: export.jsonData,\n                        fileName: export.fileName,"))
        XCTAssertTrue(sandbox.contains("if let attachment, let fileName {\n            controller.addAttachmentData(attachment,"))
        XCTAssertTrue(sandbox.contains("controller.setToRecipients([TouchProfilingReport.recipient])"))
        XCTAssertEqual(TouchProfilingReport.recipient, "support@taipo.dev")
    }

    /// HP28: one tap on the home page asks whether there is a mail account; the sheet is outside the settings, so
    /// a recording that replaces the settings does not close the letter.
    func testHP28HomeRowOpensTheLetter() throws {
        let app = try source("iOS/App/TaipoApp.swift")
        XCTAssertTrue(app.contains("screen.openFeedback(canSendMail: MFMailComposeViewController.canSendMail())"))
        XCTAssertTrue(app.contains("onFeedback: openFeedback)"))
        let main = try XCTUnwrap(app.components(separatedBy: "struct MainView: View {").last)
        let body = try XCTUnwrap(main.components(separatedBy: "private var settings: some View").first)
        XCTAssertTrue(body.contains(".sheet(item: $screen.feedback, onDismiss: announceFeedback)"))
        let page = try source("iOS/App/Settings/FeedbackPage.swift")
        XCTAssertTrue(page.contains("if model.isRecording || model.code == .recognizing { FeedbackRecordingControls(model: model) }"),
                      "a recording has no 「完成」 and 「取消」 above the letter")
        XCTAssertTrue(page.contains(".interactiveDismissDisabled()"), "a swipe down would lose the letter")
    }

    /// HP31: the home row and the copy buttons at every text size: at least 44 pt high, no wider than the smallest
    /// screen, and taller with the text.
    func testHP31RowsGrowWithTheText() {
        func check(_ name: String, _ view: some View) {
            var last: CGFloat = 0
            for size in [DynamicTypeSize.large, .xxxLarge, .accessibility3, .accessibility5] {
                let fit = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
                    .sizeThatFits(in: CGSize(width: 280, height: 2_000))
                XCTAssertGreaterThanOrEqual(fit.height, 44, "\(name) \(size)")
                XCTAssertLessThanOrEqual(fit.width, 280.5, "\(name) \(size): wider than the screen")
                XCTAssertGreaterThanOrEqual(fit.height, last, "\(name) \(size): the text does not grow")
                last = fit.height
            }
            XCTAssertGreaterThan(last, 53, "\(name): the largest text size is not used")
        }
        check("home row", SettingsRowLabel(title: "回報問題", icon: "envelope").frame(minHeight: SettingsMetrics.minimumRowHeight))
        for item in FeedbackCopy.allCases {
            for copied in [false, true] { check("\(item) \(copied)", FeedbackCopyLabel(item: item, copied: copied)) }
        }
        check("voice notice", FeedbackVoiceNotice(reason: "麥克風未開啟", advice: LetterVoiceNotice.advice(.micDenied) ?? "", onClose: {}))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
