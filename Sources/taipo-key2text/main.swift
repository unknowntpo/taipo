// Spec 043 Stage 0 & Spec 046: development CLI for the Key2Text model. Not installed into Taipo.app.
//   taipo-key2text eval <model dir> <cases.json> [units] [--beam 1..4] [--lp-alpha 0.6] [--space-fix|--no-space-fix] [--compute-units cpuOnly|cpuAndNeuralEngine]
//     Whole-sentence evaluation; prints numbers only (strict/loose exact, Top-K Oracle, English
//     retention, latency percentiles by length bucket, and memory). No sentence text is printed.
//   taipo-key2text eval-clauses <model dir> <cases.json> [...]
//     Clause-level evaluation: keeps Chinese+English together, splits only at punctuation.
//   taipo-key2text eval-pieces <model dir> <cases.json> [...]
//     Legacy fragment evaluation (each English segment and Chinese run converted separately).
//   taipo-key2text eval-pieces-zh <model dir> <cases.json> [...]
//     Legacy oracle_en upper bound (English segments use reference verbatim).
//   taipo-key2text convert <model dir> <keys> [--beam 1..4] [--lp-alpha 0.6] [--space-fix|--no-space-fix]
//     Prints the conversion of one key string, for a person at the terminal.
//   taipo-key2text bench <model dir> <keys.tsv> [--beam 1..4] [--domain none|mac|ios]
//     Reads `id<TAB>keys` lines and writes `id<TAB>output<TAB>ms` to stdout (the fair-eval driver
//     format: 3 warm-up strings, one `convertTopK(keys, beamSize:)` per line, Top-1 kept). A JSON
//     summary with latency percentiles and peak footprint goes to stderr.
//   Every mode accepts `--domain none|mac|ios` (default none): the Key2Text v4.2 platform token after
//   `<bos>`. Models without `mac` / `ios` in `key_tokenizer.json` ignore it.
import Darwin
import Foundation
import TaipoKey2Text
import TaipoKey2TextCoreML

struct Case: Decodable {
    let id: String
    let text: String
    let segments: [Key2TextEvalSegment]
}

/// Legacy Behavior 9 piece splitter (kept for historical comparison with `eval-pieces*`).
func imePieces(_ segments: [Key2TextEvalSegment]) -> [(keys: String, english: String?)] {
    var pieces: [(keys: String, english: String?)] = []
    var run = ""
    for segment in segments {
        if segment.lang == "en" {
            if !run.isEmpty { pieces.append((run, nil)); run = "" }
            pieces.append((segment.keys, segment.text))
        } else {
            run += segment.keys
        }
    }
    if !run.isEmpty { pieces.append((run, nil)) }
    return pieces
}

func footprintMB() -> (current: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (-1, -1) }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
}

func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

func bucketLabel(for keyCount: Int) -> String {
    switch keyCount {
    case ...20: return "01_to_20"
    case 21 ... 40: return "21_to_40"
    case 41 ... 80: return "41_to_80"
    default: return "81_plus"
    }
}

/// Combines per-clause candidate lists into full-sentence combinations (capped at `limit` for safety).
func combineClauses(_ clauseOptions: [[String]], limit: Int = 256) -> [String] {
    var combinations = [""]
    for options in clauseOptions {
        let choices = options.isEmpty ? [""] : options
        var next: [String] = []
        next.reserveCapacity(min(limit, combinations.count * choices.count))
        outer: for prefix in combinations {
            for choice in choices {
                next.append(prefix + choice)
                if next.count >= limit { break outer }
            }
        }
        combinations = next
    }
    return combinations
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

// Parse positional arguments + optional flags in any order after the command.
let rawArgs = Array(CommandLine.arguments.dropFirst())
var positional: [String] = []
var units: Key2TextComputeUnits = .default
var beamSize = 1
var lpAlpha = Key2TextBeamOptions.defaultLengthPenaltyAlpha
var spaceFix = true
var wordBonus = Key2TextBeamOptions.defaultKeystrokeWordBonus
var domainPrefix: Key2TextDomainPrefix = .none

var idx = 0
while idx < rawArgs.count {
    let arg = rawArgs[idx]
    switch arg {
    case "--word-bonus":
        guard idx + 1 < rawArgs.count, let parsed = Double(rawArgs[idx + 1]), parsed.isFinite, parsed >= 0 else {
            fail("--word-bonus expects a non-negative finite number")
        }
        wordBonus = parsed
        idx += 2
    case "--beam":
        guard idx + 1 < rawArgs.count, let parsed = Int(rawArgs[idx + 1]), (1 ... 4).contains(parsed) else {
            fail("--beam expects an integer in 1...4")
        }
        beamSize = parsed
        idx += 2
    case "--lp-alpha":
        guard idx + 1 < rawArgs.count, let parsed = Double(rawArgs[idx + 1]), parsed.isFinite else {
            fail("--lp-alpha expects a finite number")
        }
        lpAlpha = parsed
        idx += 2
    case "--domain":
        guard idx + 1 < rawArgs.count, let parsed = Key2TextDomainPrefix(rawValue: rawArgs[idx + 1]) else {
            fail("--domain expects none, mac, or ios")
        }
        domainPrefix = parsed
        idx += 2
    case "--space-fix":
        spaceFix = true
        idx += 1
    case "--no-space-fix":
        spaceFix = false
        idx += 1
    case "--compute-units":
        guard idx + 1 < rawArgs.count, let parsed = Key2TextComputeUnits(rawValue: rawArgs[idx + 1]) else {
            fail("--compute-units expects cpuOnly or cpuAndNeuralEngine")
        }
        units = parsed
        idx += 2
    default:
        positional.append(arg)
        idx += 1
    }
}

guard positional.count >= 3 else {
    fail("usage: taipo-key2text eval|eval-clauses|eval-pieces|eval-pieces-zh <model dir> <cases.json> [cpuOnly|cpuAndNeuralEngine] [--beam 1..4] [--lp-alpha 0.6] [--space-fix|--no-space-fix] [--domain none|mac|ios]\n       taipo-key2text convert <model dir> <keys> [--beam 1..4] [--lp-alpha 0.6] [--space-fix|--no-space-fix] [--domain none|mac|ios]")
}
let mode = positional[0]
let modelDir = URL(fileURLWithPath: positional[1], isDirectory: true)
if positional.count >= 4, mode.hasPrefix("eval") {
    guard let parsed = Key2TextComputeUnits(rawValue: positional[3]) else {
        fail("unknown compute units \(positional[3])")
    }
    units = parsed
}

let beamOptions = Key2TextBeamOptions(
    beamSize: beamSize,
    maxCandidates: beamSize,
    lengthPenaltyAlpha: lpAlpha,
    restoreASCIISpaces: spaceFix,
    keystrokeWordBonus: wordBonus
)

let baseline = footprintMB()
let loadStart = Date()
let converter: Key2TextConverter
do {
    converter = try Key2TextConverter.load(directory: modelDir, computeUnits: units, domainPrefix: domainPrefix)
} catch {
    fail("load failed: \(error)")
}
let loadMs = Date().timeIntervalSince(loadStart) * 1000

switch mode {
case "convert":
    do {
        if beamSize <= 1 {
            print(try converter.convert(positional[2], restoreASCIISpaces: spaceFix))
        } else {
            let candidates = try converter.convertTopK(positional[2], options: beamOptions)
            for (rank, candidate) in candidates.enumerated() {
                print("#\(rank + 1)\t\(String(format: "%.4f", candidate.score))\t\(candidate.text)")
            }
        }
    } catch {
        fail("convert failed: \(error)")
    }
case "eval", "eval-clauses", "eval-pieces", "eval-pieces-zh":
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: positional[2])) else { fail("cannot read \(positional[2])") }
    guard let cases = try? JSONDecoder().decode([Case].self, from: data) else { fail("bad case file") }
    for c in cases.prefix(3) { _ = try? converter.convertTopK(Key2TextScoring.directKeys(c.segments), options: beamOptions) }

    var looseExact = 0
    var strictExact = 0
    var strictCIExact = 0
    var oracleLooseExact = 0
    var oracleStrictExact = 0
    var oracleStrictCIExact = 0
    var enIntactStrict = 0
    var enIntactCI = 0
    var enTotal = 0
    var failed = 0
    var modelCalls = 0
    var latencies: [Double] = []
    var callLatencies: [Double] = []
    var callLatenciesByBucket: [String: [Double]] = [:]
    var looseIDs: [String] = []
    var strictIDs: [String] = []
    var oracleStrictIDs: [String] = []

    for c in cases {
        let start = Date()
        do {
            let top1: String
            let allCandidates: [String]
            switch mode {
            case "eval":
                let keys = Key2TextScoring.directKeys(c.segments)
                let callStart = Date()
                let decoded = try converter.convertTopK(keys, options: beamOptions)
                let callMs = Date().timeIntervalSince(callStart) * 1000
                modelCalls += 1
                callLatencies.append(callMs)
                callLatenciesByBucket[bucketLabel(for: keys.utf8.count), default: []].append(callMs)
                allCandidates = decoded.map(\.text)
                top1 = allCandidates.first ?? ""
            case "eval-clauses":
                var topParts: [String] = []
                var clauseOptions: [[String]] = []
                for piece in Key2TextScoring.clausePieces(c.segments) {
                    switch piece {
                    case let .verbatim(text):
                        topParts.append(text)
                        clauseOptions.append([text])
                    case let .model(keys):
                        let callStart = Date()
                        let decoded = try converter.convertTopK(keys, options: beamOptions)
                        let callMs = Date().timeIntervalSince(callStart) * 1000
                        modelCalls += 1
                        callLatencies.append(callMs)
                        callLatenciesByBucket[bucketLabel(for: keys.utf8.count), default: []].append(callMs)
                        let texts = decoded.map(\.text)
                        topParts.append(texts.first ?? "")
                        clauseOptions.append(texts.isEmpty ? [""] : texts)
                    }
                }
                top1 = topParts.joined()
                allCandidates = beamSize > 1 ? combineClauses(clauseOptions) : [top1]
            case "eval-pieces":
                top1 = try imePieces(c.segments).map { piece in
                    modelCalls += 1
                    return try converter.convert(piece.keys, restoreASCIISpaces: spaceFix)
                }.joined(separator: " ")
                allCandidates = [top1]
            case "eval-pieces-zh":
                top1 = try imePieces(c.segments).map { piece in
                    if let english = piece.english { return english }
                    modelCalls += 1
                    return try converter.convert(piece.keys, restoreASCIISpaces: spaceFix)
                }.joined(separator: " ")
                allCandidates = [top1]
            default:
                fail("unknown mode \(mode)")
            }
            latencies.append(Date().timeIntervalSince(start) * 1000)

            if Key2TextScoring.looseEqual(top1, c.text) {
                looseExact += 1
                looseIDs.append(c.id)
            }
            if Key2TextScoring.strictEqual(top1, c.text, caseSensitive: true) {
                strictExact += 1
                strictIDs.append(c.id)
            }
            if Key2TextScoring.strictEqual(top1, c.text, caseSensitive: false) {
                strictCIExact += 1
            }
            if allCandidates.contains(where: { Key2TextScoring.looseEqual($0, c.text) }) {
                oracleLooseExact += 1
            }
            if allCandidates.contains(where: { Key2TextScoring.strictEqual($0, c.text, caseSensitive: true) }) {
                oracleStrictExact += 1
                oracleStrictIDs.append(c.id)
            }
            if allCandidates.contains(where: { Key2TextScoring.strictEqual($0, c.text, caseSensitive: false) }) {
                oracleStrictCIExact += 1
            }

            let enStrict = Key2TextScoring.countEnglishIntact(segments: c.segments, got: top1, caseSensitive: true)
            let enCI = Key2TextScoring.countEnglishIntact(segments: c.segments, got: top1, caseSensitive: false)
            enIntactStrict += enStrict.intact
            enIntactCI += enCI.intact
            enTotal += enStrict.total
        } catch {
            failed += 1
        }
    }

    latencies.sort()
    callLatencies.sort()
    let end = footprintMB()
    var bucketSummary: [String: [String: Any]] = [:]
    for (bucket, values) in callLatenciesByBucket {
        let sorted = values.sorted()
        bucketSummary[bucket] = [
            "count": sorted.count,
            "p50_ms": round2(percentile(sorted, 0.5)),
            "p95_ms": round2(percentile(sorted, 0.95)),
            "max_ms": round2(sorted.last ?? 0),
        ]
    }
    let coreMLNet = converter.network as? CoreMLKey2TextNetwork
    let decoderMode = (beamSize > 1 && (coreMLNet?.supportsBatchedBeam == true)) ? "batched_b4" : "sequential_b1"
    var summary: [String: Any] = [
        "mode": mode,
        "cases": cases.count,
        "model_calls": modelCalls,
        "beam_size": beamSize,
        "lp_alpha": lpAlpha,
        "word_bonus": wordBonus,
        "space_fix": spaceFix,
        "decoder_mode": decoderMode,
        "exact": looseExact,
        "loose_exact": looseExact,
        "strict_exact": strictExact,
        "strict_ci_exact": strictCIExact,
        "oracle_loose_exact": oracleLooseExact,
        "oracle_strict_exact": oracleStrictExact,
        "oracle_strict_ci_exact": oracleStrictCIExact,
        "en_intact_strict": enIntactStrict,
        "en_intact_ci": enIntactCI,
        "en_total": enTotal,
        "failed": failed,
        "exact_ids": looseIDs,
        "strict_ids": strictIDs,
        "oracle_strict_ids": oracleStrictIDs,
        "compute_units": units.rawValue,
        "load_ms": round2(loadMs),
        "p50_ms": round2(percentile(latencies, 0.5)),
        "p95_ms": round2(percentile(latencies, 0.95)),
        "max_ms": round2(latencies.last ?? 0),
        "baseline_footprint_mb": round2(baseline.current),
        "end_footprint_mb": round2(end.current),
        "peak_footprint_mb": round2(end.peak),
    ]
    if !callLatencies.isEmpty {
        summary["call_p50_ms"] = round2(percentile(callLatencies, 0.5))
        summary["call_p95_ms"] = round2(percentile(callLatencies, 0.95))
        summary["call_max_ms"] = round2(callLatencies.last ?? 0)
    }
    if !bucketSummary.isEmpty {
        summary["latency_by_key_len"] = bucketSummary
    }
    if mode == "eval-pieces-zh" {
        summary["english_mode"] = "oracle_en_upper_bound"
    }
    let json = try! JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: json, as: UTF8.self))
case "bench":
    guard let text = try? String(contentsOfFile: positional[2], encoding: .utf8) else { fail("cannot read \(positional[2])") }
    var rows: [(String, String)] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { fail("bad line in \(positional[2])") }
        rows.append((String(parts[0]), String(parts[1])))
    }
    for w in ["su3cl3ji3", "5j4ek7 ", "ji3cl3 vu3fu3"] { _ = try? converter.convertTopK(w, beamSize: beamSize) }
    var errors = 0
    var latencies: [Double] = []
    var out = "id\toutput\tms\n"
    for (id, keys) in rows {
        let s = DispatchTime.now().uptimeNanoseconds
        var top = ""
        do { top = try converter.convertTopK(keys, beamSize: beamSize).first?.text ?? "" } catch {
            errors += 1
            FileHandle.standardError.write(Data("ERR \(id): \(error)\n".utf8))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
        latencies.append(ms)
        let clean = top.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        out += "\(id)\t\(clean)\t\(String(format: "%.3f", ms))\n"
    }
    FileHandle.standardOutput.write(Data(out.utf8))
    latencies.sort()
    let end = footprintMB()
    let summary: [String: Any] = [
        "beam": beamSize,
        "domain": domainPrefix.rawValue,
        "domain_token_id": converter.domainTokenID.map { Int($0) } ?? -1,
        "supports_soft_key_mix": converter.supportsSoftKeyMix,
        "rows": rows.count,
        "errors": errors,
        "compute_units": units.rawValue,
        "load_ms": round2(loadMs),
        "p50_ms": round2(percentile(latencies, 0.5)),
        "p95_ms": round2(percentile(latencies, 0.95)),
        "max_ms": round2(latencies.last ?? 0),
        "over_200ms": latencies.filter { $0 > 200 }.count,
        "baseline_footprint_mb": round2(baseline.current),
        "peak_footprint_mb": round2(end.peak),
    ]
    let json = try! JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
    FileHandle.standardError.write(json + Data("\n".utf8))
default:
    fail("unknown command \(mode)")
}
