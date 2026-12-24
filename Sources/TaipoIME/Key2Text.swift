import Darwin
import Foundation
import TaipoCore
import TaipoKey2Text
import TaipoVoiceHelperProtocol

/// Spec 043 Behavior 12: the experimental switch, in the shared preferences domain.
public enum Key2TextSettings {
    public static let enabledKey = "typingExperimentalKey2Text"
    public static let changed = Notification.Name("com.unknowntpo.inputmethod.Taipo.key2textSettingsChanged")

    /// Spec 050 Behavior 2: on by default since v0.1.0-beta, which ships the model inside the app.
    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? true
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: enabledKey)
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
        #endif
    }

    #if os(macOS)
    public static let modelSelectionKey = "key2textModelSelection"

    public static func modelSelection(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Key2TextModelSelection {
        Key2TextModelSelection(storedValue: defaults?.string(forKey: modelSelectionKey))
    }

    public static func selectModel(_ selection: Key2TextModelSelection,
                                   in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(selection.storedValue, forKey: modelSelectionKey)
        defaults?.synchronize()
        refreshModel()
    }

    public static func refreshModel() {
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
    }
    #endif

    /// v0.1.1-beta: the default Settings view no longer has a Key2Text switch, so outside Developer
    /// Mode an earlier "off" would be stuck with no way back. Turns Key2Text back on in that case.
    /// Returns true when it changed the stored value.
    @discardableResult
    public static func restoreDefaultOutsideDeveloperMode(developerMode: Bool,
                                                          in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        guard !developerMode, !isEnabled(in: defaults) else { return false }
        setEnabled(true, in: defaults)
        return true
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

#if os(macOS)
public enum Key2TextModelSelection: Hashable, Sendable {
    case auto
    case bundled
    case folder(String)

    public init(storedValue: String?) {
        if storedValue == "bundled" {
            self = .bundled
        } else if let storedValue, storedValue.hasPrefix("folder:") {
            self = .folder(String(storedValue.dropFirst("folder:".count)))
        } else {
            self = .auto
        }
    }

    public var storedValue: String {
        switch self {
        case .auto: "auto"
        case .bundled: "bundled"
        case let .folder(name): "folder:\(name)"
        }
    }

    /// The first bundle is the IME that will run the helper. Settings may also supply the
    /// embedded copy for the existing automatic preview.
    public func resolve(home: URL? = nil, appBundles: [URL]) -> (directory: URL, fellBack: Bool) {
        switch self {
        case .auto:
            break
        case .bundled:
            if let appBundle = appBundles.first {
                return (Key2TextModelFiles.bundledDirectory(appBundle: appBundle), false)
            }
        case let .folder(name):
            if Self.isFolderName(name) {
                let directory = Self.modelsDirectory(home: home).appendingPathComponent(name, isDirectory: true)
                if Self.isCompleteDirectory(directory) { return (directory, false) }
            }
        }
        return (Key2TextModelFiles.resolveDirectory(home: home, appBundles: appBundles), self != .auto)
    }

    /// Effective modification timestamp for sorting discovered model folders newest-first:
    /// uses `coreml_config.json`'s modification date (so Finder metadata touches on the folder
    /// do not bump old models to the top), falling back to the folder's own modification date.
    public static func modificationDate(for directory: URL) -> Date? {
        let configPath = directory.appendingPathComponent(Key2TextModelFiles.config).resolvingSymlinksInPath().path
        if let date = (try? FileManager.default.attributesOfItem(atPath: configPath))?[.modificationDate] as? Date {
            return date
        }
        return (try? FileManager.default.attributesOfItem(atPath: directory.path))?[.modificationDate] as? Date
    }

    /// Strict weak ordering for discovered model folders: newest modification date first
    /// (`nil` sorts after any known date), breaking ties by natural folder-name order.
    public static func isOrderedBefore(
        lhs: (name: String, modifiedAt: Date?),
        rhs: (name: String, modifiedAt: Date?)
    ) -> Bool {
        switch (lhs.modifiedAt, rhs.modifiedAt) {
        case let (l?, r?) where l != r:
            return l > r
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Discovered complete local model folders sorted newest modification date first,
    /// with deterministic alphabetical tie-breaking when timestamps are equal.
    public static func availableFolders(home: URL? = nil) -> [URL] {
        let children = try? FileManager.default.contentsOfDirectory(
            at: modelsDirectory(home: home), includingPropertiesForKeys: nil
        )
        return (children ?? [])
            .filter { isFolderName($0.lastPathComponent) && isCompleteDirectory($0) }
            .map { (url: $0, modifiedAt: modificationDate(for: $0)) }
            .sorted { lhs, rhs in
                isOrderedBefore(
                    lhs: (name: lhs.url.lastPathComponent, modifiedAt: lhs.modifiedAt),
                    rhs: (name: rhs.url.lastPathComponent, modifiedAt: rhs.modifiedAt)
                )
            }
            .map(\.url)
    }

    private static func modelsDirectory(home: URL?) -> URL {
        Key2TextModelFiles.defaultDirectory(home: home).deletingLastPathComponent()
    }

    private static func isFolderName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !name.utf8.contains(0)
    }

    private static func isCompleteDirectory(_ directory: URL) -> Bool {
        // Reject folder symlinks so an explicit choice cannot point outside the models directory.
        guard let properties = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink == false else { return false }
        return Key2TextModelFiles.missing(in: directory).isEmpty
    }
}
#endif

/// Outcome of `Key2TextPolicy.finishBeforeCommit` (Spec 043 Behavior 10, FK3 exception).
public enum Key2TextCommitWaitOutcome: Equatable, Sendable {
    case skipped
    case inserted(Key2TextResult)
    case failed(Key2TextClientError)
}

/// Spec 043 Behavior 9–10 & Spec 046 Behavior 7 (whole-sentence mode + asymmetric Beam=4/Greedy).
public enum Key2TextPolicy {
    /// Spec 043 FK3 exception: eligible commit and review keys may wait at most 200 ms when the
    /// current buffer has no model result yet; regular typing keys never wait.
    public static let commitWaitTimeout: TimeInterval = 0.2
    /// Spec 046 OD1=A: 150 ms pause requests Beam=4 Top-4 candidates for the candidate bar.
    public static let pauseMaxCandidates: UInt8 = 4
    /// Spec 046 OD1=A: synchronous Enter/punctuation commit-wait uses Greedy (`beam=1`) for low latency.
    public static let commitWaitMaxCandidates: UInt8 = 1

    /// True when a pause (or commit-wait on Enter/punctuation) should send the active clause to the
    /// helper: the active tail contains a key other than whitespace and does not extend a locked segment.
    /// Selecting a candidate or moving the segment cursor also disables conversion.
    public static func shouldConvert(_ session: CompositionSession) -> Bool {
        session.canConvertActiveTail
            && !session.isSelecting
            && session.segmentCursor == nil
            && !PureDigitVerbatimGuard.isProtected(session.key2TextInput)
    }

    /// Spec 043 Behavior 10 (FK3 exception): eligible keys may wait up to 200 ms for an active
    /// clause with no model result. Tab fetches alternatives for Chinese review. Equals, page
    /// keys and Shift+Tab only wait before passing through from Chinese or mixed composition.
    public static func finishBeforeCommit(
        for key: Key,
        session: CompositionSession,
        cancelPause: () -> Void,
        convertSync: (String, TimeInterval) -> Result<Key2TextResult, Key2TextClientError>
    ) -> Key2TextCommitWaitOutcome {
        switch key {
        case .enter, .punctuation:
            break
        case .tab, .equals, .pageUp, .pageDown, .shiftTab:
            guard !session.shouldPassThroughTab else { return .skipped }
        default: return .skipped
        }
        guard !session.isEnglishMode,
              !session.hasGeneratedForCurrentBuffer,
              session.candidates.first?.source != .learned,
              shouldConvert(session) else { return .skipped }
        cancelPause()
        let buffer = session.key2TextInput
        switch convertSync(buffer, commitWaitTimeout) {
        case let .success(answer):
            _ = session.insertGenerated(answer.candidateTexts, ifBuffer: buffer)
            return .inserted(answer)
        case let .failure(error):
            return .failed(error)
        }
    }
}

public struct Key2TextResult: Equatable, Sendable {
    /// Deduplicated Key2Text candidates in ranked order (up to 4 for Beam=4, 0–1 for Greedy).
    public let candidates: [Key2TextCandidate]
    /// Top-1 candidate text (empty when `candidates` is empty); preserved for Spec 043/044 callers.
    public var text: String { candidates.first?.text ?? "" }
    /// Candidate texts in ranked order.
    public var candidateTexts: [String] { candidates.map(\.text) }
    /// The helper's own inference time.
    public let helperMs: Double
    /// Request write to response read, in the IME.
    public let roundTripMs: Double

    public init(candidates: [Key2TextCandidate], helperMs: Double, roundTripMs: Double) {
        self.candidates = candidates
        self.helperMs = helperMs
        self.roundTripMs = roundTripMs
    }

    public init(text: String, helperMs: Double, roundTripMs: Double) {
        self.candidates = text.isEmpty ? [] : [Key2TextCandidate(text: text, score: 0)]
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

/// Spec 043 Behavior 8 & Spec 046 Behavior 6–7: the IME side of `TaipoKey2TextHelper`. Requests run
/// on a private queue; one is in flight and only the newest waiting one is kept. Completions run on that queue.
public final class Key2TextHelperClient: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var executableURL: URL
        public var modelDirectory: URL
        /// The first request after a start includes the model load.
        public var firstTimeout: TimeInterval = 15
        public var timeout: TimeInterval = 2
        public var restartGate: TimeInterval = 120
        /// Key2Text v4.2 platform token (`--domain`). macOS sends `<mac>`; models without a `mac`
        /// id in `key_tokenizer.json` (v2.0 / v3.x / v4.0) ignore it, so their output is unchanged.
        public var domainPrefix: Key2TextDomainPrefix

        public init(executableURL: URL, modelDirectory: URL, domainPrefix: Key2TextDomainPrefix = .mac) {
            self.executableURL = executableURL
            self.modelDirectory = modelDirectory
            self.domainPrefix = domainPrefix
        }

        /// `TaipoKey2TextHelper <model dir> --domain <mac|ios|none>`; the model folder comes first.
        public var helperArguments: [String] {
            [modelDirectory.path, "--domain", domainPrefix.rawValue]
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
    private var inFlightMaxCandidates: UInt8 = 0
    private var inFlightRequestID: UInt32?
    private var inFlightCancelSent = false
    private var inFlightPipe: HelperPipe?
    private var inFlightExtras: [Completion] = []
    private var pending: (keys: String, maxCandidates: UInt8, completion: Completion)?
    private var closed = false
    private var runningPID: pid_t?
    // Test hook (Spec 046 KB19): invoked on `worker` after `process.write` and before
    // `inFlightRequestID` is registered under `lock` so tests can deterministically cover the
    // post-write `cancelImmediately` race window. Always `nil` in production.
    internal var onAfterWriteBeforeRegister: (@Sendable (UInt32, String, UInt8) -> Void)?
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

    #if os(macOS)
    /// The helper loads the model at launch, so switching can start that load before the first key.
    public func start() {
        worker.async { _ = self.startIfNeeded() }
    }
    #endif

    public func convert(_ keys: String, maxCandidates: UInt8 = 1, completion: @escaping Completion) {
        let clamped = min(max(maxCandidates, 1), Key2TextFrame.maxCandidates)
        enum Decision { case run, queued(cancel: (pipe: HelperPipe, id: UInt32)?), closed }
        let decision: Decision = lock.withLock {
            if closed { return .closed }
            if busy {
                // Spec 046 Behavior 7: coalesce onto an identical in-flight request only when the
                // in-flight request will return at least as many candidates (e.g. commit-wait=1
                // coalescing onto pause=4, never pause=4 onto commit-wait=1).
                if pending == nil, inFlightKeys == keys, inFlightMaxCandidates >= clamped {
                    inFlightExtras.append(completion)
                    return .queued(cancel: nil)
                }
                let replaced = pending
                pending = (keys, clamped, completion)
                if let replaced { worker.async { replaced.completion(.failure(.superseded)) } }
                // Spec 046 FB3: cooperatively cancel any stale running Beam=4 decode so a newer
                // request (especially Enter/punctuation commit-wait) does not queue behind it.
                var cancelTarget: (pipe: HelperPipe, id: UInt32)?
                if inFlightMaxCandidates > 1, !inFlightCancelSent,
                   let pipe = inFlightPipe, let id = inFlightRequestID {
                    inFlightCancelSent = true
                    cancelTarget = (pipe, id)
                }
                return .queued(cancel: cancelTarget)
            }
            busy = true
            inFlightKeys = keys
            inFlightMaxCandidates = clamped
            return .run
        }
        switch decision {
        case .run: worker.async { self.run(keys, clamped, completion) }
        case let .queued(cancel):
            if let cancel { cancel.pipe.sendCancel(id: cancel.id) }
        case .closed: completion(.failure(.closed))
        }
    }

    /// Spec 043 Behavior 10 (FK3 exception) & Spec 046 OD1=A: wait up to `timeout` (default 200 ms)
    /// for a Greedy (`maxCandidates = 1`) model result on Enter or punctuation. If the display
    /// deadline expires while the helper is still computing, returns `.failure(.displayTimeout)`
    /// without killing the helper or closing the restart gate.
    public func convertSync(
        _ keys: String,
        maxCandidates: UInt8 = Key2TextPolicy.commitWaitMaxCandidates,
        timeout: TimeInterval = Key2TextPolicy.commitWaitTimeout
    ) -> Result<Key2TextResult, Key2TextClientError> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = SyncResultBox()
        convert(keys, maxCandidates: maxCandidates) { result in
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
            inFlightMaxCandidates = 0
            inFlightRequestID = nil
            inFlightCancelSent = false
            inFlightPipe = nil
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

    private func run(_ keys: String, _ maxCandidates: UInt8, _ completion: @escaping Completion) {
        var result = perform(keys, maxCandidates: maxCandidates)
        let (extras, next): ([Completion], (keys: String, maxCandidates: UInt8, completion: Completion)?) = lock.withLock {
            if closed { result = .failure(.closed) }
            let extras = inFlightExtras
            inFlightExtras = []
            let next = closed ? nil : pending
            pending = nil
            busy = next != nil
            inFlightKeys = next?.keys
            inFlightMaxCandidates = next?.maxCandidates ?? 0
            return (extras, next)
        }
        completion(result)
        for extra in extras { extra(result) }
        if let next { run(next.keys, next.maxCandidates, next.completion) }
    }

    private func perform(_ keys: String, maxCandidates: UInt8) -> Result<Key2TextResult, Key2TextClientError> {
        // Spec 046 FB3: if a newer request already superseded this stale Beam=4 before we even wrote
        // it to the helper pipe, abort immediately with zero helper latency.
        if maxCandidates > 1 {
            let skipBeforeSend: Bool = lock.withLock { closed || pending != nil }
            if skipBeforeSend { return .failure(.superseded) }
        }
        // Over the frame limit: answer here. Sending would throw inside the I/O block, which would
        // end a healthy helper and close the restart gate for 120 s.
        guard keys.utf8.count <= Key2TextFrame.maxKeysBytes else { return .failure(.model(.tooManyKeys)) }
        if process == nil, let error = startIfNeeded() { return .failure(error) }
        guard let process else { return .failure(.closed) }
        nextID &+= 1
        let id = nextID
        let seconds = answeredSinceStart == 0 ? configuration.firstTimeout : configuration.timeout
        let endNs = now() + UInt64(seconds * 1e9)
        let started = now()
        defer {
            lock.withLock {
                inFlightRequestID = nil
                inFlightCancelSent = false
                inFlightPipe = nil
            }
        }
        do {
            let request = try Key2TextFrame.encodeConvert(id: id, keys: keys, maxCandidates: maxCandidates)
            try process.write(request, endNs: endNs, now: now)
            let afterWriteHook = lock.withLock { onAfterWriteBeforeRegister }
            afterWriteHook?(id, keys, maxCandidates)
            let cancelImmediately: Bool = lock.withLock {
                inFlightRequestID = id
                inFlightPipe = process
                inFlightCancelSent = false
                if maxCandidates > 1, pending != nil {
                    inFlightCancelSent = true
                    return true
                }
                return false
            }
            if cancelImmediately { process.sendCancel(id: id) }
            let header = try Key2TextFrame.decodeHeader(try process.read(Key2TextFrame.headerSize, endNs: endNs, now: now))
            guard header.requestID == id, !header.type.isRequest else { throw HelperPipe.Failure.violation }
            let payload = try process.read(Int(header.length), endNs: endNs, now: now)
            let response = try Key2TextFrame.decodeResponse(header, payload)
            answeredSinceStart += 1
            switch response {
            case let .candidates(candidates, helperMs):
                return .success(Key2TextResult(candidates: candidates, helperMs: helperMs,
                                               roundTripMs: Double(now() - started) / 1e6))
            case .error(.cancelled):
                return .failure(.superseded)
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

    /// Runs only on `worker`.
    private func startIfNeeded() -> Key2TextClientError? {
        guard !lock.withLock({ closed }) else { return .closed }
        guard process == nil else { return nil }
        if let failedAtNs, now() - failedAtNs < UInt64(configuration.restartGate * 1e9) {
            return .restartGate
        }
        do {
            let spawned = try VoiceHelperSpawn.spawn(
                executablePath: configuration.executableURL.path,
                arguments: configuration.helperArguments,
                environment: VoiceHelperSpawn.environment(adding: [:])
            )
            process = HelperPipe(spawned)
            answeredSinceStart = 0
            let closedNow = lock.withLock {
                runningPID = spawned.pid
                return closed
            }
            if closedNow {
                kill(spawned.pid, SIGKILL)
                return .closed
            }
        } catch {
            failedAtNs = now()
            return .spawnFailed(error.code)
        }
        return nil
    }
}

/// One helper process: non-blocking writes and `poll` reads against a monotonic deadline.
final class HelperPipe: @unchecked Sendable {
    enum Failure: Error { case timeout, closed, violation, io(Int32) }

    let pid: pid_t
    private let writeLock = NSLock()
    private var requestFD: Int32
    private var responseFD: Int32
    private var writeClosed = false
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
        try writeLock.withLock {
            guard !writeClosed else { throw Failure.closed }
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
    }

    /// Best-effort 16-byte atomic POSIX pipe write of a cooperative `cancel` frame (Spec 046 FB3).
    func sendCancel(id: UInt32) {
        let frame = Key2TextFrame.encodeCancel(id: id)
        writeLock.withLock {
            guard !writeClosed else { return }
            var sent = 0
            while sent < frame.count {
                let n = frame.withUnsafeBytes { Darwin.write(requestFD, $0.baseAddress! + sent, frame.count - sent) }
                if n > 0 { sent += n; continue }
                if n < 0, errno == EINTR { continue }
                break
            }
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
        writeLock.withLock {
            writeClosed = true
            close(requestFD)
        }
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
