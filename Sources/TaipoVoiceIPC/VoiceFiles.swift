import Foundation

// Spec 037: the files the iOS keyboard extension and the main app share in the App Group.
// No UIKit here, so `swift test` runs all of it on macOS with fakes (Behavior 1, 10).

public enum VoiceAction: String, Codable, Sendable { case start, stop, cancel }

/// `command.json`: written by the keyboard. Never holds recognized text (Behavior 9).
public struct VoiceCommand: Codable, Equatable, Sendable {
    public typealias Action = VoiceAction
    public var action: VoiceAction
    public var session: String
    public var createdAt: Double
    public init(action: VoiceAction, session: String, createdAt: Double) {
        self.action = action
        self.session = session
        self.createdAt = createdAt
    }
}

/// The status codes of `state.json` (Behavior 8). Error codes are the last seven.
public enum VoiceStateCode: String, Codable, Sendable, CaseIterable {
    case idle, recording, recognizing, ready
    case micDenied = "mic_denied"
    case cannotStartInBackground = "cannot_start_in_background"
    case modelUnavailable = "model_unavailable"
    case interrupted, empty
    case tooShort = "too_short"
    case containerUnavailable = "container_unavailable"

    /// A state the main app refreshes every second; stale after `VoiceTiming.heartbeatTimeout`.
    public var isBusy: Bool { self == .recording || self == .recognizing }
}

/// `state.json`: written by the main app. Never holds recognized text (Behavior 9).
public struct VoiceState: Codable, Equatable, Sendable {
    public var code: VoiceStateCode
    public var session: String?
    public var heartbeat: Double
    public init(code: VoiceStateCode, session: String?, heartbeat: Double) {
        self.code = code
        self.session = session
        self.heartbeat = heartbeat
    }
}

/// `result.json`: the one-shot mailbox (Behavior 5, 6). Deleted once inserted (IV13).
public struct VoiceResult: Codable, Equatable, Sendable {
    public var session: String
    public var text: String
    public var createdAt: Double
    public init(session: String, text: String, createdAt: Double) {
        self.session = session
        self.text = text
        self.createdAt = createdAt
    }
}

/// `preview.json`: transient live preview while recording. Deleted immediately on stop, cancel,
/// interruption, S2 end, and idle (Behavior 9 privacy red line).
public struct VoicePreview: Codable, Equatable, Sendable {
    public let session: String
    public let text: String
    public let level: Double
    public let updatedAt: Double
    public init(session: String, text: String, level: Double, updatedAt: Double) {
        self.session = session
        self.text = text
        self.level = level
        self.updatedAt = updatedAt
    }
}

/// `s2.json`: an S2 recording session is alive while its heartbeat is fresh (Behavior 7).
public struct VoiceS2Session: Codable, Equatable, Sendable {
    public var session: String
    public var startedAt: Double
    public var heartbeat: Double
    public init(session: String, startedAt: Double, heartbeat: Double) {
        self.session = session
        self.startedAt = startedAt
        self.heartbeat = heartbeat
    }
}

/// Every time limit of Spec 037 in one place.
public enum VoiceTiming {
    /// OD9: a result is inserted automatically only up to this age.
    public static let autoInsertWindow: Double = 120
    /// OD15: an un-inserted result older than this is deleted without a button.
    public static let resultLifetime: Double = 600
    /// Behavior 8: `recording` / `recognizing` with an older heartbeat means the app is gone.
    public static let heartbeatTimeout: Double = 5
    /// How long what went wrong is shown before 「插入語音結果」 takes its place (IV81; the notice of Spec 061 BN1).
    public static let problemNotice: Double = 4
    /// OD12: an interrupted recording shorter than this is `too_short`.
    public static let minimumInterruptedSeconds: Double = 0.5
    /// OD3: an S2 session lasts at most this long ...
    public static let s2MaximumSeconds: Double = 600
    /// Owner decision H: one S1 recording lasts at most this long.
    public static let s1MaximumSeconds: Double = 600
    /// ... and ends after this long with no recording.
    public static let s2IdleSeconds: Double = 120
    public static let sampleRate: Double = 16_000
}

/// The App Group container, reduced to named files so tests can count every access (IV2).
public protocol VoiceContainer: AnyObject {
    func read(_ name: String) -> Data?
    func write(_ name: String, _ data: Data) throws
    func remove(_ name: String)
    /// Deletes `name`. True: this call deleted it. False: it is certain that the file was not there. Everything else throws.
    @discardableResult func delete(_ name: String) throws -> Bool
    /// Every file name present; IV13 checks that none holds recognized text.
    func names() -> [String]
}

extension VoiceContainer {
    /// For containers in memory, whose reads cannot fail.
    @discardableResult public func delete(_ name: String) throws -> Bool {
        guard names().contains(name) || read(name) != nil else { return false }
        remove(name)
        guard !names().contains(name), read(name) == nil else { throw CocoaError(.fileWriteUnknown) }
        return true
    }
}

/// A real directory: the App Group's `containerURL` on iOS, a temporary directory in tests.
public final class DirectoryContainer: VoiceContainer {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func read(_ name: String) -> Data? { try? Data(contentsOf: url.appendingPathComponent(name)) }
    public func write(_ name: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: url.appendingPathComponent(name), options: .atomic)
    }
    public func remove(_ name: String) { try? FileManager.default.removeItem(at: url.appendingPathComponent(name)) }
    @discardableResult public func delete(_ name: String) throws -> Bool {
        if unlink(url.appendingPathComponent(name).path) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    public func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] }
}

/// Typed access to the shared IPC files.
public final class VoiceStore {
    public enum File {
        public static let command = "command.json"
        public static let state = "state.json"
        public static let result = "result.json"
        public static let s2 = "s2.json"
        public static let preview = "preview.json"
    }

    public let container: VoiceContainer
    public init(container: VoiceContainer) { self.container = container }

    public var command: VoiceCommand? { decode(File.command) }
    public var state: VoiceState? { decode(File.state) }
    public var result: VoiceResult? { decode(File.result) }
    public var s2: VoiceS2Session? { decode(File.s2) }
    public var preview: VoicePreview? { decode(File.preview) }

    public func write(_ value: VoiceCommand) throws { try encode(value, File.command) }
    public func write(_ value: VoiceState) throws { try encode(value, File.state) }
    public func write(_ value: VoiceResult) throws { try encode(value, File.result) }
    public func write(_ value: VoiceS2Session) throws { try encode(value, File.s2) }
    public func write(_ value: VoicePreview) throws { try encode(value, File.preview) }
    public func removeResult() { container.remove(File.result) }
    /// Like `VoiceContainer.delete`. Only who gets true may insert the result.
    @discardableResult public func deleteResult() throws -> Bool { try container.delete(File.result) }
    public func removeS2() { container.remove(File.s2) }
    public func removePreview() { container.remove(File.preview) }

    private func decode<T: Decodable>(_ name: String) -> T? {
        container.read(name).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func encode<T: Encodable>(_ value: T, _ name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try container.write(name, try encoder.encode(value))
    }
}

/// Darwin notification names (Behavior 7). They carry no data.
public enum VoiceSignal: String, Sendable {
    case commandReady = "com.unknowntpo.taipo.ios.voice.command"
    case resultReady = "com.unknowntpo.taipo.ios.voice.result"
    case previewUpdated = "com.unknowntpo.taipo.voice.previewUpdated"
}

public protocol VoiceNotifier: AnyObject {
    func post(_ signal: VoiceSignal)
}

/// URL scheme of the main app (Behavior 4).
public enum VoiceURL {
    public static func start(session: String) -> URL { URL(string: "taipo://voice/start?session=\(session)")! }

    /// The session ID in a `taipo://voice/start?session=…` URL, or nil for any other URL.
    public static func startSession(in url: URL) -> String? {
        guard url.scheme == "taipo", url.host == "voice", url.path == "/start" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "session" }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }
}
