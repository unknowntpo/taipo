// Spec 033: the IME side of the SenseVoice helper process. An `OfflineSenseVoiceBackend` whose
// lifetime is one TaipoVoiceHelper process: launch + `load` + `ready` on creation, one request at a
// time, SIGKILL + waitpid on unload or on any abnormal end.
//
// C8: this file depends only on the protocol target (no sherpa-onnx types).
import Darwin
import Foundation
import TaipoIME
import TaipoVoiceHelperProtocol

/// Spec 033 C20: one answered `transcribe`, as the IME saw it and as the helper reported it.
public struct VoiceHelperRequestTiming: Sendable {
    public var samples: Int
    /// From the first byte written to the last byte read, measured in the IME process.
    public var roundTripMs: Double
    /// The helper's own inference time (`text` frame), excluding the pipe transfer.
    public var helperMs: Double
}

/// Spec 033 OD4 timeout and the helper executable.
public struct VoiceHelperConfiguration: Sendable {
    public static let defaultTimeout: TimeInterval = 10
    /// Spec 050 Behavior 4: per-request timeout for warm typing candidate `log P` rerank (500 ms).
    public static let defaultRerankTimeout: TimeInterval = 0.5
    /// Behavior 13: the executable's name inside `Taipo.app/Contents/Helpers/`.
    public static let bundledHelperName = "TaipoVoiceHelper"
    /// Spec 034 Behavior 3: the Qwen helper's name in the same directory.
    public static let bundledQwenHelperName = "TaipoQwenHelper"

    /// Behavior 13: `<app>/Contents/Helpers/TaipoVoiceHelper`.
    public static func bundledExecutableURL(appBundle: URL) -> URL {
        appBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent(bundledHelperName)
    }

    /// Spec 034 Behavior 3: `<app>/Contents/Helpers/TaipoQwenHelper`.
    public static func bundledQwenExecutableURL(appBundle: URL) -> URL {
        appBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent(bundledQwenHelperName)
    }

    public var executableURL: URL
    /// Per request (Behavior 9).
    public var timeout: TimeInterval
    /// Added to the inherited environment (tests drive the fake helper with it).
    public var extraEnvironment: [String: String]
    /// Monotonic nanoseconds for every deadline; injectable so tests can move time (C12).
    public var now: @Sendable () -> UInt64
    /// C20 measurement only (`taipo-asr-preview --helper`); the IME leaves it nil. Numbers only.
    public var onRequestTiming: (@Sendable (VoiceHelperRequestTiming) -> Void)?

    public init(executableURL: URL,
                timeout: TimeInterval = VoiceHelperConfiguration.defaultTimeout,
                extraEnvironment: [String: String] = [:],
                now: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
                onRequestTiming: (@Sendable (VoiceHelperRequestTiming) -> Void)? = nil) {
        self.executableURL = executableURL
        self.timeout = timeout
        self.extraEnvironment = extraEnvironment
        self.now = now
        self.onRequestTiming = onRequestTiming
    }
}

/// Behavior 11 `helper_exit` reasons.
public enum VoiceHelperExitReason: String, Sendable {
    case idle, unload, crash, timeout
    case protocolError = "protocol"
    case launchFailed = "launch_failed"
}

/// The helper failed and is reaped. `SenseVoiceRecognizer` drops the backend, shows `failure`,
/// and lets only a final launch again: every failure, a launch failure or a load `error` included
/// (Behavior 5, 6; OD6, clarified 2026-11-24).
struct SenseVoiceHelperTermination: Error {
    let failure: SenseVoiceFailure
    let reason: VoiceHelperExitReason
}

/// What a helper is launched with: the Spec 033 SenseVoice `load` (protocol version 1) or the
/// Spec 034 Qwen `load` (version 2). Every other frame differs only in the version byte.
enum VoiceHelperLoad: Sendable {
    case senseVoice(VoiceHelperFrame.LoadRequest)
    case qwen(VoiceHelperFrame.QwenLoadRequest, engine: VoiceEngine = .qwen3ASR)

    var version: UInt8 {
        switch self {
        case .senseVoice: return VoiceHelperFrame.version
        case .qwen: return VoiceHelperFrame.qwenVersion
        }
    }

    var engine: VoiceEngine {
        switch self {
        case .senseVoice: return .senseVoice
        case let .qwen(_, engine): return engine
        }
    }

    var helperName: String {
        switch self {
        case .senseVoice: return VoiceHelperConfiguration.bundledHelperName
        case .qwen: return VoiceHelperConfiguration.bundledQwenHelperName
        }
    }

    func encode(id: UInt32) throws -> [UInt8] {
        switch self {
        case let .senseVoice(request): return try VoiceHelperFrame.encodeLoad(id: id, request)
        case let .qwen(request, _): return try VoiceHelperFrame.encodeQwenLoad(id: id, request)
        }
    }
}

/// A monotonic deadline; `now` is injectable so the boundary arithmetic is testable (C12).
struct VoiceHelperDeadline {
    let endNs: UInt64
    let now: () -> UInt64

    static func monotonicNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    init(seconds: TimeInterval, now: @escaping () -> UInt64 = VoiceHelperDeadline.monotonicNs) {
        self.now = now
        self.endNs = now() + UInt64(max(0, seconds) * 1e9)
    }

    init(endNs: UInt64, now: @escaping () -> UInt64) {
        self.now = now
        self.endNs = endNs
    }

    /// The earlier of this deadline and `otherEndNs` (Spec 034 Behavior 8: one budget per final).
    func capped(at otherEndNs: UInt64?) -> VoiceHelperDeadline {
        guard let otherEndNs, otherEndNs < endNs else { return self }
        return VoiceHelperDeadline(endNs: otherEndNs, now: now)
    }

    var isExpired: Bool { now() >= endNs }

    /// Whole milliseconds left, rounded up, so `poll` never wakes early; 0 once expired.
    var remainingMs: Int32 {
        let t = now()
        guard t < endNs else { return 0 }
        return Int32(clamping: (endNs - t + 999_999) / 1_000_000)
    }
}

enum VoiceHelperIOError: Error, Equatable {
    case timeout
    /// EOF on the response pipe or EPIPE on the request pipe: the helper is gone.
    case closed
    case violation(VoiceHelperProtocolError)
    case io(Int32)
}

/// One helper process. Not thread-safe; the owning backend serializes calls.
final class VoiceHelperProcess {
    let pid: pid_t
    /// The one protocol version this helper speaks; a response of another version is a protocol error.
    let version: UInt8
    private var requestFD: Int32
    private var responseFD: Int32
    private var waitStatus: Int32?

    init(_ spawned: VoiceHelperSpawnedProcess, version: UInt8 = VoiceHelperFrame.version) {
        pid = spawned.pid
        self.version = version
        requestFD = spawned.requestFD
        responseFD = spawned.responseFD
        let flags = fcntl(requestFD, F_GETFL)
        _ = fcntl(requestFD, F_SETFL, flags | O_NONBLOCK)
    }

    deinit { _ = terminate() }

    func write(_ bytes: UnsafeRawBufferPointer, deadline: VoiceHelperDeadline) throws {
        var sent = 0
        while sent < bytes.count {
            guard !deadline.isExpired else { throw VoiceHelperIOError.timeout }
            let n = Darwin.write(requestFD, bytes.baseAddress! + sent, bytes.count - sent)
            if n > 0 {
                sent += n
                continue
            }
            let code = errno
            if n < 0, code == EINTR { continue }
            if n < 0, code == EAGAIN {
                var p = pollfd(fd: requestFD, events: Int16(POLLOUT), revents: 0)
                _ = poll(&p, 1, deadline.remainingMs)
                continue
            }
            if code == EPIPE { throw VoiceHelperIOError.closed }
            throw VoiceHelperIOError.io(code)
        }
    }

    func readExactly(_ count: Int, deadline: VoiceHelperDeadline) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            guard !deadline.isExpired else { throw VoiceHelperIOError.timeout }
            var p = pollfd(fd: responseFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, deadline.remainingMs)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw VoiceHelperIOError.io(errno)
            }
            let n = buffer.withUnsafeMutableBytes { Darwin.read(responseFD, $0.baseAddress! + got, count - got) }
            if n > 0 {
                got += n
            } else if n == 0 {
                throw VoiceHelperIOError.closed
            } else if errno != EINTR, errno != EAGAIN {
                throw VoiceHelperIOError.io(errno)
            }
        }
        return buffer
    }

    /// Reads one response and checks it answers `id` (Behavior 8: one request in flight).
    func readResponse(id: UInt32, deadline: VoiceHelperDeadline) throws -> VoiceHelperFrame.Response {
        let headerBytes = try readExactly(VoiceHelperFrame.headerSize, deadline: deadline)
        let header: VoiceHelperFrame.Header
        do {
            header = try VoiceHelperFrame.decodeHeader(headerBytes, version: version)
        } catch let error as VoiceHelperProtocolError {
            throw VoiceHelperIOError.violation(error)
        } catch {
            throw VoiceHelperIOError.violation(.badMagic)
        }
        guard header.requestID == id else {
            throw VoiceHelperIOError.violation(.requestIDMismatch(expected: id, got: header.requestID))
        }
        let payload = try readExactly(Int(header.length), deadline: deadline)
        do {
            return try VoiceHelperFrame.decodeResponse(header, payload)
        } catch let error as VoiceHelperProtocolError {
            throw VoiceHelperIOError.violation(error)
        } catch {
            throw VoiceHelperIOError.violation(.malformedPayload(header.type))
        }
    }

    /// SIGKILL, close both pipes, and reap (Behavior 4: returns only after `waitpid`). Idempotent;
    /// returns the wait status.
    @discardableResult
    func terminate() -> Int32 {
        if let waitStatus { return waitStatus }
        kill(pid, SIGKILL)
        close(requestFD)
        close(responseFD)
        requestFD = -1
        responseFD = -1
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        waitStatus = status
        return status
    }

    static func describe(status: Int32) -> String {
        let signal = status & 0x7F
        return signal == 0 ? "exit:\((status >> 8) & 0xFF)" : "signal:\(signal)"
    }
}

/// Spec 033 Behavior 2: SenseVoice in TaipoVoiceHelper, behind the existing backend protocol.
/// Spec 034 Behavior 3: the same backend runs TaipoQwenHelper with protocol version 2.
final class VoiceHelperBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    /// Spec 050 Behavior 4: default per-request timeout for warm typing rerank (500 ms, 5× p95).
    static let defaultRerankTimeout: TimeInterval = VoiceHelperConfiguration.defaultRerankTimeout
    private let lock = NSLock()
    private var process: VoiceHelperProcess?
    private var nextID: UInt32 = 1
    /// Behavior 9 (2026-11-24): the cold start's deadline, which the first request inherits so
    /// launch + recognition together stay within one T.
    private var coldStartDeadline: VoiceHelperDeadline?
    private let configuration: VoiceHelperConfiguration
    private let load: VoiceHelperLoad
    private let onLog: (@Sendable (String) -> Void)?
    let pid: pid_t

    private init(process: VoiceHelperProcess, configuration: VoiceHelperConfiguration,
                 load: VoiceHelperLoad, onLog: (@Sendable (String) -> Void)?,
                 coldStartDeadline: VoiceHelperDeadline) {
        self.process = process
        self.coldStartDeadline = coldStartDeadline
        self.pid = process.pid
        self.configuration = configuration
        self.load = load
        self.onLog = onLog
        self.nextID = 2
    }

    deinit { unload(reason: .unload) }

    /// Behavior 3: spawn, send `load`, and return only after `ready`. The launch starts the request's
    /// one T budget (Behavior 9); the first `transcribe` gets what is left.
    static func launch(_ configuration: VoiceHelperConfiguration, load: VoiceHelperFrame.LoadRequest,
                       onLog: (@Sendable (String) -> Void)?) throws -> VoiceHelperBackend {
        try launch(configuration, load: .senseVoice(load), onLog: onLog)
    }

    static func launch(_ configuration: VoiceHelperConfiguration, load: VoiceHelperLoad,
                       onLog: (@Sendable (String) -> Void)?) throws -> VoiceHelperBackend {
        let engine = load.engine
        let deadline = VoiceHelperDeadline(seconds: configuration.timeout, now: configuration.now)
        let start = VoiceHelperDeadline.monotonicNs()
        let spawned: VoiceHelperSpawnedProcess
        do {
            spawned = try VoiceHelperSpawn.spawn(
                executablePath: configuration.executableURL.path,
                environment: VoiceHelperSpawn.environment(adding: configuration.extraEnvironment)
            )
        } catch {
            onLog?(VoicePrivacyLog.helperExitEvent(pid: nil, reason: VoiceHelperExitReason.launchFailed.rawValue,
                                                   status: "errno:\(error.code)", backend: engine))
            // C10: readable, and no path at all.
            throw SenseVoiceHelperTermination(failure: .loadFailed("無法啟動語音子程序 \(load.helperName)"),
                                              reason: .launchFailed)
        }
        let process = VoiceHelperProcess(spawned, version: load.version)
        func end(_ reason: VoiceHelperExitReason, _ failure: SenseVoiceFailure) -> SenseVoiceHelperTermination {
            let status = process.terminate()
            onLog?(VoicePrivacyLog.helperExitEvent(pid: process.pid, reason: reason.rawValue,
                                                   status: VoiceHelperProcess.describe(status: status), backend: engine))
            return SenseVoiceHelperTermination(failure: failure, reason: reason)
        }
        let response: VoiceHelperFrame.Response
        do {
            let frame = try load.encode(id: 1)
            try frame.withUnsafeBytes { (buffer) throws in
                try process.write(buffer, deadline: deadline)
            }
            response = try process.readResponse(id: 1, deadline: deadline)
        } catch let error as VoiceHelperIOError {
            throw termination(for: error, end: end, launching: true)
        } catch {
            throw end(.protocolError, .loadFailed("語音子程序協定錯誤"))
        }
        switch response {
        case .ready:
            let ms = Double(VoiceHelperDeadline.monotonicNs() - start) / 1e6
            onLog?(VoicePrivacyLog.helperLaunchEvent(pid: process.pid, launchMs: ms, backend: engine))
            return VoiceHelperBackend(process: process, configuration: configuration, load: load, onLog: onLog,
                                      coldStartDeadline: deadline)
        case let .error(code):
            // C11: the helper's error code becomes the Spec 030 failure; the helper is reaped.
            throw end(.launchFailed, failure(for: code, load: load))
        case .text, .candidateScores:
            throw end(.protocolError, .loadFailed("語音子程序協定錯誤"))
        }
    }

    func transcribe(samples: [Float]) throws -> String {
        try transcribe(samples: samples, deadlineNs: nil)
    }

    func transcribe(samples: [Float], deadlineNs: UInt64?) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let process else { throw SenseVoiceFailure.loadFailed("SenseVoice 尚未載入") }
        // OD4: the first request after a cold start inherits the cold-start budget. Every exit path,
        // including the over-cap rejection below, ends that request, so later requests get a full T.
        // Spec 034 Behavior 8: a chunk of a final also ends at the utterance's deadline.
        let deadline = (coldStartDeadline ?? VoiceHelperDeadline(seconds: configuration.timeout, now: configuration.now))
            .capped(at: deadlineNs)
        defer { coldStartDeadline = nil }
        // C6: over the cap fails before a byte is written; the helper stays.
        do {
            try VoiceHelperFrame.checkSampleCount(samples.count)
        } catch {
            throw SenseVoiceFailure.transcriptionFailed("音訊超過 \(VoiceHelperFrame.maxSamples) 個樣本")
        }
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        let response: VoiceHelperFrame.Response
        let sentAt = VoiceHelperDeadline.monotonicNs()
        do {
            let header = try VoiceHelperFrame.encodeTranscribeHeader(id: id, sampleCount: samples.count, version: load.version)
            try header.withUnsafeBytes { (buffer) throws in
                try process.write(buffer, deadline: deadline)
            }
            try samples.withUnsafeBytes { (buffer) throws in
                try process.write(buffer, deadline: deadline)
            }
            response = try process.readResponse(id: id, deadline: deadline)
        } catch let error as VoiceHelperIOError {
            throw Self.termination(for: error, end: endLocked, launching: false)
        } catch {
            throw endLocked(.protocolError, .transcriptionFailed("語音子程序協定錯誤"))
        }
        switch response {
        case let .text(text, helperMs):
            if let report = configuration.onRequestTiming {
                let roundTripMs = Double(VoiceHelperDeadline.monotonicNs() - sentAt) / 1e6
                report(VoiceHelperRequestTiming(samples: samples.count, roundTripMs: roundTripMs, helperMs: helperMs))
            }
            return text
        case let .error(code):
            // Not an exit: the helper answered, so it stays loaded.
            throw Self.failure(for: code, load: load)
        case .ready, .candidateScores:
            throw endLocked(.protocolError, .transcriptionFailed("語音子程序協定錯誤"))
        }
    }

    /// Spec 050 (RR2, RR4, RR15): warm-only `scoreCandidates` (0x04) RPC on protocol version 2.
    /// Timeout, EOF, or protocol violation terminates & reaps the helper cleanly (`waitpid`);
    /// `.error(.scoringFailed)` keeps the helper alive and throws a non-termination failure.
    func scoreCandidates(_ candidates: [String], timeout: TimeInterval = VoiceHelperBackend.defaultRerankTimeout) throws -> (scores: [Float], helperMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let process else { throw SenseVoiceFailure.loadFailed("語音子程序尚未載入") }
        guard load.version == VoiceHelperFrame.qwenVersion else {
            throw SenseVoiceFailure.transcriptionFailed("語音子程序不支援候選評分")
        }
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        // Validate & encode before writing so invalid local arguments never kill a healthy helper.
        let frame: [UInt8]
        do {
            frame = try VoiceHelperFrame.encodeScoreCandidates(id: id, candidates: candidates)
        } catch {
            throw SenseVoiceFailure.transcriptionFailed("候選評分參數無效")
        }
        let deadline = VoiceHelperDeadline(seconds: timeout, now: configuration.now)
        let response: VoiceHelperFrame.Response
        do {
            try frame.withUnsafeBytes { (buffer) throws in
                try process.write(buffer, deadline: deadline)
            }
            response = try process.readResponse(id: id, deadline: deadline)
        } catch let error as VoiceHelperIOError {
            throw Self.termination(for: error, end: endLocked, launching: false)
        } catch {
            throw endLocked(.protocolError, .transcriptionFailed("語音子程序協定錯誤"))
        }
        switch response {
        case let .candidateScores(scores, helperMs):
            guard scores.count == candidates.count, scores.allSatisfy(\.isFinite) else {
                throw endLocked(.protocolError, .transcriptionFailed("語音子程序協定錯誤"))
            }
            return (scores, helperMs)
        case let .error(code):
            // Helper answered cleanly; keep it alive (RR15).
            throw Self.failure(for: code, load: load)
        case .ready, .text:
            throw endLocked(.protocolError, .transcriptionFailed("語音子程序協定錯誤"))
        }
    }

    func unload() { unload(reason: .unload) }

    func endColdStartRequest() {
        lock.lock()
        defer { lock.unlock() }
        coldStartDeadline = nil
    }

    func unload(reason: SenseVoiceUnloadReason) {
        lock.lock()
        defer { lock.unlock() }
        guard process != nil else { return }
        _ = endLocked(reason == .idle ? .idle : .unload, .loadFailed("SenseVoice 尚未載入"))
    }

    private func endLocked(_ reason: VoiceHelperExitReason, _ failure: SenseVoiceFailure) -> SenseVoiceHelperTermination {
        if let process {
            let status = process.terminate()
            onLog?(VoicePrivacyLog.helperExitEvent(pid: process.pid, reason: reason.rawValue,
                                                   status: VoiceHelperProcess.describe(status: status), backend: load.engine))
            self.process = nil
        }
        return SenseVoiceHelperTermination(failure: failure, reason: reason)
    }

    private static func termination(
        for error: VoiceHelperIOError,
        end: (VoiceHelperExitReason, SenseVoiceFailure) -> SenseVoiceHelperTermination,
        launching: Bool
    ) -> SenseVoiceHelperTermination {
        func wrap(_ detail: String) -> SenseVoiceFailure {
            launching ? .loadFailed(detail) : .transcriptionFailed(detail)
        }
        switch error {
        case .timeout:
            return end(.timeout, wrap("語音子程序逾時"))
        case .closed, .io:
            return end(.crash, wrap("語音子程序異常結束"))
        case .violation:
            return end(.protocolError, wrap("語音子程序協定錯誤"))
        }
    }

    private static func failure(for code: VoiceHelperErrorCode, load: VoiceHelperLoad) -> SenseVoiceFailure {
        switch (code, load) {
        case let (.missingRuntime, .senseVoice(request)): return .missingRuntime(request.libraryPath)
        case (.missingRuntime, .qwen): return .loadFailed("語音子程序找不到執行環境")
        case let (.missingModelFiles, .senseVoice(request)): return .missingModelFiles([request.modelPath, request.tokensPath])
        case let (.missingModelFiles, .qwen(request, _)): return .missingModelFiles([request.modelDirectory])
        case (.loadFailed, _): return .loadFailed("語音子程序無法載入模型")
        case (.transcriptionFailed, _): return .transcriptionFailed("語音子程序辨識失敗")
        case (.gpuUnavailable, _): return .loadFailed("語音子程序回報 GPU 不可用")
        case (.scoringFailed, _): return .transcriptionFailed("語音子程序候選評分失敗")
        }
    }
}

public extension SenseVoiceRecognizer {
    /// Spec 033: a `BackendFactory` whose backend is a TaipoVoiceHelper process. Same pre-checks
    /// and `SenseVoiceBackendConfig.evaluated` as `defaultMakeBackend`; nothing is `dlopen`ed here.
    static func helperBackendFactory(_ configuration: VoiceHelperConfiguration,
                                     onLog: (@Sendable (String) -> Void)? = nil) -> BackendFactory {
        { libraryURL, modelURL, tokensURL in
            try makeCheckedBackend(libraryURL, modelURL, tokensURL) { library, model, tokens, threads, language, itn in
                try VoiceHelperBackend.launch(
                    configuration,
                    load: VoiceHelperFrame.LoadRequest(libraryPath: library, modelPath: model, tokensPath: tokens,
                                                       language: language, numThreads: threads, useITN: itn),
                    onLog: onLog
                )
            }
        }
    }
}
