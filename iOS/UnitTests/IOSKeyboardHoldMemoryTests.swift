import Darwin
@testable import TaipoIOSShared
import UIKit
import XCTest

/// Spec 053 MF22: the held keyboard is no memory leak. Only names that iPhone 1.1 before the hold also has, so the same file
/// runs there and the printed numbers can be compared.
@MainActor
final class IOSKeyboardHoldMemoryTests: XCTestCase {
    private var recorder: IOSMemoryFlightRecorder { .shared }

    override func setUp() async throws { KeyboardViewController.resetAttachedControllersForTesting() }
    override func tearDown() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        AppearanceCalls.restore()
    }

    private func pump(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func liveKB() -> Double {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Double(stats.size_in_use) / 1024
    }

    private func captureView(in view: UIView) -> UIView? {
        view is MultiTouchCaptureUIView ? view : view.subviews.lazy.compactMap { self.captureView(in: $0) }.first
    }

    private func makeWindow() -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        window.rootViewController = UIViewController()
        window.isHidden = false
        return window
    }

    private func close(_ window: UIWindow) {
        window.rootViewController = nil
        window.isHidden = true
    }

    /// A keyboard with one typed key. Nothing but the caller holds it, and it gets no `viewDidDisappear`.
    private func show(in window: UIWindow) throws -> KeyboardViewController {
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = FakeHostField()
        vc.view.frame = CGRect(x: 0, y: 130, width: 414, height: GboardKeyboardMetrics.totalHeight)
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let host = try XCTUnwrap(window.rootViewController?.view)
        host.addSubview(vc.view)
        host.layoutIfNeeded()
        AppearanceCalls.drop(for: vc)
        try XCTUnwrap(vc.modelForLeakTest).press(.char("j"))
        return vc
    }

    /// The app is covered, iOS lets the keyboard go, then another keyboard opens: nothing of the old one is left.
    func testMF22_nextKeyboardFreesTheControllerTheModelAndTheKeys() throws {
        weak var vc: KeyboardViewController?
        weak var model: KeyboardModel?
        weak var keys: UIView?
        try autoreleasepool {
            let window = makeWindow()
            let shown = try show(in: window)
            (vc, model, keys) = (shown, shown.modelForLeakTest, captureView(in: shown.view))
            XCTAssertNotNil(keys)
            shown.view.removeFromSuperview()
            close(window)
        }
        pump(0.3)
        print("[MF22-memory] covered: controller \(vc != nil) model \(model != nil) keys \(keys != nil)")
        XCTAssertNil(keys, "the keyboard UI stays in memory off screen")
        let window = makeWindow()
        defer { close(window) }
        let next = try autoreleasepool { try show(in: window) }
        pump(0.3)
        XCTAssertNil(vc)
        XCTAssertNil(model)
        XCTAssertNil(keys)
        XCTAssertNotNil(captureView(in: next.view), "positive control")
    }

    /// 10, 30 and 50 screenshots, each with a new keyboard after it.
    func testMF22_screenshotsWithANewKeyboardDoNotAddUp() throws {
        try measureRounds("new keyboard") {
            let window = makeWindow()
            let vc = try show(in: window)
            pump()
            vc.view.removeFromSuperview()
            close(window)
        }
    }

    /// 10, 30 and 50 screenshots of one keyboard whose container comes back each time.
    func testMF22_screenshotsWithTheSameContainerDoNotAddUp() throws {
        let window = makeWindow()
        defer { close(window) }
        let host = try XCTUnwrap(window.rootViewController?.view)
        let container = try autoreleasepool { () throws -> UIView in try XCTUnwrap(show(in: window).view) }
        try measureRounds("same container") {
            container.removeFromSuperview()
            pump()
            host.addSubview(container)
            host.layoutIfNeeded()
        }
        print("[MF22-memory] same container: keys at the end \(captureView(in: container) != nil)")
    }

    private func measureRounds(_ name: String, _ round: () throws -> Void) throws {
        KeyboardViewController.idleUnloadTimeout = 600  // Key2Text stays loaded: its size is not part of the answer
        let before = recorder.counters
        for _ in 0..<10 { try autoreleasepool(invoking: round) }  // warm caches
        pump(3)
        for count in [10, 30, 50] {
            var live: [Double] = [], phys: [Double] = [], mostVC = 0, mostModels = 0
            for _ in 0..<count {
                try autoreleasepool(invoking: round)
                pump()
                mostVC = max(mostVC, recorder.counters.liveVC - before.liveVC)
                mostModels = max(mostModels, recorder.counters.liveModels - before.liveModels)
                live.append(liveKB())
                phys.append(try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB * 1024)
            }
            print(String(format: "[MF22-memory] %@ x%d: malloc %+.1f KB/round (%.0f -> %.0f KB), phys %+.1f KB/round (%.0f -> %.0f KB), most controllers %d, most models %d",
                         name as NSString, count, slope(live), live[0], live[count - 1], slope(phys), phys[0], phys[count - 1], mostVC, mostModels))
            XCTAssertLessThanOrEqual(mostVC, 1)
            XCTAssertLessThanOrEqual(mostModels, 1)
        }
    }

    private func slope(_ y: [Double]) -> Double {
        let middle = Double(y.count - 1) / 2, mean = y.reduce(0, +) / Double(y.count)
        var top = 0.0, bottom = 0.0
        for (i, value) in y.enumerated() {
            top += (Double(i) - middle) * (value - mean)
            bottom += (Double(i) - middle) * (Double(i) - middle)
        }
        return top / bottom
    }

    /// The keyboard closes and no other one opens. After `viewDidDisappear` nothing stays; without it the shell stays.
    func testMF22_whatStaysAfterTheLastKeyboard() throws {
        let before = recorder.counters
        for isTold in [true, false] {
            var stays: [Double] = []
            for _ in 0..<5 {
                try autoreleasepool {
                    let window = makeWindow()
                    let vc = try show(in: window)
                    pump()
                    vc.view.removeFromSuperview()
                    if isTold { AppearanceCalls.restore(); vc.viewDidDisappear(false) }
                    close(window)
                }
                pump(2)
                let live = recorder.counters
                print("[MF22-memory] told \(isTold): controllers \(live.liveVC - before.liveVC) models \(live.liveModels - before.liveModels)")
                if isTold { XCTAssertEqual(live.liveVC, before.liveVC) }
                XCTAssertLessThanOrEqual(live.liveVC - before.liveVC, 1)
                let kept = liveKB()
                autoreleasepool { KeyboardViewController.resetAttachedControllersForTesting() }
                pump(0.3)
                XCTAssertEqual(recorder.counters.liveVC, before.liveVC)
                XCTAssertEqual(recorder.counters.liveModels, before.liveModels)
                stays.append(kept - liveKB())
            }
            print("[MF22-memory] told \(isTold): KB that go when the shell goes \(stays.map { Int($0) })")
        }
    }
}
