import sys,re
M=sys.argv[1]
def sub(s,a,b,n=1):
    assert s.count(a)==n,(a,s.count(a)); return s.replace(a,b)
# ---- vendor
p=M+'/pkg/vendor/mlx-audio-swift/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ASR.swift'; s=open(p).read()
s=sub(s,'    nonisolated(unsafe) public static var lastStats: [String: Int] = [:]\n','''    nonisolated(unsafe) public static var lastStats: [String: Int] = [:]
    // memory-study additions
    nonisolated(unsafe) public static var allowAudioQuant = false
    nonisolated(unsafe) public static var clearAfterEncoder = false
    nonisolated(unsafe) public static var rowToId: [Int]?          // trimmed vocab: row -> original id
    nonisolated(unsafe) public static var idToRow: MLXArray?       // original id -> row
    nonisolated(unsafe) public static var usedIds = Set<Int>()
    nonisolated(unsafe) public static var loadMark: ((String) -> Void)?
''')
s=sub(s,'''                if path.hasPrefix("audio_tower") {
                    return nil''','''                if path.hasPrefix("audio_tower") && !Qwen3ASRProbe.allowAudioQuant {
                    return nil''')
s=sub(s,'''        // Create model
        let model = Qwen3ASRModel(config)
''','''        // Create model
        Qwen3ASRProbe.loadMark?("start")
        let model = Qwen3ASRModel(config)
        Qwen3ASRProbe.loadMark?("modelInit")
''')
s=sub(s,'''        model.tokenizer = try await AutoTokenizer.from(modelFolder: modelDir)
''','''        model.tokenizer = try await AutoTokenizer.from(modelFolder: modelDir)
        Qwen3ASRProbe.loadMark?("tokenizer")
''')
s=sub(s,'''        // Sanitize weights
        let skipLmHead = config.textConfig.tieWordEmbeddings''','''        Qwen3ASRProbe.loadMark?("loadArrays")
        // Sanitize weights
        let skipLmHead = config.textConfig.tieWordEmbeddings''')
s=sub(s,'''        eval(model)

        return model
    }

}''','''        eval(model)
        Qwen3ASRProbe.loadMark?("evalModel")

        return model
    }

}''')
s=sub(s,'''        eval(audioFeatures)
        Qwen3ASRProbe.enter(5)

        let embeds = model.embedTokens(inputIds)''','''        eval(audioFeatures)
        if Qwen3ASRProbe.clearAfterEncoder { Memory.clearCache() }
        Qwen3ASRProbe.enter(5)

        let embeds = model.embedTokens(Qwen3ASRProbe.idToRow.map { $0[inputIds] } ?? inputIds)''')
s=sub(s,'''            let prevTokenInt = prevTokenArr.item(Int.self)
            Qwen3ASRProbe.enter(8, tokenIndex)
''','''            let prevRow = prevTokenArr.item(Int.self)
            let prevTokenInt = Qwen3ASRProbe.rowToId?[prevRow] ?? prevRow
            Qwen3ASRProbe.enter(8, tokenIndex)
''')
s=sub(s,'''            generatedTokens.append(prevTokenInt)

            // Backstop for greedy callers''','''            generatedTokens.append(prevTokenInt)
            Qwen3ASRProbe.usedIds.insert(prevTokenInt)

            // Backstop for greedy callers''')
s=sub(s,'''            let nextInArr = MLXArray([Int32(prevTokenInt)]).expandedDimensions(axis: 0)
            let nextLogits = callAsFunction(inputIds: nextInArr, cache: cache)
            var nextLast = nextLogits[0..., -1, 0...]
            if temperature > 0 {
                nextLast = nextLast / temperature
            }
            // Sign-aware''','''            let nextInArr = MLXArray([Int32(prevRow)]).expandedDimensions(axis: 0)
            let nextLogits = callAsFunction(inputIds: nextInArr, cache: cache)
            var nextLast = nextLogits[0..., -1, 0...]
            if temperature > 0 {
                nextLast = nextLast / temperature
            }
            // Sign-aware''')
open(p,'w').write(s)
# ---- helper
p=M+'/pkg/Sources/QHelper/main.swift'; s=open(p).read()
s=sub(s,'''Qwen3ASRProbe.prefillNoLogits = penv["QH_PREFILL_NOLOGITS"] == "1"
''','''Qwen3ASRProbe.prefillNoLogits = penv["QH_PREFILL_NOLOGITS"] == "1"
Qwen3ASRProbe.allowAudioQuant = penv["QH_AUDIO_QUANT"] == "1"
Qwen3ASRProbe.clearAfterEncoder = penv["QH_CLEAR_AFTER_ENC"] == "1"
if let mp = penv["QH_VOCAB_MAP"], let d = FileManager.default.contents(atPath: mp) {  // raw little-endian int32 row -> original id
    let rows: [Int32] = d.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
    Qwen3ASRProbe.rowToId = rows.map { Int($0) }
    var inv = [Int32](repeating: 0, count: 151_936)
    for (r, id) in rows.enumerated() { inv[Int(id)] = Int32(r) }
    Qwen3ASRProbe.idToRow = MLXArray(inv)
}
nonisolated(unsafe) var loadMarks: [[String: Any]] = []
Qwen3ASRProbe.loadMark = { name in
    let v = vm()
    loadMarks.append(["at": name, "fp": v.fp, "gfx": v.gfx, "internal": v.internal_, "mlxActive": Double(Memory.activeMemory) / 1e6])
}
func fullStats() -> [String: Any] {
    let v = vm()
    return ["fp": v.fp, "gfx": v.gfx, "internal": v.internal_, "compressed": v.compressed, "ledgerPeak": v.peak,
            "mlxActive": Double(Memory.activeMemory) / 1e6, "mlxCache": Double(Memory.cacheMemory) / 1e6, "mlxPeak": Double(Memory.peakMemory) / 1e6]
}
''')
s=sub(s,'''        guard model == nil,
              let req''','''        loadMarks = []
        guard model == nil,
              let req''')
s=sub(s,'''"gfx": lv.gfx, "internal": lv.internal_, "compressed": lv.compressed, "purgNV": lv.purgNV, "ledgerPeak": lv.peak])''','''"gfx": lv.gfx, "internal": lv.internal_, "compressed": lv.compressed, "purgNV": lv.purgNV, "ledgerPeak": lv.peak, "marks": loadMarks])''')
s=sub(s,'''    case 6:
        _exit(0)''','''    case 6:
        _exit(0)
    case 8:  // memory-study: unload in process
        model = nil; prefixIds = []
        let a = fullStats()
        Memory.clearCache()
        var o = fullStats(); o["beforeClear"] = a
        respond(14, o)
    case 9:  // memory-study: full stats
        respond(14, fullStats())
    case 10:  // memory-study: generated token id set (ids only)
        respond(14, ["ids": Qwen3ASRProbe.usedIds.sorted()])''')
open(p,'w').write(s)
# ---- parent
p=M+'/pkg/Sources/QParent/main.swift'; s=open(p).read()
s=sub(s,'''default:
    die("unknown mode")''','''case "inproc":  // inproc <n> <settleMs>: one process; load -> recognize -> unload, n times (numbers only)
    let n = Int(args[2])!, settle = UInt32(args[3])!
    let h = Helper(helperExe)
    let x1 = readWav(wavPath("ascend_mixed", "ascmix_0011"))
    var long: [Float] = []
    for id in ids("ascend_mixed") { long += readWav(wavPath("ascend_mixed", id)); if long.count >= 160_000 { break } }
    long = Array(long.prefix(160_000))
    var s0 = h.json(9, [:]).1; s0["mode"] = "inproc-start"; s0["childMaxFp"] = h.maxFp(); s0["load1"] = load1(); s0["t"] = isoNow(); emit(s0)
    for i in 1 ... n {
        let ld = h.load(modelDir, cacheMB: cacheMB)
        var a = h.json(9, [:]).1; a["mode"] = "inproc-loaded"; a["i"] = i; a["loadMs"] = ld["loadMs"]!; emit(a)
        let o1 = h.transcribe(x1); let o2 = h.transcribe(long)
        var b = h.json(9, [:]).1; b["mode"] = "inproc-recognized"; b["i"] = i; b["ms1"] = o1["ms"]!; b["ms2"] = o2["ms"]!
        b["chars"] = ((o1["text"] as? String) ?? "").count + ((o2["text"] as? String) ?? "").count; b["childMaxFp"] = h.maxFp(); emit(b)
        var c = h.json(8, [:]).1; c["mode"] = "inproc-unloaded"; c["i"] = i; emit(c)
        usleep(settle * 1000)
        var d = h.json(9, [:]).1; d["mode"] = "inproc-settled"; d["i"] = i; d["childMaxFp"] = h.maxFp(); d["load1"] = load1(); emit(d)
    }
    emit(["mode": "inproc-end", "t": isoNow(), "childMaxFp": h.maxFp()])
    _ = h.quit()

case "loadsnap":  // loadsnap: load, print load marks + stats, 1 utterance, stats
    let h = Helper(helperExe)
    var ld = h.load(modelDir, cacheMB: cacheMB); ld["mode"] = "loadsnap-load"; ld["childMaxFp"] = h.maxFp(); emit(ld)
    sleep(2)
    var a = h.json(9, [:]).1; a["mode"] = "loadsnap-idle"; emit(a)
    _ = h.transcribe(readWav(wavPath("ascend_mixed", "ascmix_0011")))
    sleep(2)
    var b = h.json(9, [:]).1; b["mode"] = "loadsnap-after1"; b["childMaxFp"] = h.maxFp(); b["load1"] = load1(); emit(b)
    _ = h.quit()

case "usedids":  // usedids <out.json>: run all three sets (whole utterances), dump the set of generated token ids (ids only)
    let h = Helper(helperExe)
    _ = h.load(modelDir, cacheMB: cacheMB)
    for set in sets { for id in ids(set) { _ = h.transcribe(readWav(wavPath(set, id))) } }
    let o = h.json(10, [:]).1
    FileManager.default.createFile(atPath: args[2], contents: try! JSONSerialization.data(withJSONObject: o))
    emit(["mode": "usedids", "n": (o["ids"] as? [Any])?.count ?? -1])
    _ = h.quit()

default:
    die("unknown mode")''')
open(p,'w').write(s)
print('ok')
