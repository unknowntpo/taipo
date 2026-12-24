// Item #232 Phase 1 (Spec 062 UF8, UF9): FFI latency and phys_footprint benchmark.
//
//   swift build -c release --package-path Packages/TaipoCoreFFI --product taipo-core-ffi-bench
//   .build/release/taipo-core-ffi-bench latency            per-call p50/p95/p99 over 10,000 calls
//   .build/release/taipo-core-ffi-bench memory <arm>       arm: baseline | swift | rust (one fresh process per run)
//   scripts/taipo-core-ffi/bench.sh                        runs everything with repetitions and medians
//
// Data: a synthetic user.json v2 (1,000 entries over 500 keys) in a fresh temporary directory, never the real
// one, and the 41-key zhuyin grid of contracts/hsb-golden. Output is one JSON object on stdout.
import Darwin
import Foundation
import TaipoCore
import TaipoIME
import TaipoRustCore

@inline(__always) func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

let zhTexts = ["你", "好", "台", "灣", "語", "言", "打", "字", "注", "音", "輸", "入", "法", "鍵", "盤", "候", "選", "詞"]

func keysFor(_ i: Int) -> String { "k\(i)x\(i % 7)" }

/// Writes a deterministic user.json v2 with `n` entries (two texts per keys) without touching TaipoCore,
/// so the Swift arm's baseline is not warmed by the setup.
func writeSeed(_ url: URL, entries n: Int, now: Double) throws {
    var parts: [String] = []
    for i in 0..<n {
        let text = zhTexts[i % zhTexts.count] + zhTexts[(i / 3) % zhTexts.count]
        let id = String(format: "00000000-0000-4000-8000-%012X", i)
        let last = now - Double(i % 50) * 3_600
        parts.append(#"{"contextPrefix":"","count":\#(1 + i % 4),"createdAt":\#(last),"distinctDays":1,"id":"\#(id)","keys":"\#(keysFor(i / 2))","language":"zh","lastUsedAt":\#(last),"lastUsedDay":\#(Int(last / 86_400)),"origin":"auto","text":"\#(text)"}"#)
    }
    let body = #"{"entries":[\#(parts.joined(separator: ","))],"tombstones":[],"version":2,"words":[]}"#
    try Data(body.utf8).write(to: url)
}

func zhuyinFrames() -> [(x: Double, y: Double, w: Double, h: Double)] {
    var out: [(Double, Double, Double, Double)] = []
    for (row, n) in [11, 10, 10, 10].enumerated() {
        for c in 0..<n { out.append(((row == 0 ? 0 : 19) + Double(c) * 38, Double(row) * 45, 38, 45)) }
    }
    return out.map { (x: $0.0, y: $0.1, w: $0.2, h: $0.3) }
}

struct Rng {
    var s: UInt64
    mutating func next() -> UInt64 { s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return s >> 33 }
    mutating func unit() -> Double { Double(next() % 1_000_000) / 1_000_000 }
}

func percentiles(_ ns: [UInt64], overhead: Double) -> [String: Double] {
    let s = ns.sorted()
    func p(_ q: Double) -> Double { max(0, Double(s[min(s.count - 1, Int(Double(s.count) * q))]) - overhead) / 1_000 }
    return ["p50_us": p(0.50), "p95_us": p(0.95), "p99_us": p(0.99), "n": Double(s.count)]
}

func emit(_ obj: [String: Any]) {
    let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted])
    print(String(decoding: d, as: UTF8.self))
}

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "latency"
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ffi-bench-\(getpid())-\(nowNs())")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let seedURL = dir.appendingPathComponent("user.json")
let t0 = 1_765_000_000.0
let entryCount = 1_000
try writeSeed(seedURL, entries: entryCount, now: t0)
let frames = zhuyinFrames()

switch mode {
case "memory":
    let arm = args.count > 2 ? args[2] : "baseline"
    var rng = Rng(s: 42)
    let before = physFootprint()
    var afterInit = before
    var afterWork = before
    var sink = 0
    switch arm {
    case "swift":
        // Swift-only arm: the shipping Swift UserDictionary + the shipping two-zone TouchOffsetCalibrator
        // (Swift HSB is not on main; see the report).
        var dict = UserDictionary(url: seedURL, now: { Date(timeIntervalSince1970: t0) })
        var cal = TouchOffsetCalibrator()
        afterInit = physFootprint()
        for i in 0..<1_000 { if dict.bestMatch(keys: keysFor(i % 500), precedingText: "")?.text != nil { sink += 1 } }
        for i in 0..<1_000 {
            let f = frames[i % frames.count]
            if cal.observeConfirmedTap(rawX: f.x + f.w * (0.5 + 0.2 * rng.unit()), rawY: f.y + f.h * (0.5 + 0.2 * rng.unit()),
                                       keyCenterX: f.x + f.w / 2, keyCenterY: f.y + f.h / 2,
                                       keyboardWidth: 420, unitKeyWidth: 38, keyHeight: 45) { sink += 1 }
        }
        _ = try? dict.record(keys: "zz", text: "字", persist: false)
        // Sampled while the objects are still alive (the optimizer may otherwise release them before this line).
        afterWork = withExtendedLifetime((dict, cal)) { physFootprint() }
    case "rust":
        let dict = try TaipoUserDict.open(path: seedURL.path)
        try dict.setNow(now: t0)
        let layout = try TaipoKeyLayout(frames: frames.map { KeyRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }, gridWidth: 420)
        let cal = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: nil)
        afterInit = physFootprint()
        for i in 0..<1_000 { if dict.lookupText(keys: keysFor(i % 500), precedingText: "") != nil { sink += 1 } }
        for i in 0..<1_000 {
            let f = frames[i % frames.count]
            if cal.observeTap(rawX: f.x + f.w * (0.5 + 0.2 * rng.unit()), rawY: f.y + f.h * (0.5 + 0.2 * rng.unit()),
                              keyIndex: UInt32(i % frames.count), layout: layout, isSecureInput: false) { sink += 1 }
        }
        _ = try? dict.record(keys: "zz", text: "字", precedingText: "", persist: false)
        afterWork = withExtendedLifetime((dict, layout, cal)) { physFootprint() }
    default:
        afterWork = physFootprint()
    }
    emit(["arm": arm, "before": before, "after_init": afterInit, "after_work": afterWork, "sink": sink, "entries": entryCount])

case "latency":
    let n = 10_000, warm = 1_000
    var rng = Rng(s: 7)
    // Timer overhead: two clock reads around nothing.
    var empty: [UInt64] = []
    empty.reserveCapacity(n)
    for _ in 0..<n { let a = nowNs(); let b = nowNs(); empty.append(b - a) }
    let overhead = Double(empty.sorted()[n / 2])

    let rdict = try TaipoUserDict.open(path: seedURL.path)
    try rdict.setNow(now: t0)
    let sdict = UserDictionary(url: seedURL, now: { Date(timeIntervalSince1970: t0) })
    let layout = try TaipoKeyLayout(frames: frames.map { KeyRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }, gridWidth: 420)
    let rcal = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: nil)
    var scal = TouchOffsetCalibrator()
    // Warm the HSB state so decode shifts real offsets.
    for i in 0..<300 {
        let f = frames[i % frames.count]
        _ = rcal.observeTap(rawX: f.x + f.w * 0.6, rawY: f.y + f.h * 0.7, keyIndex: UInt32(i % frames.count), layout: layout, isSecureInput: false)
        _ = scal.observeConfirmedTap(rawX: f.x + f.w * 0.6, rawY: f.y + f.h * 0.7, keyCenterX: f.x + f.w / 2, keyCenterY: f.y + f.h / 2,
                                     keyboardWidth: 420, unitKeyWidth: 38, keyHeight: 45)
    }
    let queryKeys = (0..<n).map { _ in keysFor(Int(rng.next() % 500)) }
    let points = (0..<n).map { _ -> (Double, Double, UInt32) in
        let i = Int(rng.next() % UInt64(frames.count)); let f = frames[i]
        return (f.x + f.w * rng.unit(), f.y + f.h * rng.unit(), UInt32(i))
    }
    var sink = 0
    func measure(_ body: (Int) -> Void) -> [String: Double] {
        for i in 0..<warm { body(i % n) }
        var t: [UInt64] = []
        t.reserveCapacity(n)
        for i in 0..<n { let a = nowNs(); body(i); let b = nowNs(); t.append(b - a) }
        return percentiles(t, overhead: overhead)
    }
    // Spec 079 CP6(b): CompositionCore v2 p99 benchmarks (uncontended single handle & concurrent write competition
    // against the SAME underlying TaipoUserDict). Every sample asserts decodeRequests.count == 1 FIRST, then !req.hints.isEmpty.
    let compUncontendedURL = dir.appendingPathComponent("comp-uncontended.json")
    let compProvider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
    guard let compGuarded = compProvider.openGuarded(url: compUncontendedURL, now: { Date(timeIntervalSince1970: t0) }),
          let compHandle = compGuarded.currentReadHandle(),
          let compCore = RustCompositionCoreFactory.make(
              settings: RustCompositionSettings(segmentPrefix: false, learning: true),
              memoryHandle: compHandle,
              applier: .hintBeforeDecode
          ) else {
        fatalError("CP6: failed to initialize CompositionCore for uncontended benchmark")
    }
    _ = try compGuarded.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: "權力", language: .zh, newWord: nil, persist: false)
    let compClock = compGuarded.readClock()

    func prepareUncontendedPause() {
        _ = compCore.handle(.cancel, clock: compClock)
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            _ = compCore.handle(.key(ch: ch, touch: nil), clock: compClock)
        }
    }
    for _ in 0..<warm {
        prepareUncontendedPause()
        let step = compCore.handle(.pause, clock: compClock)
        let reqs = step.effects.compactMap { fx -> RustCompositionDecodeRequest? in
            if case let .decode(r) = fx { return r }
            return nil
        }
        precondition(reqs.count == 1, "CP6 uncontended warmup: expected decodeRequests.count == 1, got \(reqs.count)")
        precondition(!reqs[0].hints.isEmpty, "CP6 uncontended warmup: expected non-empty hints")
    }
    var uncontendedSamples: [UInt64] = []
    uncontendedSamples.reserveCapacity(n)
    for _ in 0..<n {
        prepareUncontendedPause()
        let a = nowNs()
        let step = compCore.handle(.pause, clock: compClock)
        let b = nowNs()
        let reqs = step.effects.compactMap { fx -> RustCompositionDecodeRequest? in
            if case let .decode(r) = fx { return r }
            return nil
        }
        precondition(reqs.count == 1, "CP6 uncontended: expected decodeRequests.count == 1, got \(reqs.count)")
        precondition(!reqs[0].hints.isEmpty, "CP6 uncontended: expected non-empty hints")
        sink &+= reqs[0].hints.count
        uncontendedSamples.append(b - a)
    }
    let compUncontendedResult = percentiles(uncontendedSamples, overhead: overhead)
    compGuarded.close()

    // Concurrent write competition against the SAME underlying TaipoUserDict.
    let compConcurrentURL = dir.appendingPathComponent("comp-concurrent.json")
    let sharedDict = try TaipoUserDict.openWithClock(path: compConcurrentURL.path, now: t0)
    _ = try sharedDict.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: "權力", language: .zh, persist: false, newWord: nil)
    let concurrentCore = TaipoCompositionCore(
        settings: CompositionSettings(segmentPrefix: false, learning: true),
        memory: sharedDict,
        applier: .hintBeforeDecode
    )
    final class WriterControl: @unchecked Sendable {
        private let lock = NSLock()
        private var stopFlag = false
        private var writes = 0
        func shouldStop() -> Bool { lock.withLock { stopFlag } }
        func stop() { lock.withLock { stopFlag = true } }
        func increment() { lock.withLock { writes += 1 } }
        func totalWrites() -> Int { lock.withLock { writes } }
    }
    let writerControl = WriterControl()
    let writerStarted = DispatchSemaphore(value: 0)
    let writerDone = DispatchSemaphore(value: 0)
    let writerThread = Thread {
        writerStarted.signal()
        var seq = 0
        while !writerControl.shouldStop() {
            let key = "w\(seq % 64)x"
            if case .recorded = try? sharedDict.record(keys: key, text: "詞彙", precedingText: "", persist: false, newWord: nil) {
                writerControl.increment()
            }
            seq &+= 1
        }
        writerDone.signal()
    }
    writerThread.start()
    writerStarted.wait()

    func prepareConcurrentPause() {
        _ = concurrentCore.handleWithLookup(event: .cancel, allowMemoryLookup: true)
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            _ = concurrentCore.handleWithLookup(event: .key(ch: ch, touch: nil), allowMemoryLookup: true)
        }
    }
    for _ in 0..<warm {
        prepareConcurrentPause()
        let step = concurrentCore.handleWithLookup(event: .pause, allowMemoryLookup: true)
        let reqs = step.effects.compactMap { fx -> CompositionDecodeRequest? in
            if case let .decode(r) = fx { return r }
            return nil
        }
        precondition(reqs.count == 1, "CP6 concurrent warmup: expected decodeRequests.count == 1, got \(reqs.count)")
        precondition(!reqs[0].hints.isEmpty, "CP6 concurrent warmup: expected non-empty hints")
    }
    var concurrentSamples: [UInt64] = []
    concurrentSamples.reserveCapacity(n)
    let writesBeforeMeasure = writerControl.totalWrites()
    for _ in 0..<n {
        prepareConcurrentPause()
        let a = nowNs()
        let step = concurrentCore.handleWithLookup(event: .pause, allowMemoryLookup: true)
        let b = nowNs()
        let reqs = step.effects.compactMap { fx -> CompositionDecodeRequest? in
            if case let .decode(r) = fx { return r }
            return nil
        }
        precondition(reqs.count == 1, "CP6 concurrent: expected decodeRequests.count == 1, got \(reqs.count)")
        precondition(!reqs[0].hints.isEmpty, "CP6 concurrent: expected non-empty hints")
        sink &+= reqs[0].hints.count
        concurrentSamples.append(b - a)
    }
    let writesAfterMeasure = writerControl.totalWrites()
    writerControl.stop()
    writerDone.wait()
    let measuredWrites = writesAfterMeasure - writesBeforeMeasure
    precondition(measuredWrites > 0, "CP6 concurrent: background writer must perform successful writes during measurement")
    let compConcurrentResult = percentiles(concurrentSamples, overhead: overhead)

    let results: [String: Any] = [
        "timer_overhead_ns": overhead,
        "rust_userdict_lookup_text": measure { i in if rdict.lookupText(keys: queryKeys[i], precedingText: "") != nil { sink += 1 } },
        "rust_userdict_best_match_record": measure { i in if rdict.bestMatch(keys: queryKeys[i], precedingText: "我想") != nil { sink += 1 } },
        "swift_userdict_best_match": measure { i in if sdict.bestMatch(keys: queryKeys[i], precedingText: "") != nil { sink += 1 } },
        "rust_hsb_compensated_point": measure { i in sink &+= Int(rcal.compensatedPoint(x: points[i].0, y: points[i].1, layout: layout, isSecureInput: false).x) },
        "rust_hsb_top3": measure { i in sink &+= rcal.topCandidates(x: points[i].0, y: points[i].1, layout: layout, limit: 3).count },
        "rust_hsb_observe_tap": measure { i in if rcal.observeTap(rawX: points[i].0, rawY: points[i].1, keyIndex: points[i].2, layout: layout, isSecureInput: false) { sink += 1 } },
        "swift_two_zone_compensated_point": measure { i in sink &+= Int(scal.compensatedPoint(x: points[i].0, y: points[i].1, keyboardWidth: 420, unitKeyWidth: 38, keyHeight: 45).x) },
        "rust_version_call_empty": measure { _ in sink &+= taipoCoreFfiVersion().utf8.count },
        "rust_composition_handle_uncontended": compUncontendedResult,
        "rust_composition_handle_concurrent_write": compConcurrentResult,
        "rust_composition_concurrent_writer_ops": measuredWrites,
    ]
    emit(results.merging(["sink": sink, "entries": entryCount]) { a, _ in a })

default:
    FileHandle.standardError.write(Data("usage: taipo-core-ffi-bench latency | memory baseline|swift|rust\n".utf8))
    exit(2)
}
