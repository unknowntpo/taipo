import Combine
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
    /// Spec 058 SB27: `.vcInit` is recorded at the first appearance, after the Secure Input check.
    private var vcInitRecorded = false
    /// Spec 058 SB27: the controller whose host or user events came last. Only it may lift the process-wide
    /// diagnostic silence (flight recorder and Key2Text engine telemetry); any controller may switch it on.
    private static weak var secureInputSilenceOwner: KeyboardViewController?
    /// Spec 058 SB27 unit-test seam for `textDocumentProxy.isSecureTextEntry`.
    var secureInputOverrideForTesting: Bool?
    /// `true` when the host field this controller serves is a Secure Input field.
    var isHostFieldSecure: Bool { secureInputOverrideForTesting ?? (hostProxy.isSecureTextEntry == true) }
    /// Spec 065 unit-test seam: a whole host field in place of `textDocumentProxy`.
    var hostProxyForTesting: UITextDocumentProxy?
    var hostProxy: UITextDocumentProxy { hostProxyForTesting ?? textDocumentProxy }

    /// Spec 058 SB27: applies `secure` to the process-wide diagnostic silence. `claim`: the call comes from this
    /// controller's own host or user event, so it becomes the owner. A controller that is not the owner (an
    /// older keyboard whose late disappear, timer or write arrives after a newer one appeared) can switch the
    /// silence on but never off, so it cannot unblock a Secure Input field shown by the keyboard in front.
    static func applySecureInputSilence(_ secure: Bool, from controller: KeyboardViewController?, claim: Bool) {
        if claim, let controller { secureInputSilenceOwner = controller }
        guard secure || (controller != nil && secureInputSilenceOwner === controller) else { return }
        IOSMemoryFlightRecorder.shared.setSecureInputActive(secure)
        KeyboardModel.key2TextEngine.setSecureInputActive(secure)
    }

    /// Spec 058 SB27: this controller's `viewWillAppear`, touch or host text activity makes it the owner.
    /// Broadcast-driven heals (host foreground, layout) and a late `viewDidAppear` do not call this.
    private func claimSecureInputSilence() {
        Self.applySecureInputSilence(isHostFieldSecure, from: self, claim: true)
    }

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
    /// Spec 053 MF15 unit-test seam: pool entries, including ones whose controller is gone.
    static var attachedControllerEntryCountForTesting: Int { attachedControllers.count }
    /// Spec 053 MF15 unit-test seam: runs at the start of every `evict()`.
    static var evictionHookForTesting: (() -> Void)?
    static func resetAttachedControllersForTesting() {
        let attached = attachedControllers.compactMap(\.value)
        attachedControllers.removeAll()
        attached.forEach { $0.hideKeyboard(commitToHost: false) }
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        KeyboardModel.hsbSessionCache.invalidate()
        // Spec 058 SB27: back to the cold-process state: no owner, silent until a controller confirms a field.
        secureInputSilenceOwner = nil
        KeyboardModel.key2TextEngine.setSecureInputActive(true)
        IOSMemoryFlightRecorder.shared.setSecureInputActive(true)
        idleUnloadTimeout = IOSKey2TextEngine.defaultIdleUnloadTimeout
        evictionInProgress = false
        evictionHookForTesting = nil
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
        // Spec 053 MF15: iOS also frees a shown controller without `viewDidDisappear`
        // (Build 202612141206, 22:35:33: `vcDeinit` 0/320, CoreML still loaded 4.5 min later).
        // Its weak pool entry reads nil here; drop it so the idle unload still runs.
        let hostingView = hostingView
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                hostingView?.removeFromSuperview()
                Self.dropFreedControllers()
            }
        } else {
            DispatchQueue.main.async {
                hostingView?.removeFromSuperview()
                Self.dropFreedControllers()
            }
        }
        if countedByFlightRecorder { IOSMemoryFlightRecorder.shared.viewControllerDidDeinit() }
    }

    /// Spec 053 MF15: removes pool entries whose controller is gone. When that frees the last
    /// slot, CoreML unloads after the idle timeout, as after the last `viewDidDisappear`. A
    /// pre-warmed controller that never held a slot does not restart the timer.
    private static func dropFreedControllers() {
        let count = attachedControllers.count
        attachedControllers.removeAll { $0.value == nil }
        guard attachedControllers.count < count, attachedControllers.isEmpty else { return }
        malloc_zone_pressure_relief(nil, 0)
        KeyboardModel.key2TextEngine.scheduleIdleUnload(after: idleUnloadTimeout)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Spec 053: only the keyboard process records; numbers and enum codes only.
        IOSMemoryFlightRecorder.shared.activate { KeyboardModel.key2TextEngine.flightRecorderState }
        countedByFlightRecorder = true
        // Spec 058 SB27: counted now, recorded in `viewWillAppear` once the field is known.
        IOSMemoryFlightRecorder.shared.viewControllerDidInit(record: false)
        // Spec 057 DR8: 270 pt (40 pt top rail + 230 pt key area), priority 999. iOS 27.3 Spotlight caps
        // the container near 270 pt at priority 1000. It stays on `view` while detached (MF11).
        let height = view.heightAnchor.constraint(equalToConstant: GboardKeyboardMetrics.totalHeight)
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
        // Spec 058 SB27: no diagnostic or engine-telemetry write for a Secure Input field. This controller takes
        // the silence and sets it both ways here, before the model exists (its init applies settings, which can
        // publish engine telemetry) and before the first row of this controller.
        claimSecureInputSilence()
        if !vcInitRecorded {
            vcInitRecorded = true
            IOSMemoryFlightRecorder.shared.record(.vcInit)
        }
        IOSMemoryFlightRecorder.shared.record(.appear)
        showKeyboard()
    }

    /// Spec 053 MF13: a shown keyboard is never blank. If something tore the keyboard down
    /// between `viewWillAppear` and here, rebuild it.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isKeyboardAttached { showKeyboard() }
        if isKeyboardAttached { IOSMemoryFlightRecorder.shared.record(.shown) }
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
    /// Spec 053 MF15: no `cancelIdleUnload()` here. iOS also sends text activity to pre-warmed
    /// and hidden controllers; one of them could cancel the unload after the last keyboard closed,
    /// and nothing scheduled it again. A rebuild cancels it in `showKeyboard()`; an attached
    /// keyboard never has a pending unload (TLC `Inv_AttachedTimerOff`).
    private func hostActivity() {
        claimSecureInputSilence()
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
        model?.hostSelectionChanged()
    }

    /// Spec 053 MF14: with the keyboard UI gone, a tap reaches this controller's `view`.
    /// Rebuild the keyboard so a blank keyboard always recovers on the first tap.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        claimSecureInputSilence()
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
    private func hideKeyboard(commitToHost: Bool, scheduleIdleUnload: Bool = true) {
        statusTimer?.invalidate()
        statusTimer = nil
        model?.disappeared(commitToHost: commitToHost)
        detachKeyboard(scheduleIdleUnload: scheduleIdleUnload)
    }

    /// Spec 053 MF13/MF14: tears down another controller's keyboard while it may still be
    /// shown in its (possibly suspended) host app: zero `UITextDocumentProxy` writes. Its
    /// pending layout runs now, while `evictionInProgress` keeps it from healing.
    /// Spec 053 MF15: an eviction never schedules the idle unload. The evicting controller
    /// attaches right after it; if iOS freed the other pool entry meanwhile, the pool only
    /// looks empty here (TLC `Inv_AttachedTimerOff`, Astra audit 2026-12-16).
    private func evict() {
        Self.evictionHookForTesting?()
        detachedWhileShown = true
        Self.evictionInProgress = true
        Self.evictionGeneration += 1
        let generation = Self.evictionGeneration
        hideKeyboard(commitToHost: false, scheduleIdleUnload: false)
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
        // Spec 053 MF15: an attached keyboard never has a pending idle unload, whatever ran
        // while the older keyboards were evicted.
        KeyboardModel.key2TextEngine.cancelIdleUnload()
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
    private func detachKeyboard(scheduleIdleUnload: Bool = true) {
        hostingController?.willMove(toParent: nil)
        hostingView?.removeFromSuperview()
        hostingController?.removeFromParent()
        hostingController = nil
        hostingView = nil
        model = nil
        Self.attachedControllers.removeAll { $0.value == nil || $0.value === self }
        if scheduleIdleUnload, Self.attachedControllers.isEmpty {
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
    /// Spec 062 TG7: text went to the host: an insert, or marked text made permanent.
    var onSend: (() -> Void)?
    /// Spec 065: the text of the field, without marked text, was changed.
    var onEdited: (() -> Void)?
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
        onSend?()
        performMutation("insertText") { $0.insertText(string) }
        onEdited?()
    }
    func setMarked(_ string: String) {
        performMutation("setMarkedText") {
            $0.setMarkedText(string, selectedRange: NSRange(location: (string as NSString).length, length: 0))
        }
    }
    func unmark() {
        onSend?()
        performMutation("unmarkText") { $0.unmarkText() }
        onEdited?()
    }
    func deleteBackward() {
        performMutation("deleteBackward") { $0.deleteBackward() }
        onEdited?()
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
final class KeyboardModel: ObservableObject, DraftFocusOwner {
    /// IV6: iOS rebuilds this view controller on return in the same process; memory outlives it.
    static let voiceMemory = KeyboardVoiceMemory()
    /// Shared per-process Key2Text v2.0 CoreML engine so VC rebuilds never load duplicate models.
    static let key2TextEngine = IOSKey2TextEngine()
    /// Shared per-process lexicon so VC rebuilds never reload it.
    private static var cachedLexicon: Lexicon?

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
    /// Spec 062 TG2: what the rail offers to lock (trial 「分段上字」 on): prefix words, then homophones.
    @Published private(set) var segmentPrefixes: [SegmentPrefixCandidate] = []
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
    /// Temporary experiments (TestFlight 1.0.1), read from the App Group settings.
    @Published private(set) var englishLegendStyle: IOSEnglishLegendStyle = .default
    @Published private(set) var zhuyinLayoutAlignment: IOSZhuyinLayoutAlignment = .standard
    /// Tier 1 online two-thumb EWMA grip-offset calibration toggle (defaults to `true`).
    @Published private(set) var gripCalibrationEnabled: Bool = true
    /// Mirrors `IOSKey2TextSettings.homingHapticsEnabled` (F ㄑ / J ㄨ bump + keycap ridge).
    @Published private(set) var homingHapticsEnabled: Bool = true
    /// Scheme A+B visual-lead state on the Zhuyin mixed-input board (never interrupts Key2Text v2.0).
    @Published private(set) var keycapVisualLead: KeycapVisualLead = .zhuyin
    @Published private(set) var isEnglishLeadManual = false
    @Published private(set) var isSecureInput = false
    /// Spec 062 TG7: grows whenever text goes to the host, a part is locked or unlocked, or the keyboard
    /// closes; never reset. A chip pressed before that is ignored. Published, so the rail is always
    /// rebuilt with the newest value.
    @Published var railEpoch = 0
    private var lastSegmentLockCount = 0
    /// Spec 063: the usage line is on (the badge choice, persisted) and Developer Mode is on.
    @Published private(set) var showsUsage = false
    let usageMonitor = KeyboardUsageMonitor()
    private var isAppeared = false
    /// Spec 050 Behavior 10 / Spec 063 US1: the usage badge exists only in Developer Mode (default off).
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
    @Published private(set) var beamSize: Int = IOSKey2TextSettings.defaultBeamSize
    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue (App Group, defaults to `true`).
    @Published private(set) var enKey2TextEnabled: Bool = true
    /// Spec 054 Behavior 4: loaded (else selected) Key2Text model tag for the usage badge.
    @Published private(set) var modelVariantTag: String = ""
    /// Spec 057: the draft rail. UI state only; every write goes through the session.
    let inlineDraft = InlineDraftCoordinator()
    /// EXP-TRIAL-1P1: the five Gboard trial switches and the emoji panel.
    @Published private(set) var trialFeatures = Set(GboardTrialFeature.allCases.filter(\.defaultEnabled))
    @Published private(set) var isEmojiPanelOpen = false
    @Published private(set) var hostReturnKeyType: UIReturnKeyType?
    /// Spec 057: the rail's coordinator is its own ObservableObject; forward its changes so views
    /// that read it through this model (the deck: grid vs. keys) re-render too.
    private var inlineDraftChange: AnyCancellable?
    /// EXP-TRIAL-1P1 Behavior 11: the letter page `?123` was opened from.
    private(set) var pageBeforeSymbols: KeyboardPage = .zhuyin
    let emojiRecents = EmojiRecents()

    private(set) weak var controller: KeyboardViewController?
    private(set) var bridge: KeyboardBridge?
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
    /// Spec 060 SG1: the spacebar glide's start bump (`.medium`), prepared on touch-down.
    private var glideStartHaptic: UIImpactFeedbackGenerator?
    /// Spec 061 GL2: the step tick generator for the chosen `glideHapticStyle`.
    private var glideTickHaptic: UIImpactFeedbackGenerator?
    private var glideTickHapticStyle: SpacebarGlideHapticStyle?
    private var glideSelectionHaptic: UISelectionFeedbackGenerator?
    /// Spec 061 GL3: the 30 ms tick cooldown.
    private var glideHapticThrottle = GlideHapticThrottle(isEnabled: true)
    /// Spec 061 GL1–GL4: the developer trial flags, re-read with the other settings.
    @Published private(set) var glideSpeedMode: SpacebarGlideSpeedMode = .defaultMode
    private(set) var glideHapticStyle: SpacebarGlideHapticStyle = .defaultStyle
    private(set) var composingGlideBehavior: ComposingGlideBehavior = .defaultBehavior
    /// Spec 061 BN1: the voice banner the user closed (✕, a key, or the 4 s timer) stays hidden
    /// until the banner changes.
    @Published private(set) var dismissedBanner: KeyboardVoiceBanner?
    private var bannerDismissWork: DispatchWorkItem?
    static let bannerAutoDismissSeconds: TimeInterval = 4
    /// Spec 060 SG1: true while the finger glides on the spacebar; the draft rail's own haptics
    /// stay quiet then, so each glide event gives exactly one impact.
    private(set) var isSpacebarGliding = false
    /// The threshold crossing and the first step arrive together: the start bump is that step's impact.
    private var glideStepTickSuppressed = false
    /// Unit-test seam: called with `"start"` or `"tick"` for each glide impact.
    var glideHapticObserverForTesting: ((String) -> Void)?
    /// Transient in-memory ASCII letters of the word being typed on the 26-key English board (case kept),
    /// for the word chips (Spec 059 EW1). Cleared on delimiter/page/host change and never populated or used
    /// in Secure Input.
    private var englishTypingPrefix = "" {
        didSet { if englishTypingPrefix != oldValue { refreshEnglishWordChips() } }
    }
    /// Spec 059 EW1: `[typed | fix | fix]` on the rail while an English word is typed; empty otherwise and
    /// always empty in Secure Input.
    @Published private(set) var englishWordChips: [String] = []
    /// The word the chips were computed for (`nil` = none), so a repeated refresh never asks the checker again.
    private var englishWordChipsWord: String?
    /// Spec 058 SB27: both touch-offset calibrators (two-zone control and hierarchical trial). Both learn from
    /// every tap; only `variant` shifts touches. Its `isSecureInput` flag is set only in `syncSecureInputState()`.
    private(set) var spatialCalibrator = SwitchableSpatialCalibrator(variant: .twoZone, isSecureInput: false)
    /// Spec 058 SB28 / Spec 059 TC1: numeric-only trial telemetry, one slot per variant.
    private(set) var spatialTelemetry = SpatialCalibrationTelemetryPair()
    /// `HSBKeyLayout` of the grid last resolved (built once per key grid and width).
    private var spatialLayoutCache: (keys: [KeyGeometry], width: Double, layout: HSBKeyLayout)?
    /// 1:1 synchronized layout-agnostic Top-3 soft key buffer for SoftKeyMix Key2Text models.
    private var spatialTouchBuffer = SpatialTouchBuffer()
    /// Suppresses self-triggered `textDidChange -> hostChanged()` callbacks caused by our own proxy writes.
    private var hostChangeGuard = HostTextChangeGuard()
    /// Spec 065: decides when the draft, a key, a tap or a late result may be written.
    private var focusGate: DraftFocusGate!
    private let trialSettings = GboardTrialSettings()
    /// Spec 054 Behavior 7: EN 26-key whole-sentence composition (empty unless EN AI is active).
    private(set) var englishComposition = EnglishKey2TextComposition()
    private var englishShownMarked = ""
    /// Unit-test seam (Spec 054 AB9): stands in for `textDocumentProxy.isSecureTextEntry`.
    var secureInputOverrideForTesting: Bool?
    /// Spec 060 WG1 unit-test seam: stands in for the proxy's text before the caret and selected text.
    var hostTextContextForTesting: (() -> (before: String?, selected: String?))?
    /// Spec 054 Behavior 11: beam 2 keeps `consumer` (beam 1 rewrites it to `consuber`).
    static let englishPauseBeamSize = 2
    private var unpersistedCalibrationUpdates = 0
    private var unpersistedTelemetryUpdates = 0
    private var knownCalibrationResetGeneration = 0
    /// Keystroke-driven settings refresh (at most once per 0.35 s) for instant Host App toggles.
    private var settingsReloadThrottle = IOSSettingsReloadThrottle()
    private var voiceRecordingStartedAt: Date?
    private static let calibrationPersistStride = 5
    /// Spec 058 SB31: confirmed hierarchical statistics shared by every keyboard model of this process, so a
    /// rebuilt keyboard keeps its sparse row × zone cells. Numbers only; never a staged tap. Owns the batch
    /// counter: HSB is written every `HierarchicalSpatialSessionCache.writeStride` new confirmations, never
    /// forced on close. Dropped at once by a reset or a new reset generation.
    static var hsbSessionCache = HierarchicalSpatialSessionCache()

    init(controller: KeyboardViewController, notifier: DarwinNotifier) {
        self.controller = controller
        IOSMemoryFlightRecorder.shared.modelDidInit()
        target = ProxyTarget(proxy: { [weak controller] in controller?.hostProxy },
                             onWrite: { [weak controller] in controller?.hostWriteObserverForTesting?($0) })
        bundledSupportsSoftKeyMix = IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix()
        knownCalibrationResetGeneration = key2TextSettings.gripCalibrationResetGeneration
        let variant = key2TextSettings.spatialCalibrationVariant
        spatialCalibrator = SwitchableSpatialCalibrator(
            variant: variant,
            isSecureInput: false,
            twoZone: TouchOffsetCalibrator(snapshot: key2TextSettings.readGripCalibrationSnapshot()),
            hierarchical: HierarchicalSpatialCalibrator(snapshot: Self.hsbSessionCache.restoredSnapshot(
                disk: key2TextSettings.readHierarchicalCalibrationSnapshot(),
                generation: knownCalibrationResetGeneration))
        )
        spatialTelemetry = key2TextSettings.readSpatialCalibrationTelemetry()
        focusGate = DraftFocusGate(owner: self) { delay, act in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(act) }
        }
        reloadSettings()
        target.onSend = { [weak self] in
            MainActor.assumeIsolated {
                self?.railEpoch += 1
            }
        }
        target.onWillMutate = { [weak self] in
            MainActor.assumeIsolated {
                self?.focusGate.willWrite()
                self?.hostChangeGuard.beginSelfMutation(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        target.onEdited = { [weak self] in MainActor.assumeIsolated { self?.focusGate.edited() } }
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
            if let bridge { inlineDraft.attach(bridge: bridge, lexicon: decoder) }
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
        wireInlineDraft()
        // Built on a heal too, which is not this controller's own event: never takes the silence.
        syncSecureInputState(claimSilence: false)
        syncTelemetry()
    }

    deinit {
        bannerDismissWork?.cancel()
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

    /// True when a SoftKeyMix-capable Key2Text encoder is loaded and active for the current composition:
    /// Key2Text receives the calibrated geometric nearest key paired 1:1 with its Top-3 soft key.
    var isSoftKeyMixActive: Bool {
        isKey2TextActive && softKeyMixEnabled && Self.key2TextEngine.supportsSoftKeyMix
    }

    /// True when UI labels should reflect Key2Text v3 soft-key mode (confirmed load or bundled config).
    /// Runtime soft-key dispatch still strictly uses `isSoftKeyMixActive` (confirmed load only).
    var isSoftKeyV3UI: Bool {
        supportsSoftKeyMix || bundledSupportsSoftKeyMix
    }

    // MARK: - Key Input

    /// Resolves a coordinate touch `(x, y)` on the 4-row Zhuyin grid. Spec 059 PL1: one pipeline only —
    /// the selected grip calibrator (two-zone or hierarchical) shifts the point, then the geometric
    /// nearest key is taken, paired with its Top-3 `Key2TextSoftKey` in SoftKeyMix mode, and Key2Text
    /// reads it. The old rule-based border rewrite (`InvisibleTouchResolver.resolve`) is never used.
    /// Secure Input gets the raw geometric key.
    func resolveZhuyinTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        syncSecureInputState()
        let point = calibratedPoint(x: x, y: y, keys: keys, keyboardWidth: keyboardWidth)
        guard let resolved = SpatialTouchNormalizer.resolveZhuyinTouch(
            x: point.x,
            y: point.y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: bridge?.session.buffer ?? "",
            calibrator: TouchOffsetCalibrator(),
            gripCalibrationEnabled: false,
            resolver: nil,
            invisibleTouchEnabled: false,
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
            keyboardWidth: keyboardWidth,
            appliedCalibrationVariant: point.variant
        )
    }

    /// Commits a resolved Zhuyin grid touch and updates grip calibration.
    func commitResolvedZhuyinTouch(_ resolution: TouchResolution) {
        // Spec 058 SB27: the field may have changed between resolve and commit.
        syncSecureInputState()
        recordProfilingTap(resolution, mode: "zh", horizontalPadding: Double(GboardKeyboardMetrics.horizontalPadding))
        recordCalibrationTap(resolution.tapObservation)
        let softKey = (isSoftKeyMixActive && !isSecureInput) ? resolution.softKey : nil
        press(.char(resolution.key), softKey: softKey)
    }

    /// Resolves a coordinate touch `(x, y)` on the 4-row English + Number Row QWERTY grid: the selected
    /// grip calibrator shifts the point, then the geometric nearest key is taken (Spec 059 PL1, no
    /// border rewrite). With EN Key2Text active the Top-3 soft key goes with it.
    func resolveEnglishTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        syncSecureInputState()
        let point = calibratedPoint(x: x, y: y, keys: keys, keyboardWidth: keyboardWidth)
        guard let resolved = SpatialTouchNormalizer.resolveEnglishTouch(
            x: point.x,
            y: point.y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: "",
            calibrator: TouchOffsetCalibrator(),
            gripCalibrationEnabled: false,
            resolver: nil,
            invisibleTouchEnabled: false,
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
            keyboardWidth: keyboardWidth,
            appliedCalibrationVariant: point.variant
        )
    }

    /// Commits a resolved 26-key English QWERTY touch with Shift/CapsLock casing and grip calibration.
    func commitResolvedEnglishTouch(_ resolution: TouchResolution) {
        // Spec 058 SB27: the field may have changed between resolve and commit.
        syncSecureInputState()
        recordProfilingTap(resolution, mode: "en", horizontalPadding: Double(GboardKeyboardMetrics.englishHorizontalPadding))
        recordCalibrationTap(resolution.tapObservation)
        let text = shiftState != .off
            ? String(resolution.key).uppercased()
            : String(resolution.key)
        typeEnglishCharacter(text, softKey: resolution.softKey)
    }

    /// Spec 054 Behavior 5–7: one EN 26-key letter. EN AI active: joins the whole-sentence
    /// composition with its Top-3 soft key. Otherwise (disabled, Secure Input, no model):
    /// exactly the original `insertDirect(text, resetOneShotShift: true)`.
    func typeEnglishCharacter(_ text: String, softKey: Key2TextSoftKey? = nil) {
        if focusGate.waits({ [unowned self] in self.typeEnglishCharacter(text, softKey: softKey) }) { return }
        reloadSettingsIfStale()
        syncSecureInputState()
        if englishComposition.isEmpty, !isSecureInput {
            Self.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }
        guard isKey2TextActiveForEnglish, text.count == 1, let ch = text.first, ch.isASCII, ch.isLetter else {
            insertDirect(text, resetOneShotShift: true)
            return
        }
        dismissBannerOnTyping()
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
        if focusGate.waits({ [unowned self] in self.press(key, softKey: softKey) }) { return }
        focusGate.match()
        let documentBeforeKey = hostDocument, epochBeforeKey = railEpoch
        // Spec 061 GL4: a spacebar tap after a focus-only glide opens the focused grain's grid.
        if key == .space, inlineDraft.openFocusedGrain() {
            triggerHaptic()
            return
        }
        dismissBannerOnTyping()
        collapseDraftPicker()
        reloadSettingsIfStale()
        if case .char(let ch) = key {
            triggerHaptic(for: ch)
        } else {
            triggerHaptic()
        }
        syncSecureInputState()

        switch key {
        case .backspace:
            spatialCalibrator.cancelPendingTap()
            recordSpatialTelemetryBackspace()
        case .space:
            confirmPendingCalibrationTap(forcePersist: false)
        case .enter, .punctuation:
            confirmPendingCalibrationTap(forcePersist: true)
        default:
            break
        }

        // Secure Input red line: pure ASCII direct pass-through, never Key2Text, soft keys, or composition.
        if isSecureInput {
            spatialCalibrator.cancelPendingTap()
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
        // The key began a draft: the last one had ended, however it did, or was full and went out with this key.
        if wasEmpty || (railEpoch != epochBeforeKey && bridge.session.buffer.count == 1) {
            draftStartDocument = documentBeforeKey
        }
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
                persistSpatialState(force: true)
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
        if focusGate.waits({ [unowned self] in self.pressPunctuation(char) }) { return }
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
        if focusGate.waits({ [unowned self] in self.insertDirect(text, resetOneShotShift: resetOneShotShift) }) { return }
        dismissBannerOnTyping()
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
            if englishTypingPrefix.count > EnglishWordChips.maxWordLength * 2 {
                englishTypingPrefix.removeFirst(englishTypingPrefix.count - EnglishWordChips.maxWordLength * 2)
            }
            englishTypingPrefix.append(ch)
        } else {
            englishTypingPrefix = ""
        }
        if resetOneShotShift, shiftState == .once {
            shiftState = .off
        }
    }

    func pressDirectBackspace() {
        if focusGate.waits({ [unowned self] in self.pressDirectBackspace() }) { return }
        collapseDraftPicker()
        triggerHaptic()
        syncSecureInputState()
        spatialCalibrator.cancelPendingTap()
        if !isComposing || isEnglishComposing {
            // `press(.backspace)` counts the composing Zhuyin case itself.
            recordSpatialTelemetryBackspace()
        }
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
        if focusGate.waits({ [unowned self] in self.pressDirectSpace() }) { return }
        focusGate.match()
        collapseDraftPicker()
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
        if focusGate.waits({ [unowned self] in self.pressDirectReturn() }) { return }
        focusGate.match()
        collapseDraftPicker()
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
        guard focusGate.mayTap() else { return }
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

    /// Spec 057 Behavior 7: a spacebar glide picks the grain to change (instead of moving the
    /// cursor) while the rail shows the per-grain draft or the picker.
    var glideSelectsDraftGrain: Bool {
        !isSecureInput && isComposing && activePage == .zhuyin && !inlineDraft.tokens.isEmpty
            && (inlineDraft.mode != .idle || inlineDraft.showsGrains(sentenceCandidateCount: candidates.count))
    }

    /// Spec 060 SG3: composing on the sentence candidates, a spacebar glide switches the rail to the
    /// per-grain draft and picks grains there (it used to send invisible ← / → to the composition).
    var glideEntersDraftGrains: Bool {
        !isSecureInput && isComposing && activePage == .zhuyin && !inlineDraft.tokens.isEmpty
            && inlineDraft.mode == .idle && !glideSelectsDraftGrain
    }

    var spacebarGlideHint: String {
        glideSelectsDraftGrain || glideEntersDraftGrains ? "選要改的字" : "移動游標"
    }

    /// Spec 060 SG1: touch-down on the spacebar warms the glide haptics (no latency on the first bump).
    func spacebarTouchDown() {
        guard key2TextSettings.hapticsEnabled else { return }
        let start = glideStartHaptic ?? UIImpactFeedbackGenerator(style: .medium)
        glideStartHaptic = start
        start.prepare()
        prepareGlideTickHaptic()
    }

    /// Spec 061 GL2: one generator for the chosen style, rebuilt only when the style changes.
    private func prepareGlideTickHaptic() {
        switch glideHapticStyle {
        case .selection:
            let selection = glideSelectionHaptic ?? UISelectionFeedbackGenerator()
            glideSelectionHaptic = selection
            selection.prepare()
        case .rigidSoft, .softFirm, .mediumFirm:
            if glideTickHapticStyle != glideHapticStyle || glideTickHaptic == nil {
                glideTickHaptic = UIImpactFeedbackGenerator(style: Self.impactStyle(for: glideHapticStyle))
                glideTickHapticStyle = glideHapticStyle
            }
            glideTickHaptic?.prepare()
        }
    }

    static func impactStyle(for style: SpacebarGlideHapticStyle) -> UIImpactFeedbackGenerator.FeedbackStyle {
        switch style {
        case .rigidSoft: .rigid
        case .softFirm: .soft
        case .mediumFirm, .selection: .medium
        }
    }

    /// Spec 060 SG1: the drag crossed the glide threshold: one `.medium` bump.
    func beginSpacebarGlide() {
        isSpacebarGliding = true
        glideStepTickSuppressed = true
        guard key2TextSettings.hapticsEnabled else { return }
        let start = glideStartHaptic ?? UIImpactFeedbackGenerator(style: .medium)
        glideStartHaptic = start
        start.impactOccurred()
        start.prepare()
        glideHapticObserverForTesting?("start")
    }

    /// Spec 060 SG2 / Spec 061 GL2–GL3: one tick per cursor or grain step in the chosen style, at
    /// most one per 30 ms when the cooldown is on.
    private func glideStepTick() {
        if glideStepTickSuppressed { glideStepTickSuppressed = false; return }
        guard key2TextSettings.hapticsEnabled,
              glideHapticThrottle.shouldFire(at: ProcessInfo.processInfo.systemUptime) else { return }
        prepareGlideTickHaptic()
        if let intensity = glideHapticStyle.intensity {
            glideTickHaptic?.impactOccurred(intensity: CGFloat(intensity))
        } else {
            glideSelectionHaptic?.selectionChanged()
        }
        glideHapticObserverForTesting?("tick")
    }

    /// True from the first grain step of a spacebar glide until the finger lifts: the key board
    /// stays mounted under the grid, so the same glide keeps stepping grains.
    @Published private(set) var isGlidingDraftGrains = false

    func endSpacebarGlide() {
        if isGlidingDraftGrains { isGlidingDraftGrains = false }
        isSpacebarGliding = false
        glideStepTickSuppressed = false
    }

    /// Gboard spacebar horizontal drag cursor glide.
    func glideCursor(by offset: Int) {
        guard offset != 0, focusGate.mayWriteNow() || !isDraftOpen else { return }
        glideStepTick()
        if glideEntersDraftGrains { inlineDraft.enterGrainEditing() }
        if glideSelectsDraftGrain {
            // Spec 061 GL4: `previewFocusOnly` moves the rail focus only; the grid stays closed.
            let openGrid = composingGlideBehavior == .openPicker
            if openGrid, !isGlidingDraftGrains { isGlidingDraftGrains = true }
            inlineDraft.stepSelection(by: offset, openGrid: openGrid)
            return
        }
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
        guard focusGate.mayTap() else { return }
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

    // MARK: - Spec 062 segment lock

    /// Spec 062 LK1: a tap on a prefix word locks that part inside the composition; nothing goes to the
    /// host. The rest of the keys is decoded again with the locked text forced.
    /// TG4: a prefix word of an older draft is ignored.
    func tapSegmentPrefix(_ prefix: SegmentPrefixCandidate) {
        guard focusGate.mayTap(), isTrialEnabled(.segmentPrefixCommit), !isEnglishComposing,
              segmentPrefixes.contains(prefix) else { return }
        exitSegmentEditIfNeeded()
        triggerHaptic()
        confirmPendingCalibrationTap(forcePersist: true)
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        let locked = bridge?.lockSegment(prefix) ?? false
        update()
        if locked { runForcedDecode() }
    }

    /// The touch probabilities of the draft's keys for the model; nil when the mix is off.
    private func draftSoftKeys(for keys: String) -> [Key2TextSoftKey]? {
        isSoftKeyMixActive && !isSecureInput
            ? spatialTouchBuffer.softKeys(forKey2TextInput: keys, isSecureInput: isSecureInput) : nil
    }

    /// Spec 062 SP4: the forced-prefix decode of the draft's keys while a part is locked (Beam 2, latest wins).
    private func runForcedDecode() {
        guard isKey2TextActive, let bridge, let request = bridge.session.segmentForcedDecodeRequest else { return }
        Self.key2TextEngine.decodeWithForcedPrefixAsync(
            keys: request.keys, softKeys: draftSoftKeys(for: request.keys), forcedPrefix: request.prefix,
            beamSize: min(max(beamSize, 1), 2), isSecureInput: isSecureInput
        ) { [weak self] suffixes in
            MainActor.assumeIsolated {
                self?.applyForcedDecode(suffixes, for: request)
            }
        }
    }

    /// Spec 062 SP4/SP11: the forced decode's reply. After a failure the rest is decoded like an
    /// ordinary sentence; the shown draft and the locked text never change because of it.
    func applyForcedDecode(_ suffixes: [String]?, for request: SegmentForcedDecodeRequest) {
        guard focusGate.mayWriteLate(), let bridge, !inlineDraft.isPicking else { return }
        if let suffixes {
            if bridge.insertForcedContinuations(suffixes, for: request) { update() }
        } else if isKey2TextActive, bridge.session.segmentForcedDecodeRequest == request {
            // LK6: without a running model the decode was cancelled, not failed.
            bridge.session.stopForcingLockedPrefix()
            schedulePauseConversion()
        }
        syncTelemetry()
    }

    // MARK: - Spec 062 LK7: recompute the text to the right of a pick

    /// The recompute on its way and the field it belongs to. It holds keys and text of the draft, so it goes
    /// as soon as it cannot be written any more: `update()`, the field changes, the model stops, or time is up.
    private struct Recompute {
        let request: InlineRecomputeRequest
        let started: TimeInterval
        /// The draft before the pick: the host may still show it.
        let textBeforePick: String
        /// The result, while a finger holds the grid.
        var held: String?
    }
    private var recompute: Recompute?
    static let recomputeTimeout: TimeInterval = 3

    /// The host reported a change: ours (the marked text, perhaps late or cut short) keeps the recompute, any other ends it.
    private func endRecomputeIfTheHostMoved() {
        if recompute != nil, focusGate.match() != .same { recompute = nil }
    }

    /// A pick was written. Beam 2 at most, latest wins; without a running model the pick stays alone.
    private func runInlineRecompute() {
        recompute = nil
        guard isTrialEnabled(.segmentPrefixCommit), isKey2TextActive,
              let session = bridge?.session, let request = session.inlineRecomputeRequest else { return }
        let started = ProcessInfo.processInfo.systemUptime
        recompute = Recompute(request: request, started: started, textBeforePick: inlineDraft.textBeforePick)
        // A cancelled decode never replies.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.recomputeTimeout) { [weak self] in
            if self?.recompute?.started == started { self?.recompute = nil }
        }
        Self.key2TextEngine.decodeWithForcedPrefixAsync(
            keys: request.keys, softKeys: draftSoftKeys(for: session.buffer).map { Array($0.prefix(request.keys.count)) },
            forcedPrefix: request.prefix, beamSize: min(max(beamSize, 1), 2), isSecureInput: isSecureInput
        ) { [weak self] continuations in
            MainActor.assumeIsolated { self?.finishInlineRecompute(continuations, for: request) }
        }
    }

    /// The reply: all of the text to the right, or nothing. It waits while a finger is on the grid.
    func finishInlineRecompute(_ continuations: [String]?, for request: InlineRecomputeRequest) {
        guard let running = recompute, running.request == request else { return }
        guard let text = continuations?.first, isTrialEnabled(.segmentPrefixCommit), isKey2TextActive, !isSecureInput,
              !focusGate.isMoving, !focusGate.isFieldLost, focusGate.match() == .same,
              ProcessInfo.processInfo.systemUptime - running.started <= Self.recomputeTimeout else {
            recompute = nil
            return
        }
        if inlineDraft.isGridPressed {
            recompute?.held = text
            return
        }
        recompute = nil
        guard bridge?.applyInlineRecompute(text, for: request) == true else { return }
        inlineDraft.followRecompute()
        update()
        syncTelemetry()
    }

    var recomputeForTesting: InlineRecomputeRequest? { recompute?.request }

    /// Spec 062 TG2: prefix words, then homophones of the first character (SP14), only for a settled
    /// Key2Text result (no per-key split cost while typing), with the trial on and nothing picked.
    private func refreshSegmentPrefixes(_ session: CompositionSession) {
        guard isTrialEnabled(.segmentPrefixCommit), isKey2TextActive, !session.buffer.isEmpty,
              session.hasGeneratedForCurrentBuffer, !inlineDraft.isPicking else {
            if !segmentPrefixes.isEmpty { segmentPrefixes = [] }
            return
        }
        let words = session.segmentPrefixCandidates()
        if !words.isEmpty, segmentPrefixes.starts(with: words) { return }
        let homophones = session.firstSegmentCharacter.map { inlineDraft.homophones(of: $0) } ?? []
        let list = words + session.segmentHomophoneCandidates(Array(homophones.prefix(Self.railHomophoneLimit)))
        if list != segmentPrefixes { segmentPrefixes = list }
    }

    static let railHomophoneLimit = 3

    /// Spec 062 TG5: the trial was switched off while composing: the prefix words and the locks go at
    /// once; the text on screen and every key stay, and the draft goes on as an ordinary sentence.
    private func endSegmentLocks() {
        if !segmentPrefixes.isEmpty { segmentPrefixes = [] }
        recompute = nil
        inlineDraft.trialEnded()
        // The lock is the keyboard's own: it ends also while nothing may be written to the host.
        guard let bridge, bridge.session.endSegmentLocks() else { return }
        if focusGate.mayWriteNow() { bridge.syncMarkedText() }
        update()
        if !bridge.session.buffer.isEmpty { schedulePauseConversion() }
    }

    // MARK: - Spec 057 Draft Rail

    /// Spec 062 CX3: only into the field of the draft, never later: a key that waits could go into another field.
    /// The field must have told its identifier when the draft began, and must tell the same one now. The first look is
    /// before `mayTap`, which may take an identifier that came later for the one of the draft.
    private var maySendPickedSentence: Bool {
        guard let start = draftStartDocument else { return false }
        return focusGate.mayTap() && hostDocument == start
    }
    /// The identifier the host told just before the first key of the draft wrote anything. Never learned later: that one
    /// can be of another field.
    private var draftStartDocument: UUID?

    /// Spec 062 CX3: the last character was picked: the sentence goes out as with 「確認」, now or not at all.
    private func sendPickedSentence() {
        guard maySendPickedSentence, let bridge, !bridge.session.buffer.isEmpty else { return }
        confirmPendingCalibrationTap(forcePersist: true)
        finishKey2TextBeforeCommitIfNeeded(for: .enter)
        bridge.press(.enter)
        spatialTouchBuffer.clear()
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        update()
        persistSpatialState(force: true)
    }

    private func wireInlineDraft() {
        inlineDraftChange = inlineDraft.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        inlineDraft.keepsPickerOpen = { [weak self] in self?.isTrialEnabled(.segmentPrefixCommit) ?? false }
        inlineDraft.isAnswerPending = { [weak self] in
            guard let self, self.isKey2TextActive, let session = self.bridge?.session else { return false }
            return !session.hasGeneratedForCurrentBuffer && Key2TextPolicy.shouldConvert(session)
        }
        inlineDraft.requestAnswer = { [weak self] in self?.schedulePauseConversion() }
        inlineDraft.maySendPick = { [weak self] in self?.maySendPickedSentence ?? false }
        inlineDraft.onPickedLast = { [weak self] in self?.sendPickedSentence() }
        inlineDraft.onPicked = { [weak self] in self?.runInlineRecompute() }
        inlineDraft.onUserMoved = { [weak self] in self?.recompute = nil }
        inlineDraft.onGridReleased = { [weak self] in
            guard let self, let running = self.recompute, let held = running.held else { return }
            self.finishInlineRecompute([held], for: running.request)
        }
        inlineDraft.afterWrite = { [weak self] in
            guard let self, self.focusGate.mayTap() else { return }
            self.pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            self.bridge?.syncMarkedText()
            self.update()
        }
        inlineDraft.haptic = { [weak self] in
            // Spec 060 SG1: during a spacebar glide the glide's own bump and ticks are the haptics.
            guard let self, !self.isSpacebarGliding else { return }
            self.triggerHaptic()
        }
        inlineDraft.onPickerOpen = { [weak self] in
            guard let self else { return }
            self.pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            IOSMemoryFlightRecorder.shared.record(.segmentEditOpen)
        }
    }

    /// Spec 057 Behavior 7: a key closes the grid (edits stay).
    private func collapseDraftPicker() {
        inlineDraft.collapse()
    }

    /// Every other action closes the grid (edits stay).
    private func exitSegmentEditIfNeeded() {
        inlineDraft.leave()
    }

    /// Host change, Secure Input flip, keyboard gone: no write to the host.
    private func closeSegmentEditWithoutWriting() {
        recompute = nil
        inlineDraft.dropWithoutWriting()
    }

    // EXP-TRIAL-1P1 Behavior 9–10
    func isTrialEnabled(_ feature: GboardTrialFeature) -> Bool { trialFeatures.contains(feature) }

    func toggleEmojiPanel() {
        if isEmojiPanelOpen {
            isEmojiPanelOpen = false
            return
        }
        guard isTrialEnabled(.emojiPanel), !isSecureInput else { return }
        inlineDraft.leave()
        triggerHaptic()
        isEmojiPanelOpen = true
    }

    func insertEmoji(_ emoji: String) {
        insertDirect(emoji)
    }

    func insertIdlePunctuation(_ symbol: String) {
        insertDirect(symbol)
    }

    // MARK: - Sub-layouts & Controls

    func switchPage(_ page: KeyboardPage) {
        exitSegmentEditIfNeeded()
        isEmojiPanelOpen = false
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
        if page == .symbols1 || page == .symbols2, activePage == .zhuyin || activePage == .english {
            pageBeforeSymbols = activePage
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

    /// Spec 063 US1: the badge turns the usage line on or off and remembers the choice.
    func toggleUsage() {
        guard developerModeEnabled else { return }
        triggerHaptic()
        syncTelemetry()
        key2TextSettings.keyboardUsageShown.toggle()
        syncUsage()
    }

    /// Spec 063 US3: readings are taken only while the line is on and the keyboard is on screen.
    private func syncUsage() {
        let shows = developerModeEnabled && key2TextSettings.keyboardUsageShown
        if shows != showsUsage { showsUsage = shows }
        if shows && isAppeared { usageMonitor.start() } else { usageMonitor.stop() }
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
        // Spec 058 SB27: the Secure Input flag is current before settings (and a variant switch) apply. A heal
        // after an eviction also gets here, so this never takes the silence; the controller claims it.
        syncSecureInputState(claimSilence: false)
        reloadSettings()
        prepareHaptics()
        syncHostReturnKeyType()
        voice.viewWillAppear()
        voice.refreshStatus()
        syncVoice()
        syncTelemetry()
        isAppeared = true
        syncUsage()
    }

    /// Spec 053 MF13: `commitToHost` is `false` when another controller tears this one down;
    /// then nothing is written to the (possibly suspended) host.
    func disappeared(commitToHost: Bool) {
        isAppeared = false
        railEpoch += 1
        usageMonitor.stop()
        defer { focusGate.closed() }
        // Spec 058 SB27: while closing, the proxy may no longer report the field, so this sync can only
        // switch Secure Input on, never off.
        syncSecureInputState(upgradeOnly: true)
        closeSegmentEditWithoutWriting()
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        // Spec 053 MF11: this model is freed right after; commit what is shown so the host
        // keeps no orphaned marked text that the next model would overwrite.
        if commitToHost, focusGate.mayWriteOnClose() {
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
        // A timer tick is not a host or user event: it never takes the process-wide silence.
        syncSecureInputState(claimSilence: false)
        reloadSettings()
        voice.refreshStatus()
        syncVoice()
        syncTelemetry()
    }

    func hostChanged() {
        focusGate.hostReported()
        let match = focusGate.match()
        endRecomputeIfTheHostMoved()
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
        focusGate.hostChanged()
        syncHostReturnKeyType()
        // Spec 057: a real host change ends the retype slot without writing; the composition is
        // handled exactly as before (the host always shows the session's own text). A late echo
        // of our own marked text (the text before the caret still ends with it) keeps the picker.
        let showsDraft = isDraftOpen && (match == .same || HostDraftField.shows(shownDrafts, hostField) != false)
        if !showsDraft { closeSegmentEditWithoutWriting() }
        // Spec 054 Behavior 8: a late echo of our own marked text
        // (the text before the caret still ends with it, or the host gives no or empty context) keeps
        // the EN composition.
        if isEnglishComposing {
            if showsDraft { return }
        }
        spatialCalibrator.cancelPendingTap()
        persistSpatialState(force: true)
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
        recompute = nil
        pauseWork?.cancel()
        Self.key2TextEngine.unload(dueToMemoryWarning: true)
        Self.releaseMemoryWarningCaches()
        syncTelemetry()
    }

    // MARK: - Spec 065: the draft stays in its field

    var isDraftOpen: Bool { isEnglishComposing || bridge?.session.buffer.isEmpty == false }
    private var shownMarked: String { isEnglishComposing ? englishComposition.markedText : bridge?.session.markedText ?? "" }
    /// What the field may show: the draft, or the one before the last pick while the host follows late.
    var shownDrafts: [String] { [shownMarked, recompute?.textBeforePick ?? ""] }

    var hostField: HostFieldSnapshot {
        // Nothing of a secure field is kept.
        if isSecureInput || controller?.isHostFieldSecure == true { return HostFieldSnapshot(document: hostDocument) }
        let text = hostTextContext
        return HostFieldSnapshot(document: hostDocument, before: text.before,
                                 after: controller?.hostProxy.documentContextAfterInput, selected: text.selected)
    }

    /// Read by selector: the Swift property traps when the host has no document (while the focus moves).
    var hostDocument: UUID? {
        let selector = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard let proxy = controller?.hostProxy as? NSObject, proxy.responds(to: selector) else { return nil }
        return proxy.perform(selector)?.takeUnretainedValue() as? UUID
    }

    /// Shows the draft again, and asks for the answer it still lacks.
    func resumeDraft() {
        if isEnglishComposing { refreshEnglishMarked() } else { bridge?.syncMarkedText() }
        if bridge?.session.hasGeneratedForCurrentBuffer == false { schedulePauseConversion() }
    }

    /// The old field keeps the text it shows; the new one gets nothing, not even an empty marked text.
    func dropDraft() {
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        closeSegmentEditWithoutWriting()
        bridge?.discardComposition()
        englishComposition.clear()
        englishShownMarked = ""
        englishTypingPrefix = ""
        spatialCalibrator.cancelPendingTap()
        spatialTouchBuffer.clear()
        update()
    }

    // MARK: - Spec 054 EN 26-Key Key2Text Composition

    /// What `HostTextChangeGuard` compares: the Zhuyin buffer and the EN composition.
    private var compositionGuardBuffer: String {
        (bridge?.session.buffer ?? "") + "\u{1}" + englishComposition.keys
    }

    /// Commits whichever composition is active (EN 26-key or Zhuyin) before a non-composing action.
    private func commitAnyComposition() {
        guard focusGate.mayWriteNow() else { return }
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
        guard focusGate.mayWriteNow(), isEnglishComposing else { return }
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
                guard let self, let bridge = self.bridge else { return }
                let session = bridge.session
                guard !session.buffer.isEmpty, self.focusGate.mayWriteLate() else { return }

                // Fast rule-engine deepen when Key2Text hasn't answered yet.
                if !session.hasGeneratedForCurrentBuffer {
                    bridge.pause()
                    self.update()
                }

                guard self.isKey2TextActive,
                      !session.hasGeneratedForCurrentBuffer,
                      Key2TextPolicy.shouldConvert(session) else { return }
                // Spec 062 SP4: with a lock the rest is decoded with the locked text forced.
                if session.segmentForcedDecodeRequest != nil {
                    self.runForcedDecode()
                    return
                }

                let input = session.key2TextInput
                // Spec 057 Behavior 4: the reply applies only to this revision of the draft.
                let revision = session.draftRevision
                let currentBeam = self.beamSize
                let softKeys = self.draftSoftKeys(for: input)
                Self.key2TextEngine.convertAsync(
                    keys: input,
                    softKeys: softKeys,
                    beamSize: currentBeam
                ) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self, let bridge = self.bridge else { return }
                        // Spec 057 Behavior 4: a late reply never rewrites an inline edit or an open grid.
                        if case let .success(conversion) = result, !self.inlineDraft.isPicking, !conversion.candidateTexts.isEmpty,
                           self.focusGate.mayWriteLate() {
                            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: input, ifRevision: revision)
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
        // Spec 062 SP4: the commit wait never guesses the rest alone while a part is locked.
        if let request = session.segmentForcedDecodeRequest {
            if let suffixes = Self.key2TextEngine.decodeWithForcedPrefixSync(
                   keys: request.keys, softKeys: draftSoftKeys(for: request.keys), forcedPrefix: request.prefix, timeout: 0.25) {
                _ = bridge.insertForcedContinuations(suffixes, for: request)
                syncTelemetry()
            }
            return
        }
        let input = session.key2TextInput
        let softKeys = draftSoftKeys(for: input)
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
        let englishStyle = key2TextSettings.englishLegendStyle
        let alignment = key2TextSettings.zhuyinLayoutAlignment
        if englishStyle != englishLegendStyle { englishLegendStyle = englishStyle }
        if alignment != zhuyinLayoutAlignment { zhuyinLayoutAlignment = alignment }
        let trials = trialSettings.snapshot  // EXP-TRIAL-1P1
        if trials != trialFeatures {
            trialFeatures = trials
            if !trials.contains(.segmentPrefixCommit) { endSegmentLocks() }
        }
        if !trials.contains(.emojiPanel), isEmojiPanelOpen { isEmojiPanelOpen = false }
        let gripCalibration = key2TextSettings.gripCalibrationEnabled
        let resetGen = key2TextSettings.gripCalibrationResetGeneration
        let homingHaptics = key2TextSettings.homingHapticsEnabled
        let speedMode = key2TextSettings.glideSpeedMode
        if speedMode != glideSpeedMode { glideSpeedMode = speedMode }
        glideHapticStyle = key2TextSettings.glideHapticStyle
        glideHapticThrottle.isEnabled = key2TextSettings.glideHapticCooldownEnabled
        composingGlideBehavior = key2TextSettings.composingGlideBehavior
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
            syncUsage()
        }
        if homingHaptics != homingHapticsEnabled {
            homingHapticsEnabled = homingHaptics
        }

        if enabled != key2TextEnabled {
            key2TextEnabled = enabled
            Self.key2TextEngine.setDisabledState(!enabled)
            if !enabled {
                recompute = nil
                Self.key2TextEngine.unload(dueToMemoryWarning: false)
            }
        } else if !enabled {
            Self.key2TextEngine.setDisabledState(true)
        }
        if beam != beamSize {
            beamSize = beam
        }
        if gripCalibration != gripCalibrationEnabled {
            gripCalibrationEnabled = gripCalibration
            if !gripCalibration {
                spatialCalibrator.cancelPendingTap()
            }
        }
        if resetGen != knownCalibrationResetGeneration {
            knownCalibrationResetGeneration = resetGen
            resetSpatialCalibrationInMemory()
        }
        applySpatialVariantIfNeeded()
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
        keyboardWidth: Double,
        appliedCalibrationVariant: SpatialCalibrationVariant?
    ) -> TouchResolution {
        // Spec 055: the observation is attached even with grip calibration off, so Touch Profiling
        // gets the raw point; `recordCalibrationTap` still ignores it when calibration is off.
        guard !isSecureInput,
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
            softKey: resolution.softKey,
            appliedCalibrationVariant: appliedCalibrationVariant
        )
    }

    /// Spec 055: one Touch Profiling tap line, written only while the Taipo app's sandbox holds an
    /// unexpired heartbeat lock, with Full Access, and never in a secure (password) field.
    private func recordProfilingTap(_ resolution: TouchResolution, mode: String, horizontalPadding: Double) {
        let hasFullAccess = controller?.hasFullAccess ?? false
        guard hasFullAccess, !isSecureInput, let tap = resolution.tapObservation else { return }
        Self.profilingBridge?.recordKeyboardTap(
            hasFullAccess: hasFullAccess,
            isSecureInput: isSecureInput,
            now: Date().timeIntervalSince1970,
            mode: mode,
            key: String(resolution.key),
            x: tap.rawX,
            y: tap.rawY,
            keyCenterX: tap.keyCenterX,
            keyCenterY: tap.keyCenterY,
            keyboardWidth: tap.keyboardWidth + horizontalPadding * 2,
            calibrationMode: TouchProfilingCalibrationMode(appliedVariant: resolution.appliedCalibrationVariant)
        )
    }

    private static let profilingBridge = TouchProfilingAppGroupBridge.appGroup()

    /// Spec 058 SB27: the raw touch shifted by the selected calibrator (raw when grip calibration is off or in
    /// Secure Input), and whether the background calibrator would pick another key. The two-zone midline is
    /// `keyboardWidth`, exactly as the normalizer used before.
    private func calibratedPoint(
        x: Double, y: Double, keys: [KeyGeometry], keyboardWidth: Double
    ) -> (x: Double, y: Double, variant: SpatialCalibrationVariant?) {
        guard gripCalibrationEnabled, !isSecureInput, let first = keys.first else { return (x, y, nil) }
        let variant = spatialCalibrator.variant
        let layout = spatialLayout(keys: keys, width: keyboardWidth)
        // Spec 058 SB30: the first `.hierarchical` touch on a grid with no HSB table seeds it from the
        // two-zone offsets (memory only; existing tables and in-memory learning are kept).
        if variant == .hierarchical,
           spatialCalibrator.seedHierarchicalFromTwoZoneIfMissing(layout: layout) {
            Self.hsbSessionCache.record(spatialCalibrator.hierarchical, generation: knownCalibrationResetGeneration,
                                        newConfirmations: 0)
        }
        let point = spatialCalibrator.resolvePoint(x: x, y: y, keys: keys, layout: layout,
                                                   unitKeyWidth: first.frame.width, keyHeight: first.frame.height).point
        return (point.x, point.y, variant)
    }

    private func spatialLayout(keys: [KeyGeometry], width: Double) -> HSBKeyLayout {
        if let cache = spatialLayoutCache, cache.width == width, cache.keys == keys { return cache.layout }
        let layout = HSBKeyLayout(keys: keys, gridWidth: width)
        spatialLayoutCache = (keys, width, layout)
        return layout
    }

    private func recordCalibrationTap(_ tap: TouchOffsetCalibrator.PendingTap?) {
        guard gripCalibrationEnabled, !isSecureInput, let tap, let cache = spatialLayoutCache, let first = cache.keys.first else {
            spatialCalibrator.cancelPendingTap()
            return
        }
        // Divergence is computed here, at commit, from this tap's own raw point (several fingers can be down
        // between a touch's resolve and its commit), and before the tap changes either state.
        let diverged = spatialCalibrator.resolvePoint(x: tap.rawX, y: tap.rawY, keys: cache.keys, layout: cache.layout,
                                                      unitKeyWidth: first.frame.width, keyHeight: first.frame.height).diverged
        recordSpatialTelemetryTap(diverged: diverged)
        let update = spatialCalibrator.recordTap(tap, layout: cache.layout)
        noteSpatialUpdate(update)
        if update.any { persistSpatialState(force: false) }
    }

    private func confirmPendingCalibrationTap(forcePersist: Bool) {
        guard gripCalibrationEnabled, !isSecureInput else {
            spatialCalibrator.cancelPendingTap()
            return
        }
        noteSpatialUpdate(spatialCalibrator.confirmPendingTap())
        persistSpatialState(force: forcePersist)
    }

    /// Spec 059 TC1: counted into the slot of the selected variant; never in Secure Input or with grip
    /// calibration off.
    private func recordSpatialTelemetryTap(diverged: Bool) {
        guard gripCalibrationEnabled else { return }
        if spatialTelemetry.recordTap(variant: spatialCalibrator.variant, diverged: diverged,
                                      isSecureInput: spatialCalibrator.isSecureInput) {
            unpersistedTelemetryUpdates += 1
        }
    }

    private func recordSpatialTelemetryBackspace() {
        guard gripCalibrationEnabled else { return }
        if spatialTelemetry.recordBackspace(variant: spatialCalibrator.variant, isSecureInput: spatialCalibrator.isSecureInput) {
            unpersistedTelemetryUpdates += 1
        }
    }

    /// Clears both calibrators, the process-wide HSB cache and the trial telemetry in memory (the App already
    /// cleared the files).
    private func resetSpatialCalibrationInMemory() {
        spatialCalibrator.reset()
        Self.hsbSessionCache.invalidate()
        spatialTelemetry = SpatialCalibrationTelemetryPair()
        unpersistedCalibrationUpdates = 0
        unpersistedTelemetryUpdates = 0
    }

    /// Counts a calibrator update and copies the confirmed hierarchical statistics into the process cache.
    private func noteSpatialUpdate(_ update: SwitchableSpatialCalibrator.Update) {
        if update.twoZone { unpersistedCalibrationUpdates += 1 }
        if update.hierarchical {
            Self.hsbSessionCache.record(spatialCalibrator.hierarchical, generation: knownCalibrationResetGeneration,
                                        newConfirmations: 1)
        }
    }

    /// Spec 058 SB27/SB30: applies a variant chosen in the App. In Secure Input nothing happens; the switch is
    /// applied when the field is left (`syncSecureInputState()`). Both calibrator states and both telemetry
    /// slots are kept (Spec 059 TC1); switching to `.twoZone` stops every HSB write.
    private func applySpatialVariantIfNeeded() {
        let variant = key2TextSettings.spatialCalibrationVariant
        guard variant != spatialCalibrator.variant, !isSecureInput, !spatialCalibrator.isSecureInput else { return }
        persistSpatialState(force: true)
        guard !isSecureInput else { return }
        spatialCalibrator.variant = variant
    }

    /// Spec 058 SB27: the ONLY place the keyboard writes calibration or trial telemetry. Writes nothing in
    /// Secure Input (checked again here, switch-on only). Every write carries the known reset generation, so a
    /// write that raced a reset is dropped by the reader.
    /// - Two-zone snapshot: every `calibrationPersistStride` updates, or when `force` (unchanged behavior).
    /// - HSB data (`persistedData()` only): only for `.hierarchical`, only when the process cache reports
    ///   `writeStride` new confirmations. Never forced, so closing the keyboard does not write it.
    /// - Trial telemetry (both slots, Spec 059 TC1): every `calibrationPersistStride` counts, or when `force`.
    private func persistSpatialState(force: Bool) {
        syncSecureInputState(upgradeOnly: true)
        guard !isSecureInput, !spatialCalibrator.isSecureInput else { return }
        let currentResetGen = key2TextSettings.gripCalibrationResetGeneration
        if currentResetGen != knownCalibrationResetGeneration {
            knownCalibrationResetGeneration = currentResetGen
            resetSpatialCalibrationInMemory()
            return
        }
        let gen = knownCalibrationResetGeneration
        if unpersistedCalibrationUpdates > 0, force || unpersistedCalibrationUpdates >= Self.calibrationPersistStride {
            key2TextSettings.writeGripCalibrationSnapshot(spatialCalibrator.twoZone.snapshot, generation: gen)
            unpersistedCalibrationUpdates = 0
        }
        if unpersistedTelemetryUpdates > 0, force || unpersistedTelemetryUpdates >= Self.calibrationPersistStride {
            key2TextSettings.writeSpatialCalibrationTelemetry(spatialTelemetry, generation: gen)
            unpersistedTelemetryUpdates = 0
        }
        guard spatialCalibrator.variant == .hierarchical else { return }
        if Self.hsbSessionCache.isWriteDue,
           key2TextSettings.writeHierarchicalCalibration(spatialCalibrator.hierarchical, generation: gen) {
            Self.hsbSessionCache.markWritten()
        }
    }

    /// `upgradeOnly`: only switch Secure Input on (used while closing and right before a write, when the proxy
    /// may no longer describe the field). `claimSilence`: this is the controller's own host or user event, so its
    /// controller takes the process-wide diagnostic silence (`KeyboardViewController.applySecureInputSilence`).
    private func syncSecureInputState(upgradeOnly: Bool = false, claimSilence: Bool? = nil) {
        focusGate.match()  // first: what follows may write to the field
        let proxySecure = secureInputOverrideForTesting ?? (controller?.isHostFieldSecure ?? false)
        let secureNow = upgradeOnly ? (proxySecure || isSecureInput || spatialCalibrator.isSecureInput) : proxySecure
        // Spec 058 SB27: the calibrator flag follows every field change, before the early return.
        // Entering a secure field drops both staged taps immediately.
        if spatialCalibrator.isSecureInput != secureNow { spatialCalibrator.setSecureInput(secureNow) }
        KeyboardViewController.applySecureInputSilence(secureNow, from: controller,
                                                       claim: claimSilence ?? !upgradeOnly)
        guard secureNow != isSecureInput else { return }
        isSecureInput = secureNow
        closeSegmentEditWithoutWriting()
        isEmojiPanelOpen = false
        if secureNow {
            spatialCalibrator.cancelPendingTap()
            englishTypingPrefix = ""
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            Self.key2TextEngine.cancelPending()
            if isEnglishComposing {
                englishComposition.clear()
                englishShownMarked = ""
                if !focusGate.isMoving { target.setMarked("") }
            }
            // Spec 062 SP5: also with no key left, so nothing of an old draft stays while the field is secure.
            let wasComposing = isComposing
            bridge?.discardComposition()
            if wasComposing { update() }
            if activePage != .english {
                pageBeforeSecureInput = activePage
                activePage = .english
            }
        } else if let prior = pageBeforeSecureInput {
            pageBeforeSecureInput = nil
            activePage = prior
        }
        // Spec 058 SB27: a variant switch made while in the secure field applies now.
        if !secureNow { applySpatialVariantIfNeeded() }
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
        if voice.banner != banner { bannerDidChange(to: voice.banner) }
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

    /// Spec 061 BN1: what the rail shows for the voice banner; `nil` after the user closed it.
    var bannerText: String? {
        guard banner != dismissedBanner else { return nil }
        return Self.bannerText(for: banner)
    }

    static func bannerText(for banner: KeyboardVoiceBanner) -> String? {
        switch banner {
        case .none, .insertResult, .recording: nil
        case .needsFullAccess: "語音需要完整取用：設定 → 一般 → 鍵盤 → 鍵盤 → Taipo → 允許完整取用"
        case .containerUnavailable: "語音暫時無法使用，重新打開 Taipo App 再試"
        case .cannotOpen: "無法開啟 Taipo"
        case .recognizing: "辨識中…"
        case .interrupted: "語音中斷"
        case let .error(code): switch code {
            case .micDenied: "麥克風未開啟：打開 Taipo App 允許麥克風"
            case .modelUnavailable: "請先打開 Taipo App 下載離線語音模型"
            case .tooShort: "錄音太短"
            case .empty: "沒有辨識到文字"
            default: "語音錯誤：\(code.rawValue)"
            }
        }
    }

    // MARK: - Spec 061 BN1 dismissible voice banner

    /// A banner that only informs (an error or a hint) can be closed and closes itself after 4 s.
    /// Recording, 「辨識中…」 and 「插入語音結果」 (it has an action) never close on their own.
    static func isDismissibleBanner(_ banner: KeyboardVoiceBanner) -> Bool {
        switch banner {
        case .none, .insertResult, .recording, .recognizing: false
        case .needsFullAccess, .containerUnavailable, .cannotOpen, .interrupted, .error: true
        }
    }

    /// `✕` on the rail.
    func dismissBanner() {
        guard Self.isDismissibleBanner(banner) else { return }
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        dismissedBanner = banner
    }

    /// The next key clears a shown error or hint.
    private func dismissBannerOnTyping() {
        guard dismissedBanner != banner, Self.isDismissibleBanner(banner) else { return }
        dismissBanner()
    }

    private func bannerDidChange(to new: KeyboardVoiceBanner) {
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        if dismissedBanner != nil { dismissedBanner = nil }
        guard Self.isDismissibleBanner(new) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.banner == new else { return }
            self.dismissedBanner = new
            self.bannerDismissWork = nil
        }
        bannerDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bannerAutoDismissSeconds, execute: work)
    }

    func update() {
        refreshEnglishWordChips()
        focusGate.wrote(shownMarked)
        if isEnglishComposing {
            isComposing = true
            candidates = englishComposition.candidates
            return
        }
        guard let session = bridge?.session else { return }
        // LK7: the draft changed or ended: the recompute, and the keys it holds, are of no use.
        if let recompute, session.inlineRecomputeRequest != recompute.request { self.recompute = nil }
        isComposing = !session.buffer.isEmpty
        candidates = session.buffer.isEmpty ? [] : Array(session.currentDisplayCandidates.prefix(12))
        syncKeycapVisualLead(session: session)
        if session.segmentLockCount != lastSegmentLockCount {
            lastSegmentLockCount = session.segmentLockCount
            railEpoch += 1
        }
        inlineDraft.sync()
        refreshSegmentPrefixes(session)
        syncHostReturnKeyType()
    }

    // MARK: - Spec 059 English word chips

    /// The word the chips are for: the trailing word of the EN Key2Text composition, else the word typed
    /// directly on the English board. `nil` in Secure Input, off the English board, or while Zhuyin composes.
    private var englishChipWord: String? {
        guard !isSecureInput, activePage == .english else { return nil }
        if isEnglishComposing {
            let keys = englishComposition.keys
            guard let last = keys.last, !last.isWhitespace else { return nil }
            return String(keys.split(separator: " ", omittingEmptySubsequences: false).last ?? "")
        }
        guard bridge?.session.buffer.isEmpty ?? true else { return nil }
        return englishTypingPrefix
    }

    private func refreshEnglishWordChips() {
        let word = englishChipWord
        guard word != englishWordChipsWord else { return }
        englishWordChipsWord = word
        let chips = word.map { EnglishSpellingSuggester.shared.wordChips(for: $0, isSecureInput: isSecureInput) } ?? []
        if chips != englishWordChips { englishWordChips = chips }
    }

    /// Spec 059 EW2: replaces the word being typed with `text` and adds a space. The first chip (the typed
    /// word) only adds the space. In an EN Key2Text composition, the composition is committed with its last
    /// word replaced. Never in Secure Input; a chip from an older word is ignored.
    func tapEnglishWordChip(_ text: String) {
        syncSecureInputState()
        guard !isSecureInput else { clearEnglishWordChips(); return }
        guard let typed = englishWordChips.first, englishWordChips.contains(text),
              let word = englishChipWord, word == typed else { return }
        guard focusGate.mayTap() else { return }
        // Spec 060 WG1: a direct word is replaced only when the host proves the caret is right after
        // it: no selected text, and the text before the caret ends with the word (not inside a longer
        // word). Missing context, a mismatch or a selection clears the chips and writes nothing.
        if !isEnglishComposing, !hostEndsWithTypedWord(word) {
            clearEnglishWordChips()
            return
        }
        triggerHaptic()
        confirmPendingCalibrationTap(forcePersist: false)
        if isEnglishComposing {
            let base = englishComposition.commitText
            let words = base.split(separator: " ", omittingEmptySubsequences: false)
            let replaced = text == typed ? base : (words.dropLast() + [Substring(text)]).joined(separator: " ")
            commitEnglishText(replaced)
            target.insert(" ")
        } else {
            if text != word {
                for _ in 0..<word.count { target.deleteBackward() }
                target.insert(text)
            }
            target.insert(" ")
        }
        englishTypingPrefix = ""
        if shiftState == .once { shiftState = .off }
        update()
    }

    /// The host's text before the caret and its selected text (`nil` when the host gives none).
    private var hostTextContext: (before: String?, selected: String?) {
        if let hostTextContextForTesting { return hostTextContextForTesting() }
        let proxy = controller?.hostProxy
        return (proxy?.documentContextBeforeInput, proxy?.selectedText)
    }

    /// Spec 060 WG1: true when nothing is selected and the text before the caret ends with `word`
    /// as a whole word.
    private func hostEndsWithTypedWord(_ word: String) -> Bool {
        let context = hostTextContext
        guard !word.isEmpty, context.selected?.isEmpty ?? true, let before = context.before,
              before.hasSuffix(word) else { return false }
        return !(before.dropLast(word.count).last.map { $0.isLetter || $0 == "'" } ?? false)
    }

    private func clearEnglishWordChips() {
        englishTypingPrefix = ""
        refreshEnglishWordChips()
    }

    /// Spec 060 WG1: the caret or selection moved. Our own writes (inside the host-change window)
    /// keep the word; any other move that leaves the caret off the word's end, selects text, or
    /// hides the context ends the word and its chips.
    func hostSelectionChanged() {
        focusGate.match()
        endRecomputeIfTheHostMoved()
        guard !englishTypingPrefix.isEmpty else { return }
        let secureBefore = isSecureInput
        syncSecureInputState()
        if !isSecureInput, isSecureInput == secureBefore,
           hostChangeGuard.shouldIgnoreHostChange(now: ProcessInfo.processInfo.systemUptime,
                                                  currentBuffer: compositionGuardBuffer) {
            return
        }
        if isSecureInput || !hostEndsWithTypedWord(englishTypingPrefix) { clearEnglishWordChips() }
    }

    /// EXP-TRIAL-1P1 Behavior 13: the field's return key type, read on appear, host change and update.
    private func syncHostReturnKeyType() {
        let returnType = controller?.hostProxy.returnKeyType
        if returnType != hostReturnKeyType { hostReturnKeyType = returnType }
    }

    /// EXP-TRIAL-1P1: trial haptics follow the same 觸覺回饋 switch as key haptics.
    var trialHapticsEnabled: Bool { key2TextSettings.hapticsEnabled }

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
