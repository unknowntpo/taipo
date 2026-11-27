// Spec 033 Behavior 8: the frame protocol between the input method process and TaipoVoiceHelper.
// Shared by the IME-side client, the real helper and the test-only fake helper. No sherpa-onnx here.
//
// Frame = 16-byte header + payload. Every number is little-endian.
//   u32 magic "TVH1" | u8 version | u8 type | u16 reserved (0) | u32 request id | u32 payload length
// Requests:  load (1), transcribe (2), score (3). Responses: ready (0x81), text (0x82), error (0x83),
// scores (0x84). Spec 034 Stage 4: score and scores exist only in version 2 (shared-LLM decisions).
//
// Spec 034 Behavior 4: version 1 is the SenseVoice helper (TaipoVoiceHelper); version 2 is the Qwen
// helper (TaipoQwenHelper). Only the `load` payload differs; transcribe, ready, text and error frames
// are byte-identical apart from the version byte. Each side speaks exactly one version, and a frame
// of the other version is a protocol error.

public enum VoiceHelperFrameType: UInt8, Sendable, CaseIterable {
    case load = 0x01
    case transcribe = 0x02
    /// Spec 034 Stage 4 (version 2 only): score candidate texts after a prefix, text only.
    case score = 0x03
    case ready = 0x81
    case text = 0x82
    case error = 0x83
    /// Spec 034 Stage 4 (version 2 only): one log-probability sum per candidate.
    case scores = 0x84

    public var isRequest: Bool { rawValue < 0x80 }
}

/// The only failure detail a helper reports: a code, never free text, so no path can leak (Behavior 8).
public enum VoiceHelperErrorCode: UInt8, Sendable, CaseIterable {
    case missingRuntime = 1
    case missingModelFiles = 2
    case loadFailed = 3
    case transcriptionFailed = 4
    /// Spec 034 Behavior 4: the Qwen helper has no usable Metal device.
    case gpuUnavailable = 5
}

public enum VoiceHelperProtocolError: Error, Equatable, Sendable {
    case badMagic
    case badVersion(UInt8)
    case unknownType(UInt8)
    case unexpectedType(VoiceHelperFrameType)
    case payloadTooLarge(type: VoiceHelperFrameType, length: UInt32)
    case malformedPayload(VoiceHelperFrameType)
    case invalidUTF8
    case requestIDMismatch(expected: UInt32, got: UInt32)
    case unknownErrorCode(UInt8)
    /// A transcribe request over `maxSamples`; thrown before anything is written.
    case tooManySamples(Int)
}

public enum VoiceHelperFrame {
    public static let magic: UInt32 = 0x3148_5654  // bytes "TVH1"
    /// Spec 033: the SenseVoice helper's version.
    public static let version: UInt8 = 1
    /// Spec 034 Behavior 4: the Qwen helper's version.
    public static let qwenVersion: UInt8 = 2
    public static let headerSize = 16
    /// 120 s at 16 kHz: twice the Spec 012 60 s limit, only as a guard (Behavior 8).
    public static let maxSamples = 1_920_000
    /// Response text limit in UTF-8 bytes (Behavior 8).
    public static let maxTextBytes = 65_536
    /// The load request carries four paths or names and three numbers.
    public static let maxLoadPayload = 16_384
    static let textPrefix = 8  // f64 inference ms
    /// Spec 034 Stage 4: at most this many candidates per `score` (the IME sends at most 5).
    public static let maxScoreTexts = 8
    /// Spec 034 Stage 4: the `score` payload limit (prefix, candidates and their lengths).
    public static let maxScorePayload = 16_384
    static let scoresPrefix = 12  // f64 inference ms + u32 count

    public struct Header: Equatable, Sendable {
        public let type: VoiceHelperFrameType
        public let requestID: UInt32
        public let length: UInt32

        public init(type: VoiceHelperFrameType, requestID: UInt32, length: UInt32) {
            self.type = type
            self.requestID = requestID
            self.length = length
        }
    }

    public static func maxPayload(for type: VoiceHelperFrameType) -> UInt32 {
        switch type {
        case .load: return UInt32(maxLoadPayload)
        case .transcribe: return UInt32(maxSamples * 4)
        case .ready: return 8
        case .text: return UInt32(textPrefix + maxTextBytes)
        case .error: return 1
        case .score: return UInt32(maxScorePayload)
        case .scores: return UInt32(scoresPrefix + 8 * maxScoreTexts)
        }
    }

    /// Spec 034 Stage 4: the frame types a reader of `version` accepts. Version 1 has no score frames.
    public static func speaks(_ type: VoiceHelperFrameType, version: UInt8) -> Bool {
        switch type {
        case .score, .scores: return version == qwenVersion
        case .load, .transcribe, .ready, .text, .error: return true
        }
    }

    // MARK: Header

    public static func encodeHeader(_ header: Header, version: UInt8 = VoiceHelperFrame.version) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(headerSize)
        append(magic, to: &out)
        out.append(version)
        out.append(header.type.rawValue)
        append(UInt16(0), to: &out)
        append(header.requestID, to: &out)
        append(header.length, to: &out)
        return out
    }

    /// Validates magic, version, type and the per-type payload limit, so a bad length field can
    /// never make a reader allocate more than the limit. `version` is the one version the reader speaks.
    public static func decodeHeader(_ bytes: [UInt8], version: UInt8 = VoiceHelperFrame.version) throws -> Header {
        precondition(bytes.count == headerSize)
        guard readU32(bytes, 0) == magic else { throw VoiceHelperProtocolError.badMagic }
        guard bytes[4] == version else { throw VoiceHelperProtocolError.badVersion(bytes[4]) }
        guard let type = VoiceHelperFrameType(rawValue: bytes[5]), speaks(type, version: version) else {
            throw VoiceHelperProtocolError.unknownType(bytes[5])
        }
        let id = readU32(bytes, 8)
        let length = readU32(bytes, 12)
        guard length <= maxPayload(for: type) else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: type, length: length)
        }
        return Header(type: type, requestID: id, length: length)
    }

    // MARK: Requests

    /// Spec 034 Stage 4: a text-only decision request. `prefix` is the prompt plus the text before the
    /// cursor; each candidate is scored as the sum of its token log-probabilities after it.
    public struct ScoreRequest: Equatable, Sendable {
        public let prefix: String
        public let texts: [String]

        public init(prefix: String, texts: [String]) {
            self.prefix = prefix
            self.texts = texts
        }
    }

    /// Payload: u32 count n (1–8), then u32 length + UTF-8 for the prefix and each candidate.
    /// Throws before anything is written when n or the size is over its limit. Version 2 only.
    public static func encodeScore(id: UInt32, _ request: ScoreRequest) throws -> [UInt8] {
        guard (1 ... maxScoreTexts).contains(request.texts.count) else {
            throw VoiceHelperProtocolError.malformedPayload(.score)
        }
        var payload: [UInt8] = []
        append(UInt32(request.texts.count), to: &payload)
        for text in [request.prefix] + request.texts {
            let bytes = Array(text.utf8)
            append(UInt32(bytes.count), to: &payload)
            payload += bytes
            // Checked as it grows, so an oversized prefix is never copied in full.
            guard payload.count <= maxScorePayload else { break }
        }
        guard payload.count <= maxScorePayload else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .score, length: UInt32(clamping: scoreSize(request)))
        }
        return encodeHeader(Header(type: .score, requestID: id, length: UInt32(payload.count)), version: qwenVersion) + payload
    }

    static func scoreSize(_ request: ScoreRequest) -> Int {
        4 + ([request.prefix] + request.texts).reduce(0) { $0 + 4 + $1.utf8.count }
    }

    public static func decodeScore(_ payload: [UInt8]) throws -> ScoreRequest {
        var at = 0
        func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, at + n <= payload.count else { throw VoiceHelperProtocolError.malformedPayload(.score) }
            defer { at += n }
            return Array(payload[at ..< at + n])
        }
        let count = Int(readU32(try take(4), 0))
        guard (1 ... maxScoreTexts).contains(count) else { throw VoiceHelperProtocolError.malformedPayload(.score) }
        var texts: [String] = []
        for _ in 0 ... count {
            let length = Int(readU32(try take(4), 0))
            guard let text = validUTF8(try take(length)) else { throw VoiceHelperProtocolError.invalidUTF8 }
            texts.append(text)
        }
        guard at == payload.count else { throw VoiceHelperProtocolError.malformedPayload(.score) }
        return ScoreRequest(prefix: texts[0], texts: Array(texts.dropFirst()))
    }

    /// Spec 034 Stage 4: a `scores` answer must carry one score per requested candidate.
    public static func checkScoreCount(_ scores: [Double], expected: Int) throws {
        guard scores.count == expected else { throw VoiceHelperProtocolError.malformedPayload(.scores) }
    }

    public struct LoadRequest: Equatable, Sendable {
        public let libraryPath: String
        public let modelPath: String
        public let tokensPath: String
        public let language: String
        public let numThreads: Int32
        public let useITN: Bool

        public init(libraryPath: String, modelPath: String, tokensPath: String,
                    language: String, numThreads: Int32, useITN: Bool) {
            self.libraryPath = libraryPath
            self.modelPath = modelPath
            self.tokensPath = tokensPath
            self.language = language
            self.numThreads = numThreads
            self.useITN = useITN
        }
    }

    public static func encodeLoad(id: UInt32, _ request: LoadRequest) throws -> [UInt8] {
        var payload: [UInt8] = []
        append(UInt32(bitPattern: request.numThreads), to: &payload)
        payload.append(request.useITN ? 1 : 0)
        for text in [request.libraryPath, request.modelPath, request.tokensPath, request.language] {
            let bytes = Array(text.utf8)
            append(UInt32(bytes.count), to: &payload)
            payload += bytes
        }
        guard payload.count <= maxLoadPayload else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(payload.count))
        }
        return encodeHeader(Header(type: .load, requestID: id, length: UInt32(payload.count))) + payload
    }

    public static func decodeLoad(_ payload: [UInt8]) throws -> LoadRequest {
        var at = 0
        func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, at + n <= payload.count else { throw VoiceHelperProtocolError.malformedPayload(.load) }
            defer { at += n }
            return payload[at ..< at + n]
        }
        let threads = Int32(bitPattern: readU32(Array(try take(4)), 0))
        let itn = try take(1).first!
        var texts: [String] = []
        for _ in 0 ..< 4 {
            let count = Int(readU32(Array(try take(4)), 0))
            guard let text = validUTF8(try take(count)) else {
                throw VoiceHelperProtocolError.invalidUTF8
            }
            texts.append(text)
        }
        guard at == payload.count, itn <= 1 else { throw VoiceHelperProtocolError.malformedPayload(.load) }
        return LoadRequest(libraryPath: texts[0], modelPath: texts[1], tokensPath: texts[2],
                           language: texts[3], numThreads: threads, useITN: itn == 1)
    }

    /// Spec 034 Behavior 4: the version 2 `load` for TaipoQwenHelper. No dylib path.
    public struct QwenLoadRequest: Equatable, Sendable {
        public let modelDirectory: String
        /// Always `Chinese` from the IME (Behavior 9).
        public let language: String
        /// MLX buffer cache limit in bytes (Behavior 3).
        public let cacheLimitBytes: UInt64
        /// Spec 034 Stage 5 (D4): false when the helper starts for a decision only; it then loads the
        /// audio encoder on the first voice request.
        public let audioEncoder: Bool

        public init(modelDirectory: String, language: String, cacheLimitBytes: UInt64, audioEncoder: Bool = true) {
            self.modelDirectory = modelDirectory
            self.language = language
            self.cacheLimitBytes = cacheLimitBytes
            self.audioEncoder = audioEncoder
        }
    }

    /// Payload: u64 cache limit, then u32 length + UTF-8 for the model directory and the language,
    /// then u8 audio encoder (1 = load it now, 0 = decision only; Stage 5, D4).
    public static func encodeQwenLoad(id: UInt32, _ request: QwenLoadRequest) throws -> [UInt8] {
        var payload: [UInt8] = []
        append(request.cacheLimitBytes, to: &payload)
        for text in [request.modelDirectory, request.language] {
            let bytes = Array(text.utf8)
            append(UInt32(bytes.count), to: &payload)
            payload += bytes
        }
        payload.append(request.audioEncoder ? 1 : 0)
        guard payload.count <= maxLoadPayload else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(payload.count))
        }
        return encodeHeader(Header(type: .load, requestID: id, length: UInt32(payload.count)), version: qwenVersion) + payload
    }

    public static func decodeQwenLoad(_ payload: [UInt8]) throws -> QwenLoadRequest {
        var at = 0
        func take(_ n: Int) throws -> [UInt8] {
            guard n >= 0, at + n <= payload.count else { throw VoiceHelperProtocolError.malformedPayload(.load) }
            defer { at += n }
            return Array(payload[at ..< at + n])
        }
        let cache = readU64(try take(8), 0)
        var texts: [String] = []
        for _ in 0 ..< 2 {
            let count = Int(readU32(try take(4), 0))
            guard let text = validUTF8(try take(count)) else { throw VoiceHelperProtocolError.invalidUTF8 }
            texts.append(text)
        }
        let encoder = try take(1)[0]
        guard encoder <= 1 else { throw VoiceHelperProtocolError.malformedPayload(.load) }
        guard at == payload.count else { throw VoiceHelperProtocolError.malformedPayload(.load) }
        return QwenLoadRequest(modelDirectory: texts[0], language: texts[1], cacheLimitBytes: cache,
                               audioEncoder: encoder == 1)
    }

    /// Throws `tooManySamples` before building anything (C6 samples-over-cap).
    public static func checkSampleCount(_ count: Int) throws {
        guard count <= maxSamples else { throw VoiceHelperProtocolError.tooManySamples(count) }
    }

    /// Samples travel as raw float32 bytes (Behavior 8), not JSON or text.
    public static func encodeTranscribeHeader(id: UInt32, sampleCount: Int,
                                              version: UInt8 = VoiceHelperFrame.version) throws -> [UInt8] {
        try checkSampleCount(sampleCount)
        return encodeHeader(Header(type: .transcribe, requestID: id, length: UInt32(sampleCount * 4)), version: version)
    }

    public static func encodeTranscribe(id: UInt32, samples: [Float], version: UInt8 = VoiceHelperFrame.version) throws -> [UInt8] {
        try encodeTranscribeHeader(id: id, sampleCount: samples.count, version: version) + sampleBytes(samples)
    }

    public static func sampleBytes(_ samples: [Float]) -> [UInt8] {
        #if _endian(little)
        return samples.withUnsafeBytes { Array($0) }
        #else
        var out = [UInt8]()
        out.reserveCapacity(samples.count * 4)
        for sample in samples { append(sample.bitPattern, to: &out) }
        return out
        #endif
    }

    public static func decodeSamples(_ payload: [UInt8]) throws -> [Float] {
        guard payload.count % 4 == 0 else { throw VoiceHelperProtocolError.malformedPayload(.transcribe) }
        try checkSampleCount(payload.count / 4)
        var samples = [Float](repeating: 0, count: payload.count / 4)
        #if _endian(little)
        samples.withUnsafeMutableBytes { dst in payload.withUnsafeBytes { dst.copyMemory(from: $0) } }
        #else
        for i in samples.indices { samples[i] = Float(bitPattern: readU32(payload, i * 4)) }
        #endif
        return samples
    }

    // MARK: Responses

    public enum Response: Equatable, Sendable {
        case ready(loadMs: Double)
        case text(String, inferenceMs: Double)
        case error(VoiceHelperErrorCode)
        /// Spec 034 Stage 4: −∞ travels as its raw f64 bit pattern.
        case scores([Double], inferenceMs: Double)
    }

    /// Throws on a text over `maxTextBytes`; the helper must never send one.
    public static func encodeResponse(id: UInt32, _ response: Response,
                                      version: UInt8 = VoiceHelperFrame.version) throws -> [UInt8] {
        var payload: [UInt8] = []
        let type: VoiceHelperFrameType
        switch response {
        case let .ready(ms):
            type = .ready
            append(ms.bitPattern, to: &payload)
        case let .text(text, ms):
            type = .text
            let bytes = Array(text.utf8)
            guard bytes.count <= maxTextBytes else {
                throw VoiceHelperProtocolError.payloadTooLarge(type: .text, length: UInt32(textPrefix + bytes.count))
            }
            append(ms.bitPattern, to: &payload)
            payload += bytes
        case let .error(code):
            type = .error
            payload.append(code.rawValue)
        case let .scores(scores, ms):
            type = .scores
            guard scores.count <= maxScoreTexts else {
                throw VoiceHelperProtocolError.payloadTooLarge(type: .scores, length: UInt32(scoresPrefix + 8 * scores.count))
            }
            append(ms.bitPattern, to: &payload)
            append(UInt32(scores.count), to: &payload)
            for score in scores { append(score.bitPattern, to: &payload) }
        }
        return encodeHeader(Header(type: type, requestID: id, length: UInt32(payload.count)), version: version) + payload
    }

    /// Decodes a response payload for a validated header. Invalid UTF-8 is a protocol error, so no
    /// partial text is ever returned (C13).
    public static func decodeResponse(_ header: Header, _ payload: [UInt8]) throws -> Response {
        precondition(payload.count == Int(header.length))
        switch header.type {
        case .ready:
            guard payload.count == 8 else { throw VoiceHelperProtocolError.malformedPayload(.ready) }
            return .ready(loadMs: Double(bitPattern: readU64(payload, 0)))
        case .text:
            guard payload.count >= textPrefix else { throw VoiceHelperProtocolError.malformedPayload(.text) }
            let ms = Double(bitPattern: readU64(payload, 0))
            guard let text = validUTF8(payload[textPrefix...]) else {
                throw VoiceHelperProtocolError.invalidUTF8
            }
            return .text(text, inferenceMs: ms)
        case .error:
            guard payload.count == 1 else { throw VoiceHelperProtocolError.malformedPayload(.error) }
            guard let code = VoiceHelperErrorCode(rawValue: payload[0]) else {
                throw VoiceHelperProtocolError.unknownErrorCode(payload[0])
            }
            return .error(code)
        case .scores:
            guard payload.count >= scoresPrefix else { throw VoiceHelperProtocolError.malformedPayload(.scores) }
            let count = Int(readU32(payload, 8))
            guard count <= maxScoreTexts, payload.count == scoresPrefix + 8 * count else {
                throw VoiceHelperProtocolError.malformedPayload(.scores)
            }
            let scores = (0 ..< count).map { Double(bitPattern: readU64(payload, scoresPrefix + 8 * $0)) }
            return .scores(scores, inferenceMs: Double(bitPattern: readU64(payload, 0)))
        case .load, .transcribe, .score:
            throw VoiceHelperProtocolError.unexpectedType(header.type)
        }
    }

    /// Strict UTF-8 decoding: nil on any invalid sequence (never a repaired, partial string).
    static func validUTF8<C: Collection>(_ bytes: C) -> String? where C.Element == UInt8 {
        var iterator = bytes.makeIterator()
        var parser = Unicode.UTF8.ForwardParser()
        var scalars = String.UnicodeScalarView()
        while true {
            switch parser.parseScalar(from: &iterator) {
            case let .valid(encoded): scalars.append(Unicode.UTF8.decode(encoded))
            case .emptyInput: return String(scalars)
            case .error: return nil
            }
        }
    }

    // MARK: Little-endian helpers

    static func append<T: FixedWidthInteger>(_ value: T, to out: inout [UInt8]) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
    }

    static func readU32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0 ..< 4 { v |= UInt32(bytes[at + i]) << (8 * UInt32(i)) }
        return v
    }

    static func readU64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0 ..< 8 { v |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }
        return v
    }
}
