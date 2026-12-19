import Foundation
import MessageUI
import XCTest
@testable import Taipo

/// Spec 055: the Touch Profiling mail sheet closes on every `MFMailComposeResult` and leaves an
/// inline banner that says what happened. Before this fix, Send mailed the report in the
/// background but the sheet stayed open with no confirmation.
final class IOSTouchProfilingMailTests: XCTestCase {
    func testOpenShowsSheetAndClearsLastOutcome() {
        var state = TouchProfilingMailState(isPresented: false, outcome: .sent)
        state.open()
        XCTAssertTrue(state.isPresented)
        XCTAssertNil(state.outcome)
    }

    func testEveryResultClosesSheetWithBanner() {
        let cases: [(MFMailComposeResult, TouchProfilingMailOutcome, String)] = [
            (.sent, .sent, "已寄出，感謝回報！"),
            (.saved, .saved, "已儲存草稿，可以稍後到郵件 App 寄出。"),
            (.cancelled, .cancelled, "已取消，報告沒有寄出。"),
            (.failed, .failed("未知錯誤"), "寄送失敗：未知錯誤"),
        ]
        for (result, outcome, banner) in cases {
            var state = TouchProfilingMailState()
            state.open()
            state.finish(result: result, error: nil)
            XCTAssertFalse(state.isPresented, "result \(result.rawValue) must close the sheet")
            XCTAssertEqual(state.outcome, outcome)
            XCTAssertEqual(state.outcome?.banner, banner)
            XCTAssertEqual(state.outcome?.isFailure, result == .failed)
        }
    }

    func testFailedBannerCarriesErrorText() {
        let error = NSError(domain: "mail", code: 1, userInfo: [NSLocalizedDescriptionKey: "網路連線中斷"])
        var state = TouchProfilingMailState()
        state.open()
        state.finish(result: .failed, error: error)
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.outcome, .failed("網路連線中斷"))
        XCTAssertEqual(state.outcome?.banner, "寄送失敗：網路連線中斷")
    }

    func testCoordinatorForwardsDelegateResult() throws {
        guard MFMailComposeViewController.canSendMail() else {
            throw XCTSkip("MFMailComposeViewController needs a mail account on this device")
        }
        var received: MFMailComposeResult?
        let coordinator = TouchProfilingMailComposer.Coordinator(onFinish: { result, _ in received = result })
        coordinator.mailComposeController(MFMailComposeViewController(), didFinishWith: .sent, error: nil)
        XCTAssertEqual(received, .sent)
    }

    func testCoordinatorUsesLatestOnFinish() {
        var calls: [String] = []
        let coordinator = TouchProfilingMailComposer.Coordinator(onFinish: { _, _ in calls.append("old") })
        coordinator.onFinish = { _, _ in calls.append("new") }
        coordinator.onFinish(.sent, nil)
        XCTAssertEqual(calls, ["new"])
    }
}
