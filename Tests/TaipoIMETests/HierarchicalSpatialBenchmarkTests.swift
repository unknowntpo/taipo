import Foundation
import TaipoIME
import Testing

// Spec 058: offline persona A/B benchmark — no calibration vs shipped two-zone vs HSB (3 levels, shipping
// candidate) vs HSB 4 levels (research, `Config.fourTierResearch`).
//
// Data hygiene:
// - Every method sees the SAME touch points and the same Backspace draws (common random numbers). Each tap
//   draws exactly 5 numbers, whatever the method does.
// - Online only: a method is updated after each tap from ITS OWN decoded key (self-label). A wrong key is
//   cancelled by Backspace with probability `backspaceRate`, otherwise it is confirmed with the wrong label.
//   The target still decides whether a wrong key can be cancelled (idealised error feedback); a right key is
//   never cancelled.
// - Seeds: every (experiment, run) gets its own seed from `SeedPlan`, and `SplitMix64` hashes the seed into
//   its start state, so runs and experiments never share a subsequence (SB20).
// - Gates use the development seed base. The frozen hold-out base runs once, opt-in (SB24).
// - The two-zone calibrator runs with its shipped `Config.default` and the fixed 420 pt key size.

private let width420: Double = 420.0
private let grid420: Double = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width420)
private let keys420: [KeyGeometry] = GboardZhuyinGeometry.makeKeys(keyboardWidth: width420)
private let layout420 = HSBKeyLayout(keys: keys420, gridWidth: grid420)
private let keyIndexByChar: [Character: Int] = Dictionary(uniqueKeysWithValues: keys420.enumerated().map { ($1.char, $0) })
/// Fixed 420 pt geometry: every key is 34 × 38 pt, column pitch 38 pt (SB20 asserts it).
private let unitKeyWidth420: Double = GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: width420)
private let keyHeight420: Double = GboardZhuyinGeometry.keyHeight
private let pitch420: Double = GboardZhuyinGeometry.columnPitch(forKeyboardWidth: width420)

private let runsPerPersona = 500
private let tapsPerRun = 300
private let backspaceRate = 0.8

// MARK: - Deterministic RNG and seed plan

/// SplitMix64 (Steele, Lea & Flood 2014) with a hashed start state, so seeds `s` and `s + 1` start at
/// unrelated points of the 2^64 Weyl sequence. (c0e6dc0 used `seed · γ + c` as the start state: seed `s + 1`
/// was seed `s` shifted by one output.)
struct SplitMix64 {
    static let gamma: UInt64 = 0x9E37_79B9_7F4A_7C15
    var state: UInt64

    static func mix(_ x: UInt64) -> UInt64 {
        var z = x
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    init(seed: UInt64) { state = Self.mix(seed &+ Self.gamma) }

    mutating func next() -> UInt64 {
        state &+= Self.gamma
        return Self.mix(state)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gaussian() -> Double {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

/// One seed per (base, experiment, run). Bases: development `1_000_000`, tuning `10_000_000`,
/// hold-out `20_000_000` (frozen in Spec 058 before it ran; SB24 only).
enum SeedPlan {
    static let developmentBase: UInt64 = 1_000_000
    static let tuningBase: UInt64 = 10_000_000
    static let holdoutBase: UInt64 = 20_000_000
    static let maxRuns: UInt64 = 10_000

    enum Experiment: UInt64, CaseIterable {
        case personaA, personaB, personaC, personaD, personaD2, personaE, stray, strayIsolation, secure, keyTier
    }

    static func seed(_ base: UInt64, _ e: Experiment, run: Int) -> UInt64 {
        precondition(run >= 0 && UInt64(run) < maxRuns)
        return base + e.rawValue * maxRuns + UInt64(run)
    }
}

// MARK: - Key stream weighted by real Zhuyin key frequency (zh.tsv)

/// Words from the bundled lexicon, as 41-key index sequences, with cumulative frequency for sampling.
private let lexiconWords: (words: [[Int]], cumulative: [Double]) = {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/TaipoCore/Resources/zh.tsv")
    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    var rows: [([Int], Double)] = []
    for line in text.split(separator: "\n") {
        let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard cols.count >= 3, let freq = Double(cols[2]), freq > 0 else { continue }
        let idx = cols[0].compactMap { keyIndexByChar[$0] }   // tone-1 space is not a grid key
        guard !idx.isEmpty else { continue }
        rows.append((idx, freq))
    }
    rows.sort { $0.1 > $1.1 }
    let top = rows.prefix(4_000)
    var cum: [Double] = []
    var total = 0.0
    for r in top { total += r.1; cum.append(total) }
    return (top.map(\.0), cum)
}()

/// Returns `count` key indices plus the end positions of the words that fit completely.
private func keyStream(count: Int, rng: inout SplitMix64) -> (keys: [Int], completeWordEnds: [Int]) {
    var keys: [Int] = []
    var ends: [Int] = []
    let cum = lexiconWords.cumulative
    while keys.count < count {
        let target = rng.uniform() * cum.last!
        var lo = 0, hi = cum.count - 1
        while lo < hi { let mid = (lo + hi) / 2; if cum[mid] < target { lo = mid + 1 } else { hi = mid } }
        keys.append(contentsOf: lexiconWords.words[lo])
        if keys.count <= count { ends.append(keys.count) }   // the truncated last word is not counted
    }
    return (Array(keys.prefix(count)), ends)
}

// MARK: - Personas (offsets in pt, from the 2026-12-15 Touch Profile JSONs and Azenkot & Zhai 2012)

struct Persona: Sendable {
    let name: String
    let sigmaX: Double
    let sigmaY: Double
    /// Systematic offset in pt for key index `i` at tap number `t`.
    let bias: @Sendable (_ i: Int, _ t: Int) -> (dx: Double, dy: Double)
}

private let personaA = Persona(name: "A 雙手拇指按列偏下", sigmaX: 6.5, sigmaY: 7.5) { i, _ in
    let dy = [4.8, 10.8, 9.9, -4.3][layout420.keys[i].slot.row]
    return (1.5, dy)
}

private let personaB = Persona(name: "B iPhone Air 單鍵偏移", sigmaX: 6.5, sigmaY: 6.5) { i, _ in
    switch keys420[i].char {
    case "d": return (-10.2, 0)
    case "i": return (9.5, 6.5)
    default: return (-2.1, -0.4)
    }
}

/// One-hand right thumb: far-left keys drift right and down, near-right keys drift left and up.
private func oneThumbArc(_ i: Int) -> (dx: Double, dy: Double) {
    let f = keys420[i].frame
    let u = f.midX / grid420                                  // 0 = left edge, 1 = right edge
    let v = Double(layout420.keys[i].slot.row) / 3.0           // 0 = top row, 1 = bottom row
    let far = 0.5 * (1 - u) + 0.5 * (1 - v)                     // 1 = far from a bottom-right thumb
    return (dx: -5.0 + 14.0 * (1 - u), dy: -6.0 + 15.0 * far)
}

private let personaC = Persona(name: "C 單手右拇指弧形", sigmaX: 6.5, sigmaY: 7.0) { i, _ in oneThumbArc(i) }
private let personaD = Persona(name: "D 看鍵精準 σ2.5", sigmaX: 2.5, sigmaY: 2.5) { _, _ in (0, 0) }
private let personaD2 = Persona(name: "D2 零偏移 σ6.5", sigmaX: 6.5, sigmaY: 6.5) { _, _ in (0, 0) }
private let switchAt = 150
private let personaE = Persona(name: "E 雙手→單手（第 150 擊）", sigmaX: 6.5, sigmaY: 7.0) { i, t in
    t < switchAt ? personaA.bias(i, t) : oneThumbArc(i)
}

// MARK: - Simulation

enum Method: Int, CaseIterable {
    case none, twoZone, hsb, hsb4
    var label: String { ["無校準", "2 區", "HSB 3 層", "HSB 4 層(研究)"][rawValue] }
}

struct RunResult: Sendable {
    /// errors[method][tap] = 1 if decoded key != intended key.
    var errors: [[UInt8]]
    var wordCorrect: [Int]   // per method, complete words only
    var wordTotal: Int
    /// Final state of the 3-level HSB (shipping candidate).
    var hsb: HierarchicalSpatialCalibrator
    /// 3-level HSB state at the end of tap `captureAt` (1-based), if requested.
    var captured: HierarchicalSpatialCalibrator?
    var distances: [Double]
    var targets: [Int]
    /// 3-level HSB fate of stray hits: [rejected by the outlier gate, cancelled by Backspace, entered with a
    /// wrong label, entered with the right label].
    var strayFate: [Int]
}

/// SB25/SB31 keyboard-close models for the 3-level HSB (the other methods never reload).
enum ReloadMode: Sendable, Equatable {
    /// The keyboard is rebuilt in the same process every `every` taps: the next model starts from
    /// `HierarchicalSpatialSessionCache.restoredSnapshot` (the shipped path). Disk is written by the cache's batch
    /// rule (every 20 new confirmations), never on close.
    case sameProcess(every: Int)
    /// The process ends after every `every` taps: the cache and its batch counter are lost and the next model
    /// reads disk only (same batch rule, so a session shorter than 20 confirmations never writes).
    case processKill(every: Int)
    /// The Phase 1.6 diagnostic: every close writes `persistedData()` and the next model reads it back.
    case forcedWrite(every: Int)

    var every: Int {
        switch self {
        case .sameProcess(let n), .processKill(let n), .forcedWrite(let n): return n
        }
    }
}

private func simulate(
    persona: Persona,
    seed: UInt64,
    taps: Int = tapsPerRun,
    config: HierarchicalSpatialCalibrator.Config = .default,
    researchConfig: HierarchicalSpatialCalibrator.Config = .fourTierResearch,
    outlierRate: Double = 0.0,
    strayAt: Int? = nil,
    captureAt: Int? = nil,
    reload: ReloadMode? = nil
) -> RunResult {
    var rng = SplitMix64(seed: seed)
    let stream = keyStream(count: taps, rng: &rng)
    var twoZone = TouchOffsetCalibrator()
    var hsb = HierarchicalSpatialCalibrator(config: config)
    var hsb4 = HierarchicalSpatialCalibrator(config: researchConfig)
    var errors = Array(repeating: [UInt8](repeating: 0, count: taps), count: Method.allCases.count)
    var distances: [Double] = []
    var strayFate = [0, 0, 0, 0]
    var captured: HierarchicalSpatialCalibrator?
    var cache = HierarchicalSpatialSessionCache()
    var disk = HierarchicalSpatialCalibrator.Snapshot.empty
    /// The shipped batch rule: copy confirmed state into the cache, write disk every 20 new confirmations.
    func noteConfirmed(_ confirmed: Bool) {
        guard let reload else { return }
        if case .forcedWrite = reload { return }
        if cache.record(hsb, generation: 0, newConfirmations: confirmed ? 1 : 0) {
            disk = .decode(try! hsb.persistedData(), config: config)
            cache.markWritten()
        }
    }

    func hit(_ p: (x: Double, y: Double)) -> Int {
        let k = InvisibleTouchResolver.geometricKey(atX: p.x, y: p.y, keys: keys420)!
        return keyIndexByChar[k.char]!
    }

    for t in 0..<taps {
        let target = stream.keys[t]
        let f = keys420[target].frame
        let b = persona.bias(target, t)
        var x = f.midX + b.dx + persona.sigmaX * rng.gaussian()
        var y = f.midY + b.dy + persona.sigmaY * rng.gaussian()
        let backspaceDraw = rng.uniform()
        let outlierDraw = rng.uniform()
        let angle = rng.uniform() * 2 * .pi
        let isStray = outlierDraw < outlierRate || strayAt == t
        if isStray {                                         // stray 50 pt hit in a random direction
            x = f.midX + 50 * cos(angle)
            y = f.midY + 50 * sin(angle)
        }
        distances.append(((x - f.midX) * (x - f.midX) + (y - f.midY) * (y - f.midY)).squareRoot())
        let wrongIsKept = backspaceDraw >= backspaceRate

        // 1. No calibration.
        errors[Method.none.rawValue][t] = hit((x, y)) == target ? 0 : 1

        // 2. Shipped two-zone calibrator, fixed key size (every key is 34 × 38 pt).
        let p2 = twoZone.compensatedPoint(x: x, y: y, keyboardWidth: grid420, unitKeyWidth: unitKeyWidth420,
                                          keyHeight: keyHeight420)
        let k2 = hit(p2)
        errors[Method.twoZone.rawValue][t] = k2 == target ? 0 : 1
        let c2 = keys420[k2].frame
        twoZone.recordTap(.init(rawX: x, rawY: y, keyCenterX: c2.midX, keyCenterY: c2.midY,
                                keyboardWidth: grid420, unitKeyWidth: unitKeyWidth420, keyHeight: keyHeight420))
        if k2 != target && !wrongIsKept { twoZone.cancelPendingTap() }

        // 3. HSB 3 levels, self-labelled exactly like the two-zone calibrator.
        let k3 = hit(hsb.compensatedPoint(x: x, y: y, layout: layout420, isSecureInput: false))
        errors[Method.hsb.rawValue][t] = k3 == target ? 0 : 1
        let obs3 = hsb.observation(rawX: x, rawY: y, keyIndex: k3, layout: layout420, isSecureInput: false)
        noteConfirmed(hsb.recordTap(obs3, isSecureInput: false))
        if k3 != target && !wrongIsKept { hsb.cancelPendingTap() }
        if isStray {
            if obs3 == nil { strayFate[0] += 1 }
            else if k3 != target && !wrongIsKept { strayFate[1] += 1 }
            else if k3 != target { strayFate[2] += 1 }
            else { strayFate[3] += 1 }
        }

        // 4. HSB 4 levels (research comparison), self-labelled.
        let k4 = hit(hsb4.compensatedPoint(x: x, y: y, layout: layout420, isSecureInput: false))
        errors[Method.hsb4.rawValue][t] = k4 == target ? 0 : 1
        hsb4.recordTap(hsb4.observation(rawX: x, rawY: y, keyIndex: k4, layout: layout420, isSecureInput: false),
                       isSecureInput: false)
        if k4 != target && !wrongIsKept { hsb4.cancelPendingTap() }

        if captureAt == t + 1 { captured = hsb }
        // SB25/SB31 diagnostic: the keyboard closes every `reload.every` taps and confirms its staged tap.
        if let reload, (t + 1) % reload.every == 0 {
            noteConfirmed(hsb.confirmPendingTap(isSecureInput: false))
            let start: HierarchicalSpatialCalibrator.Snapshot
            switch reload {
            case .sameProcess:
                start = cache.restoredSnapshot(disk: disk, generation: 0, config: config)
            case .processKill:
                cache = HierarchicalSpatialSessionCache()
                start = disk
            case .forcedWrite:
                start = .decode(try! hsb.persistedData(), config: config)
            }
            hsb = HierarchicalSpatialCalibrator(snapshot: start, config: config)
        }
    }
    twoZone.confirmPendingTap()
    hsb.confirmPendingTap(isSecureInput: false)

    var wordCorrect = Array(repeating: 0, count: Method.allCases.count)
    var start = 0
    for end in stream.completeWordEnds {
        for m in Method.allCases where !errors[m.rawValue][start..<end].contains(1) { wordCorrect[m.rawValue] += 1 }
        start = end
    }
    return RunResult(errors: errors, wordCorrect: wordCorrect, wordTotal: stream.completeWordEnds.count, hsb: hsb,
                     captured: captured, distances: distances, targets: stream.keys, strayFate: strayFate)
}

/// Runs `body(run)` for `0..<runs` on all cores and returns the results in run order.
private final class RunBox<T>: @unchecked Sendable {
    var items: [T?]
    let lock = NSLock()
    init(_ n: Int) { items = Array(repeating: nil, count: n) }
}

private func parallelRuns<T: Sendable>(_ runs: Int, _ body: @Sendable (Int) -> T) -> [T] {
    let box = RunBox<T>(runs)
    DispatchQueue.concurrentPerform(iterations: runs) { r in
        let v = body(r)
        box.lock.lock(); box.items[r] = v; box.lock.unlock()
    }
    return box.items.map { $0! }
}

// MARK: - Statistics

/// Per-run paired difference `a − b` (pp) over one explicit tap window (1-based, inclusive).
struct Paired {
    let a: Method
    let b: Method
    let window: ClosedRange<Int>
    let perRun: [Double]
    /// Pooled error-rate difference over all runs of the window (pp).
    let pooled: Double
    var mean: Double { perRun.reduce(0, +) / Double(perRun.count) }
    var sd: Double {
        let m = mean
        return (perRun.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(max(perRun.count - 1, 1))).squareRoot()
    }
    /// 95% confidence half-width of the mean, `1.96 · sd / √runs`.
    var halfWidth: Double { 1.96 * sd / Double(perRun.count).squareRoot() }
    var wins: Int { perRun.filter { $0 < 0 }.count }
    var losses: Int { perRun.filter { $0 > 0 }.count }
    var ties: Int { perRun.count - wins - losses }
    func quantile(_ q: Double) -> Double { quantileOf(perRun, q) }
}

func quantileOf(_ values: [Double], _ q: Double) -> Double {
    let s = values.sorted()
    guard !s.isEmpty else { return .nan }
    return s[min(Int((Double(s.count - 1) * q).rounded()), s.count - 1)]
}

private func errorsIn(_ run: RunResult, _ m: Method, _ w: ClosedRange<Int>) -> Int {
    run.errors[m.rawValue][(w.lowerBound - 1)...(w.upperBound - 1)].reduce(0) { $0 + Int($1) }
}

private func rate(_ results: [RunResult], _ m: Method, _ w: ClosedRange<Int>) -> Double {
    100.0 * Double(results.reduce(0) { $0 + errorsIn($1, m, w) }) / Double(results.count * w.count)
}

/// Paired comparison on the window passed in. Also checks that the mean of the per-run differences equals
/// the pooled rate difference of that same window (every run has the same number of taps in it).
private func paired(_ results: [RunResult], _ a: Method, _ b: Method, window w: ClosedRange<Int>) -> Paired {
    let perRun = results.map { 100.0 * Double(errorsIn($0, a, w) - errorsIn($0, b, w)) / Double(w.count) }
    let p = Paired(a: a, b: b, window: w, perRun: perRun, pooled: rate(results, a, w) - rate(results, b, w))
    #expect(abs(p.mean - p.pooled) < 1e-9, "per-run mean equals pooled difference for window \(w)")
    return p
}

private func describe(_ p: Paired) -> String {
    String(format: "第 %d–%d 擊 %@−%@：平均 %+.3f ± %.3f pp（95%% CI [%+.3f, %+.3f]），每輪分位數 p5/p50/p95 %+.2f/%+.2f/%+.2f，勝/平/負 %d/%d/%d（共 %d 輪）",
           p.window.lowerBound, p.window.upperBound, p.a.label, p.b.label, p.mean, p.halfWidth,
           p.mean - p.halfWidth, p.mean + p.halfWidth, p.quantile(0.05), p.quantile(0.5), p.quantile(0.95),
           p.wins, p.ties, p.losses, p.perRun.count)
}

/// Error rate (%) per method on taps 51–300 whose intended key is in `keys`, plus the paired ratio-estimator
/// 95% half-width of `a − b`.
private func focus(_ results: [RunResult], keys: Set<Character>, a: Method, b: Method)
    -> (rates: [Double], diff: Double, halfWidth: Double, taps: Int) {
    var n = Array(repeating: 0, count: results.count)
    var e = Array(repeating: Array(repeating: 0, count: Method.allCases.count), count: results.count)
    for (r, run) in results.enumerated() {
        for t in 50..<run.targets.count where keys.contains(keys420[run.targets[t]].char) {
            n[r] += 1
            for m in Method.allCases { e[r][m.rawValue] += Int(run.errors[m.rawValue][t]) }
        }
    }
    let total = n.reduce(0, +)
    let rates = Method.allCases.map { m in 100.0 * Double(e.reduce(0) { $0 + $1[m.rawValue] }) / Double(max(total, 1)) }
    let diff = rates[a.rawValue] - rates[b.rawValue]
    let resid = results.indices.map { r in 100.0 * Double(e[r][a.rawValue] - e[r][b.rawValue]) - diff * Double(n[r]) }
    let meanN = Double(total) / Double(results.count)
    let sd = (resid.map { $0 * $0 }.reduce(0, +) / Double(max(results.count - 1, 1))).squareRoot()
    return (rates, diff, 1.96 * sd / (meanN * Double(results.count).squareRoot()), total)
}

private func pct(_ v: Double) -> String { String(format: "%6.3f%%", v) }

private func runPersona(_ persona: Persona, _ e: SeedPlan.Experiment, base: UInt64, runs: Int = runsPerPersona,
                        config: HierarchicalSpatialCalibrator.Config = .default) -> [RunResult] {
    parallelRuns(runs) { r in simulate(persona: persona, seed: SeedPlan.seed(base, e, run: r), config: config) }
}

private func rateLines(_ name: String, _ results: [RunResult], windows: [ClosedRange<Int>]) -> [String] {
    var out: [String] = []
    let d = results.flatMap(\.distances).sorted()
    out.append("── Persona \(name)（\(results.count) 輪 × \(results[0].errors[0].count) 擊；落點距中心 median \(String(format: "%.1f", d[d.count / 2])) pt / p90 \(String(format: "%.1f", d[Int(Double(d.count) * 0.9)])) pt）")
    out.append("   擊數窗      " + Method.allCases.map(\.label).joined(separator: " / "))
    for w in windows {
        out.append("   \(String(format: "%3d–%-3d", w.lowerBound, w.upperBound))    " + Method.allCases.map { pct(rate(results, $0, w)) }.joined(separator: "  "))
    }
    let words = results.reduce(0) { $0 + $1.wordTotal }
    let acc = Method.allCases.map { m in 100.0 * Double(results.reduce(0) { $0 + $1.wordCorrect[m.rawValue] }) / Double(words) }
    out.append("   完整詞正確率（不含被截短的最後一詞，非句子解碼）：" + Method.allCases.map { "\($0.label) \(pct(acc[$0.rawValue]))" }.joined(separator: "  "))
    return out
}

// MARK: - Frozen gates (Spec 058 Acceptance). Each returns its paired comparisons for the hold-out report.

private let standardWindows: [ClosedRange<Int>] = [1...20, 50...200, 201...300, 1...300]
/// Non-inferiority margin against a baseline, in percentage points.
private let nonInferiorityPP = 0.15
/// Zero-offset regression budget over no calibration, in percentage points (point estimate).
private let zeroRegressionPP = 0.10

private func gateA(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    let rs = runPersona(personaA, .personaA, base: base)
    out += rateLines(personaA.name, rs, windows: standardWindows)
    let steady = 201...300, warm = 50...200, cold = 1...20
    for p in [paired(rs, .hsb, .twoZone, window: steady), paired(rs, .hsb, .none, window: steady),
              paired(rs, .hsb, .twoZone, window: warm), paired(rs, .hsb, .twoZone, window: 1...300),
              paired(rs, .hsb, .hsb4, window: steady)] { out.append("   " + describe(p)) }
    #expect(rate(rs, .hsb, steady) < rate(rs, .none, steady) * 0.5)
    #expect(rate(rs, .hsb, steady) < rate(rs, .twoZone, steady))
    #expect(rate(rs, .hsb, warm) < rate(rs, .twoZone, warm))
    #expect(rate(rs, .hsb, cold) <= rate(rs, .none, cold) + 0.5)
}

private func gateB(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    let rs = runPersona(personaB, .personaB, base: base)
    out += rateLines(personaB.name, rs, windows: standardWindows)
    for p in [paired(rs, .hsb, .none, window: 1...300), paired(rs, .hsb, .twoZone, window: 1...300)] { out.append("   " + describe(p)) }
    for (a, b) in [(Method.hsb, Method.none), (.hsb, .twoZone), (.hsb4, .none), (.twoZone, .none)] {
        let f = focus(rs, keys: ["d", "i"], a: a, b: b)
        out.append(String(format: "   d/i 鍵（第 51–300 擊，共 %d 擊）%@−%@：%+.3f ± %.3f pp", f.taps, a.label, b.label, f.diff, f.halfWidth))
    }
    let f = focus(rs, keys: ["d", "i"], a: .hsb, b: .none)
    out.append("   d/i 鍵錯鍵率：" + Method.allCases.map { "\($0.label) \(pct(f.rates[$0.rawValue]))" }.joined(separator: "  "))
    #expect(rate(rs, .hsb, 1...300) <= rate(rs, .none, 1...300) + nonInferiorityPP)
    #expect(rate(rs, .hsb, 1...300) <= rate(rs, .twoZone, 1...300) + nonInferiorityPP)
}

private func gateC(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    let rs = runPersona(personaC, .personaC, base: base)
    out += rateLines(personaC.name, rs, windows: standardWindows)
    for p in [paired(rs, .hsb, .twoZone, window: 201...300), paired(rs, .hsb, .twoZone, window: 1...300),
              paired(rs, .hsb, .none, window: 201...300)] { out.append("   " + describe(p)) }
    #expect(rate(rs, .hsb, 201...300) < rate(rs, .none, 201...300) * 0.6)
    #expect(rate(rs, .hsb, 1...300) <= rate(rs, .twoZone, 1...300) + nonInferiorityPP)
}

private func gateD(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    for (p, e) in [(personaD, SeedPlan.Experiment.personaD), (personaD2, .personaD2)] {
        let rs = runPersona(p, e, base: base)
        out += rateLines(p.name, rs, windows: standardWindows)
        for w in standardWindows {
            let d = paired(rs, .hsb, .none, window: w)
            out.append("   " + describe(d))
            // D: every window. D2: 1–300, 50–200 and 201–300 (frozen 2026-12-16); the 1–20 cold-start window
            // is printed with its CI only and is a documented known regression (Spec 058 SB14).
            if p.name == personaD.name || w != 1...20 {
                #expect(d.mean <= zeroRegressionPP, "\(p.name) window \(w): \(d.mean) pp")
            }
        }
        out.append("   " + describe(paired(rs, .twoZone, .none, window: 50...200)))
    }
}

private func gateE(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    let windows: [ClosedRange<Int>] = [101...150, 151...180, 151...210, 151...250, 251...300]
    let rs = runPersona(personaE, .personaE, base: base)
    out += rateLines(personaE.name, rs, windows: windows)
    for p in [paired(rs, .hsb, .twoZone, window: 151...250), paired(rs, .hsb, .twoZone, window: 251...300),
              paired(rs, .hsb, .none, window: 151...250), paired(rs, .hsb, .twoZone, window: 151...180)] {
        out.append("   " + describe(p))
    }
    #expect(rate(rs, .hsb, 151...250) < rate(rs, .none, 151...250) * 0.7)
    #expect(rate(rs, .hsb, 151...250) <= rate(rs, .twoZone, 151...250) + nonInferiorityPP)
    #expect(rate(rs, .hsb, 251...300) <= rate(rs, .twoZone, 251...300) + nonInferiorityPP)
}

/// Largest per-axis offset difference over all 41 keys, in pt.
private func maxKeyDifference(_ a: HierarchicalSpatialCalibrator, _ b: HierarchicalSpatialCalibrator) -> Double {
    var worst = 0.0
    for key in layout420.keys {
        let p = a.keyOffset(signature: layout420.signature, slot: key.slot)
        let q = b.keyOffset(signature: layout420.signature, slot: key.slot)
        worst = max(worst, abs(p.dx - q.dx) * key.frame.width, abs(p.dy - q.dy) * key.frame.height)
    }
    return worst
}

private func row2Dy(_ c: HierarchicalSpatialCalibrator) -> Double {
    c.rowOffset(signature: layout420.signature, row: 1, zone: .left).dy * keyHeight420
}

private func gateStray(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    struct Pair: Sendable { let clean: HierarchicalSpatialCalibrator; let noisy: RunResult }
    let pairs = parallelRuns(runsPerPersona) { r -> Pair in
        let seed = SeedPlan.seed(base, .stray, run: r)
        return Pair(clean: simulate(persona: personaA, seed: seed).hsb,
                    noisy: simulate(persona: personaA, seed: seed, outlierRate: 0.10))
    }
    var fate = [0, 0, 0, 0]
    for p in pairs { for j in 0..<4 { fate[j] += p.noisy.strayFate[j] } }
    let worst = pairs.map { maxKeyDifference($0.clean, $0.noisy.hsb) }
    let signed = pairs.map { row2Dy($0.noisy.hsb) - row2Dy($0.clean) }
    let absDiff = signed.map(abs)
    let lowRow2 = pairs.filter { row2Dy($0.noisy.hsb) <= 3.0 }.count
    let meanShift = signed.reduce(0, +) / Double(signed.count)
    out.append("── SB16 離群壓測：Persona A，\(pairs.count) 組乾淨／10% 50 pt 亂按配對")
    out.append("   亂按去向（HSB 3 層）：離群門檻拒絕 \(fate[0])、Backspace 取消 \(fate[1])、帶錯標籤進入 \(fate[2])、標籤正確進入 \(fate[3])")
    out.append(String(format: "   41 鍵最大差（pt）p50/p95/p99/max %.2f/%.2f/%.2f/%.2f", quantileOf(worst, 0.5), quantileOf(worst, 0.95), quantileOf(worst, 0.99), worst.max()!))
    out.append(String(format: "   第 2 列左半區 dy 差 |亂按−乾淨|（pt）p50/p95/p99/max %.2f/%.2f/%.2f/%.2f；平均有號偏移 %+.3f pt；亂按後 ≤ 3 pt 的輪 %d/%d",
                 quantileOf(absDiff, 0.5), quantileOf(absDiff, 0.95), quantileOf(absDiff, 0.99), absDiff.max()!, meanShift, lowRow2, pairs.count))
    #expect(quantileOf(absDiff, 0.95) < 2.5)
    #expect(quantileOf(worst, 0.95) < 4.0)
    #expect(abs(meanShift) < 1.0)
    #expect(Double(lowRow2) <= 0.05 * Double(pairs.count))
    #expect(fate[2] * 4 < fate[0] + fate[1])
}

/// SB23: a fixed history with exactly ONE tap (index 150, 0-based) replaced by a 50 pt stray hit.
private func gateStrayIsolation(base: UInt64) {
    var out: [String] = []
    defer { print(out.joined(separator: "\n")) }
    struct Pair: Sendable { let clean: RunResult; let stray: RunResult; let fate: [Int] }
    let strayTap = 150
    let pairs = parallelRuns(runsPerPersona) { r -> Pair in
        let seed = SeedPlan.seed(base, .strayIsolation, run: r)
        let clean = simulate(persona: personaA, seed: seed, captureAt: strayTap + 2)
        let stray = simulate(persona: personaA, seed: seed, strayAt: strayTap, captureAt: strayTap + 2)
        return Pair(clean: clean, stray: stray, fate: stray.strayFate)
    }
    var fate = [0, 0, 0, 0]
    for p in pairs { for j in 0..<4 { fate[j] += p.fate[j] } }
    // Immediate effect: state after tap 152, when the only difference is whether tap 151 entered.
    let immediate = pairs.map { maxKeyDifference($0.clean.captured!, $0.stray.captured!) }
    let late = pairs.map { maxKeyDifference($0.clean.hsb, $0.stray.hsb) }
    let after = (strayTap + 2)...tapsPerRun
    let perRun = pairs.map { 100.0 * Double(errorsIn($0.stray, .hsb, after) - errorsIn($0.clean, .hsb, after)) / Double(after.count) }
    let mean = perRun.reduce(0, +) / Double(perRun.count)
    let sd = (perRun.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(perRun.count - 1)).squareRoot()
    let changed = perRun.filter { $0 != 0 }.count
    out.append("── SB23 單一亂按隔離：Persona A，\(pairs.count) 組，第 \(strayTap + 1) 擊換成 50 pt 亂按，其他落點相同")
    out.append("   亂按去向（HSB 3 層）：離群門檻拒絕 \(fate[0])、Backspace 取消 \(fate[1])、帶錯標籤進入 \(fate[2])、標籤正確進入 \(fate[3])")
    out.append(String(format: "   第 %d 擊後 41 鍵最大差（pt）p50/p95/p99/max %.2f/%.2f/%.2f/%.2f", strayTap + 2, quantileOf(immediate, 0.5), quantileOf(immediate, 0.95), quantileOf(immediate, 0.99), immediate.max()!))
    out.append(String(format: "   第 300 擊後 41 鍵最大差（pt）p50/p95/p99/max %.2f/%.2f/%.2f/%.2f", quantileOf(late, 0.5), quantileOf(late, 0.95), quantileOf(late, 0.99), late.max()!))
    out.append(String(format: "   第 %d–300 擊 HSB 錯鍵率（亂按−乾淨）：平均 %+.3f ± %.3f pp，錯鍵數有變的輪 %d/%d",
                 strayTap + 2, mean, 1.96 * sd / Double(perRun.count).squareRoot(), changed, perRun.count))
    #expect(quantileOf(immediate, 0.95) < 3.0)
    #expect(immediate.max()! < 6.0)
    #expect(quantileOf(late, 0.95) < 1.0)
    #expect(mean <= 0.05)
}

// MARK: - Tests

@Test("SB11: Persona A (rows biased down, row 4 up) — HSB beats no calibration and the two-zone calibrator")
func sb11PersonaA() { gateA(base: SeedPlan.developmentBase) }

@Test("SB12: Persona B (iPhone Air, key-level d/i offsets) — HSB is non-inferior to both baselines")
func sb12PersonaB() { gateB(base: SeedPlan.developmentBase) }

@Test("SB13: Persona C (one-hand right thumb arc) — HSB beats no calibration and is non-inferior to two-zone")
func sb13PersonaC() { gateC(base: SeedPlan.developmentBase) }

@Test("SB14: Persona D and D2 (zero-mean taps) — HSB adds at most 0.1 pp error over no calibration in its gated windows")
func sb14ZeroRegression() { gateD(base: SeedPlan.developmentBase) }

@Test("SB15: Persona E (two thumbs → one right thumb at tap 150) — HSB recovers within 100 taps, non-inferior to two-zone")
func sb15PostureSwitch() { gateE(base: SeedPlan.developmentBase) }

@Test("SB16: 10% stray 50 pt hits — paired quantiles and mean shift of HSB offsets stay bounded (500 pairs)")
func sb16OutlierRobustness() { gateStray(base: SeedPlan.developmentBase) }

@Test("SB23: one stray 50 pt hit in a fixed history barely moves HSB and does not raise later errors")
func sb23SingleStrayIsolation() { gateStrayIsolation(base: SeedPlan.developmentBase) }

@Test("SB17: Secure Input taps never change HSB state inside a full simulated run")
func sb17SecureRun() {
    var hsb = HierarchicalSpatialCalibrator()
    var rng = SplitMix64(seed: SeedPlan.seed(SeedPlan.developmentBase, .secure, run: 0))
    let stream = keyStream(count: 200, rng: &rng)
    for target in stream.keys {
        let f = keys420[target].frame
        let x = f.midX + 1.5 + 6 * rng.gaussian(), y = f.midY + 10 + 7 * rng.gaussian()
        let p = hsb.compensatedPoint(x: x, y: y, layout: layout420, isSecureInput: true)
        #expect(p == (x: x, y: y))
        hsb.recordTap(hsb.observation(rawX: x, rawY: y, keyIndex: target, layout: layout420, isSecureInput: true), isSecureInput: true)
    }
    hsb.confirmPendingTap(isSecureInput: true)
    #expect(hsb.snapshot == .empty)
}

/// The c0e6dc0 start state, kept only to prove SB20 catches the overlap.
private func legacyOutputs(seed: UInt64, count: Int) -> [UInt64] {
    var state = seed &* SplitMix64.gamma &+ 0x1234_5678
    return (0..<count).map { _ in state &+= SplitMix64.gamma; return SplitMix64.mix(state) }
}

private func outputs(seed: UInt64, count: Int) -> [UInt64] {
    var rng = SplitMix64(seed: seed)
    return (0..<count).map { _ in rng.next() }
}

@Test("SB20: simulator hygiene — adjacent seeds share none of their first 2,400 outputs; fixed 34 × 38 pt key geometry")
func sb20SimulatorHygiene() {
    // The old start state fails this check: seed s + 1 repeats seed s shifted by one output.
    #expect(Set(legacyOutputs(seed: 50_000, count: 2_400)).intersection(legacyOutputs(seed: 50_001, count: 2_400)).count > 2_000)

    // Every seed any gate uses, at the boundaries of each experiment block and base, plus adjacent pairs.
    var seeds: [UInt64] = []
    for base in [SeedPlan.developmentBase, SeedPlan.tuningBase, SeedPlan.holdoutBase] {
        for e in SeedPlan.Experiment.allCases {
            for r in [0, 1, 2, runsPerPersona - 2, runsPerPersona - 1] { seeds.append(SeedPlan.seed(base, e, run: r)) }
        }
    }
    var seen = Set<UInt64>()
    var total = 0
    for s in seeds {
        let o = outputs(seed: s, count: 2_400)
        total += o.count
        seen.formUnion(o)
    }
    #expect(seen.count == total, "no output repeats across \(seeds.count) seeds × 2,400")
    for s: UInt64 in [50_000, 1_000_000, 20_000_000] {
        #expect(Set(outputs(seed: s, count: 2_400)).isDisjoint(with: outputs(seed: s + 1, count: 2_400)))
    }
    // The 1,500-tap diagnostic uses up to about 12,000 outputs per run.
    #expect(Set(outputs(seed: 10_000_000, count: 12_000)).isDisjoint(with: outputs(seed: 10_000_001, count: 12_000)))
    // Seed plan never maps two (experiment, run) pairs to one seed.
    let all = SeedPlan.Experiment.allCases.flatMap { e in (0..<runsPerPersona).map { SeedPlan.seed(SeedPlan.holdoutBase, e, run: $0) } }
    #expect(Set(all).count == all.count)

    // Fixed geometry used by the two-zone control: all 41 keys 34 × 38 pt, column pitch 38 pt.
    #expect(keys420.count == 41)
    #expect(abs(unitKeyWidth420 - 34.0) < 1e-9 && keyHeight420 == 38.0 && abs(pitch420 - 38.0) < 1e-9)
    #expect(keys420.allSatisfy { abs($0.frame.width - unitKeyWidth420) < 1e-9 && abs($0.frame.height - keyHeight420) < 1e-9 })
}

/// SB24: the frozen hold-out run (seeds `SeedPlan.holdoutBase`, 500 runs × 300 taps). Opt-in with
/// `HSB_HOLDOUT=1`; run once after the parameters and gates were frozen in Spec 058.
@Test("SB24: frozen hold-out run of every gate (opt-in)", .enabled(if: ProcessInfo.processInfo.environment["HSB_HOLDOUT"] == "1"))
func sb24FrozenHoldout() {
    print("════ SB24 保留集 base \(SeedPlan.holdoutBase)，每組 \(runsPerPersona) 輪 × \(tapsPerRun) 擊")
    gateA(base: SeedPlan.holdoutBase)
    gateB(base: SeedPlan.holdoutBase)
    gateC(base: SeedPlan.holdoutBase)
    gateD(base: SeedPlan.holdoutBase)
    gateE(base: SeedPlan.holdoutBase)
    gateStray(base: SeedPlan.holdoutBase)
    gateStrayIsolation(base: SeedPlan.holdoutBase)
}

/// Parameter sweep on TUNING seeds only. Disabled by default; run with `HSB_TUNE=1`.
@Test("HSB tuning sweep on tuning seeds (opt-in)", .enabled(if: ProcessInfo.processInfo.environment["HSB_TUNE"] == "1"))
func hsbTuningSweep() {
    // (kg, kz, kr, kk, Hg, Hz, Hr, Hk, perKey)
    let grid: [[Double]] = [
        [16, 10, 6, 16, 20, 20, 40, 150, 0],
        [16, 10, 10, 16, 20, 20, 30, 150, 0],
        [6, 6, 10, 16, 20, 20, 40, 150, 1],
    ]
    let probes: [(Persona, SeedPlan.Experiment, ClosedRange<Int>)] = [
        (personaA, .personaA, 1...300), (personaB, .personaB, 1...300), (personaC, .personaC, 1...300),
        (personaD2, .personaD2, 1...300), (personaE, .personaE, 151...250),
    ]
    for g in grid {
        let cfg = HierarchicalSpatialCalibrator.Config(
            globalPriorStrength: g[0], zonePriorStrength: g[1], rowPriorStrength: g[2], keyPriorStrength: g[3],
            globalHalfLife: g[4], zoneHalfLife: g[5], rowHalfLife: g[6], keyHalfLife: g[7], perKeyTier: g[8] == 1)
        var line = "k=\(g[0...3].map { Int($0) }) H=\(g[4...7].map { Int($0) }) perKey=\(g[8] == 1):"
        for (p, e, w) in probes {
            let rs = runPersona(p, e, base: SeedPlan.tuningBase, runs: 30, config: cfg)
            line += " \(p.name.prefix(2))=\(String(format: "%.2f", rate(rs, .hsb, w)))/2區 \(String(format: "%.2f", rate(rs, .twoZone, w)))"
        }
        print(line)
    }
}

/// Diagnostic: does the research key tier keep improving with more taps? Opt-in with `HSB_TUNE=1`.
@Test("HSB key-tier ceiling diagnostic (opt-in)", .enabled(if: ProcessInfo.processInfo.environment["HSB_TUNE"] == "1"))
func hsbKeyTierCeiling() {
    let d = layout420.keys[keyIndexByChar["d"]!]
    let research = HierarchicalSpatialCalibrator.Config.fourTierResearch
    for taps in [300, 1500] {
        var dx = 0.0, wk = 0.0
        var e = [0, 0, 0, 0], n = 0
        let runs = 30
        for r in 0..<runs {
            let run = simulate(persona: personaB, seed: SeedPlan.seed(SeedPlan.tuningBase, .keyTier, run: r), taps: taps,
                               config: research)
            dx += run.hsb.keyOffset(signature: layout420.signature, slot: d.slot).dx * d.frame.width
            wk += run.hsb.snapshot.tables[layout420.signature]?.keys["\(d.slot.row),\(d.slot.column)"]?.weight ?? 0
            for t in (taps - 250)..<taps where ["d", "i"].contains(keys420[run.targets[t]].char) {
                n += 1
                for m in Method.allCases { e[m.rawValue] += Int(run.errors[m.rawValue][t]) }
            }
        }
        let rates = e.map { 100.0 * Double($0) / Double(max(n, 1)) }
        print("taps=\(taps): 4 層 d 鍵 dx 估計 \(String(format: "%.2f", dx / Double(runs))) pt（真值 −10.2）、d 鍵權重 W \(String(format: "%.1f", wk / Double(runs)))、最後 250 擊 d/i 錯鍵率 " + Method.allCases.map { "\($0.label) \(pct(rates[$0.rawValue]))" }.joined(separator: " "))
    }
}

/// SB25/SB31 product consequence: the 3-level HSB when the keyboard closes every N taps, for the three close
/// models of `ReloadMode`, against the same seeds' continuous run. Development seeds. Opt-in with `HSB_RELOAD=1`.
/// Hard checks: the same-process rebuild stays within 0.05 pp of the continuous run on taps 201–300 (the cache
/// restores the exact confirmed state; only the close-time confirmation is one tap earlier), and for Persona A at N = 10 it beats the two-zone calibrator on taps 201–300 (paired 95%
/// CI upper bound < 0).
@Test("SB25 SB31 reload diagnostic: continuous vs same-process rebuild vs process end vs forced write every N taps (opt-in)",
      .enabled(if: ProcessInfo.processInfo.environment["HSB_RELOAD"] == "1"))
func sb25ReloadDiagnostic() {
    let probes: [(Persona, SeedPlan.Experiment)] = [(personaA, .personaA), (personaB, .personaB), (personaC, .personaC),
                                                    (personaD2, .personaD2)]
    let w = 201...300
    for (p, e) in probes {
        func run(_ mode: ReloadMode?) -> [RunResult] {
            parallelRuns(runsPerPersona) { r in
                simulate(persona: p, seed: SeedPlan.seed(SeedPlan.developmentBase, e, run: r), reload: mode)
            }
        }
        let continuous = run(nil)
        let c2 = paired(continuous, .hsb, .twoZone, window: w)
        print("\(p.name.prefix(2)) 第 201–300 擊／1–300 擊: 無校準 \(pct(rate(continuous, .none, w)))/\(pct(rate(continuous, .none, 1...300)))"
              + " 2 區 \(pct(rate(continuous, .twoZone, w)))/\(pct(rate(continuous, .twoZone, 1...300)))"
              + " HSB 連續 \(pct(rate(continuous, .hsb, w)))/\(pct(rate(continuous, .hsb, 1...300)))"
              + String(format: "（HSB−2 區 %+.3f ± %.3f pp）", c2.mean, c2.halfWidth))
        for n in [10, 20, 40] {
            var line = "   N=\(n):"
            for (label, mode) in [("同程序重建", ReloadMode.sameProcess(every: n)), ("程序終止", .processKill(every: n)),
                                  ("強制寫出", .forcedWrite(every: n))] {
                let rs = run(mode)
                let d = paired(rs, .hsb, .twoZone, window: w)
                line += " \(label) \(pct(rate(rs, .hsb, w)))/\(pct(rate(rs, .hsb, 1...300)))"
                    + String(format: "（HSB−2 區 %+.3f ± %.3f pp）", d.mean, d.halfWidth)
                if case .sameProcess = mode {
                    // Closing confirms the staged tap one tap earlier than the continuous run would, so the
                    // two differ by that one-tap lag only.
                    #expect(abs(rate(rs, .hsb, w) - rate(continuous, .hsb, w)) < 0.05,
                            "same-process rebuild stays within 0.05 pp of the continuous run (N=\(n), \(p.name))")
                    if n == 10 && e == .personaA {
                        #expect(d.mean + d.halfWidth < 0, "Persona A, N=10 same-process: HSB beats two-zone")
                    }
                }
            }
            print(line)
        }
    }
}
