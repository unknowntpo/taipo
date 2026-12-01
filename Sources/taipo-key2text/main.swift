// Spec 043 Stage 0: development CLI for the Key2Text model. Not installed into Taipo.app.
//   taipo-key2text eval <model dir> <cases.json> [cpuAndNeuralEngine|cpuOnly]
//     Converts every case of a Kafka-style case file (Spec 040 Evidence 2, self-written sentences)
//     and prints only numbers: exact count, latency percentiles and memory. No sentence is printed.
//   taipo-key2text eval-pieces <model dir> <cases.json> [units]
//     The same, but converts the buffers the IME would send (Behavior 9) and joins them.
//   taipo-key2text convert <model dir> <keys>
//     Prints the conversion of one key string, for a person at the terminal.
import Darwin
import Foundation
import TaipoKey2Text
import TaipoKey2TextCoreML

struct Segment: Decodable {
    let text: String
    let lang: String
    let keys: String
}

struct Case: Decodable {
    let id: String
    let text: String
    let segments: [Segment]
}

/// The keys the IME receives when English words are separated by a space (the "direct" typing
/// strategy of the Kafka evaluation, `TypingEval.swift`).
func directKeys(_ segments: [Segment]) -> String {
    var out = ""
    for (i, segment) in segments.enumerated() {
        out += segment.keys
        if segment.lang == "en", i + 1 < segments.count, segments[i + 1].lang != "punct" { out += " " }
    }
    return out
}

/// The buffers the IME would send under Spec 043 Behavior 9: an English word is committed with its
/// space, so each English segment and each run of Chinese and punctuation segments is converted alone.
func imePieces(_ segments: [Segment]) -> [(keys: String, english: String?)] {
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

/// `MER.normalize` (full-width to half-width, lowercase) with all whitespace removed.
func compact(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if (0xFF01 ... 0xFF5E).contains(v) {
            scalars.append(Unicode.Scalar(v - 0xFEE0)!)
        } else if !scalar.properties.isWhitespace {
            scalars.append(scalar)
        }
    }
    return String(scalars).lowercased().filter { !$0.isWhitespace }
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

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    fail("usage: taipo-key2text eval <model dir> <cases.json> [cpuAndNeuralEngine|cpuOnly]\n       taipo-key2text convert <model dir> <keys>")
}
let modelDir = URL(fileURLWithPath: args[2], isDirectory: true)
var units = Key2TextComputeUnits.cpuAndNeuralEngine
if args.count >= 5, args[1].hasPrefix("eval") {
    guard let parsed = Key2TextComputeUnits(rawValue: args[4]) else { fail("unknown compute units \(args[4])") }
    units = parsed
}

let baseline = footprintMB()
let loadStart = Date()
let converter: Key2TextConverter
do {
    converter = try Key2TextConverter.load(directory: modelDir, computeUnits: units)
} catch {
    fail("load failed: \(error)")
}
let loadMs = Date().timeIntervalSince(loadStart) * 1000

switch args[1] {
case "convert":
    do {
        print(try converter.convert(args[3]))
    } catch {
        fail("convert failed: \(error)")
    }
case "eval", "eval-pieces", "eval-pieces-zh":
    let piecewise = args[1] != "eval"
    // eval-pieces-zh: English words keep the rule engine's text (assumed right); only Chinese runs go to the model.
    let keepEnglish = args[1] == "eval-pieces-zh"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[3])) else { fail("cannot read \(args[3])") }
    guard let cases = try? JSONDecoder().decode([Case].self, from: data) else { fail("bad case file") }
    for c in cases.prefix(3) { _ = try? converter.convert(directKeys(c.segments)) }  // warm-up
    var exact = 0
    var failed = 0
    var latencies: [Double] = []
    var exactIDs: [String] = []
    for c in cases {
        let start = Date()
        do {
            let out = piecewise
                ? try imePieces(c.segments).map { keepEnglish ? (try $0.english ?? converter.convert($0.keys)) : try converter.convert($0.keys) }.joined(separator: " ")
                : try converter.convert(directKeys(c.segments))
            latencies.append(Date().timeIntervalSince(start) * 1000)
            if compact(out) == compact(c.text) {
                exact += 1
                exactIDs.append(c.id)
            }
        } catch {
            failed += 1
        }
    }
    latencies.sort()
    let end = footprintMB()
    let summary: [String: Any] = [
        "cases": cases.count,
        "exact": exact,
        "failed": failed,
        "exact_ids": exactIDs,
        "compute_units": units.rawValue,
        "load_ms": round2(loadMs),
        "p50_ms": round2(percentile(latencies, 0.5)),
        "p95_ms": round2(percentile(latencies, 0.95)),
        "max_ms": round2(latencies.last ?? 0),
        "baseline_footprint_mb": round2(baseline.current),
        "end_footprint_mb": round2(end.current),
        "peak_footprint_mb": round2(end.peak),
    ]
    let json = try! JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: json, as: UTF8.self))
default:
    fail("unknown command \(args[1])")
}
