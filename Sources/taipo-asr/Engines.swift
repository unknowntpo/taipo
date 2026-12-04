import AVFoundation
import CryptoKit
import Foundation
import Speech
import TaipoIME
import TaipoSherpa
import TaipoSpeech
import TaipoVoice

func transcribe(_ sentences: [Sentence], _ options: Options) async throws {
    let engine = options.engine ?? ""
    let supported = [
        "apple",
        "taipo-asr",
        "breeze-q4_0",
        "sensevoice-int8-auto",
        "sensevoice-int8-zh",
        "zipformer-int8-greedy",
        "zipformer-int8-beam",
        "zipformer-int8-beam-hotwords",
        QwenHelperEngine.gated,
        QwenHelperEngine.gatedHotwords,
        QwenHelperEngine.ungated,
        QwenHelperEngine.gated1p7B,
        QwenHelperEngine.gated1p7BHotwords,
    ]
    guard supported.contains(engine) else {
        throw Failure("unsupported --engine '\(engine)'; choose one of: \(supported.joined(separator: ", "))")
    }
    let hotwordsEngines = [
        "zipformer-int8-beam-hotwords",
        QwenHelperEngine.gated,
        QwenHelperEngine.gatedHotwords,
        QwenHelperEngine.ungated,
        QwenHelperEngine.gated1p7B,
        QwenHelperEngine.gated1p7BHotwords,
    ]
    if options.hotwordsPath != nil && !hotwordsEngines.contains(engine) {
        throw Failure("--hotwords can only be used with \(hotwordsEngines.joined(separator: ", ")) (got \(engine))")
    }

    let wavs = sentences.map { ($0.id, options.wav($0.id)) }.filter { FileManager.default.fileExists(atPath: $0.1.path) }
    if wavs.isEmpty { throw Failure("no recordings in \(PrivacyScanner.redactHomePath(options.setDir.path))") }

    let records: [ResultRecord]
    switch engine {
    case "taipo-asr":
        records = try await InProcessEngine.transcribe(wavs, quiet: options.quiet)
    case "breeze-q4_0":
        let q4URL = VoiceSettings.modelDirectory.appendingPathComponent("ggml-breeze-asr-25-q4_0.bin")
        records = try await InProcessEngine.transcribe(wavs, modelURL: q4URL, engineName: engine, quiet: options.quiet)
    case "apple":
        guard #available(macOS 26, *) else { throw Failure("--engine apple needs macOS 26 (SpeechTranscriber)") }
        records = try await AppleEngine.transcribe(wavs, quiet: options.quiet)
    case "sensevoice-int8-auto":
        records = try SherpaOfflineEngine.transcribe(wavs, language: "auto", engineName: engine, options: options)
    case "sensevoice-int8-zh":
        records = try SherpaOfflineEngine.transcribe(wavs, language: "zh", engineName: engine, options: options)
    case "zipformer-int8-greedy":
        records = try SherpaEngine.transcribe(wavs, decodingMethod: "greedy_search", engineName: engine, options: options)
    case "zipformer-int8-beam":
        records = try SherpaEngine.transcribe(wavs, decodingMethod: "modified_beam_search", engineName: engine, options: options)
    case QwenHelperEngine.gated, QwenHelperEngine.ungated:
        records = try await QwenHelperEngine.transcribe(wavs, voiceEngine: .qwen3ASR, gated: engine == QwenHelperEngine.gated, engineName: engine, options: options)
    case QwenHelperEngine.gatedHotwords:
        guard options.hotwordsPath != nil else {
            throw Failure("--engine \(QwenHelperEngine.gatedHotwords) requires --hotwords PATH")
        }
        records = try await QwenHelperEngine.transcribe(wavs, voiceEngine: .qwen3ASR, gated: true, engineName: engine, options: options)
    case QwenHelperEngine.gated1p7B:
        records = try await QwenHelperEngine.transcribe(wavs, voiceEngine: .qwen3ASR1p7B, gated: true, engineName: engine, options: options)
    case QwenHelperEngine.gated1p7BHotwords:
        guard options.hotwordsPath != nil else {
            throw Failure("--engine \(QwenHelperEngine.gated1p7BHotwords) requires --hotwords PATH")
        }
        records = try await QwenHelperEngine.transcribe(wavs, voiceEngine: .qwen3ASR1p7B, gated: true, engineName: engine, options: options)
    case "zipformer-int8-beam-hotwords":
        guard options.hotwordsPath != nil else {
            throw Failure("--engine zipformer-int8-beam-hotwords requires --hotwords PATH")
        }
        records = try SherpaEngine.transcribe(wavs, decodingMethod: "modified_beam_search", engineName: engine, options: options)
    default:
        throw Failure("unknown engine \(engine)")
    }

    try FileManager.default.createDirectory(at: options.resultsDir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let lines = try records.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
    let url = options.resultsDir.appendingPathComponent("\(engine).jsonl")
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    print("wrote \(records.count) results to \(PrivacyScanner.redactHomePath(url.path))")
}

enum InProcessEngine {
    static func transcribe(
        _ wavs: [(String, URL)],
        modelURL: URL = VoiceSettings.modelURL,
        engineName: String = "taipo-asr",
        quiet: Bool
    ) async throws -> [ResultRecord] {
        let recognizer = WhisperRecognizer(modelURL: modelURL)
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await recognizer.load()
        print("model loaded in \(clock.now - loadStart) (engine=\(engineName))")
        var records: [ResultRecord] = []
        for (id, url) in wavs {
            let samples = try monoSamples(url)
            let start = clock.now
            let text = try await recognizer.transcribe(samples)
            let elapsed = clock.now - start
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let audio = Double(samples.count) / MicrophoneRecorder.sampleRate
            records.append(ResultRecord(id: id, engine: engineName, text: text, seconds: seconds, audioSeconds: audio))
            if quiet {
                print(String(format: "%@  %.2fs  audio=%.2fs  chars=%d", id, seconds, audio, text.count))
            } else {
                print(String(format: "%@  %.2fs  %@", id, seconds, text))
            }
        }
        return records
    }

    static func monoSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate == MicrophoneRecorder.sampleRate, format.channelCount == 1 else {
            throw Failure("\(url.lastPathComponent): need 16 kHz mono, got \(format.sampleRate) Hz × \(format.channelCount)")
        }
        if file.length == 0 { return [] }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure("\(url.lastPathComponent): cannot allocate buffer")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { throw Failure("\(url.lastPathComponent): not Float32") }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}

enum SherpaEngine {
    static func transcribe(_ wavs: [(String, URL)], decodingMethod: String, engineName: String, options: Options) throws -> [ResultRecord] {
        let runtimeDir = options.runtimeDir ?? SherpaOnlineRecognizer.defaultRuntimeDirectory
        let modelDir = options.modelDir ?? SherpaOnlineRecognizer.defaultModelDirectory
        let libPath = runtimeDir.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib").path
        let bpeVocab = options.bpeVocabPath?.path ?? modelDir.appendingPathComponent("bpe.vocab").path
        let hotwordsConfig = options.hotwordsPath.map {
            SherpaHotwordsConfig(filePath: $0.path, score: options.hotwordsScore, bpeVocabPath: bpeVocab)
        }

        let loadStart = DispatchTime.now().uptimeNanoseconds
        let recognizer = try SherpaOnlineRecognizer(
            libraryPath: libPath,
            encoderPath: modelDir.appendingPathComponent("encoder-epoch-99-avg-1.int8.onnx").path,
            decoderPath: modelDir.appendingPathComponent("decoder-epoch-99-avg-1.onnx").path,
            joinerPath: modelDir.appendingPathComponent("joiner-epoch-99-avg-1.int8.onnx").path,
            tokensPath: modelDir.appendingPathComponent("tokens.txt").path,
            bpeVocabPath: FileManager.default.fileExists(atPath: bpeVocab) ? bpeVocab : nil,
            numThreads: 2,
            decodingMethod: decodingMethod,
            maxActivePaths: 4,
            enableEndpoint: true,
            rule1MinTrailingSilence: 2.4,
            rule2MinTrailingSilence: Float(options.rule2Seconds),
            rule3MinUtteranceLength: 20.0,
            hotwords: hotwordsConfig
        )
        let loadMs = Double(DispatchTime.now().uptimeNanoseconds - loadStart) / 1e6
        print(String(format: "sherpa loaded in %.1f ms (engine=%@ rule2=%.2fs)", loadMs, engineName, options.rule2Seconds))

        var records: [ResultRecord] = []
        records.reserveCapacity(wavs.count)
        for (id, url) in wavs {
            let samples = try InProcessEngine.monoSamples(url)
            let audio = Double(samples.count) / MicrophoneRecorder.sampleRate
            let t0 = DispatchTime.now().uptimeNanoseconds
            let res = try recognizer.transcribeStreaming(samples: samples, chunkSize: 1600, trailingSilenceSeconds: 0.8)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            records.append(ResultRecord(
                id: id,
                engine: engineName,
                text: res.text,
                seconds: seconds,
                audioSeconds: audio,
                firstTokenMs: res.firstTokenMs,
                endpointLatencyMs: res.endpointLatencyMs,
                endpoints: res.endpointsTriggered,
                rule2Seconds: options.rule2Seconds
            ))
            if options.quiet {
                print(String(format: "%@  %.3fs  audio=%.2fs  ep=%d  chars=%d", id, seconds, audio, res.endpointsTriggered, res.text.count))
            } else {
                print(String(format: "%@  %.3fs  ep=%d  %@", id, seconds, res.endpointsTriggered, res.text))
            }
        }
        return records
    }
}

@available(macOS 26, *)
enum AppleEngine {
    static func transcribe(_ wavs: [(String, URL)], quiet: Bool) async throws -> [ResultRecord] {
        guard SpeechTranscriber.isAvailable else { throw Failure("SpeechTranscriber is not available on this Mac") }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh_TW")) else {
            let supported = await SpeechTranscriber.supportedLocales.map(\.identifier).sorted()
            throw Failure("SpeechTranscriber does not support zh_TW; supported: \(supported.joined(separator: " "))")
        }
        if let request = try await AssetInventory.assetInstallationRequest(
            supporting: [SpeechTranscriber(locale: locale, preset: .transcription)]
        ) {
            print("installing speech assets for \(locale.identifier)…")
            try await request.downloadAndInstall()
        }
        var records: [ResultRecord] = []
        for (id, url) in wavs {
            let clock = ContinuousClock()
            let start = clock.now
            let file = try AVAudioFile(forReading: url)
            let audio = Double(file.length) / file.processingFormat.sampleRate
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            async let text = transcriber.results.reduce(into: "") { $0 += String($1.text.characters) }
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            let hypothesis = try await text
            let elapsed = clock.now - start
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            records.append(ResultRecord(id: id, engine: "apple", text: hypothesis, seconds: seconds, audioSeconds: audio))
            if quiet {
                print(String(format: "%@  %.2fs  audio=%.2fs  chars=%d", id, seconds, audio, hypothesis.count))
            } else {
                print(String(format: "%@  %.2fs  %@", id, seconds, hypothesis))
            }
        }
        return records
    }
}

enum SherpaOfflineEngine {
    static func transcribe(
        _ wavs: [(String, URL)],
        language: String,
        engineName: String,
        options: Options
    ) throws -> [ResultRecord] {
        let runtimeDir = options.runtimeDir ?? SherpaOnlineRecognizer.defaultRuntimeDirectory
        let modelDir = options.modelDir ?? SherpaOfflineRecognizer.defaultSenseVoiceModelDirectory
        let libPath = runtimeDir.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib").path
        let loadStart = DispatchTime.now().uptimeNanoseconds
        let recognizer = try SherpaOfflineRecognizer(
            libraryPath: libPath,
            modelPath: modelDir.appendingPathComponent("model.int8.onnx").path,
            tokensPath: modelDir.appendingPathComponent("tokens.txt").path,
            numThreads: 4,
            language: language,
            useITN: true
        )
        let loadMs = Double(DispatchTime.now().uptimeNanoseconds - loadStart) / 1e6
        print(String(format: "sherpa offline loaded in %.1f ms (engine=%@ lang=%@)", loadMs, engineName, language))

        var records: [ResultRecord] = []
        records.reserveCapacity(wavs.count)
        for (id, url) in wavs {
            let samples = try InProcessEngine.monoSamples(url)
            let audio = Double(samples.count) / MicrophoneRecorder.sampleRate
            let t0 = DispatchTime.now().uptimeNanoseconds
            let text = try recognizer.transcribe(samples: samples)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            records.append(ResultRecord(id: id, engine: engineName, text: text, seconds: seconds, audioSeconds: audio))
            if options.quiet {
                print(String(format: "%@  %.3fs  audio=%.2fs  chars=%d", id, seconds, audio, text.count))
            } else {
                print(String(format: "%@  %.3fs  %@", id, seconds, text))
            }
        }
        return records
    }
}

/// Spec 034 QW19, QW25, QW26: Qwen3-ASR through TaipoQwenHelper, as the IME runs it but with
/// zh-CN output (no conversion), so `score` applies s2twp and the filler filter itself.
/// `gated`: Qwen3ASRRecognizer.transcribe (VAD gate, trim, ≤ 10 s chunks, join). Ungated: one
/// request with the whole clip (gate off, the Stage 0 `eval` workload).
enum QwenHelperEngine {
    static let gated = "qwen3-asr-0.6b-mlx4"
    static let gatedHotwords = "qwen3-asr-0.6b-mlx4-hotwords"
    static let ungated = "qwen3-asr-0.6b-mlx4-nogate"
    static let gated1p7B = "qwen3-asr-1.7b-mlx4"
    static let gated1p7BHotwords = "qwen3-asr-1.7b-mlx4-hotwords"

    static func transcribe(_ wavs: [(String, URL)], voiceEngine: VoiceEngine, gated: Bool, engineName: String, options: Options) async throws -> [ResultRecord] {
        guard let helper = options.helperPath, let model = options.modelDir else {
            throw Failure("--engine \(engineName) needs --helper and --model-dir")
        }
        let context: String
        if let hotwordsPath = options.hotwordsPath {
            guard FileManager.default.fileExists(atPath: hotwordsPath.path) else {
                throw Failure("missing --hotwords file at \(PrivacyScanner.redactHomePath(hotwordsPath.path))")
            }
            let raw = try String(contentsOf: hotwordsPath, encoding: .utf8)
            let formatted = VoiceHotwords.format(raw)
            context = formatted.context
            print("qwen context hotwords=\(formatted.terms.count) total=\(formatted.totalTerms) bytes=\(formatted.utf8Bytes) truncated=\(formatted.truncated) supports_prompt_context=\(voiceEngine.supportsPromptContext)")
            if !voiceEngine.supportsPromptContext {
                FileHandle.standardError.write(Data("warning: prompt hotwords disabled on \(voiceEngine.rawValue) (FH7); sending empty context — use \(QwenHelperEngine.gated1p7BHotwords)\n".utf8))
            }
        } else {
            // Isolate offline eval from any local personal voice-hotwords.txt on the host.
            context = ""
        }
        let recognizer = Qwen3ASRRecognizer(engine: voiceEngine, modelDirectory: model,
                                            helper: VoiceHelperConfiguration(executableURL: helper),
                                            outputScriptProvider: { .simplifiedCN },
                                            contextProvider: { context })
        defer { recognizer.unload() }
        // Warm-up (not recorded): the first request also pays the helper launch and load.
        if let first = wavs.first { _ = try await recognizer.transcribe(try InProcessEngine.monoSamples(first.1)) }
        var records: [ResultRecord] = []
        for (id, url) in wavs {
            let samples = try InProcessEngine.monoSamples(url)
            let audio = Double(samples.count) / MicrophoneRecorder.sampleRate
            let t0 = DispatchTime.now().uptimeNanoseconds
            let text = gated ? try await recognizer.transcribe(samples) : try await recognizer.previewTranscribe(samples)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            records.append(ResultRecord(id: id, engine: engineName, text: text, seconds: seconds, audioSeconds: audio))
            let rejected = gated && QwenSpeechGate.chunks(samples).isEmpty
            print(String(format: "%@  %.3fs  audio=%.2fs  chars=%d gate=%@", id, seconds, audio, text.count,
                         gated ? (rejected ? "rejected" : "speech") : "off"))
        }
        return records
    }
}

func s2twp(_ texts: [String]) -> [String]? {
    if texts.isEmpty { return [] }
    let script = "scripts/asr/s2twp.py"
    guard FileManager.default.fileExists(atPath: script) else {
        print("warning: \(script) not found; skipping s2twp column")
        return nil
    }
    let input = texts.map { $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n") + "\n"
    return EvalScoring.resolveS2twpBatch(texts) { _ in
        guard let (status, output) = try? run("/usr/bin/env", ["uv", "run", script], input: input), status == 0 else {
            print("warning: \(script) failed; skipping s2twp column")
            return nil
        }
        return output.split(separator: "\n", omittingEmptySubsequences: false).dropLastIfTrailingEmpty().map(String.init)
    }
}

private extension Array where Element == Substring {
    func dropLastIfTrailingEmpty() -> [Substring] {
        guard last == "" else { return self }
        return Array(dropLast())
    }
}

func manifestCommand(_ sentences: [Sentence], _ options: Options) throws {
    var wavURLs: [String: URL] = [:]
    for s in sentences {
        let url = options.wav(s.id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Failure("missing wav for manifest id \(s.id) at \(PrivacyScanner.redactHomePath(url.path))")
        }
        _ = try InProcessEngine.monoSamples(url) // ensure valid 16 kHz mono WAV
        wavURLs[s.id] = url
    }
    if let verifyURL = options.verifyManifest {
        let loaded = try JSONDecoder().decode(CorpusManifest.self, from: Data(contentsOf: verifyURL))
        try loaded.verify(sentencesURL: options.sentences, wavURLs: wavURLs)
        print("manifest verified: tier=\(loaded.tier.rawValue) n=\(loaded.sentenceCount) sha256=\(loaded.corpusSha256)")
        return
    }
    let manifest = try CorpusManifest.build(tier: options.tier, sentencesURL: options.sentences, wavURLs: wavURLs)
    let outURL = options.manifestOut ?? options.setDir.appendingPathComponent("manifest.json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(manifest).write(to: outURL, options: .atomic)
    print("wrote manifest (\(manifest.sentenceCount) wavs, tier=\(manifest.tier.rawValue), corpus_sha256=\(manifest.corpusSha256)) to \(PrivacyScanner.redactHomePath(outURL.path))")
}

private func gitMetadata() -> (commit: String, dirty: Bool, hwModel: String, osVersion: String) {
    let commit = (try? run("/usr/bin/git", ["rev-parse", "HEAD"]))?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
    let statusOut = (try? run("/usr/bin/git", ["status", "--porcelain"]))?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? "dirty"
    let hw = (try? run("/usr/sbin/sysctl", ["-n", "hw.model"]))?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
    let os = ProcessInfo.processInfo.operatingSystemVersion
    return (commit, !statusOut.isEmpty, hw, "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
}

private func writePublicSummary(
    engineName: String,
    sentences: [Sentence],
    results: ResultFile,
    recorded: Set<String>,
    durations: [String: Double],
    manifestHash: String,
    comparisonScores championScores: [SentenceTokenScore]?,
    championEngine: String?,
    options: Options
) throws {
    var scoredTokens: [SentenceTokenScore] = []
    var breakdowns: [ErrorBreakdown] = []
    var rawErrTotal = 0, tokTotal = 0
    var timedSeconds = 0.0, timedAudio = 0.0
    var firstTokens: [Double] = []
    var epLatencies: [Double] = []
    var forbiddenTexts: [String] = []
    var rawTexts: [String] = []
    var scoredIDs: [String] = []

    for s in sentences where recorded.contains(s.id) && results.records[s.id] != nil {
        scoredIDs.append(s.id)
        let rec = results.records[s.id]!
        rawTexts.append(rec.text)
        forbiddenTexts.append(s.text)
        forbiddenTexts.append(rec.text)
        if let d = rec.audioSeconds ?? durations[s.id], d > 0 {
            timedSeconds += rec.seconds
            timedAudio += d
        }
        if let ft = rec.firstTokenMs { firstTokens.append(ft) }
        if (rec.endpoints ?? 0) > 0, let ep = rec.endpointLatencyMs { epLatencies.append(ep) }
    }

    let firstTokenP50 = EvalScoring.nearestRankPercentile(firstTokens, percentile: 50)
    let ep50 = EvalScoring.nearestRankPercentile(epLatencies, percentile: 50)
    let ep95 = EvalScoring.nearestRankPercentile(epLatencies, percentile: 95)

    let converted = s2twp(rawTexts)
    let s2twpUnavailable = !rawTexts.isEmpty && converted == nil

    let meta = gitMetadata()
    let rule2Vals = results.records.values.compactMap(\.rule2Seconds)
    let rule2Val = rule2Vals.first ?? options.rule2Seconds

    let budgetReport: OptionABudgetReport? = {
        switch engineName {
        case "zipformer-int8-greedy":
            return OptionABudgetReport.evaluate(pureAcousticMB: 380.4, postConcurrentMB: 395.1, processPeakMB: 961.8)
        case "zipformer-int8-beam", "zipformer-int8-beam-hotwords":
            return OptionABudgetReport.evaluate(pureAcousticMB: 379.3, postConcurrentMB: 392.9, processPeakMB: 956.6)
        default:
            return nil
        }
    }()

    let verdict: EvalVerdict
    let candCI: SingleBootstrapCI?
    let cmp: BootstrapComparison?
    let breakdownSum: ErrorBreakdown

    if s2twpUnavailable {
        for (idx, id) in scoredIDs.enumerated() {
            let ref = sentences.first(where: { $0.id == id })!.text
            let (rErr, tok) = MER.errors(reference: ref, hypothesis: rawTexts[idx])
            rawErrTotal += rErr
            tokTotal += tok
        }
        candCI = nil
        cmp = nil
        breakdownSum = ErrorBreakdown()
        verdict = options.audioSet == "synth" ? .synthSmokeOnly : .underpoweredInconclusive
    } else {
        for (idx, id) in scoredIDs.enumerated() {
            let ref = sentences.first(where: { $0.id == id })!.text
            let rawHyp = rawTexts[idx]
            let s2twpHyp = converted?[idx]
            let finalHyp = EvalScoring.s2twpFillerText(rawHyp) { _ in s2twpHyp }
            let (rErr, tok) = MER.errors(reference: ref, hypothesis: rawHyp)
            let (fErr, _) = MER.errors(reference: ref, hypothesis: finalHyp)
            rawErrTotal += rErr
            tokTotal += tok
            scoredTokens.append(SentenceTokenScore(id: id, errors: fErr, tokens: tok))
            breakdowns.append(ErrorBreakdown.classify(
                reference: ref,
                rawHypothesis: rawHyp,
                s2twpHypothesis: s2twpHyp,
                s2twpFillerHypothesis: finalHyp
            ))
        }
        let ci = try PairedBootstrap.singleMER(scored: scoredTokens, iterations: 10_000, seed: 2026)
        candCI = ci
        if let championScores {
            cmp = try EvalGate.compareRuns(
                championTier: options.tier,
                candidateTier: options.tier,
                championScores: championScores,
                candidateScores: scoredTokens,
                iterations: 10_000,
                seed: 2026
            )
        } else {
            cmp = nil
        }
        breakdownSum = ErrorBreakdown.sum(breakdowns)
        verdict = EvalGate.evaluate(
            tier: options.tier,
            isSynthetic: options.audioSet == "synth",
            scoredCount: scoredTokens.count,
            candidateCI: ci,
            comparison: cmp,
            endpointP50Ms: ep50,
            endpointP95Ms: ep95
        )
    }

    let summary = PublicEvalSummary(
        gitCommit: meta.commit,
        gitDirty: meta.dirty,
        hwModel: meta.hwModel,
        osVersion: meta.osVersion,
        corpusSha256: manifestHash,
        tier: options.tier,
        engine: engineName,
        scoredCount: scoredIDs.count,
        rule2Seconds: rule2Val,
        verdict: verdict,
        merRaw: tokTotal == 0 ? nil : Double(rawErrTotal) / Double(tokTotal),
        merS2twpFiller: candCI?.mer,
        candidateCI95: candCI.map { [$0.ci95Lower, $0.ci95Upper] },
        deltaCI95: cmp.map { [$0.deltaCI95Lower, $0.deltaCI95Upper] },
        rtf: timedAudio > 0 ? timedSeconds / timedAudio : nil,
        firstTokenP50Ms: firstTokenP50,
        endpointP50Ms: ep50,
        endpointP95Ms: ep95,
        optionABudget: budgetReport,
        errorBreakdown: breakdownSum,
        deltaMer: cmp?.deltaMER,
        probCandidateBetter: cmp?.probCandidateBetter,
        improvedCount: cmp?.improvedCount,
        tiedCount: cmp?.tiedCount,
        regressedCount: cmp?.regressedCount
    )

    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let encodedData = try enc.encode(summary)
    let jsonStr = String(decoding: encodedData, as: UTF8.self)
    try PrivacyScanner.scan(jsonStr, forbiddenSnippets: [])
    let valueText = extractJSONStringValues(from: encodedData).joined(separator: "\n")
    try PrivacyScanner.scan(valueText, forbiddenSnippets: forbiddenTexts)

    var wroteLine: String? = nil
    if let outURL = options.summaryOut {
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((jsonStr + "\n").utf8).write(to: outURL, options: .atomic)
        let line = "wrote privacy-checked public summary JSON to \(PrivacyScanner.redactHomePath(outURL.path))"
        try PrivacyScanner.scan(line, forbiddenSnippets: [])
        wroteLine = line
    }

    var cmpLine = ""
    if let cmp, let championEngine {
        cmpLine = String(
            format: " compare=%@->%@ delta=%.2fpp ci95=[%.2f,%.2f] p_better=%.3f improved=%d tied=%d regressed=%d",
            championEngine, engineName, cmp.deltaMER * 100, cmp.deltaCI95Lower * 100, cmp.deltaCI95Upper * 100,
            cmp.probCandidateBetter, cmp.improvedCount, cmp.tiedCount, cmp.regressedCount
        )
    }
    let merText: String
    if let candCI {
        merText = String(format: "s2twpFillerMER=%.2f%% ci95=[%.2f%%,%.2f%%]", candCI.mer * 100, candCI.ci95Lower * 100, candCI.ci95Upper * 100)
    } else {
        merText = "s2twpFillerMER=nil ci95=nil"
    }
    let specLine = String(
        format: "SPEC029 engine=%@ tier=%@ n=%d rawMER=%.2f%% %@ rtf=%.4f verdict=%@%@",
        engineName, options.tier.rawValue, scoredIDs.count,
        (summary.merRaw ?? 0) * 100, merText,
        summary.rtf ?? 0, verdict.rawValue, cmpLine
    )
    let eb = summary.errorBreakdown
    let breakdownLine = "error_breakdown: simplified_residual=\(eb.simplifiedResidual) zh_homophone=\(eb.zhHomophoneOrNear) en_oov=\(eb.enTermOovOrSplit) omission=\(eb.omissionOrTruncation) insertion=\(eb.insertionOrFillerMiss)"
    try PrivacyScanner.scan(specLine + "\n" + breakdownLine, forbiddenSnippets: forbiddenTexts)

    if let wroteLine { print(wroteLine) }
    print(specLine)
    print(breakdownLine)
}

private func extractJSONStringValues(from data: Data) -> [String] {
    guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
    var values: [String] = []
    func walk(_ node: Any) {
        if let s = node as? String { values.append(s) }
        else if let arr = node as? [Any] { arr.forEach(walk) }
        else if let dict = node as? [String: Any] { dict.values.forEach(walk) }
    }
    walk(obj)
    return values
}

private func s2twpFillerScores(sentences: [Sentence], recorded: Set<String>, results: ResultFile) -> [SentenceTokenScore]? {
    let ids = sentences.map(\.id).filter { recorded.contains($0) && results.records[$0] != nil }
    let rawTexts = ids.map { results.records[$0]!.text }
    if rawTexts.isEmpty { return [] }
    guard let converted = s2twp(rawTexts) else { return nil }
    return ids.enumerated().map { idx, id in
        let ref = sentences.first(where: { $0.id == id })!.text
        let cleaned = EvalScoring.s2twpFillerText(rawTexts[idx]) { _ in converted[idx] }
        let (e, t) = MER.errors(reference: ref, hypothesis: cleaned)
        return SentenceTokenScore(id: id, errors: e, tokens: t)
    }
}

func score(_ sentences: [Sentence], _ options: Options) throws {
    let ids = sentences.map(\.id)
    let recorded = Set(ids.filter { FileManager.default.fileExists(atPath: options.wav($0).path) })
    var durations: [String: Double] = [:]
    var wavURLs: [String: URL] = [:]
    for id in recorded {
        let u = options.wav(id)
        durations[id] = audioSeconds(u)
        wavURLs[id] = u
    }

    var manifestHash = "unmanifested"
    if let verifyURL = options.verifyManifest {
        let loaded = try JSONDecoder().decode(CorpusManifest.self, from: Data(contentsOf: verifyURL))
        guard loaded.tier == options.tier else {
            throw Failure("tier-mismatch: manifest tier=\(loaded.tier.rawValue) vs --tier \(options.tier.rawValue)")
        }
        try loaded.verify(sentencesURL: options.sentences, wavURLs: wavURLs)
        manifestHash = loaded.corpusSha256
    }

    let files = ((try? FileManager.default.contentsOfDirectory(at: options.resultsDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "jsonl" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    if files.isEmpty { throw Failure("no results/*.jsonl in \(PrivacyScanner.redactHomePath(options.setDir.path))") }

    // Structured Spec 029 scoring/comparison path when requested
    if options.comparePair != nil || options.summaryOut != nil || options.verifyManifest != nil {
        let targetEngine = options.comparePair?.candidate ?? options.engine ?? files.first!.deletingPathExtension().lastPathComponent
        let candURL = options.resultsDir.appendingPathComponent("\(targetEngine).jsonl")
        guard FileManager.default.fileExists(atPath: candURL.path) else {
            throw Failure("missing results jsonl for \(targetEngine) at \(PrivacyScanner.redactHomePath(candURL.path))")
        }
        let candResults = Corpus.results(jsonl: try String(contentsOf: candURL, encoding: .utf8))
        var champScores: [SentenceTokenScore]? = nil
        var champEngine: String? = nil
        if let pair = options.comparePair {
            let champURL = options.resultsDir.appendingPathComponent("\(pair.champion).jsonl")
            guard FileManager.default.fileExists(atPath: champURL.path) else {
                throw Failure("missing champion results jsonl at \(PrivacyScanner.redactHomePath(champURL.path))")
            }
            let champResults = Corpus.results(jsonl: try String(contentsOf: champURL, encoding: .utf8))
            champScores = s2twpFillerScores(sentences: sentences, recorded: recorded, results: champResults)
            champEngine = pair.champion
        }
        try writePublicSummary(
            engineName: targetEngine,
            sentences: sentences,
            results: candResults,
            recorded: recorded,
            durations: durations,
            manifestHash: manifestHash,
            comparisonScores: champScores,
            championEngine: champEngine,
            options: options
        )
        if !options.showWorst { return }
    }

    // Standard Spec 011 score table; hide worst-N text lines by default unless --show-worst is passed (Y16)
    var reports: [EngineReport] = []
    for file in files {
        let results = Corpus.results(jsonl: try String(contentsOf: file, encoding: .utf8))
        let scoredIDs = ids.filter { recorded.contains($0) && results.records[$0] != nil }
        let converted = s2twp(scoredIDs.map { results.records[$0]!.text })
            .map { Dictionary(uniqueKeysWithValues: zip(scoredIDs, $0)) }
        let rep = Report.engine(file.deletingPathExtension().lastPathComponent, sentences: sentences,
                                recorded: recorded, results: results, audioSeconds: durations, converted: converted)
        if !options.showWorst {
            reports.append(rep.hidingWorst())
        } else {
            reports.append(rep)
        }
    }
    if options.audioSet == "synth" { print("synthetic speech: smoke test only, do not pick an engine from these numbers\n") }
    let rendered = Report.render(reports)
    if !options.showWorst {
        try PrivacyScanner.scan(rendered, forbiddenSnippets: [])
    }
    print(rendered)
}
