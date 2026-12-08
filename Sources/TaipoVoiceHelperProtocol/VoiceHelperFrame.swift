// Spec 033 Behavior 8: the frame protocol between the input method process and TaipoVoiceHelper.
// Shared by the IME-side client, the real helper and the test-only fake helper. No sherpa-onnx here.
//
// Frame = 16-byte header + payload. Every number is little-endian.
//   u32 magic "TVH1" | u8 version | u8 type | u16 reserved (0) | u32 request id | u32 payload length
// Requests: load (1), transcribe (2). Responses: ready (0x81), text (0x82), error (0x83).
// Legacy decision-model frames (0x03 score, 0x84 scores) were removed with OD11 and are rejected
// as `unknownType` protocol errors.
//
// Spec 034 Behavior 4: version 1 is the SenseVoice helper (TaipoVoiceHelper); version 2 is the Qwen
// helper (TaipoQwenHelper). Only the `load` payload differs; transcribe, ready, text and error frames
// are byte-identical apart from the version byte. Each side speaks exactly one version, and a frame
// of the other version is a protocol error.

public enum VoiceHelperFrameType: UInt8, Sendable, CaseIterable {
    case load = 0x01
    case transcribe = 0x02
    /// Spec 050 (v2 Qwen only): score 2..4 Key2Text candidates via zero-generation causal `log P`.
    case scoreCandidates = 0x04
    case ready = 0x81
    case text = 0x82
    case error = 0x83
    /// Spec 050 (v2 Qwen only): `f64 inferenceMs` + `u16 count` + `count * f32 sumLogP`.
    case candidateScores = 0x85

    public var isRequest: Bool { rawValue < 0x80 }

    /// True for frames valid only on protocol version 2 (`TaipoQwenHelper`).
    public var isQwenV2Only: Bool {
        self == .scoreCandidates || self == .candidateScores
    }
}

/// The only failure detail a helper reports: a code, never free text, so no path can leak (Behavior 8).
public enum VoiceHelperErrorCode: UInt8, Sendable, CaseIterable {
    case missingRuntime = 1
    case missingModelFiles = 2
    case loadFailed = 3
    case transcriptionFailed = 4
    /// Spec 034 Behavior 4: the Qwen helper has no usable Metal device.
    case gpuUnavailable = 5
    /// Spec 050 Behavior 2: candidate `log P` scoring failed (helper stays alive).
    case scoringFailed = 6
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
    /// The load request carries paths, names, numbers, and (v2, Spec 045) optional hotwords context.
    public static let maxLoadPayload = 16_384
    /// Spec 045 (OD2=A, OD3=A): wire ceiling in UTF-8 bytes for `QwenLoadRequest.context`.
    public static let maxQwenContextBytes = 4_096
    /// Spec 050 Behavior 2: bounds for `scoreCandidates` (0x04) and `candidateScores` (0x85).
    public static let minScoreCandidates = 2
    public static let maxScoreCandidates = 4
    public static let maxScoreCandidateBytes = 1_024
    public static let maxScoreCandidatesPayload = 4_096
    public static let maxCandidateScoresPayload = 8 + 2 + maxScoreCandidates * 4
    static let textPrefix = 8  // f64 inference ms
    static let candidateScoresPrefix = 10  // f64 inferenceMs + u16 count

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
        case .scoreCandidates: return UInt32(maxScoreCandidatesPayload)
        case .ready: return 8
        case .text: return UInt32(textPrefix + maxTextBytes)
        case .error: return 1
        case .candidateScores: return UInt32(maxCandidateScoresPayload)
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
        guard let type = VoiceHelperFrameType(rawValue: bytes[5]) else {
            throw VoiceHelperProtocolError.unknownType(bytes[5])
        }
        if type.isQwenV2Only, version != qwenVersion {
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
    /// OD11 removed decision-only starts; the audio encoder is always loaded (wire byte is always 1).
    /// Spec 045 (OD2=A): carries optional `context` hotwords string for `Qwen3ASRModel.generate(context:)`.
    public struct QwenLoadRequest: Equatable, Sendable {
        public let modelDirectory: String
        /// Always `Chinese` from the IME (Behavior 9).
        public let language: String
        /// MLX buffer cache limit in bytes (Behavior 3).
        public let cacheLimitBytes: UInt64
        /// Spec 045: sanitized hotwords context string; empty when no hotwords are configured.
        public let context: String

        public init(modelDirectory: String, language: String, cacheLimitBytes: UInt64, context: String = "") {
            self.modelDirectory = modelDirectory
            self.language = language
            self.cacheLimitBytes = cacheLimitBytes
            self.context = context
        }
    }

    /// Spec 045 (OD3=A): strips Qwen3-ASR chat/audio special-token markers (`<|...|>`, residual `<|`/`|>`,
    /// `<asr_text>`) and ASCII control characters on raw Unicode scalars (never Swift `Character` grapheme
    /// clusters, so Prepend/combining scalars around `<` or `>` cannot bypass matching) so user hotwords
    /// can never corrupt `buildPromptText` or `mergeAudioFeatures`. Pure Swift stdlib; shared by
    /// `TaipoIME` and `TaipoQwenHelper`.
    public static func sanitizeQwenContext(_ text: String) -> String {
        let lt = Unicode.Scalar(0x3C)!    // '<'
        let gt = Unicode.Scalar(0x3E)!    // '>'
        let pipe = Unicode.Scalar(0x7C)!  // '|'
        let space = Unicode.Scalar(0x20)! // ' '

        var scalars = Array(text.unicodeScalars)
        while true {
            let before = scalars
            // Strip matched `<|...|>` spans on raw Unicode scalars (handles nested markers over iterations).
            var stripped: [Unicode.Scalar] = []
            stripped.reserveCapacity(scalars.count)
            var i = 0
            while i < scalars.count {
                if i + 1 < scalars.count, scalars[i] == lt, scalars[i + 1] == pipe {
                    var scan = i + 2
                    var closed: Int?
                    while scan + 1 < scalars.count {
                        if scalars[scan] == pipe, scalars[scan + 1] == gt {
                            closed = scan + 2
                            break
                        }
                        scan += 1
                    }
                    if let end = closed {
                        stripped.append(space)
                        i = end
                        continue
                    }
                }
                stripped.append(scalars[i])
                i += 1
            }
            // Strip any residual `<|`, `|>`, and `<asr_text>` (ASCII case-insensitive) on raw scalars.
            scalars = removeLiteralMarkers(stripped)
            if scalars == before { break }
        }
        // Replace control characters and whitespace runs with a single ASCII space, trimming ends.
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in scalars {
            let isControl = scalar.value < 0x20 || scalar.value == 0x7F
            let isSpace = isControl || scalar.properties.isWhitespace
            if isSpace {
                if !out.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    out.append(space)
                    pendingSpace = false
                }
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func removeLiteralMarkers(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        let lt = Unicode.Scalar(0x3C)!
        let gt = Unicode.Scalar(0x3E)!
        let pipe = Unicode.Scalar(0x7C)!
        let space = Unicode.Scalar(0x20)!
        let target: [UInt32] = Array("<asr_text>".unicodeScalars.map(\.value))

        var out: [Unicode.Scalar] = []
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if i + 1 < scalars.count,
               (scalars[i] == lt && scalars[i + 1] == pipe) || (scalars[i] == pipe && scalars[i + 1] == gt) {
                out.append(space)
                i += 2
                continue
            }
            if i + target.count <= scalars.count {
                var matched = true
                for k in 0 ..< target.count {
                    let v = scalars[i + k].value
                    let lower = (v >= 65 && v <= 90) ? (v + 32) : v
                    if lower != target[k] { matched = false; break }
                }
                if matched {
                    out.append(space)
                    i += target.count
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return out
    }

    /// Payload: u64 cache limit, u32 length + UTF-8 for model directory and language,
    /// u8 audio encoder (always 1; 0 is a protocol error after OD11),
    /// then u32 length + UTF-8 for `context` (Spec 045, capped at `maxQwenContextBytes`).
    public static func encodeQwenLoad(id: UInt32, _ request: QwenLoadRequest) throws -> [UInt8] {
        let contextBytes = Array(request.context.utf8)
        guard contextBytes.count <= maxQwenContextBytes else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(contextBytes.count))
        }
        var payload: [UInt8] = []
        append(request.cacheLimitBytes, to: &payload)
        for text in [request.modelDirectory, request.language] {
            let bytes = Array(text.utf8)
            append(UInt32(bytes.count), to: &payload)
            payload += bytes
        }
        payload.append(1)
        append(UInt32(contextBytes.count), to: &payload)
        payload += contextBytes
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
        guard encoder == 1 else { throw VoiceHelperProtocolError.malformedPayload(.load) }
        let contextCount = Int(readU32(try take(4), 0))
        guard contextCount <= maxQwenContextBytes else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(contextCount))
        }
        guard let context = validUTF8(try take(contextCount)) else { throw VoiceHelperProtocolError.invalidUTF8 }
        guard at == payload.count else { throw VoiceHelperProtocolError.malformedPayload(.load) }
        return QwenLoadRequest(modelDirectory: texts[0], language: texts[1], cacheLimitBytes: cache, context: context)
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

    /// Spec 050 Behavior 2 (v2 only): `[u16 count (2...4)] + count * ([u16 textLen (1...1024)] + UTF-8)`.
    public static func encodeScoreCandidates(id: UInt32, candidates: [String]) throws -> [UInt8] {
        guard (minScoreCandidates ... maxScoreCandidates).contains(candidates.count) else {
            throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
        }
        var payload: [UInt8] = []
        append(UInt16(candidates.count), to: &payload)
        for text in candidates {
            let bytes = Array(text.utf8)
            guard !bytes.isEmpty else {
                throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
            }
            guard bytes.count <= maxScoreCandidateBytes else {
                throw VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: UInt32(bytes.count))
            }
            let nextCount = payload.count + 2 + bytes.count
            guard nextCount <= maxScoreCandidatesPayload else {
                throw VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: UInt32(nextCount))
            }
            append(UInt16(bytes.count), to: &payload)
            payload += bytes
        }
        return encodeHeader(
            Header(type: .scoreCandidates, requestID: id, length: UInt32(payload.count)),
            version: qwenVersion
        ) + payload
    }

    /// Spec 050 Behavior 2 (v2 only): strictly decodes 2..4 non-empty UTF-8 candidates with no trailing bytes.
    public static func decodeScoreCandidates(_ payload: [UInt8]) throws -> [String] {
        guard payload.count <= maxScoreCandidatesPayload else {
            throw VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: UInt32(payload.count))
        }
        var at = 0
        func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, at + n <= payload.count else {
                throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
            }
            defer { at += n }
            return payload[at ..< at + n]
        }
        let countBytes = Array(try take(2))
        let count = Int(readU16(countBytes, 0))
        guard (minScoreCandidates ... maxScoreCandidates).contains(count) else {
            throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
        }
        var candidates: [String] = []
        candidates.reserveCapacity(count)
        for _ in 0 ..< count {
            let lenBytes = Array(try take(2))
            let textLen = Int(readU16(lenBytes, 0))
            guard textLen >= 1 else {
                throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
            }
            guard textLen <= maxScoreCandidateBytes else {
                throw VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: UInt32(textLen))
            }
            guard let text = validUTF8(try take(textLen)) else {
                throw VoiceHelperProtocolError.invalidUTF8
            }
            candidates.append(text)
        }
        guard at == payload.count else {
            throw VoiceHelperProtocolError.malformedPayload(.scoreCandidates)
        }
        return candidates
    }

    // MARK: Responses

    public enum Response: Equatable, Sendable {
        case ready(loadMs: Double)
        case text(String, inferenceMs: Double)
        case error(VoiceHelperErrorCode)
        /// Spec 050 Behavior 2 (v2 only): finite `sum log P` scores aligned with request candidates.
        case candidateScores([Float], inferenceMs: Double)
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
        case let .candidateScores(scores, ms):
            guard version == qwenVersion else {
                throw VoiceHelperProtocolError.badVersion(version)
            }
            guard (minScoreCandidates ... maxScoreCandidates).contains(scores.count),
                  ms.isFinite,
                  scores.allSatisfy(\.isFinite) else {
                throw VoiceHelperProtocolError.malformedPayload(.candidateScores)
            }
            type = .candidateScores
            append(ms.bitPattern, to: &payload)
            append(UInt16(scores.count), to: &payload)
            for score in scores {
                append(score.bitPattern, to: &payload)
            }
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
        case .candidateScores:
            guard payload.count >= candidateScoresPrefix else {
                throw VoiceHelperProtocolError.malformedPayload(.candidateScores)
            }
            let ms = Double(bitPattern: readU64(payload, 0))
            guard ms.isFinite else { throw VoiceHelperProtocolError.malformedPayload(.candidateScores) }
            let count = Int(readU16(payload, 8))
            guard (minScoreCandidates ... maxScoreCandidates).contains(count),
                  payload.count == candidateScoresPrefix + count * 4 else {
                throw VoiceHelperProtocolError.malformedPayload(.candidateScores)
            }
            var scores: [Float] = []
            scores.reserveCapacity(count)
            for i in 0 ..< count {
                let score = Float(bitPattern: readU32(payload, candidateScoresPrefix + i * 4))
                guard score.isFinite else {
                    throw VoiceHelperProtocolError.malformedPayload(.candidateScores)
                }
                scores.append(score)
            }
            return .candidateScores(scores, inferenceMs: ms)
        case .load, .transcribe, .scoreCandidates:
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

    static func readU16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | (UInt16(bytes[at + 1]) << 8)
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
