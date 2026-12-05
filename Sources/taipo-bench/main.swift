import Darwin
import Foundation
import TaipoCore
import TaipoIME
import TaipoSherpa

/// Budget measurements for Spec 001 (M1 latency, M2 memory, M3 load). Run with -c release.
func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.resident_size : 0
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

let mode = CommandLine.arguments.dropFirst().first ?? "all"
let before = residentBytes()
let t0 = now()
let lexicon = try Lexicon.bundled()
let loadMs = now() - t0
let memMB = Double(residentBytes() - before) / 1_048_576
let dict = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-bench-\(getpid()).json")
let decoder = try Decoder(lexicon: lexicon, userDictionaryURL: dict)

if mode == "load" || mode == "all" { print(String(format: "M3 load: %.1f ms (limit 300)", loadMs)) }
if mode == "memory" || mode == "all" { print(String(format: "M2 memory: %.1f MB (limit 50)", memMB)) }
if mode == "latency" || mode == "all" {
    let inputs = ["hrllo", "teh", "su3cl3", "ji3", "tupinh", "up ", "u4", "form", "su3cl3ji3",
                  "typingspeed", "5j4ek7", "hellowordl", "ji3cl3 ", "vu3fu3", "computerr"]
    var samples: [Double] = []
    for _ in 0..<50 {
        for input in inputs {
            let start = now()
            _ = decoder.decode(input, previousLanguage: nil)
            samples.append(now() - start)
        }
    }
    samples.sort()
    let p95 = samples[Int(Double(samples.count) * 0.95)]
    let worst = inputs.map { input -> (String, Double) in
        let s = now(); _ = decoder.decode(input, previousLanguage: nil); return (input, now() - s)
    }.max { $0.1 < $1.1 }!
    let sentence = "5k4ek7cl3vu;4u.32u03tricky"
    var longKeys: [Double] = []
    for _ in 0..<5 {
        // Spec 005 L4: the user's 47-key sentence typed key by key, with auto-commit.
        let typing = CompositionSession(decoder: decoder)
        for c in "rup wu0 2k7wu0 fu4cp3cl3cp3g4ck6tj ap6m/422j/4i" {
            let s = now(); _ = typing.handle(c == " " ? .space : .char(c)); longKeys.append(now() - s)
        }
        _ = typing.handle(.escape)
    }
    longKeys.sort()
    print(String(format: "L4 long sentence per keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d", longKeys[Int(Double(longKeys.count) * 0.95)], longKeys.last!, longKeys.count))
    var perKey: [Double] = []
    for _ in 0..<10 {
        let typing = CompositionSession(decoder: decoder)
        for c in sentence {
            let s = now(); _ = typing.handle(.char(c)); perKey.append(now() - s)
        }
        _ = typing.handle(.escape)
    }
    perKey.sort()
    print(String(format: "X11 mixed sentence per keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d", perKey[Int(Double(perKey.count) * 0.95)], perKey.last!, perKey.count))
    print(String(format: "M1 latency p95: %.2f ms (limit 10), max input \"%@\" %.2f ms, n=%d", p95, worst.0, worst.1, samples.count))
}

if mode == "session" || mode == "all" {
    let session = CompositionSession(decoder: decoder)
    let scripts: [[Key]] = ["su3cl3ji3", "hrllo", "5k4ek7", "typingspeed", "vu3cj0", "computerr"].map { $0.map(Key.char) }
    var samples: [Double] = []
    for _ in 0..<30 {
        for keys in scripts {
            for key in keys + [.down, .enter] {
                let start = now()
                _ = session.handle(key)
                samples.append(now() - start)
            }
        }
    }
    samples.sort()
    print(String(format: "I17 keystroke p95: %.2f ms (limit 16), n=%d", samples[Int(Double(samples.count) * 0.95)], samples.count))

    // Spec 036 CE27: ←, ↓ on a segment, a digit that locks it, then typing after the lock.
    let sentence: [Key] = Array("w8").map(Key.char) + [.space] + Array("y94ej/").map(Key.char) + [.space] + Array("m06n041j4").map(Key.char)
    let editing = sentence + [.left, .left, .left, .left, .down, .char("2"), .right] + Array("ji3cl3").map(Key.char) + [.enter]
    var editSamples: [Double] = []
    for _ in 0..<30 {
        for key in editing {
            let start = now()
            _ = session.handle(key)
            editSamples.append(now() - start)
        }
    }
    editSamples.sort()
    print(String(format: "CE27 editing keystroke p95: %.2f ms (limit 16), max %.2f ms, n=%d",
                 editSamples[Int(Double(editSamples.count) * 0.95)], editSamples.last!, editSamples.count))
}

if mode == "personal-memory" || mode == "all" {
    // Spec 048 SL16: overhead of Decoder.decode(..., precedingText:) with 2,000 auto entries + 500 tombstones (limit p95 <= 0.5 ms).
    let benchDir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-bench-pm-\(getpid())")
    try? FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: benchDir) }
    let emptyURL = benchDir.appendingPathComponent("empty.json")
    let fullURL = benchDir.appendingPathComponent("full.json")

    var store = UserDictionary(url: fullURL)
    for i in 0..<UserDictionary.maxTombstones {
        let r = try store.record(keys: "tomb\(i)", text: "禁詞\(i)", precedingText: "", language: .zh, newWord: nil, persist: false)
        if case let .recorded(id) = r {
            _ = try store.forget(entryID: id, addTombstone: true, persist: false)
        }
    }
    for i in 0..<UserDictionary.maxAutoEntries {
        let key = i == 0 ? "wj06" : "pmk\(i)"
        let text = i == 0 ? "糰" : "詞彙\(i)"
        let ctx = i == 0 ? "買了一個飯" : "前文\(i % 17)"
        _ = try store.record(
            keys: key,
            text: text,
            precedingText: ctx,
            language: .zh,
            newWord: nil,
            persist: i == UserDictionary.maxAutoEntries - 1
        )
    }
    // Re-add one auto entry if tombstone loop left 2000 untouched; verify counts.
    let loadedEmpty = try Decoder(lexicon: lexicon, userDictionaryURL: emptyURL)
    let loadedFull = try Decoder(lexicon: lexicon, userDictionaryURL: fullURL)

    let pmInputs: [(String, String)] = [
        ("wj06", "買了一個飯"),
        ("wj06", "吃白飯"),
        ("wj06", "參加旅行"),
        ("g4cl3", "今天天氣"),
        ("su3cl3", "早上見面"),
        ("hrllo", "say "),
        ("w8 y94", "剛剛聽說"),
        ("ji3", ""),
    ]
    // Warmup
    for (input, ctx) in pmInputs {
        _ = loadedEmpty.decode(input, previousLanguage: nil, precedingText: ctx)
        _ = loadedFull.decode(input, previousLanguage: nil, precedingText: ctx)
    }
    var deltas: [Double] = []
    deltas.reserveCapacity(pmInputs.count * 200)
    for _ in 0..<200 {
        for (input, ctx) in pmInputs {
            let tEmpty0 = now()
            _ = loadedEmpty.decode(input, previousLanguage: nil, precedingText: ctx)
            let emptyMs = now() - tEmpty0

            let tFull0 = now()
            _ = loadedFull.decode(input, previousLanguage: nil, precedingText: ctx)
            let fullMs = now() - tFull0

            deltas.append(max(0, fullMs - emptyMs))
        }
    }
    deltas.sort()
    let p50 = deltas[deltas.count / 2]
    let p95 = deltas[Int(Double(deltas.count) * 0.95)]
    print(String(
        format: "SL16 personal-memory decode overhead (entries=%d, tombstones=%d): p50=%.4f ms, p95=%.4f ms (limit 0.50 ms), max=%.4f ms, n=%d",
        loadedFull.listPersonalEntries().count,
        loadedFull.listPersonalTombstones().count,
        p50, p95, deltas.last ?? 0, deltas.count
    ))
}

if mode == "exp0-sherpa-abi" {
    print(SherpaOnlineRecognizer.abiReport())
}
