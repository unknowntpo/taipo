import Darwin
import Foundation

// Swift mirror of sherpa-onnx v2.0.3 C API (`sherpa-onnx/c-api/c-api.h`).
// Layout parity is verified by `taipo-bench exp0-sherpa-abi` against `clang` offsetof/sizeof.

public struct SherpaOnnxOnlineTransducerModelConfig {
    public var encoder: UnsafePointer<CChar>? = nil
    public var decoder: UnsafePointer<CChar>? = nil
    public var joiner: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineParaformerModelConfig {
    public var encoder: UnsafePointer<CChar>? = nil
    public var decoder: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineZipformer2CtcModelConfig {
    public var model: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineNemoCtcModelConfig {
    public var model: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineToneCtcModelConfig {
    public var model: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineModelConfig {
    public var transducer = SherpaOnnxOnlineTransducerModelConfig()
    public var paraformer = SherpaOnnxOnlineParaformerModelConfig()
    public var zipformer2_ctc = SherpaOnnxOnlineZipformer2CtcModelConfig()
    public var tokens: UnsafePointer<CChar>? = nil
    public var num_threads: Int32 = 1
    public var provider: UnsafePointer<CChar>? = nil
    public var debug: Int32 = 0
    public var model_type: UnsafePointer<CChar>? = nil
    public var modeling_unit: UnsafePointer<CChar>? = nil
    public var bpe_vocab: UnsafePointer<CChar>? = nil
    public var tokens_buf: UnsafePointer<CChar>? = nil
    public var tokens_buf_size: Int32 = 0
    public var nemo_ctc = SherpaOnnxOnlineNemoCtcModelConfig()
    public var t_one_ctc = SherpaOnnxOnlineToneCtcModelConfig()
    public init() {}
}

public struct SherpaOnnxFeatureConfig {
    public var sample_rate: Int32 = 16_000
    public var feature_dim: Int32 = 80
    public init() {}
}

public struct SherpaOnnxOnlineCtcFstDecoderConfig {
    public var graph: UnsafePointer<CChar>? = nil
    public var max_active: Int32 = 0
    private var _pad: Int32 = 0
    public init() {}
}

public struct SherpaOnnxHomophoneReplacerConfig {
    public var dict_dir: UnsafePointer<CChar>? = nil
    public var lexicon: UnsafePointer<CChar>? = nil
    public var rule_fsts: UnsafePointer<CChar>? = nil
    public init() {}
}

public struct SherpaOnnxOnlineRecognizerConfig {
    public var feat_config = SherpaOnnxFeatureConfig()
    public var model_config = SherpaOnnxOnlineModelConfig()
    public var decoding_method: UnsafePointer<CChar>? = nil
    public var max_active_paths: Int32 = 0
    public var enable_endpoint: Int32 = 0
    public var rule1_min_trailing_silence: Float = 0
    public var rule2_min_trailing_silence: Float = 0
    public var rule3_min_utterance_length: Float = 0
    public var hotwords_file: UnsafePointer<CChar>? = nil
    public var hotwords_score: Float = 0
    public var ctc_fst_decoder_config = SherpaOnnxOnlineCtcFstDecoderConfig()
    public var rule_fsts: UnsafePointer<CChar>? = nil
    public var rule_fars: UnsafePointer<CChar>? = nil
    public var blank_penalty: Float = 0
    public var hotwords_buf: UnsafePointer<CChar>? = nil
    public var hotwords_buf_size: Int32 = 0
    public var hr = SherpaOnnxHomophoneReplacerConfig()
    public init() {}
}

public struct SherpaOnnxOnlineRecognizerResult {
    public var text: UnsafePointer<CChar>? = nil
    public var tokens: UnsafePointer<CChar>? = nil
    public var tokens_arr: UnsafePointer<UnsafePointer<CChar>?>? = nil
    public var timestamps: UnsafeMutablePointer<Float>? = nil
    public var count: Int32 = 0
    public var json: UnsafePointer<CChar>? = nil
    public init() {}
}

public enum SherpaBridgeError: Error, CustomStringConvertible, Equatable {
    case missingRuntime(String)
    case missingModelFiles([String])
    case invalidHotwordsConfig(String)
    case dlopenFailed(String)
    case missingSymbol(String)
    case recognizerCreateFailed
    case unsupportedRuntimeVersion(String)

    public var description: String {
        switch self {
        case let .missingRuntime(path): "sherpa-onnx runtime not found at \(path)"
        case let .missingModelFiles(paths): "missing sherpa-onnx model file(s): \(paths.joined(separator: ", "))"
        case let .invalidHotwordsConfig(reason): "invalid hotwords configuration: \(reason)"
        case let .dlopenFailed(msg): "dlopen failed: \(msg)"
        case let .missingSymbol(sym): "missing symbol: \(sym)"
        case .recognizerCreateFailed: "SherpaOnnxCreateOnlineRecognizer returned NULL"
        case let .unsupportedRuntimeVersion(ver): "unsupported sherpa-onnx runtime version: \(ver)"
        }
    }
}

internal final class SherpaDynamicLibrary: @unchecked Sendable {
    private let ortHandle: UnsafeMutableRawPointer?
    private let handle: UnsafeMutableRawPointer

    init(libraryPath: String) throws {
        let siblingOrt = URL(fileURLWithPath: libraryPath)
            .deletingLastPathComponent()
            .appendingPathComponent("libonnxruntime.dylib")
            .path
        var preloadedOrt: UnsafeMutableRawPointer? = nil
        if FileManager.default.fileExists(atPath: siblingOrt) {
            preloadedOrt = dlopen(siblingOrt, RTLD_NOW | RTLD_GLOBAL)
        }
        guard let h = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown error"
            if let preloadedOrt { dlclose(preloadedOrt) }
            throw SherpaBridgeError.dlopenFailed(err)
        }
        self.ortHandle = preloadedOrt
        self.handle = h
    }

    func symbol<T>(_ name: String) throws -> T {
        guard let ptr = dlsym(handle, name) else {
            throw SherpaBridgeError.missingSymbol(name)
        }
        return unsafeBitCast(ptr, to: T.self)
    }

    deinit {
        dlclose(handle)
        if let ortHandle { dlclose(ortHandle) }
    }
}

public struct SherpaHotwordsConfig: Sendable, Equatable {
    public let filePath: String
    public let score: Float
    public let bpeVocabPath: String?

    public init(filePath: String, score: Float = 1.5, bpeVocabPath: String? = nil) {
        self.filePath = filePath
        self.score = score
        self.bpeVocabPath = bpeVocabPath
    }
}

public struct SherpaConfigSummary: Sendable, Equatable {
    public let decodingMethod: String
    public let modelingUnit: String?
    public let bpeVocabPath: String?
    public let hotwordsFile: String?
    public let hotwordsScore: Float
    public let rule2MinTrailingSilence: Float
}

public struct SherpaStreamResultMetrics: Sendable, Equatable {
    public let charCount: Int
    public let tokenCount: Int
}

public struct SherpaTranscriptResult: Sendable, Equatable {
    public let text: String
    public let chunkDecodeMs: [Double]
    public let endpointsTriggered: Int
    public let firstTokenMs: Double?
    public let endpointLatencyMs: Double?
    public let tokenCount: Int
}

public final class SherpaOnlineRecognizer: @unchecked Sendable {
    public typealias FnGetVersionStr = @convention(c) () -> UnsafePointer<CChar>?
    public typealias FnCreateRecognizer = @convention(c) (UnsafeRawPointer?) -> OpaquePointer?
    public typealias FnDestroyRecognizer = @convention(c) (OpaquePointer?) -> Void
    public typealias FnCreateStream = @convention(c) (OpaquePointer?) -> OpaquePointer?
    public typealias FnDestroyStream = @convention(c) (OpaquePointer?) -> Void
    public typealias FnAcceptWaveform = @convention(c) (OpaquePointer?, Int32, UnsafePointer<Float>?, Int32) -> Void
    public typealias FnInputFinished = @convention(c) (OpaquePointer?) -> Void
    public typealias FnIsReady = @convention(c) (OpaquePointer?, OpaquePointer?) -> Int32
    public typealias FnDecode = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void
    public typealias FnGetResult = @convention(c) (OpaquePointer?, OpaquePointer?) -> UnsafeRawPointer?
    public typealias FnDestroyResult = @convention(c) (UnsafeRawPointer?) -> Void
    public typealias FnIsEndpoint = @convention(c) (OpaquePointer?, OpaquePointer?) -> Int32
    public typealias FnReset = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void

    public static var defaultRuntimeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Taipo/runtimes/sherpa-onnx-v2.0.3-osx-arm64")
    }

    public static var defaultLibraryURL: URL {
        defaultRuntimeDirectory.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib")
    }

    public static var defaultModelDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Taipo/models/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20")
    }

    private let dylib: SherpaDynamicLibrary
    private let recognizer: OpaquePointer
    private let fnCreateStream: FnCreateStream
    private let fnDestroyStream: FnDestroyStream
    private let fnAcceptWaveform: FnAcceptWaveform
    private let fnInputFinished: FnInputFinished
    private let fnIsReady: FnIsReady
    private let fnDecode: FnDecode
    private let fnGetResult: FnGetResult
    private let fnDestroyResult: FnDestroyResult
    private let fnIsEndpoint: FnIsEndpoint
    private let fnReset: FnReset
    private let fnDestroyRecognizer: FnDestroyRecognizer
    public let libraryVersion: String
    public let onnxRuntimeVersion: String
    public let configSummary: SherpaConfigSummary

    public static func validatePaths(libraryPath: String, modelFiles: [String]) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: libraryPath) else {
            throw SherpaBridgeError.missingRuntime(libraryPath)
        }
        let missing = modelFiles.filter { !fm.fileExists(atPath: $0) }
        if !missing.isEmpty {
            throw SherpaBridgeError.missingModelFiles(missing)
        }
    }

    public static func validateConfig(
        decodingMethod: String,
        bpeVocabPath: String? = nil,
        hotwords: SherpaHotwordsConfig?,
        rule2MinTrailingSilence: Float = 0.6
    ) throws -> SherpaConfigSummary {
        let fm = FileManager.default
        let resolvedBpeVocab = hotwords?.bpeVocabPath ?? bpeVocabPath
        if let hotwords {
            guard decodingMethod == "modified_beam_search" else {
                throw SherpaBridgeError.invalidHotwordsConfig("hotwords require modified_beam_search, got \(decodingMethod)")
            }
            guard fm.fileExists(atPath: hotwords.filePath) else {
                throw SherpaBridgeError.invalidHotwordsConfig("hotwords file not found at \(hotwords.filePath)")
            }
            guard let resolvedBpeVocab, fm.fileExists(atPath: resolvedBpeVocab) else {
                throw SherpaBridgeError.invalidHotwordsConfig("bpe.vocab is required for cjkchar+bpe hotwords at \(resolvedBpeVocab ?? "<nil>")")
            }
        }
        let hasBpeVocab = resolvedBpeVocab.map { fm.fileExists(atPath: $0) } ?? false
        return SherpaConfigSummary(
            decodingMethod: decodingMethod,
            modelingUnit: hasBpeVocab ? "cjkchar+bpe" : nil,
            bpeVocabPath: hasBpeVocab ? resolvedBpeVocab : nil,
            hotwordsFile: hotwords?.filePath,
            hotwordsScore: hotwords?.score ?? 0,
            rule2MinTrailingSilence: rule2MinTrailingSilence
        )
    }

    public static func makeCConfig(
        encoderPath: String,
        decoderPath: String,
        joinerPath: String,
        tokensPath: String,
        summary: SherpaConfigSummary,
        numThreads: Int32 = 2,
        maxActivePaths: Int32 = 4,
        enableEndpoint: Bool = true,
        rule1MinTrailingSilence: Float = 2.4,
        rule3MinUtteranceLength: Float = 20.0
    ) -> (config: SherpaOnnxOnlineRecognizerConfig, allocated: [UnsafeMutablePointer<CChar>]) {
        var allocatedStrings: [UnsafeMutablePointer<CChar>] = []
        func dup(_ s: String) -> UnsafePointer<CChar> {
            let p = strdup(s)!
            allocatedStrings.append(p)
            return UnsafePointer(p)
        }

        var config = SherpaOnnxOnlineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.transducer.encoder = dup(encoderPath)
        config.model_config.transducer.decoder = dup(decoderPath)
        config.model_config.transducer.joiner = dup(joinerPath)
        config.model_config.tokens = dup(tokensPath)
        config.model_config.num_threads = numThreads
        config.model_config.provider = dup("cpu")
        config.model_config.debug = 0
        config.model_config.model_type = dup("zipformer")
        if let unit = summary.modelingUnit, let vocab = summary.bpeVocabPath {
            config.model_config.modeling_unit = dup(unit)
            config.model_config.bpe_vocab = dup(vocab)
        }
        config.decoding_method = dup(summary.decodingMethod)
        config.max_active_paths = maxActivePaths
        config.enable_endpoint = enableEndpoint ? 1 : 0
        config.rule1_min_trailing_silence = rule1MinTrailingSilence
        config.rule2_min_trailing_silence = summary.rule2MinTrailingSilence
        config.rule3_min_utterance_length = rule3MinUtteranceLength
        if let hwFile = summary.hotwordsFile {
            config.hotwords_file = dup(hwFile)
            config.hotwords_score = summary.hotwordsScore
        }
        return (config, allocatedStrings)
    }

    public static func freeCConfig(_ allocated: [UnsafeMutablePointer<CChar>]) {
        allocated.forEach { free($0) }
    }

    public init(
        libraryPath: String,
        encoderPath: String,
        decoderPath: String,
        joinerPath: String,
        tokensPath: String,
        bpeVocabPath: String? = nil,
        numThreads: Int32 = 2,
        decodingMethod: String = "greedy_search",
        maxActivePaths: Int32 = 4,
        enableEndpoint: Bool = true,
        rule1MinTrailingSilence: Float = 2.4,
        rule2MinTrailingSilence: Float = 0.6,
        rule3MinUtteranceLength: Float = 20.0,
        hotwords: SherpaHotwordsConfig? = nil
    ) throws {
        try Self.validatePaths(libraryPath: libraryPath, modelFiles: [encoderPath, decoderPath, joinerPath, tokensPath])
        let summary = try Self.validateConfig(
            decodingMethod: decodingMethod,
            bpeVocabPath: bpeVocabPath,
            hotwords: hotwords,
            rule2MinTrailingSilence: rule2MinTrailingSilence
        )
        self.configSummary = summary

        let loadedLib = try SherpaDynamicLibrary(libraryPath: libraryPath)

        let fnGetVersion: FnGetVersionStr = try loadedLib.symbol("SherpaOnnxGetVersionStr")
        let fnGetOrtVersion: FnGetVersionStr = try loadedLib.symbol("SherpaOnnxGetOnnxruntimeVersionStr")
        let fnCreateRecognizer: FnCreateRecognizer = try loadedLib.symbol("SherpaOnnxCreateOnlineRecognizer")
        fnDestroyRecognizer = try loadedLib.symbol("SherpaOnnxDestroyOnlineRecognizer")
        fnCreateStream = try loadedLib.symbol("SherpaOnnxCreateOnlineStream")
        fnDestroyStream = try loadedLib.symbol("SherpaOnnxDestroyOnlineStream")
        fnAcceptWaveform = try loadedLib.symbol("SherpaOnnxOnlineStreamAcceptWaveform")
        fnInputFinished = try loadedLib.symbol("SherpaOnnxOnlineStreamInputFinished")
        fnIsReady = try loadedLib.symbol("SherpaOnnxIsOnlineStreamReady")
        fnDecode = try loadedLib.symbol("SherpaOnnxDecodeOnlineStream")
        fnGetResult = try loadedLib.symbol("SherpaOnnxGetOnlineStreamResult")
        fnDestroyResult = try loadedLib.symbol("SherpaOnnxDestroyOnlineRecognizerResult")
        fnIsEndpoint = try loadedLib.symbol("SherpaOnnxOnlineStreamIsEndpoint")
        fnReset = try loadedLib.symbol("SherpaOnnxOnlineStreamReset")

        libraryVersion = fnGetVersion().map { String(cString: $0) } ?? "unknown"
        onnxRuntimeVersion = fnGetOrtVersion().map { String(cString: $0) } ?? "unknown"

        var (config, allocatedStrings) = Self.makeCConfig(
            encoderPath: encoderPath,
            decoderPath: decoderPath,
            joinerPath: joinerPath,
            tokensPath: tokensPath,
            summary: summary,
            numThreads: numThreads,
            maxActivePaths: maxActivePaths,
            enableEndpoint: enableEndpoint,
            rule1MinTrailingSilence: rule1MinTrailingSilence,
            rule3MinUtteranceLength: rule3MinUtteranceLength
        )
        defer { Self.freeCConfig(allocatedStrings) }

        guard let rec = withUnsafePointer(to: &config, { fnCreateRecognizer(UnsafeRawPointer($0)) }) else {
            throw SherpaBridgeError.recognizerCreateFailed
        }
        dylib = loadedLib
        recognizer = rec
    }

    deinit {
        fnDestroyRecognizer(recognizer)
    }

    /// Streams audio in fixed chunks, returns per-chunk decode ms, endpoint detection count, and char/token counts (never returns or logs text).
    public func streamChunks(
        samples: [Float],
        chunkSize: Int = 1600,
        trailingSilenceSeconds: Double = 0.8,
        onChunk: ((Int) -> Void)? = nil,
        shouldStop: (() -> Bool)? = nil
    ) -> (chunkDecodeMs: [Double], endpointsTriggered: Int, totalChars: Int, totalTokens: Int) {
        guard let stream = fnCreateStream(recognizer) else { return ([], 0, 0, 0) }
        defer { fnDestroyStream(stream) }

        let silenceCount = Int((trailingSilenceSeconds * 16_000.0).rounded())
        let padded = samples + Array(repeating: Float(0), count: max(0, silenceCount))
        var chunkDecodeMs: [Double] = []
        var endpoints = 0
        var totalChars = 0
        var totalTokens = 0
        var segmentCounted = false

        var offset = 0
        var chunkIndex = 0
        var stoppedEarly = false
        while offset < padded.count {
            let end = min(padded.count, offset + chunkSize)
            let count = end - offset
            let t0 = DispatchTime.now().uptimeNanoseconds
            padded.withUnsafeBufferPointer { buf in
                fnAcceptWaveform(stream, 16_000, buf.baseAddress! + offset, Int32(count))
            }
            while fnIsReady(recognizer, stream) != 0 {
                fnDecode(recognizer, stream)
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            chunkDecodeMs.append(elapsedMs)
            onChunk?(chunkIndex)
            chunkIndex += 1

            if fnIsEndpoint(recognizer, stream) != 0 {
                endpoints += 1
                if let raw = fnGetResult(recognizer, stream) {
                    let res = raw.assumingMemoryBound(to: SherpaOnnxOnlineRecognizerResult.self)
                    let metrics = resultMetrics(res)
                    totalChars += metrics.charCount
                    totalTokens += metrics.tokenCount
                    fnDestroyResult(raw)
                }
                segmentCounted = true
                fnReset(recognizer, stream)
            } else {
                segmentCounted = false
            }
            if shouldStop?() == true {
                stoppedEarly = true
                break
            }
            offset = end
        }

        if !stoppedEarly {
            fnInputFinished(stream)
            while fnIsReady(recognizer, stream) != 0 {
                fnDecode(recognizer, stream)
            }
            if !segmentCounted, let raw = fnGetResult(recognizer, stream) {
                let res = raw.assumingMemoryBound(to: SherpaOnnxOnlineRecognizerResult.self)
                let metrics = resultMetrics(res)
                totalChars += metrics.charCount
                totalTokens += metrics.tokenCount
                fnDestroyResult(raw)
            }
        }

        return (chunkDecodeMs, endpoints, totalChars, totalTokens)
    }

    /// Streams audio in fixed 100 ms chunks and returns transcript + timing metrics for offline Spec 029 evaluation.
    public func transcribeStreaming(
        samples: [Float],
        chunkSize: Int = 1600,
        trailingSilenceSeconds: Double = 0.8
    ) throws -> SherpaTranscriptResult {
        guard !samples.isEmpty else {
            return SherpaTranscriptResult(text: "", chunkDecodeMs: [], endpointsTriggered: 0, firstTokenMs: nil, endpointLatencyMs: nil, tokenCount: 0)
        }
        guard let stream = fnCreateStream(recognizer) else {
            throw SherpaBridgeError.recognizerCreateFailed
        }
        defer { fnDestroyStream(stream) }

        let silenceCount = Int((trailingSilenceSeconds * 16_000.0).rounded())
        let padded = samples + Array(repeating: Float(0), count: max(0, silenceCount))
        var chunkDecodeMs: [Double] = []
        var endpoints = 0
        var firstTokenMs: Double? = nil
        var lastEndpointLatencyMs: Double? = nil
        var totalTokens = 0
        var segments: [String] = []
        var segmentCommitted = false

        let streamStartNs = DispatchTime.now().uptimeNanoseconds
        var offset = 0
        while offset < padded.count {
            let end = min(padded.count, offset + chunkSize)
            let count = end - offset
            let t0 = DispatchTime.now().uptimeNanoseconds
            padded.withUnsafeBufferPointer { buf in
                fnAcceptWaveform(stream, 16_000, buf.baseAddress! + offset, Int32(count))
            }
            while fnIsReady(recognizer, stream) != 0 {
                fnDecode(recognizer, stream)
            }
            let t1 = DispatchTime.now().uptimeNanoseconds
            chunkDecodeMs.append(Double(t1 - t0) / 1e6)

            if let raw = fnGetResult(recognizer, stream) {
                let res = raw.assumingMemoryBound(to: SherpaOnnxOnlineRecognizerResult.self)
                let currentText = res.pointee.text.map { String(cString: $0) } ?? ""
                let currentCount = Int(res.pointee.count)
                if firstTokenMs == nil && (!currentText.isEmpty || currentCount > 0) {
                    firstTokenMs = Double(t1 - streamStartNs) / 1e6
                }
                let isEp = fnIsEndpoint(recognizer, stream) != 0
                if isEp {
                    endpoints += 1
                    let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { segments.append(trimmed) }
                    totalTokens += currentCount
                    let epWallNs = DispatchTime.now().uptimeNanoseconds
                    lastEndpointLatencyMs = Double(epWallNs - t0) / 1e6
                    segmentCommitted = true
                    fnReset(recognizer, stream)
                } else {
                    segmentCommitted = false
                }
                fnDestroyResult(raw)
            }
            offset = end
        }

        fnInputFinished(stream)
        while fnIsReady(recognizer, stream) != 0 {
            fnDecode(recognizer, stream)
        }
        if !segmentCommitted, let raw = fnGetResult(recognizer, stream) {
            let res = raw.assumingMemoryBound(to: SherpaOnnxOnlineRecognizerResult.self)
            let tailText = res.pointee.text.map { String(cString: $0) } ?? ""
            let tailCount = Int(res.pointee.count)
            let trimmed = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                segments.append(trimmed)
                if firstTokenMs == nil {
                    firstTokenMs = Double(DispatchTime.now().uptimeNanoseconds - streamStartNs) / 1e6
                }
            }
            totalTokens += tailCount
            fnDestroyResult(raw)
        }

        let joined = segments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return SherpaTranscriptResult(
            text: joined,
            chunkDecodeMs: chunkDecodeMs,
            endpointsTriggered: endpoints,
            firstTokenMs: firstTokenMs,
            endpointLatencyMs: lastEndpointLatencyMs,
            tokenCount: totalTokens
        )
    }

    private func resultMetrics(_ res: UnsafePointer<SherpaOnnxOnlineRecognizerResult>) -> SherpaStreamResultMetrics {
        let charCount = res.pointee.text.map { String(cString: $0).count } ?? 0
        let tokenCount = Int(res.pointee.count)
        return SherpaStreamResultMetrics(charCount: charCount, tokenCount: tokenCount)
    }

    public static func abiReport() -> String {
        let lines = [
            "FeatureConfig size=\(MemoryLayout<SherpaOnnxFeatureConfig>.size) stride=\(MemoryLayout<SherpaOnnxFeatureConfig>.stride) align=\(MemoryLayout<SherpaOnnxFeatureConfig>.alignment) sample_rate=\(MemoryLayout<SherpaOnnxFeatureConfig>.offset(of: \.sample_rate)!) feature_dim=\(MemoryLayout<SherpaOnnxFeatureConfig>.offset(of: \.feature_dim)!)",
            "OnlineTransducer size=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.alignment) encoder=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.offset(of: \.encoder)!) decoder=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.offset(of: \.decoder)!) joiner=\(MemoryLayout<SherpaOnnxOnlineTransducerModelConfig>.offset(of: \.joiner)!)",
            "OnlineParaformer size=\(MemoryLayout<SherpaOnnxOnlineParaformerModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineParaformerModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineParaformerModelConfig>.alignment) encoder=\(MemoryLayout<SherpaOnnxOnlineParaformerModelConfig>.offset(of: \.encoder)!) decoder=\(MemoryLayout<SherpaOnnxOnlineParaformerModelConfig>.offset(of: \.decoder)!)",
            "OnlineZipformer2Ctc size=\(MemoryLayout<SherpaOnnxOnlineZipformer2CtcModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineZipformer2CtcModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineZipformer2CtcModelConfig>.alignment) model=\(MemoryLayout<SherpaOnnxOnlineZipformer2CtcModelConfig>.offset(of: \.model)!)",
            "OnlineNemoCtc size=\(MemoryLayout<SherpaOnnxOnlineNemoCtcModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineNemoCtcModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineNemoCtcModelConfig>.alignment) model=\(MemoryLayout<SherpaOnnxOnlineNemoCtcModelConfig>.offset(of: \.model)!)",
            "OnlineToneCtc size=\(MemoryLayout<SherpaOnnxOnlineToneCtcModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineToneCtcModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineToneCtcModelConfig>.alignment) model=\(MemoryLayout<SherpaOnnxOnlineToneCtcModelConfig>.offset(of: \.model)!)",
            "OnlineCtcFstDecoder size=\(MemoryLayout<SherpaOnnxOnlineCtcFstDecoderConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineCtcFstDecoderConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineCtcFstDecoderConfig>.alignment) graph=\(MemoryLayout<SherpaOnnxOnlineCtcFstDecoderConfig>.offset(of: \.graph)!) max_active=\(MemoryLayout<SherpaOnnxOnlineCtcFstDecoderConfig>.offset(of: \.max_active)!)",
            "HomophoneReplacer size=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.size) stride=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.stride) align=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.alignment) dict_dir=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.offset(of: \.dict_dir)!) lexicon=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.offset(of: \.lexicon)!) rule_fsts=\(MemoryLayout<SherpaOnnxHomophoneReplacerConfig>.offset(of: \.rule_fsts)!)",
            "OnlineModelConfig size=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.alignment) transducer=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.transducer)!) paraformer=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.paraformer)!) zipformer2_ctc=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.zipformer2_ctc)!) tokens=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.tokens)!) num_threads=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.num_threads)!) provider=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.provider)!) debug=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.debug)!) model_type=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.model_type)!) modeling_unit=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.modeling_unit)!) bpe_vocab=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.bpe_vocab)!) tokens_buf=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.tokens_buf)!) tokens_buf_size=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.tokens_buf_size)!) nemo_ctc=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.nemo_ctc)!) t_one_ctc=\(MemoryLayout<SherpaOnnxOnlineModelConfig>.offset(of: \.t_one_ctc)!)",
            "OnlineRecognizerConfig size=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.size) stride=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.stride) align=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.alignment) feat_config=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.feat_config)!) model_config=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.model_config)!) decoding_method=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.decoding_method)!) max_active_paths=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.max_active_paths)!) enable_endpoint=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.enable_endpoint)!) rule1=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.rule1_min_trailing_silence)!) rule2=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.rule2_min_trailing_silence)!) rule3=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.rule3_min_utterance_length)!) hotwords_file=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.hotwords_file)!) hotwords_score=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.hotwords_score)!) ctc_fst=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.ctc_fst_decoder_config)!) rule_fsts=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.rule_fsts)!) rule_fars=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.rule_fars)!) blank_penalty=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.blank_penalty)!) hotwords_buf=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.hotwords_buf)!) hotwords_buf_size=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.hotwords_buf_size)!) hr=\(MemoryLayout<SherpaOnnxOnlineRecognizerConfig>.offset(of: \.hr)!)",
            "OnlineRecognizerResult size=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.size) stride=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.stride) align=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.alignment) text=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.text)!) tokens=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.tokens)!) tokens_arr=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.tokens_arr)!) timestamps=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.timestamps)!) count=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.count)!) json=\(MemoryLayout<SherpaOnnxOnlineRecognizerResult>.offset(of: \.json)!)",
        ]
        return lines.joined(separator: "\n")
    }
}
