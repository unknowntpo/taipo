import TaipoIOSShared
import UIKit
import XCTest

/// Spec 053 MF15: counterexamples that TLC found in `docs/formal/IOSKeyboardLifecycle.tla`
/// (`IOSKeyboardLifecycle_Current.cfg`), replayed on the real `KeyboardViewController`.
/// Device evidence (Build 202612141206, pid 22680, 22:35:33): `vcDeinit` 0/320 with no
/// `disappear`, `ml 1`; CoreML was still loaded at 22:40:09, 4.5 minutes later.
@MainActor
final class IOSKeyboardLifecycleMF15Tests: XCTestCase {
    private var engine: IOSKey2TextEngine { KeyboardModel.key2TextEngine }

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        KeyboardViewController.idleUnloadTimeout = 0.25
        engine.clearMemoryWarningHoldForNextComposition()
    }

    override func tearDown() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func appear(_ vc: KeyboardViewController, _ isAppearing: Bool) {
        vc.beginAppearanceTransition(isAppearing, animated: false)
        vc.endAppearanceTransition()
    }

    private func loadCoreML() throws {
        let warm = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15))
        XCTAssertFalse(warm.text.isEmpty)
        XCTAssertTrue(engine.isLoaded)
    }

    /// Waits until the idle unload ran (or `seconds` passed). The unload runs on the engine's
    /// worker queue, not on the main run loop.
    private func waitForUnload(_ seconds: TimeInterval = 1.5) {
        let deadline = Date().addingTimeInterval(seconds)
        while engine.isLoaded && Date() < deadline { pump(0.05) }
    }

    /// TLC trace `VcInit(v1) → AppearWill(v1) → ModelLoad → Deinit(v1)` (Inv_NoStalePoolEntries).
    /// iOS frees a shown controller without `viewDidDisappear`: its weak pool entry must go and
    /// the idle unload must still run.
    func testMF15_deinitWithoutDisappearCleansPoolAndUnloadsModel() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        let before = IOSMemoryFlightRecorder.shared.counters
        weak var weakVC: KeyboardViewController?
        autoreleasepool {
            let vc = KeyboardViewController()
            vc.loadViewIfNeeded()
            appear(vc, true)
            XCTAssertTrue(vc.isKeyboardAttachedForTesting)
            weakVC = vc
        }
        pump(0.05)
        XCTAssertNil(weakVC, "MF15: the test controller did not deinit")
        let after = IOSMemoryFlightRecorder.shared.counters
        XCTAssertEqual(after.liveVC - before.liveVC, 0)
        XCTAssertEqual(after.liveModels - before.liveModels, 0)
        print("[MF15] deinit without disappear: pool entries \(KeyboardViewController.attachedControllerEntryCountForTesting)")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0,
                       "MF15: a freed controller left an entry in attachedControllers")
        waitForUnload()
        print("[MF15] deinit without disappear: modelLoaded \(engine.isLoaded)")
        XCTAssertFalse(engine.isLoaded, "MF15: CoreML stayed loaded after the last controller deinit without disappear")
    }

    /// Positive control on the same path: when another controller still holds a keyboard,
    /// deinit of the other one without `viewDidDisappear` keeps CoreML loaded.
    func testMF15_deinitWithoutDisappearKeepsModelWhileAnotherKeyboardIsAttached() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
        let kept = KeyboardViewController()
        window.rootViewController = kept
        window.isHidden = false
        kept.loadViewIfNeeded()
        appear(kept, true)
        autoreleasepool {
            let vc = KeyboardViewController()
            vc.loadViewIfNeeded()
            appear(vc, true)
        }
        pump(0.6)
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 1)
        XCTAssertTrue(engine.isLoaded, "MF15: CoreML unloaded while a keyboard is attached")
        XCTAssertTrue(kept.isKeyboardAttachedForTesting)
        appear(kept, false)
        window.rootViewController = nil
        waitForUnload()
        XCTAssertFalse(engine.isLoaded)
    }

    /// TLC trace `AppearWill(v3) → ModelLoad → Disappear(v3) → HostActivity(v1)`
    /// (Liveness_PoolEmptyUnloads): a pre-warmed controller that never appears receives host
    /// text activity after the last keyboard disappeared. It must not cancel the idle unload.
    func testMF15_hostActivityOnUnattachedControllerKeepsIdleUnload() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        let prewarmed = KeyboardViewController()
        prewarmed.loadViewIfNeeded()
        autoreleasepool {
            let shown = KeyboardViewController()
            shown.loadViewIfNeeded()
            appear(shown, true)
            appear(shown, false)
        }
        pump(0.05)
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)
        prewarmed.textWillChange(nil)
        prewarmed.textDidChange(nil)
        prewarmed.selectionDidChange(nil)
        waitForUnload()
        print("[MF15] host activity on pre-warmed controller: modelLoaded \(engine.isLoaded) attached \(prewarmed.isKeyboardAttachedForTesting)")
        XCTAssertFalse(prewarmed.isKeyboardAttachedForTesting, "MF15: host activity built a keyboard for a pre-warmed controller")
        XCTAssertFalse(engine.isLoaded, "MF15: host activity on an unattached controller cancelled the idle unload")
    }

    /// Positive control: host activity on the attached keyboard keeps CoreML loaded.
    func testMF15_hostActivityOnAttachedControllerKeepsModelLoaded() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        let vc = KeyboardViewController()
        vc.loadViewIfNeeded()
        appear(vc, true)
        vc.textDidChange(nil)
        pump(0.6)
        XCTAssertTrue(engine.isLoaded, "MF15: CoreML unloaded while its keyboard is attached")
        appear(vc, false)
        waitForUnload()
        XCTAssertFalse(engine.isLoaded)
    }

    /// TLC trace `AppearWill(v1) → AppearWill(v2) → AppearWill(v3)` (Inv_BoundedLiveModelObjects
    /// with MaxSlots): the third keyboard evicts the oldest. Inside that UIKit event the evicted
    /// model is still alive: showing a window autoreleases every view controller of every window
    /// (`_objc_autoreleasePoolPrint`, 2026-12-15) before `evict()` runs, so an inner
    /// `autoreleasepool` cannot free it. The bound is MaxSlots after each event, MaxSlots + 1 inside.
    func testMF15_evictionFreesTheEvictedModelByTheEndOfTheEvent() throws {
        let before = IOSMemoryFlightRecorder.shared.counters
        var kept: [(UIWindow, KeyboardViewController)] = []
        var maxObjects = 0
        var maxAfterEvent = 0
        func objects() -> Int { IOSMemoryFlightRecorder.shared.counters.liveModels - before.liveModels }
        for _ in 0..<4 {
            // One UIKit event: the run loop drains an autorelease pool around it.
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
                let vc = KeyboardViewController()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                appear(vc, true)
                maxObjects = max(maxObjects, objects())
                kept.append((window, vc))
            }
            maxAfterEvent = max(maxAfterEvent, objects())
        }
        pump(0.1)
        let settled = objects()
        print("[MF15] eviction: max KeyboardModel objects inside the appear event \(maxObjects), after the event \(maxAfterEvent), after the run loop \(settled)")
        XCTAssertEqual(settled, 2)
        XCTAssertLessThanOrEqual(maxAfterEvent, KeyboardViewController.maxAttachedControllers,
                                 "MF15: an evicted KeyboardModel outlived its UIKit event")
        XCTAssertLessThanOrEqual(maxObjects, KeyboardViewController.maxAttachedControllers + 1)
        autoreleasepool {
            kept.forEach { $0.0.rootViewController = nil }
            kept.removeAll()
        }
        pump(0.1)
    }

    /// Spec 053 MF15 [measure]: 120 keyboard opens, half of them freed without
    /// `viewDidDisappear`, each typing one syllable through Key2Text. Ends with zero pool
    /// entries, zero live models, CoreML unloaded, and bounded `phys_footprint`.
    func testMF15_hundredTwentyMixedLifecyclesStayBounded() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        let before = IOSMemoryFlightRecorder.shared.counters
        let physBefore = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        for cycle in 0..<120 {
            try autoreleasepool {
                let vc = KeyboardViewController()
                vc.loadViewIfNeeded()
                appear(vc, true)
                let model = try XCTUnwrap(vc.modelForLeakTest)
                model.press(.char("j"))
                model.press(.char("i"))
                model.press(.char("3"))
                if cycle.isMultiple(of: 2) { appear(vc, false) }
            }
            pump(0.01)
        }
        pump(0.1)
        waitForUnload()
        let after = IOSMemoryFlightRecorder.shared.counters
        let physAfter = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        print("[MF15] 120 mixed lifecycles: liveVC \(after.liveVC - before.liveVC) liveModels \(after.liveModels - before.liveModels) pool \(KeyboardViewController.attachedControllerEntryCountForTesting) modelLoaded \(engine.isLoaded) phys \(String(format: "%.1f -> %.1f MB (+%.1f)", physBefore, physAfter, physAfter - physBefore))")
        XCTAssertEqual(after.totalVCInits - before.totalVCInits, 120)
        XCTAssertEqual(after.liveVC - before.liveVC, 0)
        XCTAssertEqual(after.liveModels - before.liveModels, 0)
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 0)
        XCTAssertFalse(engine.isLoaded, "MF15: CoreML stayed loaded after the last keyboard was freed")
        XCTAssertLessThan(physAfter - physBefore, 10, "phys_footprint grew \(physAfter - physBefore) MB over 120 lifecycles")
    }

    /// Astra audit P1 (2026-12-16), TLC trace `ShowKeyboard(C) → DeinitBg(B) → AttachEvict(A)
    /// → AttachFinish` (Inv_AttachedTimerOff): the pool is [A, B]; C evicts A while iOS frees B
    /// on a background thread. B's weak entry already reads nil, so A's `detachKeyboard()` saw
    /// an empty pool and scheduled the idle unload; then C was appended. B's queued main-thread
    /// cleanup sees [C] and does nothing. CoreML must stay loaded while C is attached.
    func testMF15_backgroundDeinitDuringEvictionKeepsNewKeyboardLoaded() throws {
        _ = try requireBundledKey2TextV4()
        try loadCoreML()
        final class Box { var vc: KeyboardViewController? }
        let boxB = Box()
        weak var weakB: KeyboardViewController?
        let a = KeyboardViewController()
        a.loadViewIfNeeded()
        appear(a, true)
        autoreleasepool {
            let b = KeyboardViewController()
            b.loadViewIfNeeded()
            appear(b, true)
            boxB.vc = b
            weakB = b
        }
        pump(0.1)   // main-queue blocks from B's appearance may still retain B
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 2)
        var released = false
        var releasedOnMain = true
        var entriesAfterRelease = -1
        KeyboardViewController.evictionHookForTesting = {
            guard !released else { return }
            released = true
            // A real background thread (`DispatchQueue.global().sync` may run on the caller's
            // thread). Main waits, so B's main-queue cleanup stays queued until after attach.
            let done = DispatchSemaphore(value: 0)
            Thread {
                boxB.vc = nil
                releasedOnMain = Thread.isMainThread
                done.signal()
            }.start()
            done.wait()
            entriesAfterRelease = KeyboardViewController.attachedControllerEntryCountForTesting
        }
        // UIKit now and then puts the open keyboard B into the current autorelease pool while C is made. A run loop event
        // ends its pool; this test is one long event, so C is made in a pool of its own and only `boxB` owns B.
        let c = autoreleasepool { KeyboardViewController() }
        c.loadViewIfNeeded()
        appear(c, true)
        KeyboardViewController.evictionHookForTesting = nil
        XCTAssertTrue(released, "MF15: attaching C did not evict A")
        XCTAssertFalse(releasedOnMain, "MF15: B was released on the main thread")
        XCTAssertEqual(entriesAfterRelease, 1, "MF15: B's nil entry is not in the pool while its cleanup is queued")
        XCTAssertNil(weakB, "MF15: B did not deinit during the eviction")
        XCTAssertTrue(c.isKeyboardAttachedForTesting)
        pump(KeyboardViewController.idleUnloadTimeout + 0.5)
        print("[MF15] background deinit during eviction: modelLoaded \(engine.isLoaded) pool entries \(KeyboardViewController.attachedControllerEntryCountForTesting)")
        XCTAssertEqual(KeyboardViewController.attachedControllerEntryCountForTesting, 1)
        XCTAssertTrue(engine.isLoaded, "MF15: the idle unload fired while C was attached")
        appear(c, false)
        appear(a, false)
        waitForUnload()
        XCTAssertFalse(engine.isLoaded, "MF15: closing C did not unload CoreML")
    }
}
