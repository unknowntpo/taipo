import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 034 Stage 5 (Owner decisions D3, D4, 2026-11-25): the 8-bit audio-encoder directory and its
// file check, the load frame's audio-encoder byte, the weight sizes behind memoryLimit, and the
// real helper's decision-only start. Every fixture is synthetic; the real-helper tests use only the
// installed model (or an 8-bit directory named by TAIPO_QWEN_AUDIO8_DIR), a generated tone and a
// phrase read by the macOS voice Tingting, never a recording of a person; candidates are illustrative.

private func tempDir(_ tag: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-034s5-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// The required files, a `model.safetensors` of `weightBytes` bytes and an optional manifest.
private func modelDir(_ dir: URL, manifest: Any? = nil, weightBytes: Int = 3, skip: String? = nil) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "tokenizer.json"] where name != skip {
        try Data([1]).write(to: dir.appendingPathComponent(name))
    }
    try Data(repeating: 7, count: weightBytes).write(to: dir.appendingPathComponent("model.safetensors"))
    if let manifest {
        let data: Data
        if let text = manifest as? String { data = Data(text.utf8) } else { data = try JSONSerialization.data(withJSONObject: manifest) }
        try data.write(to: dir.appendingPathComponent(QwenModelFiles.manifestName))
    }
}

private var goodManifest: [String: Any] { ["variant": QwenModelFiles.audio8Variant, "model_bytes": 3] }

/// A safetensors file: 8-byte little-endian header length, the JSON header, then `dataBytes` bytes.
private func safetensors(_ url: URL, header: [String: Any], dataBytes: Int) throws {
    let json = try JSONSerialization.data(withJSONObject: header)
    try safetensorsRaw(url, length: UInt64(json.count), header: json, dataBytes: dataBytes)
}

private func safetensorsRaw(_ url: URL, length: UInt64, header: Data, dataBytes: Int = 0) throws {
    var out = Data((0 ..< 8).map { UInt8(truncatingIfNeeded: length >> (8 * UInt64($0))) })
    out += header
    out += Data(count: dataBytes)
    try out.write(to: url)
}

private func tensor(_ from: Int, _ to: Int) -> [String: Any] {
    ["dtype": "BF16", "shape": [to - from], "data_offsets": [from, to]]
}

@Suite("Spec 034 Stage 5: model directory, load byte, weight sizes")
struct QwenStage5Tests {
    // MARK: QW40 (D3) file check

    @Test("QW40: the 8-bit directory passes the file check only with every required file and tokenizer.json, a manifest whose variant is audio_tower-8bit and whose model_bytes equals the model.safetensors size")
    func qw40FileCheck() throws {
        let root = try tempDir("check")
        defer { try? FileManager.default.removeItem(at: root) }
        func dir(_ name: String) -> URL { root.appendingPathComponent(name) }
        try modelDir(dir("good"), manifest: goodManifest)
        #expect(QwenModelFiles.isValidAudio8(dir("good")), "positive control")
        try modelDir(dir("no-manifest"))
        try modelDir(dir("other-variant"), manifest: ["variant": "audio_tower-4bit", "model_bytes": 3])
        try modelDir(dir("no-variant"), manifest: ["model_bytes": 3])
        try modelDir(dir("size-differs"), manifest: goodManifest, weightBytes: 4)
        try modelDir(dir("bytes-string"), manifest: ["variant": QwenModelFiles.audio8Variant, "model_bytes": "3"])
        try modelDir(dir("size-smaller"), manifest: ["variant": QwenModelFiles.audio8Variant, "model_bytes": 4])
        try modelDir(dir("bad-json"), manifest: "{not json")
        try modelDir(dir("no-weights"), manifest: ["variant": QwenModelFiles.audio8Variant, "model_bytes": 3])
        try FileManager.default.removeItem(at: dir("no-weights").appendingPathComponent("model.safetensors"))
        try modelDir(dir("no-vocab"), manifest: goodManifest, skip: "vocab.json")
        try modelDir(dir("no-tokenizer-config"), manifest: goodManifest, skip: "tokenizer_config.json")
        try modelDir(dir("no-tokenizer-json"), manifest: goodManifest, skip: "tokenizer.json")
        for name in ["no-manifest", "other-variant", "no-variant", "size-differs", "size-smaller", "bytes-string",
                     "bad-json", "no-weights",
                     "no-vocab", "no-tokenizer-config", "no-tokenizer-json", "absent"] {
            #expect(!QwenModelFiles.isValidAudio8(dir(name)), "\(name)")
        }
    }

    @Test("QW40: a launch uses the 8-bit directory when it passes the file check, else the 4-bit one; the IME resolves it under models/ by name")
    func qw40Preferred() throws {
        let root = try tempDir("pref")
        defer { try? FileManager.default.removeItem(at: root) }
        let fourBit = VoiceSettings.qwenModelDirectory(modelsRoot: root)
        let audio8 = root.appendingPathComponent(QwenModelFiles.audio8DirectoryName)
        #expect(fourBit.lastPathComponent == "mlx-community-Qwen3-ASR-0.6B-4bit")
        #expect(QwenModelFiles.audio8DirectoryName == "Qwen3-ASR-0.6B-4bit-audio8")
        try modelDir(fourBit)
        #expect(VoiceSettings.qwenActiveModelDirectory(modelsRoot: root).path == fourBit.path)
        try modelDir(audio8, manifest: goodManifest)
        #expect(VoiceSettings.qwenActiveModelDirectory(modelsRoot: root).path == audio8.path)
        #expect(QwenModelFiles.preferredDirectory(fourBit: fourBit, audio8: audio8).path == audio8.path)
        try Data(repeating: 7, count: 5).write(to: audio8.appendingPathComponent("model.safetensors"))
        #expect(VoiceSettings.qwenActiveModelDirectory(modelsRoot: root).path == fourBit.path)
    }

    @Test("QW40: the settings readiness checks the directory the next launch uses: a valid 8-bit directory alone is 已就緒; a read-only valid 8-bit directory next to a writable 4-bit one is not; an invalid 8-bit directory falls back to the 4-bit one")
    func qw40ReadinessChecksActiveDirectory() throws {
        let root = try tempDir("ready")
        let audio8 = root.appendingPathComponent(QwenModelFiles.audio8DirectoryName)
        defer {
            chmod(audio8.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        try modelDir(audio8, manifest: goodManifest)
        #expect(VoiceSettings.qwenModelReadiness(modelsRoot: root) == .ready, "no 4-bit directory is needed")
        try modelDir(VoiceSettings.qwenModelDirectory(modelsRoot: root))
        #expect(chmod(audio8.path, 0o555) == 0)
        #expect(VoiceSettings.qwenModelReadiness(modelsRoot: root) == .notWritable, "the 8-bit directory is checked")
        #expect(chmod(audio8.path, 0o755) == 0)
        try Data(repeating: 7, count: 4).write(to: audio8.appendingPathComponent("model.safetensors"))
        #expect(chmod(audio8.path, 0o555) == 0)
        #expect(VoiceSettings.qwenModelReadiness(modelsRoot: root) == .ready, "positive control: the 4-bit one when the 8-bit one is invalid")
    }

    // MARK: QW41 (D4) load byte

    @Test("QW41: the version 2 load frame ends with the audio-encoder byte: 1 and 0 round-trip; 2, a missing byte and an extra byte are malformed")
    func qw41LoadByte() throws {
        for encoder in [true, false] {
            let load = VoiceHelperFrame.QwenLoadRequest(modelDirectory: "/m", language: "Chinese",
                                                        cacheLimitBytes: 7, audioEncoder: encoder)
            let payload = Array(try VoiceHelperFrame.encodeQwenLoad(id: 1, load)[VoiceHelperFrame.headerSize...])
            #expect(payload.last == (encoder ? 1 : 0))
            #expect(try VoiceHelperFrame.decodeQwenLoad(payload) == load)
        }
        #expect(VoiceHelperFrame.QwenLoadRequest(modelDirectory: "/m", language: "Chinese", cacheLimitBytes: 7).audioEncoder,
                "the default loads the encoder")
        let good = Array(try VoiceHelperFrame.encodeQwenLoad(
            id: 1, .init(modelDirectory: "/m", language: "Chinese", cacheLimitBytes: 7))[VoiceHelperFrame.headerSize...])
        for bad in [Array(good.dropLast()) + [2], Array(good.dropLast()), good + [0]] {
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.load)) { _ = try VoiceHelperFrame.decodeQwenLoad(bad) }
        }
    }

    // MARK: QW42 (D4) weight sizes and memoryLimit

    @Test("QW42: weightBytes sums the tensor bytes from the safetensors headers, the audio encoder (audio_tower., with or without thinker.) apart from the rest, over every file; __metadata__ is skipped")
    func qw42WeightBytes() throws {
        let dir = try tempDir("bytes")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("model-1.safetensors"), b = dir.appendingPathComponent("model-2.safetensors")
        try safetensors(a, header: ["__metadata__": ["format": "mlx"], "thinker.audio_tower.conv.weight": tensor(0, 10),
                                    "audio_tower.ln.bias": tensor(10, 30), "model.embed.weight": tensor(30, 100)],
                        dataBytes: 100)
        try safetensors(b, header: ["thinker.lm_head.weight": tensor(0, 6), "audio_towerx.w": tensor(6, 11)], dataBytes: 11)
        #expect(QwenModelFiles.weightBytes(files: [a]) == .init(audioEncoder: 30, other: 70))
        #expect(QwenModelFiles.weightBytes(files: [a, b]) == .init(audioEncoder: 30, other: 81))
        #expect(QwenModelFiles.weightFiles(in: dir) == [a, b])
    }

    @Test("QW42: weightBytes is nil (the helper answers loadFailed) for a missing file, a zero or over-16-MiB header length, a short header, bad JSON, or a tensor without two ordered data_offsets")
    func qw42WeightBytesMalformed() throws {
        let dir = try tempDir("bad")
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
        let json = Data(#"{"w":{"data_offsets":[0,4]}}"#.utf8)
        try safetensorsRaw(file("ok"), length: UInt64(json.count), header: json, dataBytes: 4)
        #expect(QwenModelFiles.weightBytes(files: [file("ok")]) == .init(audioEncoder: 0, other: 4), "positive control")
        // The other side of the cap: a header of exactly 16 MiB is accepted.
        let atCap = json + Data(repeating: 0x20, count: (16 << 20) - json.count)
        try safetensorsRaw(file("at-cap"), length: UInt64(atCap.count), header: atCap, dataBytes: 4)
        #expect(QwenModelFiles.weightBytes(files: [file("at-cap")]) == .init(audioEncoder: 0, other: 4), "exactly 16 MiB")
        try safetensorsRaw(file("zero"), length: 0, header: json)
        // A real header one byte over the cap (valid JSON padded with spaces), so only the cap rejects it.
        let padded = json + Data(repeating: 0x20, count: (16 << 20) + 1 - json.count)
        try safetensorsRaw(file("huge"), length: UInt64(padded.count), header: padded, dataBytes: 4)
        try safetensorsRaw(file("short"), length: UInt64(json.count + 10), header: json)
        try safetensorsRaw(file("notjson"), length: 5, header: Data("{nope".utf8))
        try safetensors(file("one-offset"), header: ["w": ["data_offsets": [4]]], dataBytes: 4)
        try safetensors(file("reversed"), header: ["w": ["data_offsets": [4, 0]]], dataBytes: 4)
        try safetensors(file("no-offsets"), header: ["w": ["dtype": "BF16"]], dataBytes: 0)
        try Data([1, 2, 3]).write(to: file("tiny"))
        for name in ["zero", "huge", "short", "notjson", "one-offset", "reversed", "no-offsets", "tiny", "absent"] {
            #expect(QwenModelFiles.weightBytes(files: [file("ok"), file(name)]) == nil, "\(name)")
        }
    }

    @Test("QW42: memoryLimit = resident tensor bytes + 92,000,000 B: the full 4-bit model (708,124,672 B) gives 800,124,672 B (setting G); a decision-only start counts only the non-encoder bytes")
    func qw42MemoryLimit() {
        #expect(QwenModelFiles.memoryLimitMarginBytes == 92_000_000)
        #expect(QwenModelFiles.memoryLimitBytes(residentWeightBytes: 708_124_672) == 800_124_672)
        #expect(QwenModelFiles.memoryLimitBytes(residentWeightBytes: 335_372_288) == 427_372_288)
        #expect(QwenModelFiles.memoryLimitBytes(residentWeightBytes: -5) == 92_000_000)
    }

    // MARK: QW45 (D3) the script

    @Test("QW45 (static): make-audio8-model.py runs under uv with a pinned mlx, quantizes only audio_tower weights to 8 bits in groups of 64, refuses an existing output, writes into <out>.partial and the manifest last, then renames")
    func qw45ScriptStatic() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/qwen/make-audio8-model.py"), encoding: .utf8)
        #expect(script.hasPrefix("# /// script"), "uv inline script metadata")
        #expect(script.contains(#"# dependencies = ["mlx==0.32.4"]"#))
        #expect(script.contains(#"key.startswith("audio_tower.") and key.endswith(".weight")"#))
        #expect(script.contains("BITS = 8") && script.contains("GROUP = 64"))
        #expect(script.contains(#"VARIANT = "\#(QwenModelFiles.audio8Variant)""#))
        #expect(script.contains(#"MANIFEST = "\#(QwenModelFiles.manifestName)""#))
        let weights = try #require(script.range(of: "mx.save_safetensors(os.path.join(partial, WEIGHTS)")).lowerBound
        let manifest = try #require(script.range(of: "with open(os.path.join(partial, MANIFEST), \"w\") as f:")).lowerBound
        let rename = try #require(script.range(of: "os.rename(partial, out)")).lowerBound
        #expect(weights < manifest && manifest < rename)
        #expect(!script.contains("rmtree") && !script.contains("os.remove") && !script.contains("unlink("))
        #expect(script.contains("if os.path.exists(out) or os.path.exists(out + \".partial\"):"))
        #expect(script.contains("if not os.path.exists(tokenizer) or stale_tokenizer(tokenizer):"))
    }
}

// MARK: - QW42 with the built helper and the installed model

/// The xcodebuild products; `TAIPO_QWEN_HELPER_PRODUCTS` names another folder of the same layout
/// (a mutant helper's build, for the mutation runs).
private let stage5Products = ProcessInfo.processInfo.environment["TAIPO_QWEN_HELPER_PRODUCTS"].map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".build/xcode-qwen/Build/Products/Release")

private var stage5HelperBuilt: Bool {
    FileManager.default.isExecutableFile(atPath: stage5Products.appendingPathComponent("TaipoQwenHelper").path)
}

private var stage5RealHelperReady: Bool {
    stage5HelperBuilt
        && QwenModelFiles.missing(in: VoiceSettings.qwenModelDirectory).isEmpty
        && QwenModelFiles.hasTokenizerCache(in: VoiceSettings.qwenModelDirectory)
}

private let sayURL = URL(fileURLWithPath: "/usr/bin/say")

/// QW42/QW40 (Stage 5 verifier gaps): an 8-bit directory made by `scripts/qwen/make-audio8-model.py`
/// outside `~/Library/Application Support/Taipo` (Owner decision 2026-11-25: none on the Mac).
private let stage5Audio8Directory = ProcessInfo.processInfo.environment["TAIPO_QWEN_AUDIO8_DIR"].map { URL(fileURLWithPath: $0) }

private var stage5Audio8Ready: Bool {
    stage5HelperBuilt && stage5Audio8Directory.map(QwenModelFiles.isValidAudio8) == true
}

private final class PidLog: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    func take(_ line: String) {
        guard line.contains("helper_launch"),
              let field = line.split(separator: " ").first(where: { $0.hasPrefix("pid=") }),
              let value = Int32(field.dropFirst(4)) else { return }
        lock.withLock { pid = value }
    }
    var current: Int32? { lock.withLock { pid } }
}

/// phys_footprint and its lifetime maximum (bytes).
private func usage(_ pid: Int32) -> (now: UInt64, peak: UInt64)? {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return rc == 0 ? (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint) : nil
}

private func footprint(_ pid: Int32) -> UInt64? { usage(pid)?.now }

/// A `Taipo.app/Contents` layout around the built helper (the helper finds its metallib there).
private func helperApp(in dir: URL) throws -> URL {
    let contents = dir.appendingPathComponent("Taipo.app/Contents")
    try FileManager.default.createDirectory(at: contents.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    let helper = contents.appendingPathComponent("Helpers/TaipoQwenHelper")
    try FileManager.default.copyItem(at: stage5Products.appendingPathComponent("TaipoQwenHelper"), to: helper)
    try FileManager.default.copyItem(
        at: stage5Products.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
        to: contents.appendingPathComponent("Resources/TaipoQwenHelper.metallib"))
    return helper
}

private func realQwen(_ helper: URL, model: URL, pids: PidLog = PidLog()) -> Qwen3ASRRecognizer {
    Qwen3ASRRecognizer(modelDirectory: model, helper: VoiceHelperConfiguration(executableURL: helper),
                       outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
                       scheduleIdle: { _, _ in {} }, onLog: { pids.take($0) })
}

/// Synthetic speech: the macOS voice Tingting (zh_CN) reads `ttsPhrase`, 16 kHz mono 16-bit. Not a
/// recording of a person; the phrase is illustrative.
private let ttsPhrase = "今天天气很好我们去公园散步"

private func ttsSamples(in dir: URL) throws -> [Float] {
    let wav = dir.appendingPathComponent("tts.wav")
    let say = Process()
    say.executableURL = sayURL
    say.arguments = ["-v", "Tingting", "-o", wav.path, "--data-format=LEI16@16000", ttsPhrase]
    try say.run()
    say.waitUntilExit()
    try #require(say.terminationStatus == 0, "say -v Tingting failed")
    let data = try Data(contentsOf: wav)
    func u32(_ i: Int) -> UInt32 { data.subdata(in: i ..< i + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
    func u16(_ i: Int) -> UInt16 { data.subdata(in: i ..< i + 2).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) } }
    var at = 12, samples: [Float] = [], format: (UInt16, UInt32, UInt16) = (0, 0, 0)
    while at + 8 <= data.count {
        let id = String(decoding: data.subdata(in: at ..< at + 4), as: UTF8.self)
        let size = Int(u32(at + 4))
        if id == "fmt " { format = (u16(at + 10), u32(at + 12), u16(at + 22)) }
        if id == "data" {
            var i = at + 8
            while i + 2 <= min(data.count, at + 8 + size) {
                samples.append(Float(Int16(bitPattern: u16(i))) / 32768)
                i += 2
            }
        }
        at += 8 + size + (size & 1)
    }
    try #require(format == (1, 16_000, 16) && samples.count > 16_000, "mono 16 kHz 16-bit, over 1 s")
    return samples
}

/// Character edit distance from `ttsPhrase`, punctuation and spaces dropped. Counts only (no text in logs).
private func ttsDistance(_ text: String) -> Int {
    let a = Array(ttsPhrase), b = Array(text.filter { $0.isLetter || $0.isNumber })
    var row = Array(0 ... b.count)
    for i in 1 ... a.count {
        var previous = row[0]
        row[0] = i
        for j in stride(from: 1, through: b.count, by: 1) {
            let current = row[j]
            row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
            previous = current
        }
    }
    return row[b.count]
}

/// At most 3 of the 13 characters wrong: the encoder works. A missing or random encoder gives
/// unrelated text or none.
private let ttsMaxDistance = 3

/// One real helper at a time: footprints and the TTS timing are per process, but several helpers at once
/// compete for the GPU.
@Suite("Spec 034 Stage 5: the built helper", .serialized)
struct QwenStage5RealHelperTests {
    @Test("QW42 (built TaipoQwenHelper, installed 4-bit model): a decision-only start is at least 100 MB (10^6 B) smaller in phys_footprint than a full start, still scores, and its first voice request loads the encoder and transcribes a generated tone",
          .enabled(if: stage5RealHelperReady, "build Packages/TaipoQwenHelper with xcodebuild and install the Qwen3-ASR model first"),
          .timeLimit(.minutes(3)))
    func qw42DecisionOnlyStartIsSmaller() async throws {
        let dir = try tempDir("real")
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = try helperApp(in: dir)

        func start(decisionOnly: Bool) async throws -> (Qwen3ASRRecognizer, Int32, UInt64) {
            let pids = PidLog()
            let qwen = Qwen3ASRRecognizer(modelDirectory: VoiceSettings.qwenModelDirectory,
                                          helper: VoiceHelperConfiguration(executableURL: helper),
                                          scheduleIdle: { _, _ in {} }, onLog: { pids.take($0) })
            if decisionOnly { try await qwen.loadForDecision() } else { try await qwen.load() }
            let pid = try #require(pids.current)
            return (qwen, pid, try #require(footprint(pid)))
        }

        let (full, _, fullBytes) = try await start(decisionOnly: false)
        await full.unloadAndWait()
        let (decision, pid, decisionBytes) = try await start(decisionOnly: true)
        #expect(decisionBytes + 100_000_000 <= fullBytes, "decision-only \(decisionBytes) B, full \(fullBytes) B")
        let scores = try #require(try await decision.scoreIfReady(prefix: DecisionPolicy.languagePrompt,
                                                                  texts: ["今天天氣很好", "金天天氣很好"], timeout: 10))
        #expect(scores.count == 2 && scores.allSatisfy(\.isFinite))
        // 1.8 s of a −30 dB square wave, then 0.2 s at −80 dB: loud enough for the Qwen speech gate, so
        // the request reaches the helper (generated, not speech).
        var tone: [Float] = []
        for (frames, db) in [(90, -30.0), (10, -80.0)] {
            let a = Float(pow(10, db / 20))
            for i in 0 ..< frames * 320 { tone.append(i % 2 == 0 ? a : -a) }
        }
        _ = try await decision.transcribe(tone)
        let after = try #require(footprint(pid))
        #expect(after > decisionBytes + 100_000_000, "the encoder is loaded: \(after) B")
        await decision.unloadAndWait()
    }

    @Test("QW42 (built TaipoQwenHelper, installed 4-bit model, macOS voice Tingting): the first voice request after a decision-only start uses the real encoder: a synthetic Chinese phrase is transcribed within 3 character edits, and as the voice-started helper transcribes it",
          .enabled(if: stage5RealHelperReady && FileManager.default.isExecutableFile(atPath: sayURL.path),
                   "build Packages/TaipoQwenHelper with xcodebuild and install the Qwen3-ASR model first"),
          .timeLimit(.minutes(3)))
    func qw42DecisionStartTranscribesLikeVoiceStart() async throws {
        let dir = try tempDir("tts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = try helperApp(in: dir)
        let samples = try ttsSamples(in: dir)

        let voice = realQwen(helper, model: VoiceSettings.qwenModelDirectory)
        try await voice.load()
        let voiceText = try await voice.transcribe(samples)
        await voice.unloadAndWait()

        let decision = realQwen(helper, model: VoiceSettings.qwenModelDirectory)
        try await decision.loadForDecision()
        #expect(try await decision.scoreIfReady(prefix: DecisionPolicy.languagePrompt, texts: ["今天天氣很好", "金天天氣很好"],
                                                timeout: 10)?.count == 2)
        let decisionText = try await decision.transcribe(samples)
        #expect(decision.helperLaunches == 1, "the decision's helper served the voice request")
        await decision.unloadAndWait()

        let voiceDistance = ttsDistance(voiceText), decisionDistance = ttsDistance(decisionText)
        // Counts and a Bool only: never the recognized text.
        let same = decisionText == voiceText
        print("QW42 tts edits voice=\(voiceDistance) decision=\(decisionDistance) of \(ttsPhrase.count); same=\(same)")
        #expect(voiceDistance <= ttsMaxDistance, "voice start: \(voiceDistance) edits, \(voiceText.count) characters")
        #expect(decisionDistance <= ttsMaxDistance, "decision-only start: \(decisionDistance) edits, \(decisionText.count) characters")
        #expect(same, "the same text from both starts")
    }

    @Test("QW42 (built TaipoQwenHelper, installed 4-bit model): a decision-only start applies the decision-only memoryLimit (non-encoder tensor bytes + 92,000,000 B): across 40 score requests of 3 short candidates, the lifetime peak phys_footprint grows less than the 92,000,000 B margin plus half the encoder's tensor bytes over the footprint at ready (a limit that counts the encoder lets the cache grow by the encoder's bytes more)",
          .enabled(if: stage5RealHelperReady, "build Packages/TaipoQwenHelper with xcodebuild and install the Qwen3-ASR model first"),
          .timeLimit(.minutes(3)))
    func qw42DecisionOnlyMemoryLimit() async throws {
        let bytes = try #require(QwenModelFiles.weightBytes(files: QwenModelFiles.weightFiles(in: VoiceSettings.qwenModelDirectory)))
        let bound = Int64(QwenModelFiles.memoryLimitMarginBytes + bytes.audioEncoder / 2)
        let dir = try tempDir("limit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = try helperApp(in: dir)
        let pids = PidLog()
        let qwen = realQwen(helper, model: VoiceSettings.qwenModelDirectory, pids: pids)
        try await qwen.loadForDecision()
        let pid = try #require(pids.current)
        let atReady = try #require(usage(pid))
        let ready = atReady.now
        // Illustrative candidates; the prefix and the lengths vary so the cache sees several shapes.
        let unit = ["今天天氣很好", "金天天氣很好", "今天天汽很好"]
        for round in 0 ..< 40 {
            let texts = unit.map { String(repeating: $0, count: 1 + round % 2) }
            let prefix = DecisionPolicy.languagePrompt + String(repeating: "上下文", count: round % 5)
            let scores = try #require(try await qwen.scoreIfReady(prefix: prefix, texts: texts, timeout: 10))
            #expect(scores.count == 3)
        }
        let peak = try #require(usage(pid)).peak
        await qwen.unloadAndWait()
        let growth = Int64(peak) - Int64(ready)
        print("QW42 decision-only ready=\(ready) B peak_at_ready=\(atReady.peak) B peak=\(peak) B growth=\(growth) B bound=\(bound) B")
        #expect(growth < bound, "ready \(ready) B, lifetime peak \(peak) B, growth \(growth) B, bound \(bound) B")
    }

    @Test("QW40 (built TaipoQwenHelper, an 8-bit directory in TAIPO_QWEN_AUDIO8_DIR): the helper quantizes audio_tower as the file says: a voice start and a decision-only start both load the 8-bit directory and transcribe a synthetic Chinese phrase within 3 character edits; the voice start's footprint at ready is at least 100 MB (10^6 B) below the 4-bit one's",
          .enabled(if: stage5Audio8Ready && FileManager.default.isExecutableFile(atPath: sayURL.path),
                   "build Packages/TaipoQwenHelper with xcodebuild and set TAIPO_QWEN_AUDIO8_DIR to a directory made by scripts/qwen/make-audio8-model.py"),
          .timeLimit(.minutes(3)))
    func qw40Audio8DirectoryLoads() async throws {
        let model = try #require(stage5Audio8Directory)
        let dir = try tempDir("audio8")
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = try helperApp(in: dir)
        let samples = try ttsSamples(in: dir)

        let pids = PidLog()
        let voice = realQwen(helper, model: model, pids: pids)
        try await voice.load()
        let voicePid = try #require(pids.current)
        let readyBytes = try #require(footprint(voicePid))
        let voiceText = try await voice.transcribe(samples)
        await voice.unloadAndWait()
        let decision = realQwen(helper, model: model)
        try await decision.loadForDecision()
        let decisionText = try await decision.transcribe(samples)
        await decision.unloadAndWait()
        let voiceEdits = ttsDistance(voiceText), decisionEdits = ttsDistance(decisionText)
        print("QW40 audio8 tts edits voice=\(voiceEdits) decision=\(decisionEdits) ready=\(readyBytes) B")
        #expect(voiceEdits <= ttsMaxDistance, "voice start: \(voiceEdits) edits")
        #expect(decisionEdits <= ttsMaxDistance, "decision-only start: \(decisionEdits) edits")

        if stage5RealHelperReady {
            let fourBitPids = PidLog()
            let fourBit = realQwen(helper, model: VoiceSettings.qwenModelDirectory, pids: fourBitPids)
            try await fourBit.load()
            let fourBitPid = try #require(fourBitPids.current)
            let fourBitBytes = try #require(footprint(fourBitPid))
            await fourBit.unloadAndWait()
            #expect(readyBytes + 100_000_000 <= fourBitBytes, "8-bit \(readyBytes) B, 4-bit \(fourBitBytes) B")
        }
    }
}
