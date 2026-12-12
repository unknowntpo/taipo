import Darwin
import Foundation
import TaipoIME
import TaipoKey2Text
import TaipoKey2TextCoreML

/// Result of one in-process iOS Key2Text conversion.
public struct IOSKey2TextConversion: Equatable, Sendable {
    public let keys: String
    public let candidates: [Key2TextCandidate]
    public let latencyMs: Double
    public let footprintMiB: Double
    public let beamSize: Int
    public let softKeyCount: Int

    public init(
        keys: String,
        candidates: [Key2TextCandidate],
        latencyMs: Double,
        footprintMiB: Double,
        beamSize: Int,
        softKeyCount: Int = 0
    ) {
        self.keys = keys
        self.candidates = candidates
        self.latencyMs = latencyMs
        self.footprintMiB = footprintMiB
        self.beamSize = beamSize
        self.softKeyCount = max(softKeyCount, 0)
    }

    public var candidateTexts: [String] { candidates.map(\.text) }
    public var text: String { candidates.first?.text ?? "" }
}

/// Thread-safe, memory-safe in-process Key2Text CoreML engine for the iOS Keyboard Extension.
///
/// Key iOS extension safety invariants:
/// - Loads `CoreMLKey2TextNetwork(..., computeUnits: .cpuOnly)` lazily on a dedicated serial queue
///   so keyboard appearance is instant (`< 50 ms`) and never blocks the main thread.
/// - Defaults to `beamSize = 1` (Greedy, ~22.5 MiB peak) with optional `beamSize = 2`.
/// - Latest-wins generation token cancels stale queued and in-flight beam decodes on rapid typing.
/// - `unload(dueToMemoryWarning:)` immediately drops the `MLModel` instances and relieves malloc
///   zones, falling back cleanly to the rule engine for the active composition.
/// - Publishes ONLY numeric/state-code telemetry to App Group `UserDefaults` (never user text).
public final class IOSKey2TextEngine: @unchecked Sendable {
    public static let bundledFolderName = "key2text-v2"

    /// Locates the single bundled 5-file Key2Text subset inside `TaipoKey2TextCoreML.framework`.
    /// Works in both the host app and the keyboard extension WITHOUT requiring Full Access.
    public static var bundledModelDirectory: URL? {
        let bundle = Bundle(for: CoreMLKey2TextNetwork.self)
        guard let url = bundle.resourceURL?.appendingPathComponent(bundledFolderName, isDirectory: true),
              Key2TextModelFiles.missing(in: url).isEmpty else {
            return nil
        }
        return url
    }

    /// Reads `coreml_config.json` from the bundled model directory to report whether the bundled
    /// model declares `soft_key_input == true` (for initial UI labeling before the encoder loads).
    /// Runtime soft-key dispatch still strictly requires confirmed encoder load (`supportsSoftKeyMix`).
    public static func bundledModelDeclaresSoftKeyMix(directory: URL? = bundledModelDirectory) -> Bool {
        guard let directory else { return false }
        let configURL = directory.appendingPathComponent(Key2TextModelFiles.config)
        guard let config = try? Key2TextConfig.load(configURL) else { return false }
        return config.softKeyInput == true
    }

    /// Computes total byte size of the 5-file bundled Key2Text directory (`nil` if missing).
    public static func bundledModelSizeMiB(directory: URL? = bundledModelDirectory) -> Double? {
        guard let directory, Key2TextModelFiles.missing(in: directory).isEmpty else { return nil }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return Double(total) / (1024.0 * 1024.0)
    }

    private let modelDirectory: URL?
    private let computeUnits: Key2TextComputeUnits
    private let settings: IOSKey2TextSettings?
    private let worker = DispatchQueue(label: "com.unknowntpo.taipo.ios.key2text", qos: .userInitiated)
    private let lock = NSLock()

    // Guarded by `lock`.
    private var generation: UInt64 = 0
    private var state: IOSKey2TextEngineState
    private var lastLatencyMs: Double = 0
    private var lastBeamSize: Int = 1
    private var lastCandidateCount: Int = 0
    private var lastSoftKeyCount: Int = 0
    private var memoryWarningHold = false
    private var cached: (keys: String, softKeys: [Key2TextSoftKey]?, beamSize: Int, result: IOSKey2TextConversion)?
    private var modelLoaded = false
    private var softKeyMixSupported = false

    // Accessed strictly on `worker`.
    private var converter: Key2TextConverter?

    public init(
        modelDirectory: URL? = IOSKey2TextEngine.bundledModelDirectory,
        computeUnits: Key2TextComputeUnits = .cpuOnly,
        settings: IOSKey2TextSettings? = IOSKey2TextSettings()
    ) {
        self.modelDirectory = modelDirectory
        self.computeUnits = computeUnits
        self.settings = settings
        if let modelDirectory, Key2TextModelFiles.missing(in: modelDirectory).isEmpty {
            self.state = .unloaded
        } else {
            self.state = .missingModel
        }
        publishTelemetry()
    }

    public var isModelBundled: Bool {
        guard let modelDirectory else { return false }
        return Key2TextModelFiles.missing(in: modelDirectory).isEmpty
    }

    public var isLoaded: Bool {
        lock.withLock { modelLoaded }
    }

    /// True only after the Key2Text CoreML encoder has loaded and confirmed validated `soft_key_ids` + `soft_key_probs` inputs.
    public var supportsSoftKeyMix: Bool {
        lock.withLock { softKeyMixSupported }
    }

    public var currentState: IOSKey2TextEngineState {
        lock.withLock { state }
    }

    public var isHeldByMemoryWarning: Bool {
        lock.withLock { memoryWarningHold }
    }

    public func currentTelemetry() -> IOSKey2TextTelemetry {
        lock.withLock {
            IOSKey2TextTelemetry(
                state: state,
                lastLatencyMs: lastLatencyMs,
                lastFootprintMB: iosPhysFootprintMiB(),
                lastBeamSize: lastBeamSize,
                lastCandidateCount: lastCandidateCount,
                supportsSoftKeyMix: softKeyMixSupported,
                lastSoftKeyCount: lastSoftKeyCount,
                updatedAt: Date().timeIntervalSince1970
            )
        }
    }

    /// Cancels any queued or in-flight conversion so stale results never overwrite newer input.
    @discardableResult
    public func cancelPending() -> UInt64 {
        lock.withLock {
            generation &+= 1
            return generation
        }
    }

    /// Called when starting a fresh composition after the previous one finished: allows lazy reload
    /// if a prior `didReceiveMemoryWarning()` released the model.
    public func clearMemoryWarningHoldForNextComposition() {
        let shouldPublish: Bool = lock.withLock {
            guard memoryWarningHold else { return false }
            memoryWarningHold = false
            if state == .memoryWarning {
                state = isModelBundled ? .unloaded : .missingModel
            }
            return true
        }
        if shouldPublish { publishTelemetry() }
    }

    /// Updates status when user toggles Key2Text on/off in settings.
    public func setDisabledState(_ disabled: Bool) {
        let changed: Bool = lock.withLock {
            if disabled {
                generation &+= 1
                cached = nil
                guard state != .disabled else { return false }
                state = .disabled
                return true
            } else if state == .disabled {
                state = isModelBundled ? (modelLoaded ? .ready : .unloaded) : .missingModel
                return true
            }
            return false
        }
        if changed { publishTelemetry() }
    }

    /// Lazily preloads the CoreML model on the background queue (e.g. on the first keystroke of a
    /// composition) so it is warm by the time the user pauses or taps Return.
    public func prewarmIfNeeded() {
        let shouldLoad: Bool = lock.withLock {
            guard !modelLoaded, !memoryWarningHold, isModelBundled, state != .loading else { return false }
            state = .loading
            return true
        }
        guard shouldLoad else { return }
        publishTelemetry()
        worker.async { [weak self] in
            guard let self else { return }
            _ = self.ensureLoadedOnWorker()
        }
    }

    /// Runs Key2Text asynchronously with latest-wins cancellation.
    /// `completion` is invoked on the main queue ONLY if this request is still the latest generation.
    public func convertAsync(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        beamSize: Int,
        completion: @escaping @Sendable (Result<IOSKey2TextConversion, Key2TextError>) -> Void
    ) {
        let clampedBeam = min(max(beamSize, 1), 2)
        guard !keys.isEmpty else { return }
        if keys.utf8.count > Key2TextFrame.maxKeysBytes {
            DispatchQueue.main.async { completion(.failure(.tooManyKeys(keys.utf8.count))) }
            return
        }

        let (token, hit, held): (UInt64, IOSKey2TextConversion?, Bool) = lock.withLock {
            generation &+= 1
            let token = generation
            if memoryWarningHold {
                return (token, nil, true)
            }
            if let cached,
               cached.keys == keys,
               cached.softKeys == softKeys,
               cached.beamSize >= clampedBeam {
                return (token, cached.result, false)
            }
            return (token, nil, false)
        }

        if held {
            DispatchQueue.main.async { completion(.failure(.inferenceFailed)) }
            return
        }
        if let hit {
            DispatchQueue.main.async {
                guard self.isLatest(token) else { return }
                completion(.success(hit))
            }
            return
        }

        worker.async { [weak self] in
            guard let self, self.isLatest(token) else { return }
            let outcome = self.runDecodeOnWorker(
                keys: keys,
                softKeys: softKeys,
                beamSize: clampedBeam,
                generation: token
            )
            guard self.isLatest(token) else { return }
            DispatchQueue.main.async {
                guard self.isLatest(token) else { return }
                completion(outcome)
            }
        }
    }

    /// Bounded synchronous conversion for Enter / punctuation commit-wait (Spec 043 FK3 exception).
    /// Always uses Greedy (`beamSize = 1`) for lowest latency, returns immediately on cache hit,
    /// and fails open (returns `nil`) if `timeout` elapses or the model is unloaded/held.
    public func convertSync(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        beamSize: Int = 1,
        timeout: TimeInterval = 0.25
    ) -> IOSKey2TextConversion? {
        let clampedBeam = min(max(beamSize, 1), 2)
        guard !keys.isEmpty, keys.utf8.count <= Key2TextFrame.maxKeysBytes else { return nil }

        let (token, hit, canRun): (UInt64, IOSKey2TextConversion?, Bool) = lock.withLock {
            generation &+= 1
            let token = generation
            if memoryWarningHold { return (token, nil, false) }
            if let cached,
               cached.keys == keys,
               cached.softKeys == softKeys,
               cached.beamSize >= clampedBeam {
                return (token, cached.result, false)
            }
            return (token, nil, isModelBundled)
        }

        if let hit { return hit }
        guard canRun else { return nil }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value: IOSKey2TextConversion?
            func set(_ v: IOSKey2TextConversion?) { lock.withLock { value = v } }
            func get() -> IOSKey2TextConversion? { lock.withLock { value } }
        }
        let box = Box()

        worker.async { [weak self] in
            guard let self else { semaphore.signal(); return }
            defer { semaphore.signal() }
            guard self.isLatest(token) else { return }
            if case let .success(conversion) = self.runDecodeOnWorker(
                keys: keys,
                softKeys: softKeys,
                beamSize: clampedBeam,
                generation: token
            ) {
                box.set(conversion)
            }
        }

        let waitNs = max(0, Int64((timeout * 1e9).rounded()))
        if semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: waitNs))) == .timedOut {
            // Cancel if still running so the next keystroke isn't blocked.
            _ = cancelPending()
            return nil
        }
        return box.get()
    }

    // MARK: - Spec 051 Behavior 12: prefix-constrained tail regeneration

    /// Runs the encoder for `keys` on the worker and keeps its output, so the first tail
    /// regeneration after the segment panel opens only pays for decoder steps. Never under
    /// Secure Input; does not cancel or replace other work.
    public func prepareForcedPrefix(keys: String, softKeys: [Key2TextSoftKey]?, isSecureInput: Bool) {
        guard !isSecureInput, !keys.isEmpty, keys.utf8.count <= Key2TextFrame.maxKeysBytes,
              !isHeldByMemoryWarning, isModelBundled else { return }
        worker.async { [weak self] in
            guard let self, let converter = self.ensureLoadedOnWorker() else { return }
            autoreleasepool {
                try? converter.prepareForcedPrefix(keys: keys,
                                                   softKeys: converter.supportsSoftKeyMix ? softKeys : nil)
            }
        }
    }

    /// Frees the forced-prefix encoder pass and output encoder tables on the worker (the segment
    /// panel closed). Pending regenerations are cancelled first.
    public func releaseForcedPrefixResources() {
        _ = cancelPending()
        worker.async { [weak self] in
            guard let self else { return }
            autoreleasepool { self.converter?.releaseForcedPrefixResources() }
        }
    }

    /// Greedy Key2Text for `keys` with `forcedPrefix` fixed as the start of the sentence; latest
    /// wins. `completion` runs on the main queue with the generated suffix (nil on no-op, failure,
    /// cancellation, or Secure Input) and the decode latency in ms. A stale request never calls it.
    public func regenerateAfterPrefixAsync(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        forcedPrefix: String,
        isSecureInput: Bool,
        completion: @escaping @Sendable (Key2TextPrefixedSentence?, Double) -> Void
    ) {
        guard !isSecureInput, !keys.isEmpty, !forcedPrefix.isEmpty,
              keys.utf8.count <= Key2TextFrame.maxKeysBytes else {
            DispatchQueue.main.async { completion(nil, 0) }
            return
        }
        let (token, held): (UInt64, Bool) = lock.withLock {
            generation &+= 1
            return (generation, memoryWarningHold)
        }
        guard !held else {
            DispatchQueue.main.async { completion(nil, 0) }
            return
        }
        worker.async { [weak self] in
            guard let self, self.isLatest(token), let converter = self.ensureLoadedOnWorker() else { return }
            let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let sentence: Key2TextPrefixedSentence? = autoreleasepool {
                try? converter.convertWithForcedPrefix(
                    keys: keys,
                    softKeys: converter.supportsSoftKeyMix ? softKeys : nil,
                    forcedPrefixText: forcedPrefix,
                    shouldCancel: { [weak self] in
                        guard let self else { return true }
                        return !self.isLatest(token)
                    }
                )
            }
            let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e6
            lock.withLock {
                if self.generation == token, sentence != nil { self.lastLatencyMs = elapsedMs }
            }
            guard self.isLatest(token) else { return }
            DispatchQueue.main.async {
                guard self.isLatest(token) else { return }
                completion(sentence, elapsedMs)
            }
        }
    }

    /// Immediately releases the loaded `CoreMLKey2TextNetwork` and frees malloc zones.
    /// Called from `UIInputViewController.didReceiveMemoryWarning()` and on disable.
    public func unload(dueToMemoryWarning: Bool = false) {
        lock.withLock {
            generation &+= 1
            cached = nil
            modelLoaded = false
            softKeyMixSupported = false
            lastSoftKeyCount = 0
            if dueToMemoryWarning {
                memoryWarningHold = true
                state = .memoryWarning
            } else if state != .disabled {
                state = isModelBundled ? .unloaded : .missingModel
            }
        }
        worker.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                self.converter = nil
            }
            malloc_zone_pressure_relief(nil, 0)
            self.publishTelemetry()
        }
    }

    // MARK: - Worker Internals

    private func isLatest(_ token: UInt64) -> Bool {
        lock.withLock { generation == token }
    }

    private func ensureLoadedOnWorker() -> Key2TextConverter? {
        if let converter { return converter }
        guard let directory = modelDirectory, Key2TextModelFiles.missing(in: directory).isEmpty else {
            lock.withLock {
                modelLoaded = false
                softKeyMixSupported = false
                state = .missingModel
            }
            publishTelemetry()
            return nil
        }

        lock.withLock {
            if state != .memoryWarning { state = .loading }
        }
        publishTelemetry()

        do {
            let loaded = try autoreleasepool {
                try Key2TextConverter.load(directory: directory, computeUnits: computeUnits)
            }
            let cancelledByWarning: Bool = lock.withLock {
                if memoryWarningHold {
                    modelLoaded = false
                    softKeyMixSupported = false
                    return true
                }
                modelLoaded = true
                softKeyMixSupported = loaded.supportsSoftKeyMix
                state = .ready
                return false
            }
            if cancelledByWarning {
                malloc_zone_pressure_relief(nil, 0)
                publishTelemetry()
                return nil
            }
            converter = loaded
            publishTelemetry()
            return loaded
        } catch {
            lock.withLock {
                modelLoaded = false
                softKeyMixSupported = false
                state = .fallback
            }
            publishTelemetry()
            return nil
        }
    }

    private func runDecodeOnWorker(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        beamSize: Int,
        generation token: UInt64
    ) -> Result<IOSKey2TextConversion, Key2TextError> {
        guard isLatest(token) else { return .failure(.cancelled) }
        guard let activeConverter = ensureLoadedOnWorker() else {
            return .failure(isModelBundled ? .inferenceFailed : .missingModelFiles)
        }
        guard isLatest(token) else { return .failure(.cancelled) }

        let effectiveSoftKeys = activeConverter.supportsSoftKeyMix ? softKeys : nil
        let sentSoftKeyCount = effectiveSoftKeys?.reduce(0) { $0 + ($1.candidates.count > 1 ? 1 : 0) } ?? 0
        let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        do {
            let options = Key2TextBeamOptions(
                beamSize: beamSize,
                maxCandidates: beamSize,
                restoreASCIISpaces: true
            )
            let candidates = try activeConverter.convertTopK(
                keys,
                softKeys: effectiveSoftKeys,
                options: options,
                shouldCancel: { [weak self] in
                    guard let self else { return true }
                    return !self.isLatest(token)
                }
            )
            let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e6
            let footprint = iosPhysFootprintMiB()
            let result = IOSKey2TextConversion(
                keys: keys,
                candidates: candidates,
                latencyMs: elapsedMs,
                footprintMiB: footprint,
                beamSize: beamSize,
                softKeyCount: sentSoftKeyCount
            )
            lock.withLock {
                if self.generation == token, !memoryWarningHold {
                    self.cached = (
                        keys: keys,
                        softKeys: softKeys,
                        beamSize: beamSize,
                        result: result
                    )
                    self.state = .ready
                    self.lastLatencyMs = elapsedMs
                    self.lastBeamSize = beamSize
                    self.lastCandidateCount = candidates.count
                    self.lastSoftKeyCount = sentSoftKeyCount
                }
            }
            publishTelemetry()
            return .success(result)
        } catch let error as Key2TextError {
            if error != .cancelled {
                lock.withLock {
                    if state != .memoryWarning, error == .inferenceFailed || error == .badModelFiles {
                        state = .fallback
                    }
                }
                publishTelemetry()
            }
            return .failure(error)
        } catch {
            lock.withLock {
                if state != .memoryWarning { state = .fallback }
            }
            publishTelemetry()
            return .failure(.inferenceFailed)
        }
    }

    private func publishTelemetry() {
        guard let settings else { return }
        let snapshot = currentTelemetry()
        settings.writeTelemetry(snapshot)
    }
}
