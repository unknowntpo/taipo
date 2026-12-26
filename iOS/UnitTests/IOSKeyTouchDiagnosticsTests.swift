@testable import Taipo
@testable import TaipoIOSShared
import TaipoIME
import UIKit
import XCTest

/// Spec 053 MF20: where a key was lost and how long a touch took, as counts only.
@MainActor
final class IOSKeyTouchDiagnosticsTests: XCTestCase {
    private final class Touch: UITouch {
        var point = CGPoint.zero, time: TimeInterval = 0
        override func location(in view: UIView?) -> CGPoint { point }
        override var timestamp: TimeInterval { time }
    }

    private let settings = IOSKey2TextSettings()
    private let recorder = IOSMemoryFlightRecorder.shared
    private var savedDeveloperMode = false, savedTree = false
    private var window: UIWindow?
    private var controller: KeyboardViewController?
    private var field = FakeHostField()

    override func setUp() async throws {
        savedTree = AccessibilityTree.turn(on: true)
        savedDeveloperMode = settings.developerModeEnabled
        settings.developerModeEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        recorder.clear()
    }

    override func tearDown() async throws {
        hide()
        settings.developerModeEnabled = savedDeveloperMode
        AccessibilityTree.turn(on: savedTree)
    }

    private func hide() {
        // The last letter waits for its screen update. Without this the next keyboard would count it.
        if window != nil { run(0.1) }
        controller?.beginAppearanceTransition(false, animated: false)
        controller?.endAppearanceTransition()
        window?.isHidden = true
        window?.rootViewController = nil
        (window, controller) = (nil, nil)
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func show() throws -> (KeyboardModel, MultiTouchCaptureUIView) {
        field = FakeHostField("前文")
        // The keyboard fills its window, or `ScreenFinger` reaches no key. The window is away from the top of the screen, where the
        // safe area of the status bar would push the keys down and partly out of it.
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 300, width: 402, height: GboardKeyboardMetrics.totalHeight)
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        window.rootViewController = controller
        window.isHidden = false
        controller.loadViewIfNeeded()
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        (self.window, self.controller) = (window, controller)
        let model = try XCTUnwrap(controller.modelForLeakTest)
        model.switchPage(.zhuyin)
        window.layoutIfNeeded()
        run(0.1)
        XCTAssertTrue(model.canTraceInput, "positive control: an ordinary field is recorded")
        return (model, try XCTUnwrap(LetterFinger.layer(in: controller.view)))
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private var counts: [String: Int] { recorder.inputSnapshotForTesting.counts }
    private func count(_ event: IOSInputPipelineEvent) -> Int { counts[event.rawValue, default: 0] }
    private func times(_ delay: IOSInputDelay) -> IOSDelayHistogram { recorder.inputSnapshotForTesting.delays[delay.rawValue] ?? IOSDelayHistogram() }

    /// A finger on the first letter that came `late` seconds after the system saw it.
    private func down(on layer: MultiTouchCaptureUIView, late: TimeInterval = 0) -> Touch {
        let touch = Touch()
        touch.point = CGPoint(x: layer.bounds.width * 0.05, y: layer.bounds.height * 0.125)
        touch.time = ProcessInfo.processInfo.systemUptime - late
        layer.touchesBegan([touch], with: nil)
        return touch
    }

    private func tap(_ layer: MultiTouchCaptureUIView, late: TimeInterval = 0) {
        layer.touchesEnded([down(on: layer, late: late)], with: nil)
    }

    func testMF20ATapIsCountedAndTimed() throws {
        let (_, layer) = try show()
        tap(layer, late: 0.12)
        XCTAssertEqual(count(.touchesBeganCount), 1)
        XCTAssertEqual(count(.commitCharCount), 1)
        XCTAssertEqual(times(.touchToKeyboard).counts.reduce(0, +), 1)
        XCTAssertGreaterThanOrEqual(times(.touchToKeyboard).maxMs, 120)
        run(0.3)
        XCTAssertEqual(times(.liftToScreen).counts.reduce(0, +), 1, "one screen update after one letter")
        for event in [IOSInputPipelineEvent.touchesCancelledCount, .touchSlidOutCount, .resolveNilCount, .keyDroppedCount, .spaceNotSentCount] {
            XCTAssertEqual(count(event), 0, event.rawValue)
        }
    }

    func testMF20AFingerThatIsTakenAwayOrLeavesTheLetters() throws {
        let (_, layer) = try show()
        layer.touchesCancelled([down(on: layer)], with: nil)
        XCTAssertEqual(count(.touchesCancelledCount), 0, "the field was not asked for: it waits for the next finger")
        let out = down(on: layer)
        XCTAssertEqual(count(.touchesCancelledCount), 1)
        out.point.y = -60
        layer.touchesMoved([out], with: nil)
        layer.touchesEnded([out], with: nil)
        XCTAssertEqual(count(.touchSlidOutCount), 1)
        XCTAssertEqual(count(.commitCharCount), 1, "its last letter still goes in")
        XCTAssertEqual(count(.touchesBeganCount), 2)
    }

    /// The key of a finger that went down in another field goes nowhere, and that is counted.
    func testMF20AKeyThatItsFieldDidNotTake() throws {
        let (model, layer) = try show()
        let finger = down(on: layer)
        field.id = UUID()
        model.hostChanged()
        layer.touchesEnded([finger], with: nil)
        XCTAssertEqual(field.text, "前文", "positive control: the key was dropped")
        tap(layer)
        XCTAssertEqual(count(.keyDroppedCount), 1, "MF20-DROPPED-KEY")
    }

    /// The same finger, but a password field came in between: the key may have been meant for it.
    func testMF20AKeyIsNotCountedPastAPasswordField() throws {
        let model = try showEnglish(isSecure: false), layer = try letters(), finger = down(on: layer)
        field.isSecureTextEntry = true
        model.hostChanged()
        XCTAssertTrue(model.isSecureInput, "setup")
        goToAnOrdinaryField(model)
        layer.touchesEnded([finger], with: nil)
        XCTAssertEqual(field.text, "前文", "control: the key was dropped")
        tap(try letters())
        XCTAssertEqual(count(.keyDroppedCount), 0, "MF20-DROPPED-PAST-PASSWORD-FIELD")
    }

    /// Nothing about a finger in a password field is counted, also not later and not what was put aside before.
    func testMF20NothingOfAPasswordFieldIsCounted() throws {
        let (model, layer) = try show()
        layer.touchesCancelled([down(on: layer)], with: nil)
        let before = counts, delays = recorder.inputSnapshotForTesting.delays
        field.isSecureTextEntry = true
        model.hostChanged()
        XCTAssertTrue(model.isSecureInput)
        controller?.view.layoutIfNeeded()
        run(0.1)
        let secure = try XCTUnwrap(LetterFinger.layer(in: XCTUnwrap(controller?.view)))
        tap(secure)
        secure.touchesCancelled([down(on: secure)], with: nil)
        let finger = down(on: secure)
        field.isSecureTextEntry = false
        field.id = UUID()
        model.hostChanged()
        secure.touchesEnded([finger], with: nil)
        run(0.1)
        XCTAssertFalse(model.isSecureInput)
        XCTAssertEqual(counts.filter { [IOSInputPipelineEvent.touchesBeganCount, .touchesCancelledCount, .keyDroppedCount].map(\.rawValue).contains($0.key) },
                       before.filter { [IOSInputPipelineEvent.touchesBeganCount, .touchesCancelledCount, .keyDroppedCount].map(\.rawValue).contains($0.key) })
        XCTAssertEqual(recorder.inputSnapshotForTesting.delays, delays)
        // The next finger in the ordinary field is counted, and brings nothing from before.
        controller?.view.layoutIfNeeded()
        tap(try XCTUnwrap(LetterFinger.layer(in: XCTUnwrap(controller?.view))))
        XCTAssertEqual(count(.touchesBeganCount), before[IOSInputPipelineEvent.touchesBeganCount.rawValue, default: 0] + 1)
        XCTAssertEqual(count(.touchesCancelledCount), 0)
        XCTAssertEqual(count(.keyDroppedCount), 0)
    }

    /// The English page is the one that stays when the field becomes a password field and when it is an ordinary one again, so
    /// the finger keeps its key. `isSecure` false: the control, a finger that went down in another ordinary field.
    private func showEnglish(isSecure: Bool) throws -> KeyboardModel {
        hide()
        recorder.clear()
        let (model, _) = try show()
        model.switchPage(.english)
        field.isSecureTextEntry = isSecure
        model.hostChanged()
        controller?.view.layoutIfNeeded()
        run(0.1)
        XCTAssertEqual(model.isSecureInput, isSecure, "setup")
        return model
    }

    private func goToAnOrdinaryField(_ model: KeyboardModel) {
        field.isSecureTextEntry = false
        field.id = UUID()
        model.hostChanged()
        XCTAssertFalse(model.isSecureInput, "setup")
    }

    private func letters() throws -> MultiTouchCaptureUIView { try XCTUnwrap(LetterFinger.layer(in: XCTUnwrap(controller?.view))) }

    /// A letter goes down in a password field, and is lost in the ordinary field after it: nothing of it is counted.
    func testMF20AFingerOfAPasswordFieldIsNotCountedInTheNextField() throws {
        let ends: [(IOSInputPipelineEvent, Bool)] = [(.touchSlidOutCount, true), (.touchesCancelledCount, false)]
        for isSecure in [false, true] {
            for (event, isLifted) in ends {
                let model = try showEnglish(isSecure: isSecure), layer = try letters(), finger = down(on: layer)
                goToAnOrdinaryField(model)
                if isLifted {
                    finger.point.y = -60
                    layer.touchesMoved([finger], with: nil)
                    layer.touchesEnded([finger], with: nil)
                } else {
                    layer.touchesCancelled([finger], with: nil)
                }
                tap(try letters())  // brings what was put aside
                XCTAssertEqual(count(.commitCharCount), 1 + (isLifted && !isSecure ? 1 : 0), "control: the next letter is counted")
                if isSecure {
                    XCTAssertEqual(count(event), 0, "MF20-LETTER-OF-PASSWORD-FIELD: \(event.rawValue)")
                    XCTAssertEqual(count(.touchesBeganCount), 1, "MF20-LETTER-OF-PASSWORD-FIELD: only the next letter")
                } else {
                    XCTAssertEqual(count(event), 1, "control: \(event.rawValue) of an ordinary field")
                }
            }
        }
    }

    /// The same for the spacebar, by what it asks the model: where the finger goes down, and later that it sent nothing.
    func testMF20ASpacebarOfAPasswordFieldIsNotCountedInTheNextField() throws {
        for isSecure in [false, true] {
            let model = try showEnglish(isSecure: isSecure), origin = model.controlTouchDown()
            XCTAssertEqual(origin.isOfPasswordField, isSecure, "setup")
            goToAnOrdinaryField(model)
            model.handleControlTouch(origin) { model.holdInput(.spaceNotSentCount) }
            tap(try letters())
            if isSecure {
                XCTAssertEqual(count(.spaceNotSentCount), 0, "MF20-SPACE-OF-PASSWORD-FIELD")
            } else {
                XCTAssertEqual(count(.spaceNotSentCount), 1, "control: a spacebar of an ordinary field")
            }
        }
    }

    /// And with a real finger that the system takes off the key.
    func testMF20ACancelledSpacebarKeepsItsField() throws {
        for isSecure in [false, true] {
            let model = try showEnglish(isSecure: isSecure), (window, space) = try spacebar()
            try ScreenFinger.tap(space, in: window, cancels: true, during: { goToAnOrdinaryField(model) })
            run(0.1)
            tap(try letters())
            if isSecure {
                XCTAssertEqual(count(.spaceNotSentCount), 0, "MF20-CANCELLED-SPACE-OF-PASSWORD-FIELD")
            } else {
                XCTAssertEqual(count(.spaceNotSentCount), 1, "control: a cancelled spacebar of an ordinary field")
            }
        }
    }

    /// The middle of the spacebar in its window, from where it is on the screen. Its label is another one on the English page.
    private func spacebar(_ label: String = "space") throws -> (UIWindow, CGPoint) {
        let window = try XCTUnwrap(window), root = try XCTUnwrap(controller?.view)
        let frame = try XCTUnwrap(AccessibilityTree.find(label, in: root), "setup: no key '\(label)'").accessibilityFrame
            .offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        let middle = CGPoint(x: frame.midX, y: frame.midY)
        XCTAssertTrue(frame.width > 60 && window.bounds.contains(middle), "setup: the spacebar is at \(frame)")
        return (window, middle)
    }

    /// The space goes into the field that is there when the finger lifts, but its tap is not counted.
    func testMF20ALiftedSpacebarKeepsItsField() throws {
        for isSecure in [false, true] {
            let model = try showEnglish(isSecure: isSecure), (window, space) = try spacebar()
            try ScreenFinger.tap(space, in: window, during: { goToAnOrdinaryField(model) })
            run(0.1)
            if isSecure {
                XCTAssertEqual(count(.controlButtonTapCount), 0, "MF20-LIFTED-SPACE-OF-PASSWORD-FIELD")
            } else {
                XCTAssertEqual(count(.controlButtonTapCount), 1, "control: a spacebar of an ordinary field")
            }
        }
    }

    /// It moves the cursor of the next field, but the moves are not counted.
    func testMF20AGlideOfAPasswordFieldIsNotCountedInTheNextField() throws {
        for isSecure in [false, true] {
            let model = try showEnglish(isSecure: isSecure), (window, space) = try spacebar()
            try ScreenFinger.tap(space, in: window, path: [30, 60, 90].map { CGPoint(x: space.x + $0, y: space.y) },
                                 during: { goToAnOrdinaryField(model) })
            run(0.1)
            if isSecure {
                XCTAssertEqual(count(.adjustTextPosition), 0, "MF20-GLIDE-OF-PASSWORD-FIELD")
            } else {
                XCTAssertGreaterThan(count(.adjustTextPosition), 0, "control: a glide of an ordinary field")
            }
        }
    }

    /// The system took a finger off the spacebar. The next one has a field of its own: a password field in between is over.
    func testMF20ACancelledSpacebarLeavesNothingToTheNextFinger() throws {
        let model = try showEnglish(isSecure: false), (window, space) = try spacebar()
        try ScreenFinger.tap(space, in: window, cancels: true)
        run(0.1)
        field.isSecureTextEntry = true
        model.hostChanged()
        XCTAssertTrue(model.isSecureInput, "setup")
        goToAnOrdinaryField(model)
        run(0.1)
        try ScreenFinger.tap(space, in: window)
        run(0.1)
        XCTAssertEqual(count(.controlButtonTapCount), 1, "MF20-STALE-SPACE")
    }

    /// While composing, a slide off the spacebar sends no space (Spec 057); a tap does.
    func testMF20ASpacebarThatSentNothing() throws {
        let (model, layer) = try show()
        for key in "ji3" { model.press(.char(key)) }
        run(0.1)
        XCTAssertTrue(model.isComposing, "setup: a draft is open")
        let (window, space) = try spacebar("空白")
        try ScreenFinger.tap(space, in: window, path: [CGPoint(x: space.x, y: space.y - 45)])
        XCTAssertEqual(count(.spaceNotSentCount), 0, "it waits for the next finger")
        tap(layer)
        XCTAssertEqual(count(.touchesBeganCount), 1, "setup: the finger was on the spacebar and on no letter")
        XCTAssertEqual(count(.spaceNotSentCount), 1, "a slide off the spacebar")
        try ScreenFinger.tap(space, in: window)
        tap(layer)
        XCTAssertEqual(count(.spaceNotSentCount), 1, "a tap sent its space")
        XCTAssertEqual(count(.controlButtonTapCount), 1, "positive control: the tap got to the spacebar")
    }

    func testMF20DelaysAreRangesAndOldReportsStillLoad() throws {
        var times = IOSDelayHistogram()
        for ms in [-5, 8, 9, 500, 501, Int.max] { times.add(ms) }
        XCTAssertEqual(times.counts, [2, 1, 0, 0, 0, 0, 1, 2])
        XCTAssertEqual(times.maxMs, IOSDelayHistogram.limitMs)
        XCTAssertEqual(times.report, "maxMs=600000 le8=2 le16=1 le33=0 le50=0 le100=0 le200=0 le500=1 gt500=2")

        var snapshot = IOSInputPipelineSnapshot()
        snapshot.delays[IOSInputDelay.touchToKeyboard.rawValue] = times
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: data), snapshot)
        XCTAssertTrue(snapshot.report.contains("touchToKeyboard maxMs=600000 le8=2"))
        XCTAssertTrue(snapshot.report.contains("liftToScreen maxMs=0 le8=0"))

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for delays in [nil, ["touchToKeyboard": ["counts": [1], "maxMs": 3]], ["a key": ["counts": Array(repeating: 1, count: 8), "maxMs": 3]]] as [Any?] {
            json["delays"] = delays
            let read = try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(read.delays, [:])
        }
    }
}
