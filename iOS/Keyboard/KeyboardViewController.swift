import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoVoiceIPC
import UIKit

/// The keyboard extension (Spec 009, Spec 037, Item #136 Key2Text v2.0 + Gboard Taiwan Zhuyin):
/// hosts the SwiftUI keyboard, talks to the host app's text field through `UITextDocumentProxy`,
/// runs in-process Key2Text v2.0 CoreML with strict memory/privacy guards, and forwards voice
/// events to `KeyboardVoiceController`.
/// It never reads the text field's identity (OD8) and uses no private API (OD16).
final class KeyboardViewController: UIInputViewController {
    private var model: KeyboardModel?
    private var statusTimer: Timer?
    private let notifier = DarwinNotifier()

    override func viewDidLoad() {
        super.viewDidLoad()
        let model = KeyboardModel(controller: self, notifier: notifier)
        self.model = model
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: self))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        // Exact Gboard Taiwan Zhuyin compact height (270 pt, priority 999).
        let height = view.heightAnchor.constraint(equalToConstant: GboardKeyboardMetrics.height)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            height,
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        // Behavior 6: the callback is ignored while the keyboard is hidden (KeyboardVoiceController).
        notifier.observe(.resultReady) { [weak self] in self?.model?.resultReady() }
        notifier.observe(.previewUpdated) { [weak self] in self?.model?.previewUpdated() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model?.appeared()
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.refreshStatus() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        statusTimer?.invalidate()
        statusTimer = nil
        model?.disappeared()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        model?.hostChanged()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        model?.handleMemoryWarning()
    }

    /// IV41: what each responder above this controller is.
    func responderKinds() -> [ResponderKind] {
        responders().map { $0 is UIApplication ? .application : $0 is UIScene ? .scene : .other }
    }

    /// Behavior 4: `UIApplication` with an `NSDictionary`, else `UIScene` with nil options
    /// (`UIScene` takes `UISceneOpenExternalURLOptions`, so a dictionary crashes; Stage 0 report 4.3).
    func open(_ route: OpenRoute, _ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        let target: UIResponder?
        let options: AnyObject?
        switch route {
        case .application: target = responders().first { $0 is UIApplication }; options = NSDictionary()
        case .scene: target = responders().first { $0 is UIScene }; options = nil
        case .none: return
        }
        guard let target, target.responds(to: selector) else { return }
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, AnyObject?, (@convention(block) (Bool) -> Void)?) -> Void
        let function = unsafeBitCast(target.method(for: selector), to: OpenURL.self)
        function(target, selector, url as NSURL, options, nil)
    }

    private func responders() -> [UIResponder] {
        var chain: [UIResponder] = []
        var next: UIResponder? = self
        while let responder = next {
            chain.append(responder)
            next = responder.next
        }
        return chain
    }
}

/// `UITextDocumentProxy` as Taipo's `TextTarget`.
final class ProxyTarget: TextTarget {
    private let proxy: () -> UITextDocumentProxy
    var onWillMutate: (() -> Void)?
    var onDidMutate: (() -> Void)?

    init(proxy: @escaping () -> UITextDocumentProxy) { self.proxy = proxy }

    private func performMutation(_ body: (UITextDocumentProxy) -> Void) {
        onWillMutate?()
        defer { onDidMutate?() }
        body(proxy())
    }

    func insert(_ string: String) {
        performMutation { $0.insertText(string) }
    }
    func setMarked(_ string: String) {
        performMutation {
            $0.setMarkedText(string, selectedRange: NSRange(location: (string as NSString).length, length: 0))
        }
    }
    func unmark() {
        performMutation { $0.unmarkText() }
    }
    func deleteBackward() {
        performMutation { $0.deleteBackward() }
    }
    func moveCursor(by offset: Int) {
        performMutation { $0.adjustTextPosition(byCharacterOffset: offset) }
    }
}

enum KeyboardPage: Equatable {
    case zhuyin
    case english
    case symbols1
    case symbols2
}

enum ShiftState: Equatable {
    case off
    case once
    case capsLock
}

@MainActor
final class KeyboardModel: ObservableObject {
    /// IV6: iOS rebuilds this view controller on return in the same process; memory outlives it.
    static let voiceMemory = KeyboardVoiceMemory()
    /// Shared per-process Key2Text v2.0 CoreML engine so VC rebuilds never load duplicate models.
    static let key2TextEngine = IOSKey2TextEngine()
    /// Shared per-process lexicon & spatial-LM touch resolver so VC rebuilds never parse TSVs twice.
    private static var cachedLexicon: Lexicon?
    private static var cachedTouchResolver: InvisibleTouchResolver?

    @Published private(set) var candidates: [String] = []
    @Published private(set) var isComposing = false
    @Published private(set) var status = ""
    @Published private(set) var banner: KeyboardVoiceBanner = .none
    /// Owner decision I: the voice key shows 「停」 while a recording is live.
    @Published private(set) var recordingLive = false
    /// Typeless-style live voice panel state streamed via transient `preview.json`.
    @Published private(set) var voicePreviewText: String = ""
    @Published private(set) var voiceAudioLevel: Double = 0
    @Published private(set) var voiceElapsedSeconds: Int = 0
    @Published var activePage: KeyboardPage = .zhuyin
    @Published var shiftState: ShiftState = .off
    /// Keycap legend A/B mode: default `.staticDualColor` (zero flicker) or `.dynamicAutoSwap` (Scheme B).
    @Published private(set) var keycapLegendMode: IOSKeycapLegendMode = .staticDualColor
    /// Spatial-LM invisible bilingual touch-target resizing toggle (defaults to `true`).
    @Published private(set) var invisibleTouchEnabled: Bool = true
    /// Tier 1 online two-thumb EWMA grip-offset calibration toggle (defaults to `true`).
    @Published private(set) var gripCalibrationEnabled: Bool = true
    /// Mirrors `IOSKey2TextSettings.homingHapticsEnabled` (F ㄑ / J ㄨ bump + keycap ridge).
    @Published private(set) var homingHapticsEnabled: Bool = true
    /// Scheme A+B visual-lead state on the Zhuyin mixed-input board (never interrupts Key2Text v2.0).
    @Published private(set) var keycapVisualLead: KeycapVisualLead = .zhuyin
    @Published private(set) var isEnglishLeadManual = false
    @Published private(set) var isSecureInput = false
    @Published var showTelemetryPill = false
    /// Spec 050 Behavior 10: the telemetry pill is reachable only in Developer Mode (default off).
    @Published private(set) var developerModeEnabled = false
    @Published private(set) var engineState: IOSKey2TextEngineState = .unloaded
    @Published private(set) var lastLatencyMs: Double = 0
    @Published private(set) var lastFootprintMiB: Double = 0
    @Published private(set) var supportsSoftKeyMix: Bool = false
    @Published private(set) var bundledSupportsSoftKeyMix: Bool = false
    @Published private(set) var lastSoftKeyCount: Int = 0
    @Published private(set) var key2TextEnabled: Bool = true
    /// Developer Mode A/B switch: `false` sends discrete top-1 keys while Key2Text stays active.
    @Published private(set) var softKeyMixEnabled: Bool = true
    @Published private(set) var beamSize: Int = 1
    /// Spec 051: the segment-tap correction panel (Scheme B).
    @Published private(set) var isSegmentEditing = false
    @Published private(set) var segmentChips: [String] = []
    @Published private(set) var selectedSegmentIndex = 0
    @Published private(set) var replacementChips: [String] = []
    @Published private(set) var segmentEditText = ""

    private weak var controller: KeyboardViewController?
    private var bridge: KeyboardBridge?
    private let target: ProxyTarget
    private var pauseWork: DispatchWorkItem?
    private var voice: KeyboardVoiceController!
    private let key2TextSettings = IOSKey2TextSettings()
    private var lastShiftTapTime: TimeInterval = 0
    private var pageBeforeSecureInput: KeyboardPage?
    private var lightHaptic: UIImpactFeedbackGenerator?
    /// Crisp homing-bump generator for F (ㄑ) / J (ㄨ), kept prepared to avoid Taptic latency.
    private var rigidHaptic: UIImpactFeedbackGenerator?
    /// Spec 051 Behavior 11: one tick per segment crossed while scrubbing the segment strip.
    private var selectionHaptic: UISelectionFeedbackGenerator?
    /// Transient in-memory trailing ASCII letters typed on the 26-key English board for
    /// zero-IPC `InvisibleTouchResolver` (.englishOnly) context. Cleared on delimiter/page/host change
    /// and never populated or used in Secure Input.
    private var englishTypingPrefix = ""
    /// Tier 1 online two-thumb EWMA grip-offset calibrator (numeric floats only, zero user text).
    private var touchCalibrator = TouchOffsetCalibrator()
    /// 1:1 synchronized layout-agnostic Top-3 soft key buffer for SoftKeyMix Key2Text models.
    private var spatialTouchBuffer = SpatialTouchBuffer()
    /// Suppresses self-triggered `textDidChange -> hostChanged()` callbacks caused by our own proxy writes.
    private var hostChangeGuard = HostTextChangeGuard()
    private let segmentEdit = SegmentEditController()
    private var segmentLexicon: SegmentCorrectionLexicon?
    /// Spec 051 Behavior 12: the keys (and soft keys) of the Key2Text sentence the panel opened on;
    /// `nil` when the composition is not one whole Key2Text sentence or Key2Text is off.
    private var segmentRedecodeInput: (keys: String, softKeys: [Key2TextSoftKey]?)?
    private var unpersistedCalibrationUpdates = 0
    private var knownCalibrationResetGeneration = 0
    /// Keystroke-driven settings refresh (at most once per 0.35 s) for instant Host App toggles.
    private var settingsReloadThrottle = IOSSettingsReloadThrottle()
    private var voiceRecordingStartedAt: Date?
    private static let calibrationPersistStride = 5

    init(controller: KeyboardViewController, notifier: DarwinNotifier) {
        self.controller = controller
        target = ProxyTarget(proxy: { [unowned controller] in controller.textDocumentProxy })
        bundledSupportsSoftKeyMix = IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix()
        knownCalibrationResetGeneration = key2TextSettings.gripCalibrationResetGeneration
        touchCalibrator = TouchOffsetCalibrator(snapshot: key2TextSettings.readGripCalibrationSnapshot())
        reloadSettings()
        target.onWillMutate = { [weak self] in
            MainActor.assumeIsolated {
                self?.hostChangeGuard.beginSelfMutation(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        target.onDidMutate = { [weak self] in
            MainActor.assumeIsolated {
                self?.hostChangeGuard.endSelfMutation(
                    now: ProcessInfo.processInfo.systemUptime,
                    buffer: self?.bridge?.session.buffer ?? ""
                )
            }
        }
        do {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let lexicon: Lexicon
            if let cached = Self.cachedLexicon {
                lexicon = cached
            } else {
                lexicon = try Lexicon.bundled()
                Self.cachedLexicon = lexicon
            }
            if Self.cachedTouchResolver == nil {
                Self.cachedTouchResolver = InvisibleTouchResolver(lexicon: lexicon)
            }
            let decoder = try Decoder(lexicon: lexicon,
                                      userDictionaryURL: support.appendingPathComponent("Taipo/user.json"))
            // OD6: the iOS keyboard does not learn; Secure Input red line disables Key2Text & learning.
            let session = CompositionSession(
                decoder: decoder,
                isLearningEnabled: { false },
                wholeSentenceKey2Text: { [weak self] in
                    MainActor.assumeIsolated { self?.isKey2TextActive ?? false }
                },
                isSecureInput: { [weak self] in
                    MainActor.assumeIsolated { self?.isSecureInput ?? false }
                }
            )
            bridge = KeyboardBridge(session: session, target: target)
            segmentLexicon = decoder
        } catch {
            status = "詞庫載入失敗"
        }
        let voiceSettings = VoiceSettings(defaults: IOSAppGroup.defaults)
        voice = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { [unowned controller] in controller.hasFullAccess },
            store: {
                FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
                    .map { VoiceStore(container: DirectoryContainer(url: $0.appendingPathComponent("voice"))) }
            },
            s2Enabled: { voiceSettings.s2Enabled },
            now: { Date().timeIntervalSince1970 },
            newSessionID: { UUID().uuidString },
            responders: { [unowned controller] in controller.responderKinds() },
            open: { [unowned controller] route, url in controller.open(route, url) },
            notifier: notifier,
            insert: { [weak self] text in self?.target.insert(text) },
            commitComposition: { [weak self] in
                self?.exitSegmentEditIfNeeded()
                self?.finishKey2TextBeforeCommitIfNeeded(for: .enter)
                self?.bridge?.commitComposition()
                self?.spatialTouchBuffer.clear()
                self?.update()
            }),
            memory: KeyboardModel.voiceMemory)
        syncSecureInputState()
        syncTelemetry()
    }

    /// True when the Typeless-style in-keyboard live voice panel should replace the key grid.
    /// Secure Input red line: never show the voice panel inside password fields.
    var isVoicePanelActive: Bool {
        !isSecureInput && (recordingLive || banner == .recording || banner == .recognizing)
    }

    /// True when Key2Text v2.0 whole-sentence mode is allowed to run for the current input.
    var isKey2TextActive: Bool {
        key2TextEnabled
            && !isSecureInput
            && activePage == .zhuyin
            && Self.key2TextEngine.isModelBundled
            && !Self.key2TextEngine.isHeldByMemoryWarning
    }

    /// True when a SoftKeyMix-capable Key2Text encoder is loaded and active for the current composition.
    /// In this mode, `InvisibleTouchResolver` single-syllable prior rewriting is bypassed so
    /// Key2Text receives the calibrated geometric nearest key paired 1:1 with its Top-3 soft key.
    var isSoftKeyMixActive: Bool {
        isKey2TextActive && softKeyMixEnabled && Self.key2TextEngine.supportsSoftKeyMix
    }

    /// True when UI labels should reflect Key2Text v3 soft-key mode (confirmed load or bundled config).
    /// Runtime soft-key dispatch still strictly uses `isSoftKeyMixActive` (confirmed load only).
    var isSoftKeyV3UI: Bool {
        supportsSoftKeyMix || bundledSupportsSoftKeyMix
    }

    var telemetryCompactText: String {
        let mb = lastFootprintMiB > 0 ? lastFootprintMiB : iosPhysFootprintMiB()
        let versionTag = isSoftKeyV3UI ? "v3" : "v2"
        if !key2TextEnabled {
            return String(format: "規則 · %.0fMB", mb)
        }
        switch engineState {
        case .ready where lastLatencyMs > 0 && supportsSoftKeyMix:
            return String(format: "%.0fms · %.0fMB · B%d · 軟%d", lastLatencyMs, mb, beamSize, lastSoftKeyCount)
        case .ready where lastLatencyMs > 0:
            return String(format: "%.0fms · %.0fMB · B%d", lastLatencyMs, mb, beamSize)
        case .ready:
            return String(format: "%@就緒 · %.0fMB", versionTag, mb)
        case .loading:
            return "載入中…"
        case .memoryWarning:
            return String(format: "備援 · %.0fMB", mb)
        case .missingModel:
            return "規則備援"
        case .unloaded:
            return String(format: "%@待命 · %.0fMB", versionTag, mb)
        case .fallback, .disabled:
            return String(format: "規則 · %.0fMB", mb)
        }
    }

    // MARK: - Key Input

    /// Resolves a coordinate touch `(x, y)` on the 4-row Zhuyin grid using Tier 1 grip-offset
    /// compensation followed by either:
    /// - SoftKeyMix mode (`isSoftKeyMixActive`): calibrated geometric nearest key + layout-agnostic
    ///   Top-3 `Key2TextSoftKey` (bypassing `InvisibleTouchResolver` prior rewrite to prevent double override).
    /// - Discrete v2.0 mode (`!isSoftKeyMixActive`): existing `InvisibleTouchResolver` unchanged.
    /// Both adaptations are strictly bypassed in Secure Input.
    func resolveZhuyinTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        syncSecureInputState()
        guard let resolved = SpatialTouchNormalizer.resolveZhuyinTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: bridge?.session.buffer ?? "",
            calibrator: touchCalibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: Self.cachedTouchResolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            supportsSoftKeyMix: isSoftKeyMixActive,
            isSecureInput: isSecureInput
        ) else {
            return nil
        }

        return attachCalibrationObservation(
            to: resolved,
            rawX: x,
            rawY: y,
            keys: keys,
            keyboardWidth: keyboardWidth
        )
    }

    /// Commits a resolved Zhuyin grid touch and updates grip calibration + numeric-only rescue counter.
    func commitResolvedZhuyinTouch(_ resolution: TouchResolution) {
        recordCalibrationTap(resolution.tapObservation)
        if resolution.wasAdapted && invisibleTouchEnabled && !isSecureInput {
            key2TextSettings.incrementInvisibleTouchRescueCount()
        }
        let softKey = (isSoftKeyMixActive && !isSecureInput) ? resolution.softKey : nil
        press(.char(resolution.key), softKey: softKey)
    }

    /// Resolves a coordinate touch `(x, y)` on the 4-row English + Number Row QWERTY grid using
    /// Tier 1 grip-offset compensation followed by English-only Spatial-LM border rescue (bypassed
    /// in Secure Input or when disabled). Standalone English page inserts directly into the host
    /// text field without Key2Text composition, so `supportsSoftKeyMix` stays `false` here while
    /// mixed English typed on the Zhuyin board feeds `Key2TextSoftKey` directly into Key2Text.
    func resolveEnglishTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        syncSecureInputState()
        let bypassAdaptation = isSecureInput || !invisibleTouchEnabled
        guard let resolved = SpatialTouchNormalizer.resolveEnglishTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: bypassAdaptation ? "" : englishTypingPrefix,
            calibrator: touchCalibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: Self.cachedTouchResolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            supportsSoftKeyMix: false,
            isSecureInput: isSecureInput
        ) else {
            return nil
        }

        return attachCalibrationObservation(
            to: resolved,
            rawX: x,
            rawY: y,
            keys: keys,
            keyboardWidth: keyboardWidth
        )
    }

    /// Commits a resolved 26-key English QWERTY touch with Shift/CapsLock casing, grip calibration,
    /// and numeric-only rescue counter.
    func commitResolvedEnglishTouch(_ resolution: TouchResolution) {
        recordCalibrationTap(resolution.tapObservation)
        if resolution.wasAdapted && invisibleTouchEnabled && !isSecureInput {
            key2TextSettings.incrementInvisibleTouchRescueCount()
        }
        let text = shiftState != .off
            ? String(resolution.key).uppercased()
            : String(resolution.key)
        insertDirect(text, resetOneShotShift: true)
    }

    func press(_ key: Key, softKey: Key2TextSoftKey? = nil) {
        exitSegmentEditIfNeeded()
        reloadSettingsIfStale()
        if case .char(let ch) = key {
            triggerHaptic(for: ch)
        } else {
            triggerHaptic()
        }
        syncSecureInputState()

        switch key {
        case .backspace:
            touchCalibrator.cancelPendingTap()
        case .space:
            confirmPendingCalibrationTap(forcePersist: false)
        case .enter, .punctuation:
            confirmPendingCalibrationTap(forcePersist: true)
        default:
            break
        }

        // Secure Input red line: pure ASCII direct pass-through, never Key2Text, soft keys, or composition.
        if isSecureInput {
            touchCalibrator.cancelPendingTap()
            spatialTouchBuffer.clear()
            directPassThrough(key)
            return
        }

        guard let bridge else {
            spatialTouchBuffer.clear()
            directPassThrough(key)
            return
        }

        let bufferBefore = bridge.session.buffer
        let wasEmpty = bufferBefore.isEmpty
        if wasEmpty {
            Self.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }

        // Bounded synchronous commit-wait on Enter / punctuation when Key2Text hasn't converted yet.
        finishKey2TextBeforeCommitIfNeeded(for: key)

        bridge.press(key)
        spatialTouchBuffer.reconcile(
            previousBuffer: bufferBefore,
            currentBuffer: bridge.session.buffer,
            appendedSoftKey: isSoftKeyMixActive ? softKey : nil,
            isSecureInput: isSecureInput
        )
        update()

        if bridge.session.buffer.isEmpty {
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            if key != .backspace {
                persistCalibrationSnapshotIfNeeded(force: true)
            }
            return
        }

        // Warm CoreML lazily on the first keystroke of a composition while the user keeps typing.
        if wasEmpty, isKey2TextActive {
            Self.key2TextEngine.prewarmIfNeeded()
        }

        schedulePauseConversion()
    }

    func pressPunctuation(_ char: Character) {
        exitSegmentEditIfNeeded()
        syncSecureInputState()
        if isSecureInput || activePage != .zhuyin {
            // Only the direct-insert branch fires here; `press(.punctuation)` fires its own haptic.
            triggerHaptic()
            confirmPendingCalibrationTap(forcePersist: true)
            if isComposing {
                finishKey2TextBeforeCommitIfNeeded(for: .enter)
                bridge?.commitComposition()
                spatialTouchBuffer.clear()
                update()
            }
            target.insert(String(char))
            return
        }
        press(.punctuation(char))
    }

    /// Direct character insertion for English QWERTY and Numbers/Symbols sub-layouts.
    func insertDirect(_ text: String, resetOneShotShift: Bool = false) {
        exitSegmentEditIfNeeded()
        reloadSettingsIfStale()
        // Homing bumps only exist on letter pages; Numbers/Symbols keep the standard click.
        let isLetterPage = activePage == .english || activePage == .zhuyin
        triggerHaptic(for: isLetterPage && text.count == 1 ? text.first : nil)
        syncSecureInputState()
        if isComposing {
            finishKey2TextBeforeCommitIfNeeded(for: .enter)
            bridge?.commitComposition()
            spatialTouchBuffer.clear()
            update()
        }
        target.insert(text)
        if !isSecureInput, activePage == .english, text.count == 1, let ch = text.first, ch.isASCII, ch.isLetter {
            englishTypingPrefix.append(ch.lowercased())
            if englishTypingPrefix.count > 24 {
                englishTypingPrefix.removeFirst(englishTypingPrefix.count - 24)
            }
        } else {
            englishTypingPrefix = ""
        }
        if resetOneShotShift, shiftState == .once {
            shiftState = .off
        }
    }

    func pressDirectBackspace() {
        exitSegmentEditIfNeeded()
        triggerHaptic()
        touchCalibrator.cancelPendingTap()
        if isComposing {
            press(.backspace)
        } else {
            target.deleteBackward()
            if !englishTypingPrefix.isEmpty {
                englishTypingPrefix.removeLast()
            }
        }
    }

    func pressDirectSpace() {
        exitSegmentEditIfNeeded()
        triggerHaptic()
        englishTypingPrefix = ""
        if activePage == .zhuyin && !isSecureInput {
            press(.space)
        } else {
            confirmPendingCalibrationTap(forcePersist: false)
            if isComposing {
                finishKey2TextBeforeCommitIfNeeded(for: .enter)
                bridge?.commitComposition()
                spatialTouchBuffer.clear()
                update()
            }
            target.insert(" ")
        }
    }

    func pressDirectReturn() {
        exitSegmentEditIfNeeded()
        triggerHaptic()
        englishTypingPrefix = ""
        if activePage == .zhuyin && !isSecureInput {
            press(.enter)
        } else {
            confirmPendingCalibrationTap(forcePersist: true)
            if isComposing {
                finishKey2TextBeforeCommitIfNeeded(for: .enter)
                bridge?.commitComposition()
                spatialTouchBuffer.clear()
                update()
            }
            target.insert("\n")
        }
    }

    func tap(_ index: Int) {
        exitSegmentEditIfNeeded()
        triggerHaptic()
        confirmPendingCalibrationTap(forcePersist: true)
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        bridge?.tapCandidate(index)
        spatialTouchBuffer.trimLeading(toBuffer: bridge?.session.buffer ?? "", isSecureInput: isSecureInput)
        update()
    }

    /// Gboard spacebar horizontal drag cursor glide.
    func glideCursor(by offset: Int) {
        guard offset != 0 else { return }
        exitSegmentEditIfNeeded()
        englishTypingPrefix = ""
        if isComposing, activePage == .zhuyin, !isSecureInput {
            let key: Key = offset < 0 ? .left : .right
            for _ in 0 ..< abs(offset) {
                bridge?.press(key)
            }
            update()
        } else {
            target.moveCursor(by: offset)
        }
    }

    /// Spec 051 Behavior 10: a candidate tap resolved against the list the finger started on.
    func tapCandidate(snapshotIndex: Int, text: String) {
        switch CandidateTapResolver.resolve(tappedText: text, snapshotIndex: snapshotIndex, current: candidates) {
        case let .index(index):
            tap(index)
        case let .literal(literal):
            guard let session = bridge?.session,
                  let text = CandidateTapResolver.literalCommitText(
                      shown: session.markedText,
                      currentTail: session.currentDisplayCandidates.indices.contains(session.currentIndex)
                          ? session.currentDisplayCandidates[session.currentIndex] : session.markedText,
                      tapped: literal
                  ) else { return }
            triggerHaptic()
            confirmPendingCalibrationTap(forcePersist: true)
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            bridge?.commitEdited(text)
            spatialTouchBuffer.clear()
            update()
        case .ignore:
            break
        }
    }

    // MARK: - Spec 051 Segment-Tap Correction Panel (Scheme B)

    /// `改字` shows only with a composition, outside Secure Input and the voice panel.
    var canBeginSegmentEdit: Bool {
        isComposing && !isSecureInput && !isVoicePanelActive && bridge != nil
    }

    func beginSegmentEdit() {
        syncSecureInputState()
        guard canBeginSegmentEdit, let bridge else { return }
        triggerHaptic()
        confirmPendingCalibrationTap(forcePersist: true)
        finishKey2TextBeforeCommitIfNeeded(for: .enter)
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        update()
        guard segmentEdit.begin(
            snapshot: bridge.session.segmentEditSnapshot(),
            isSecureInput: isSecureInput,
            lexicon: segmentLexicon
        ) else { return }
        segmentRedecodeInput = nil
        if isKey2TextActive, !isSecureInput, let keys = bridge.session.key2TextKeysForWholeComposition {
            let softKeys = isSoftKeyMixActive
                ? spatialTouchBuffer.softKeys(forKey2TextInput: keys, isSecureInput: isSecureInput)
                : nil
            segmentRedecodeInput = (keys, softKeys)
            Self.key2TextEngine.prepareForcedPrefix(keys: keys, softKeys: softKeys, isSecureInput: isSecureInput)
        }
        // Behavior 5: write the composition again so the host shows it while the panel is open,
        // even when the host dropped its marked text since our last write.
        bridge.reassertMarked()
        syncSegmentEdit()
        prepareSelectionHaptic()
    }

    /// Spec 051 Behavior 11: the finger scrubbed onto another segment chip.
    func scrubSegment(snapshotIndex: Int, text: String) {
        guard segmentEdit.isActive,
              case let .index(index) = CandidateTapResolver.resolve(tappedText: text, snapshotIndex: snapshotIndex,
                                                                    current: segmentChips),
              index != segmentEdit.selectedIndex else { return }
        segmentEdit.select(index)
        syncSegmentEdit()
        if key2TextSettings.hapticsEnabled {
            let generator = selectionHaptic ?? UISelectionFeedbackGenerator()
            selectionHaptic = generator
            generator.selectionChanged()
            generator.prepare()
        }
    }

    private func prepareSelectionHaptic() {
        guard key2TextSettings.hapticsEnabled else { return }
        let generator = selectionHaptic ?? UISelectionFeedbackGenerator()
        selectionHaptic = generator
        generator.prepare()
    }

    /// Panel chip taps resolve by index and text, so a second thumb changing the list never redirects them.
    func selectSegment(snapshotIndex: Int, text: String) {
        guard segmentEdit.isActive,
              case let .index(index) = CandidateTapResolver.resolve(tappedText: text, snapshotIndex: snapshotIndex,
                                                                    current: segmentChips) else { return }
        triggerHaptic()
        segmentEdit.select(index)
        syncSegmentEdit()
    }

    func applySegmentReplacement(snapshotIndex: Int, text: String) {
        guard case let .index(index) = CandidateTapResolver.resolve(tappedText: text, snapshotIndex: snapshotIndex,
                                                                    current: replacementChips),
              segmentEdit.applyReplacement(index) else { return }
        triggerHaptic()
        bridge?.previewMarked(segmentEdit.text)
        syncSegmentEdit()
        regenerateSegmentTailIfNeeded()
    }

    /// Spec 051 Behavior 12: after a replacement, Key2Text regenerates the unedited segments after
    /// it with the edited prefix forced, off the main thread. The result applies only if the panel
    /// is still open and nothing changed since (`SegmentEditController.applyRedecode`).
    private func regenerateSegmentTailIfNeeded() {
        guard let request = segmentEdit.redecodeRequest, let input = segmentRedecodeInput,
              isKey2TextActive, !isSecureInput else { return }
        Self.key2TextEngine.regenerateAfterPrefixAsync(
            keys: input.keys,
            softKeys: input.softKeys,
            forcedPrefix: request.prefix,
            isSecureInput: isSecureInput
        ) { [weak self] sentence, latencyMs in
            MainActor.assumeIsolated {
                guard let self, self.segmentEdit.isActive, !self.isSecureInput,
                      self.segmentEdit.applyRedecode(request, suffix: sentence?.suffix) else { return }
                self.lastLatencyMs = latencyMs
                self.bridge?.previewMarked(self.segmentEdit.text)
                self.syncSegmentEdit()
            }
        }
    }

    func deleteSelectedSegment() {
        guard segmentEdit.deleteSelected() else { return }
        triggerHaptic()
        bridge?.previewMarked(segmentEdit.text)
        syncSegmentEdit()
    }

    /// `返回鍵盤`: drops the edit and shows the composition as it was (Spec 051 OD1).
    func cancelSegmentEdit() {
        guard segmentEdit.isActive else { return }
        triggerHaptic()
        exitSegmentEditIfNeeded()
    }

    /// `確認送出`: commits the edited sentence with `insertText` through the guarded target.
    func commitSegmentEdit() {
        guard let text = segmentEdit.commit() else { return }
        triggerHaptic()
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        bridge?.commitEdited(text)
        spatialTouchBuffer.clear()
        update()
        syncSegmentEdit()
    }

    /// Spec 051 Behavior 9: every other action first closes the panel and restores the composition.
    private func exitSegmentEditIfNeeded() {
        guard segmentEdit.isActive else { return }
        segmentEdit.cancel()
        bridge?.syncMarkedText()
        syncSegmentEdit()
    }

    /// Closes the panel without writing to the host (host change, Secure Input flip, keyboard gone).
    private func closeSegmentEditWithoutWriting() {
        guard segmentEdit.isActive else { return }
        segmentEdit.cancel()
        syncSegmentEdit()
    }

    private func syncSegmentEdit() {
        if !segmentEdit.isActive, segmentRedecodeInput != nil {
            segmentRedecodeInput = nil
            Self.key2TextEngine.releaseForcedPrefixResources()
        }
        isSegmentEditing = segmentEdit.isActive
        segmentChips = segmentEdit.segments.map(\.text)
        selectedSegmentIndex = segmentEdit.selectedIndex
        replacementChips = segmentEdit.replacements.map(\.text)
        segmentEditText = segmentEdit.text
    }

    // MARK: - Sub-layouts & Controls

    func switchPage(_ page: KeyboardPage) {
        exitSegmentEditIfNeeded()
        reloadSettingsIfStale()
        triggerHaptic()
        syncSecureInputState()
        confirmPendingCalibrationTap(forcePersist: true)
        englishTypingPrefix = ""
        if isSecureInput && page == .zhuyin {
            activePage = .english
            return
        }
        if page != activePage, isComposing {
            finishKey2TextBeforeCommitIfNeeded(for: .enter)
            bridge?.commitComposition()
            spatialTouchBuffer.clear()
            update()
        } else if page != activePage {
            spatialTouchBuffer.clear()
        }
        activePage = page
        if page != .english {
            shiftState = .off
        }
    }

    func toggleZhuyinEnglish() {
        if isSecureInput {
            activePage = .english
            return
        }
        switchPage(activePage == .zhuyin ? .english : .zhuyin)
    }

    /// Scheme B one-tap `中/英` toggle: swaps ONLY the keycap visual protagonist (Zhuyin-Lead vs
    /// English-Lead) without clearing, committing, or leaving Key2Text v2.0 mixed composition.
    func toggleVisualLead() {
        guard keycapLegendMode == .dynamicAutoSwap else { return }
        triggerHaptic()
        if keycapVisualLead == .english {
            isEnglishLeadManual = false
            withAnimation(.easeInOut(duration: 0.12)) {
                keycapVisualLead = .zhuyin
            }
        } else {
            isEnglishLeadManual = true
            withAnimation(.easeInOut(duration: 0.12)) {
                keycapVisualLead = .english
            }
        }
    }

    func tapShift() {
        triggerHaptic()
        let now = Date().timeIntervalSince1970
        switch shiftState {
        case .off:
            shiftState = .once
        case .once:
            if now - lastShiftTapTime < 0.38 {
                shiftState = .capsLock
            } else {
                shiftState = .off
            }
        case .capsLock:
            shiftState = .off
        }
        lastShiftTapTime = now
    }

    func toggleTelemetryPill() {
        guard developerModeEnabled else { return }
        triggerHaptic()
        syncTelemetry()
        showTelemetryPill.toggle()
    }

    func dismissKeyboard() {
        controller?.dismissKeyboard()
    }

    // MARK: - Voice & Lifecycle

    func voiceKey() { exitSegmentEditIfNeeded(); triggerHaptic(); voice.voiceKeyTapped(); syncVoice() }
    func finishVoice() { voiceKey() }
    func cancelVoice() { triggerHaptic(); voice.cancelVoiceTapped(); syncVoice() }
    func insertResult() { triggerHaptic(); voice.insertButtonTapped(); syncVoice() }
    func previewUpdated() { voice.previewUpdatedSignal(); syncVoice() }

    func appeared() {
        reloadSettings()
        prepareHaptics()
        syncSecureInputState()
        voice.viewWillAppear()
        voice.refreshStatus()
        syncVoice()
        syncTelemetry()
    }

    func disappeared() {
        closeSegmentEditWithoutWriting()
        confirmPendingCalibrationTap(forcePersist: true)
        englishTypingPrefix = ""
        spatialTouchBuffer.clear()
        hostChangeGuard.reset()
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        voice.viewDidDisappear()
    }

    func resultReady() { voice.resultReadySignal(); syncVoice() }

    func refreshStatus() {
        reloadSettings()
        syncSecureInputState()
        voice.refreshStatus()
        syncVoice()
        syncTelemetry()
    }

    func hostChanged() {
        let secureBefore = isSecureInput
        syncSecureInputState()
        let secureChanged = isSecureInput != secureBefore
        let currentBuffer = bridge?.session.buffer ?? ""
        if hostChangeGuard.shouldIgnoreHostChange(
            now: ProcessInfo.processInfo.systemUptime,
            currentBuffer: currentBuffer,
            secureInputChanged: secureChanged
        ) {
            return
        }
        // Spec 051 Behavior 9: a real host change closes the panel without writing to the host;
        // the composition itself is handled exactly as before. A late echo of our own preview
        // (the text before the caret still ends with it) keeps the panel open.
        if segmentEdit.isActive {
            let before = controller?.textDocumentProxy.documentContextBeforeInput
            if let before, !before.hasSuffix(segmentEdit.text) {
                closeSegmentEditWithoutWriting()
            } else {
                return
            }
        }
        touchCalibrator.cancelPendingTap()
        persistCalibrationSnapshotIfNeeded(force: true)
        englishTypingPrefix = ""
        spatialTouchBuffer.sync(toBuffer: currentBuffer, isSecureInput: isSecureInput)
    }

    func handleMemoryWarning() {
        pauseWork?.cancel()
        Self.key2TextEngine.unload(dueToMemoryWarning: true)
        syncTelemetry()
    }

    // MARK: - Key2Text v2.0 Integration

    private func schedulePauseConversion() {
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let bridge = self.bridge, !self.segmentEdit.isActive else { return }
                let session = bridge.session
                guard !session.buffer.isEmpty else { return }

                // Fast rule-engine deepen when Key2Text hasn't answered yet.
                if !session.hasGeneratedForCurrentBuffer {
                    bridge.pause()
                    self.update()
                }

                guard self.isKey2TextActive,
                      !session.hasGeneratedForCurrentBuffer,
                      Key2TextPolicy.shouldConvert(session) else { return }

                let input = session.key2TextInput
                let currentBeam = self.beamSize
                let softKeys = (self.isSoftKeyMixActive && !self.isSecureInput)
                    ? self.spatialTouchBuffer.softKeys(forKey2TextInput: input, isSecureInput: self.isSecureInput)
                    : nil
                Self.key2TextEngine.convertAsync(
                    keys: input,
                    softKeys: softKeys,
                    beamSize: currentBeam
                ) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self, let bridge = self.bridge else { return }
                        // Spec 051 Behavior 5: never rewrite the composition under the open panel.
                        if case let .success(conversion) = result, !self.segmentEdit.isActive, !conversion.candidateTexts.isEmpty {
                            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: input)
                            self.update()
                        }
                        self.syncTelemetry()
                    }
                }
            }
        }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func finishKey2TextBeforeCommitIfNeeded(for key: Key) {
        guard isKey2TextActive, let bridge else { return }
        switch key {
        case .enter, .punctuation: break
        default: return
        }
        let session = bridge.session
        guard !session.isEnglishMode,
              !session.hasGeneratedForCurrentBuffer,
              session.candidates.first?.source != .learned,
              Key2TextPolicy.shouldConvert(session) else { return }

        pauseWork?.cancel()
        let input = session.key2TextInput
        let softKeys = (isSoftKeyMixActive && !isSecureInput)
            ? spatialTouchBuffer.softKeys(forKey2TextInput: input, isSecureInput: isSecureInput)
            : nil
        if let conversion = Self.key2TextEngine.convertSync(
            keys: input,
            softKeys: softKeys,
            beamSize: 1,
            timeout: 0.25
        ),
           !conversion.candidateTexts.isEmpty {
            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: input)
            syncTelemetry()
        }
    }

    /// Cheap keystroke hook: re-reads App Group settings at most once per 0.35 s.
    private func reloadSettingsIfStale() {
        if settingsReloadThrottle.shouldReload(now: ProcessInfo.processInfo.systemUptime) {
            applySettings()
        }
    }

    private func reloadSettings() {
        settingsReloadThrottle.markReloaded(now: ProcessInfo.processInfo.systemUptime)
        applySettings()
    }

    private func applySettings() {
        let enabled = key2TextSettings.key2textEnabled
        let beam = key2TextSettings.key2textBeamSize
        let legendMode = key2TextSettings.keycapLegendMode
        let invisibleTouch = key2TextSettings.invisibleTouchEnabled
        let gripCalibration = key2TextSettings.gripCalibrationEnabled
        let resetGen = key2TextSettings.gripCalibrationResetGeneration
        let homingHaptics = key2TextSettings.homingHapticsEnabled
        let developerMode = key2TextSettings.developerModeEnabled
        let softKeyMix = key2TextSettings.softKeyMixEnabled
        if softKeyMix != softKeyMixEnabled {
            softKeyMixEnabled = softKeyMix
        }
        if developerMode != developerModeEnabled {
            developerModeEnabled = developerMode
            if !developerMode { showTelemetryPill = false }
        }
        if homingHaptics != homingHapticsEnabled {
            homingHapticsEnabled = homingHaptics
        }

        if enabled != key2TextEnabled {
            key2TextEnabled = enabled
            Self.key2TextEngine.setDisabledState(!enabled)
            if !enabled {
                Self.key2TextEngine.unload(dueToMemoryWarning: false)
            }
        } else if !enabled {
            Self.key2TextEngine.setDisabledState(true)
        }
        if beam != beamSize {
            beamSize = beam
        }
        if invisibleTouch != invisibleTouchEnabled {
            invisibleTouchEnabled = invisibleTouch
        }
        if gripCalibration != gripCalibrationEnabled {
            gripCalibrationEnabled = gripCalibration
            if !gripCalibration {
                touchCalibrator.cancelPendingTap()
            }
        }
        if resetGen != knownCalibrationResetGeneration {
            knownCalibrationResetGeneration = resetGen
            touchCalibrator.reset()
            unpersistedCalibrationUpdates = 0
        }
        if legendMode != keycapLegendMode {
            keycapLegendMode = legendMode
            if legendMode == .staticDualColor {
                isEnglishLeadManual = false
                keycapVisualLead = .zhuyin
            } else if let session = bridge?.session {
                syncKeycapVisualLead(session: session)
            }
        }
    }

    // MARK: - Tier 1 Two-Thumb Grip-Offset Calibration Helpers

    private func attachCalibrationObservation(
        to resolution: TouchResolution,
        rawX: Double,
        rawY: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution {
        guard gripCalibrationEnabled,
              !isSecureInput,
              let resolvedFrame = keys.first(where: { $0.char == resolution.key })?.frame else {
            return resolution
        }
        let observation = TouchOffsetCalibrator.PendingTap(
            rawX: rawX,
            rawY: rawY,
            keyCenterX: resolvedFrame.midX,
            keyCenterY: resolvedFrame.midY,
            keyboardWidth: keyboardWidth,
            unitKeyWidth: resolvedFrame.width,
            keyHeight: resolvedFrame.height
        )
        return TouchResolution(
            key: resolution.key,
            geometricKey: resolution.geometricKey,
            wasAdapted: resolution.wasAdapted,
            tapObservation: observation,
            softKey: resolution.softKey
        )
    }

    private func recordCalibrationTap(_ tap: TouchOffsetCalibrator.PendingTap?) {
        guard gripCalibrationEnabled, !isSecureInput, let tap else {
            touchCalibrator.cancelPendingTap()
            return
        }
        if touchCalibrator.recordTap(tap, isSecureInput: isSecureInput) {
            unpersistedCalibrationUpdates += 1
            persistCalibrationSnapshotIfNeeded(force: false)
        }
    }

    private func confirmPendingCalibrationTap(forcePersist: Bool) {
        guard gripCalibrationEnabled, !isSecureInput else {
            touchCalibrator.cancelPendingTap()
            return
        }
        if touchCalibrator.confirmPendingTap(isSecureInput: isSecureInput) {
            unpersistedCalibrationUpdates += 1
        }
        persistCalibrationSnapshotIfNeeded(force: forcePersist)
    }

    private func persistCalibrationSnapshotIfNeeded(force: Bool) {
        guard unpersistedCalibrationUpdates > 0 else { return }
        guard force || unpersistedCalibrationUpdates >= Self.calibrationPersistStride else { return }
        let currentResetGen = key2TextSettings.gripCalibrationResetGeneration
        if currentResetGen != knownCalibrationResetGeneration {
            knownCalibrationResetGeneration = currentResetGen
            touchCalibrator.reset()
            unpersistedCalibrationUpdates = 0
            return
        }
        key2TextSettings.writeGripCalibrationSnapshot(touchCalibrator.snapshot)
        unpersistedCalibrationUpdates = 0
    }

    private func syncSecureInputState() {
        let secureNow = controller?.textDocumentProxy.isSecureTextEntry == true
        guard secureNow != isSecureInput else { return }
        isSecureInput = secureNow
        closeSegmentEditWithoutWriting()
        if secureNow {
            touchCalibrator.cancelPendingTap()
            englishTypingPrefix = ""
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            if isComposing {
                bridge?.discardComposition()
                update()
            }
            if activePage != .english {
                pageBeforeSecureInput = activePage
                activePage = .english
            }
        } else if let prior = pageBeforeSecureInput {
            pageBeforeSecureInput = nil
            activePage = prior
        }
    }

    private func syncTelemetry() {
        let snapshot = Self.key2TextEngine.currentTelemetry()
        engineState = snapshot.state
        lastLatencyMs = snapshot.lastLatencyMs
        lastFootprintMiB = snapshot.lastFootprintMB
        supportsSoftKeyMix = snapshot.supportsSoftKeyMix
        lastSoftKeyCount = snapshot.lastSoftKeyCount
    }

    private func directPassThrough(_ key: Key) {
        switch key {
        case let .char(c), let .punctuation(c): target.insert(String(c))
        case .space: target.insert(" ")
        case .enter: target.insert("\n")
        case .backspace: target.deleteBackward()
        case .left: target.moveCursor(by: -1)
        case .right: target.moveCursor(by: 1)
        default: break
        }
    }

    /// Fires exactly one impact per call: `.rigid` 0.95 for F/J homing keys, `.light` 0.55 otherwise.
    private func triggerHaptic(for character: Character? = nil) {
        let kind = IOSKeyboardHomingKey.hapticKind(
            for: character,
            hapticsEnabled: key2TextSettings.hapticsEnabled,
            homingHapticsEnabled: key2TextSettings.homingHapticsEnabled
        )
        switch kind {
        case .none:
            return
        case .standardLight:
            let generator = lightHaptic ?? UIImpactFeedbackGenerator(style: .light)
            lightHaptic = generator
            generator.impactOccurred(intensity: IOSKeyboardHomingKey.standardIntensity)
            generator.prepare()
        case .homingRigid:
            let generator = rigidHaptic ?? UIImpactFeedbackGenerator(style: .rigid)
            rigidHaptic = generator
            generator.impactOccurred(intensity: IOSKeyboardHomingKey.homingIntensity)
            generator.prepare()
        }
    }

    /// Warms both Taptic generators when the keyboard appears so the first tap has no latency.
    private func prepareHaptics() {
        guard key2TextSettings.hapticsEnabled else { return }
        let light = lightHaptic ?? UIImpactFeedbackGenerator(style: .light)
        lightHaptic = light
        light.prepare()
        guard key2TextSettings.homingHapticsEnabled else { return }
        let rigid = rigidHaptic ?? UIImpactFeedbackGenerator(style: .rigid)
        rigidHaptic = rigid
        rigid.prepare()
    }

    private func syncVoice() {
        banner = voice.banner
        recordingLive = voice.isRecordingLive
        voicePreviewText = voice.previewText
        voiceAudioLevel = voice.audioLevel
        let isRecordingNow = recordingLive || banner == .recording
        if isRecordingNow {
            if voiceRecordingStartedAt == nil {
                voiceRecordingStartedAt = Date()
            }
            if let started = voiceRecordingStartedAt {
                voiceElapsedSeconds = max(0, Int(Date().timeIntervalSince(started)))
            }
        } else if banner != .recognizing {
            voiceRecordingStartedAt = nil
            voiceElapsedSeconds = 0
        }
    }

    var bannerText: String? {
        switch banner {
        case .none, .insertResult, .recording: nil
        case .needsFullAccess: "語音需要完整取用：設定 → 一般 → 鍵盤 → 鍵盤 → Taipo → 允許完整取用"
        case .containerUnavailable: "語音無法使用（共用容器）"
        case .cannotOpen: "無法開啟 Taipo"
        case .recognizing: "辨識中…"
        case .interrupted: "語音中斷"
        case let .error(code): switch code {
            case .micDenied: "麥克風權限被拒"
            case .modelUnavailable: "請先打開 Taipo App 下載離線語音模型"
            case .tooShort: "錄音太短"
            case .empty: "沒有辨識到文字"
            default: "語音錯誤：\(code.rawValue)"
            }
        }
    }

    private func update() {
        guard let session = bridge?.session else { return }
        isComposing = !session.buffer.isEmpty
        candidates = session.buffer.isEmpty ? [] : Array(session.currentDisplayCandidates.prefix(12))
        syncKeycapVisualLead(session: session)
    }

    private func syncKeycapVisualLead(session: CompositionSession) {
        guard keycapLegendMode == .dynamicAutoSwap else {
            if keycapVisualLead != .zhuyin {
                keycapVisualLead = .zhuyin
            }
            return
        }
        let next = KeycapVisualLeadDetector.visualLead(
            for: session,
            isManualEnglishLead: isEnglishLeadManual
        )
        guard next != keycapVisualLead else { return }
        withAnimation(.easeInOut(duration: 0.12)) {
            keycapVisualLead = next
        }
    }
}
