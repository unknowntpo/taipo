import Foundation

/// Spec 043 Behavior 7 & Spec 046 Behavior 6: the v2 frame protocol between the IME and
/// `TaipoKey2TextHelper`. Separate from `VoiceHelperFrame` (Spec 033/034).
///
/// Frame = 16-byte header + payload. Every number is little-endian.
///   u32 magic "TK2T" | u8 version (2) | u8 type | u16 reserved (0) | u32 request id | u32 payload length
/// Request:
///   convert (0x01): [u8 maxCandidates (1...4)] + [UTF-8 keys (<= 1,024 B)]
///   cancel  (0x02): empty payload (0 B); header.requestID names the in-flight Beam request to abort.
/// Responses:
///   candidates (0x81): [f64 inferenceMs] + [u16 count (0...4)]
///                      + count * ([u16 textLen] + [UTF-8 text] + [f32 score]) (total <= 4,096 B)
///   error (0x82): one `Key2TextErrorCode` byte; never free text, so nothing typed can leak in a log.
public enum Key2TextFrame {
    public static let magic: UInt32 = 0x5432_4B54  // bytes "TK2T"
    public static let version: UInt8 = 2
    public static let headerSize = 16
    public static let maxKeysBytes = 1_024
    public static let maxCandidates: UInt8 = 4
    public static let maxResponsePayloadBytes = 4_096
    static let convertPrefix = 1          // u8 maxCandidates
    static let candidatesPrefix = 10      // f64 inferenceMs (8) + u16 count (2)
    static let candidateEntryOverhead = 6 // u16 textLen (2) + f32 score (4)

    public enum FrameType: UInt8, Sendable, CaseIterable {
        case convert = 0x01
        case cancel = 0x02
        case candidates = 0x81
        case error = 0x82

        public var isRequest: Bool { rawValue < 0x80 }

        var maxPayload: UInt32 {
            switch self {
            case .convert: return UInt32(convertPrefix + maxKeysBytes)
            case .cancel: return 0
            case .candidates: return UInt32(maxResponsePayloadBytes)
            case .error: return 1
            }
        }
    }

    public struct Header: Equatable, Sendable {
        public let type: FrameType
        public let requestID: UInt32
        public let length: UInt32

        public init(type: FrameType, requestID: UInt32, length: UInt32) {
            self.type = type
            self.requestID = requestID
            self.length = length
        }
    }

    public struct ConvertRequest: Equatable, Sendable {
        public let keys: String
        public let maxCandidates: UInt8

        public init(keys: String, maxCandidates: UInt8) {
            self.keys = keys
            self.maxCandidates = maxCandidates
        }
    }

    public enum Response: Equatable, Sendable {
        case candidates([Key2TextCandidate], inferenceMs: Double)
        case error(Key2TextErrorCode)
    }

    public enum ProtocolError: Error, Equatable, Sendable {
        case badMagic
        case badVersion(UInt8)
        case unknownType(UInt8)
        case payloadTooLarge(UInt32)
        case malformedPayload
        case invalidUTF8
        case unknownErrorCode(UInt8)
    }

    public static func encodeHeader(_ header: Header) -> [UInt8] {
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

    /// Checks magic, version, type and the per-type payload limit before anything is allocated.
    public static func decodeHeader(_ bytes: [UInt8]) throws -> Header {
        guard bytes.count == headerSize else { throw ProtocolError.malformedPayload }
        guard readU32(bytes, 0) == magic else { throw ProtocolError.badMagic }
        guard bytes[4] == version else { throw ProtocolError.badVersion(bytes[4]) }
        guard let type = FrameType(rawValue: bytes[5]) else { throw ProtocolError.unknownType(bytes[5]) }
        let length = readU32(bytes, 12)
        guard length <= type.maxPayload else { throw ProtocolError.payloadTooLarge(length) }
        return Header(type: type, requestID: readU32(bytes, 8), length: length)
    }

    /// Throws before anything is written when `maxCandidates` is out of `1...4` or `keys` exceeds `maxKeysBytes`.
    public static func encodeConvert(id: UInt32, keys: String, maxCandidates: UInt8 = 1) throws -> [UInt8] {
        guard (1 ... Self.maxCandidates).contains(maxCandidates) else { throw ProtocolError.malformedPayload }
        let keyBytes = Array(keys.utf8)
        guard keyBytes.count <= maxKeysBytes else { throw ProtocolError.payloadTooLarge(UInt32(keyBytes.count)) }
        var payload: [UInt8] = []
        payload.reserveCapacity(convertPrefix + keyBytes.count)
        payload.append(maxCandidates)
        payload.append(contentsOf: keyBytes)
        return encodeHeader(Header(type: .convert, requestID: id, length: UInt32(payload.count))) + payload
    }

    /// Encodes a 16-byte cooperative cancellation frame for `id` (Spec 046 FB3).
    public static func encodeCancel(id: UInt32) -> [UInt8] {
        encodeHeader(Header(type: .cancel, requestID: id, length: 0))
    }

    public static func decodeConvert(_ payload: [UInt8]) throws -> ConvertRequest {
        guard payload.count >= convertPrefix else { throw ProtocolError.malformedPayload }
        let maxCandidates = payload[0]
        guard (1 ... Self.maxCandidates).contains(maxCandidates) else { throw ProtocolError.malformedPayload }
        let keyBytes = Array(payload.dropFirst(convertPrefix))
        guard keyBytes.count <= maxKeysBytes else { throw ProtocolError.payloadTooLarge(UInt32(keyBytes.count)) }
        guard let keys = validUTF8(keyBytes) else { throw ProtocolError.invalidUTF8 }
        return ConvertRequest(keys: keys, maxCandidates: maxCandidates)
    }

    /// Trims candidates from the tail so the encoded response always fits within `maxResponsePayloadBytes`.
    public static func fitWithinPayloadLimit(_ candidates: [Key2TextCandidate]) -> [Key2TextCandidate] {
        var used = candidatesPrefix
        var kept: [Key2TextCandidate] = []
        kept.reserveCapacity(min(candidates.count, Int(maxCandidates)))
        for candidate in candidates.prefix(Int(maxCandidates)) {
            let textLen = candidate.text.utf8.count
            guard textLen <= Int(UInt16.max) else { continue }
            let entrySize = candidateEntryOverhead + textLen
            guard used + entrySize <= maxResponsePayloadBytes else { break }
            used += entrySize
            kept.append(candidate)
        }
        return kept
    }

    public static func encodeResponse(id: UInt32, _ response: Response) throws -> [UInt8] {
        var payload: [UInt8] = []
        let type: FrameType
        switch response {
        case let .candidates(list, ms):
            guard list.count <= Int(maxCandidates) else { throw ProtocolError.malformedPayload }
            type = .candidates
            append(ms.bitPattern, to: &payload)
            append(UInt16(list.count), to: &payload)
            for candidate in list {
                let bytes = Array(candidate.text.utf8)
                guard bytes.count <= Int(UInt16.max) else {
                    throw ProtocolError.payloadTooLarge(UInt32(payload.count + candidateEntryOverhead + bytes.count))
                }
                let nextSize = payload.count + candidateEntryOverhead + bytes.count
                guard nextSize <= maxResponsePayloadBytes else {
                    throw ProtocolError.payloadTooLarge(UInt32(nextSize))
                }
                append(UInt16(bytes.count), to: &payload)
                payload += bytes
                append(candidate.score.bitPattern, to: &payload)
            }
        case let .error(code):
            type = .error
            payload = [code.rawValue]
        }
        return encodeHeader(Header(type: type, requestID: id, length: UInt32(payload.count))) + payload
    }

    public static func decodeResponse(_ header: Header, _ payload: [UInt8]) throws -> Response {
        guard payload.count == Int(header.length) else { throw ProtocolError.malformedPayload }
        switch header.type {
        case .candidates:
            guard payload.count >= candidatesPrefix else { throw ProtocolError.malformedPayload }
            let ms = Double(bitPattern: readU64(payload, 0))
            let count = Int(readU16(payload, 8))
            guard count <= Int(maxCandidates) else { throw ProtocolError.malformedPayload }
            var offset = candidatesPrefix
            var list: [Key2TextCandidate] = []
            list.reserveCapacity(count)
            for _ in 0 ..< count {
                guard offset + 2 <= payload.count else { throw ProtocolError.malformedPayload }
                let textLen = Int(readU16(payload, offset))
                offset += 2
                guard offset + textLen + 4 <= payload.count else { throw ProtocolError.malformedPayload }
                guard let text = validUTF8(Array(payload[offset ..< (offset + textLen)])) else {
                    throw ProtocolError.invalidUTF8
                }
                offset += textLen
                let score = Float(bitPattern: readU32(payload, offset))
                offset += 4
                list.append(Key2TextCandidate(text: text, score: score))
            }
            guard offset == payload.count else { throw ProtocolError.malformedPayload }
            return .candidates(list, inferenceMs: ms)
        case .error:
            guard payload.count == 1 else { throw ProtocolError.malformedPayload }
            guard let code = Key2TextErrorCode(rawValue: payload[0]) else { throw ProtocolError.unknownErrorCode(payload[0]) }
            return .error(code)
        case .convert, .cancel:
            throw ProtocolError.unknownType(header.type.rawValue)
        }
    }

    /// `nil` unless `bytes` is valid UTF-8 (macOS 14 has no `String(validating:)`).
    static func validUTF8(_ bytes: [UInt8]) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return Array(text.utf8) == bytes ? text : nil
    }

    static func append<T: FixedWidthInteger>(_ value: T, to out: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }

    static func readU16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[bytes.startIndex + offset]) | (UInt16(bytes[bytes.startIndex + offset + 1]) << 8)
    }

    static func readU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0 ..< 4).reduce(0) { $0 | UInt32(bytes[bytes.startIndex + offset + $1]) << (8 * $1) }
    }

    static func readU64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0 ..< 8).reduce(0) { $0 | UInt64(bytes[bytes.startIndex + offset + $1]) << (8 * $1) }
    }
}

/// The only failure detail the helper reports.
public enum Key2TextErrorCode: UInt8, Sendable, CaseIterable {
    case missingModelFiles = 1
    case loadFailed = 2
    case tooManyKeys = 3
    case unsupportedKey = 4
    case inferenceFailed = 5
    case cancelled = 6

    public init(_ error: Key2TextError) {
        switch error {
        case .missingModelFiles: self = .missingModelFiles
        case .badModelFiles: self = .loadFailed
        case .tooManyKeys: self = .tooManyKeys
        case .unsupportedKey: self = .unsupportedKey
        case .inferenceFailed: self = .inferenceFailed
        case .cancelled: self = .cancelled
        }
    }
}
