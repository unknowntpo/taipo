import Darwin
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
    /// Spec 053: true once `viewDidLoad` counted this controller in the memory flight recorder.
    private var countedByFlightRecorder = false
    /// Spec 053 MF10: the lifecycle leak test holds this weakly.
    var modelForLeakTest: KeyboardModel? { model }

    /// Spec 053 MF10/MF11: the keyboard UI, built on appear and torn down on disappear.
    private var hostingController: UIHostingController<KeyboardView>?
    private var hostingView: UIView?
    /// Spec 053 MF14: at most this many controllers in the process hold a `KeyboardModel` and
    /// the SwiftUI keyboard (~3.3 MB each on device, Build 202612131451). Two keep a two-app
    /// switch free of evictions; MF12's one slot left app A blank on return.
    static let maxAttachedControllers = 2
    /// Idle duration after all controllers detach before unloading CoreML (~6–8.2 MB). Injectable for tests.
    static var idleUnloadTimeout: TimeInterval = IOSKey2TextEngine.defaultIdleUnloadTimeout
    private final class WeakController {
        weak var value: KeyboardViewController?
        init(_ value: KeyboardViewController) { self.value = value }
    }
    /// Spec 053 MF14: the controllers that hold a keyboard, oldest first, newest (MRU) last.
    private static var attachedControllers: [WeakController] = []
    /// Spec 053 MF14: true from an eviction until the next main-queue turn. Layout and the host
    /// foreground notification reach every controller; while this is set they do not heal, so
    /// one heal never makes the controller it evicted heal in turn (no eviction cascade).
    private static var evictionInProgress = false
    private static var evictionGeneration = 0
    /// Spec 053 MF12–MF14: true when another controller (or a memory warning) evicted this
    /// keyboard while it was shown. Host activity, layout, foreground, or a tap rebuilds it;
    /// `viewDidDisappear` clears it.
    private var detachedWhileShown = false
    /// Spec 053 MF13 unit-test seam: called with the method name of every host write.
    var hostWriteObserverForTesting: ((String) -> Void)?
    /// Spec 053 MF13: true while this controller holds a model and its keyboard UI is in `view`.
    private var isKeyboardAttached: Bool { model != nil && hostingView?.superview != nil }
    var isKeyboardAttachedForTesting: Bool { isKeyboardAttached }
    var detachedWhileShownForTesting: Bool { detachedWhileShown }
    static func resetAttachedControllersForTesting() {
        let attached = attachedControllers.compactMap(\.value)
        attachedControllers.removeAll()
        attached.forEach { $0.hideKeyboard(commitToHost: false) }
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        idleUnloadTimeout = IOSKey2TextEngine.defaultIdleUnloadTimeout
        evictionInProgress = false
    }

    deinit {
        statusTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        // Spec 053 MF10: UIKit keeps this controller's `UIInputView` alive after the controller
        // is freed. The hosting view inside it keeps `KeyboardView` and its `@ObservedObject`
        // `KeyboardModel` (lexicon decoder, bridge, voice) alive: one leaked model per keyboard
        // open (Build 202612121424: liveModels 19/19, ~5 MB each). Detaching the hosting view
        // frees the view graph and the model with this controller. Defense in depth: MF11 has
        // usually detached it already in `viewDidDisappear`.
        let hostingView = hostingView
        if Thread.isMainThread {
            MainActor.assumeIsolated { hostingView?.removeFromSuperview() }
        } else {
            DispatchQueue.main.async { hostingView?.removeFromSuperview() }
        }
        if countedByFlightRecorder { IOSMemoryFlightRecorder.shared.viewControllerDidDeinit() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Spec 053: only the keyboard process records; numbers and enum codes only.
        IOSMemoryFlightRecorder.shared.activate { KeyboardModel.key2TextEngine.flightRecorderState }
        countedByFlightRecorder = true
        IOSMemoryFlightRecorder.shared.viewControllerDidInit()
        // Exact Gboard Taiwan Zhuyin compact height (270 pt, priority 999). It stays on `view`
        // while the keyboard UI is detached (MF11), so the keyboard frame never collapses.
        let height = view.heightAnchor.constraint(equalToConstant: GboardKeyboardMetrics.height)
        height.priority = UILayoutPriority(999)
        height.isActive = true
        // Spec 053 MF12: no keyboard UI here. iOS pre-warms controllers that may never appear;
        // `viewWillAppear` builds it.
        // Spec 053 MF14: no `NSExtensionHostDidEnterBackground` teardown; the two-slot pool
        // bounds memory. The foreground notification only heals an evicted keyboard.
        NotificationCenter.default.addObserver(self, selector: #selector(hostWillEnterForeground),
                                               name: .NSExtensionHostWillEnterForeground, object: nil)
        // Behavior 6: the callback is ignored while the keyboard is hidden (KeyboardVoiceController).
        // While detached (MF11) `model` is nil; the next `appeared()` checks for a result again.
        notifier.observe(.resultReady) { [weak self] in self?.model?.resultReady() }
        notifier.observe(.previewUpdated) { [weak self] in self?.model?.previewUpdated() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        IOSMemoryFlightRecorder.shared.record(.appear)
        showKeyboard()
    }

    /// Spec 053 MF13: a shown keyboard is never blank. If something tore the keyboard down
    /// between `viewWillAppear` and here, rebuild it.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isKeyboardAttached else { return }
        showKeyboard()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        detachedWhileShown = false
        hideKeyboard(commitToHost: true)
        IOSMemoryFlightRecorder.shared.record(.disappear)
    }

    /// Spec 053 MF14: back in an app whose keyboard was evicted while shown, rebuild it. The
    /// notification's `object` is not checked: on device it did not match `extensionContext`
    /// (Build 202612131451), and an evicted keyboard in a window is the only one that reacts.
    @objc private func hostWillEnterForeground(_ notification: Notification) {
        guard !Self.evictionInProgress, view.window != nil else { return }
        rebuildIfDetachedWhileShown()
    }

    /// Spec 053 MF14: iOS can show an evicted keyboard again without `viewWillAppear` (the
    /// user returns to its app). Any sign that it is in use rebuilds it.
    private func rebuildIfDetachedWhileShown() {
        guard detachedWhileShown, !isKeyboardAttached else { return }
        showKeyboard()
    }

    /// Spec 053 MF14: host text activity reaches only the keyboard in use. Rebuild it if it was
    /// evicted, else mark it as the most recently used, so a memory warning or a third app
    /// evicts the other keyboard. Not done on host writes: a late write can come from a keyboard
    /// that is no longer in front.
    private func hostActivity() {
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        rebuildIfDetachedWhileShown()
        guard isKeyboardAttached,
              let index = Self.attachedControllers.firstIndex(where: { $0.value === self }) else { return }
        Self.attachedControllers.append(Self.attachedControllers.remove(at: index))
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        guard !Self.evictionInProgress, view.window != nil else { return }
        rebuildIfDetachedWhileShown()
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        hostActivity()
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        super.selectionWillChange(textInput)
        hostActivity()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        hostActivity()
    }

    /// Spec 053 MF14: with the keyboard UI gone, a tap reaches this controller's `view`.
    /// Rebuild the keyboard so a blank keyboard always recovers on the first tap.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard !isKeyboardAttached else { return }
        showKeyboard()
    }

    private func showKeyboard() {
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        detachedWhileShown = false
        attachKeyboardIfNeeded()
        model?.appeared()
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.refreshStatus() }
        }
    }

    /// Saves the grip calibration and frees the keyboard UI. With `commitToHost` it first
    /// commits what the model shows to the host. Spec 053 MF13: a stale controller torn down by
    /// another controller does not write; its host app may be suspended, and a write to its
    /// `UITextDocumentProxy` can stall the main thread.
    private func hideKeyboard(commitToHost: Bool) {
        statusTimer?.invalidate()
        statusTimer = nil
        model?.disappeared(commitToHost: commitToHost)
        detachKeyboard()
    }

    /// Spec 053 MF13/MF14: tears down another controller's keyboard while it may still be
    /// shown in its (possibly suspended) host app: zero `UITextDocumentProxy` writes. Its
    /// pending layout runs now, while `evictionInProgress` keeps it from healing.
    private func evict() {
        detachedWhileShown = true
        Self.evictionInProgress = true
        Self.evictionGeneration += 1
        let generation = Self.evictionGeneration
        hideKeyboard(commitToHost: false)
        if isViewLoaded { view.layoutIfNeeded() }
        DispatchQueue.main.async {
            if Self.evictionGeneration == generation { Self.evictionInProgress = false }
        }
    }

    /// Spec 053 MF11: builds `KeyboardModel` and the SwiftUI keyboard once per appearance.
    /// Process-wide caches (`KeyboardModel.key2TextEngine`, lexicon, touch resolver, voice memory)
    /// make a rebuild cheap and keep pending voice results.
    private func attachKeyboardIfNeeded() {
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        // Spec 053 MF14: at most `maxAttachedControllers` live `KeyboardModel`s per process, even
        // when iOS never sent `viewDidDisappear` to the older controllers. This controller
        // becomes the newest; an already attached one is only promoted, not rebuilt.
        Self.attachedControllers.removeAll { $0.value == nil || $0.value === self }
        while Self.attachedControllers.count >= Self.maxAttachedControllers {
            Self.attachedControllers.removeFirst().value?.evict()
        }
        Self.attachedControllers.append(WeakController(self))
        guard model == nil else { return }
        let model = KeyboardModel(controller: self, notifier: notifier)
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: self))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        hostingController = host
        hostingView = host.view
        self.model = model
    }

    /// Spec 053 MF11: iOS keeps up to 10 hidden controllers alive without `deinit`
    /// (Build 202612121525: liveVC 10, liveModels 10). A hidden controller keeps only its
    /// `view` and the 270 pt height; the model and the SwiftUI tree are freed here.
    private func detachKeyboard() {
        hostingController?.willMove(toParent: nil)
        hostingView?.removeFromSuperview()
        hostingController?.removeFromParent()
        hostingController = nil
        hostingView = nil
        model = nil
        Self.attachedControllers.removeAll { $0.value == nil || $0.value === self }
        if Self.attachedControllers.isEmpty {
            malloc_zone_pressure_relief(nil, 0)
            KeyboardModel.key2TextEngine.scheduleIdleUnload(after: Self.idleUnloadTimeout)
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        hostActivity()
        model?.hostChanged()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Spec 053: written synchronously before the unload, so it survives a following Jetsam kill.
        IOSMemoryFlightRecorder.shared.record(.memoryWarning)
        // Spec 053 MF14: UIKit sends the warning to every controller. Only the newest keyboard
        // trims the pool to itself, so the warning never leaves zero keyboards.
        if Self.attachedControllers.last?.value === self {
            let older = Self.attachedControllers.dropLast().compactMap(\.value)
            Self.attachedControllers.removeAll { $0.value !== self }
            older.forEach { $0.evict() }
        }
        model?.handleMemoryWarning()
        KeyboardModel.releaseMemoryWarningCaches()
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
    /// `nil` once the controller is gone: writes are then dropped instead of touching freed memory.
    private let proxy: () -> UITextDocumentProxy?
    var onWillMutate: (() -> Void)?
    var onDidMutate: (() -> Void)?
    /// Spec 053 MF13 unit-test seam: the method name of each write.
    private let onWrite: (String) -> Void

    init(proxy: @escaping () -> UITextDocumentProxy?, onWrite: @escaping (String) -> Void = { _ in }) {
        self.proxy = proxy
        self.onWrite = onWrite
    }

    private func performMutation(_ name: String, _ body: (UITextDocumentProxy) -> Void) {
        guard let proxy = proxy() else { return }
        onWrite(name)
        onWillMutate?()
        defer { onDidMutate?() }
        body(proxy)
    }

    func insert(_ string: String) {
        performMutation("insertText") { $0.insertText(string) }
    }
    func setMarked(_ string: String) {
        performMutation("setMarkedText") {
            $0.setMarkedText(string, selectedRange: NSRange(location: (string as NSString).length, length: 0))
        }
    }
    func unmark() {
        performMutation("unmarkText") { $0.unmarkText() }
    }
    func deleteBackward() {
        performMutation("deleteBackward") { $0.deleteBackward() }
    }
    func moveCursor(by offset: Int) {
        performMutation("adjustTextPosition") { $0.adjustTextPosition(byCharacterOffset: offset) }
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
    /// Shared per-process lexicon & spatial-LM touch resolver so VC rebuilds never reload twice.
    private static var cachedLexicon: Lexicon?
    private static var cachedTouchResolver: InvisibleTouchResolver?

    /// Item #170: the keyboard follows the main app's 「跨 App 免跳轉語音待命」 switch (default ON).
    static func voiceS2Enabled(defaults: UserDefaults = IOSAppGroup.defaults) -> Bool {
        VoiceSettings(defaults: defaults).s2Enabled
    }

    /// Unit-test accessor for inspecting the process-wide cached `Lexicon`.
    static var cachedLexiconForTesting: Lexicon? { cachedLexicon }

    /// Releases lazily-built caches (single-character readings map) and returns freed malloc pages on memory warning.
    static func releaseMemoryWarningCaches() {
        cachedLexicon?.releaseCharacterReadingsCache()
        malloc_zone_pressure_relief(nil, 0)
    }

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
    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue (App Group, defaults to `true`).
    @Published private(set) var enKey2TextEnabled: Bool = true
    /// Spec 054 Behavior 4: loaded (else selected) Key2Text model tag for the Developer pill.
    @Published private(set) var modelVariantTag: String = ""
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
    /// Spec 054 Behavior 7: EN 26-key whole-sentence composition (empty unless EN AI is active).
    private(set) var englishComposition = EnglishKey2TextComposition()
    private var englishShownMarked = ""
    /// Unit-test seam (Spec 054 AB9): stands in for `textDocumentProxy.isSecureTextEntry`.
    var secureInputOverrideForTesting: Bool?
    /// Spec 054 Behavior 11: beam 2 keeps `consumer` (beam 1 rewrites it to `consuber`).
    static let englishPauseBeamSize = 2
    private var unpersistedCalibrationUpdates = 0
    private var knownCalibrationResetGeneration = 0
    /// Keystroke-driven settings refresh (at most once per 0.35 s) for instant Host App toggles.
    private var settingsReloadThrottle = IOSSettingsReloadThrottle()
    private var voiceRecordingStartedAt: Date?
    private static let calibrationPersistStride = 5

    init(controller: KeyboardViewController, notifier: DarwinNotifier) {
        self.controller = controller
        IOSMemoryFlightRecorder.shared.modelDidInit()
        target = ProxyTarget(proxy: { [weak controller] in controller?.textDocumentProxy },
                             onWrite: { [weak controller] in controller?.hostWriteObserverForTesting?($0) })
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
                    buffer: self?.compositionGuardBuffer ?? ""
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
        // Item #170 Pure S2: the 1st 「說」 jumps to Taipo; later taps inside a live S2 session send `.start`.
        voice = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { [weak controller] in controller?.hasFullAccess ?? false },
            store: {
                FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
                    .map { VoiceStore(container: DirectoryContainer(url: $0.appendingPathComponent("voice"))) }
            },
            s2Enabled: { KeyboardModel.voiceS2Enabled() },
            now: { Date().timeIntervalSince1970 },
            newSessionID: { UUID().uuidString },
            responders: { [weak controller] in controller?.responderKinds() ?? [] },
            open: { [weak controller] route, url in controller?.open(route, url) },
            notifier: notifier,
            insert: { [weak self] text in self?.target.insert(text) },
            commitComposition: { [weak self] in
                self?.exitSegmentEditIfNeeded()
                self?.commitAnyComposition()
            }),
            memory: KeyboardModel.voiceMemory)
        syncSecureInputState()
        syncTelemetry()
    }

    deinit {
        IOSMemoryFlightRecorder.shared.modelDidDeinit()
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

    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue is on for the current input (v4).
    var isKey2TextActiveForEnglish: Bool {
        key2TextEnabled
            && enKey2TextEnabled
            && !isSecureInput
            && activePage == .english
            && Self.key2TextEngine.isModelBundled
            && !Self.key2TextEngine.isHeldByMemoryWarning
            && Self.key2TextEngine.selectedModelVariant == .v4
    }

    var isEnglishComposing: Bool { !englishComposition.isEmpty }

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
        let versionTag = modelVariantTag.isEmpty ? (isSoftKeyV3UI ? "v3" : "v2") : modelVariantTag
        if !key2TextEnabled {
            return String(format: "規則 · %.0fMB", mb)
        }
        switch engineState {
        case .ready where lastLatencyMs > 0 && supportsSoftKeyMix:
            return String(format: "%@ · %.0fms · %.0fMB · B%d · 軟%d", versionTag, lastLatencyMs, mb, beamSize, lastSoftKeyCount)
        case .ready where lastLatencyMs > 0:
            return String(format: "%@ · %.0fms · %.0fMB · B%d", versionTag, lastLatencyMs, mb, beamSize)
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
            supportsSoftKeyMix: isKey2TextActiveForEnglish && softKeyMixEnabled,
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
        typeEnglishCharacter(text, softKey: resolution.softKey)
    }

    /// Spec 054 Behavior 5–7: one EN 26-key letter. EN AI active: joins the whole-sentence
    /// composition with its Top-3 soft key. Otherwise (disabled, Secure Input, no model):
    /// exactly the original `insertDirect(text, resetOneShotShift: true)`.
    func typeEnglishCharacter(_ text: String, softKey: Key2TextSoftKey? = nil) {
        reloadSettingsIfStale()
        syncSecureInputState()
        if englishComposition.isEmpty, !isSecureInput {
            Self.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }
        guard isKey2TextActiveForEnglish, text.count == 1, let ch = text.first, ch.isASCII, ch.isLetter else {
            insertDirect(text, resetOneShotShift: true)
            return
        }
        exitSegmentEditIfNeeded()
        triggerHaptic(for: ch)
        if bridge?.session.buffer.isEmpty == false {
            commitAnyComposition()
        }
        if englishComposition.isFull {
            commitEnglishComposition()
        }
        let wasEmpty = englishComposition.isEmpty
        englishComposition.append(ch, softKey: softKeyMixEnabled ? softKey : nil)
        if shiftState == .once {
            shiftState = .off
        }
        englishTypingPrefix = ""
        refreshEnglishMarked()
        update()
        if wasEmpty {
            Self.key2TextEngine.prewarmIfNeeded()
        }
        scheduleEnglishConversion()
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
                commitAnyComposition()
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
            commitAnyComposition()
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
        if isEnglishComposing {
            englishComposition.deleteBackward()
            refreshEnglishMarked()
            update()
            if englishComposition.isEmpty {
                pauseWork?.cancel()
                Self.key2TextEngine.cancelPending()
            } else {
                scheduleEnglishConversion()
            }
        } else if isComposing {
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
        } else if isEnglishComposing && isKey2TextActiveForEnglish {
            // Spec 054 Behavior 7: Space stays in the composition so v4 sees the whole sentence.
            confirmPendingCalibrationTap(forcePersist: false)
            if englishComposition.isFull {
                commitEnglishComposition()
                target.insert(" ")
                return
            }
            englishComposition.appendSpace()
            refreshEnglishMarked()
            update()
            scheduleEnglishConversion()
        } else {
            confirmPendingCalibrationTap(forcePersist: false)
            if isComposing {
                commitAnyComposition()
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
        } else if isEnglishComposing {
            // Spec 054 Behavior 8: Return only commits the EN composition (no newline).
            confirmPendingCalibrationTap(forcePersist: true)
            commitEnglishComposition()
        } else {
            confirmPendingCalibrationTap(forcePersist: true)
            if isComposing {
                commitAnyComposition()
            }
            target.insert("\n")
        }
    }

    func tap(_ index: Int) {
        if isEnglishComposing {
            let options = englishComposition.candidates
            guard options.indices.contains(index) else { return }
            triggerHaptic()
            confirmPendingCalibrationTap(forcePersist: true)
            commitEnglishText(options[index])
            return
        }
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
        if isEnglishComposing {
            commitEnglishComposition()
        }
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
        if isEnglishComposing {
            // Spec 054 Behavior 8: commit exactly the tapped EN text when it is still offered.
            if let index = englishComposition.candidates.firstIndex(of: text) { tap(index) }
            return
        }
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
        isComposing && !isEnglishComposing && !isSecureInput && !isVoicePanelActive && bridge != nil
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
        IOSMemoryFlightRecorder.shared.record(.segmentEditOpen)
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
            commitAnyComposition()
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

    /// Spec 053 MF13: `commitToHost` is `false` when another controller tears this one down;
    /// then nothing is written to the (possibly suspended) host.
    func disappeared(commitToHost: Bool) {
        closeSegmentEditWithoutWriting()
        // Spec 053 MF11: this model is freed right after; commit what is shown so the host
        // keeps no orphaned marked text that the next model would overwrite.
        if commitToHost {
            if isEnglishComposing {
                commitEnglishText(englishComposition.commitText)
            }
            bridge?.commitComposition()
        }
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
        let currentBuffer = compositionGuardBuffer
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
        // Spec 054 Behavior 8: like the segment panel above, a late echo of our own marked text
        // (the text before the caret still ends with it, or the host gives no or empty context) keeps
        // the EN composition.
        if isEnglishComposing {
            let before = controller?.textDocumentProxy.documentContextBeforeInput
            if before?.isEmpty ?? true || before?.hasSuffix(englishComposition.markedText) == true {
                return
            }
        }
        touchCalibrator.cancelPendingTap()
        persistCalibrationSnapshotIfNeeded(force: true)
        englishTypingPrefix = ""
        if isEnglishComposing {
            // Spec 054 Behavior 8: a real host change (caret moved) keeps the typed text as is.
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            englishComposition.clear()
            englishShownMarked = ""
            target.unmark()
            update()
        }
        spatialTouchBuffer.sync(toBuffer: bridge?.session.buffer ?? "", isSecureInput: isSecureInput)
    }

    func handleMemoryWarning() {
        pauseWork?.cancel()
        Self.key2TextEngine.unload(dueToMemoryWarning: true)
        Self.releaseMemoryWarningCaches()
        syncTelemetry()
    }

    // MARK: - Spec 054 EN 26-Key Key2Text Composition

    /// What `HostTextChangeGuard` compares: the Zhuyin buffer and the EN composition.
    private var compositionGuardBuffer: String {
        (bridge?.session.buffer ?? "") + "\u{1}" + englishComposition.keys
    }

    /// Commits whichever composition is active (EN 26-key or Zhuyin) before a non-composing action.
    private func commitAnyComposition() {
        if isEnglishComposing {
            commitEnglishComposition()
            return
        }
        finishKey2TextBeforeCommitIfNeeded(for: .enter)
        bridge?.commitComposition()
        spatialTouchBuffer.clear()
        update()
    }

    /// Spec 054 Behavior 8: commits the v4 output for the current keys; without one, waits at most
    /// 0.25 s (beam 1), then falls back to the typed text.
    private func commitEnglishComposition() {
        guard isEnglishComposing else { return }
        pauseWork?.cancel()
        let keys = englishComposition.keys
        if englishComposition.converted == nil, !isSecureInput, key2TextEnabled,
           keys.contains(where: { !$0.isWhitespace }),
           let conversion = Self.key2TextEngine.convertSync(
               keys: keys,
               softKeys: englishSoftKeysForModel(),
               beamSize: 1,
               timeout: 0.25
           ),
           let first = conversion.candidateTexts.first {
            englishComposition.applyConversion(first, forKeys: keys)
            syncTelemetry()
        }
        commitEnglishText(englishComposition.commitText)
    }

    private func commitEnglishText(_ text: String) {
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        englishComposition.clear()
        englishShownMarked = ""
        target.setMarked(text)
        target.unmark()
        update()
        applyModelVariantIfIdle()
    }

    private func refreshEnglishMarked() {
        let marked = englishComposition.markedText
        guard marked != englishShownMarked else { return }
        target.setMarked(marked)
        englishShownMarked = marked
    }

    private func englishSoftKeysForModel() -> [Key2TextSoftKey]? {
        guard softKeyMixEnabled, !isSecureInput,
              englishComposition.softKeys.count == englishComposition.keys.count else { return nil }
        return englishComposition.softKeys
    }

    private func scheduleEnglishConversion() {
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isEnglishComposing, self.isKey2TextActiveForEnglish else { return }
                let keys = self.englishComposition.keys
                guard keys.contains(where: { !$0.isWhitespace }) else { return }
                Self.key2TextEngine.convertAsync(
                    keys: keys,
                    softKeys: self.englishSoftKeysForModel(),
                    beamSize: Self.englishPauseBeamSize
                ) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if case let .success(conversion) = result,
                           let first = conversion.candidateTexts.first,
                           self.englishComposition.applyConversion(first, forKeys: keys) {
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

    /// Spec 054 Behavior 3: applies the Developer Mode A/B model choice only between compositions.
    private func applyModelVariantIfIdle() {
        guard !isComposing, !isEnglishComposing, bridge?.session.buffer.isEmpty ?? true,
              let wanted = key2TextSettings.modelVariant(bundled: Self.key2TextEngine.availableModelVariants) else { return }
        if Self.key2TextEngine.selectModelVariant(wanted) {
            syncTelemetry()
        }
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
        let enKey2Text = key2TextSettings.enKey2TextEnabled
        if enKey2Text != enKey2TextEnabled {
            enKey2TextEnabled = enKey2Text
            if !enKey2Text, isEnglishComposing {
                commitEnglishComposition()
            }
        }
        applyModelVariantIfIdle()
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
        let secureNow = secureInputOverrideForTesting ?? (controller?.textDocumentProxy.isSecureTextEntry == true)
        guard secureNow != isSecureInput else { return }
        isSecureInput = secureNow
        closeSegmentEditWithoutWriting()
        if secureNow {
            touchCalibrator.cancelPendingTap()
            englishTypingPrefix = ""
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            if isEnglishComposing {
                englishComposition.clear()
                englishShownMarked = ""
                target.setMarked("")
            }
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
        let tag = (Self.key2TextEngine.loadedModelVariant ?? Self.key2TextEngine.selectedModelVariant)?.displayTag ?? ""
        if tag != modelVariantTag {
            modelVariantTag = tag
        }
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
        if isEnglishComposing {
            isComposing = true
            candidates = englishComposition.candidates
            return
        }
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
