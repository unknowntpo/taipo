import TaipoIOSShared
import UIKit
import XCTest

/// Spec 053 MF10/MF11: a full `KeyboardViewController` lifecycle (view load, hosting controller,
/// appear, disappear, removal) must free both the controller and its `KeyboardModel`; a hidden
/// controller that iOS keeps alive must hold no `KeyboardModel` (MF11); at most one controller
/// holds a `KeyboardModel` at any time, even without `viewDidDisappear` (MF12); MF14 widens the
/// pool to two keyboards and heals an evicted keyboard that is shown again.
/// Device evidence (Build 202612121424): liveVC returned to 1 but liveModels reached 19/19.
@MainActor
final class IOSKeyboardLifecycleLeakTests: XCTestCase {
    /// Spec 053 MF14: the attached-keyboard pool is process-wide; each test starts empty.
    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func pump(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// One keyboard open/close; returns weak references to the controller and its model.
    private func runOneLifecycle() -> (vc: () -> KeyboardViewController?, model: () -> KeyboardModel?) {
        weak var weakVC: KeyboardViewController?
        weak var weakModel: KeyboardModel?
        autoreleasepool {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
            let vc = KeyboardViewController()
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            // Spec 053 MF12: the keyboard UI is built on appear, not in `viewDidLoad`.
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
            pump(0.1)
            weakVC = vc
            weakModel = vc.modelForLeakTest
            XCTAssertNotNil(weakModel, "MF10: an appeared controller has no model")
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }
        pump()
        return ({ weakVC }, { weakModel })
    }

    /// The counters are of the whole process. UIKit frees the last keyboard of the test class before a moment after that class
    /// has ended: counted at once, it is a -1 here. Returns when no count has changed for 1 s. A keyboard that stays is in both counts.
    private func countersAtRest() -> (liveVC: Int, liveModels: Int) {
        func now() -> (liveVC: Int, liveModels: Int) {
            let counters = IOSMemoryFlightRecorder.shared.counters
            return (counters.liveVC, counters.liveModels)
        }
        let first = now()
        var last = first, quiet = 0
        for _ in 0 ..< 100 where quiet < 10 {
            pump(0.1)
            let next = now()
            quiet = next == last ? quiet + 1 : 0
            last = next
        }
        print("[MF10] keyboards of earlier tests: liveVC \(first.liveVC) -> \(last.liveVC) liveModels \(first.liveModels) -> \(last.liveModels)")
        XCTAssertEqual(quiet, 10, "keyboards of earlier tests still come and go")
        return last
    }

    func testMF10_keyboardViewControllerAndModelDeallocate() {
        let before = countersAtRest()
        let refs = runOneLifecycle()
        XCTAssertNil(refs.vc(), "MF10: KeyboardViewController leaked")
        XCTAssertNil(refs.model(), "MF10: KeyboardModel leaked after its controller")
        let after = IOSMemoryFlightRecorder.shared.counters
        XCTAssertEqual(after.liveVC - before.liveVC, 0)
        XCTAssertEqual(after.liveModels - before.liveModels, 0)
    }

    func testMF10_twentyLifecyclesLeaveNoControllersModelsOrMemoryBehind() throws {
        _ = runOneLifecycle() // warm caches (lexicon, touch resolver, SwiftUI)
        let before = IOSMemoryFlightRecorder.shared.counters
        let physBefore = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        for _ in 0..<20 { _ = runOneLifecycle() }
        let after = IOSMemoryFlightRecorder.shared.counters
        let physAfter = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        print("[MF10] liveVC \(after.liveVC - before.liveVC) liveModels \(after.liveModels - before.liveModels) totalVCInits +\(after.totalVCInits - before.totalVCInits) phys \(String(format: "%.1f -> %.1f MB", physBefore, physAfter))")
        XCTAssertEqual(after.totalVCInits - before.totalVCInits, 20)
        XCTAssertEqual(after.liveVC - before.liveVC, 0)
        XCTAssertEqual(after.liveModels - before.liveModels, 0)
        XCTAssertLessThan(physAfter - physBefore, 10, "phys_footprint grew \(physAfter - physBefore) MB over 20 lifecycles")
    }

    // MARK: - MF11: iOS caches hidden controllers without deinit

    private func appear(_ vc: KeyboardViewController, _ isAppearing: Bool) {
        vc.beginAppearanceTransition(isAppearing, animated: false)
        vc.endAppearanceTransition()
    }

    /// Spec 053 MF11: device evidence (Build 202612121525) showed `liveVC 10 / liveModels 10`:
    /// iOS keeps up to 10 hidden `KeyboardViewController`s alive without `deinit`. A hidden
    /// controller must hold no `KeyboardModel` or SwiftUI keyboard tree; it rebuilds them on appear.
    func testMF11_tenCachedHiddenControllersHoldNoModelsAndReappearCleanly() throws {
        _ = runOneLifecycle() // warm caches (lexicon, touch resolver, SwiftUI)
        let before = IOSMemoryFlightRecorder.shared.counters
        let physBefore = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        var cached: [(window: UIWindow, vc: KeyboardViewController)] = []
        for _ in 0..<10 {
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
                let vc = KeyboardViewController()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                appear(vc, true)
                vc.view.layoutIfNeeded()
                pump(0.05)
                appear(vc, false)
                cached.append((window, vc))
            }
        }
        pump()
        let hidden = IOSMemoryFlightRecorder.shared.counters
        let physHidden = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        print("[MF11] hidden: liveVC \(hidden.liveVC - before.liveVC) liveModels \(hidden.liveModels - before.liveModels) phys \(String(format: "%.1f -> %.1f MB", physBefore, physHidden))")
        XCTAssertEqual(hidden.liveVC - before.liveVC, 10, "MF11: the test keeps 10 controllers, as iOS does")
        XCTAssertEqual(hidden.liveModels - before.liveModels, 0, "MF11: hidden controllers still hold KeyboardModels")
        XCTAssertTrue(cached.allSatisfy { $0.vc.modelForLeakTest == nil })
        XCTAssertLessThan(physHidden - physBefore, 10, "phys_footprint grew \(physHidden - physBefore) MB for 10 hidden controllers")
        // #10 appears again: one fresh model, and typing works. Scoped so no local strong
        // reference outlives the check.
        try autoreleasepool {
            let last = try XCTUnwrap(cached.last).vc
            // The 270 pt height (Spec 057: 40 pt top rail + 230 pt key area) stays on the view while hidden, so the
            // keyboard frame does not collapse.
            XCTAssertTrue(last.view.constraints.contains {
                $0.firstAttribute == .height && $0.constant == GboardKeyboardMetrics.totalHeight && $0.isActive
            })
            let start = CFAbsoluteTimeGetCurrent()
            appear(last, true)
            last.view.layoutIfNeeded()
            let attachMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            pump(0.05)
            let shown = IOSMemoryFlightRecorder.shared.counters
            print("[MF11] reappear: liveVC \(shown.liveVC - before.liveVC) liveModels \(shown.liveModels - before.liveModels) attach \(String(format: "%.1f ms", attachMs))")
            XCTAssertEqual(shown.liveModels - before.liveModels, 1)
            let model = try XCTUnwrap(last.modelForLeakTest, "MF11: re-appeared controller has no model")
            model.press(.char("j"))
            XCTAssertTrue(model.isComposing, "MF11: typing does not work after re-attach")
            appear(last, false)
        }
        pump(0.05)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 0)

        autoreleasepool {
            for entry in cached {
                entry.window.rootViewController = nil
                entry.window.isHidden = true
            }
            cached.removeAll()
        }
        pump()
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
    }

    // MARK: - MF12/MF14: a bounded pool of live KeyboardModels, even when iOS skips viewDidDisappear

    private func newShownController(writes: HostWriteLog? = nil) -> (window: UIWindow, vc: KeyboardViewController) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
        let vc = KeyboardViewController()
        if let writes { vc.hostWriteObserverForTesting = { writes.names.append($0) } }
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        appear(vc, true)
        vc.view.layoutIfNeeded()
        return (window, vc)
    }

    private func release(_ entries: inout [(window: UIWindow, vc: KeyboardViewController)]) {
        autoreleasepool {
            for entry in entries {
                entry.window.rootViewController = nil
                entry.window.isHidden = true
            }
            entries.removeAll()
        }
        pump()
    }

    /// Spec 053 MF12: iOS pre-warms controllers (`viewDidLoad`) that may never appear; they
    /// must not build a `KeyboardModel`.
    func testMF12_prewarmedViewDidLoadWithoutAppearAllocatesZeroModels() {
        let before = IOSMemoryFlightRecorder.shared.counters
        var prewarmed: [KeyboardViewController] = []
        autoreleasepool {
            for _ in 0..<10 {
                let vc = KeyboardViewController()
                vc.loadViewIfNeeded()
                prewarmed.append(vc)
            }
        }
        pump(0.1)
        let loaded = IOSMemoryFlightRecorder.shared.counters
        print("[MF12] prewarmed: liveVC \(loaded.liveVC - before.liveVC) liveModels \(loaded.liveModels - before.liveModels)")
        XCTAssertEqual(loaded.liveVC - before.liveVC, 10)
        XCTAssertEqual(loaded.liveModels - before.liveModels, 0, "MF12: a pre-warmed controller built a KeyboardModel")
        XCTAssertTrue(prewarmed.allSatisfy { $0.modelForLeakTest == nil })
        autoreleasepool { prewarmed.removeAll() }
        pump()
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
    }

    /// Posts in its own autorelease pool, as the run loop does, so a freed model is not kept
    /// alive by the test's outer pool.
    private func post(_ name: Notification.Name, object: AnyObject? = nil) {
        autoreleasepool { NotificationCenter.default.post(name: name, object: object) }
    }

    /// Types one Zhuyin key so the model holds marked text, then forgets the writes it made.
    private func compose(_ vc: KeyboardViewController, _ writes: HostWriteLog) throws {
        try autoreleasepool {
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.press(.char("j"))
            XCTAssertTrue(model.isComposing)
        }
        XCTAssertFalse(writes.names.isEmpty, "the write log does not see host writes")
        writes.names.removeAll()
    }

    /// Spec 053 MF13/MF14: when a new controller evicts a stale one, the stale host app may be
    /// suspended. Writing to its `UITextDocumentProxy` can stall the keyboard's main thread, so
    /// the eviction makes zero host writes.
    func testMF13_evictingStaleControllerMakesZeroHostWrites() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        let writesA = HostWriteLog()
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool { kept.append(newShownController(writes: writesA)) }
        pump(0.05)
        try compose(kept[0].vc, writesA)

        autoreleasepool {
            kept.append(newShownController())
            kept.append(newShownController())
        }
        pump(0.05)
        print("[MF13] eviction: liveModels \(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels) stale host writes \(writesA.names)")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 2)
        XCTAssertNil(kept[0].vc.modelForLeakTest)
        XCTAssertEqual(writesA.names, [], "MF13: evicting the stale controller wrote to its host")
        XCTAssertTrue(kept[1].vc.isKeyboardAttachedForTesting)
        XCTAssertTrue(kept[2].vc.isKeyboardAttachedForTesting)

        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 0)
    }

    /// Spec 053 MF13: a shown controller that lost its keyboard before `viewDidAppear`
    /// rebuilds it there, so a visible keyboard never stays blank.
    func testMF13_viewDidAppearRebuildsALostKeyboard() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool {
            kept.append(newShownController())
            kept.append(newShownController())
            kept.append(newShownController())
        }
        pump(0.05)
        var vc: KeyboardViewController { kept[0].vc }
        XCTAssertFalse(vc.isKeyboardAttachedForTesting)

        autoreleasepool { vc.viewDidAppear(false) }
        pump(0.05)
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "MF13: viewDidAppear left the keyboard blank")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 2)
        // A second viewDidAppear keeps the same model.
        autoreleasepool {
            let model = vc.modelForLeakTest
            vc.viewDidAppear(false)
            XCTAssertTrue(vc.modelForLeakTest === model)
        }

        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 0)
    }

    // MARK: - MF14: two-slot pool, no background teardown, self-heal of an evicted keyboard

    private func attachedCount(_ kept: [(window: UIWindow, vc: KeyboardViewController)]) -> Int {
        kept.filter { $0.vc.isKeyboardAttachedForTesting }.count
    }

    /// Spec 053 MF14: device evidence (Build 202612131451, 00:58:59 → 00:59:01): app A's
    /// controller appeared, app B's controller appeared with no `disappear` on A, and the
    /// one-slot pool evicted A. Back in app A, iOS skipped `viewWillAppear` and A stayed blank.
    /// Two apps switching back and forth keep both keyboards, with zero rebuilds and writes.
    func testMF14_twoAppSwitchNeverEvictsEitherKeyboard() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        let writesA = HostWriteLog()
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool { kept.append(newShownController(writes: writesA)) }
        pump(0.05)
        try compose(kept[0].vc, writesA)
        // A's own pending Key2Text work may still update its marked text; let it settle (the
        // default pause decode is Beam=2, ~315 ms on the simulator): no write for 0.3 s, at most 3 s.
        pump(0.5)
        var quiet = 0
        for _ in 0 ..< 30 where quiet < 3 {
            let count = writesA.names.count
            pump(0.1)
            quiet = writesA.names.count == count ? quiet + 1 : 0
        }
        writesA.names.removeAll()
        autoreleasepool { kept.append(newShownController()) }
        pump(0.05)
        var vcA: KeyboardViewController { kept[0].vc }
        var vcB: KeyboardViewController { kept[1].vc }
        func liveModels() -> Int { IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels }
        let modelA = ObjectIdentifier(try XCTUnwrap(vcA.modelForLeakTest))
        let modelB = ObjectIdentifier(try XCTUnwrap(vcB.modelForLeakTest))
        pump(0.5)
        print("[MF14] two apps: liveModels \(liveModels()) attached A \(vcA.isKeyboardAttachedForTesting) B \(vcB.isKeyboardAttachedForTesting) writesA \(writesA.names)")
        XCTAssertTrue(vcA.isKeyboardAttachedForTesting, "MF14: app B's keyboard evicted app A's keyboard")
        XCTAssertTrue(vcB.isKeyboardAttachedForTesting)
        XCTAssertFalse(vcA.detachedWhileShownForTesting)
        XCTAssertEqual(liveModels(), 2)
        XCTAssertEqual(writesA.names, [], "MF14: app B's keyboard wrote to app A's host")

        // Back in app A: host activity and layout keep the same models (zero rebuilds).
        autoreleasepool {
            vcA.textWillChange(nil)
            vcA.textDidChange(nil)
            vcA.view.setNeedsLayout()
            vcA.view.layoutIfNeeded()
        }
        pump(0.1)
        XCTAssertEqual(vcA.modelForLeakTest.map(ObjectIdentifier.init), modelA, "MF14: app A's keyboard was rebuilt")
        XCTAssertEqual(vcB.modelForLeakTest.map(ObjectIdentifier.init), modelB, "MF14: app B's keyboard was rebuilt")
        XCTAssertEqual(liveModels(), 2)

        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
        XCTAssertEqual(liveModels(), 0)
    }

    /// Spec 053 MF12/MF14: device evidence (Build 202612130154) showed `liveVC 14 · liveModels 14`,
    /// `compressed 94.6 MB`: on app switch or screen lock iOS often calls neither
    /// `viewDidDisappear` nor `deinit` on the old controller. The pool keeps at most two models;
    /// the two newest keyboards stay attached and stable, and evicted controllers never write.
    func testMF14_fifteenControllersWithoutDisappearStayBoundedAtTwo() throws {
        _ = runOneLifecycle() // warm caches (lexicon, touch resolver, SwiftUI)
        let before = IOSMemoryFlightRecorder.shared.counters
        let physBefore = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        var logs: [HostWriteLog] = []
        var maxLiveModels = 0
        for step in 1...15 {
            let log = HostWriteLog()
            logs.append(log)
            autoreleasepool { kept.append(newShownController(writes: log)) }
            pump(0.05)
            try compose(kept[step - 1].vc, log)
            let live = IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels
            maxLiveModels = max(maxLiveModels, live)
            XCTAssertEqual(live, min(step, 2), "MF14: step \(step) has \(live) live KeyboardModels")
            XCTAssertEqual(attachedCount(kept), min(step, 2))
        }
        let newest = try [13, 14].map { ObjectIdentifier(try XCTUnwrap(kept[$0].vc.modelForLeakTest)) }
        pump(0.5)
        let shown = IOSMemoryFlightRecorder.shared.counters
        let physAfter = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        print("[MF14] 15 shown, never disappeared: liveVC \(shown.liveVC - before.liveVC) liveModels \(shown.liveModels - before.liveModels) (max \(maxLiveModels)) phys \(String(format: "%.1f -> %.1f MB (+%.1f)", physBefore, physAfter, physAfter - physBefore))")
        XCTAssertEqual(shown.liveVC - before.liveVC, 15, "MF14: the test keeps 15 controllers, as iOS does")
        XCTAssertEqual(shown.liveModels - before.liveModels, 2)
        XCTAssertEqual(maxLiveModels, 2)
        XCTAssertEqual([13, 14].map { kept[$0].vc.modelForLeakTest.map(ObjectIdentifier.init) }, newest,
                       "MF14: the two newest keyboards were rebuilt or evicted while idle")
        XCTAssertTrue(kept[0..<13].allSatisfy { $0.vc.modelForLeakTest == nil && $0.vc.detachedWhileShownForTesting })
        XCTAssertEqual(logs[0..<13].flatMap(\.names), [], "MF14: an evicted controller wrote to its host")
        XCTAssertLessThan(physAfter - physBefore, 12, "phys_footprint grew \(physAfter - physBefore) MB for 15 controllers")
        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 0)
    }

    /// Spec 053 MF14: a third app evicts the oldest keyboard. When that app's keyboard is shown
    /// again without `viewWillAppear`, host text activity, layout, the host foreground
    /// notification (any `object`), or a tap rebuilds it. Each heal evicts exactly one other
    /// keyboard, and nothing cascades.
    func testMF14_evictedThirdControllerHealsOnTextChangeLayoutForegroundAndTouch() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool {
            kept.append(newShownController())
            kept.append(newShownController())
            kept.append(newShownController())
        }
        pump(0.1)
        var vcA: KeyboardViewController { kept[0].vc }
        var vcB: KeyboardViewController { kept[1].vc }
        var vcC: KeyboardViewController { kept[2].vc }
        func liveModels() -> Int { IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels }
        func attached() -> [Bool] { kept.map { $0.vc.isKeyboardAttachedForTesting } }
        XCTAssertEqual(attached(), [false, true, true])
        XCTAssertTrue(vcA.detachedWhileShownForTesting)

        // textDidChange on A rebuilds A and evicts B (the oldest).
        autoreleasepool { vcA.textDidChange(nil) }
        pump(0.1)
        print("[MF14] heal textDidChange: attached \(attached()) liveModels \(liveModels())")
        XCTAssertEqual(attached(), [true, false, true], "MF14: textDidChange did not rebuild the evicted keyboard")
        XCTAssertEqual(liveModels(), 2)
        XCTAssertTrue(vcB.detachedWhileShownForTesting)

        // A layout pass on B (in a window) rebuilds B and evicts C.
        autoreleasepool {
            vcB.view.setNeedsLayout()
            vcB.view.layoutIfNeeded()
        }
        pump(0.1)
        print("[MF14] heal layout: attached \(attached()) liveModels \(liveModels())")
        XCTAssertEqual(attached(), [true, true, false], "MF14: layout did not rebuild the evicted keyboard")
        XCTAssertEqual(liveModels(), 2)

        // The host foreground notification, with no object, rebuilds C and evicts A. The evicted
        // A does not rebuild in the same pass, so nothing cascades.
        post(.NSExtensionHostWillEnterForeground)
        pump(0.3)
        print("[MF14] heal foreground: attached \(attached()) liveModels \(liveModels())")
        XCTAssertEqual(attached(), [false, true, true], "MF14: host foreground did not rebuild the evicted keyboard")
        XCTAssertEqual(liveModels(), 2)
        let stable = kept.map { $0.vc.modelForLeakTest.map(ObjectIdentifier.init) }
        pump(0.3)
        XCTAssertEqual(kept.map { $0.vc.modelForLeakTest.map(ObjectIdentifier.init) }, stable, "MF14: keyboards churned while idle")

        // A tap on the blank A rebuilds A and evicts B; typing works.
        autoreleasepool { vcA.touchesBegan([], with: nil) }
        pump(0.1)
        print("[MF14] heal touch: attached \(attached()) liveModels \(liveModels())")
        XCTAssertEqual(attached(), [true, false, true], "MF14: a tap did not rebuild the evicted keyboard")
        XCTAssertEqual(liveModels(), 2)
        try autoreleasepool {
            let model = try XCTUnwrap(vcA.modelForLeakTest)
            model.press(.char("j"))
            XCTAssertTrue(model.isComposing, "MF14: typing does not work after a heal")
        }

        // A controller that disappeared normally does not heal on host activity.
        autoreleasepool { appear(vcC, false) }
        pump(0.05)
        autoreleasepool { vcC.textDidChange(nil) }
        pump(0.05)
        XCTAssertFalse(vcC.isKeyboardAttachedForTesting, "MF14: a hidden keyboard rebuilt itself")

        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveVC - before.liveVC, 0)
        XCTAssertEqual(liveModels(), 0)
    }

    /// Spec 053 MF14: `NSExtensionHostDidEnterBackground` never tears down a keyboard. Memory is
    /// bounded by the two-slot pool instead, and any app's background (Build 202612130953) or a
    /// screen lock no longer leaves a blank keyboard.
    func testMF14_hostBackgroundNotificationNeverTearsDownShownKeyboard() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool { kept.append(newShownController()) }
        pump(0.05)
        var vc: KeyboardViewController { kept[0].vc }
        let model = ObjectIdentifier(try XCTUnwrap(vc.modelForLeakTest))

        post(.NSExtensionHostDidEnterBackground)
        post(.NSExtensionHostDidEnterBackground, object: NSObject())
        pump(0.1)
        print("[MF14] host background: attached \(vc.isKeyboardAttachedForTesting) liveModels \(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels)")
        XCTAssertTrue(vc.isKeyboardAttachedForTesting, "MF14: host background tore down the shown keyboard")
        XCTAssertEqual(vc.modelForLeakTest.map(ObjectIdentifier.init), model)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 1)

        // The foreground notification does not rebuild a keyboard that is still attached.
        post(.NSExtensionHostWillEnterForeground)
        pump(0.05)
        XCTAssertEqual(vc.modelForLeakTest.map(ObjectIdentifier.init), model)

        release(&kept)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels, 0)
    }

    /// Spec 053 MF14: back in app A without `viewWillAppear`, host text activity on A marks A
    /// as the most recently used keyboard. A memory warning (in either order) then keeps A and
    /// trims B, and a third app evicts B, not the keyboard the user just used.
    func testMF14_hostActivityPromotesTheShownKeyboard() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        func liveModels() -> Int { IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels }
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        for order in [[0, 1], [1, 0]] {
            autoreleasepool {
                kept.append(newShownController())
                kept.append(newShownController())
            }
            pump(0.05)
            let modelA = ObjectIdentifier(try XCTUnwrap(kept[0].vc.modelForLeakTest))
            autoreleasepool { kept[0].vc.textDidChange(nil) }
            for index in order { autoreleasepool { kept[index].vc.didReceiveMemoryWarning() } }
            pump(0.1)
            print("[MF14] promote + memory warning \(order): attached A \(kept[0].vc.isKeyboardAttachedForTesting) B \(kept[1].vc.isKeyboardAttachedForTesting)")
            XCTAssertEqual(kept[0].vc.modelForLeakTest.map(ObjectIdentifier.init), modelA,
                           "MF14: the memory warning trimmed the keyboard in use")
            XCTAssertFalse(kept[1].vc.isKeyboardAttachedForTesting)
            XCTAssertEqual(liveModels(), 1)
            release(&kept)
            KeyboardViewController.resetAttachedControllersForTesting()
        }

        autoreleasepool {
            kept.append(newShownController())
            kept.append(newShownController())
        }
        pump(0.05)
        autoreleasepool { kept[0].vc.selectionDidChange(nil) }
        autoreleasepool { kept.append(newShownController()) }
        pump(0.1)
        print("[MF14] promote + third app: attached \(kept.map { $0.vc.isKeyboardAttachedForTesting })")
        XCTAssertEqual(kept.map { $0.vc.isKeyboardAttachedForTesting }, [true, false, true],
                       "MF14: the third app evicted the keyboard in use")
        release(&kept)
        XCTAssertEqual(liveModels(), 0)
    }

    /// Spec 053 MF14: UIKit sends `didReceiveMemoryWarning` to every live controller. Only the
    /// most recently shown keyboard trims the pool, so the warning drops two live models to one
    /// and never leaves zero, whatever order the controllers receive it in.
    func testMF14_memoryWarningTrimsOlderAttachedController() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        var kept: [(window: UIWindow, vc: KeyboardViewController)] = []
        autoreleasepool {
            kept.append(newShownController())
            kept.append(newShownController())
        }
        pump(0.05)
        var vcA: KeyboardViewController { kept[0].vc }
        var vcB: KeyboardViewController { kept[1].vc }
        func liveModels() -> Int { IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels }
        XCTAssertEqual(liveModels(), 2)

        // Older A first, then the newest B.
        autoreleasepool { vcA.didReceiveMemoryWarning() }
        pump(0.05)
        XCTAssertEqual(liveModels(), 2, "MF14: an older keyboard trimmed the pool")
        autoreleasepool { vcB.didReceiveMemoryWarning() }
        pump(0.1)
        print("[MF14] memory warning: attached A \(vcA.isKeyboardAttachedForTesting) B \(vcB.isKeyboardAttachedForTesting) liveModels \(liveModels())")
        XCTAssertTrue(vcB.isKeyboardAttachedForTesting, "MF14: the memory warning tore down the newest keyboard")
        XCTAssertFalse(vcA.isKeyboardAttachedForTesting, "MF14: the memory warning did not trim the older keyboard")
        XCTAssertTrue(vcA.detachedWhileShownForTesting)
        XCTAssertEqual(liveModels(), 1)

        // A heals by a tap and becomes the newest; now B first, then A.
        autoreleasepool { vcA.touchesBegan([], with: nil) }
        pump(0.1)
        XCTAssertEqual(liveModels(), 2)
        autoreleasepool { vcB.didReceiveMemoryWarning() }
        pump(0.05)
        XCTAssertEqual(liveModels(), 2, "MF14: an older keyboard trimmed the pool")
        autoreleasepool { vcA.didReceiveMemoryWarning() }
        pump(0.1)
        XCTAssertTrue(vcA.isKeyboardAttachedForTesting)
        XCTAssertFalse(vcB.isKeyboardAttachedForTesting)
        XCTAssertEqual(liveModels(), 1)

        release(&kept)
        XCTAssertEqual(liveModels(), 0)
    }
}

/// Spec 053 MF13: the method names of the host writes one controller made.
final class HostWriteLog {
    var names: [String] = []
}
