import Darwin
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

/// Spec 053 MF16 [measure]: which source grows `phys_footprint` over hundreds of keyboard
/// lifecycles? Each test isolates one source. Run each in its own test process (one
/// `-only-testing:` per `xcodebuild` call) so earlier tests do not warm or fragment the heap.
/// Prints one `[MF16x]` sample line every `every` iterations and the least-squares slope.
@MainActor
final class IOSMemoryChurnMeasureTests: XCTestCase {
    private struct Sample { let i: Int; let s: IOSMemorySnapshot; let heapMB: Double }

    /// Bytes of live malloc blocks in all zones: objects still referenced, not free pages.
    private static func heapInUseMB() -> Double {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Double(stats.size_in_use) / 1e6
    }
    private var samples: [Sample] = []

    override func setUp() async throws {
        // Minutes of churn: run on demand (`TEST_RUNNER_TAIPO_MEASURE=1 xcodebuild test ...`).
        guard ProcessInfo.processInfo.environment["TAIPO_MEASURE"] != nil else {
            throw XCTSkip("Spec 053 MF16 measurement; set TEST_RUNNER_TAIPO_MEASURE=1")
        }
        KeyboardViewController.resetAttachedControllersForTesting()
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        samples = []
    }

    override func tearDown() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func sample(_ tag: String, _ i: Int) throws {
        let s = try XCTUnwrap(IOSMemorySnapshot.current())
        let heap = Self.heapInUseMB()
        samples.append(Sample(i: i, s: s, heapMB: heap))
        let c = IOSMemoryFlightRecorder.shared.counters
        print(String(format: "[MF16%@] i=%4d phys %.1f int %.1f cmp %.1f ext %.1f heap %.2f · liveVC %d liveModels %d",
                     tag, i, s.physFootprintMB, s.internalMB, s.compressedMB, s.externalMB, heap, c.liveVC, c.liveModels))
    }

    /// Least-squares slope in MB per 100 iterations, after the first (warm-up) sample.
    private func slope(_ value: (Sample) -> Double) -> Double {
        let pts = samples.dropFirst()
        let n = Double(pts.count)
        let mx = pts.map { Double($0.i) }.reduce(0, +) / n
        let my = pts.map(value).reduce(0, +) / n
        let num = pts.map { (Double($0.i) - mx) * (value($0) - my) }.reduce(0, +)
        let den = pts.map { (Double($0.i) - mx) * (Double($0.i) - mx) }.reduce(0, +)
        return den > 0 ? num / den * 100 : 0
    }

    private func report(_ tag: String) -> (growth: Double, slopePer100: Double, heapGrowth: Double) {
        let first = samples[1], last = samples[samples.count - 1]
        let growth = last.s.physFootprintMB - first.s.physFootprintMB
        let physSlope = slope(\.s.physFootprintMB)
        print(String(format: "[MF16%@] phys %.1f -> %.1f MB (+%.1f) · int %+.1f cmp %+.1f ext %+.1f · slope %.2f MB/100 · heap in-use %.2f -> %.2f MB, slope %.3f MB/100 (%.1f KB/iteration)",
                     tag, first.s.physFootprintMB, last.s.physFootprintMB, growth,
                     last.s.internalMB - first.s.internalMB, last.s.compressedMB - first.s.compressedMB,
                     last.s.externalMB - first.s.externalMB, physSlope,
                     first.heapMB, last.heapMB, slope(\.heapMB), slope(\.heapMB) * 10))
        return (growth, physSlope, last.heapMB - first.heapMB)
    }

    /// (a) Controller + `UIHostingController` churn only: vcInit → appear → disappear → deinit,
    /// no typing, CoreML never loaded.
    func testMF16a_measureControllerAndHostingChurn() throws {
        let engine = KeyboardModel.key2TextEngine
        engine.unload()
        pump(0.2)
        try sample("a", 0)
        for i in 1...200 {
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
                let vc = KeyboardViewController()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                vc.beginAppearanceTransition(true, animated: false)
                vc.endAppearanceTransition()
                vc.view.layoutIfNeeded()
                vc.beginAppearanceTransition(false, animated: false)
                vc.endAppearanceTransition()
                window.rootViewController = nil
                window.isHidden = true
            }
            pump(0.01)
            if i == 10 || i.isMultiple(of: 25) { try sample("a", i) }
        }
        XCTAssertFalse(engine.isLoaded, "MF16a: controller churn loaded CoreML")
        let r = report("a")
        XCTAssertLessThan(r.growth, 10)
    }

    /// (b) CoreML load/unload churn only: load + one decode, unload, repeat. No controllers.
    func testMF16b_measureCoreMLLoadUnloadChurn() throws {
        let engine = KeyboardModel.key2TextEngine
        try sample("b", 0)
        for i in 1...100 {
            try autoreleasepool {
                let r = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15))
                XCTAssertFalse(r.text.isEmpty)
            }
            engine.unload()
            // `unload()` clears `isLoaded` under the lock and releases the converter later on
            // the worker queue: sample only after that release ran (Astra audit P2, 2026-12-16).
            engine.drainWorkerForTesting()
            XCTAssertFalse(engine.isLoaded)
            if i == 10 || i.isMultiple(of: 10) { try sample("b", i) }
        }
        let r = report("b")
        // Gate on malloc in-use: the simulator compressor moves phys_footprint by about 10 MB
        // between identical runs here (+1.4, +10.2, +10.8 MB on 2026-12-16); malloc in-use
        // stayed at +3.9 to +5.4 MB.
        XCTAssertLessThan(r.heapGrowth, 10)
    }

    /// (c) Decode churn only: one loaded model, 2,000 decodes over varied keys and beams.
    func testMF16c_measureDecodeChurn() throws {
        let engine = KeyboardModel.key2TextEngine
        _ = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15))
        let inputs = ["ji3", "su3cl3", "u b06d83y94", "5j4ru4", "ji3g4", "1u4", "ru035j/ ", "z/4u.3", "cl3vu04", "xu3gk4"]
        try sample("c", 0)
        for i in 1...2000 {
            try autoreleasepool {
                let keys = inputs[i % inputs.count] + (i.isMultiple(of: 3) ? "u4" : "")
                _ = try XCTUnwrap(engine.convertSync(keys: keys, beamSize: 1 + i % 2, timeout: 15))
            }
            if i.isMultiple(of: 50) { pump(0.001) }
            if i == 100 || i.isMultiple(of: 200) { try sample("c", i) }
        }
        let r = report("c")
        XCTAssertLessThan(r.growth, 10)
    }

    /// (d) The full device loop: open a keyboard, type through `KeyboardModel` (Zhuyin decoder +
    /// Key2Text), close it (every third one without `viewDidDisappear`), with a short idle
    /// unload so CoreML also unloads and reloads.
    func testMF16d_measureFullLifecycleWithTypingAndIdleUnload() throws {
        KeyboardViewController.idleUnloadTimeout = 0.05
        try sample("d", 0)
        for i in 1...150 {
            try autoreleasepool {
                let vc = KeyboardViewController()
                vc.loadViewIfNeeded()
                vc.beginAppearanceTransition(true, animated: false)
                vc.endAppearanceTransition()
                let model = try XCTUnwrap(vc.modelForLeakTest)
                for key in "su3cl3" { model.press(.char(key)) }
                model.press(.space)
                if !i.isMultiple(of: 3) {
                    vc.beginAppearanceTransition(false, animated: false)
                    vc.endAppearanceTransition()
                }
            }
            pump(i.isMultiple(of: 5) ? 0.15 : 0.01)
            if i == 10 || i.isMultiple(of: 15) { try sample("d", i) }
        }
        let r = report("d")
        XCTAssertLessThan(r.growth, 10)
    }

    /// (e) Diagnosis for (a): which objects of a finished lifecycle survive, and does the malloc
    /// heap hold live bytes (retained objects) or only free pages (fragmentation)?
    func testMF16e_diagnoseControllerChurnSurvivors() throws {
        final class Weak { weak var value: AnyObject?; init(_ v: AnyObject?) { value = v } }
        func heapInUseMB() -> (inUse: Double, allocated: Double) {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return (Double(stats.size_in_use) / 1e6, Double(stats.size_allocated) / 1e6)
        }
        KeyboardModel.key2TextEngine.unload()
        pump(0.2)
        var views: [Weak] = [], hosts: [Weak] = [], hostViews: [Weak] = [], vcs: [Weak] = []
        var heap0 = heapInUseMB()
        for i in 1...100 {
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
                let vc = KeyboardViewController()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                vc.beginAppearanceTransition(true, animated: false)
                vc.endAppearanceTransition()
                vc.view.layoutIfNeeded()
                vcs.append(Weak(vc)); views.append(Weak(vc.view))
                hosts.append(Weak(vc.children.first)); hostViews.append(Weak(vc.children.first?.view))
                vc.beginAppearanceTransition(false, animated: false)
                vc.endAppearanceTransition()
                window.rootViewController = nil
                window.isHidden = true
            }
            pump(0.01)
            if i == 10 { heap0 = heapInUseMB() }
        }
        pump(0.3)
        let heap1 = heapInUseMB()
        func alive(_ refs: [Weak]) -> Int { refs.filter { $0.value != nil }.count }
        print(String(format: "[MF16e] survivors after 100 lifecycles: vc %d view %d hostingController %d hostingView %d · malloc in-use %.1f -> %.1f MB (+%.1f), allocated %.1f -> %.1f MB",
                     alive(vcs), alive(views), alive(hosts), alive(hostViews),
                     heap0.inUse, heap1.inUse, heap1.inUse - heap0.inUse, heap0.allocated, heap1.allocated))
        if let survivor = views.compactMap(\.value).last as? UIView {
            func tree(_ v: UIView, _ depth: Int = 0) -> [String] {
                ["\(String(repeating: "  ", count: depth))\(type(of: v)) subviews \(v.subviews.count) constraints \(v.constraints.count) gestures \(v.gestureRecognizers?.count ?? 0) layers \(v.layer.sublayers?.count ?? 0)"]
                    + v.subviews.flatMap { tree($0, depth + 1) }
            }
            print("[MF16e] surviving view tree:\n" + tree(survivor).prefix(40).joined(separator: "\n"))
            print("[MF16e] surviving view retain count \(CFGetRetainCount(survivor)) superview \(String(describing: survivor.superview.map { type(of: $0) })) window \(survivor.window != nil) next responder \(String(describing: survivor.next.map { type(of: $0) }))")
        }
        malloc_zone_pressure_relief(nil, 0)
        let snap = try XCTUnwrap(IOSMemorySnapshot.current())
        print(String(format: "[MF16e] after pressure relief: phys %.1f int %.1f cmp %.1f", snap.physFootprintMB, snap.internalMB, snap.compressedMB))
    }

    /// (f) Controls for (a): the same 200-cycle churn with UIKit's own controllers, so growth
    /// that UIKit causes is not blamed on Taipo. `kind` picks the controller.
    private func churn(_ tag: String, _ make: () -> UIViewController) throws {
        KeyboardModel.key2TextEngine.unload()
        pump(0.2)
        try sample(tag, 0)
        for i in 1...200 {
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
                let vc = make()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                vc.beginAppearanceTransition(true, animated: false)
                vc.endAppearanceTransition()
                vc.view.layoutIfNeeded()
                vc.beginAppearanceTransition(false, animated: false)
                vc.endAppearanceTransition()
                window.rootViewController = nil
                window.isHidden = true
            }
            pump(0.01)
            if i == 10 || i.isMultiple(of: 25) { try sample(tag, i) }
        }
        _ = report(tag)
    }

    func testMF16f1_controlPlainViewControllerChurn() throws { try churn("f1") { UIViewController() } }
    func testMF16f2_controlBareInputViewControllerChurn() throws { try churn("f2") { UIInputViewController() } }
    func testMF16f3_keyboardViewControllerChurn() throws { try churn("f3") { KeyboardViewController() } }

    /// (g) Heap census for (f3): live malloc blocks per ObjC/Swift class after cycle 30 and
    /// after cycle 230, by walking every malloc zone in-process (what `heap(1)` does; heap(1)
    /// cannot attach to a simulator process). Prints the classes that grew.
    func testMF16g_heapCensusOfControllerChurn() throws { try census("g") { KeyboardViewController() } }

    /// (h) Control for (g): UIKit's own `UIInputViewController`.
    func testMF16h_heapCensusOfBareInputViewControllerChurn() throws { try census("h") { UIInputViewController() } }

    /// (i) Isolates (g)'s dispatch sources: only `DarwinNotifier` with the two observers that
    /// `KeyboardViewController.viewDidLoad` registers, created and freed 200 times.
    func testMF16i_heapCensusOfDarwinNotifierChurn() throws {
        func cycle() {
            autoreleasepool {
                let notifier = DarwinNotifier()
                notifier.observe(.resultReady) {}
                notifier.observe(.previewUpdated) {}
            }
            pump(0.005)
        }
        for _ in 0..<30 { cycle() }
        pump(0.3)
        let before = HeapCensus.take()
        for _ in 0..<200 { cycle() }
        pump(0.3)
        printGrowth("i", before, HeapCensus.take())
    }

    /// (j) Isolates (g)'s dispatch sources: two prepared `UIImpactFeedbackGenerator`s per
    /// iteration, as `KeyboardModel.prepareHaptics()` makes on every appear.
    func testMF16j_heapCensusOfPreparedHapticGeneratorChurn() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        window.rootViewController = UIViewController()
        window.isHidden = false
        func cycle() {
            autoreleasepool {
                let light = UIImpactFeedbackGenerator(style: .light)
                light.prepare()
                let rigid = UIImpactFeedbackGenerator(style: .rigid)
                rigid.prepare()
            }
            pump(0.005)
        }
        for _ in 0..<30 { cycle() }
        pump(0.3)
        let before = HeapCensus.take()
        for _ in 0..<200 { cycle() }
        pump(0.3)
        printGrowth("j", before, HeapCensus.take())
        pump(3)
        printGrowth("j+3s", before, HeapCensus.take())
    }

    /// (l) Heap census for (b): which classes 100 CoreML load/unload cycles leave behind.
    func testMF16l_heapCensusOfCoreMLLoadUnloadChurn() throws {
        let engine = KeyboardModel.key2TextEngine
        func cycle() throws {
            try autoreleasepool { _ = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15)) }
            engine.unload()
            let deadline = Date().addingTimeInterval(2)
            while engine.isLoaded && Date() < deadline { pump(0.01) }
            pump(0.02)
        }
        for _ in 0..<10 { try cycle() }
        let heap0 = Self.heapInUseMB()
        let before = HeapCensus.take()
        for _ in 0..<100 { try cycle() }
        let after = HeapCensus.take()
        print(String(format: "[MF16l] malloc in-use %+.2f MB over 100 load/unload cycles", Self.heapInUseMB() - heap0))
        printGrowth("l", before, after, minCount: 50, minBytes: 10_000)
    }

    private func printGrowth(_ tag: String, _ before: [String: (count: Int, bytes: Int)], _ after: [String: (count: Int, bytes: Int)],
                             minCount: Int = 100, minBytes: Int = 20_000) {
        var rows: [(name: String, count: Int, bytes: Int)] = []
        for (name, a) in after {
            let b = before[name] ?? (0, 0)
            if a.count - b.count >= minCount || a.bytes - b.bytes >= minBytes { rows.append((name, a.count - b.count, a.bytes - b.bytes)) }
        }
        rows.sort { $0.bytes > $1.bytes }
        print("[MF16\(tag)] classes that grew: total \(rows.reduce(0) { $0 + $1.bytes } / 1000) KB")
        for r in rows.prefix(40) { print(String(format: "[MF16%@] %+7d  %+8.1f KB  %@", tag, r.count, Double(r.bytes) / 1000, r.name)) }
    }

    /// (k) Bisects (g): the same churn without appearing, so no KeyboardModel or SwiftUI tree.
    func testMF16k_heapCensusOfKeyboardControllerWithoutAppear() throws {
        try census("k", appear: false) { KeyboardViewController() }
    }

    private func census(_ tag: String, appear: Bool = true, _ make: () -> UIViewController) throws {
        func cycle() {
            autoreleasepool {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
                let vc = make()
                window.rootViewController = vc
                window.isHidden = false
                vc.loadViewIfNeeded()
                if appear {
                    vc.beginAppearanceTransition(true, animated: false)
                    vc.endAppearanceTransition()
                    vc.view.layoutIfNeeded()
                    vc.beginAppearanceTransition(false, animated: false)
                    vc.endAppearanceTransition()
                }
                window.rootViewController = nil
                window.isHidden = true
            }
            pump(0.01)
        }
        for _ in 0..<30 { cycle() }
        pump(0.3)
        let before = HeapCensus.take()
        for _ in 0..<200 { cycle() }
        pump(0.3)
        let after = HeapCensus.take()
        var rows: [(name: String, count: Int, bytes: Int)] = []
        for (name, a) in after {
            let b = before[name] ?? (0, 0)
            if a.count - b.count >= 100 || a.bytes - b.bytes >= 20_000 {
                rows.append((name, a.count - b.count, a.bytes - b.bytes))
            }
        }
        rows.sort { $0.bytes > $1.bytes }
        let total = rows.reduce(0) { $0 + $1.bytes }
        print("[MF16\(tag)] classes that grew over 200 lifecycles (count, KB): total \(total / 1000) KB")
        for r in rows.prefix(40) { print(String(format: "[MF16%@] %+7d  %+8.1f KB  %@", tag, r.count, Double(r.bytes) / 1000, r.name)) }
    }
}

/// In-process census of live malloc blocks whose first word is a known class (ObjC or Swift).
enum HeapCensus {
    private static var classIndex: [UInt: Int] = [:]
    private static var counts: UnsafeMutablePointer<Int>!
    private static var bytes: UnsafeMutablePointer<Int>!
    private static var mask: UInt { 0x0000_000f_ffff_fff8 }  // arm64 ISA_MASK

    static func take() -> [String: (count: Int, bytes: Int)] {
        var n: UInt32 = 0
        guard let list = objc_copyClassList(&n) else { return [:] }
        defer { free(UnsafeMutableRawPointer(list)) }
        var names: [String] = []
        classIndex = [:]
        classIndex.reserveCapacity(Int(n))
        // Read the list as raw pointers: touching some classes as `AnyClass` sends them messages.
        let raw = UnsafeRawPointer(list).assumingMemoryBound(to: UInt.self)
        for k in 0..<Int(n) {
            classIndex[raw[k]] = k
            names.append(String(cString: class_getName(unsafeBitCast(raw[k], to: AnyClass.self))))
        }
        counts = .allocate(capacity: Int(n)); counts.initialize(repeating: 0, count: Int(n))
        bytes = .allocate(capacity: Int(n)); bytes.initialize(repeating: 0, count: Int(n))
        defer { counts.deallocate(); bytes.deallocate() }
        var zones: UnsafeMutablePointer<vm_address_t>?
        var zoneCount: UInt32 = 0
        guard malloc_get_all_zones(mach_task_self_, nil, &zones, &zoneCount) == KERN_SUCCESS, let zones else { return [:] }
        let zoneList = (0..<Int(zoneCount)).map { zones[$0] }
        for address in zoneList {
            guard let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(address)),
                  let introspect = zone.pointee.introspect,
                  let enumerator = introspect.pointee.enumerator else { continue }
            introspect.pointee.force_lock?(zone)
            _ = enumerator(mach_task_self_, nil, UInt32(MALLOC_PTR_IN_USE_RANGE_TYPE), address, { _, address, _, local in
                local?.pointee = UnsafeMutableRawPointer(bitPattern: UInt(address))
                return KERN_SUCCESS
            }, { _, _, _, ranges, count in
                guard let ranges else { return }
                for r in 0..<Int(count) {
                    let range = ranges[r]
                    guard range.size >= 16, let p = UnsafeRawPointer(bitPattern: UInt(range.address)) else { continue }
                    let isa = p.load(as: UInt.self) & HeapCensus.mask
                    if let k = HeapCensus.classIndex[isa] {
                        HeapCensus.counts[k] += 1
                        HeapCensus.bytes[k] += Int(range.size)
                    }
                }
            })
            introspect.pointee.force_unlock?(zone)
        }
        var result: [String: (count: Int, bytes: Int)] = [:]
        for k in 0..<Int(n) where counts[k] > 0 { result[names[k]] = (counts[k], bytes[k]) }
        return result
    }
}
