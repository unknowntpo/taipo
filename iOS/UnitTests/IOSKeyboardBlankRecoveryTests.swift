@testable import TaipoIOSShared
import UIKit
import XCTest

/// Spec 053 MF22, regression tests for item 327: an iPhone keyboard that shows only its background (seen after a
/// screenshot) comes back.
@MainActor
final class IOSKeyboardBlankRecoveryTests: XCTestCase {
    private let settings = IOSKey2TextSettings()
    private var modelsAtHandover: [Int] = []
    private var savedOpaque: Any?
    private var savedDevMode: Bool!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        savedOpaque = IOSAppGroup.defaults.object(forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
        savedDevMode = settings.developerModeEnabled
        IOSAppGroup.defaults.set(false, forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
    }

    override func tearDown() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        AppearanceCalls.restore()
        IOSAppGroup.defaults.set(savedOpaque, forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
        settings.developerModeEnabled = savedDevMode
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func appear(_ vc: KeyboardViewController, _ isAppearing: Bool) {
        vc.beginAppearanceTransition(isAppearing, animated: false)
        vc.endAppearanceTransition()
    }

    private func makeShownController(
        field: FakeHostField? = nil
    ) -> (window: UIWindow, vc: KeyboardViewController) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let vc = KeyboardViewController()
        if let field { vc.hostProxyForTesting = field }
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        appear(vc, true)
        vc.view.layoutIfNeeded()
        pump(0.05)
        return (window, vc)
    }

    private func findCaptureView(in view: UIView) -> MultiTouchCaptureUIView? {
        if let capture = view as? MultiTouchCaptureUIView { return capture }
        for child in view.subviews {
            if let found = findCaptureView(in: child) { return found }
        }
        return nil
    }

    /// The keyboard UI is a child of its controller from the moment it is built. Its touch layer comes with the first layout, and
    /// a window of a test gets none by itself, so a missing layer alone does not prove that the keys are gone.
    private func hasKeys(_ vc: KeyboardViewController) -> Bool { !vc.children.isEmpty || findCaptureView(in: vc.view) != nil }

    /// The view that takes a touch in the middle of a blank keyboard. It must be inside the container, and its responder
    /// chain must lead to the controller, because UIKit sends an unhandled touch up that chain.
    private func viewUnderTap(_ vc: KeyboardViewController, in window: UIWindow) throws -> UIView {
        let center = vc.view.convert(CGPoint(x: vc.view.bounds.midX, y: vc.view.bounds.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(center, with: nil), "nothing takes the tap")
        XCTAssertTrue(hit.isDescendant(of: vc.view))
        XCTAssertTrue(sequence(first: hit as UIResponder, next: \.next).contains { $0 === vc }, "the tap does not lead to the controller")
        return hit
    }

    private func tapBlankKeyboard(_ vc: KeyboardViewController, in window: UIWindow) throws {
        _ = try viewUnderTap(vc, in: window)
        vc.touchesBegan([], with: nil)
        vc.view.layoutIfNeeded()
        pump(0.05)
    }

    private func releaseWindow(_ window: UIWindow) {
        window.rootViewController = nil
        window.isHidden = true
    }

    /// `viewDidDisappear` tears the keyboard down and iOS can leave the container on screen without a new
    /// `viewWillAppear`. Layout and the host foreground also reach closed keyboards, so they open nothing (MF11); one tap
    /// does, and typing works.
    func testMF22_tapReopensAKeyboardLeftOnScreenAfterDisappear() throws {
        let (window, vc) = makeShownController(field: FakeHostField())
        defer { releaseWindow(window) }
        XCTAssertTrue(vc.isKeyboardAttachedForTesting)
        XCTAssertNotNil(findCaptureView(in: vc.view))

        appear(vc, false)
        pump(0.05)
        XCTAssertFalse(vc.isKeyboardAttachedForTesting)
        XCTAssertFalse(hasKeys(vc))
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        NotificationCenter.default.post(name: .NSExtensionHostWillEnterForeground, object: nil)
        pump(0.05)
        XCTAssertNil(vc.modelForLeakTest, "a closed keyboard opened itself")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)

        try tapBlankKeyboard(vc, in: window)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "a tap left the keyboard blank")
        let capture = try XCTUnwrap(findCaptureView(in: vc.view), "touch capture layer missing after the tap")
        XCTAssertGreaterThan(capture.bounds.width, 0)
        XCTAssertGreaterThan(capture.bounds.height, 0)
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.press(.char("j"))
        XCTAssertTrue(model.isComposing, "typing did not work after the tap")
    }

    /// The container leaves its window after `viewDidDisappear` and comes back without `viewWillAppear`: the keys are there
    /// without a tap, and typing works.
    func testMF22_closedContainerPutBackInAWindowOpensByItself() throws {
        settings.developerModeEnabled = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        defer { releaseWindow(window) }

        appear(vc, false)
        vc.view.removeFromSuperview()
        pump(0.05)
        XCTAssertNil(vc.modelForLeakTest, "positive control: the closed keyboard gave its model back")
        container.view.addSubview(vc.view)
        container.view.layoutIfNeeded()
        pump(0.02)
        try assertTypes(vc)
        XCTAssertTrue(timelineLines().contains { $0.contains("kind=rebuiltAfterDisappear") })
        XCTAssertEqual(lossReason, .containerReturned)
    }

    /// The phone of 2026-12-24 09:18: a draft that is not sent, the screenshot editor covers the app, iOS frees the
    /// controller without `viewDidDisappear` and shows the same container again without any callback. The keys must be there
    /// at once, and the draft neither twice nor gone.
    func testMF22_containerShownAgainAfterAScreenshotHasItsKeysAndItsDraft() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField()
        weak var weakVC: KeyboardViewController?
        var host: UIView?, container: UIView?, writes: [String] = []
        try autoreleasepool {
            let shown = try showAsPlainView(in: window, field: field)
            let model = try XCTUnwrap(shown.vc.modelForLeakTest)
            for key in "ji3" { model.press(.char(key)) }
            writes = field.writes
            (host, container, weakVC) = (shown.host, shown.vc.view, shown.vc)
        }
        let draft = field.marked
        XCTAssertFalse(draft.isEmpty, "positive control: a draft is in the field")
        let view = try XCTUnwrap(container)
        view.removeFromSuperview()
        pump(1.5)
        XCTAssertNotNil(weakVC, "the controller is gone: nothing can bring the keys back")
        XCTAssertEqual(weakVC?.modelForLeakTest?.takesVoiceTextForTesting, false, "a voice text would go into a field nobody sees")

        try XCTUnwrap(host).addSubview(view)
        host?.layoutIfNeeded()  // as before the first picture; nothing else runs in between
        XCTAssertNotNil(findCaptureView(in: view), "blank when it slides in")
        pump(0.05)
        let vc = try XCTUnwrap(weakVC)
        XCTAssertEqual(vc.modelForLeakTest?.takesVoiceTextForTesting, true)
        XCTAssertEqual(field.marked, draft)
        XCTAssertEqual(field.writes, writes, "the draft was written again")
        XCTAssertEqual(field.sends, 0)
        try assertTypes(vc)
        XCTAssertTrue(field.marked.hasPrefix(draft), "typing goes on after the draft: \(field.marked)")
    }

    /// The same without a draft, and with a container that iOS showed for the first time without `viewWillAppear`.
    func testMF22_containerThatNeverAppearedGetsItsKeys() throws {
        settings.developerModeEnabled = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let root = QuietContainer()
        window.rootViewController = root
        window.isHidden = false
        defer { releaseWindow(window) }
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = FakeHostField()
        vc.view.frame = CGRect(x: 0, y: 130, width: 414, height: GboardKeyboardMetrics.totalHeight)
        pump(0.05)
        XCTAssertNil(vc.modelForLeakTest, "a keyboard outside a window builds nothing (MF12)")
        root.view.addSubview(vc.view)
        root.view.layoutIfNeeded()
        pump(0.02)
        try assertTypes(vc)
        XCTAssertTrue(timelineLines().contains { $0.contains("kind=rebuiltNeverAppeared") })
    }

    /// `viewDidDisappear` comes while the container stays on screen: the keyboard opens itself, no tap.
    func testMF22_keyboardLeftOnScreenAfterDisappearOpensByItself() throws {
        settings.developerModeEnabled = true
        KeyboardViewController.blankDelay = 0.1
        let (window, vc) = makeShownController(field: FakeHostField())
        defer { releaseWindow(window) }
        appear(vc, false)
        XCTAssertNil(vc.modelForLeakTest, "positive control: blank")
        pump(0.3)
        try assertTypes(vc)
        XCTAssertEqual(lossReason, .blankAfterDisappear)
    }

    /// A closed keyboard behind the one in use stays closed, also when its container comes into a window.
    func testMF22_closedKeyboardBehindAnotherOneStaysClosed() throws {
        KeyboardViewController.blankDelay = 0.1
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let (container, old) = showInQuietContainer(window, field: FakeHostField())
        defer { releaseWindow(window) }
        appear(old, false)
        let (nextWindow, next) = makeShownController(field: FakeHostField())
        defer { releaseWindow(nextWindow) }
        old.view.removeFromSuperview()
        container.view.addSubview(old.view)
        pump(0.3)
        XCTAssertNil(old.modelForLeakTest)
        XCTAssertTrue(next.isKeyboardAttachedForTesting)
    }

    /// Ten screenshots, each freed without `viewDidDisappear`: only the last keyboard is held, and it goes when the next
    /// one shows. Nothing adds up.
    func testMF22_tenScreenshotsHoldOneKeyboardAtMost() throws {
        for _ in 0..<2 { try autoreleasepool { try coverOnce() } }  // warm caches
        KeyboardViewController.letGoForTesting()
        pump(0.1)
        let before = IOSMemoryFlightRecorder.shared.counters
        let physBefore = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        var steps: [Double] = []
        modelsAtHandover = []
        for round in 1...10 {
            try autoreleasepool { try coverOnce() }
            pump(0.05)
            let now = IOSMemoryFlightRecorder.shared.counters
            XCTAssertEqual(now.liveModels - before.liveModels, 1, "round \(round)")
            XCTAssertEqual(now.liveVC - before.liveVC, 1, "round \(round)")
            steps.append(try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB)
        }
        KeyboardViewController.letGoForTesting()
        pump(0.1)
        let after = IOSMemoryFlightRecorder.shared.counters
        let physAfter = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        print("[MF22] ten screenshots: phys \(physBefore) -> \(physAfter) MB; each \(steps)")
        XCTAssertEqual(modelsAtHandover.map { $0 - before.liveModels }, Array(repeating: 1, count: 10), "two models at a handover")
        XCTAssertEqual(after.liveModels, before.liveModels)
        XCTAssertEqual(after.liveVC, before.liveVC)
        XCTAssertLessThan(physAfter - physBefore, 10)
    }

    /// iOS still holds the older controller, as in reports with `liveVC 2`, and its container is off screen: the next keyboard
    /// is the only one with a model. When the older container comes back alone, it has its keys again.
    func testMF22_heldKeyboardOffScreenNeverMakesASecondModel() throws {
        settings.developerModeEnabled = true
        let before = IOSMemoryFlightRecorder.shared.counters.liveModels
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let old = try autoreleasepool { try showAsPlainView(in: window, field: FakeHostField()) }
        old.vc.view.removeFromSuperview()
        pump(0.05)
        autoreleasepool { XCTAssertNotNil(old.vc.modelForLeakTest, "positive control: iOS sent no viewDidDisappear") }
        let (nextWindow, next) = autoreleasepool { makeShownController(field: FakeHostField()) }
        defer { releaseWindow(nextWindow) }
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before, 1)
        XCTAssertTrue(next.isKeyboardAttachedForTesting)
        XCTAssertTrue(timelineLines().contains { $0.contains("vcID=\(next.inputVCIDForTesting) ") && $0.contains("kind=containerReplaced") })
        autoreleasepool { appear(next, false) }
        next.view.removeFromSuperview()
        old.host.addSubview(old.vc.view)
        pump(0.05)
        try autoreleasepool { try assertTypes(old.vc) }
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before, 1)
    }

    /// The report tells which container came back and whether the app has spoken to it since.
    func testMF22_returnOfAContainerIsReported() throws {
        settings.developerModeEnabled = true
        for isTold in [false, true] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let shown = try showAsPlainView(in: window, field: FakeHostField())
            let id = shown.vc.inputVCIDForTesting
            shown.vc.view.removeFromSuperview()
            pump(0.05)
            XCTAssertTrue(timelineLines().contains { $0.contains("vcID=\(id) ") && $0.contains("kind=windowLeft") && $0.contains(" held=1 ") })
            let earlier = timelineLines()
            shown.host.addSubview(shown.vc.view)
            if isTold { shown.vc.textDidChange(nil) }
            pump(2.3)
            let rows = timelineLines(after: earlier)
            XCTAssertTrue(rows.contains { $0.contains("vcID=\(id) ") && $0.contains("kind=containerReturned") }, "\(rows)")
            XCTAssertTrue(rows.contains { $0.contains("kind=containerReturned") && $0.contains(" held=0 liveVC=") && $0.contains(" liveModels=") })
            XCTAssertTrue(rows.contains { $0.contains(isTold ? "kind=hostTold" : "kind=hostSilent") }, "\(rows)")
            XCTAssertEqual(lossReason, .containerReturned)
        }
    }

    /// One keyboard that iOS drops without a word after its container left the window.
    private func coverOnce() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let vc = try showAsPlainView(in: window, field: FakeHostField()).vc
        modelsAtHandover.append(IOSMemoryFlightRecorder.shared.counters.liveModels)
        try XCTUnwrap(vc.modelForLeakTest).press(.char("j"))
        vc.view.removeFromSuperview()
        releaseWindow(window)
    }

    /// The container comes back and leaves again before the main queue has its next turn. The keys that it got at once go
    /// again, no pool entry stays, and Key2Text unloads. In the other order it stays on screen, and the keys stay.
    func testMF22_quickReturnThatLeavesAgainKeepsNoKeys() throws {
        _ = try requireBundledKey2TextV4()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField()
        let shown = try showAsPlainView(in: window, field: field)
        KeyboardViewController.idleUnloadTimeout = 0.25
        let model = try XCTUnwrap(shown.vc.modelForLeakTest)
        for key in "ji3" { model.press(.char(key)) }
        shown.vc.view.removeFromSuperview()
        pump(0.05)
        XCTAssertFalse(hasKeys(shown.vc), "positive control: no keys off screen")

        let engine = KeyboardModel.key2TextEngine
        engine.clearMemoryWarningHoldForNextComposition()
        XCTAssertNotNil(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15))
        XCTAssertTrue(engine.isLoaded, "positive control")
        for _ in 0..<3 {
            shown.host.addSubview(shown.vc.view)
            shown.host.layoutIfNeeded()  // as before the first picture; nothing else runs in between
            XCTAssertNotNil(findCaptureView(in: shown.vc.view), "positive control: the keys come at once")
            shown.vc.view.removeFromSuperview()
        }
        pump(0.05)
        XCTAssertFalse(hasKeys(shown.vc), "all the keys stay in memory off screen")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)
        let deadline = Date().addingTimeInterval(3)
        while engine.isLoaded, Date() < deadline { pump(0.05) }
        XCTAssertFalse(engine.isLoaded, "Key2Text never unloads")

        shown.host.addSubview(shown.vc.view)
        shown.vc.view.removeFromSuperview()
        shown.host.addSubview(shown.vc.view)
        pump(0.05)
        XCTAssertTrue(shown.vc.modelForLeakTest === model, "the draft went")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 1)
        try assertTypes(shown.vc)
    }

    /// `viewDidDisappear` before or after the container leaves its window, in the same turn or a later one: nothing of the
    /// keyboard stays. The same when iOS announces it again (`viewWillAppear`) and then drops it without showing it.
    func testMF22_closedKeyboardIsFreedInAnyOrderOfTheCalls() throws {
        enum Step { case close, leave, turn, open }
        let orders: [(String, [Step])] = [
            ("close, leave", [.close, .leave]), ("close, turn, leave", [.close, .turn, .leave]),
            ("leave, close", [.leave, .close]), ("leave, turn, close", [.leave, .turn, .close]),
            ("leave, turn, open", [.leave, .turn, .open]), ("open again on screen, close, leave", [.open, .close, .leave]),
        ]
        for (name, steps) in orders {
            weak var weakVC: KeyboardViewController?
            weak var weakModel: KeyboardModel?
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
                let (container, vc) = showInQuietContainer(window, field: FakeHostField())
                (weakVC, weakModel) = (vc, vc.modelForLeakTest)
                XCTAssertNotNil(weakModel, name)
                for step in steps {
                    switch step {
                    case .close: appear(vc, false)
                    case .open: vc.viewWillAppear(false)  // UIKit skips it for a controller that it takes for shown
                    case .leave: vc.view.removeFromSuperview()
                    case .turn: pump(0.05)
                    }
                }
                vc.willMove(toParent: nil)
                vc.removeFromParent()
                pump(0.05)
                XCTAssertTrue(container.children.isEmpty)
                releaseWindow(window)
            }
            pump(0.1)
            XCTAssertNil(weakVC, "\(name): the controller stays")
            XCTAssertNil(weakModel, "\(name): the model stays")
            XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0, name)
        }
    }

    /// What must be true of every keyboard whose container is in no window and that did not close: no keys, no place in the
    /// pool, and nothing is written, also not by the conversion that was on its way.
    private func assertOffScreen(_ vc: KeyboardViewController, _ field: FakeHostField, _ waiting: DispatchWorkItem?, pool: Int,
                                 _ what: String, line: UInt = #line) throws {
        let model = try XCTUnwrap(vc.modelForLeakTest, "the draft went: \(what)", line: line)
        let writes = field.writes, buffer = model.bridge?.session.buffer
        XCTAssertFalse(hasKeys(vc), "the keys stay in memory: \(what)", line: line)
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, pool, what, line: line)
        XCTAssertEqual(try XCTUnwrap(waiting, line: line).isCancelled, true, "the conversion runs: \(what)", line: line)
        model.insertDirect("，")
        pump(0.5)
        XCTAssertEqual(field.writes, writes, "written off screen: \(what)", line: line)
        XCTAssertEqual(model.bridge?.session.buffer, buffer, what, line: line)
    }

    /// Two keyboards are open, the older one leaves its window and iOS says nothing. The rule is the same as for the held
    /// one. The newer one is not touched, and a third one takes the model of the older one back.
    func testMF22_olderOfTwoKeyboardsLeavesWithoutAWord() throws {
        let field = FakeHostField()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let old = try autoreleasepool { try showAsPlainView(in: window, field: field) }
        let (nextWindow, next) = autoreleasepool { makeShownController(field: FakeHostField()) }
        defer { releaseWindow(nextWindow) }
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 2, "positive control")
        weak var weakModel: KeyboardModel?
        try autoreleasepool {
            let model = try XCTUnwrap(old.vc.modelForLeakTest)
            weakModel = model
            for key in "ji3" { model.press(.char(key)) }
            let waiting = model.pendingPauseForTesting
            XCTAssertEqual(waiting?.isCancelled, false, "positive control")
            old.vc.view.removeFromSuperview()
            pump(0.05)
            try assertOffScreen(old.vc, field, waiting, pool: 1, "the older of two")
            XCTAssertTrue(next.isKeyboardAttachedForTesting)
        }
        let (thirdWindow, third) = autoreleasepool { makeShownController(field: FakeHostField()) }
        defer { releaseWindow(thirdWindow) }
        pump(0.1)
        XCTAssertNil(weakModel, "a keyboard off screen keeps its model for ever")
        XCTAssertTrue(third.isKeyboardAttachedForTesting)
        XCTAssertTrue(next.isKeyboardAttachedForTesting)

        old.host.addSubview(old.vc.view)
        pump(0.05)
        try assertTypes(old.vc)
    }

    /// The held keyboard is off screen and a newer one opens. The older container comes back while the newer one is still
    /// open: it has keys, not only a background.
    func testMF22_olderContainerComesBackWhileANewerKeyboardIsOpen() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let old = try showAsPlainView(in: window, field: FakeHostField())
        old.vc.view.removeFromSuperview()
        pump(0.05)
        let (nextWindow, next) = makeShownController(field: FakeHostField())
        defer { releaseWindow(nextWindow) }
        XCTAssertNil(old.vc.modelForLeakTest, "positive control: the newer keyboard took the model")
        old.vc.textDidChange(nil)
        XCTAssertNil(old.vc.modelForLeakTest, "a keyboard in no window opened itself")
        old.host.addSubview(old.vc.view)
        pump(0.05)
        try assertTypes(old.vc)
        XCTAssertTrue(next.isKeyboardAttachedForTesting)
    }

    /// The container left, then iOS announces it (`viewWillAppear`) in the same turn or a later one, and no window follows.
    /// When the window comes after all, the keys and the draft are there.
    func testMF22_announcedKeyboardWithoutAWindowKeepsNoKeys() throws {
        for isSameTurn in [true, false] {
            let what = "same turn \(isSameTurn)", field = FakeHostField()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let (container, vc) = showInQuietContainer(window, field: field)
            let model = try XCTUnwrap(vc.modelForLeakTest)
            for key in "ji3" { model.press(.char(key)) }
            let waiting = model.pendingPauseForTesting, marked = field.marked
            vc.view.removeFromSuperview()
            if !isSameTurn { pump(0.05) }
            vc.viewWillAppear(false)
            pump(0.05)
            try assertOffScreen(vc, field, waiting, pool: 0, what)

            container.view.addSubview(vc.view)
            container.view.layoutIfNeeded()  // as before the first picture; nothing else runs in between
            XCTAssertNotNil(findCaptureView(in: vc.view), what)
            finishMainQueueTurn()
            XCTAssertTrue(vc.modelForLeakTest === model, what)
            XCTAssertEqual(field.writes.filter { $0 == "，" }.count, 1, "the key that waited: \(what)")
            XCTAssertFalse(marked.isEmpty, "positive control")
            try assertTypes(vc)
            appear(vc, false)
        }
    }

    /// Read without a seam, so the test also builds on the commits before.
    private func hasTimer(_ vc: KeyboardViewController) -> Bool {
        (Mirror(reflecting: vc).children.first { $0.label == "statusTimer" }?.value as? Timer)?.isValid == true
    }

    /// Off screen a memory warning takes the model. Then iOS announces the keyboard and shows no window: its keys, its timer
    /// and its place in the pool go as if it still had its first model.
    func testMF22_announcedAfterAMemoryWarningKeepsNoKeys() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        vc.view.removeFromSuperview()
        pump(0.05)
        vc.didReceiveMemoryWarning()
        XCTAssertNil(vc.modelForLeakTest, "positive control")
        vc.viewWillAppear(false)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "positive control: the keys are built")
        pump(0.05)
        XCTAssertFalse(hasKeys(vc), "the keys stay in memory")
        XCTAssertFalse(hasTimer(vc), "the timer runs on")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)

        container.view.addSubview(vc.view)
        finishMainQueueTurn()
        XCTAssertTrue(hasTimer(vc))
        try assertTypes(vc)
        appear(vc, false)
    }

    /// Spec 065 Behavior 14: a memory warning takes the model off screen and its draft is kept. iOS announces the keyboard
    /// before the container is in its window: the draft is not looked for yet and not forgotten. In the window it is back,
    /// once and not confirmed; in another field it is gone and nothing is written.
    func testMF22_keptDraftWaitsForTheWindow() throws {
        for isNextTurn in [false, true] { for isSameField in [true, false] {
            let what = "window in the next turn: \(isNextTurn), same field: \(isSameField)"
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let field = FakeHostField("前文"), other = FakeHostField("別欄")
            let (container, vc) = showInQuietContainer(window, field: field)
            let model = try XCTUnwrap(vc.modelForLeakTest)
            for key in "ji3" { model.press(.char(key)) }
            vc.view.removeFromSuperview()
            pump(0.05)
            vc.didReceiveMemoryWarning()
            XCTAssertNil(vc.modelForLeakTest, "positive control, \(what)")
            XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "positive control, \(what)")
            if !isSameField { vc.hostProxyForTesting = other }
            let writes = field.writes.count

            vc.viewWillAppear(false)
            XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "forgotten without a window, \(what)")
            XCTAssertEqual(vc.modelForLeakTest?.isDraftOpen, false, what)
            XCTAssertEqual(field.writes.count, writes, "written without a window, \(what)")
            if isNextTurn { pump(0.05) }

            container.view.addSubview(vc.view)
            pump(0.05)
            let back = try XCTUnwrap(vc.modelForLeakTest, what)
            XCTAssertEqual(back.bridge?.session.buffer, isSameField ? "ji3" : "", what)
            XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "looked at once, \(what)")
            XCTAssertEqual(field.before, "前文", "confirmed, \(what)")
            XCTAssertEqual(field.sends, 0, what)
            XCTAssertEqual(other.writes, [], what)
            XCTAssertEqual(other.text, "別欄", what)
            if isSameField {
                back.press(.char("5"))
                XCTAssertEqual(back.bridge?.session.buffer, "ji35", "typing goes on, \(what)")
            }
            appear(vc, false)
        } }
    }

    /// A keyboard off screen left its draft (a memory warning took its model). The field still shows the draft.
    private func keepDraft(_ field: FakeHostField, _ window: UIWindow) throws -> (container: UIViewController, vc: KeyboardViewController) {
        let (container, vc) = showInQuietContainer(window, field: field)
        let model = try XCTUnwrap(vc.modelForLeakTest)
        for key in "ji3" { model.press(.char(key)) }
        vc.view.removeFromSuperview()
        pump(0.05)
        vc.didReceiveMemoryWarning()
        XCTAssertNil(vc.modelForLeakTest, "positive control")
        XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "positive control")
        return (container, vc)
    }

    /// The container comes back behind a cut link, and the app speaks before the notice takes the place of the keys: the kept
    /// draft waits for that and is back then.
    func testMF22_linkBackBeforeTheNoticeBringsTheKeptDraftBack() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField("前文")
        let (container, vc) = try keepDraft(field, window)
        try assertKeptDraftWaitsForTheLink(vc, field) { container.view.addSubview(vc.view) }
    }

    /// The same with a new container that iOS shows without `viewWillAppear`: the link is judged before the keys are built.
    func testMF22_containerThatNeverAppearedUsesUpNoDraftBehindACutLink() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField("前文")
        let (container, _) = try keepDraft(field, window)
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        vc.view.frame = CGRect(x: 0, y: 130, width: 414, height: GboardKeyboardMetrics.totalHeight)
        try assertKeptDraftWaitsForTheLink(vc, field) { container.view.addSubview(vc.view) }
    }

    private func assertKeptDraftWaitsForTheLink(_ vc: KeyboardViewController, _ field: FakeHostField, comeIn: () -> Void) throws {
        vc.contextEndedForTesting = true
        let writes = field.writes.count
        comeIn()
        pump(0.05)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "positive control")
        XCTAssertNil(vc.linkNoticeForTesting, "positive control")
        XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "used up behind a cut link")
        XCTAssertEqual(field.writes.count, writes, "written behind a cut link")

        vc.textDidChange(nil)
        pump(0.05)
        let model = try XCTUnwrap(vc.modelForLeakTest)
        XCTAssertEqual(model.bridge?.session.buffer, "ji3", "the draft did not come back")
        XCTAssertFalse(KeyboardModel.draftKeeper.holdsDraft, "looked at once")
        XCTAssertEqual(field.before, "前文", "confirmed")
        XCTAssertEqual(field.sends, 0)
        model.press(.char("5"))
        XCTAssertEqual(model.bridge?.session.buffer, "ji35", "typing goes on")
        appear(vc, false)
    }

    /// Spec 065 Behavior 14: off screen a keyboard has no place in the pool. iOS frees it there, and its draft is kept as well.
    func testMF22_draftOfAKeyboardFreedOffScreenIsKept() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField("前文")
        weak var freed: KeyboardViewController?
        try autoreleasepool {
            let shown = try showAsPlainView(in: window, field: field)
            let model = try XCTUnwrap(shown.vc.modelForLeakTest)
            KeyboardModel.draftKeeper.forget()
            if !model.isDraftOpen { for key in "ji3" { model.press(.char(key)) } }
            freed = shown.vc
            shown.vc.view.removeFromSuperview()
        }
        pump(0.05)
        XCTAssertNotNil(freed, "positive control: held")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0, "positive control")
        autoreleasepool { KeyboardViewController.letGoForTesting() }
        pump(0.05)
        XCTAssertNil(freed, "positive control: freed")
        XCTAssertTrue(KeyboardModel.draftKeeper.holdsDraft, "not kept")
        XCTAssertEqual(field.before, "前文", "confirmed")

        let (nextWindow, next) = makeShownController(field: field)
        defer { releaseWindow(nextWindow) }
        XCTAssertEqual(next.modelForLeakTest?.isDraftOpen, true, "the draft is lost")
        XCTAssertEqual(field.sends, 0)
    }

    /// Two keyboards are open, the older one leaves its window and a memory warning takes its model. It comes back without a
    /// word while the newer one is open: it has keys without a tap.
    func testMF22_olderOfTwoComesBackAfterAMemoryWarning() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let old = try showAsPlainView(in: window, field: FakeHostField())
        let (nextWindow, next) = makeShownController(field: FakeHostField())
        defer { releaseWindow(nextWindow) }
        old.vc.view.removeFromSuperview()
        pump(0.05)
        old.vc.didReceiveMemoryWarning()
        XCTAssertNil(old.vc.modelForLeakTest, "positive control")
        XCTAssertTrue(next.isKeyboardAttachedForTesting, "positive control")
        old.host.addSubview(old.vc.view)
        pump(0.05)
        try assertTypes(old.vc)
        XCTAssertTrue(next.isKeyboardAttachedForTesting)
    }

    /// iOS closes the keyboard and only hides a view above it; the window stays. It is not blank on screen, it is closed.
    /// Seen again after that, it opens by itself as before.
    func testMF22_closedKeyboardUnderAHiddenViewStaysClosed() throws {
        KeyboardViewController.blankDelay = 0.25
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        container.view.isHidden = true
        appear(vc, false)
        pump(0.5)
        XCTAssertNotNil(vc.view.window, "positive control")
        XCTAssertNil(vc.modelForLeakTest, "it opened itself")
        XCTAssertFalse(hasKeys(vc))
        XCTAssertFalse(hasTimer(vc))
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)

        container.view.isHidden = false
        NotificationCenter.default.post(name: .NSExtensionHostDidBecomeActive, object: nil)
        pump(0.7)
        try assertTypes(vc)
        appear(vc, false)
    }

    /// The keyboard left its window, iOS announces it, its keys go again, and `viewDidAppear` comes after that. Without a
    /// window it builds nothing; with the window the keys are there.
    func testMF22_lateViewDidAppearWithoutAWindowKeepsNoKeys() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        for isClosed in [false, true] {
            let what = "closed: \(isClosed)"
            vc.view.removeFromSuperview()
            pump(0.05)
            if isClosed {
                vc.viewDidDisappear(false)
            } else {
                vc.viewWillAppear(false)
            }
            pump(0.05)
            XCTAssertFalse(hasKeys(vc), "positive control, \(what)")
            vc.viewDidAppear(false)
            pump(0.05)
            XCTAssertFalse(hasKeys(vc), "the keys stay in memory, \(what)")
            XCTAssertFalse(hasTimer(vc), "the timer runs on, \(what)")
            XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0, what)

            container.view.addSubview(vc.view)
            pump(0.05)
            try assertTypes(vc)
        }
        appear(vc, false)
    }

    /// `viewDidDisappear`, then the container stays 0.25 s in its window and opens by itself, then it leaves without a word.
    func testMF22_containerThatOpenedByItselfAndLeavesKeepsNoKeys() throws {
        KeyboardViewController.blankDelay = 0.25
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (_, vc) = showInQuietContainer(window, field: FakeHostField())
        appear(vc, false)
        XCTAssertNil(vc.modelForLeakTest, "positive control")
        pump(0.4)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "positive control: it opened by itself")
        vc.view.layoutIfNeeded()
        XCTAssertNotNil(findCaptureView(in: vc.view), "positive control: it can be touched")
        vc.view.removeFromSuperview()
        pump(0.05)
        XCTAssertFalse(hasKeys(vc))
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)
    }

    /// iOS warns about memory while the editor is open: the model goes too, the keys still come back with the container.
    func testMF22_memoryWarningWhileAwayTakesTheModelAndTheKeysStillComeBack() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        weak var weakVC: KeyboardViewController?
        weak var weakModel: KeyboardModel?
        var host: UIView?, container: UIView?
        try autoreleasepool {
            let shown = try showAsPlainView(in: window, field: FakeHostField())
            (host, container, weakVC, weakModel) = (shown.host, shown.vc.view, shown.vc, shown.vc.modelForLeakTest)
        }
        let view = try XCTUnwrap(container)
        view.removeFromSuperview()
        pump(0.05)
        autoreleasepool { XCTAssertNotNil(weakModel, "positive control: the draft is kept") }
        try autoreleasepool { try XCTUnwrap(weakVC).didReceiveMemoryWarning() }
        pump(0.05)
        XCTAssertNil(weakModel)
        try XCTUnwrap(host).addSubview(view)
        host?.layoutIfNeeded()  // as before the first picture; nothing else runs in between
        XCTAssertNotNil(findCaptureView(in: view), "blank when it slides in")
        pump(0.05)
        try assertTypes(try XCTUnwrap(weakVC))
    }

    /// What the hold costs while the app is covered, and how long the keys take to come back. The numbers are printed. Each
    /// round runs with the hold and without it: Key2Text loads and unloads in both, so only the difference is the hold.
    func testMF22_costOfTheHold() throws {
        try autoreleasepool { try coverOnce() }  // warm caches
        KeyboardViewController.letGoForTesting()
        KeyboardViewController.idleUnloadTimeout = 0.1
        pump(0.5)
        var held: [Double] = [], letGo: [Double] = [], back: [Double] = []
        for round in 0..<10 {
            let isHeld = round.isMultiple(of: 2)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            let base = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
            var host: UIView?, container: UIView?
            try autoreleasepool {
                let shown = try showAsPlainView(in: window, field: FakeHostField())
                (host, container) = (shown.host, shown.vc.view)
                container?.removeFromSuperview()
                if !isHeld { KeyboardViewController.letGoForTesting() }
            }
            pump(0.5)
            let view = try XCTUnwrap(container)
            XCTAssertNil(findCaptureView(in: view), "the keyboard UI stays in memory off screen")
            let growth = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB - base
            if isHeld { held.append(growth) } else { letGo.append(growth) }
            let start = CFAbsoluteTimeGetCurrent()
            host?.addSubview(view)
            host?.layoutIfNeeded()
            if isHeld { back.append((CFAbsoluteTimeGetCurrent() - start) * 1000) }
            XCTAssertEqual(findCaptureView(in: view) != nil, isHeld)
            pump(0.05)
            KeyboardViewController.letGoForTesting()
            releaseWindow(window)
            pump(0.5)
        }
        let engine = KeyboardModel.key2TextEngine
        engine.unload()
        let decoded = expectation(description: "decode after a reload")
        let start = CFAbsoluteTimeGetCurrent()
        engine.convertAsync(keys: "ji3", beamSize: 1) { _ in decoded.fulfill() }
        wait(for: [decoded], timeout: 20)
        print("[MF22] MB with the hold \(held), without \(letGo); keys back in ms \(back); Key2Text loads and decodes in \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000)) ms")
        XCTAssertLessThan(held.sorted()[2] - letGo.sorted()[2], 3)
    }

    /// Attached but nothing is painted when the app is active again: the view is built again with the same model.
    func testMF22_keyboardThatPaintsNothingIsBuiltAgain() throws {
        settings.developerModeEnabled = true
        let (window, vc) = makeShownController(field: FakeHostField())
        defer { releaseWindow(window) }
        let model = try XCTUnwrap(vc.modelForLeakTest)
        XCTAssertTrue(vc.isDrawnForTesting, "positive control: the keys are painted")
        let shown = try XCTUnwrap(vc.children.first)
        NotificationCenter.default.post(name: .NSExtensionHostDidBecomeActive, object: nil)
        pump(0.7)
        XCTAssertTrue(vc.children.first === shown, "a painted keyboard was built again")

        vc.children.first?.view.isHidden = true
        XCTAssertFalse(vc.isDrawnForTesting)
        NotificationCenter.default.post(name: .NSExtensionHostDidBecomeActive, object: nil)
        pump(0.7)
        XCTAssertTrue(vc.isDrawnForTesting)
        XCTAssertTrue(vc.modelForLeakTest === model)
        XCTAssertEqual(lossReason, .blankNotDrawn)
    }

    /// iOS cut the link to the app: nothing counts as sent, and the draft stays in the keyboard.
    func testMF22_behindACutLinkNothingCountsAsSent() throws {
        settings.developerModeEnabled = true
        let field = FakeHostField()
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }
        let model = try XCTUnwrap(vc.modelForLeakTest)
        for key in "ji3" { model.press(.char(key)) }
        XCTAssertFalse(field.marked.isEmpty)
        let earlier = timelineLines(), writes = field.writes
        vc.hostLinkCutForTesting = true
        model.press(.enter)
        XCTAssertEqual(field.writes, writes)
        XCTAssertEqual(field.sends, 0)
        XCTAssertTrue(model.isComposing, "the draft is gone although it was not sent")
        model.press(.char("5"))
        XCTAssertTrue(model.isComposing, "a typed key took the draft away")
        XCTAssertEqual(field.writes, writes)
        pump(0.05)
        XCTAssertNotNil(vc.linkNoticeForTesting, "the keys stay although they write nowhere")
        XCTAssertEqual(lossReason, .hostLinkLost)
        XCTAssertFalse(timelineLines(after: earlier).contains { $0.contains("kind=sendSucceeded") })
    }

    /// Spec 058 SB27: behind a cut link the app says nothing when its field becomes a password field, or one of an unknown kind
    /// with the same identifier, or when the identifier is gone. A tap on a candidate, a key, and the check two seconds after the
    /// return ask the field before they write a row.
    func testMF22_tapBehindACutLinkInAPasswordFieldLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.password) { try XCTUnwrap($0.modelForLeakTest).tap(0) }
    }

    func testMF22_tapBehindACutLinkInAnUnknownFieldLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.unknownKind) { try XCTUnwrap($0.modelForLeakTest).tap(0) }
    }

    func testMF22_checkOfACutLinkInAPasswordFieldLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.password) { $0.reportLink() }
    }

    func testMF22_checkOfACutLinkInAnUnknownFieldLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.unknownKind) { $0.reportLink() }
    }

    func testMF22_pressBehindACutLinkWithoutAnIdentifierLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.noIdentifier) { try XCTUnwrap($0.modelForLeakTest).tap(0) }
        try assertNoRowFromAnOldAnswer(.noIdentifier) { try XCTUnwrap($0.modelForLeakTest).press(.char("j")) }
    }

    func testMF22_checkOfACutLinkWithoutAnIdentifierLeavesNoRow() throws {
        try assertNoRowFromAnOldAnswer(.noIdentifier) { $0.reportLink() }
    }

    /// What the app can do with its field without telling the keyboard.
    private enum QuietChange { case password, unknownKind, noIdentifier }

    private func change(_ field: FakeHostField, of vc: KeyboardViewController, _ change: QuietChange) throws {
        switch change {
        case .password: field.isSecureTextEntry = true
        case .noIdentifier: field.id = nil
        case .unknownKind:
            let unknown = UnknownSecurityHostProxy()
            unknown.id = try XCTUnwrap(field.id)
            vc.hostProxyForTesting = unknown
        }
    }

    private var keptLoss: IOSFrozenBlackbox? { IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.frozenKeyboardLoss }

    /// Spec 058 SB27: the same for what iOS tells about the window, the app and a screenshot, and for the check five seconds later,
    /// on screen and off screen, where no timer asks. In an ordinary field each leaves its row.
    func testMF22_windowAndAppLeaveNoRowInAFieldThatChangedWithoutAWord() throws {
        settings.developerModeEnabled = true
        let notices: [(row: String, name: Notification.Name)] = [
            ("kind=hostInactive", .NSExtensionHostWillResignActive), ("kind=hostBackground", .NSExtensionHostDidEnterBackground),
            ("kind=hostForeground", .NSExtensionHostWillEnterForeground), ("kind=hostActive", .NSExtensionHostDidBecomeActive),
            ("kind=screenshot", UIApplication.userDidTakeScreenshotNotification),
        ]
        let changes: [QuietChange?] = [nil, .password, .unknownKind, .noIdentifier]
        for quiet in changes {
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let field = FakeHostField("前文"), id = field.id
            let shown = try showAsPlainView(in: window, field: field)
            func check(_ row: String, _ act: () -> Void) throws {
                let what = "\(row), \(quiet.map { "\($0)" } ?? "no change"), in a window: \(shown.vc.view.window != nil)"
                // An ordinary field again, and the app tells it.
                (field.isSecureTextEntry, field.id) = (false, id)
                shown.vc.hostProxyForTesting = field
                shown.vc.textDidChange(nil)
                XCTAssertTrue(IOSMemoryFlightRecorder.shared.isDiagnosticEligibleForTesting, "positive control: \(what)")
                let earlier = timelineLines(), kept = keptLoss
                if let quiet { try change(field, of: shown.vc, quiet) }
                act()
                finishMainQueueTurn()
                let rows = timelineLines(after: earlier)
                if quiet == nil {
                    XCTAssertTrue(rows.contains { $0.contains(row) }, "positive control: \(what): \(rows)")
                } else {
                    XCTAssertEqual(rows, [], "a row from an old answer about the field: \(what)")
                    XCTAssertEqual(keptLoss, kept, "an old answer about the field changed the reason that is kept: \(what)")
                }
            }
            func checkNotices() throws {
                for notice in notices { try check(notice.row) { NotificationCenter.default.post(name: notice.name, object: nil) } }
                try check("rawn") { KeyboardViewController.reportDrawing() }  // `drawn` or `notDrawn`
            }
            try checkNotices()
            try check("kind=windowLeft") { shown.vc.view.removeFromSuperview() }
            try checkNotices()
            try check("kind=windowEntered") { shown.host.addSubview(shown.vc.view) }
        }
    }

    /// The keyboard is back in its ordinary field behind a cut link. First `act` in that field: one row, and its reason is kept.
    /// Then the same after the field changed without a word. The timer that asks every second does not run in between.
    private func assertNoRowFromAnOldAnswer(_ quiet: QuietChange, _ act: (KeyboardViewController) throws -> Void) throws {
        settings.developerModeEnabled = true
        for isChanged in [false, true] {
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let field = FakeHostField("前文")
            let shown = try showAsPlainView(in: window, field: field)
            let own = " vcID=\(shown.vc.inputVCIDForTesting) "
            shown.vc.view.removeFromSuperview()
            pump(0.05)
            shown.vc.hostLinkCutForTesting = true
            shown.host.addSubview(shown.vc.view)
            finishMainQueueTurn()
            XCTAssertTrue(shown.vc.isKeyboardAttachedForTesting, "positive control")
            let earlier = timelineLines()
            XCTAssertTrue(earlier.contains { $0.contains(own) && $0.contains("kind=containerReturned") }, "positive control: an ordinary field")
            let kept = keptLoss
            XCTAssertEqual(kept?.reason, .containerReturned, "positive control")

            if isChanged { try change(field, of: shown.vc, quiet) }
            try act(shown.vc)
            finishMainQueueTurn()
            XCTAssertNotNil(shown.vc.linkNoticeForTesting, "the user is not told, changed: \(isChanged)")
            let rows = timelineLines(after: earlier).filter { $0.contains(own) }
            if isChanged {
                XCTAssertEqual(rows, [], "a row from an old answer about the field")
                XCTAssertEqual(keptLoss, kept, "an old answer about the field changed the reason that is kept")
            } else {
                XCTAssertEqual(rows.filter { $0.contains("kind=linkCut") }.count, 1, "\(rows)")
                XCTAssertEqual(lossReason, .hostLinkLost)
            }
        }
    }

    /// The container comes back and the link is gone: no keys that write nowhere, but words that say so. When the app speaks
    /// to the keyboard again, the keys come back.
    func testMF22_cutLinkShowsWordsInsteadOfKeys() throws {
        settings.developerModeEnabled = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField()
        let shown = try showAsPlainView(in: window, field: field)
        shown.vc.view.removeFromSuperview()
        pump(0.05)
        shown.vc.hostLinkCutForTesting = true
        shown.host.addSubview(shown.vc.view)
        pump(2.3)
        XCTAssertFalse(hasKeys(shown.vc), "keys that write nowhere")
        XCTAssertEqual(shown.vc.linkNoticeForTesting?.isEmpty, false)
        XCTAssertEqual(lossReason, .hostLinkLost)
        shown.vc.view.setNeedsLayout()
        shown.vc.view.layoutIfNeeded()
        NotificationCenter.default.post(name: .NSExtensionHostWillEnterForeground, object: nil)
        XCTAssertFalse(hasKeys(shown.vc), "layout brought the keys back")

        shown.vc.hostLinkCutForTesting = nil
        shown.vc.textDidChange(nil)
        XCTAssertNil(shown.vc.linkNoticeForTesting)
        try assertTypes(shown.vc)
    }

    /// The notice of a cut link is on screen instead of the keys.
    private func showLinkNotice(_ vc: KeyboardViewController) throws {
        vc.hostLinkCutForTesting = true
        try XCTUnwrap(vc.modelForLeakTest).press(.char("j"))
        pump(0.05)
        XCTAssertNotNil(vc.linkNoticeForTesting, "positive control")
        XCTAssertFalse(hasKeys(vc), "positive control")
    }

    /// Spec 065 Behavior 13: a key ends the draft when the app emptied its field. Behind a cut link the host may only look
    /// empty: the draft stays, and the key joins it when the link is back.
    func testMF22_aFieldThatLooksEmptyBehindACutLinkKeepsTheDraft() throws {
        let field = FakeHostField()
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }
        let model = try XCTUnwrap(vc.modelForLeakTest)
        for key in "ji3" { model.press(.char(key)) }
        model.refreshStatus()  // the timer has seen the field with its text
        vc.hostLinkCutForTesting = true
        field.looksEmpty = true
        pump(0.4)
        let writes = field.writes
        model.press(.char("5"))
        XCTAssertEqual(model.bridge?.session.buffer, "ji3", "the draft ended behind a cut link")
        XCTAssertEqual(field.writes, writes)
        field.looksEmpty = false
        vc.hostLinkCutForTesting = nil
        vc.textDidChange(nil)
        XCTAssertEqual(model.bridge?.session.buffer, "ji35", "the key is lost")
    }

    /// The keyboard closes while it shows the notice, the link comes back without a window, then the same container: keys,
    /// without a tap and without an appearance call.
    func testMF22_closedBehindTheNoticeComesBackWithKeys() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        try showLinkNotice(vc)
        appear(vc, false)
        XCTAssertNil(vc.linkNoticeForTesting, "a closed keyboard keeps its notice")
        vc.view.removeFromSuperview()
        pump(0.05)
        vc.hostLinkCutForTesting = nil
        vc.textDidChange(nil)
        XCTAssertFalse(hasKeys(vc), "keys without a window")

        container.view.addSubview(vc.view)
        pump(0.05)
        try assertTypes(vc)
        appear(vc, false)
    }

    /// The link comes back while a view above is hidden. Closed: nothing is built. Not closed: no keys nobody sees, and a tap
    /// brings them when the container is seen again.
    func testMF22_linkBackUnderAHiddenViewBuildsNoKeys() throws {
        KeyboardViewController.blankDelay = 0.25
        for isClosed in [true, false] {
            let what = "closed: \(isClosed)"
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let (container, vc) = showInQuietContainer(window, field: FakeHostField())
            try showLinkNotice(vc)
            container.view.isHidden = true
            if isClosed { appear(vc, false) }
            vc.hostLinkCutForTesting = nil
            vc.textDidChange(nil)
            pump(0.5)
            XCTAssertNotNil(vc.view.window, "positive control, \(what)")
            XCTAssertFalse(hasKeys(vc), what)
            if isClosed {
                XCTAssertNil(vc.modelForLeakTest, "it opened itself")
                XCTAssertFalse(hasTimer(vc), "the timer runs on")
                XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)
            }

            container.view.isHidden = false
            vc.touchesBegan([], with: nil)
            XCTAssertNil(vc.linkNoticeForTesting, what)
            XCTAssertTrue(vc.isKeyboardAttachedForTesting, "a tap brings no keys, \(what)")
            vc.view.layoutIfNeeded()
            XCTAssertNotNil(findCaptureView(in: vc.view), "a tap brings keys that take no touch, \(what)")
            appear(vc, false)
        }
    }

    /// Spec 058 SB27: SwiftUI calls `onDisappear` of the space bar after its keyboard closed. The closed keyboard must not
    /// lift the silence of the password field in front.
    func testMF22_closedKeyboardDoesNotLiftTheSilenceOfAPasswordField() throws {
        let (window, old) = makeShownController(field: FakeHostField())
        defer { releaseWindow(window) }
        let closed = try XCTUnwrap(old.modelForLeakTest)
        appear(old, false)
        let secret = FakeHostField()
        secret.isSecureTextEntry = true
        let (nextWindow, _) = makeShownController(field: secret)
        defer { releaseWindow(nextWindow) }
        XCTAssertTrue(IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting)
        closed.enter(.user)
        XCTAssertTrue(IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting)
    }

    /// Spec 058 SB27: engine and flight recorder.
    private var silences: [Bool] {
        [KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting]
    }

    private func passwordField() -> FakeHostField {
        let field = FakeHostField()
        field.isSecureTextEntry = true
        return field
    }

    /// Spec 058 SB27: iOS tells an older keyboard about its ordinary field, late, while the one in front is in a password field.
    /// The silence stays. In use again, the older one may lift it.
    func testMF22_keyboardNotInUseTakesNoSilenceFromAPasswordField() throws {
        enum Way: CaseIterable { case away, stillAttached, closed, closedUnderAHiddenView, closedInItsWindow, hidden }
        for way in Way.allCases {
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let (container, old) = showInQuietContainer(window, field: FakeHostField("前文"))
            XCTAssertFalse(KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, "positive control, \(way)")
            if way == .closedUnderAHiddenView || way == .hidden { container.view.isHidden = true }
            if [.closed, .closedUnderAHiddenView, .closedInItsWindow].contains(way) { appear(old, false) }
            if way == .away || way == .closed {
                old.view.removeFromSuperview()
                pump(0.05)
            }
            let secret = passwordField()
            let (nextWindow, front) = makeShownController(field: secret)
            defer { releaseWindow(nextWindow) }
            XCTAssertEqual(silences, [true, true], "positive control, \(way)")
            if way == .stillAttached { old.view.removeFromSuperview() }  // its keys go in the next turn
            XCTAssertEqual(old.isKeyboardAttachedForTesting, way == .stillAttached || way == .hidden, "positive control, \(way)")
            XCTAssertEqual(old.view.window != nil, [.closedUnderAHiddenView, .closedInItsWindow, .hidden].contains(way), "positive control, \(way)")

            old.selectionWillChange(nil)
            old.textDidChange(nil)
            XCTAssertEqual(silences, [true, true], "a keyboard not in use lifted the silence, \(way)")
            pump(0.05)
            XCTAssertEqual(silences, [true, true], "lifted later, \(way)")

            // Nor does it take the place of a keyboard in an ordinary field.
            let frontModel = try XCTUnwrap(front.modelForLeakTest)
            secret.isSecureTextEntry = false
            front.textDidChange(nil)
            XCTAssertEqual(silences, [false, false], "positive control: the password field is gone, \(way)")
            old.textDidChange(nil)
            XCTAssertTrue(front.inputValidity(for: frontModel).isActiveMount, "a keyboard not in use took the place of the one in front, \(way)")
            secret.isSecureTextEntry = true
            front.textDidChange(nil)
            XCTAssertEqual(silences, [true, true], "positive control: a password field again, \(way)")

            appear(front, false)
            container.view.isHidden = false
            container.view.addSubview(old.view)
            pump(0.05)
            if way == .away || way == .stillAttached {
                let model = try XCTUnwrap(old.modelForLeakTest)
                XCTAssertTrue(old.inputValidity(for: model).isActiveMount, "the keyboard that came back did not take its place, \(way)")
            }
            if old.isKeyboardAttachedForTesting { old.textDidChange(nil) } else { old.touchesBegan([], with: nil) }
            XCTAssertFalse(KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, "the keyboard in use stays silent, \(way)")
            appear(old, false)
        }
    }

    /// Spec 058 SB27: a key waits in an ordinary field, then a password field gets its keyboard, and only then the first one
    /// leaves. It comes back while the other one is still in use: the key goes in once and is no new sign of the user.
    func testMF22_aKeyThatWaitedTakesNoSilenceFromAPasswordField() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField("前文"), id = field.id, secret = passwordField()
        let (container, old) = showInQuietContainer(window, field: field)
        let model = try XCTUnwrap(old.modelForLeakTest)
        let (nextWindow, front) = makeShownController(field: secret)
        defer { releaseWindow(nextWindow) }
        // All in one turn: the wait for the field ends after 0.3 s.
        field.id = nil
        model.insertDirect("，")
        XCTAssertFalse(KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, "positive control: a key of the user lifts it")
        front.viewWillAppear(false)
        XCTAssertEqual(silences, [true, true], "positive control: the password field is in front")
        old.view.removeFromSuperview()
        pump(0.05)
        XCTAssertTrue(old.modelForLeakTest === model, "positive control: the key is kept")
        XCTAssertEqual(field.writes, [], "positive control: the key waits")
        field.id = id

        container.view.addSubview(old.view)
        pump(0.05)
        XCTAssertTrue(old.isKeyboardAttachedForTesting && front.isKeyboardAttachedForTesting, "positive control: both in use")
        XCTAssertEqual(field.writes, ["，"], "the key goes in once")
        XCTAssertEqual(field.text, "前文，")
        XCTAssertEqual(silences, [true, true], "a key that waited lifted the silence")
        old.textDidChange(nil)
        XCTAssertEqual(silences, [true, true], "the echo of that key lifted the silence")
        XCTAssertEqual(secret.writes, [], "written into the password field")

        model.insertDirect("。")
        XCTAssertEqual(field.text, "前文，。")
        XCTAssertFalse(KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, "the keyboard the user types on stays silent")
        appear(front, false)
        appear(old, false)
    }

    /// The keyboard of a password field comes back without `viewWillAppear`. The keyboard that was open meanwhile is closed, and
    /// iOS tells it about its ordinary field: the silence is not its own any more.
    func testMF22_passwordFieldThatComesBackStaysSilent() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let (container, secret) = showInQuietContainer(window, field: passwordField())
        secret.view.removeFromSuperview()
        pump(0.05)
        let (nextWindow, closed) = makeShownController(field: FakeHostField("前文"))
        defer { releaseWindow(nextWindow) }
        XCTAssertFalse(KeyboardModel.key2TextEngine.isSecureInputActiveForTesting, "positive control")
        appear(closed, false)

        container.view.addSubview(secret.view)
        pump(0.05)
        XCTAssertTrue(secret.isKeyboardAttachedForTesting, "positive control")
        XCTAssertEqual(silences, [true, true], "positive control")
        closed.textDidChange(nil)
        XCTAssertEqual(silences, [true, true], "a closed keyboard lifted the silence of the one that came back")
        appear(secret, false)
    }

    /// Spec 058 SB27: two keyboards are on screen and the user types on the newer one. The field of the older one becomes a
    /// password field. The host tells it, or its own timer finds out. Nothing that the newer one does by itself lifts the
    /// silence then, not even its close. A key of the user does, until the password field speaks again.
    func testMF22_nothingLiftsTheSilenceOfAFieldThatBecameAPasswordField() throws {
        enum Way: CaseIterable { case timer, notice, closes, leaves }
        for (way, isTold) in Way.allCases.flatMap({ [($0, true), ($0, false)] }) {
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            let nextWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window); releaseWindow(nextWindow) }
            let secret = FakeHostField("前文"), what = "\(way), told: \(isTold)"
            let (_, older) = showInQuietContainer(window, field: secret)
            let (_, newer) = showInQuietContainer(nextWindow, field: FakeHostField("別欄"))
            let olderModel = try XCTUnwrap(older.modelForLeakTest), newerModel = try XCTUnwrap(newer.modelForLeakTest)
            newerModel.insertDirect("，")
            XCTAssertEqual(silences, [false, false], "positive control, \(what)")

            secret.isSecureTextEntry = true
            if isTold { older.textDidChange(nil) } else { olderModel.refreshStatus() }
            XCTAssertEqual(silences, [true, true], "positive control: a password field, \(what)")
            switch way {
            case .timer: newerModel.refreshStatus()
            case .notice: newer.textDidChange(nil)
            case .closes: appear(newer, false)
            case .leaves: newer.view.removeFromSuperview()
            }
            XCTAssertEqual(silences, [true, true], "the other keyboard lifted the silence of a password field, \(what)")
            pump(0.05)
            XCTAssertEqual(silences, [true, true], "lifted later, \(what)")

            if way == .timer || way == .notice {
                newerModel.insertDirect("。")
                XCTAssertEqual(silences, [false, false], "the keyboard the user types on stays silent, \(what)")
                olderModel.refreshStatus()
                XCTAssertEqual(silences, [true, true], "the password field did not speak again, \(what)")
            }
            secret.isSecureTextEntry = false
            older.textDidChange(nil)
            XCTAssertEqual(silences, [false, false], "silent without a password field, \(what)")
            appear(older, false)
            if way == .timer || way == .notice { appear(newer, false) }
        }
    }

    /// Spec 058 SB27: two password fields. The one that is left still counts, whichever goes first.
    func testMF22_silenceLastsUntilTheLastPasswordFieldIsGone() throws {
        for isOlderFirst in [true, false] {
            KeyboardViewController.resetAttachedControllersForTesting()
            let fields = [passwordField(), passwordField()]
            let (window, older) = makeShownController(field: fields[0])
            defer { releaseWindow(window) }
            let (nextWindow, newer) = makeShownController(field: fields[1])
            defer { releaseWindow(nextWindow) }
            XCTAssertEqual(silences, [true, true], "positive control")
            let order = isOlderFirst ? [(fields[0], older), (fields[1], newer)] : [(fields[1], newer), (fields[0], older)]
            order[0].0.isSecureTextEntry = false
            order[0].1.textDidChange(nil)
            XCTAssertEqual(silences, [true, true], "lifted while another password field is open, older first: \(isOlderFirst)")
            order[1].0.isSecureTextEntry = false
            order[1].1.textDidChange(nil)
            XCTAssertEqual(silences, [false, false], "silent without a password field, older first: \(isOlderFirst)")
            appear(newer, false)
            appear(older, false)
        }
    }

    /// Spec 058 SB27: iOS announces the keyboard of a password field before its window comes. The keyboard that is still on
    /// screen gets a late notice and its timer runs: the silence stays.
    func testMF22_announcedPasswordFieldIsSilentBeforeItsWindow() throws {
        let (window, shown) = makeShownController(field: FakeHostField("前文"))
        defer { releaseWindow(window) }
        XCTAssertEqual(silences, [false, false], "positive control")
        let announced = KeyboardViewController()
        announced.hostProxyForTesting = passwordField()
        announced.loadViewIfNeeded()
        appear(announced, true)
        XCTAssertNil(announced.view.window, "positive control")
        XCTAssertEqual(silences, [true, true], "positive control: a password field")

        shown.textDidChange(nil)
        try XCTUnwrap(shown.modelForLeakTest).refreshStatus()
        XCTAssertEqual(silences, [true, true], "the keyboard on screen lifted the silence of the announced one")

        appear(announced, false)
        shown.textDidChange(nil)
        XCTAssertEqual(silences, [false, false], "silent without a password field")
        appear(shown, false)
    }

    /// Spec 058 SB27: the same for a keyboard that was on screen and left without `viewDidDisappear`. iOS announces it again, and
    /// its keys go in the next turn because no window came. Until the window comes or it closes, it still counts.
    func testMF22_passwordFieldAnnouncedAgainIsSilentBeforeItsWindow() throws {
        for isNextTurn in [false, true] {
            KeyboardViewController.resetAttachedControllersForTesting()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let (container, secret) = showInQuietContainer(window, field: passwordField())
            let (nextWindow, shown) = makeShownController(field: FakeHostField("前文"))
            defer { releaseWindow(nextWindow) }
            let shownModel = try XCTUnwrap(shown.modelForLeakTest)
            secret.view.removeFromSuperview()
            pump(0.05)
            shown.textDidChange(nil)
            XCTAssertEqual(silences, [false, false], "positive control: the password field left the screen")

            secret.viewWillAppear(false)
            XCTAssertNil(secret.view.window, "positive control")
            XCTAssertEqual(silences, [true, true], "positive control: a password field")
            if isNextTurn {
                pump(0.05)
                XCTAssertFalse(secret.isKeyboardAttachedForTesting, "positive control: its keys went")
            }
            shown.textDidChange(nil)
            shownModel.refreshStatus()
            XCTAssertEqual(silences, [true, true], "lifted before the window of the keyboard announced again, next turn: \(isNextTurn)")

            container.view.addSubview(secret.view)
            pump(0.05)
            shown.textDidChange(nil)
            XCTAssertEqual(silences, [true, true], "lifted in its window, next turn: \(isNextTurn)")
            appear(secret, false)
            shown.textDidChange(nil)
            XCTAssertEqual(silences, [false, false], "silent without a password field, next turn: \(isNextTurn)")
            appear(shown, false)
        }
    }

    /// Spec 058 SB27: the host does not tell any more what a field is. That is not an ordinary field: a password field still
    /// counts, and a key or an appearance in such a field ends no other password field either.
    func testMF22_unknownFieldLiftsNoSilence() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let secret = passwordField(), field = FakeHostField("前文")
        let (_, older) = showInQuietContainer(window, field: secret)
        let (nextWindow, newer) = makeShownController(field: field)
        defer { releaseWindow(nextWindow) }
        let olderModel = try XCTUnwrap(older.modelForLeakTest), newerModel = try XCTUnwrap(newer.modelForLeakTest)
        newerModel.insertDirect("，")
        XCTAssertEqual(silences, [false, false], "positive control: a key of the user lifts it")
        olderModel.refreshStatus()
        XCTAssertEqual(silences, [true, true], "positive control: a password field")

        let unknown = UnknownSecurityHostProxy()
        unknown.id = try XCTUnwrap(secret.id)
        older.hostProxyForTesting = unknown
        older.textDidChange(nil)
        XCTAssertEqual(silences, [true, true], "a field of an unknown kind lifted the silence")
        newer.textDidChange(nil)
        newerModel.refreshStatus()
        XCTAssertEqual(silences, [true, true], "the other keyboard lifted the silence of a field of an unknown kind")

        let nextUnknown = UnknownSecurityHostProxy()
        nextUnknown.id = try XCTUnwrap(field.id)
        newer.hostProxyForTesting = nextUnknown
        newerModel.insertDirect("。")
        XCTAssertEqual(silences, [true, true], "a key in a field of an unknown kind lifted the silence")
        newer.touchesBegan([], with: nil)
        newer.viewWillAppear(false)
        XCTAssertEqual(silences, [true, true], "an appearance in a field of an unknown kind lifted the silence")
        newer.hostProxyForTesting = field
        newer.textDidChange(nil)
        XCTAssertEqual(silences, [true, true], "a field of an unknown kind ended the password field of the other keyboard")

        secret.isSecureTextEntry = false
        older.hostProxyForTesting = secret
        older.textDidChange(nil)
        XCTAssertEqual(silences, [false, false], "silent without a password field")
        appear(newer, false)
        appear(older, false)
    }

    private var lossReason: IOSFrozenAnomalyReason? {
        IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.frozenKeyboardLoss?.reason
    }

    private func assertTypes(_ vc: KeyboardViewController, line: UInt = #line) throws {
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "blank", line: line)
        vc.view.layoutIfNeeded()
        let capture = try XCTUnwrap(findCaptureView(in: vc.view), "no touch layer", line: line)
        XCTAssertGreaterThan(capture.bounds.width, 0, line: line)
        XCTAssertGreaterThan(capture.bounds.height, 0, line: line)
        let model = try XCTUnwrap(vc.modelForLeakTest, line: line)
        model.press(.char("j"))
        XCTAssertTrue(model.isComposing, "typing does not work", line: line)
    }

    /// Half-attached state where `model != nil` yet the SwiftUI
    /// hosting view was detached from `vc.view`. Previously `attachKeyboardIfNeeded()` exited
    /// early on `guard model == nil else { return }` and could never repair the blank container.
    func testMF22_orphanedHostingViewWithLiveModelRecovers() throws {
        let field = FakeHostField()
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }

        let originalModel = try XCTUnwrap(vc.modelForLeakTest)
        let hostView = try XCTUnwrap(vc.children.first?.view)
        hostView.removeFromSuperview()
        XCTAssertFalse(vc.isKeyboardAttachedForTesting)
        XCTAssertNotNil(vc.modelForLeakTest, "positive control: model is still alive while hosting view is gone")

        // The next layout pass puts the keyboard UI back; no appearance callback is needed.
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        pump(0.05)

        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "orphaned hostingView with live model was not repaired")
        XCTAssertTrue(vc.modelForLeakTest === originalModel, "repairing orphaned hostingView should keep the live model")
        XCTAssertNotNil(findCaptureView(in: vc.view), "touch capture layer missing after remounting hostingView")
    }

    /// In `transparent-d` mode, detaching the keyboard left `vc.view`
    /// with `.clear` background and zero non-transparent subviews, allowing iOS 27.3's remote
    /// keyboard compositor to skip `hitTest` so even tapping the blank keyboard could not recover.
    func testMF22_transparentDetachedContainerHasInvisibleHitFallbackAndDisablesItWhenAttached() throws {
        let field = FakeHostField()
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }

        XCTAssertEqual(vc.view.backgroundColor, .clear)
        let attachedFallbacks = vc.view.subviews.filter {
            $0.isUserInteractionEnabled && ($0.backgroundColor?.cgColor.alpha ?? 0) > 0 && $0 !== vc.children.first?.view
        }
        XCTAssertTrue(attachedFallbacks.isEmpty, "attached keyboard must not leave an active detached hit fallback")

        appear(vc, false)
        pump(0.05)
        XCTAssertFalse(vc.isKeyboardAttachedForTesting)

        let center = vc.view.convert(CGPoint(x: vc.view.bounds.midX, y: vc.view.bounds.midY), to: window)
        let hit = window.hitTest(center, with: nil)
        XCTAssertNotNil(hit)
        let fallback = try XCTUnwrap(
            vc.view.subviews.first { ($0.backgroundColor?.cgColor.alpha ?? 0) > 0 },
            "detached transparent-d container has no 1/255 hit fallback subview"
        )
        XCTAssertEqual(fallback.backgroundColor?.cgColor.alpha ?? 0, 1.0 / 255.0, accuracy: 0.0001)
        XCTAssertTrue(fallback.isUserInteractionEnabled)
        XCTAssertFalse(fallback.isAccessibilityElement)
        XCTAssertTrue(fallback.accessibilityElementsHidden)
        XCTAssertTrue(hit === fallback)

        // Touch recovery restores the keyboard and turns off the fallback fill.
        try tapBlankKeyboard(vc, in: window)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting)
        XCTAssertEqual(fallback.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.0001)
        XCTAssertFalse(fallback.isUserInteractionEnabled)
    }

    /// UIKit itself carries a touch from the view under the finger up to the controller. (It drops an empty set of
    /// touches, so this test sends one.)
    func testMF22_touchOnABlankContainerReachesTheController() throws {
        let (window, vc) = makeShownController(field: FakeHostField())
        defer { releaseWindow(window) }
        appear(vc, false)
        pump(0.05)
        try viewUnderTap(vc, in: window).touchesBegan([UITouch()], with: nil)
        vc.view.layoutIfNeeded()
        pump(0.05)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "the touch did not reach the controller")
    }

    /// Two keyboards are attached and the older one is freed without `viewDidDisappear` (device sequence of 2026-12-22
    /// 15:13:41). The newer one keeps its touch layer, typing, host writes and active mount. When it closes, a
    /// `.disappear` row is recorded in Developer Mode (Build 30 never had one).
    func testMF22_overlappingDualVCDeinitWithoutDisappearPreservesActiveControllerAndDisappearRow() throws {
        pump(0.3)  // UIKit tells the keyboard of the test before this one late that it closed
        settings.developerModeEnabled = true
        var rows: [IOSMemoryEvent] = []
        IOSMemoryFlightRecorder.shared.eligibleRowObserverForTesting = { rows.append($0) }
        defer { IOSMemoryFlightRecorder.shared.eligibleRowObserverForTesting = nil }

        let windowA = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(windowA) }
        let fieldB = FakeHostField()
        weak var weakVCA: KeyboardViewController?
        var pairB: (window: UIWindow, vc: KeyboardViewController)?
        try autoreleasepool {
            let (_, vcA) = try showAsPlainView(in: windowA, field: FakeHostField())
            weakVCA = vcA
            let modelA = try XCTUnwrap(vcA.modelForLeakTest)
            modelA.press(.char("j"))
            XCTAssertTrue(modelA.isComposing)
            pairB = makeShownController(field: fieldB)
            XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 2)
        }
        let (windowB, vcB) = try XCTUnwrap(pairB)
        defer { releaseWindow(windowB) }
        pump(0.1)
        XCTAssertNil(weakVCA, "A must deinit without viewDidDisappear")
        XCTAssertFalse(rows.contains(.disappear), "positive control: A got no viewDidDisappear")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 1)

        // B must remain attached, hit-testable, writable to host, and active in diagnostics.
        XCTAssertTrue(vcB.isKeyboardAttachedForTesting)
        let modelB = try XCTUnwrap(vcB.modelForLeakTest)
        let captureB = try XCTUnwrap(findCaptureView(in: vcB.view))
        XCTAssertGreaterThan(captureB.bounds.width, 0)
        XCTAssertGreaterThan(captureB.bounds.height, 0)
        let centerB = captureB.convert(CGPoint(x: captureB.bounds.midX, y: captureB.bounds.midY), to: windowB)
        XCTAssertTrue(windowB.hitTest(centerB, with: nil) === captureB)
        let validityB = vcB.inputValidity(for: modelB)
        XCTAssertTrue(validityB.isActiveMount)
        XCTAssertTrue(validityB.controllerAlive)
        XCTAssertTrue(validityB.inPool)

        modelB.insertDirect("測")
        XCTAssertEqual(fieldB.writes.last, "測")

        appear(vcB, false)
        pump(0.05)
        XCTAssertEqual(rows.filter { $0 == .disappear }.count, 1, "normal viewDidDisappear must record .disappear row when eligible")
    }

    /// Verifies that an older controller's `viewDidDisappear` calling `KeyboardModel.disappeared()`
    /// does NOT cancel a newer co-resident controller's in-flight shared `IOSKey2TextEngine` decode.
    func testMF22_olderControllerDisappearDoesNotCancelNewerControllerSharedDecode() throws {
        let fieldA = FakeHostField()
        let fieldB = FakeHostField()
        let (windowA, vcA) = makeShownController(field: fieldA)
        let (windowB, vcB) = makeShownController(field: fieldB)
        defer {
            releaseWindow(windowA)
            releaseWindow(windowB)
        }

        let engine = KeyboardModel.key2TextEngine
        // Queue a decode from B's generation on the shared engine, then immediately disappear A
        // before the worker queue finishes. Without owner-scoped cancellation, A's disappeared()
        // bumps the shared generation and silently drops B's completion.
        let modelB = try XCTUnwrap(vcB.modelForLeakTest)
        let completionFired = expectation(description: "B's shared engine decode completion must not be cancelled by A")
        // Block the worker briefly via convertAsync queued right after prewarm/work, then disappear A synchronously.
        engine.convertAsync(keys: "ji3", beamSize: 1) { _ in
            completionFired.fulfill()
        }
        // Trigger A's normal disappear immediately on main thread (before worker completes B's decode).
        appear(vcA, false)
        _ = modelB // keep B alive
        wait(for: [completionFired], timeout: 3.0)
    }

    /// The same for an older keyboard with an English draft: its close writes the draft, and a field that changed ends it.
    /// Neither drops the decode of the newer keyboard.
    func testMF22_olderKeyboardWithAnEnglishDraftKeepsTheDecodeOfTheNewerOne() throws {
        _ = try requireBundledKey2TextV4()
        let saved = (settings.key2textEnabled, settings.enKey2TextEnabled)
        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
        defer { (settings.key2textEnabled, settings.enKey2TextEnabled) = saved }
        let engine = KeyboardModel.key2TextEngine
        for closes in [true, false] {
            let what = closes ? "it closes" : "its field changed"
            KeyboardViewController.resetAttachedControllersForTesting()
            engine.clearMemoryWarningHoldForNextComposition()
            let field = FakeHostField("前文")
            let (oldWindow, old) = makeShownController(field: field)
            defer { releaseWindow(oldWindow) }
            let model = try XCTUnwrap(old.modelForLeakTest)
            model.switchPage(.english)
            for key in "hello" { model.typeEnglishCharacter(String(key)) }
            let (newWindow, _) = makeShownController(field: FakeHostField())
            defer { releaseWindow(newWindow) }
            XCTAssertTrue(model.isEnglishComposing, "positive control, \(what)")
            XCTAssertFalse(KeyboardViewController.mayCancelSharedDecode(old), "positive control, \(what)")

            // The answer is delivered on the main queue, so it cannot come before the older keyboard is done.
            let answered = XCTestExpectation(description: what)
            engine.convertAsync(keys: "ji3", beamSize: 1) { _ in answered.fulfill() }
            if closes {
                appear(old, false)
                XCTAssertEqual(field.marked, "", "positive control, \(what)")
                XCTAssertGreaterThan(field.text.count, "前文".count, "positive control: the draft was written")
            } else {
                old.hostProxyForTesting = FakeHostField("別欄")
                model.refreshStatus()
                XCTAssertFalse(model.isDraftOpen, "positive control, \(what)")
            }
            XCTAssertEqual(XCTWaiter().wait(for: [answered], timeout: 20), .completed, "the decode of the newer keyboard is lost, \(what)")
        }
    }

    /// iOS tells the older keyboard about its field, late: when it has just left its window and still has its keys, or under a
    /// hidden view. It does not become the newest one, so neither the draft it loses nor its way off screen drops the decode
    /// of the newer keyboard.
    func testMF22_lateNoticeOfAnOlderKeyboardCancelsNoNewerDecode() throws {
        let engine = KeyboardModel.key2TextEngine
        for isHidden in [false, true] {
            let what = isHidden ? "under a hidden view" : "out of its window"
            KeyboardViewController.resetAttachedControllersForTesting()
            engine.clearMemoryWarningHoldForNextComposition()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
            defer { releaseWindow(window) }
            let (container, old) = showInQuietContainer(window, field: FakeHostField("前文"))
            let model = try XCTUnwrap(old.modelForLeakTest)
            for key in "ji3" { model.press(.char(key)) }
            let (newWindow, _) = makeShownController(field: FakeHostField())
            defer { releaseWindow(newWindow) }
            if isHidden { container.view.isHidden = true } else { old.view.removeFromSuperview() }
            XCTAssertTrue(old.isKeyboardAttachedForTesting && model.isDraftOpen, "positive control, \(what)")

            // The answer is delivered on the main queue, so it cannot come before the notices.
            let answered = XCTestExpectation(description: what)
            engine.convertAsync(keys: "ji3", beamSize: 1) { _ in answered.fulfill() }
            old.textDidChange(nil)
            XCTAssertFalse(KeyboardViewController.mayCancelSharedDecode(old), "a late notice made the older keyboard the newest, \(what)")
            old.hostProxyForTesting = FakeHostField("別欄")
            old.textDidChange(nil)
            XCTAssertFalse(model.isDraftOpen, "positive control: the draft went with its field, \(what)")
            XCTAssertEqual(XCTWaiter().wait(for: [answered], timeout: 20), .completed, "the decode of the newer keyboard is lost, \(what)")
        }
    }

    /// The container moves out of its window and back while the keyboard is attached (no callback at all): the same
    /// model, touch layer and typing stay.
    func testMF22_attachedKeyboardSurvivesAWindowRoundTrip() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        let (container, vc) = showInQuietContainer(window, field: FakeHostField())
        let host = try XCTUnwrap(container.view)
        defer { releaseWindow(window) }
        let model = try XCTUnwrap(vc.modelForLeakTest)

        vc.view.removeFromSuperview()
        pump(0.05)
        XCTAssertNil(vc.view.window)
        XCTAssertTrue(vc.modelForLeakTest === model, "positive control: UIKit sent no viewDidDisappear")
        host.addSubview(vc.view)
        host.layoutIfNeeded()
        pump(0.05)

        XCTAssertTrue(vc.isKeyboardAttachedForTesting)
        XCTAssertTrue(vc.modelForLeakTest === model, "a window round trip replaced the live model")
        let capture = try XCTUnwrap(findCaptureView(in: vc.view))
        XCTAssertGreaterThan(capture.bounds.width, 0)
        model.press(.char("j"))
        XCTAssertTrue(model.isComposing)
    }

    /// If nothing held it (`held`), device sequence of 2026-12-22 15:13:41: the controller is freed while UIKit
    /// keeps its container on screen. The container is blank, no code of this process can bring the keys back, and the
    /// report must say so (`visible=true`), so the next report tells this case from a keyboard that was closed.
    func testMF22_controllerFreedWhileItsContainerStaysOnScreenIsReported() throws {
        settings.developerModeEnabled = true
        let earlier = timelineLines()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        weak var weakVC: KeyboardViewController?
        var container: UIView?, id = 0
        try autoreleasepool {
            let (_, vc) = try showAsPlainView(in: window, field: FakeHostField())
            XCTAssertNotNil(findCaptureView(in: vc.view))
            (container, id) = (vc.view, vc.inputVCIDForTesting)
            weakVC = vc
            KeyboardViewController.letGoForTesting()
        }
        pump(0.1)
        XCTAssertNil(weakVC)
        let view = try XCTUnwrap(container)
        XCTAssertNotNil(view.window, "positive control: the container is still on screen")
        XCTAssertNil(findCaptureView(in: view), "positive control: the container is blank")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)

        // The next keyboard is not affected.
        let (nextWindow, next) = makeShownController(field: FakeHostField())
        defer { releaseWindow(nextWindow) }
        XCTAssertTrue(next.isKeyboardAttachedForTesting)
        let line = try XCTUnwrap(timelineLines(after: earlier).first { $0.contains(" vcID=\(id) ") && $0.contains("kind=unexpectedNoDisappear") })
        XCTAssertTrue(line.contains("visible=true"), line)
        XCTAssertEqual(lossReason, .freedOnScreen)
    }

    /// The same sequence: the model still learns that it closes (its pending decode ends), and nothing goes to the field.
    func testMF22_controllerFreedWithoutDisappearStillClosesItsModel() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400))
        defer { releaseWindow(window) }
        let field = FakeHostField()
        weak var weakVC: KeyboardViewController?
        var writes = 0
        let decode = expectation(description: "the decode of the freed keyboard")
        decode.isInverted = true
        try autoreleasepool {
            let (_, vc) = try showAsPlainView(in: window, field: field)
            try XCTUnwrap(vc.modelForLeakTest).press(.char("j"))
            writes = field.writes.count
            KeyboardModel.key2TextEngine.convertAsync(keys: "ji3", beamSize: 1) { _ in decode.fulfill() }
            weakVC = vc
            KeyboardViewController.letGoForTesting()
        }
        XCTAssertNil(weakVC, "positive control: freed before the decode came back")
        wait(for: [decode], timeout: 2)
        XCTAssertEqual(field.writes.count, writes)
    }

    /// UIKit keeps the `UIInputView` of a freed controller. It must not keep a view of ours: each keyboard open would add one.
    func testMF22_containerOfAFreedControllerKeepsNoViewOfOurs() throws {
        let plain = UIInputViewController()
        plain.loadViewIfNeeded()
        let uikitOnly = try XCTUnwrap(plain.view).subviews.map { NSStringFromClass(type(of: $0)) }
        for isFreedOnMain in [true, false] {
            final class Box: @unchecked Sendable { var vc: KeyboardViewController? }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 414, height: 400)), box = Box()
            defer { releaseWindow(window) }
            weak var weakVC: KeyboardViewController?
            weak var backstop: UIView?
            var container: UIView?
            try autoreleasepool {
                let (_, vc) = try showAsPlainView(in: window, field: FakeHostField())
                (container, weakVC, box.vc) = (vc.view, vc, vc)
                backstop = vc.view.subviews.first { $0 is KeyboardBackstopView }
                KeyboardViewController.letGoForTesting()
            }
            XCTAssertNotNil(backstop, "positive control")
            autoreleasepool { pump(0.1) }
            if isFreedOnMain {
                autoreleasepool { box.vc = nil }
            } else {
                let done = DispatchSemaphore(value: 0)
                Thread { box.vc = nil; done.signal() }.start()
                done.wait()
            }
            autoreleasepool { pump(0.1) }
            XCTAssertNil(weakVC, "freed on main: \(isFreedOnMain)")
            XCTAssertNil(backstop, "freed on main: \(isFreedOnMain)")
            let left = try XCTUnwrap(container).subviews.map { NSStringFromClass(type(of: $0)) }
            XCTAssertEqual(left, uikitOnly, "freed on main: \(isFreedOnMain)")
        }
    }

    /// iOS keeps older hidden controllers. Text activity, layout and the host foreground reach them too; none of them
    /// builds a keyboard (MF11).
    func testMF22_olderHiddenControllerStaysWithoutModel() throws {
        let (windowA, vcA) = makeShownController(field: FakeHostField())
        appear(vcA, false)
        let (windowB, vcB) = makeShownController(field: FakeHostField())
        appear(vcB, false)
        defer {
            releaseWindow(windowA)
            releaseWindow(windowB)
        }
        vcA.textDidChange(nil)
        vcA.view.setNeedsLayout()
        vcA.view.layoutIfNeeded()
        pump(0.05)
        XCTAssertNil(vcA.modelForLeakTest, "an older hidden keyboard rebuilt itself on layout")

        NotificationCenter.default.post(name: .NSExtensionHostWillEnterForeground, object: nil)
        pump(0.05)
        XCTAssertNil(vcA.modelForLeakTest, "an older hidden keyboard rebuilt itself on host foreground")
        XCTAssertNil(vcB.modelForLeakTest, "the closed keyboard in front rebuilt itself on host foreground")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)

        try tapBlankKeyboard(vcB, in: windowB)
        XCTAssertTrue(vcB.isKeyboardAttachedForTesting, "positive control: a tap opens the keyboard in front")
        XCTAssertNil(vcA.modelForLeakTest)
    }

    /// One rebuild leaves one timeline row with IDs and an enum code; the check itself never asks the host.
    func testMF22_rebuildLeavesOneAnonymousRowAndReadsNothingFromTheHost() throws {
        settings.developerModeEnabled = true
        let earlier = timelineLines()
        let field = CountingHostField()
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }

        field.reads = 0
        vc.viewWillLayoutSubviews()
        XCTAssertEqual(field.reads, 0, "the blank check of an attached keyboard read the host field")

        appear(vc, false)
        try tapBlankKeyboard(vc, in: window)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting)
        let rows = timelineLines(after: earlier).filter { $0.contains(" vcID=\(vc.inputVCIDForTesting) ") && $0.contains("kind=rebuilt") }
        XCTAssertEqual(rows.count, 1, "\(rows)")
        XCTAssertTrue(rows.first?.contains("kind=rebuiltAfterDisappear") == true, "\(rows)")
    }

    /// Spec 058 SB27: a password field gets its keyboard back too, without one diagnostic row and without lifting the silence.
    func testMF22_rebuildInASecureFieldStaysSilent() throws {
        settings.developerModeEnabled = true
        let earlier = timelineLines()
        let field = FakeHostField()
        field.isSecureTextEntry = true
        var rows: [IOSMemoryEvent] = []
        IOSMemoryFlightRecorder.shared.eligibleRowObserverForTesting = { rows.append($0) }
        defer { IOSMemoryFlightRecorder.shared.eligibleRowObserverForTesting = nil }
        let (window, vc) = makeShownController(field: field)
        defer { releaseWindow(window) }
        appear(vc, false)
        try tapBlankKeyboard(vc, in: window)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting)
        XCTAssertTrue(IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting)
        XCTAssertEqual(timelineLines(after: earlier), [])
        XCTAssertEqual(rows, [])
    }

    /// A container that forwards no appearance callback, so the keyboard's view moves in and out of the window without
    /// `viewWillAppear` or `viewDidDisappear`. UIKit sends both for a child of an ordinary container.
    private func showInQuietContainer(_ window: UIWindow, field: FakeHostField) -> (container: UIViewController, vc: KeyboardViewController) {
        let container = QuietContainer()
        window.rootViewController = container
        window.isHidden = false
        container.loadViewIfNeeded()
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        container.addChild(vc)
        vc.view.frame = CGRect(x: 0, y: 130, width: 414, height: GboardKeyboardMetrics.totalHeight)
        container.view.addSubview(vc.view)
        vc.didMove(toParent: container)
        appear(vc, true)
        vc.view.layoutIfNeeded()
        pump(0.05)
        return (container, vc)
    }

    /// The container as a plain subview without a parent controller: nothing but the test holds the controller. UIKit would
    /// send `viewDidDisappear` when it leaves the window; on the owner's phone (2026-12-22) that call never came, so from here
    /// on this controller gets no appearance call.
    private func showAsPlainView(in window: UIWindow, field: FakeHostField) throws -> (host: UIView, vc: KeyboardViewController) {
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        let host = try XCTUnwrap(root.view)
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        vc.view.frame = CGRect(x: 0, y: 130, width: 414, height: GboardKeyboardMetrics.totalHeight)
        appear(vc, true)
        host.addSubview(vc.view)
        host.layoutIfNeeded()
        pump(0.05)
        AppearanceCalls.drop(for: vc)
        return (host, vc)
    }

    /// The rows that came after `earlier`: each row there takes away one equal row, because two events of the same second can leave
    /// the same line. `clear()` does nothing in an unsigned simulator build (no App Group folder), so
    /// a test compares with the rows that were there when it started. The recorder forgets its rows when Developer Mode goes off
    /// and reads them from its file again later: a test that counts rows takes those of its own `vcID`.
    private func timelineLines(after earlier: [String] = []) -> [String] {
        IOSMemoryFlightRecorder.shared.flushInputPipeline()
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()
        var old = Dictionary(earlier.map { ($0, 1) }, uniquingKeysWith: +)
        return (IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline ?? []).map(\.reportLine).filter { line in
            guard let count = old[line], count > 0 else { return true }
            old[line] = count - 1
            return false
        }
    }
}

private final class QuietContainer: UIViewController {
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
}

private final class CountingHostField: FakeHostField {
    var reads = 0
    override var isSecureTextEntry: Bool {
        get { reads += 1; return super.isSecureTextEntry }
        set { super.isSecureTextEntry = newValue }
    }
    /// The keyboard asks this right before it reads the field's identifier (Spec 065).
    override func responds(to selector: Selector!) -> Bool {
        if selector == Self.identifierSelector { reads += 1 }
        return super.responds(to: selector)
    }
    override var documentContextBeforeInput: String? { reads += 1; return super.documentContextBeforeInput }
}
