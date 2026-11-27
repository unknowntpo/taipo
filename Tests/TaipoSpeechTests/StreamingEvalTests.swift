import AVFoundation
import Foundation
import TaipoIME
import TaipoSherpa
import TaipoSpeech
import Testing

private func taipoRepoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func findTaipoASRBinary() -> URL? {
    let root = taipoRepoRoot()
    let testBinSibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-asr")
    let candidates = [
        testBinSibling,
        root.appendingPathComponent(".build/debug/taipo-asr"),
        root.appendingPathComponent(".build/arm64-apple-macosx/debug/taipo-asr"),
        root.appendingPathComponent(".build/release/taipo-asr"),
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

private func writeSilentPCM16WAV(to url: URL, seconds: Double = 0.5) throws {
    let sampleRate = 16_000
    let numSamples = max(1, Int((seconds * Double(sampleRate)).rounded()))
    let dataSize = UInt32(numSamples * 2)
    var data = Data()
    data.append(contentsOf: "RIFF".utf8)
    var chunkSize = UInt32(36) + dataSize
    data.append(Data(bytes: &chunkSize, count: 4))
    data.append(contentsOf: "WAVEfmt ".utf8)
    var fmtSize: UInt32 = 16
    var audioFormat: UInt16 = 1
    var channels: UInt16 = 1
    var sr: UInt32 = UInt32(sampleRate)
    var byteRate: UInt32 = UInt32(sampleRate * 2)
    var blockAlign: UInt16 = 2
    var bitsPerSample: UInt16 = 16
    data.append(Data(bytes: &fmtSize, count: 4))
    data.append(Data(bytes: &audioFormat, count: 2))
    data.append(Data(bytes: &channels, count: 2))
    data.append(Data(bytes: &sr, count: 4))
    data.append(Data(bytes: &byteRate, count: 4))
    data.append(Data(bytes: &blockAlign, count: 2))
    data.append(Data(bytes: &bitsPerSample, count: 2))
    data.append(contentsOf: "data".utf8)
    var subchunk2 = dataSize
    data.append(Data(bytes: &subchunk2, count: 4))
    data.append(Data(count: Int(dataSize)))
    try data.write(to: url, options: .atomic)
}

private func runProcess(_ executable: URL, arguments: [String], currentDirectory: URL? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = executable
    proc.arguments = arguments
    if let currentDirectory { proc.currentDirectoryURL = currentDirectory }
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return (proc.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
}

@Test("Y1: ResultRecord round-trips streaming timing fields and keeps Spec 011 legacy JSONL compatibility")
func y1StreamingSchema() throws {
    let modernJSON = "{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.24,\"audio_seconds\":3.1,\"first_token_ms\":185.0,\"endpoint_latency_ms\":642.0,\"endpoints\":1,\"rule2_s\":0.6}"
    let legacyJSON = "{\"id\":\"s02\",\"engine\":\"apple\",\"text\":\"舊版\",\"seconds\":0.5,\"audio_seconds\":2.0}"
    let parsed = Corpus.results(jsonl: modernJSON + "\n" + legacyJSON)
    #expect(parsed.malformed == 0)

    let rec = try #require(parsed.records["s01"])
    #expect(rec.firstTokenMs == 185.0)
    #expect(rec.endpointLatencyMs == 642.0)
    #expect(rec.endpoints == 1)
    #expect(rec.rule2Seconds == 0.6)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try String(decoding: encoder.encode(rec), as: UTF8.self)
    #expect(encoded.contains("\"first_token_ms\""))
    #expect(encoded.contains("\"endpoint_latency_ms\""))
    #expect(encoded.contains("\"endpoints\""))
    #expect(encoded.contains("\"rule2_s\""))

    let legacy = try #require(parsed.records["s02"])
    #expect(legacy.firstTokenMs == nil)
    #expect(legacy.endpointLatencyMs == nil)
    #expect(legacy.endpoints == nil)
    #expect(legacy.rule2Seconds == nil)
}

@Test("Y2: MER_s2twp_filler runs s2twp before FillerFilter.clean, turning Example raw 4/8 into 0/8")
func y2MerS2twpFiller() {
    let ref = "這個 API 的 timeout 有點 short"
    let raw = "嗯 这个 API 的 timeout 有点 short"
    let s2twpMock: (String) -> String? = { text in
        text
            .replacingOccurrences(of: "这个", with: "這個")
            .replacingOccurrences(of: "有点", with: "有點")
    }
    let rawErrors = MER.errors(reference: ref, hypothesis: raw)
    #expect(rawErrors == (errors: 4, tokens: 8))

    let cleaned = EvalScoring.s2twpFillerText(raw, s2twp: s2twpMock)
    #expect(cleaned == "這個 API 的 timeout 有點 short")
    let finalErrors = MER.errors(reference: ref, hypothesis: cleaned)
    #expect(finalErrors == (errors: 0, tokens: 8))

    // Order sensitivity: s2twp runs BEFORE FillerFilter.clean so newly surfaced "呃" is removed
    let orderCleaned = EvalScoring.s2twpFillerText("E_FILLER你好") { text in
        text.replacingOccurrences(of: "E_FILLER", with: "呃 ")
    }
    #expect(orderCleaned == "你好")
}

@Test("Y3: PairedBootstrap SplitMix64 seed 2026 is deterministic and sensitive to seed and data flips")
func y3PairedBootstrap() throws {
    var goldenPrng = SplitMix64(seed: 2026)
    #expect(goldenPrng.next() == 0xdb9c_5598_9194_8d23)

    let champion = (1...20).map { i in SentenceTokenScore(id: "s\(i)", errors: i % 4 == 0 ? 1 : 0, tokens: 10) }
    let candidate = (1...20).map { i in SentenceTokenScore(id: "s\(i)", errors: i % 10 == 0 ? 1 : 0, tokens: 10) }

    let r1 = try PairedBootstrap.compare(champion: champion, candidate: candidate, iterations: 10_000, seed: 2026)
    let r2 = try PairedBootstrap.compare(champion: champion, candidate: candidate, iterations: 10_000, seed: 2026)
    #expect(r1 == r2)
    // champion has 5/200 = 0.025, candidate has 2/200 = 0.010 => delta = +0.015 (candidate better)
    #expect(abs(r1.deltaMER - 0.015) < 1e-9)
    #expect(r1.deltaCI95Lower <= r1.deltaMER && r1.deltaMER <= r1.deltaCI95Upper)
    #expect(r1.improvedCount == 4)
    #expect(r1.tiedCount == 15)
    #expect(r1.regressedCount == 1)

    // PairedBootstrap.singleMER checks: empty throws, zero-token safe, deterministic, seed-sensitive, non-degenerate CI
    #expect(throws: EvalError.emptyInputs) {
        _ = try PairedBootstrap.singleMER(scored: [])
    }
    let zeroTokenCI = try PairedBootstrap.singleMER(scored: [SentenceTokenScore(id: "z1", errors: 0, tokens: 0)], iterations: 100, seed: 2026)
    #expect(zeroTokenCI.mer == 0.0 && zeroTokenCI.ci95Lower == 0.0 && zeroTokenCI.ci95Upper == 0.0)

    // Positive control: different seed produces different bootstrap distribution on varied-length scores, and flipping 1 sentence changes counts
    let variedChamp = (1...20).map { i in SentenceTokenScore(id: "s\(i)", errors: i % 3 == 0 ? 2 : 0, tokens: 6 + (i % 7)) }
    let variedCand = (1...20).map { i in SentenceTokenScore(id: "s\(i)", errors: i % 5 == 0 ? 1 : 0, tokens: 6 + (i % 7)) }
    let singleA1 = try PairedBootstrap.singleMER(scored: variedChamp, iterations: 10_000, seed: 2026)
    let singleA2 = try PairedBootstrap.singleMER(scored: variedChamp, iterations: 10_000, seed: 2026)
    let singleB = try PairedBootstrap.singleMER(scored: variedChamp, iterations: 10_000, seed: 2027)
    #expect(singleA1 == singleA2)
    #expect(singleA1.ci95Lower > 0 && singleA1.ci95Lower < singleA1.mer && singleA1.mer < singleA1.ci95Upper && singleA1.ci95Upper < 1.0)
    #expect(singleA1.ci95Lower != singleB.ci95Lower || singleA1.ci95Upper != singleB.ci95Upper)

    let vSeedA = try PairedBootstrap.compare(champion: variedChamp, candidate: variedCand, iterations: 10_000, seed: 2026)
    let vSeedB = try PairedBootstrap.compare(champion: variedChamp, candidate: variedCand, iterations: 10_000, seed: 2027)
    #expect(vSeedA.deltaCI95Lower != vSeedB.deltaCI95Lower || vSeedA.deltaCI95Upper != vSeedB.deltaCI95Upper || vSeedA.probCandidateBetter != vSeedB.probCandidateBetter)

    // Denominator check: P(better) divides by iterations (200), never n (10), and ties do not count as better
    let tenChamp = (1...10).map { i in SentenceTokenScore(id: "t\(i)", errors: 1, tokens: 5) }
    let tenCand = (1...10).map { i in SentenceTokenScore(id: "t\(i)", errors: 0, tokens: 5) }
    let strictBetter = try PairedBootstrap.compare(champion: tenChamp, candidate: tenCand, iterations: 200, seed: 2026)
    #expect(strictBetter.probCandidateBetter == 1.0)
    let tieCompare = try PairedBootstrap.compare(champion: tenChamp, candidate: tenChamp, iterations: 200, seed: 2026)
    #expect(tieCompare.probCandidateBetter == 0.0)

    // Verify 95% CI quantiles (2.5% / 97.5%) match exact SplitMix64 bootstrap output (not 90% CI)
    let ci2k = try PairedBootstrap.singleMER(scored: variedChamp, iterations: 2_000, seed: 2026)
    var checkRng = SplitMix64(seed: 2026)
    var checkSamples: [Double] = []
    checkSamples.reserveCapacity(2_000)
    for _ in 0..<2_000 {
        var eSum = 0
        var tSum = 0
        for _ in 0..<variedChamp.count {
            let item = variedChamp[checkRng.nextInt(upperBound: variedChamp.count)]
            eSum += item.errors
            tSum += item.tokens
        }
        checkSamples.append(tSum == 0 ? 0.0 : Double(eSum) / Double(tSum))
    }
    checkSamples.sort()
    func exactQuantile(_ q: Double) -> Double {
        let pos = q * Double(checkSamples.count - 1)
        let lo = Int(floor(pos))
        let hi = min(checkSamples.count - 1, Int(ceil(pos)))
        if lo == hi { return checkSamples[lo] }
        return checkSamples[lo] + (pos - Double(lo)) * (checkSamples[hi] - checkSamples[lo])
    }
    #expect(abs(ci2k.ci95Lower - exactQuantile(0.025)) < 1e-12)
    #expect(abs(ci2k.ci95Upper - exactQuantile(0.975)) < 1e-12)

    var worseCandidate = candidate
    worseCandidate[0] = SentenceTokenScore(id: "s1", errors: 5, tokens: 10)
    let worse = try PairedBootstrap.compare(champion: champion, candidate: worseCandidate, iterations: 10_000, seed: 2026)
    #expect(worse.regressedCount == 2)
    #expect(worse.deltaMER < r1.deltaMER)
}

@Test("Y4: rule2_s passes into Sherpa config summary and percentile timing computes finite latency")
func y4Rule2ConfigAndTiming() throws {
    for rule2: Float in [0.5, 0.6, 0.7] {
        let summary = try SherpaOnlineRecognizer.validateConfig(
            decodingMethod: "greedy_search",
            bpeVocabPath: nil,
            hotwords: nil,
            rule2MinTrailingSilence: rule2
        )
        #expect(summary.rule2MinTrailingSilence == rule2)
    }

    // Verify rule2_s, decoding_method, and hotwords_file actually populate the C config struct
    let tmpCfgDir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y4-cfg-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpCfgDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpCfgDir) }
    let hwURL = tmpCfgDir.appendingPathComponent("hotwords.txt")
    let vocabURL = tmpCfgDir.appendingPathComponent("bpe.vocab")
    try Data("API :2.0\n".utf8).write(to: hwURL)
    try Data("<blk>\t0.0\n".utf8).write(to: vocabURL)
    let cfgSummary = try SherpaOnlineRecognizer.validateConfig(
        decodingMethod: "modified_beam_search",
        bpeVocabPath: vocabURL.path,
        hotwords: SherpaHotwordsConfig(filePath: hwURL.path, score: 1.5, bpeVocabPath: vocabURL.path),
        rule2MinTrailingSilence: 0.55
    )
    let (cCfg, allocated) = SherpaOnlineRecognizer.makeCConfig(
        encoderPath: "/tmp/enc.onnx",
        decoderPath: "/tmp/dec.onnx",
        joinerPath: "/tmp/join.onnx",
        tokensPath: "/tmp/tok.txt",
        summary: cfgSummary,
        rule1MinTrailingSilence: 2.4
    )
    defer { SherpaOnlineRecognizer.freeCConfig(allocated) }
    #expect(cCfg.rule2_min_trailing_silence == 0.55)
    #expect(cCfg.rule1_min_trailing_silence == 2.4)
    #expect(cCfg.decoding_method.map { String(cString: $0) } == "modified_beam_search")
    #expect(cCfg.hotwords_file.map { String(cString: $0) } == hwURL.path)
    #expect(cCfg.hotwords_score == 1.5)
    #expect(cCfg.model_config.modeling_unit.map { String(cString: $0) } == "cjkchar+bpe")
    #expect(cCfg.model_config.bpe_vocab.map { String(cString: $0) } == vocabURL.path)
    #expect(cCfg.max_active_paths == 4)
    #expect(cCfg.rule3_min_utterance_length == 20.0)

    let p50 = EvalScoring.nearestRankPercentile([620, 410, 580, 900, 510], percentile: 50)
    let p95 = EvalScoring.nearestRankPercentile([620, 410, 580, 900, 510], percentile: 95)
    #expect(p50 == 580)
    #expect(p95 == 900)

    // When local sherpa runtime + model exist on this Mac, test empty, tone (ep==0), and real synthesized speech (ep>=1)
    let lib = SherpaOnlineRecognizer.defaultLibraryURL.path
    let dir = SherpaOnlineRecognizer.defaultModelDirectory
    if FileManager.default.fileExists(atPath: lib),
       FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder-epoch-99-avg-1.int8.onnx").path) {
        let rec = try SherpaOnlineRecognizer(
            libraryPath: lib,
            encoderPath: dir.appendingPathComponent("encoder-epoch-99-avg-1.int8.onnx").path,
            decoderPath: dir.appendingPathComponent("decoder-epoch-99-avg-1.onnx").path,
            joinerPath: dir.appendingPathComponent("joiner-epoch-99-avg-1.int8.onnx").path,
            tokensPath: dir.appendingPathComponent("tokens.txt").path,
            numThreads: 2,
            decodingMethod: "greedy_search",
            rule2MinTrailingSilence: 0.5
        )
        #expect(rec.configSummary.rule2MinTrailingSilence == 0.5)

        let emptyOut = try rec.transcribeStreaming(samples: [])
        #expect(emptyOut.text.isEmpty && emptyOut.endpointsTriggered == 0 && emptyOut.firstTokenMs == nil && emptyOut.endpointLatencyMs == nil)

        let toneSamples = (0..<16_000).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 0.02) }
        let toneOut = try rec.transcribeStreaming(samples: toneSamples, chunkSize: 1600, trailingSilenceSeconds: 1.0)
        #expect(toneOut.chunkDecodeMs.count == 20)
        #expect(toneOut.endpointsTriggered == 0)
        #expect(toneOut.endpointLatencyMs == nil)

        let speechWav = tmpCfgDir.appendingPathComponent("y4_speech.wav")
        let sayResult = try runProcess(
            URL(fileURLWithPath: "/usr/bin/say"),
            arguments: ["-v", "Meijia", "-o", speechWav.path, "--file-format=WAVE", "--data-format=LEI16@16000", "今天天氣真好測試語音辨識系統"]
        )
        #expect(sayResult.status == 0)
        let audioFile = try AVAudioFile(forReading: speechWav)
        let pcmBuf = try #require(AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(audioFile.length)))
        try audioFile.read(into: pcmBuf)
        let chanPtr = try #require(pcmBuf.floatChannelData?[0])
        let leadingSilence = Array(repeating: Float(0), count: 8_000) // 0.5s silence before speech -> first token cannot be chunk 0
        let speechSamples = leadingSilence + Array(UnsafeBufferPointer(start: chanPtr, count: Int(pcmBuf.frameLength)))
        let speechOut = try rec.transcribeStreaming(samples: speechSamples, chunkSize: 1600, trailingSilenceSeconds: 1.0)
        #expect(speechOut.endpointsTriggered >= 1)
        let epLatency = try #require(speechOut.endpointLatencyMs)
        let firstTok = try #require(speechOut.firstTokenMs)
        #expect(epLatency > 0 && epLatency.isFinite)
        #expect(firstTok > 0 && firstTok.isFinite)
        #expect(firstTok > (speechOut.chunkDecodeMs.first ?? 0) * 1.5)
        #expect(speechOut.endpointsTriggered <= 3)
        let totalChunkMs = speechOut.chunkDecodeMs.reduce(0, +)
        #expect(epLatency < totalChunkMs * 0.5)

        // Blocking 2 (bridge side): real speech with trailingSilenceSeconds=0 triggers 0 endpoints and returns nil endpointLatencyMs
        let shortSpeechWav = tmpCfgDir.appendingPathComponent("y4_noep.wav")
        let shortSay = try runProcess(
            URL(fileURLWithPath: "/usr/bin/say"),
            arguments: ["-v", "Meijia", "-o", shortSpeechWav.path, "--file-format=WAVE", "--data-format=LEI16@16000", "測試語音"]
        )
        #expect(shortSay.status == 0)
        let shortFile = try AVAudioFile(forReading: shortSpeechWav)
        let shortBuf = try #require(AVAudioPCMBuffer(pcmFormat: shortFile.processingFormat, frameCapacity: AVAudioFrameCount(shortFile.length)))
        try shortFile.read(into: shortBuf)
        let shortPtr = try #require(shortBuf.floatChannelData?[0])
        let rawShort = Array(UnsafeBufferPointer(start: shortPtr, count: Int(shortBuf.frameLength)))
        let lastAudibleIdx = rawShort.lastIndex(where: { abs($0) >= 0.005 }) ?? (rawShort.count - 1)
        let trimmedSpeech = Array(rawShort[...lastAudibleIdx])
        let noEpOut = try rec.transcribeStreaming(samples: trimmedSpeech, chunkSize: 1600, trailingSilenceSeconds: 0.0)
        #expect(!noEpOut.text.isEmpty)
        #expect(noEpOut.endpointsTriggered == 0)
        #expect(noEpOut.endpointLatencyMs == nil)
    }

    // Blocking 2 (CLI side) + ED3 wiring: endpoints==0 rows do not pollute ep50/ep95 or PASS_PROMOTE, and ep50>300 triggers HOLD_REVIEW
    let bin = try #require(findTaipoASRBinary())
    let repoRoot = taipoRepoRoot()
    let tmpCLI = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y4-cli-\(UUID().uuidString)")
    let cliResDir = tmpCLI.appendingPathComponent("results")
    try FileManager.default.createDirectory(at: cliResDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpCLI) }

    let tsvLines = (1...300).map { String(format: "s%03d\t測試", $0) }.joined(separator: "\n") + "\n"
    try Data(tsvLines.utf8).write(to: tmpCLI.appendingPathComponent("sentences.tsv"))
    let firstWav = tmpCLI.appendingPathComponent("s001.wav")
    try writeSilentPCM16WAV(to: firstWav, seconds: 0.05)
    for i in 2...300 {
        let linkURL = tmpCLI.appendingPathComponent(String(format: "s%03d.wav", i))
        try FileManager.default.linkItem(at: firstWav, to: linkURL)
    }

    let jsonlURL = cliResDir.appendingPathComponent("zipformer-int8-greedy.jsonl")
    let mixedEpLines = (1...300).map { i -> String in
        let id = String(format: "s%03d", i)
        if i <= 270 {
            return "{\"id\":\"\(id)\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.5,\"endpoints\":1,\"endpoint_latency_ms\":10.0}"
        } else {
            return "{\"id\":\"\(id)\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.5,\"endpoints\":0,\"endpoint_latency_ms\":99999.0}"
        }
    }.joined(separator: "\n") + "\n"
    try Data(mixedEpLines.utf8).write(to: jsonlURL)

    let sumA = tmpCLI.appendingPathComponent("sumA.json")
    let runA = try runProcess(
        bin,
        arguments: ["score", "--dir", tmpCLI.path, "--tier", "public_tier1", "--engine", "zipformer-int8-greedy", "--summary-out", sumA.path],
        currentDirectory: repoRoot
    )
    #expect(runA.status == 0)
    let objA = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sumA)) as? [String: Any])
    #expect(objA["endpoint_p50_ms"] as? Double == 10.0)
    #expect(objA["endpoint_p95_ms"] as? Double == 10.0)
    #expect(objA["verdict"] as? String == "PASS_PROMOTE")

    let slowEpLines = (1...300).map { i -> String in
        let id = String(format: "s%03d", i)
        return "{\"id\":\"\(id)\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.5,\"endpoints\":1,\"endpoint_latency_ms\":300.1}"
    }.joined(separator: "\n") + "\n"
    try Data(slowEpLines.utf8).write(to: jsonlURL)

    let sumB = tmpCLI.appendingPathComponent("sumB.json")
    let runB = try runProcess(
        bin,
        arguments: ["score", "--dir", tmpCLI.path, "--tier", "public_tier1", "--engine", "zipformer-int8-greedy", "--summary-out", sumB.path],
        currentDirectory: repoRoot
    )
    #expect(runB.status == 0)
    let objB = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sumB)) as? [String: Any])
    #expect(objB["endpoint_p50_ms"] as? Double == 300.1)
    #expect(objB["verdict"] as? String == "HOLD_REVIEW")
}

@Test("Y5: Anonymous ErrorBreakdown separates simplified, zh homophone, en OOV, omission, and insertion")
func y5ErrorBreakdown() {
    let ref = "這個 API 的 timeout 有點 short"

    let bSimplified = ErrorBreakdown.classify(
        reference: ref,
        rawHypothesis: "这个 API 的 timeout 有点 short",
        s2twpHypothesis: ref,
        s2twpFillerHypothesis: ref
    )
    #expect(bSimplified.simplifiedResidual == 3)
    #expect(bSimplified.zhHomophoneOrNear == 0)

    let bZh = ErrorBreakdown.classify(
        reference: "測試系統語音",
        rawHypothesis: "測是系統語音",
        s2twpHypothesis: "測是系統語音",
        s2twpFillerHypothesis: "測是系統語音"
    )
    #expect(bZh.zhHomophoneOrNear == 1)

    let bEn = ErrorBreakdown.classify(
        reference: ref,
        rawHypothesis: "這個 api 的 time 的 short",
        s2twpHypothesis: "這個 api 的 time 的 short",
        s2twpFillerHypothesis: "這個 api 的 time 的 short"
    )
    #expect(bEn.enTermOovOrSplit >= 1)

    let bOmit = ErrorBreakdown.classify(
        reference: ref,
        rawHypothesis: "這個 API 的 有點 short",
        s2twpHypothesis: "這個 API 的 有點 short",
        s2twpFillerHypothesis: "這個 API 的 有點 short"
    )
    #expect(bOmit.omissionOrTruncation == 1)

    let bIns = ErrorBreakdown.classify(
        reference: ref,
        rawHypothesis: "嗯 這個 API 的 timeout 有點 太 short",
        s2twpHypothesis: "嗯 這個 API 的 timeout 有點 太 short",
        s2twpFillerHypothesis: "這個 API 的 timeout 有點 太 short"
    )
    #expect(bIns.insertionOrFillerMiss >= 2) // 1 filler filtered + 1 "太" inserted

    let bSum = ErrorBreakdown.sum([
        ErrorBreakdown(simplifiedResidual: 1, zhHomophoneOrNear: 2, enTermOovOrSplit: 3, omissionOrTruncation: 4, insertionOrFillerMiss: 5),
        ErrorBreakdown(simplifiedResidual: 10, zhHomophoneOrNear: 20, enTermOovOrSplit: 30, omissionOrTruncation: 40, insertionOrFillerMiss: 50),
    ])
    #expect(bSum == ErrorBreakdown(simplifiedResidual: 11, zhHomophoneOrNear: 22, enTermOovOrSplit: 33, omissionOrTruncation: 44, insertionOrFillerMiss: 55))
}

@Test("Y6: OptionABudgetCheck enforces decimal 430 / 450 / 1050 MB ceilings with positive controls")
func y6OptionABudget() {
    let passB3 = OptionABudgetReport.evaluate(pureAcousticMB: 380.4, postConcurrentMB: 395.1, processPeakMB: 961.8)
    #expect(passB3.budgetOk == true)
    #expect(passB3.pureAcousticOk && passB3.postConcurrentOk && passB3.processPeakOk)

    let boundaryPass = OptionABudgetReport.evaluate(pureAcousticMB: 430.0, postConcurrentMB: 450.0, processPeakMB: 1050.0)
    #expect(boundaryPass.budgetOk == true)

    let failAcoustic = OptionABudgetReport.evaluate(pureAcousticMB: 430.1, postConcurrentMB: 440.0, processPeakMB: 980.0)
    #expect(failAcoustic.budgetOk == false)
    #expect(failAcoustic.pureAcousticOk == false)

    let failConc = OptionABudgetReport.evaluate(pureAcousticMB: 400.0, postConcurrentMB: 450.1, processPeakMB: 980.0)
    #expect(failConc.budgetOk == false)
    #expect(failConc.postConcurrentOk == false)

    let failPeak = OptionABudgetReport.evaluate(pureAcousticMB: 400.0, postConcurrentMB: 420.0, processPeakMB: 1050.1)
    #expect(failPeak.budgetOk == false)
    #expect(failPeak.processPeakOk == false)
}

@Test("Y7: Asymmetric 50/300 gate triggers EARLY_ELIMINATED at n=50 CI_lo > 12%, else UNDERPOWERED until n=300")
func y7AsymmetricGate() {
    let ciBad = SingleBootstrapCI(mer: 0.16, ci95Lower: 0.121, ci95Upper: 0.21)
    #expect(EvalGate.evaluate(tier: .privateHoldoutTier2, isSynthetic: false, scoredCount: 50, candidateCI: ciBad, comparison: nil) == .earlyEliminated)

    // Still 49 sentences -> underpowered, wait for at least 50
    #expect(EvalGate.evaluate(tier: .privateHoldoutTier2, isSynthetic: false, scoredCount: 49, candidateCI: ciBad, comparison: nil) == .underpoweredInconclusive)

    let ciBorderOk = SingleBootstrapCI(mer: 0.15, ci95Lower: 0.120, ci95Upper: 0.19)
    #expect(EvalGate.evaluate(tier: .privateHoldoutTier2, isSynthetic: false, scoredCount: 50, candidateCI: ciBorderOk, comparison: nil) == .underpoweredInconclusive)
    #expect(EvalGate.evaluate(tier: .privateHoldoutTier2, isSynthetic: false, scoredCount: 299, candidateCI: ciBorderOk, comparison: nil) == .underpoweredInconclusive)

    let ciPromote = SingleBootstrapCI(mer: 0.065, ci95Lower: 0.045, ci95Upper: 0.085)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciPromote, comparison: nil) == .passPromote)

    // Full n >= 300 boundary matrix (0.08, 0.12, -0.04, ED3 p50=300 / p95=500 ms)
    let ciAt8 = SingleBootstrapCI(mer: 0.08, ci95Lower: 0.06, ci95Upper: 0.10)
    let ciOver8 = SingleBootstrapCI(mer: 0.0801, ci95Lower: 0.06, ci95Upper: 0.10)
    let ciAt12 = SingleBootstrapCI(mer: 0.12, ci95Lower: 0.095, ci95Upper: 0.145)
    let ciOver12 = SingleBootstrapCI(mer: 0.1201, ci95Lower: 0.095, ci95Upper: 0.15)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciAt8, comparison: nil) == .passPromote)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciOver8, comparison: nil) == .holdReview)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciAt12, comparison: nil) == .holdReview)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciOver12, comparison: nil) == .failStopLoss)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciBad, comparison: nil) == .failStopLoss)

    let cmpBorderPass = BootstrapComparison(
        scoredCount: 300, championMER: 0.06, candidateMER: 0.10, deltaMER: -0.04,
        deltaCI95Lower: -0.04, deltaCI95Upper: -0.02, probCandidateBetter: 0.0,
        improvedCount: 0, tiedCount: 280, regressedCount: 20
    )
    let cmpBorderHold = BootstrapComparison(
        scoredCount: 300, championMER: 0.06, candidateMER: 0.10, deltaMER: -0.04,
        deltaCI95Lower: -0.0401, deltaCI95Upper: -0.02, probCandidateBetter: 0.0,
        improvedCount: 0, tiedCount: 280, regressedCount: 20
    )
    let ci10 = SingleBootstrapCI(mer: 0.10, ci95Lower: 0.08, ci95Upper: 0.12)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ci10, comparison: cmpBorderPass) == .passPromote)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ci10, comparison: cmpBorderHold) == .holdReview)

    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciPromote, comparison: nil, endpointP50Ms: 300.0, endpointP95Ms: 500.0) == .passPromote)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciPromote, comparison: nil, endpointP50Ms: 300.1, endpointP95Ms: 400.0) == .holdReview)
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: false, scoredCount: 300, candidateCI: ciPromote, comparison: nil, endpointP50Ms: 200.0, endpointP95Ms: 500.1) == .holdReview)
}

@Test("Y8: --set synth forces SYNTH_SMOKE_ONLY even when n >= 300 and MER looks low")
func y8SynthSmokeOnly() throws {
    let ciGreat = SingleBootstrapCI(mer: 0.01, ci95Lower: 0.005, ci95Upper: 0.02)
    let cmp = BootstrapComparison(
        scoredCount: 350, championMER: 0.10, candidateMER: 0.01,
        deltaMER: 0.09, deltaCI95Lower: 0.07, deltaCI95Upper: 0.11,
        probCandidateBetter: 1.0, improvedCount: 40, tiedCount: 310, regressedCount: 0
    )
    #expect(EvalGate.evaluate(tier: .publicTier1, isSynthetic: true, scoredCount: 350, candidateCI: ciGreat, comparison: cmp) == .synthSmokeOnly)

    let bin = try #require(findTaipoASRBinary())
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y8-\(UUID().uuidString)")
    let synthRes = tmp.appendingPathComponent("synth/results")
    try FileManager.default.createDirectory(at: synthRes, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("s01\t測試\n".utf8).write(to: tmp.appendingPathComponent("sentences.tsv"))
    try writeSilentPCM16WAV(to: tmp.appendingPathComponent("synth/s01.wav"), seconds: 0.2)
    let jsonl = "{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.2}\n"
    try Data(jsonl.utf8).write(to: synthRes.appendingPathComponent("zipformer-int8-greedy.jsonl"))
    let sumURL = tmp.appendingPathComponent("summary.json")

    let res = try runProcess(
        bin,
        arguments: ["score", "--set", "synth", "--dir", tmp.path, "--tier", "public_tier1", "--engine", "zipformer-int8-greedy", "--summary-out", sumURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(res.status == 0)
    let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sumURL)) as? [String: Any])
    #expect(obj["verdict"] as? String == "SYNTH_SMOKE_ONLY")
}

@Test("Y9: Mismatched sentence IDs or tampered CorpusManifest hashes fail closed")
func y9MismatchAndTamper() throws {
    let s1 = [SentenceTokenScore(id: "s01", errors: 0, tokens: 5), SentenceTokenScore(id: "s02", errors: 1, tokens: 5)]
    let s2 = [SentenceTokenScore(id: "s01", errors: 0, tokens: 5)]
    #expect(throws: EvalError.idMismatch(missingInCandidate: ["s02"], extraInCandidate: [])) {
        try PairedBootstrap.compare(champion: s1, candidate: s2)
    }
    let sExtra = [SentenceTokenScore(id: "s01", errors: 0, tokens: 5), SentenceTokenScore(id: "s02", errors: 1, tokens: 5), SentenceTokenScore(id: "s03", errors: 0, tokens: 5)]
    #expect(throws: EvalError.idMismatch(missingInCandidate: [], extraInCandidate: ["s03"])) {
        try PairedBootstrap.compare(champion: s1, candidate: sExtra)
    }

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y9-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let sentURL = tmp.appendingPathComponent("sentences.tsv")
    let wavURL = tmp.appendingPathComponent("s01.wav")
    try Data("s01\t測試\n".utf8).write(to: sentURL)
    try Data("FAKE_WAV_BYTES_1".utf8).write(to: wavURL)

    let manifest = try CorpusManifest.build(tier: .publicTier1, sentencesURL: sentURL, wavURLs: ["s01": wavURL])
    try manifest.verify(sentencesURL: sentURL, wavURLs: ["s01": wavURL])

    // Extra wav ID must fail
    #expect(throws: EvalError.self) {
        try manifest.verify(sentencesURL: sentURL, wavURLs: ["s01": wavURL, "s02": wavURL])
    }

    // Tamper sentences.tsv must fail
    try Data("s01\t竄改\n".utf8).write(to: sentURL)
    #expect(throws: EvalError.self) {
        try manifest.verify(sentencesURL: sentURL, wavURLs: ["s01": wavURL])
    }
    try Data("s01\t測試\n".utf8).write(to: sentURL)

    // Tamper 1 byte in wav and verify fails closed + corpus_sha256 reflects WAV content
    try Data("FAKE_WAV_BYTES_2".utf8).write(to: wavURL)
    let manifest2 = try CorpusManifest.build(tier: .publicTier1, sentencesURL: sentURL, wavURLs: ["s01": wavURL])
    #expect(manifest2.corpusSha256 != manifest.corpusSha256)
    #expect(throws: EvalError.self) {
        try manifest.verify(sentencesURL: sentURL, wavURLs: ["s01": wavURL])
    }

    // Tampered corpus_sha256 field fails manifest.verify even when sentences and WAV match
    let rawManifestJSON = String(decoding: try JSONEncoder().encode(manifest2), as: UTF8.self)
    let tamperedManifestJSON = rawManifestJSON.replacingOccurrences(
        of: manifest2.corpusSha256,
        with: String(repeating: "0", count: 64)
    )
    let tamperedCorpus = try JSONDecoder().decode(CorpusManifest.self, from: Data(tamperedManifestJSON.utf8))
    #expect(throws: EvalError.self) {
        try tamperedCorpus.verify(sentencesURL: sentURL, wavURLs: ["s01": wavURL])
    }

    // CLI --verify-manifest fails closed after WAV tampering and refuses to write summary
    let bin = try #require(findTaipoASRBinary())
    let resDir = tmp.appendingPathComponent("results")
    try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
    try writeSilentPCM16WAV(to: wavURL, seconds: 0.2)
    try Data("{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.2}\n".utf8)
        .write(to: resDir.appendingPathComponent("zipformer-int8-greedy.jsonl"))
    let manifestURL = tmp.appendingPathComponent("manifest.json")
    let mkManifest = try runProcess(
        bin,
        arguments: ["manifest", "--dir", tmp.path, "--tier", "public_tier1", "--manifest-out", manifestURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(mkManifest.status == 0)

    try writeSilentPCM16WAV(to: wavURL, seconds: 0.3)
    let outSummaryURL = tmp.appendingPathComponent("out-summary.json")
    let failedScore = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--tier", "public_tier1", "--verify-manifest", manifestURL.path, "--engine", "zipformer-int8-greedy", "--summary-out", outSummaryURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(failedScore.status != 0)
    #expect(!FileManager.default.fileExists(atPath: outSummaryURL.path))
}

@Test("Y10: Malformed JSONL, duplicate IDs, and silent empty hypotheses handle gracefully without crash")
func y10MalformedAndSilent() {
    let jsonl = """
    {"id":"s01","engine":"zipformer-int8-greedy","text":"第一次","seconds":0.2}
    not-json
    {"id":"s01","engine":"zipformer-int8-greedy","text":"","seconds":0.1,"endpoints":0}
    """
    let parsed = Corpus.results(jsonl: jsonl)
    #expect(parsed.malformed == 1)
    #expect(parsed.records["s01"]?.text == "")
    #expect(parsed.records["s01"]?.endpoints == 0)
    #expect(parsed.records["s01"]?.firstTokenMs == nil)
    #expect(MER.rate(reference: "今天天氣", hypothesis: parsed.records["s01"]?.text ?? "") == 1.0)
}

@Test("Y11: Missing sherpa-onnx runtime or missing model files fail loudly with readable error")
func y11MissingRuntimeOrModel() {
    #expect(throws: SherpaBridgeError.missingRuntime("/nonexistent/libsherpa-onnx-c-api.dylib")) {
        try SherpaOnlineRecognizer.validatePaths(
            libraryPath: "/nonexistent/libsherpa-onnx-c-api.dylib",
            modelFiles: ["/nonexistent/encoder.onnx"]
        )
    }

    let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("dummy-lib-\(UUID().uuidString).dylib")
    FileManager.default.createFile(atPath: tmpFile.path, contents: Data())
    #expect(throws: SherpaBridgeError.missingModelFiles(["/nonexistent/encoder.onnx"])) {
        try SherpaOnlineRecognizer.validatePaths(
            libraryPath: tmpFile.path,
            modelFiles: ["/nonexistent/encoder.onnx"]
        )
    }
}

@Test("Y12: Failing or mismatched s2twp degrades cleanly to nil rather than masquerading raw text as s2twp")
func y12S2twpDegradesToNil() throws {
    let inputs = ["这个测试", "那只猫"]
    let brokenLineCount = EvalScoring.resolveS2twpBatch(inputs) { _ in ["只有一行"] }
    #expect(brokenLineCount == nil)

    let failed = EvalScoring.resolveS2twpBatch(inputs) { _ in nil }
    #expect(failed == nil)

    let ok = EvalScoring.resolveS2twpBatch(inputs) { xs in xs.map { $0.replacingOccurrences(of: "这个", with: "這個") } }
    #expect(ok == ["這個测试", "那只猫"])

    // Real CLI verification: running score from a dir without scripts/asr/s2twp.py leaves mer_s2twp_filler nil
    let bin = try #require(findTaipoASRBinary())
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y12-\(UUID().uuidString)")
    let resDir = tmp.appendingPathComponent("results")
    try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("s01\t這個測試\n".utf8).write(to: tmp.appendingPathComponent("sentences.tsv"))
    try writeSilentPCM16WAV(to: tmp.appendingPathComponent("s01.wav"))
    let jsonl = "{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"这个测试\",\"seconds\":0.05,\"audio_seconds\":0.5}\n"
    try Data(jsonl.utf8).write(to: resDir.appendingPathComponent("zipformer-int8-greedy.jsonl"))
    let summaryURL = tmp.appendingPathComponent("summary.json")

    let res = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--tier", "public_tier1", "--engine", "zipformer-int8-greedy", "--summary-out", summaryURL.path],
        currentDirectory: tmp
    )
    #expect(res.status == 0)
    let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: summaryURL)) as? [String: Any])
    let merRaw = try #require(obj["mer_raw"] as? Double)
    #expect(merRaw > 0)
    #expect(obj["mer_s2twp_filler"] == nil)
    #expect(obj["candidate_ci95"] == nil)
    #expect(obj["verdict"] as? String == "UNDERPOWERED_INCONCLUSIVE")
    let eb = try #require(obj["error_breakdown"] as? [String: Any])
    #expect(eb["zh_homophone_or_near"] as? Int == 0)
    #expect(res.stdout.contains("s2twpFillerMER=nil"))
}

@Test("Y15: PublicEvalSummary JSON encodes all required provenance and CI fields")
func y15PublicEvalSummarySchema() throws {
    let summary = PublicEvalSummary(
        gitCommit: "08a42b9f8897f1bf8628086d9bf882afa7a373e6",
        gitDirty: false,
        hwModel: "MacBookPro18,3",
        osVersion: "26.3",
        corpusSha256: "abc123def456",
        tier: .publicTier1,
        engine: "zipformer-int8-beam",
        scoredCount: 300,
        rule2Seconds: 0.6,
        verdict: .passPromote,
        merRaw: 0.14,
        merS2twpFiller: 0.065,
        candidateCI95: [0.05, 0.08],
        deltaCI95: [-0.025, 0.005],
        rtf: 0.041,
        firstTokenP50Ms: 140.0,
        endpointP50Ms: 22.0,
        endpointP95Ms: 45.0,
        optionABudget: OptionABudgetReport.evaluate(pureAcousticMB: 379.3, postConcurrentMB: 392.9, processPeakMB: 956.6),
        errorBreakdown: ErrorBreakdown(simplifiedResidual: 12, zhHomophoneOrNear: 8, enTermOovOrSplit: 5, omissionOrTruncation: 2, insertionOrFillerMiss: 1)
    )
    let data = try JSONEncoder().encode(summary)
    let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let requiredKeys = [
        "git_commit", "git_dirty", "hw_model", "os_version", "corpus_sha256",
        "tier", "scored_count", "rule2_s", "verdict", "delta_ci95",
    ]
    for key in requiredKeys {
        #expect(obj[key] != nil, "missing required key: \(key)")
    }
}

@Test("Y16: PrivacyScanner blocks /Users/<name>/ paths and injected private sentence markers with positive control")
func y16PrivacyScanner() throws {
    let cleanJSON = "{\"tier\":\"private_holdout_tier2\",\"scored_count\":300,\"verdict\":\"PASS_PROMOTE\"}"
    let privateMarker = "獨特私有測試敏感字串_XYZ987"
    try PrivacyScanner.scan(cleanJSON, forbiddenSnippets: [privateMarker])

    // Boundary on snippet minimum length (3 chars ignored, 4 chars blocked)
    try PrivacyScanner.scan("{\"key\":\"ABC\"}", forbiddenSnippets: ["ABC"])
    #expect(throws: EvalError.self) {
        try PrivacyScanner.scan("{\"key\":\"ABCD\"}", forbiddenSnippets: ["ABCD"])
    }

    let syntheticHomePath = "/Users" + "/fixture/Library/Application Support/Taipo"
    #expect(PrivacyScanner.redactHomePath(syntheticHomePath) == "~/Library/Application Support/Taipo")
    #expect(PrivacyScanner.redactHomePath(FileManager.default.homeDirectoryForCurrentUser.path + "/foo") == "~/foo")
    #expect(throws: EvalError.self) {
        try PrivacyScanner.scan("{\"path\":\"\(syntheticHomePath)\"}", forbiddenSnippets: [privateMarker])
    }
    #expect(throws: EvalError.self) {
        try PrivacyScanner.scan("{\"leak\":\"\(privateMarker)\"}", forbiddenSnippets: [privateMarker])
    }

    // Real CLI verification: stdout and summary.json hide markers and redact /Users/<name>/; --show-worst reveals marker (positive control)
    let bin = try #require(findTaipoASRBinary())
    let repoRoot = taipoRepoRoot()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y16-\(UUID().uuidString)")
    let resDir = tmp.appendingPathComponent("results")
    try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("s01\t\(privateMarker)\n".utf8).write(to: tmp.appendingPathComponent("sentences.tsv"))
    try writeSilentPCM16WAV(to: tmp.appendingPathComponent("s01.wav"))
    let jsonl = "{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"錯誤\(privateMarker)\",\"seconds\":0.05,\"audio_seconds\":0.5}\n"
    try Data(jsonl.utf8).write(to: resDir.appendingPathComponent("zipformer-int8-greedy.jsonl"))
    let summaryURL = tmp.appendingPathComponent("summary.json")

    let pubRun = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--tier", "public_tier1", "--engine", "zipformer-int8-greedy", "--summary-out", summaryURL.path],
        currentDirectory: repoRoot
    )
    #expect(pubRun.status == 0)
    try PrivacyScanner.scan(pubRun.stdout, forbiddenSnippets: [privateMarker])
    try PrivacyScanner.scan(try String(contentsOf: summaryURL, encoding: .utf8), forbiddenSnippets: [privateMarker])

    let defaultLegacyRun = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path],
        currentDirectory: repoRoot
    )
    #expect(defaultLegacyRun.status == 0)
    try PrivacyScanner.scan(defaultLegacyRun.stdout, forbiddenSnippets: [privateMarker])

    let worstRun = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--show-worst"],
        currentDirectory: repoRoot
    )
    #expect(worstRun.status == 0)
    #expect(worstRun.stdout.contains(privateMarker))

    // Blocking 1 (B2): stderr error paths must redact /Users/<name>/ across both SherpaBridgeError and Foundation file errors
    let syntheticHome = "/Users" + "/fixture"
    let rtErrRun = try runProcess(
        bin,
        arguments: ["transcribe", "--dir", tmp.path, "--engine", "zipformer-int8-greedy", "--runtime-dir", "\(syntheticHome)/fake-rt", "--model-dir", "\(syntheticHome)/fake-model"],
        currentDirectory: repoRoot
    )
    #expect(rtErrRun.status != 0)
    #expect(rtErrRun.stderr.contains("~/fake-rt"))
    try PrivacyScanner.scan(rtErrRun.stderr, forbiddenSnippets: [])

    let manifestErrRun = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--tier", "public_tier1", "--verify-manifest", "\(syntheticHome)/missing-manifest.json", "--engine", "zipformer-int8-greedy"],
        currentDirectory: repoRoot
    )
    #expect(manifestErrRun.status != 0)
    #expect(manifestErrRun.stderr.contains("~/missing-manifest.json"))
    try PrivacyScanner.scan(manifestErrRun.stderr, forbiddenSnippets: [])
}

@Test("Y17: Sherpa hotwords config requires modified_beam_search and valid hotwords + bpe.vocab files")
func y17HotwordsValidation() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y17-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let hwURL = tmp.appendingPathComponent("hotwords.txt")
    let vocabURL = tmp.appendingPathComponent("bpe.vocab")
    try Data("API :2.0\n".utf8).write(to: hwURL)
    try Data("<blk>\t0.0\n".utf8).write(to: vocabURL)

    let valid = SherpaHotwordsConfig(filePath: hwURL.path, score: 1.5, bpeVocabPath: vocabURL.path)
    let summary = try SherpaOnlineRecognizer.validateConfig(decodingMethod: "modified_beam_search", bpeVocabPath: vocabURL.path, hotwords: valid)
    #expect(summary.modelingUnit == "cjkchar+bpe")
    #expect(summary.hotwordsFile == hwURL.path)
    #expect(summary.hotwordsScore == 1.5)

    // Reject greedy_search with hotwords
    #expect(throws: SherpaBridgeError.self) {
        _ = try SherpaOnlineRecognizer.validateConfig(decodingMethod: "greedy_search", bpeVocabPath: vocabURL.path, hotwords: valid)
    }

    // Reject missing hotwords file
    let badFile = SherpaHotwordsConfig(filePath: tmp.appendingPathComponent("missing.txt").path, score: 1.5, bpeVocabPath: vocabURL.path)
    #expect(throws: SherpaBridgeError.self) {
        _ = try SherpaOnlineRecognizer.validateConfig(decodingMethod: "modified_beam_search", bpeVocabPath: vocabURL.path, hotwords: badFile)
    }

    // Reject missing bpe.vocab
    let noVocab = SherpaHotwordsConfig(filePath: hwURL.path, score: 1.5, bpeVocabPath: tmp.appendingPathComponent("missing.vocab").path)
    #expect(throws: SherpaBridgeError.self) {
        _ = try SherpaOnlineRecognizer.validateConfig(decodingMethod: "modified_beam_search", bpeVocabPath: nil, hotwords: noVocab)
    }

    // CLI hotwords guards
    let bin = try #require(findTaipoASRBinary())
    try Data("s01\t測試\n".utf8).write(to: tmp.appendingPathComponent("sentences.tsv"))
    try writeSilentPCM16WAV(to: tmp.appendingPathComponent("s01.wav"), seconds: 0.2)

    let beamWithHotwords = try runProcess(
        bin,
        arguments: ["transcribe", "--dir", tmp.path, "--engine", "zipformer-int8-beam", "--hotwords", hwURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(beamWithHotwords.status != 0)

    let hotwordsWithoutFlag = try runProcess(
        bin,
        arguments: ["transcribe", "--dir", tmp.path, "--engine", "zipformer-int8-beam-hotwords"],
        currentDirectory: taipoRepoRoot()
    )
    #expect(hotwordsWithoutFlag.status != 0)
}

@Test("Y18: Cross-tier comparison (public_tier1 vs private_holdout_tier2) fails closed with tierMismatch")
func y18TierMismatchFailsClosed() throws {
    let a = [SentenceTokenScore(id: "s01", errors: 0, tokens: 5)]
    let b = [SentenceTokenScore(id: "s01", errors: 1, tokens: 5)]
    #expect(throws: EvalError.tierMismatch(champion: .publicTier1, candidate: .privateHoldoutTier2)) {
        try EvalGate.compareRuns(
            championTier: .publicTier1,
            candidateTier: .privateHoldoutTier2,
            championScores: a,
            candidateScores: b
        )
    }

    let bin = try #require(findTaipoASRBinary())
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-y18-\(UUID().uuidString)")
    let resDir = tmp.appendingPathComponent("results")
    try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("s01\t測試\n".utf8).write(to: tmp.appendingPathComponent("sentences.tsv"))
    try writeSilentPCM16WAV(to: tmp.appendingPathComponent("s01.wav"), seconds: 0.2)
    try Data("{\"id\":\"s01\",\"engine\":\"zipformer-int8-greedy\",\"text\":\"測試\",\"seconds\":0.05,\"audio_seconds\":0.2}\n".utf8)
        .write(to: resDir.appendingPathComponent("zipformer-int8-greedy.jsonl"))

    let manifestURL = tmp.appendingPathComponent("manifest.json")
    let mkManifest = try runProcess(
        bin,
        arguments: ["manifest", "--dir", tmp.path, "--tier", "public_tier1", "--manifest-out", manifestURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(mkManifest.status == 0)

    let outURL = tmp.appendingPathComponent("out.json")
    let mismatchRun = try runProcess(
        bin,
        arguments: ["score", "--dir", tmp.path, "--tier", "private_holdout_tier2", "--verify-manifest", manifestURL.path, "--engine", "zipformer-int8-greedy", "--summary-out", outURL.path],
        currentDirectory: taipoRepoRoot()
    )
    #expect(mismatchRun.status != 0)
    #expect(!FileManager.default.fileExists(atPath: outURL.path))
}
