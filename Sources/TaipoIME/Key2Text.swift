import Darwin
import Foundation
import TaipoKey2Text
import TaipoVoiceHelperProtocol

/// Spec 043 Behavior 12: the experimental switch, in the shared preferences domain.
public enum Key2TextSettings {
    public static let enabledKey = "typingExperimentalKey2Text"
    public static let changed = Notification.Name("com.unknowntpo.inputmethod.Taipo.key2textSettingsChanged")

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? false
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: enabledKey)
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
        #endif
    }

    /// Spec 043 Behavior 13: `<app>/Contents/Helpers/TaipoKey2TextHelper`.
    public static let bundledHelperName = "TaipoKey2TextHelper"

    public static func bundledExecutableURL(appBundle: URL) -> URL {
        appBundle.appendingPathComponent("Contents/Helpers", isDirectory: true).appendingPathComponent(bundledHelperName)
    }

    /// One-line summary for Settings: reflects actual IME behavior. When Key2Text is enabled but
    /// model files are missing, whole-sentence key handling is still active while candidates fall
    /// back to the rule engine.
    public static func activeTypingSummary(enabled: Bool, missing: [String]) -> String {
        guard enabled else { return "規則引擎（詞庫解碼）" }
        return missing.isEmpty
            ? "Key2Text 整句模式（本機 CoreML）"
            : "Key2Text 整句模式（缺少模型檔，候選退回規則引擎）"
    }
}

/// Outcome of `Key2TextPolicy.finishBeforeCommit` (Spec 043 Behavior 10, FK3 exception).
public enum Key2TextCommitWaitOutcome: Equatable, Sendable {
    case skipped
    case inserted(Key2TextResult)
    case failed(Key2TextClientError)
}

/// Spec 043 Behavior 9–10 (whole-sentence mode).
public enum Key2TextPolicy {
    /// Spec 043 FK3 exception: Enter and punctuation may wait at most 200 ms when the current
    /// buffer has no model result yet; regular typing keys never wait.
    public static let commitWaitTimeout: TimeInterval = 0.2

    /// True when a pause (or commit-wait on Enter/punctuation) should send the buffer to the
    /// helper: composing, not selecting, no locked segment, and no segment cursor. Whole-sentence
    /// mode removes the piece-wise English bypass so mixed and English buffers go end-to-end.
    public static func shouldConvert(_ session: CompositionSession) -> Bool {
        !session.buffer.isEmpty && !session.isSelecting && session.segmentCursor == nil
            && session.lockedSegments.isEmpty
    }

    /// Spec 043 Behavior 10 (FK3 exception): only Enter and punctuation may synchronously wait up
    /// to `commitWaitTimeout` (200 ms) when Key2Text is active and the current buffer has no model
    /// result yet. Regular typing keys, English mode, empty buffers, or already-converted buffers
    /// return `.skipped` with zero wait.
    public static func finishBeforeCommit(
        for key: Key,
        session: CompositionSession,
        cancelPause: () -> Void,
        convertSync: (String, TimeInterval) -> Result<Key2TextResult, Key2TextClientError>
    ) -> Key2TextCommitWaitOutcome {
        switch key {
        case .enter, .punctuation: break
        default: return .skipped
        }
        guard !session.isEnglishMode,
              !session.hasGeneratedForCurrentBuffer,
              shouldConvert(session) else { return .skipped }
        cancelPause()
        let buffer = session.buffer
        switch convertSync(buffer, commitWaitTimeout) {
        case let .success(answer):
            _ = session.insertGenerated(answer.text, ifBuffer: buffer)
            return .inserted(answer)
        case let .failure(error):
            return .failed(error)
        }
    }
}

public struct Key2TextResult: Equatable, Sendable {
    public let text: String
    /// The helper's own inference time.
    public let helperMs: Double
    /// Request write to response read, in the IME.
    public let roundTripMs: Double

    public init(text: String, helperMs: Double, roundTripMs: Double) {
        self.text = text
        self.helperMs = helperMs
        self.roundTripMs = roundTripMs
    }
}

public enum Key2TextClientError: Error, Equatable, Sendable {
    /// The helper answered with an error code and keeps running (Behavior 8).
    case model(Key2TextErrorCode)
    /// Timeout, crash or protocol error; the helper was ended.
    case helperFailed(String)
    /// Within 120 s of a failure; no restart (Behavior 8).
    case restartGate
    case spawnFailed(Int32)
    /// A newer request replaced this one before it was sent.
    case superseded
    /// The caller's display deadline (e.g. 200 ms on Enter/punctuation) expired; the helper keeps running.
    case displayTimeout
    /// The switch was turned off.
    case closed
}

/// Spec 043 Behavior 8: the IME side of `TaipoKey2TextHelper`. Requests run on a private queue;
/// one is in flight and only the newest waiting one is kept. Completions run on that queue.
public final class Key2TextHelperClient: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var executableURL: URL
        public var modelDirectory: URL
        /// The first request after a start includes the model load.
        public var firstTimeout: TimeInterval = 15
        public var timeout: TimeInterval = 2
        public var restartGate: TimeInterval = 120

        public init(executableURL: URL, modelDirectory: URL) {
            self.executableURL = executableURL
            self.modelDirectory = modelDirectory
        }
    }

    public typealias Completion = @Sendable (Result<Key2TextResult, Key2TextClientError>) -> Void

    let configuration: Configuration
    private let now: @Sendable () -> UInt64
    private let worker = DispatchQueue(label: "com.unknowntpo.inputmethod.Taipo.key2text")
    private let lock = NSLock()
    // Guarded by `lock`.
    private var busy = false
    private var inFlightKeys: String?
    private var inFlightExtras: [Completion] = []
    private var pending: (keys: String, completion: Completion)?
    private var closed = false
    private var runningPID: pid_t?
    // Used only on `worker`.
    private var process: HelperPipe?
    private var answeredSinceStart = 0
    private var nextID: UInt32 = 0
    private var failedAtNs: UInt64?

    public init(configuration: Configuration,
                now: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) {
        self.configuration = configuration
        self.now = now
    }

    deinit { process?.terminate() }

    /// The helper's pid while one runs (tests).
    public var helperPID: pid_t? { lock.withLock { runningPID } }

    public func convert(_ keys: String, completion: @escaping Completion) {
        enum Decision { case run, queued, closed }
        let decision: Decision = lock.withLock {
            if closed { return .closed }
            if busy {
                if pending == nil, inFlightKeys == keys {
                    inFlightExtras.append(completion)
                    return .queued
                }
                let replaced = pending
                pending = (keys, completion)
                if let replaced { worker.async { replaced.completion(.failure(.superseded)) } }
                return .queued
            }
            busy = true
            inFlightKeys = keys
            return .run
        }
        switch decision {
        case .run: worker.async { self.run(keys, completion) }
        case .queued: break
        case .closed: completion(.failure(.closed))
        }
    }

    /// Spec 043 Behavior 10 (FK3 exception): wait up to `timeout` (default 200 ms) for a model result on
    /// Enter or punctuation. If the display deadline expires while the helper is still computing,
    /// returns `.failure(.displayTimeout)` without killing the helper or closing the restart gate.
    public func convertSync(_ keys: String, timeout: TimeInterval = Key2TextPolicy.commitWaitTimeout) -> Result<Key2TextResult, Key2TextClientError> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = SyncResultBox()
        convert(keys) { result in
            box.set(result)
            semaphore.signal()
        }
        let waitNs = max(0, Int64((timeout * 1e9).rounded()))
        if semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: waitNs))) == .timedOut {
            return .failure(.displayTimeout)
        }
        return box.get() ?? .failure(.displayTimeout)
    }

    /// Behavior 8: the switch was turned off. The helper ends; nothing completes successfully after this.
    public func shutdown() {
        let (waiting, extras): (Completion?, [Completion]) = lock.withLock {
            closed = true
            // Under the lock: `perform` clears `runningPID` under the same lock before it reaps, so
            // this never signals a pid that was already reaped and reused.
            if let pid = runningPID { kill(pid, SIGKILL) }
            let waiting = pending?.completion
            let extras = inFlightExtras
            pending = nil
            inFlightExtras = []
            inFlightKeys = nil
            return (waiting, extras)
        }
        worker.async {
            waiting?(.failure(.closed))
            for extra in extras { extra(.failure(.closed)) }
            self.lock.withLock { self.runningPID = nil }
            self.process?.terminate()
            self.process = nil
        }
    }

    private func run(_ keys: String, _ completion: @escaping Completion) {
        var result = perform(keys)
        let (extras, next): ([Completion], (keys: String, completion: Completion)?) = lock.withLock {
            if closed { result = .failure(.closed) }
            let extras = inFlightExtras
            inFlightExtras = []
            let next = closed ? nil : pending
            pending = nil
            busy = next != nil
            inFlightKeys = next?.keys
            return (extras, next)
        }
        completion(result)
        for extra in extras { extra(result) }
        if let next { run(next.keys, next.completion) }
    }

    private func perform(_ keys: String) -> Result<Key2TextResult, Key2TextClientError> {
        // Over the frame limit: answer here. Sending would throw inside the I/O block, which would
        // end a healthy helper and close the restart gate for 120 s.
        guard keys.utf8.count <= Key2TextFrame.maxKeysBytes else { return .failure(.model(.tooManyKeys)) }
        if process == nil {
            if let failedAtNs, now() - failedAtNs < UInt64(configuration.restartGate * 1e9) {
                return .failure(.restartGate)
            }
            do {
                let spawned = try VoiceHelperSpawn.spawn(
                    executablePath: configuration.executableURL.path,
                    arguments: [configuration.modelDirectory.path],
                    environment: VoiceHelperSpawn.environment(adding: [:])
                )
                process = HelperPipe(spawned)
                answeredSinceStart = 0
                let closedNow: Bool = lock.withLock {
                    runningPID = spawned.pid
                    return closed
                }
                if closedNow { kill(spawned.pid, SIGKILL) }
            } catch {
                failedAtNs = now()
                return .failure(.spawnFailed(error.code))
            }
        }
        guard let process else { return .failure(.closed) }
        nextID &+= 1
        let id = nextID
        let seconds = answeredSinceStart == 0 ? configuration.firstTimeout : configuration.timeout
        let endNs = now() + UInt64(seconds * 1e9)
        let started = now()
        do {
            let request = try Key2TextFrame.encodeConvert(id: id, keys: keys)
            try process.write(request, endNs: endNs, now: now)
            let header = try Key2TextFrame.decodeHeader(try process.read(Key2TextFrame.headerSize, endNs: endNs, now: now))
            guard header.requestID == id, !header.type.isRequest else { throw HelperPipe.Failure.violation }
            let payload = try process.read(Int(header.length), endNs: endNs, now: now)
            let response = try Key2TextFrame.decodeResponse(header, payload)
            answeredSinceStart += 1
            switch response {
            case let .text(text, helperMs):
                return .success(Key2TextResult(text: text, helperMs: helperMs,
                                               roundTripMs: Double(now() - started) / 1e6))
            case let .error(code):
                return .failure(.model(code))
            }
        } catch {
            lock.withLock { runningPID = nil }
            process.terminate()
            self.process = nil
            failedAtNs = now()
            return .failure(.helperFailed(String(describing: error)))
        }
    }
}

/// One helper process: non-blocking writes and `poll` reads against a monotonic deadline.
final class HelperPipe {
    enum Failure: Error { case timeout, closed, violation, io(Int32) }

    let pid: pid_t
    private var requestFD: Int32
    private var responseFD: Int32
    private var reaped = false

    init(_ spawned: VoiceHelperSpawnedProcess) {
        pid = spawned.pid
        requestFD = spawned.requestFD
        responseFD = spawned.responseFD
        _ = fcntl(requestFD, F_SETFL, fcntl(requestFD, F_GETFL) | O_NONBLOCK)
    }

    deinit { terminate() }

    private static func remainingMs(_ endNs: UInt64, _ now: () -> UInt64) -> Int32 {
        let t = now()
        return t >= endNs ? 0 : Int32(clamping: (endNs - t + 999_999) / 1_000_000)
    }

    func write(_ bytes: [UInt8], endNs: UInt64, now: () -> UInt64) throws {
        var sent = 0
        while sent < bytes.count {
            guard now() < endNs else { throw Failure.timeout }
            let n = bytes.withUnsafeBytes { Darwin.write(requestFD, $0.baseAddress! + sent, bytes.count - sent) }
            if n > 0 { sent += n; continue }
            let code = errno
            if n < 0, code == EINTR { continue }
            if n < 0, code == EAGAIN {
                var p = pollfd(fd: requestFD, events: Int16(POLLOUT), revents: 0)
                _ = poll(&p, 1, Self.remainingMs(endNs, now))
                continue
            }
            throw code == EPIPE ? Failure.closed : Failure.io(code)
        }
    }

    func read(_ count: Int, endNs: UInt64, now: () -> UInt64) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            guard now() < endNs else { throw Failure.timeout }
            var p = pollfd(fd: responseFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, Self.remainingMs(endNs, now))
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.io(errno)
            }
            let n = buffer.withUnsafeMutableBytes { Darwin.read(responseFD, $0.baseAddress! + got, count - got) }
            if n > 0 {
                got += n
            } else if n == 0 {
                throw Failure.closed
            } else if errno != EINTR, errno != EAGAIN {
                throw Failure.io(errno)
            }
        }
        return buffer
    }

    /// SIGKILL, close both pipes, reap. Idempotent.
    func terminate() {
        guard !reaped else { return }
        reaped = true
        kill(pid, SIGKILL)
        close(requestFD)
        close(responseFD)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
    }
}

private final class SyncResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Key2TextResult, Key2TextClientError>?
    func set(_ value: Result<Key2TextResult, Key2TextClientError>) { lock.withLock { result = value } }
    func get() -> Result<Key2TextResult, Key2TextClientError>? { lock.withLock { result } }
}
