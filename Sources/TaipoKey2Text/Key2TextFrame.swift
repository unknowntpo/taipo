import Foundation

/// Spec 043 Behavior 7: the frame protocol between the IME and `TaipoKey2TextHelper`.
/// Separate from `VoiceHelperFrame` (Spec 033/034) so neither protocol's version changes.
///
/// Frame = 16-byte header + payload. Every number is little-endian.
///   u32 magic "TK2T" | u8 version | u8 type | u16 reserved (0) | u32 request id | u32 payload length
/// Request: convert (0x01, UTF-8 keys). Responses: text (0x81, f64 inference ms + UTF-8 text),
/// error (0x82, one `Key2TextErrorCode` byte; never free text, so nothing typed can leak in a log).
public enum Key2TextFrame {
    public static let magic: UInt32 = 0x5432_4B54  // bytes "TK2T"
    public static let version: UInt8 = 1
    public static let headerSize = 16
    public static let maxKeysBytes = 1_024
    public static let maxTextBytes = 4_096
    static let textPrefix = 8

    public enum FrameType: UInt8, Sendable, CaseIterable {
        case convert = 0x01
        case text = 0x81
        case error = 0x82

        public var isRequest: Bool { rawValue < 0x80 }

        var maxPayload: UInt32 {
            switch self {
            case .convert: return UInt32(maxKeysBytes)
            case .text: return UInt32(textPrefix + maxTextBytes)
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

    public enum Response: Equatable, Sendable {
        case text(String, inferenceMs: Double)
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

    /// Throws before anything is written when `keys` is over the limit.
    public static func encodeConvert(id: UInt32, keys: String) throws -> [UInt8] {
        let payload = Array(keys.utf8)
        guard payload.count <= maxKeysBytes else { throw ProtocolError.payloadTooLarge(UInt32(payload.count)) }
        return encodeHeader(Header(type: .convert, requestID: id, length: UInt32(payload.count))) + payload
    }

    public static func decodeConvert(_ payload: [UInt8]) throws -> String {
        guard let keys = validUTF8(payload) else { throw ProtocolError.invalidUTF8 }
        return keys
    }

    public static func encodeResponse(id: UInt32, _ response: Response) throws -> [UInt8] {
        var payload: [UInt8] = []
        let type: FrameType
        switch response {
        case let .text(text, ms):
            let bytes = Array(text.utf8)
            guard bytes.count <= maxTextBytes else { throw ProtocolError.payloadTooLarge(UInt32(bytes.count)) }
            type = .text
            append(ms.bitPattern, to: &payload)
            payload += bytes
        case let .error(code):
            type = .error
            payload = [code.rawValue]
        }
        return encodeHeader(Header(type: type, requestID: id, length: UInt32(payload.count))) + payload
    }

    public static func decodeResponse(_ header: Header, _ payload: [UInt8]) throws -> Response {
        guard payload.count == Int(header.length) else { throw ProtocolError.malformedPayload }
        switch header.type {
        case .text:
            guard payload.count >= textPrefix else { throw ProtocolError.malformedPayload }
            let ms = Double(bitPattern: readU64(payload, 0))
            guard let text = validUTF8(Array(payload[textPrefix...])) else { throw ProtocolError.invalidUTF8 }
            return .text(text, inferenceMs: ms)
        case .error:
            guard payload.count == 1 else { throw ProtocolError.malformedPayload }
            guard let code = Key2TextErrorCode(rawValue: payload[0]) else { throw ProtocolError.unknownErrorCode(payload[0]) }
            return .error(code)
        case .convert:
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

    public init(_ error: Key2TextError) {
        switch error {
        case .missingModelFiles: self = .missingModelFiles
        case .badModelFiles: self = .loadFailed
        case .tooManyKeys: self = .tooManyKeys
        case .unsupportedKey: self = .unsupportedKey
        case .inferenceFailed: self = .inferenceFailed
        }
    }
}
