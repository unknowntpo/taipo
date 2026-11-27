import sys
M=sys.argv[1]
def sub(s,a,b):
    assert s.count(a)==1,(a,s.count(a)); return s.replace(a,b)
p=M+'/pkg/vendor/mlx-audio-swift/Sources/MLXAudioSTT/Models/Qwen3ASR/Qwen3ASR.swift'; s=open(p).read()
s=sub(s,'    nonisolated(unsafe) public static var loadMark: ((String) -> Void)?\n','''    nonisolated(unsafe) public static var loadMark: ((String) -> Void)?
    nonisolated(unsafe) public static var skipTokenizer = false
    nonisolated(unsafe) public static var convBatch = 128
''')
s=sub(s,'        model.tokenizer = try await AutoTokenizer.from(modelFolder: modelDir)\n','        if !Qwen3ASRProbe.skipTokenizer { model.tokenizer = try await AutoTokenizer.from(modelFolder: modelDir) }\n')
s=sub(s,'        let convBatchSize = 128\n        var hiddenList','        let convBatchSize = Qwen3ASRProbe.convBatch\n        var hiddenList')
s=sub(s,'''    public static func fromModelDirectory(_ modelDir: URL) async throws -> Qwen3ASRModel {''','''    public static func probeTokenizerOnly(_ modelDir: URL) async throws -> Int {
        let t = try await AutoTokenizer.from(modelFolder: modelDir)
        return t.encode(text: "a b").count
    }

    public static func fromModelDirectory(_ modelDir: URL) async throws -> Qwen3ASRModel {''')
open(p,'w').write(s)
p=M+'/pkg/Sources/QHelper/main.swift'; s=open(p).read()
s=sub(s,'Qwen3ASRProbe.allowAudioQuant = penv["QH_AUDIO_QUANT"] == "1"\n','Qwen3ASRProbe.allowAudioQuant = penv["QH_AUDIO_QUANT"] == "1"\nif let cb = penv["QH_CONV_BATCH"], let v = Int(cb), v > 0 { Qwen3ASRProbe.convBatch = v }\n')
s=sub(s,'''    case 9:  // memory-study: full stats''','''    case 11:  // memory-study: cycle one part n times: tok | weights | full
        guard model == nil, let req = try? JSONSerialization.jsonObject(with: Data(payload)) as? [String: Any],
              let dir = req["dir"] as? String, let what = req["what"] as? String, let n = req["n"] as? Int else { _exit(5) }
        var fps: [Double] = [footprint()]
        for _ in 0 ..< n {
            if what == "tok" {
                _ = try? await Qwen3ASRModel.probeTokenizerOnly(URL(fileURLWithPath: dir))
            } else {
                Qwen3ASRProbe.skipTokenizer = what == "weights"
                var m: Qwen3ASRModel? = try? await Qwen3ASRModel.fromModelDirectory(URL(fileURLWithPath: dir))
                if m == nil { respond(15, ["code": "loadFailed"]); break }
                m = nil
                Qwen3ASRProbe.skipTokenizer = false
            }
            Memory.clearCache()
            usleep(300_000)
            fps.append(footprint())
        }
        respond(14, ["fps": fps, "mlxActive": Double(Memory.activeMemory) / 1e6])
    case 9:  // memory-study: full stats''')
open(p,'w').write(s)
p=M+'/pkg/Sources/QParent/main.swift'; s=open(p).read()
s=sub(s,'''case "loadsnap":''','''case "cycle":  // cycle <tok|weights|full> <n>: load and free one part n times in one process (numbers only)
    let h = Helper(helperExe)
    var o = h.json(11, ["dir": modelDir, "what": args[2], "n": Int(args[3])!]).1
    o["mode"] = "cycle"; o["what"] = args[2]; o["load1"] = load1(); o["childMaxFp"] = h.maxFp(); emit(o)
    _ = h.quit()

case "loadsnap":''')
open(p,'w').write(s)
print('ok')
