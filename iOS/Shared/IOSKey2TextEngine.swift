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
    public static let bundledFolderName = IOSKey2TextModelVariant.defaultVariant.bundledFolderName
    /// Default idle duration after all keyboard controllers detach before unloading CoreML (~6–8.2 MB).
    public static let defaultIdleUnloadTimeout: TimeInterval = 25.0

    /// Locates the 5-file subset of the default model inside `TaipoKey2TextCoreML.framework`.
    /// Works in both the host app and the keyboard extension WITHOUT requiring Full Access.
    public static var bundledModelDirectory: URL? {
        bundledModelDirectory(for: .defaultVariant)
    }

    /// The bundled 5-file subset of `variant`, or `nil` when it is not bundled.
    public static func bundledModelDirectory(for variant: IOSKey2TextModelVariant) -> URL? {
        let bundle = Bundle(for: CoreMLKey2TextNetwork.self)
        guard let url = bundle.resourceURL?.appendingPathComponent(variant.bundledFolderName, isDirectory: true),
              isPackagedModelValid(variant, directory: url) else {
            return nil
        }
        return url
    }

    /// Reject an incomplete v2p9a-30k bundle, or one with the desktop decoder, before exposing it in Settings.
    public static func isPackagedModelValid(_ variant: IOSKey2TextModelVariant, directory: URL) -> Bool {
        guard Key2TextModelFiles.missing(in: directory).isEmpty else { return false }
        guard variant == .v2p9a else { return true }
        struct DecoderConfig: Decodable {
            let hasDecoderB4: Bool
            let decoderB4File: String?

            enum CodingKeys: String, CodingKey {
                case hasDecoderB4 = "has_decoder_b4"
                case decoderB4File = "decoder_b4_file"
            }
        }
        let configURL = directory.appendingPathComponent(Key2TextModelFiles.config)
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(DecoderConfig.self, from: data),
              !config.hasDecoderB4, config.decoderB4File == nil else { return false }
        return !FileManager.default.fileExists(atPath: directory.appendingPathComponent(Key2TextModelFiles.decoderB4).path)
    }

    /// Every bundled model folder.
    public static var bundledModelDirectories: [IOSKey2TextModelVariant: URL] {
        var result: [IOSKey2TextModelVariant: URL] = [:]
        for variant in IOSKey2TextModelVariant.allCases {
            if let url = bundledModelDirectory(for: variant) { result[variant] = url }
        }
        return result
    }

    public static var bundledVariants: Set<IOSKey2TextModelVariant> {
        Set(bundledModelDirectories.keys)
    }

    /// Loads a converter from a model directory; injectable so tests can observe load order.
    public typealias ConverterLoader = @Sendable (URL, Key2TextComputeUnits) throws -> Key2TextConverter

    /// iOS always sends the `<ios>` domain prefix after `<bos>` (Key2Text v4.2 and later).
    /// A model whose key tokenizer has no `ios` id ignores it.
    public static let domainPrefix: Key2TextDomainPrefix = .ios

    public static let defaultConverterLoader: ConverterLoader = { directory, units in
        try Key2TextConverter.load(directory: directory, computeUnits: units, domainPrefix: domainPrefix)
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

    private struct PersistedTelemetryKey: Equatable {
        let state: IOSKey2TextEngineState
        let activeVariantCode: Int
        let supportsSoftKeyMix: Bool
    }

    private let modelDirectories: [IOSKey2TextModelVariant: URL]
    private let converterLoader: ConverterLoader
    private let computeUnits: Key2TextComputeUnits
    private let settings: IOSKey2TextSettings?
    private let worker = DispatchQueue(label: "com.unknowntpo.taipo.ios.key2text", qos: .userInitiated)
    /// The files of the telemetry and the flight recorder. They can wait for another process, so no decode waits for them.
    private let diagnostics = DispatchQueue(label: "com.unknowntpo.taipo.ios.key2text.diagnostics", qos: .utility)
    private let lock = NSLock()
    /// Spec 058 SB27: held during every `settings.writeTelemetry` call. The change to a password field waits for it, so it never
    /// lands in the middle of a write; no key does (Spec 053 MF19). Lock order: `telemetryGate`, then `lock`.
    private let telemetryGate = NSLock()
    /// Guarded by `lock`. While the keyboard serves a Secure Input field, telemetry is not written.
    /// The state change is still kept, so the first publish after leaving the field writes it. Starts `true`:
    /// nothing is published until `setSecureInputActive(false)` confirms a normal field.
    private var secureInputActive = true
    /// Spec 058 SB27 test seam: runs after a publish read its snapshot and before the gated write.
    public var beforeTelemetryWriteForTesting: (() -> Void)?
    /// Spec 053 MF19 test seam: runs while a write is in progress.
    var duringTelemetryWriteForTesting: (() -> Void)?
    /// Spec 065 Behavior 10: asked on the main thread right before anything is counted or written about a decode or
    /// the model. False: a password field, perhaps not reported yet. Set before the first use; nil: nobody to ask.
    public var mayRecordDiagnostics: (@MainActor @Sendable () -> Bool)?

    // Guarded by `lock`.
    private var generation: UInt64 = 0
    /// Spec 068 NR16: the latest question for the next character. A new one replaces only an older one, so it and the
    /// decode of the text to the right of a pick never cancel each other; whatever ends all work ends it too.
    private var nextGeneration: UInt64 = 0
    private var idleGeneration: UInt64 = 0
    private var idleUnloadTimeout: TimeInterval
    private var idleUnloadWorkItem: DispatchWorkItem?
    private var lastPersistedTelemetryKey: PersistedTelemetryKey?
    private var telemetryWriteCount: Int = 0
    private var state: IOSKey2TextEngineState
    private var lastLatencyMs: Double = 0
    private var lastBeamSize: Int = 1
    private var lastCandidateCount: Int = 0
    private var lastSoftKeyCount: Int = 0
    private var memoryWarningHold = false
    private var cached: (keys: String, softKeys: [Key2TextSoftKey]?, beamSize: Int, collectsCharacterMargins: Bool, result: IOSKey2TextConversion)?
    private var modelLoaded = false
    private var softKeyMixSupported = false
    /// Spec 054 Behavior 1–2: the variant the next load uses, and the variant actually loaded.
    private var selectedVariant: IOSKey2TextModelVariant?
    private var loadedVariant: IOSKey2TextModelVariant?
    private var variantRevision: UInt64 = 0

    // Accessed strictly on `worker`.
    private var converter: Key2TextConverter?
    private var converterVariant: IOSKey2TextModelVariant?
    private var releasedVariantRevision: UInt64 = 0

    /// Spec 054: `modelDirectories` lists every loadable model; `initialVariant` (or the stored
    /// settings choice) picks the first one. Only one converter is ever resident.
    public init(
        modelDirectories: [IOSKey2TextModelVariant: URL] = IOSKey2TextEngine.bundledModelDirectories,
        initialVariant: IOSKey2TextModelVariant? = nil,
        computeUnits: Key2TextComputeUnits = .cpuOnly,
        settings: IOSKey2TextSettings? = IOSKey2TextSettings(),
        idleUnloadTimeout: TimeInterval = IOSKey2TextEngine.defaultIdleUnloadTimeout,
        converterLoader: @escaping ConverterLoader = IOSKey2TextEngine.defaultConverterLoader
    ) {
        self.modelDirectories = modelDirectories
        self.converterLoader = converterLoader
        self.computeUnits = computeUnits
        self.settings = settings
        self.idleUnloadTimeout = max(0, idleUnloadTimeout)
        let bundled = Set(modelDirectories.keys)
        self.selectedVariant = IOSKey2TextModelVariant.resolve(
            stored: initialVariant ?? settings?.storedModelVariant,
            bundled: bundled
        )
        self.state = .missingModel
        self.state = isModelBundledLocked ? .unloaded : .missingModel
        publishTelemetry()
    }

    /// Single-directory engine (the default model), kept for callers and tests.
    public convenience init(
        modelDirectory: URL?,
        computeUnits: Key2TextComputeUnits = .cpuOnly,
        settings: IOSKey2TextSettings? = IOSKey2TextSettings(),
        idleUnloadTimeout: TimeInterval = IOSKey2TextEngine.defaultIdleUnloadTimeout
    ) {
        self.init(
            modelDirectories: modelDirectory.map { [.defaultVariant: $0] } ?? [:],
            initialVariant: .defaultVariant,
            computeUnits: computeUnits,
            settings: settings,
            idleUnloadTimeout: idleUnloadTimeout
        )
    }

    public var isModelBundled: Bool {
        lock.withLock { isModelBundledLocked }
    }

    /// Caller holds `lock` (or is in `init`).
    private var isModelBundledLocked: Bool {
        guard let selectedVariant, let directory = modelDirectories[selectedVariant] else { return false }
        return Key2TextModelFiles.missing(in: directory).isEmpty
    }

    /// Spec 054: the variant the next decode loads (`nil` when no model is bundled).
    public var selectedModelVariant: IOSKey2TextModelVariant? {
        lock.withLock { selectedVariant }
    }

    /// Spec 054 Behavior 4: the variant whose CoreML model is resident now (`nil` when unloaded).
    public var loadedModelVariant: IOSKey2TextModelVariant? {
        lock.withLock { loadedVariant }
    }

    public var availableModelVariants: Set<IOSKey2TextModelVariant> {
        Set(modelDirectories.keys)
    }

    /// Spec 054 Behavior 2: switches the model used by the next decode. The old converter is
    /// released on the serial worker (then `malloc_zone_pressure_relief`) before any later load
    /// runs there, so two CoreML models are never resident. Returns `true` when it switched.
    @discardableResult
    public func selectModelVariant(_ variant: IOSKey2TextModelVariant) -> Bool {
        lock.withLock {
            guard modelDirectories[variant] != nil, selectedVariant != variant else { return false }
            selectedVariant = variant
            cancelIdleUnloadLocked()
            endAllWorkLocked()
            cached = nil
            modelLoaded = false
            softKeyMixSupported = false
            loadedVariant = nil
            lastSoftKeyCount = 0
            lastLatencyMs = 0
            if state != .disabled, state != .memoryWarning {
                state = isModelBundledLocked ? .unloaded : .missingModel
            }
            variantRevision &+= 1
            let revision = variantRevision
            worker.async { [weak self] in
                guard let self else { return }
                self.releaseConverterOnWorker()
                self.releasedVariantRevision = revision
                self.diagnose { self.publishTelemetry() }
            }
            return true
        }
    }

    public var isLoaded: Bool {
        lock.withLock { modelLoaded }
    }

    /// Spec 053: Key2Text load state and last beam size for the memory flight recorder.
    public var flightRecorderState: (modelLoaded: Bool, beamSize: Int) {
        lock.withLock { (modelLoaded, lastBeamSize) }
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

    /// Number of times `settings.writeTelemetry` has been invoked (tests only).
    public var telemetryWriteCountForTesting: Int {
        lock.withLock { telemetryWriteCount }
    }

    /// Spec 053 MF16 (tests only): returns after every block already queued on the worker
    /// queue ran, e.g. the converter release that `unload()` queues, and after the diagnostics of those blocks were written.
    public func drainWorkerForTesting() {
        worker.sync {}
        // With `mayRecordDiagnostics` every write asks on the main thread first.
        if mayRecordDiagnostics != nil, Thread.isMainThread {
            let asked = DispatchSemaphore(value: 0), end = Date(timeIntervalSinceNow: 5)
            DispatchQueue.main.async { asked.signal() }
            while asked.wait(timeout: .now()) == .timedOut, Date() < end {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
        }
        diagnostics.sync {}
    }

    /// Injectable timeout for deterministic idle-unload tests.
    public func setIdleUnloadTimeout(_ timeout: TimeInterval) {
        lock.withLock { idleUnloadTimeout = max(0, timeout) }
    }

    /// Schedules an idle CoreML unload (`dueToMemoryWarning: false`) after `timeout` seconds
    /// (default 25 s) if no controller attaches or decode starts before the timer fires.
    public func scheduleIdleUnload(after timeout: TimeInterval? = nil) {
        lock.withLock {
            idleUnloadWorkItem?.cancel()
            idleGeneration &+= 1
            let idleToken = idleGeneration
            let decodeGen = generation
            let delay = max(0, timeout ?? idleUnloadTimeout)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                autoreleasepool {
                    self.performIdleUnloadIfStillIdle(idleToken: idleToken, decodeGeneration: decodeGen)
                }
            }
            idleUnloadWorkItem = work
            worker.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Cancels any pending idle unload timer immediately (e.g. when a controller attaches or appears).
    public func cancelIdleUnload() {
        lock.withLock {
            cancelIdleUnloadLocked()
        }
    }

    /// Caller holds `lock`.
    private func cancelIdleUnloadLocked() {
        idleGeneration &+= 1
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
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
                activeVariantCode: loadedVariant?.telemetryCode ?? 0,
                updatedAt: Date().timeIntervalSince1970
            )
        }
    }

    /// Cancels any queued or in-flight conversion so stale results never overwrite newer input.
    @discardableResult
    public func cancelPending() -> UInt64 {
        lock.withLock {
            endAllWorkLocked()
            return generation
        }
    }

    /// Spec 065 Behavior 10: the field became a password field. Ends all work and forgets the keys, the touches and the
    /// answers of the last decodes; the model stays loaded. A decode on its way stores nothing: its number is old, and
    /// what it left in the converter is cleared after it on the same queue.
    public func forgetText() {
        lock.withLock {
            endAllWorkLocked()
            cached = nil
        }
        worker.async { [weak self] in self?.converter?.forgetLastKeys() }
    }

    /// The only way to the flight recorder and the telemetry. The main thread only answers; the files are written on
    /// `diagnostics`, so neither a key nor a decode waits for them. Both check for a password field once more right before they
    /// write.
    private func diagnose(_ write: @escaping @Sendable () -> Void) {
        guard !isSecureInputActive else { return }
        guard let mayRecordDiagnostics else { return diagnostics.async(execute: write) }
        DispatchQueue.main.async {
            guard !self.isSecureInputActive else { return }
            if MainActor.assumeIsolated({ mayRecordDiagnostics() }) { self.diagnostics.async(execute: write) }
        }
    }

    /// Caller holds `lock`.
    private func endAllWorkLocked() {
        generation &+= 1
        nextGeneration &+= 1
    }

    /// Called when starting a fresh composition after the previous one finished: allows lazy reload
    /// if a prior `didReceiveMemoryWarning()` released the model.
    public func clearMemoryWarningHoldForNextComposition() {
        let shouldPublish: Bool = lock.withLock {
            guard memoryWarningHold else { return false }
            memoryWarningHold = false
            if state == .memoryWarning {
                state = isModelBundledLocked ? .unloaded : .missingModel
            }
            return true
        }
        if shouldPublish { diagnose { self.publishTelemetry() } }
    }

    /// Updates status when user toggles Key2Text on/off in settings.
    public func setDisabledState(_ disabled: Bool) {
        let changed: Bool = lock.withLock {
            if disabled {
                endAllWorkLocked()
                cached = nil
                guard state != .disabled else { return false }
                state = .disabled
                return true
            } else if state == .disabled {
                state = isModelBundledLocked ? (modelLoaded ? .ready : .unloaded) : .missingModel
                return true
            }
            return false
        }
        if changed { diagnose { self.publishTelemetry() } }
    }

    /// Lazily preloads the CoreML model on the background queue (e.g. on the first keystroke of a
    /// composition) so it is warm by the time the user pauses or taps Return.
    public func prewarmIfNeeded() {
        let recorder = IOSMemoryFlightRecorder.shared
        let epoch = recorder.inputPreloadStarted()
        let (skipped, revision): (IOSInputPreloadOutcome?, UInt64) = lock.withLock {
            cancelIdleUnloadLocked()
            if modelLoaded { return (.alreadyLoaded, variantRevision) }
            if memoryWarningHold { return (.memWarn, variantRevision) }
            if !isModelBundledLocked { return (.missingModel, variantRevision) }
            if state == .loading { return (.loading, variantRevision) }
            state = .loading
            return (nil, variantRevision)
        }
        if let skipped {
            if let epoch { recorder.inputPreloadFinished(skipped, epoch: epoch) }
            return
        }
        // `ensureLoadedOnWorker` publishes `.loading`.
        worker.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let loaded = self.ensureLoadedOnWorker(expectedVariantRevision: revision) != nil
                guard let epoch else { return }
                let outcome: IOSInputPreloadOutcome = self.lock.withLock {
                    if self.memoryWarningHold { return .memWarn }
                    if loaded { return .loaded }
                    switch self.state {
                    case .missingModel: return .missingModel
                    case .fallback: return .error
                    default: return .superseded
                    }
                }
                self.diagnose { recorder.inputPreloadFinished(outcome, epoch: epoch) }
            }
        }
    }

    /// Runs Key2Text asynchronously with latest-wins cancellation.
    /// `completion` is invoked on the main queue ONLY if this request is still the latest generation.
    public func convertAsync(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        beamSize: Int,
        collectsCharacterMargins: Bool = false,
        completion: @escaping @Sendable (Result<IOSKey2TextConversion, Key2TextError>) -> Void
    ) {
        let clampedBeam = min(max(beamSize, 1), 2)
        guard !keys.isEmpty else { return }
        if keys.utf8.count > Key2TextFrame.maxKeysBytes {
            DispatchQueue.main.async { completion(.failure(.tooManyKeys(keys.utf8.count))) }
            return
        }

        let (token, hit, held): (UInt64, IOSKey2TextConversion?, Bool) = lock.withLock {
            cancelIdleUnloadLocked()
            generation &+= 1
            let token = generation
            if memoryWarningHold {
                return (token, nil, true)
            }
            if let cached,
               cached.keys == keys,
               cached.softKeys == softKeys,
               cached.beamSize >= clampedBeam,
               !collectsCharacterMargins || cached.collectsCharacterMargins {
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
            let outcome = autoreleasepool {
                self.runDecodeOnWorker(
                    keys: keys,
                    softKeys: softKeys,
                    beamSize: clampedBeam,
                    collectsCharacterMargins: collectsCharacterMargins,
                    generation: token
                )
            }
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
            cancelIdleUnloadLocked()
            generation &+= 1
            let token = generation
            if memoryWarningHold { return (token, nil, false) }
            if let cached,
               cached.keys == keys,
               cached.softKeys == softKeys,
               cached.beamSize >= clampedBeam {
                return (token, cached.result, false)
            }
            return (token, nil, isModelBundledLocked)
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
            autoreleasepool {
                if case let .success(conversion) = self.runDecodeOnWorker(
                    keys: keys,
                    softKeys: softKeys,
                    beamSize: clampedBeam,
                    generation: token
                ) {
                    box.set(conversion)
                }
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
        cancelIdleUnload()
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
            cancelIdleUnloadLocked()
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
            DispatchQueue.main.async {
                guard self.isLatest(token) else { return }
                completion(sentence, elapsedMs)
            }
            // After the reply: its `enter` asks the host, the diagnostics only read what it found.
            if sentence != nil { diagnose { IOSMemoryFlightRecorder.shared.decodeDidFinish() } }
        }
    }

    /// Spec 062 SP4: Key2Text over the whole `keys` (the committed prefix's keys and the keys still
    /// in the draft) with `forcedPrefix` fixed as the start of the sentence, Beam 1 or 2; latest
    /// wins. `completion` runs on the main queue with the continuations after the prefix, best first
    /// (nil on failure, cancellation, Secure Input or a memory-warning hold). A stale request never
    /// calls it.
    public func decodeWithForcedPrefixAsync(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        forcedPrefix: String,
        beamSize: Int,
        isSecureInput: Bool,
        completion: @escaping @Sendable ([String]?) -> Void
    ) {
        decodeWithForcedPrefixResultAsync(keys: keys, softKeys: softKeys, forcedPrefix: forcedPrefix, beamSize: beamSize,
                                          isSecureInput: isSecureInput, collectsCharacterMargins: false) { completion($0?.suffixes) }
    }

    public func decodeWithForcedPrefixResultAsync(
        keys: String, softKeys: [Key2TextSoftKey]?, forcedPrefix: String, beamSize: Int, isSecureInput: Bool,
        collectsCharacterMargins: Bool,
        completion: @escaping @Sendable (Key2TextForcedPrefixResult?) -> Void
    ) {
        guard !isSecureInput, !keys.isEmpty, !forcedPrefix.isEmpty,
              keys.utf8.count <= Key2TextFrame.maxKeysBytes else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let beam = min(max(beamSize, 1), 2)
        let (token, held): (UInt64, Bool) = lock.withLock {
            cancelIdleUnloadLocked()
            generation &+= 1
            return (generation, memoryWarningHold)
        }
        guard !held else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        worker.async { [weak self] in
            guard let self, self.isLatest(token), let converter = self.ensureLoadedOnWorker() else { return }
            let started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let result: Key2TextForcedPrefixResult? = autoreleasepool {
                try? converter.decodeWithForcedPrefix(
                    keys: keys,
                    softKeys: converter.supportsSoftKeyMix ? softKeys : nil,
                    forcedPrefixText: forcedPrefix,
                    beamSize: beam,
                    collectsCharacterMargins: collectsCharacterMargins,
                    shouldCancel: { [weak self] in
                        guard let self else { return true }
                        return !self.isLatest(token)
                    }
                )
            }
            let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - started) / 1e6
            lock.withLock {
                if self.generation == token, result != nil { self.lastLatencyMs = elapsedMs }
            }
            DispatchQueue.main.async {
                guard self.isLatest(token) else { return }
                completion(result)
            }
            // After the reply: its `enter` asks the host, the diagnostics only read what it found.
            if result != nil { diagnose { IOSMemoryFlightRecorder.shared.decodeDidFinish() } }
        }
    }

    /// Spec 068 NR16: how likely each character is to come next after `prefix` (empty at the start of a sentence), on
    /// the same serial queue as every other decode. Latest wins among these questions. `completion` runs on the main
    /// queue; nil: no answer (Secure Input, a memory-warning hold, no model, a failure). A replaced or cancelled
    /// question never calls it.
    public func nextCharactersAsync(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        prefix: String,
        isSecureInput: Bool,
        completion: @escaping @Sendable (Key2TextNextCharacters?) -> Void
    ) {
        let (token, mayRun): (UInt64, Bool) = lock.withLock {
            nextGeneration &+= 1
            let mayRun = !isSecureInput && !keys.isEmpty && keys.utf8.count <= Key2TextFrame.maxKeysBytes
                && !memoryWarningHold && state != .disabled && isModelBundledLocked
            if mayRun { cancelIdleUnloadLocked() }
            return (nextGeneration, mayRun)
        }
        func reply(_ next: Key2TextNextCharacters?) {
            DispatchQueue.main.async { [weak self] in
                guard self?.isLatestNext(token) == true else { return }
                completion(next)
            }
        }
        guard mayRun else { return reply(nil) }
        worker.async { [weak self] in
            guard let self, self.isLatestNext(token) else { return }
            guard let converter = self.ensureLoadedOnWorker() else { return reply(nil) }
            let next: Key2TextNextCharacters? = autoreleasepool {
                (try? converter.nextCharacters(
                    keys: keys,
                    softKeys: converter.supportsSoftKeyMix ? softKeys : nil,
                    forcedPrefixText: prefix,
                    shouldCancel: { [weak self] in self?.isLatestNext(token) != true }
                )) ?? nil
            }
            reply(next)
            // After the reply: its `enter` asks the host, the diagnostics only read what it found.
            if next != nil { diagnose { IOSMemoryFlightRecorder.shared.decodeDidFinish() } }
        }
    }

    /// Spec 068 NR16: the picker closed: its question needs no answer. Other work goes on.
    public func cancelNextCharacters() {
        lock.withLock { nextGeneration &+= 1 }
    }

    /// Spec 062 SP4: the Enter / punctuation commit wait with a hidden context: Beam 1 forced decode,
    /// bounded by `timeout`; nil when it times out (then cancelled), fails, or the model is held.
    public func decodeWithForcedPrefixSync(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        forcedPrefix: String,
        timeout: TimeInterval = 0.25
    ) -> [String]? {
        guard !keys.isEmpty, !forcedPrefix.isEmpty, keys.utf8.count <= Key2TextFrame.maxKeysBytes else { return nil }
        let (token, canRun): (UInt64, Bool) = lock.withLock {
            cancelIdleUnloadLocked()
            generation &+= 1
            return (generation, !memoryWarningHold && isModelBundledLocked)
        }
        guard canRun else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [String]?
            func set(_ v: [String]?) { lock.withLock { value = v } }
            func get() -> [String]? { lock.withLock { value } }
        }
        let box = Box()
        worker.async { [weak self] in
            defer { semaphore.signal() }
            guard let self, self.isLatest(token), let converter = self.ensureLoadedOnWorker() else { return }
            let result = autoreleasepool {
                try? converter.decodeWithForcedPrefix(
                    keys: keys, softKeys: converter.supportsSoftKeyMix ? softKeys : nil,
                    forcedPrefixText: forcedPrefix, beamSize: 1,
                    shouldCancel: { [weak self] in
                        guard let self else { return true }
                        return !self.isLatest(token)
                    })
            }
            if result != nil { diagnose { IOSMemoryFlightRecorder.shared.decodeDidFinish() } }
            box.set(result?.suffixes)
        }
        let waitNs = max(0, Int64((timeout * 1e9).rounded()))
        if semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: waitNs))) == .timedOut {
            _ = cancelPending()
            return nil
        }
        return box.get()
    }

    /// Immediately releases the loaded `CoreMLKey2TextNetwork` and frees malloc zones.
    /// Called from `UIInputViewController.didReceiveMemoryWarning()` and on disable.
    public func unload(dueToMemoryWarning: Bool = false) {
        lock.withLock {
            cancelIdleUnloadLocked()
            endAllWorkLocked()
            cached = nil
            modelLoaded = false
            softKeyMixSupported = false
            loadedVariant = nil
            lastSoftKeyCount = 0
            if dueToMemoryWarning {
                memoryWarningHold = true
                state = .memoryWarning
            } else if state != .disabled {
                state = isModelBundledLocked ? .unloaded : .missingModel
            }
        }
        worker.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                self.converter = nil
            }
            self.converterVariant = nil
            malloc_zone_pressure_relief(nil, 0)
            diagnose {
                self.publishTelemetry()
                IOSMemoryFlightRecorder.shared.record(.modelUnload)
            }
        }
    }

    /// Executes an idle unload on `worker` ONLY if neither `idleGeneration` nor `generation`
    /// changed since scheduling (zero race with attach/prewarm/in-flight decode).
    private func performIdleUnloadIfStillIdle(idleToken: UInt64, decodeGeneration: UInt64) {
        let shouldRelease: Bool = lock.withLock {
            guard idleGeneration == idleToken, generation == decodeGeneration else { return false }
            idleUnloadWorkItem = nil
            guard modelLoaded || converter != nil else { return false }
            endAllWorkLocked()
            cached = nil
            modelLoaded = false
            softKeyMixSupported = false
            loadedVariant = nil
            lastSoftKeyCount = 0
            if state != .disabled && state != .memoryWarning {
                state = isModelBundledLocked ? .unloaded : .missingModel
            }
            return true
        }
        guard shouldRelease else { return }
        autoreleasepool {
            converter = nil
        }
        converterVariant = nil
        malloc_zone_pressure_relief(nil, 0)
        diagnose {
            self.publishTelemetry()
            IOSMemoryFlightRecorder.shared.record(.modelUnload)
        }
    }

    /// Spec 054 Behavior 2: drops the resident converter and returns its pages before a load.
    private func releaseConverterOnWorker() {
        guard converter != nil else { return }
        autoreleasepool {
            converter = nil
        }
        converterVariant = nil
        malloc_zone_pressure_relief(nil, 0)
        diagnose { IOSMemoryFlightRecorder.shared.record(.modelUnload) }
    }

    // MARK: - Worker Internals

    private func isLatest(_ token: UInt64) -> Bool {
        lock.withLock { generation == token }
    }

    private func isLatestNext(_ token: UInt64) -> Bool {
        lock.withLock { nextGeneration == token }
    }

    private func ensureLoadedOnWorker(expectedVariantRevision: UInt64? = nil) -> Key2TextConverter? {
        let selection = lock.withLock {
            (variant: selectedVariant, directory: selectedVariant.flatMap { modelDirectories[$0] }, revision: variantRevision)
        }
        // Work queued before a switch can reach this point before the switch's release runs.
        guard releasedVariantRevision == selection.revision,
              expectedVariantRevision == nil || expectedVariantRevision == selection.revision else { return nil }
        if let converter, converterVariant == selection.variant { return converter }
        // Spec 054 Behavior 2: a converter of another variant goes before the new one loads.
        releaseConverterOnWorker()
        guard let directory = selection.directory, Key2TextModelFiles.missing(in: directory).isEmpty else {
            lock.withLock {
                guard variantRevision == selection.revision else { return }
                modelLoaded = false
                softKeyMixSupported = false
                loadedVariant = nil
                state = .missingModel
            }
            diagnose { self.publishTelemetry() }
            return nil
        }

        let mayLoad = lock.withLock {
            guard variantRevision == selection.revision, !memoryWarningHold else { return false }
            if state != .memoryWarning { state = .loading }
            return true
        }
        guard mayLoad else { return nil }
        diagnose { self.publishTelemetry() }

        do {
            let loaded = try autoreleasepool {
                try converterLoader(directory, computeUnits)
            }
            let loadCancelled: Bool = lock.withLock {
                // A memory warning or a variant switch during the load discards the result.
                if memoryWarningHold || variantRevision != selection.revision {
                    modelLoaded = false
                    softKeyMixSupported = false
                    loadedVariant = nil
                    return true
                }
                modelLoaded = true
                softKeyMixSupported = loaded.supportsSoftKeyMix
                loadedVariant = selection.variant
                state = .ready
                return false
            }
            if loadCancelled {
                malloc_zone_pressure_relief(nil, 0)
                diagnose { self.publishTelemetry() }
                return nil
            }
            converter = loaded
            converterVariant = selection.variant
            diagnose {
                self.publishTelemetry()
                IOSMemoryFlightRecorder.shared.record(.modelLoad)
            }
            return loaded
        } catch {
            lock.withLock {
                guard variantRevision == selection.revision, !memoryWarningHold else { return }
                modelLoaded = false
                softKeyMixSupported = false
                loadedVariant = nil
                state = .fallback
            }
            diagnose { self.publishTelemetry() }
            return nil
        }
    }

    private func runDecodeOnWorker(
        keys: String,
        softKeys: [Key2TextSoftKey]?,
        beamSize: Int,
        collectsCharacterMargins: Bool = false,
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
                collectsCharacterMargins: collectsCharacterMargins
            )
            let candidates = try autoreleasepool {
                try activeConverter.convertTopK(
                    keys,
                    softKeys: effectiveSoftKeys,
                    options: options,
                    shouldCancel: { [weak self] in
                        guard let self else { return true }
                        return !self.isLatest(token)
                    }
                )
            }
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
                        collectsCharacterMargins: collectsCharacterMargins,
                        result: result
                    )
                    self.state = .ready
                    self.lastLatencyMs = elapsedMs
                    self.lastBeamSize = beamSize
                    self.lastCandidateCount = candidates.count
                    self.lastSoftKeyCount = sentSoftKeyCount
                }
            }
            diagnose {
                self.publishTelemetry(isDecodeUpdate: true)
                IOSMemoryFlightRecorder.shared.decodeDidFinish()
            }
            return .success(result)
        } catch let error as Key2TextError {
            if error != .cancelled {
                lock.withLock {
                    if state != .memoryWarning, error == .inferenceFailed || error == .badModelFiles {
                        state = .fallback
                    }
                }
                diagnose { self.publishTelemetry() }
            }
            return .failure(error)
        } catch {
            lock.withLock {
                if state != .memoryWarning { state = .fallback }
            }
            diagnose { self.publishTelemetry() }
            return .failure(.inferenceFailed)
        }
    }

    /// Persists telemetry to App Group `UserDefaults` ONLY on meaningful state transitions
    /// (loaded / unloaded / variant / fallback / memory warning / disabled) in normal user mode,
    /// or on every decode when `developerModeEnabled` is on — avoiding 9 UserDefaults writes per decode.
    /// Spec 058 SB27: `true` suppresses every telemetry write; `false` writes any state change held meanwhile.
    /// The change to `true` waits for a write in progress, so once it returns no further write starts. Every key asks for the
    /// value it already has: that waits for nothing.
    public func setSecureInputActive(_ secure: Bool) {
        let changed: Bool = lock.withLock {
            defer { secureInputActive = secure }
            return secureInputActive != secure
        }
        guard changed else { return }
        if secure { telemetryGate.withLock {} } else { diagnose { self.publishTelemetry() } }
    }

    private var isSecureInputActive: Bool { lock.withLock { secureInputActive } }
    /// Spec 058 SB27: the current telemetry silence flag (tests).
    public var isSecureInputActiveForTesting: Bool { isSecureInputActive }

    private func publishTelemetry(isDecodeUpdate: Bool = false) {
        guard let settings, !isSecureInputActive else { return }
        let (key, stateChanged): (PersistedTelemetryKey, Bool) = lock.withLock {
            let current = PersistedTelemetryKey(
                state: state,
                activeVariantCode: loadedVariant?.telemetryCode ?? 0,
                supportsSoftKeyMix: softKeyMixSupported
            )
            return (current, current != lastPersistedTelemetryKey)
        }
        if !stateChanged {
            guard isDecodeUpdate, settings.developerModeEnabled else { return }
        }
        let snapshot = currentTelemetry()
        beforeTelemetryWriteForTesting?()
        telemetryGate.withLock {
            // Checked again with the write: the field can change after the snapshot was read. A change after this check waits
            // for the gate, so the write is over when `setSecureInputActive` returns.
            let mayWrite: Bool = lock.withLock {
                guard !secureInputActive else { return false }
                lastPersistedTelemetryKey = key
                telemetryWriteCount += 1
                return true
            }
            guard mayWrite else { return }
            duringTelemetryWriteForTesting?()
            settings.writeTelemetry(snapshot)
        }
    }
}
