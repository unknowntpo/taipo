import Foundation

/// Non-streaming SenseVoice recognizer backed by sherpa-onnx v2.0.3 offline C API (`dlopen`).
public final class SherpaOfflineRecognizer: @unchecked Sendable {
    public typealias FnGetVersionStr = @convention(c) () -> UnsafePointer<CChar>?
    public typealias FnCreateOfflineRecognizer = @convention(c) (UnsafeRawPointer?) -> OpaquePointer?
    public typealias FnDestroyOfflineRecognizer = @convention(c) (OpaquePointer?) -> Void
    public typealias FnCreateOfflineStream = @convention(c) (OpaquePointer?) -> OpaquePointer?
    public typealias FnDestroyOfflineStream = @convention(c) (OpaquePointer?) -> Void
    public typealias FnAcceptWaveformOffline = @convention(c) (OpaquePointer?, Int32, UnsafePointer<Float>?, Int32) -> Void
    public typealias FnDecodeOfflineStream = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void
    public typealias FnGetOfflineStreamResultAsJson = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    public typealias FnDestroyOfflineStreamResultJson = @convention(c) (UnsafePointer<CChar>?) -> Void

    // Exact byte layout for sherpa-onnx v2.0.3 `SherpaOnnxOfflineRecognizerConfig` verified via clang offsetof.
    private static let offlineConfigSize = 624
    private static let sampleRateOffset = 0
    private static let featureDimOffset = 4
    private static let tokensOffset = 104
    private static let numThreadsOffset = 112
    private static let debugOffset = 116
    private static let providerOffset = 120
    private static let senseVoiceModelOffset = 160
    private static let senseVoiceLanguageOffset = 168
    private static let senseVoiceUseItnOffset = 176
    private static let decodingMethodOffset = 528

    public static var defaultSenseVoiceModelDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Taipo/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09")
    }

    private let dylib: SherpaDynamicLibrary
    private let recognizer: OpaquePointer
    private let fnDestroyRecognizer: FnDestroyOfflineRecognizer
    private let fnCreateStream: FnCreateOfflineStream
    private let fnDestroyStream: FnDestroyOfflineStream
    private let fnAcceptWaveform: FnAcceptWaveformOffline
    private let fnDecode: FnDecodeOfflineStream
    private let fnGetResultJson: FnGetOfflineStreamResultAsJson
    private let fnDestroyResultJson: FnDestroyOfflineStreamResultJson
    public let libraryVersion: String

    private struct StreamResultJSON: Decodable {
        let text: String?
    }

    public init(
        libraryPath: String,
        modelPath: String,
        tokensPath: String,
        // No defaults: a caller that drops one of these must not silently get another value.
        numThreads: Int32,
        language: String,
        useITN: Bool
    ) throws {
        try SherpaOnlineRecognizer.validatePaths(libraryPath: libraryPath, modelFiles: [modelPath, tokensPath])
        let loadedLib = try SherpaDynamicLibrary(libraryPath: libraryPath)

        let fnGetVersion: FnGetVersionStr = try loadedLib.symbol("SherpaOnnxGetVersionStr")
        let version = fnGetVersion().map { String(cString: $0) } ?? "unknown"
        guard version.hasPrefix("2.0.") else {
            throw SherpaBridgeError.unsupportedRuntimeVersion(version)
        }

        let fnCreateRecognizer: FnCreateOfflineRecognizer = try loadedLib.symbol("SherpaOnnxCreateOfflineRecognizer")
        self.fnDestroyRecognizer = try loadedLib.symbol("SherpaOnnxDestroyOfflineRecognizer")
        self.fnCreateStream = try loadedLib.symbol("SherpaOnnxCreateOfflineStream")
        self.fnDestroyStream = try loadedLib.symbol("SherpaOnnxDestroyOfflineStream")
        self.fnAcceptWaveform = try loadedLib.symbol("SherpaOnnxAcceptWaveformOffline")
        self.fnDecode = try loadedLib.symbol("SherpaOnnxDecodeOfflineStream")
        self.fnGetResultJson = try loadedLib.symbol("SherpaOnnxGetOfflineStreamResultAsJson")
        self.fnDestroyResultJson = try loadedLib.symbol("SherpaOnnxDestroyOfflineStreamResultJson")

        let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.offlineConfigSize, alignment: 8)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0)

        guard let base = raw.baseAddress else {
            throw SherpaBridgeError.recognizerCreateFailed
        }
        base.storeBytes(of: Int32(16_000), toByteOffset: Self.sampleRateOffset, as: Int32.self)
        base.storeBytes(of: Int32(80), toByteOffset: Self.featureDimOffset, as: Int32.self)
        base.storeBytes(of: numThreads, toByteOffset: Self.numThreadsOffset, as: Int32.self)
        base.storeBytes(of: Int32(0), toByteOffset: Self.debugOffset, as: Int32.self)
        base.storeBytes(of: Int32(useITN ? 1 : 0), toByteOffset: Self.senseVoiceUseItnOffset, as: Int32.self)

        let created: OpaquePointer? = tokensPath.withCString { tokensPtr in
            "cpu".withCString { providerPtr in
                modelPath.withCString { modelPtr in
                    language.withCString { languagePtr in
                        "greedy_search".withCString { decodingPtr in
                            base.storeBytes(of: tokensPtr, toByteOffset: Self.tokensOffset, as: UnsafePointer<CChar>.self)
                            base.storeBytes(of: providerPtr, toByteOffset: Self.providerOffset, as: UnsafePointer<CChar>.self)
                            base.storeBytes(of: modelPtr, toByteOffset: Self.senseVoiceModelOffset, as: UnsafePointer<CChar>.self)
                            base.storeBytes(of: languagePtr, toByteOffset: Self.senseVoiceLanguageOffset, as: UnsafePointer<CChar>.self)
                            base.storeBytes(of: decodingPtr, toByteOffset: Self.decodingMethodOffset, as: UnsafePointer<CChar>.self)
                            return fnCreateRecognizer(UnsafeRawPointer(base))
                        }
                    }
                }
            }
        }
        guard let rec = created else {
            throw SherpaBridgeError.recognizerCreateFailed
        }

        self.dylib = loadedLib
        self.recognizer = rec
        self.libraryVersion = version
    }

    deinit {
        fnDestroyRecognizer(recognizer)
    }

    /// Runs non-streaming SenseVoice recognition on 16 kHz mono samples.
    public func transcribe(samples: [Float], sampleRate: Int32 = 16_000) throws -> String {
        guard !samples.isEmpty else { return "" }
        guard let stream = fnCreateStream(recognizer) else {
            throw SherpaBridgeError.recognizerCreateFailed
        }
        defer { fnDestroyStream(stream) }

        samples.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            fnAcceptWaveform(stream, sampleRate, ptr, Int32(buf.count))
        }
        fnDecode(recognizer, stream)

        guard let jsonPtr = fnGetResultJson(stream) else { return "" }
        defer { fnDestroyResultJson(jsonPtr) }

        let jsonStr = String(cString: jsonPtr)
        guard let data = jsonStr.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(StreamResultJSON.self, from: data) else {
            return ""
        }
        return (parsed.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
