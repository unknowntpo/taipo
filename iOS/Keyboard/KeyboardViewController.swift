import Combine
import Darwin
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoRustCore
import TaipoVoiceIPC
import UIKit

/// Only main-thread hooks update this state. Deinit can take a copy from any thread.
private final class KeyboardFlightState: @unchecked Sendable {
    private let lock = NSLock()
    private var lifecycle = IOSKeyboardLifecycle()
    private var secure = true
    private var eligible = false

    func update(_ change: (inout IOSKeyboardLifecycle) -> Void) {
        lock.withLock { change(&lifecycle) }
    }

    func setSecure(_ secure: Bool) { lock.withLock { self.secure = secure } }
    func setEligible(_ eligible: Bool) { lock.withLock { self.eligible = eligible } }
    func read() -> (lifecycle: IOSKeyboardLifecycle, secure: Bool, eligible: Bool) {
        lock.withLock { (lifecycle, secure, eligible) }
    }
}

/// Spec 053 MF22: the bottom subview of the keyboard's container. It stays when the keyboard UI is torn down. While the
/// UI is gone its 1/255 fill keeps the transparent container hit-testable: a tap on a blank keyboard reaches
/// `KeyboardViewController.touchesBegan`.
final class KeyboardBackstopView: UIView {
    /// The container came into a window or left it.
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        setCatchesTouches(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setCatchesTouches(_ catches: Bool) {
        backgroundColor = catches ? UIColor.black.withAlphaComponent(1.0 / 255.0) : .clear
        isUserInteractionEnabled = catches
    }
}

/// The keyboard extension (Spec 009, Spec 037, Item #136 Key2Text v2.0 + Gboard Taiwan Zhuyin):
/// hosts the SwiftUI keyboard, talks to the host app's text field through `UITextDocumentProxy`,
/// runs in-process Key2Text v2.0 CoreML with strict memory/privacy guards, and forwards voice
/// events to `KeyboardVoiceController`.
/// The identifier of the text field stays in memory (OD20). It uses no private API (OD16).
final class KeyboardViewController: UIInputViewController {
    private var model: KeyboardModel?
    private let flightState = KeyboardFlightState()
    private var mountID: Int?
    private static var lastOpaqueKeyboardCompatibility = IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility
    private var opaqueKeyboardCompatibility = IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility
    private var lastStatusTick: TimeInterval = 0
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
    /// Last security value observed by normal typing/focus flow (`true` = secure, `false` = ordinary, `nil` = unknown).
    private(set) var lastObservedHostSecure: Bool?
    /// `true` when the host field this controller serves is a Secure Input field.
    var isHostFieldSecure: Bool {
        let raw: Bool? = secureInputOverrideForTesting ?? hostProxy.isSecureTextEntry
        lastObservedHostSecure = raw
        return raw == true
    }
    /// Spec 065 unit-test seam: a whole host field in place of `textDocumentProxy`.
    var hostProxyForTesting: UITextDocumentProxy?
    var hostProxy: UITextDocumentProxy { hostProxyForTesting ?? textDocumentProxy }

    /// Pure in-memory focus confirmation for diagnostics (NEVER reads `hostProxy`).
    func isDiagnosticFieldConfirmed(for targetModel: KeyboardModel? = nil) -> Bool {
        guard let targetModel = targetModel ?? model else { return false }
        return targetModel.cachedHostExplicitlyOrdinary && !targetModel.isSecureInput && targetModel.isFocusSettledForDiagnostics
    }

    /// Spec 053 MF22: asks about the field when iOS or a timer tells something and no key does: the same questions with and without
    /// Developer Mode. True only when the host says now that the field is an ordinary one, and tells its identifier: only then may a
    /// row about it be written. The owner of the silence is asked too: the recorder goes by its field.
    private func asksField() -> Bool {
        if let owner = Self.secureInputSilenceOwner, owner !== self { _ = owner.model?.asksField() }
        return model?.asksField() == true
    }

    var isDiagnosticEligibleNow: Bool {
        guard IOSKey2TextSettings().developerModeEnabled else { return false }
        return isDiagnosticFieldConfirmed()
    }

    /// Spec 058 SB27: the keyboards that found themselves in a password field. While one of them is open the silence stays,
    /// whoever owns it. Apart from the owner on purpose: a timer, a notice or a close of another keyboard is no reason to lift.
    private static let passwordFields = NSHashTable<KeyboardViewController>.weakObjects()

    /// Spec 058 SB27: applies `secure` to the process-wide diagnostic silence. Every controller can switch it on. Only the
    /// owner can switch it off, and only when no other keyboard is open in a password field. `claim`: the user is at this
    /// keyboard now (it appears, or a key or a tap), so it becomes the owner, and its ordinary field ends what older
    /// keyboards said. One that is still in a password field says so again with its next event, its timer at the latest.
    /// A host that does not tell what its field is (nil) ends nothing and lifts nothing.
    static func applySecureInputSilence(_ secure: Bool, from controller: KeyboardViewController?,
                                        model: KeyboardModel? = nil, claim: Bool) {
        let focusConfirmed = !secure && (controller?.isDiagnosticFieldConfirmed(for: model) ?? false)
        let eligible = focusConfirmed && IOSKey2TextSettings().developerModeEnabled
        controller?.flightState.setSecure(secure)
        controller?.flightState.setEligible(eligible)
        // Spec 053 MF22: a model whose controller iOS freed knows no field. It must not silence the keyboard in front.
        if controller == nil, secureInputSilenceOwner != nil { return }
        // `enter` has just asked for the model; without one the controller has.
        let isOrdinary = !secure && (model?.cachedHostExplicitlyOrdinary ?? (controller?.lastObservedHostSecure == false))
        if let controller {
            if claim { secureInputSilenceOwner = controller }
            if claim, isOrdinary { passwordFields.removeAllObjects() }
            if secure { passwordFields.add(controller) } else if isOrdinary { passwordFields.remove(controller) }
        }
        let isOwner = (controller != nil && secureInputSilenceOwner === controller)
        guard secure || isOwner else { return }
        let isSilent = !isOrdinary || passwordFields.allObjects.contains { $0.isOpen }
        IOSMemoryFlightRecorder.shared.setDiagnosticEligibility(isSecure: isSilent, focusConfirmed: focusConfirmed)
        KeyboardModel.key2TextEngine.setSecureInputActive(isSilent)
    }

    /// Spec 053 MF22: the user sees it, and it has its keys or lost them without a close. iOS also tells keyboards that are
    /// closed, hidden or without a window about their fields, late: such a one takes neither the place of the owner nor the
    /// first place in the pool from the keyboard in front.
    private var isInUse: Bool { isKeyboardAttached ? isSeen : blankKind != nil }

    /// Spec 058 SB27: in use, or not closed yet under a hidden view, or announced by iOS and not in its window yet.
    private var isOpen: Bool { isAnnounced || isInUse || (isKeyboardAttached && !isOffScreen) }

    /// Spec 058 SB27: asks the host about the field. `viewWillAppear`, a touch and the rebuild of the only keyboard claim.
    /// Broadcast-driven heals (host foreground, layout) and a late `viewDidAppear` do not call this.
    private func updateSecureInputSilence(claim: Bool) {
        Self.applySecureInputSilence(isHostFieldSecure, from: self, claim: claim)
        model?.enter(.host)
    }

    /// Spec 065 Behavior 10 / MF17: pure cached-boolean gate for engine diagnostics (never queries host proxy).
    /// Normal event entrances (`enter(_:)`) update the cached security/silence state; without an active owner
    /// controller, the engine's own `secureInputActive` gate preserves the last known silence state.
    static func mayRecordDiagnostics() -> Bool {
        guard let owner = secureInputSilenceOwner else { return true }
        if let model = owner.model {
            return !model.isSecureInput && model.cachedHostExplicitlyOrdinary
        }
        return !owner.flightState.read().secure
    }

    /// Spec 053 MF22: the user sees the keys of `model`. SwiftUI calls `onDisappear` of the keys of a closed keyboard later.
    func shows(_ model: KeyboardModel) -> Bool { self.model === model && isKeyboardAttached && isSeen }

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
    /// Spec 053 MF22, an experiment (OD2): the keyboard that was shown last and got no `viewDidDisappear` yet. When an app is
    /// covered (the screenshot editor), iOS can take the container away, free this controller and later show the same
    /// container again, which then has only its background. This holds the controller until `viewDidDisappear` or until
    /// another keyboard shows. One slot. Off screen it keeps only the controller and the model with the draft.
    private static var held: KeyboardViewController?
    /// Spec 053 MF22: keyboards without a window that still have their model. The next new keyboard takes the models back.
    private static var offScreen: [WeakController] = []
    fileprivate var isInWindow: Bool { backstop.window != nil }
    /// Spec 053 MF22: its keys were in a window and it got no `viewDidDisappear` since. Set only in `hold()`, cleared only by
    /// `viewDidDisappear`; it stays when a newer keyboard or a memory warning takes the model.
    private var wasShown = false
    /// Spec 053 MF22: the one rule for every keyboard, held or not. Whether it is in a window is asked each time and never
    /// remembered: iOS can send the calls in any order, and more than one in the same turn.
    fileprivate var isOffScreen: Bool { wasShown && !isInWindow }
    /// Spec 058 SB27: `viewWillAppear` came and the window did not yet, the first time or again. Its keys may be gone meanwhile
    /// (`shelve`). A window, or `viewDidDisappear`, ends it.
    private var isAnnounced = false
    /// Spec 053 MF22: the container came into a window without `viewWillAppear`, which clears it.
    private var hasReturned = false
    /// Spec 053 MF22: in place of the keys when iOS cut the link to the app. Keys that write nowhere are worse than none.
    private var linkNotice: UILabel?
    /// Spec 053 MF22: the controller that came into a window or appeared last. Only it may find itself blank.
    private static weak var latest: KeyboardViewController?
    /// Spec 053 MF22: how long after `viewDidDisappear` a container may stay in its window. A normal close takes it out first.
    static var blankDelay: TimeInterval = 0.25
    private var hasAppeared = false
    private var hadExtensionContext = false
    /// Spec 053 MF22 unit-test seam: iOS cut the link to the app.
    var hostLinkCutForTesting: Bool?
    /// Spec 053 MF22: the container came back, iOS had ended the extension's context, and the app has not spoken since.
    /// Nothing this controller writes arrives. A keyboard that got `viewWillAppear` is never judged.
    var isHostLinkCut: Bool {
        hostLinkCutForTesting ?? (hasReturned && !hostToldSinceAway && hasContextEnded)
    }
    /// Spec 053 MF22 unit-test seam: a test has no extension context. This one ended, and all other rules hold.
    var contextEndedForTesting = false
    private var hasContextEnded: Bool { contextEndedForTesting || (hadExtensionContext && extensionContext == nil) }
    /// Spec 053 MF22: the app sent a text or selection notice since the container left its window. iOS sends one at every
    /// appearance, but none for the keyboard's own writes (151 of 159 in the simulator), so writes tell nothing.
    private var hostToldSinceAway = false
    private let backstop = KeyboardBackstopView()
    /// Spec 053 MF13 unit-test seam: called with the method name of every host write.
    var hostWriteObserverForTesting: ((String) -> Void)?
    /// Spec 053 MF13: true while this controller holds a model and its keyboard UI is in `view`.
    private var isKeyboardAttached: Bool {
        guard model != nil, let container = hostingView?.superview else { return false }
        return container === viewIfLoaded
    }
    var inputVCIDForTesting: Int { flightState.read().lifecycle.vcID }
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
        passwordFields.removeAllObjects()
        held = nil
        offScreen = []
        KeyboardModel.draftKeeper.forget()  // after the held one went: it can put its draft there
        latest = nil
        blankDelay = 60  // test windows keep a closed container, which iOS does not; a test of the check sets its own delay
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
        // Spec 065 Behavior 14: then nobody closed the model, and its draft is kept here. Nothing is written to the host.
        let hostingView = hostingView, model = model
        // Spec 053 MF22: these too, or UIKit's kept `UIInputView` keeps them (3 KB per keyboard open).
        let backstop = backstop, linkNotice = linkNotice
        // Spec 053 MF22: UIKit can keep the container on screen after this controller is gone. Nothing in this
        // process can type into the host then; the report tells whether that is the blank keyboard a user saw.
        let isInWindow = Thread.isMainThread ? MainActor.assumeIsolated { backstop.window != nil } : nil
        if countedByFlightRecorder {
            let saved = flightState.read()
            IOSMemoryFlightRecorder.shared.viewControllerDidDeinit(lifecycle: saved.lifecycle, recordRow: !saved.secure && saved.eligible,
                                                                    isInWindow: isInWindow)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                // Spec 053 MF22: after the row above: a model without a controller knows no field, so it switches the diagnostic
                // silence on (SB27). Before the view goes: a key's late `onDisappear` also enters the model.
                Self.closeFreed(model)
                hostingView?.removeFromSuperview()
                linkNotice?.removeFromSuperview()
                backstop.onWindowChange = nil
                backstop.removeFromSuperview()
                Self.dropFreedControllers()
            }
        } else {
            DispatchQueue.main.async {
                Self.closeFreed(model)
                hostingView?.removeFromSuperview()
                linkNotice?.removeFromSuperview()
                backstop.onWindowChange = nil
                backstop.removeFromSuperview()
                Self.dropFreedControllers()
            }
        }
    }

    /// Spec 065 Behavior 14: iOS freed the controller of `model` without `viewDidDisappear`.
    private static func closeFreed(_ model: KeyboardModel?) {
        // Only the newest keyboard, whose entry reads nil now: closing an older one would stop the decode of the one in front,
        // and that one has already looked for a kept draft. Spec 053 MF22: a keyboard that left the screen has no entry any more.
        guard attachedControllers.last?.value == nil else { return }
        model?.disappeared(commitToHost: false)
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
        view.backgroundColor = .clear
        backstop.frame = view.bounds
        backstop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(backstop, at: 0)
        backstop.onWindowChange = { [weak self] in self?.windowChanged() }
        _ = Self.hostObservers
        // Spec 053: only the keyboard process records; numbers and enum codes only.
        IOSMemoryFlightRecorder.shared.activate { KeyboardModel.key2TextEngine.flightRecorderState }
        countedByFlightRecorder = true
        // Spec 058 SB27: counted now, recorded in `viewWillAppear` once the field is known.
        let vcID = IOSMemoryFlightRecorder.shared.viewControllerDidInit(record: false)
        flightState.update { $0.vcID = vcID }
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
        // publish engine telemetry) and before the first row of this controller. iOS announces the keyboard that comes to the
        // front, often before its window.
        isAnnounced = !isInWindow
        updateSecureInputSilence(claim: true)
        hasAppeared = true
        hasReturned = false
        Self.latest = self
        showKeyboard()
        // Spec 053 MF22: announced again and then not shown: no window in this turn, so its keys go again.
        if isOffScreen { DispatchQueue.main.async { [weak self] in self?.shelve() } }
        reserveMountID()
        recordAppearance()
    }

    /// Spec 053 MF13: a shown keyboard is never blank. If something tore the keyboard down
    /// between `viewWillAppear` and here, rebuild it.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model?.enter(.later)
        // Spec 053 MF22: not without a window; the container brings the keys back when it enters one.
        if !isKeyboardAttached, isInWindow { showKeyboard() }
        if isKeyboardAttached { recordLifecycle(.shown) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        detachedWhileShown = false
        wasShown = false  // first: a close writes, also when the container left its window before
        isAnnounced = false
        flightState.update {
            if $0.closePath == .unexpectedNoDisappear { $0.closePath = .afterDisappear }
        }
        hideKeyboard(commitToHost: true, recordDisappear: true)
        removeLinkNotice()  // after the model went: a closed keyboard has nothing to say, and the notice would keep its keys away
        watchForBlank(after: Self.blankDelay)
    }

    /// Spec 053 MF22: the container came into a window or left it.
    private func windowChanged() {
        let isInWindow = isInWindow
        isAnnounced = false
        // Its keys went when it left; a container that shows the notice of a cut link keeps the notice.
        let comesBack = isInWindow && wasShown && !isKeyboardAttached && linkNotice == nil
        if extensionContext != nil { hadExtensionContext = true }
        // Nobody announced it, and the last owner may be closed.
        if comesBack, isSeen { Self.secureInputSilenceOwner = self }
        // The field may have changed without a word, and no timer runs off screen: ask before anything is built or recorded.
        if asksField() { recordState(isInWindow ? .windowEntered : .windowLeft) }
        if isInWindow {
            Self.latest = self
            // `viewWillAppear` starts the timer: it did not come. Before anything is built: a cut link must be known by then, or
            // the kept draft is used up in a field that gets nothing.
            if statusTimer == nil { hasReturned = true }
            // Now, not in the next turn: the keys are there when the container slides in.
            if comesBack { attachKeyboardIfNeeded() }
            hold()
        } else {
            hostToldSinceAway = false
        }
        // `viewWillAppear` or `viewDidDisappear` comes in this turn of the main queue, if it comes. A container that goes
        // straight into another window did not leave.
        DispatchQueue.main.async { [weak self] in
            guard let self, isInWindow == self.isInWindow else { return }
            guard isInWindow else { return self.shelve() }
            if self.wasShown, self.statusTimer == nil {
                self.showKeyboard()
            } else if !self.isKeyboardAttached {
                self.rebuildIfLeftBlank()
                guard self.isKeyboardAttached else { return }
            } else {
                self.model?.cameOnScreen()  // `viewWillAppear` came before the window
                guard comesBack else { return }
            }
            self.reportReturn(.containerReturned)
        }
    }

    /// Spec 053 MF22: off screen without `viewDidDisappear`. The keyboard UI goes at once and Key2Text unloads as after a
    /// normal close; the model with the draft stays, and `held` keeps the last controller. It can run again at any time.
    private func shelve() {
        guard isOffScreen else { return }
        Self.offScreen.removeAll { $0.value == nil || $0.value === self }
        Self.offScreen.append(WeakController(self))
        statusTimer?.invalidate()
        statusTimer = nil
        model?.wentOffScreen()
        removeLinkNotice()
        unmountKeyboardView()
        leavePool()
    }

    /// Spec 053 MF22: the same container (same `vcID`) is on screen again, or a new one took the place of a keyboard that got
    /// no `viewDidDisappear`. Two seconds later the report tells whether the app has spoken to it: without that, typing may
    /// go nowhere.
    private func reportReturn(_ kind: IOSTimelineEventKind) {
        if asksField() { recordState(kind, keep: .containerReturned) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reportLink() }
    }

    /// Two seconds after the return.
    func reportLink() {
        guard let model, isKeyboardAttached, isInWindow else { return }
        let isOrdinary = asksField()
        if refusesKeyBehindCutLink() {
            recordCutLink(of: model)
        } else if isOrdinary {
            recordState(hostToldSinceAway ? .hostTold : .hostSilent, keep: .containerReturned)
        }
    }

    /// Spec 053 MF22: only after a question about the field in this same event, and only in an ordinary field.
    func recordCutLink(of model: KeyboardModel) {
        guard isHostLinkCut, isKeyboardAttached, linkNotice == nil, isDiagnosticFieldConfirmed(for: model) else { return }
        recordState(.linkCut, keep: .hostLinkLost)
    }

    /// Spec 053 MF22: true when the link to the app is cut; the keys then make room for the notice, after this touch, in any
    /// field. It records nothing.
    func refusesKeyBehindCutLink() -> Bool {
        guard isHostLinkCut else { return false }
        guard isKeyboardAttached, linkNotice == nil else { return true }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isHostLinkCut, self.isKeyboardAttached, self.linkNotice == nil else { return }
            self.showLinkNotice()
        }
        return true
    }

    private func removeLinkNotice() {
        linkNotice?.removeFromSuperview()
        linkNotice = nil
    }

    private func showLinkNotice() {
        unmountKeyboardView()
        let label = UILabel()
        label.text = "鍵盤和 App 的連線中斷了，現在打字不會出現。請再點一次輸入框，或切換到其他鍵盤再切回來。"
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 8),
        ])
        linkNotice = label
        UIAccessibility.post(notification: .layoutChanged, argument: label)
    }
    var linkNoticeForTesting: String? { linkNotice?.text }

    /// Keys on screen are held. Keys that iOS asked for before the container is in a window are iOS's own, as at the first
    /// appearance: off screen the slot never keeps a keyboard with its keys.
    private func hold() {
        guard isKeyboardAttached else { return }
        guard isInWindow else { return letGo() }
        wasShown = true
        Self.held = self
    }

    private func letGo() {
        if Self.held === self { Self.held = nil }
    }

    /// Spec 053 MF22 unit-test seam: iOS frees the controller and nothing holds it.
    static func letGoForTesting() { held = nil }

    /// Spec 053 MF22: looks once whether this container is seen in a window without a keyboard. No other keyboard may be open
    /// then: a closed keyboard behind the one in use, or one that iOS closed by hiding a view above it, stays closed (MF11).
    private func watchForBlank(after delay: TimeInterval) {
        guard backstop.window != nil, !isKeyboardAttached else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.rebuildIfLeftBlank() }
    }

    /// In a window, and no view from here up to the window is hidden.
    private var isSeen: Bool { isInWindow && sequence(first: view, next: \.superview).allSatisfy { !$0.isHidden } }

    private func rebuildIfLeftBlank() {
        guard Self.latest === self, !isKeyboardAttached, linkNotice == nil, !Self.evictionInProgress,
              isSeen, view.bounds.height > 1,
              !Self.attachedControllers.contains(where: { $0.value != nil }) else { return }
        // It is the only keyboard, so it answers for the diagnostic silence, as in `viewWillAppear`.
        updateSecureInputSilence(claim: true)
        rebuild(blankKind ?? (hasAppeared ? .rebuiltAfterDisappear : .rebuiltNeverAppeared))
    }

    /// Spec 053 MF22: the notices of iOS about the app around the keyboard, once per process: they reach every controller.
    /// Without a keyboard nobody can ask about the field, and there is no row. No name of the app, no text.
    private static let hostObservers: [NSObjectProtocol] = {
        let rows: [(Notification.Name, IOSTimelineEventKind)] = [
            (.NSExtensionHostWillResignActive, .hostInactive), (.NSExtensionHostDidEnterBackground, .hostBackground),
            (.NSExtensionHostWillEnterForeground, .hostForeground), (.NSExtensionHostDidBecomeActive, .hostActive),
            (UIApplication.userDidTakeScreenshotNotification, .screenshot),
        ]
        return rows.map { name, kind in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { KeyboardViewController.hostNoticed(kind) }
            }
        }
    }()

    private static func hostNoticed(_ kind: IOSTimelineEventKind) {
        let isInterruption = kind == .hostActive || kind == .screenshot
        if latest?.asksField() == true {
            IOSMemoryFlightRecorder.shared.keyboardState(kind, heldCount: heldOffScreenCount, keep: isInterruption ? .hostInterrupted : nil)
        }
        guard isInterruption else { return }
        // After the app is back: does the keyboard still have its keys? Then once more for the report.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            latest?.watchForBlank(after: 0)
            latest?.checkDrawing()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { reportDrawing() }
    }

    /// The field is asked first, also without Developer Mode: diagnostics never ask the host more.
    static func reportDrawing() {
        guard let latest, latest.asksField(), IOSKey2TextSettings().developerModeEnabled else { return }
        latest.recordState(latest.isDrawn ? .drawn : .notDrawn, keep: .hostInterrupted)
    }

    private func recordState(_ kind: IOSTimelineEventKind, keep reason: IOSFrozenAnomalyReason? = nil) {
        let lifecycle = flightState.read().lifecycle
        IOSMemoryFlightRecorder.shared.keyboardState(kind, vcID: lifecycle.vcID, mountID: lifecycle.mountID,
                                                     isVisible: backstop.window != nil, heldCount: Self.heldOffScreenCount, keep: reason)
    }

    private static var heldOffScreenCount: Int { held?.isInWindow == false ? 1 : 0 }

    /// Spec 053 MF22: the keyboard is there but shows nothing: build its view again, once per interruption. The draft stays.
    private func checkDrawing() {
        guard isKeyboardAttached, backstop.window != nil, let model, !isDrawn else { return }
        mountKeyboardView(for: model)
        view.layoutIfNeeded()
        recordRebuild(.rebuiltNotDrawn)
    }

    /// The keys have an area and paint more than one shade. A small picture in memory that is thrown away at once.
    private var isDrawn: Bool {
        guard isKeyboardAttached, let hostingView, !hostingView.isHidden, hostingView.alpha > 0.01,
              hostingView.bounds.width > 1, hostingView.bounds.height > 1 else { return false }
        let width = 64, height = 40
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let isPainted = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.scaleBy(x: CGFloat(width) / hostingView.bounds.width, y: CGFloat(height) / hostingView.bounds.height)
            hostingView.layer.render(in: context)
            return true
        }
        guard isPainted else { return true }
        var darkest = Int.max, brightest = 0
        for start in stride(from: 0, to: pixels.count, by: 4) {
            let shade = pixels[start..<start + 4].reduce(0) { sum, byte in sum + Int(byte) }
            darkest = min(darkest, shade)
            brightest = max(brightest, shade)
        }
        return brightest - darkest > 24
    }
    var isDrawnForTesting: Bool { isDrawn }

    private func reserveMountID() {
        guard mountID == nil, isDiagnosticEligibleNow else { return }
        mountID = IOSMemoryFlightRecorder.shared.nextMountID()
        let id = mountID ?? 0
        flightState.update { $0.mountID = id }
    }

    private func recordAppearance() {
        guard isDiagnosticEligibleNow else { return }
        if !vcInitRecorded {
            vcInitRecorded = true
            recordLifecycle(.vcInit)
        }
        recordLifecycle(.appear)
    }

    private func recordLifecycle(_ event: IOSMemoryEvent) {
        guard isDiagnosticEligibleNow else { return }
        let saved = flightState.read()
        IOSMemoryFlightRecorder.shared.record(event, lifecycle: saved.lifecycle)
    }

    /// Spec 053 MF14: back in an app whose keyboard was evicted while shown, rebuild it. The
    /// notification's `object` is not checked: on device it did not match `extensionContext`
    /// (Build 202612131451), and an evicted keyboard in a window is the only one that reacts.
    @objc private func hostWillEnterForeground(_ notification: Notification) {
        rebuildIfBlankOnScreen()
    }

    /// Spec 053 MF22: what removed the keyboard UI while the keyboard was shown; nil when the UI is there, nobody sees the
    /// container or the keyboard was closed. After `viewDidDisappear` only an appearance callback or a tap opens it again:
    /// iOS keeps closed controllers and sends them layout and the host foreground too (MF11).
    private var blankKind: IOSTimelineEventKind? {
        guard !isKeyboardAttached, isSeen, linkNotice == nil else { return nil }
        if model != nil { return .rebuiltMissingView }
        return detachedWhileShown ? .rebuiltAfterEviction : nil
    }

    /// Spec 053 MF22: layout, the host foreground and the status timer end here. It never claims the diagnostic silence
    /// and never asks the host itself.
    private func rebuildIfBlankOnScreen() {
        guard !Self.evictionInProgress, let kind = blankKind else { return }
        rebuild(kind)
    }

    private func rebuild(_ kind: IOSTimelineEventKind) {
        showKeyboard()
        recordRebuild(kind)
    }

    private func recordRebuild(_ kind: IOSTimelineEventKind) {
        guard isKeyboardAttached, asksField() else { return }
        let reason: IOSFrozenAnomalyReason = switch kind {
        case .rebuiltAfterEviction: .blankAfterEviction
        case .rebuiltMissingView: .blankMissingView
        case .rebuiltNeverAppeared: .blankNeverAppeared
        case .rebuiltNotDrawn: .blankNotDrawn
        default: .blankAfterDisappear
        }
        recordState(kind, keep: reason)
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
        let wasCut = isHostLinkCut
        hostToldSinceAway = true
        // The app spoke again: the keys come back.
        if linkNotice != nil {
            if isSeen { showKeyboard() }
        } else if wasCut {
            // The keys never went. The kept draft waited for the link; the field has told all of its change in the next turn.
            DispatchQueue.main.async { [weak self] in self?.model?.cameOnScreen() }
        }
        let isInUse = isInUse
        // It owns the silence, but claims nothing: this can be the echo of a key that waited.
        if isInUse { Self.secureInputSilenceOwner = self }
        updateSecureInputSilence(claim: false)
        if let kind = blankKind { rebuild(kind) }
        guard isInUse, isKeyboardAttached,
              let index = Self.attachedControllers.firstIndex(where: { $0.value === self }) else { return }
        Self.attachedControllers.append(Self.attachedControllers.remove(at: index))
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        rebuildIfBlankOnScreen()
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
        updateSecureInputSilence(claim: true)
        // The app can have spoken while the notice was hidden: then a tap brings the keys.
        guard !isKeyboardAttached, linkNotice == nil || !isHostLinkCut else { return }
        rebuild(blankKind ?? .rebuiltAfterDisappear)
    }

    private func showKeyboard() {
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        detachedWhileShown = false
        removeLinkNotice()
        attachKeyboardIfNeeded()
        model?.appeared()
        hold()
        statusTimer?.invalidate()
        lastStatusTick = ProcessInfo.processInfo.systemUptime
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let model = self.model else { return }
                let tick = ProcessInfo.processInfo.systemUptime
                let lagMs = Int((max(0, tick - self.lastStatusTick - 1) * 1_000).rounded())
                self.lastStatusTick = tick
                self.rebuildIfBlankOnScreen()
                // Refresh live settings & focus state BEFORE heartbeat or flushing diagnostics.
                model.refreshStatus()
                if model.canTraceInput {
                    self.startInputDiagnostics(for: model)
                    if let mountID = model.inputMountID {
                        IOSMemoryFlightRecorder.shared.inputHeartbeat(mountID: mountID, lagMs: lagMs)
                        IOSMemoryFlightRecorder.shared.inputMountValidity(self.inputValidity(for: model), mountID: mountID)
                    }
                    IOSMemoryFlightRecorder.shared.flushInputPipeline()
                }
            }
        }
    }

    /// Saves the grip calibration and frees the keyboard UI. With `commitToHost` it first
    /// commits what the model shows to the host. Spec 053 MF13: a stale controller torn down by
    /// another controller does not write; its host app may be suspended, and a write to its
    /// `UITextDocumentProxy` can stall the main thread.
    private func hideKeyboard(commitToHost: Bool, scheduleIdleUnload: Bool = true, recordDisappear: Bool = false) {
        statusTimer?.invalidate()
        statusTimer = nil
        model?.disappeared(commitToHost: commitToHost)
        if recordDisappear { recordLifecycle(.disappear) }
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
        flightState.update { $0.closePath = .evicted; $0.inPool = false }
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
        // Spec 053 MF22: this keyboard is in front now, so the held one goes. Off screen it gives its model back first, also
        // when iOS still holds its controller: the hold never makes a second model. On screen MF14 decides, as before.
        if let old = Self.held, old !== self {
            Self.held = nil
            if !old.isInWindow {
                old.hideKeyboard(commitToHost: false, scheduleIdleUnload: false)
                DispatchQueue.main.async { [weak self] in self?.reportReturn(.containerReplaced) }
            }
        }
        // Spec 053 MF14: at most `maxAttachedControllers` live `KeyboardModel`s per process, even
        // when iOS never sent `viewDidDisappear` to the older controllers. This controller
        // becomes the newest; an already attached one is only promoted, not rebuilt.
        Self.attachedControllers.removeAll { $0.value == nil || $0.value === self }
        while Self.attachedControllers.count >= Self.maxAttachedControllers {
            Self.attachedControllers.removeFirst().value?.evict()
        }
        Self.attachedControllers.append(WeakController(self))
        flightState.update { $0.inPool = true }
        // Spec 053 MF15: an attached keyboard never has a pending idle unload, whatever ran
        // while the older keyboards were evicted.
        KeyboardModel.key2TextEngine.cancelIdleUnload()
        if let model {
            // Spec 053 MF22: the model lives but its view is gone. Keep the draft, build the view again.
            if !isKeyboardAttached { mountKeyboardView(for: model) }
            return
        }
        for old in Self.offScreen.compactMap(\.value) where old !== self && old.isOffScreen {
            old.hideKeyboard(commitToHost: false, scheduleIdleUnload: false)
        }
        Self.offScreen = []
        reserveMountID()
        let model = KeyboardModel(controller: self, notifier: notifier)
        if !model.isSecureInput && !model.isFieldSecure {
            Self.lastOpaqueKeyboardCompatibility = IOSKey2TextSettings().opaqueKeyboardCompatibility
        }
        opaqueKeyboardCompatibility = Self.lastOpaqueKeyboardCompatibility
        view.backgroundColor = opaqueKeyboardCompatibility ? UIColor { traits in
            let hex = KeyboardColorTokens.voiceAppCanvas(dark: traits.userInterfaceStyle == .dark,
                                                         increasedContrast: traits.accessibilityContrast == .high)
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        } : .clear
        flightState.update {
            $0.hadModel = true
            $0.closePath = .unexpectedNoDisappear
        }
        mountKeyboardView(for: model)
        self.model = model
        Self.applySecureInputSilence(model.isSecureInput, from: self, model: model, claim: false)
        startInputDiagnostics(for: model)
        if let mountID = model.inputMountID, model.canTraceInput {
            IOSMemoryFlightRecorder.shared.inputMountValidity(inputValidity(for: model), mountID: mountID)
        }
    }

    private func mountKeyboardView(for model: KeyboardModel) {
        unmountKeyboardView()
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: self,
                                                              opaqueKeyboardCompatibility: opaqueKeyboardCompatibility))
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
        backstop.setCatchesTouches(false)
    }

    private func unmountKeyboardView() {
        hostingController?.willMove(toParent: nil)
        hostingView?.removeFromSuperview()
        hostingController?.removeFromParent()
        hostingController = nil
        hostingView = nil
        backstop.setCatchesTouches(true)
    }

    /// Spec 053 MF22: the Key2Text engine is one per process. Only the newest attached keyboard may drop its pending decode
    /// late: an older one that closes, is evicted or loses its field would drop the decode of the newer one.
    static func mayCancelSharedDecode(_ controller: KeyboardViewController?) -> Bool {
        let newest = attachedControllers.last { $0.value != nil }?.value
        return newest == nil || newest === controller
    }

    func inputValidity(for model: KeyboardModel) -> IOSInputMountValidity {
        let inPool = flightState.read().lifecycle.inPool
        return IOSInputMountValidity(
            isActiveMount: self.model === model && isKeyboardAttached && inPool && Self.secureInputSilenceOwner === self,
            controllerAlive: true, inPool: inPool
        )
    }

    fileprivate func ensureInputDiagnosticsStarted(for model: KeyboardModel) {
        startInputDiagnostics(for: model)
    }

    fileprivate func clearInputMountForDiagnostics() {
        mountID = nil
        flightState.update { $0.mountID = 0 }
    }

    private func startInputDiagnostics(for model: KeyboardModel) {
        guard model.canTraceInput else { return }
        if model.inputMountID != nil {
            // If a cross-process clear wiped the recorder snapshot while this active mount stayed alive,
            // reset and re-register this mount so heartbeats and 3x backspaceAtStart keep working.
            guard Self.secureInputSilenceOwner === self,
                  !IOSMemoryFlightRecorder.shared.hasActiveMount else { return }
            clearInputMountForDiagnostics()
            model.inputMountID = nil
            model.inputVCID = nil
        }
        reserveMountID()
        guard let mountID else { return }
        let vcID = flightState.read().lifecycle.vcID
        model.inputVCID = vcID
        model.inputMountID = mountID
        IOSMemoryFlightRecorder.shared.inputMounted(
            vcID: vcID, mountID: mountID, opaque: opaqueKeyboardCompatibility,
            hasFullAccess: hasFullAccess, bridgeReady: model.bridgeReadyForDiagnostics,
            rustMemoryEnabled: model.rustPersonalMemoryActive
        )
    }

    /// Spec 053 MF11: iOS keeps up to 10 hidden controllers alive without `deinit`
    /// (Build 202612121525: liveVC 10, liveModels 10). A hidden controller keeps only its
    /// `view` and the 270 pt height; the model and the SwiftUI tree are freed here.
    private func detachKeyboard(scheduleIdleUnload: Bool = true) {
        let wasEligible = model?.canTraceInput ?? false
        unmountKeyboardView()
        if wasEligible, let mountID {
            IOSMemoryFlightRecorder.shared.inputUnmounted(mountID: mountID, isInWindow: backstop.window != nil)
            IOSMemoryFlightRecorder.shared.flushInputPipeline()
        }
        mountID = nil
        model = nil
        letGo()  // closed, whether the container already left its window or leaves it later
        flightState.update { $0.hadModel = false }
        leavePool(scheduleIdleUnload: scheduleIdleUnload)
    }

    private func leavePool(scheduleIdleUnload: Bool = true) {
        flightState.update { $0.inPool = false }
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
        model?.enter(.later)
        // Spec 053: written synchronously before the unload, so it survives a following Jetsam kill.
        IOSMemoryFlightRecorder.shared.record(.memoryWarning)
        // Spec 053 MF14: UIKit sends the warning to every controller. Only the newest keyboard
        // trims the pool to itself, so the warning never leaves zero keyboards.
        if Self.attachedControllers.last?.value === self {
            let older = Self.attachedControllers.dropLast().compactMap(\.value)
            Self.attachedControllers.removeAll { $0.value !== self }
            older.forEach { $0.evict() }
        }
        // Spec 053 MF22: a keyboard nobody sees gives its model back too; the held controller stays held.
        if isOffScreen {
            let wasHeld = Self.held === self
            hideKeyboard(commitToHost: false)
            if wasHeld { Self.held = self }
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

/// `UITextDocumentProxy` as Taipo's `TextTarget`. Only `HostOutlet` holds one (Spec 065 Behavior 10).
final class ProxyTarget: TextTarget {
    /// `nil` once the controller is gone: writes are then dropped instead of touching freed memory.
    private let proxy: () -> UITextDocumentProxy?
    var onInputEvent: ((IOSInputPipelineEvent) -> Void)?
    /// Runs strictly AFTER `performMutation("insertText")` and `onEdited` complete (never inside
    /// `HostTextChangeGuard` and never adding any host context reads).
    var onDidInsert: (() -> Void)?
    var onWillMutate: (() -> Void)?
    /// Spec 065 Behavior 14: marked text goes into the field now.
    var onWillMark: (() -> Void)?
    var onDidMutate: (() -> Void)?
    /// Spec 062 TG7: text went to the host: an insert, or marked text made permanent.
    var onSend: (() -> Void)?
    /// Spec 065: the text of the field, without marked text, was changed.
    var onEdited: (() -> Void)?
    /// Spec 053 MF22: asked right before each write.
    var mayWrite: () -> Bool = { true }
    /// What `HostOutlet` just learned about the field. Reads no host.
    var fieldIsOrdinary: () -> Bool = { false }
    /// The last `insert` reached the host, and the field was an ordinary one right before the write. The host may change the
    /// field and call the keyboard inside `insertText`, so what the keyboard knows afterwards can be about another field.
    private(set) var lastInsertWasOrdinary = false
    /// Spec 053 MF13 unit-test seam: the method name of each write.
    private let onWrite: (String) -> Void

    init(proxy: @escaping () -> UITextDocumentProxy?, onWrite: @escaping (String) -> Void = { _ in }) {
        self.proxy = proxy
        self.onWrite = onWrite
    }

    private func performMutation(_ name: String, _ body: (UITextDocumentProxy) -> Void) {
        onInputEvent?(.proxyMutationAttempt)
        guard mayWrite(), let proxy = proxy() else {
            onInputEvent?(.proxyMissing)
            return
        }
        onWrite(name)
        onWillMutate?()
        defer { onDidMutate?() }
        body(proxy)
    }

    func insert(_ string: String) {
        onSend?()
        var inserted = false, isOrdinary = false
        performMutation("insertText") { proxy in
            onInputEvent?(.hostInsertCount)
            isOrdinary = fieldIsOrdinary()
            proxy.insertText(string)
            onInputEvent?(.insertExit)
            inserted = true
        }
        onEdited?()
        if inserted {
            onDidInsert?()
        }
        // At the end: an insert inside `insertText` set it for itself.
        lastInsertWasOrdinary = isOrdinary
    }
    func setMarked(_ string: String) {
        let count = string.utf16.count
        performMutation("setMarkedText") {
            onWillMark?()
            onInputEvent?(.setMarkedEnter)
            $0.setMarkedText(string, selectedRange: NSRange(location: count, length: 0))
            onInputEvent?(.setMarkedExit)
        }
    }
    func unmark() {
        onSend?()
        performMutation("unmarkText") {
            onInputEvent?(.unmarkText)
            $0.unmarkText()
        }
        onEdited?()
    }
    func deleteBackward() {
        performMutation("deleteBackward") {
            onInputEvent?(.deleteBackward)
            $0.deleteBackward()
        }
        onEdited?()
    }
    func moveCursor(by offset: Int) {
        performMutation("adjustTextPosition") {
            onInputEvent?(.adjustTextPosition)
            $0.adjustTextPosition(byCharacterOffset: offset)
        }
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
    static let key2TextEngine: IOSKey2TextEngine = {
        let engine = IOSKey2TextEngine()
        engine.mayRecordDiagnostics = { KeyboardViewController.mayRecordDiagnostics() }
        return engine
    }()
    /// Shared per-process lexicon so VC rebuilds never reload it.
    private static var cachedLexicon: Lexicon?
    /// Spec 068 NR16: one table of readings for the process, built when the first grid opens; a memory warning frees it.
    private static var cachedNearRanker: NearReadingRanker?
    private static var cachedRustNearRanker: NearReadingRanker?
    static var hasNearRankerForTesting: Bool { cachedNearRanker != nil || cachedRustNearRanker != nil }
    private static func nearRanker(_ decoder: Decoder) -> NearReadingRanker {
        if let lexicon = decoder.zhuyinLexicon {
            if let cachedRustNearRanker { return cachedRustNearRanker }
            cachedNearRanker = nil
            let ranker = NearReadingRanker(lexicon: lexicon, zeroFrequencyLogp: decoder.zhZeroFrequencyLogp)
            cachedRustNearRanker = ranker
            return ranker
        }
        cachedRustNearRanker = nil
        if let cachedNearRanker { return cachedNearRanker }
        let ranker = NearReadingRanker(syllables: decoder.singleCharacterSyllables())
        cachedNearRanker = ranker
        return ranker
    }

    /// Item #170: the keyboard follows the main app's 「跨 App 免跳轉語音待命」 switch (default ON).
    static func voiceS2Enabled(defaults: UserDefaults = IOSAppGroup.defaults) -> Bool {
        VoiceSettings(defaults: defaults).s2Enabled
    }

    /// Unit-test accessor for inspecting the process-wide cached `Lexicon`.
    static var cachedLexiconForTesting: Lexicon? { cachedLexicon }

    /// Releases lazily-built caches (single-character readings map) and returns freed malloc pages on memory warning.
    static func releaseMemoryWarningCaches() {
        cachedLexicon?.releaseCharacterReadingsCache()
        cachedNearRanker = nil
        cachedRustNearRanker = nil
        malloc_zone_pressure_relief(nil, 0)
    }

    @Published private(set) var candidates: [String] = []
    /// Spec 062 TG2: what the rail offers to lock (trial 「分段上字」 on): prefix words, then homophones.
    @Published private(set) var segmentPrefixes: [SegmentPrefixCandidate] = []
    /// Spec 069 CR3: the text of 「✓ 之前的東西」 on the rail; nil: no label.
    @Published private(set) var lockedText: String?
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
    /// Spec 062 TG7, Spec 069 SH9: grows whenever the keys of the draft change, text goes to the host, a part is locked,
    /// picked, taken back or decoded again, or the keyboard closes; never reset. A chip pressed before that is ignored. An
    /// answer of the model that only orders the candidates of the same keys does not count (Spec 051 Behavior 10).
    /// Published, so the rail is always rebuilt with the newest value.
    @Published var railEpoch = 0
    /// The keys the candidates are for, as a hash: nothing typed is kept here.
    private var railKeys = "".hashValue
    private var lastSegmentLockCount = 0
    /// Spec 063 US1: the line with the model name and the usage is on: the switch in 「開發者選項」 and Developer Mode.
    @Published private(set) var showsUsage = false
    let usageMonitor = KeyboardUsageMonitor(read: KeyboardModel.usageReadingForTesting ?? KeyboardUsageMonitor.Reading.current)
    private var isAppeared = false
    /// Spec 050 Behavior 10 / Spec 063 US1: off by default. Nothing in the draft rail depends on it.
    private(set) var developerModeEnabled = false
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
    /// Spec 054 Behavior 4: loaded (else selected) Key2Text model tag for the usage line.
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
    private let target: HostOutlet
    private let proxyTarget: ProxyTarget
    private var isVoiceInsertInFlight = false
    private var voiceInsertReachedProxy = false
    /// Cached from normal `isFieldSecure` flow (`true` only when host explicitly returned `false`).
    private(set) var cachedHostExplicitlyOrdinary = false
    /// The same, but it stays when the controller is gone. Only for the row of a keyboard that closes (Spec 053 MF21).
    private var lastAnswerWasOrdinary = false
    private var pauseWork: DispatchWorkItem?
    /// Model per-grain confidence scores shared with Spec 062 segmented commit to cut before the least certain grain.
    var spacebarConfidence: (revision: Int, tokens: [String], scores: [SpacebarConfidence.GrainScore])?
    private var voice: KeyboardVoiceController!
    private let key2TextSettings: IOSKey2TextSettings
    let keyHaptics: KeyboardKeyHaptics
    private var lastShiftTapTime: TimeInterval = 0
    private var pageBeforeSecureInput: KeyboardPage?
    /// Stops the Rust device check of this appearance (Spec 062 Behavior 9).
    private var rustProbe: RustCoreProbeCancellation?
    /// Spec 062: the store this keyboard opened, for the Developer Mode device check.
    private(set) var rustPersonalMemoryActive = false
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
    /// Spec 061 GL1–GL3: the developer trial flags, re-read with the other settings.
    @Published private(set) var glideSpeedMode: SpacebarGlideSpeedMode = .defaultMode
    private(set) var glideHapticStyle: SpacebarGlideHapticStyle = .defaultStyle
    /// Spec 061 BN1: the voice banner the user closed (✕, a key, or the 4 s timer) stays hidden
    /// until the banner changes.
    @Published private(set) var dismissedBanner: KeyboardVoiceBanner?
    private var bannerDismissWork: DispatchWorkItem?
    static let bannerAutoDismissSeconds: TimeInterval = 4
    /// Spec 060 SG1: true while the finger glides on the spacebar (idle only).
    @Published private(set) var isSpacebarGliding = false
    /// The threshold crossing and the first step arrive together: the start bump is that step's impact.
    private var glideStepTickSuppressed = false
    /// Unit-test seam for the style used for each glide tick.
    var glideHapticObserverForTesting: ((String, SpacebarGlideHapticStyle?) -> Void)?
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
    /// every tap; only `variant` shifts touches. Its `isSecureInput` flag is set only where the field changes its kind.
    private(set) var spatialCalibrator = SwitchableSpatialCalibrator(variant: .twoZone, isSecureInput: false)
    /// Spec 058 SB28 / Spec 059 TC1: numeric-only trial telemetry, one slot per variant.
    private(set) var spatialTelemetry = SpatialCalibrationTelemetryPair()
    private var rustSpatialPipeline: RustSpatialPipeline?
    private var rustSpatialLayoutReady = false
    /// `HSBKeyLayout` of the grid last resolved (built once per key grid and width).
    private var spatialLayoutCache: (keys: [KeyGeometry], width: Double, layout: HSBKeyLayout)?
    /// 1:1 synchronized layout-agnostic Top-3 soft key buffer for SoftKeyMix Key2Text models.
    private var spatialTouchBuffer = SpatialTouchBuffer()
    /// Suppresses self-triggered `textDidChange -> hostChanged()` callbacks caused by our own proxy writes.
    private var hostChangeGuard = HostTextChangeGuard()
    /// Spec 065: decides when the draft, a key, a tap or a late result may be written.
    private(set) var focusGate: DraftFocusGate!
    /// The last letter of the touch layer went straight into the field, not into a draft (Spec 080 Behavior 13).
    private var lastLetterWentIn = false
    private let trialSettings = GboardTrialSettings()
    /// Spec 054 Behavior 7: EN 26-key whole-sentence composition (empty unless EN AI is active).
    private(set) var englishComposition = EnglishKey2TextComposition()
    /// Unit-test seam (Spec 037 IV69): stands in for Full Access and the App Group container.
    static var voiceStoreForTesting: VoiceStore?
    /// Spec 063 US1: tests set a model name, so they do not need a bundled model. Always `nil` in the app.
    static var modelVariantTagForTesting: String?
    /// Spec 063: tests set the numbers, so the pictures are always the same. Always `nil` in the app.
    static var usageReadingForTesting: (() -> KeyboardUsageMonitor.Reading)?
    private var englishShownMarked = ""
    /// Unit-test seam (Spec 054 AB9): stands in for `textDocumentProxy.isSecureTextEntry`.
    var secureInputOverrideForTesting: Bool?
    /// Spec 060 WG1 unit-test seam: stands in for the proxy's text before the caret and selected text.
    var hostTextContextForTesting: (() -> (before: String?, selected: String?))?
    /// Unit-test seam (Spec 065 DF15): runs when a wait for the model ends, before the field is looked at again.
    var modelWaitEndedForTesting: (() -> Void)?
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

    init(controller: KeyboardViewController, notifier: DarwinNotifier, keyHaptics: KeyboardKeyHaptics? = nil) {
        let settings = IOSKey2TextSettings()
        key2TextSettings = settings
        self.keyHaptics = keyHaptics ?? KeyboardKeyHaptics(settings: settings)
        self.controller = controller
        IOSMemoryFlightRecorder.shared.modelDidInit()
        let host = ProxyTarget(proxy: { [weak controller] in controller?.hostProxy },
                               onWrite: { [weak controller] in controller?.hostWriteObserverForTesting?($0) })
        proxyTarget = host
        var ordinaryField: () -> Int? = { nil }, document: () -> UUID? = { nil }, mayTakeKey: (UUID?) -> Bool = { _ in true }
        target = HostOutlet(host: host) { ordinaryField() } document: { document() } mayTakeKey: { mayTakeKey($0) }
        bundledSupportsSoftKeyMix = IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix()
        knownCalibrationResetGeneration = key2TextSettings.gripCalibrationResetGeneration
        let variant = key2TextSettings.spatialCalibrationVariant
        let snapshot = Self.hsbSessionCache.restoredSnapshot(
            disk: key2TextSettings.readHierarchicalCalibrationSnapshot(),
            generation: knownCalibrationResetGeneration
        )
        rustSpatialPipeline = RustInputSettings.backend(
            forKey: RustInputSettings.spatialPipeline, in: IOSAppGroup.defaults,
            developerMode: settings.developerModeEnabled, isSecureInput: isSecureInput
        ) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return nil }
            return RustSpatialPipeline(snapshot: data)
        }
        spatialCalibrator = SwitchableSpatialCalibrator(
            variant: variant,
            isSecureInput: false,
            twoZone: TouchOffsetCalibrator(snapshot: key2TextSettings.readGripCalibrationSnapshot()),
            hierarchical: HierarchicalSpatialCalibrator(snapshot: rustSpatialPipeline == nil ? snapshot : .empty)
        )
        spatialTelemetry = key2TextSettings.readSpatialCalibrationTelemetry()
        focusGate = DraftFocusGate(owner: self) { delay, act in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(act) }
        }
        ordinaryField = { [weak self] in
            MainActor.assumeIsolated { self.flatMap { $0.mayReachHost ? $0.focusGate.ordinaryField() : nil } }
        }
        host.mayWrite = { [weak self] in MainActor.assumeIsolated { self?.mayReachHost ?? false } }
        document = { [weak self] in MainActor.assumeIsolated { self?.hostDocument } }
        mayTakeKey = { [weak self] id in MainActor.assumeIsolated { self?.focusGate.mayWriteKey(into: id) ?? true } }
        focusGate.onDraftDrop = { [weak self] reason in
            switch reason {
            case .focusMismatch: self?.traceInput(.dropFocusMismatch)
            case .focusTimeout: self?.traceInput(.dropFocusTimeout)
            case .documentChanged: self?.traceInput(.dropDocChanged)
            }
        }
        focusGate.onHeldBack = { [weak self] in
            guard let self else { return }
            self.controller?.recordCutLink(of: self)
        }
        focusGate.onWaitingKeysDrop = { [weak self] in self?.holdInput(.keyDroppedCount, count: $0) }
        target.onRefusal = { [weak self] reason in
            MainActor.assumeIsolated {
                switch reason {
                case .notOrdinary: self?.traceInput(.rejectOutletNotOrdinary)
                case .epochChanged: self?.traceInput(.rejectOutletEpoch)
                case .documentMismatch, .documentUnknown: self?.traceInput(.rejectOutletDocMismatch)
                }
            }
        }
        reloadSettings()
        host.onInputEvent = { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.traceInput(event)
                if event == .proxyMissing, self.isVoiceInsertInFlight {
                    self.traceVoiceTimeline(.voiceProxyMissing)
                }
            }
        }
        host.fieldIsOrdinary = { [weak self] in
            MainActor.assumeIsolated { self.map { !$0.isSecureInput && $0.cachedHostExplicitlyOrdinary } ?? false }
        }
        host.onDidInsert = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isVoiceInsertInFlight {
                    self.voiceInsertReachedProxy = true
                }
                self.recordSendSucceededDiagnostics()
            }
        }
        host.onSend = { [weak self] in
            MainActor.assumeIsolated {
                self?.railEpoch += 1
            }
        }
        host.onWillMutate = { [weak self] in
            MainActor.assumeIsolated {
                self?.focusGate.willWrite()
                self?.hostChangeGuard.beginSelfMutation(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        host.onWillMark = { [weak self] in MainActor.assumeIsolated { self?.focusGate.marksDraft() } }
        host.onEdited = { [weak self] in MainActor.assumeIsolated { self?.focusGate.edited() } }
        host.onDidMutate = { [weak self] in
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
                                      userDictionaryURL: support.appendingPathComponent("Taipo/user.json"),
                                      personalMemory: IOSRustPersonalMemory.provider(isSecureInput: { [weak self] in
                                          Thread.isMainThread ? MainActor.assumeIsolated { self?.isSecureInput ?? true } : true
                                      }),
                                      zhuyinLexicon: RustInputSettings.backend(
                                          forKey: RustInputSettings.zhuyinLexicon, in: IOSAppGroup.defaults,
                                          developerMode: settings.developerModeEnabled, isSecureInput: isSecureInput
                                      ) { ZhuyinLexiconProvider.rust })
            if decoder.zhuyinLexicon != nil {
                lexicon.releaseCharacterReadingsCache()
                Self.cachedNearRanker = nil
            }
            rustPersonalMemoryActive = decoder.usesRustPersonalMemory
            // OD6: the iOS keyboard does not learn; Secure Input red line disables Key2Text & learning.
            let session = CompositionSession(
                decoder: decoder,
                isLearningEnabled: { false },
                wholeSentenceKey2Text: { [weak self] in
                    MainActor.assumeIsolated { self.map { $0.isKey2TextActive || $0.keepsDraftWhole } ?? false }
                },
                isSecureInput: { [weak self] in
                    MainActor.assumeIsolated { self?.isSecureInput ?? false }
                },
                keepPunctuationInComposition: { [weak self] in
                    MainActor.assumeIsolated { self?.isTrialEnabled(.punctuationStays) ?? false }
                },
                spacesMixedText: true,
                keepsShownTextWhileEditing: true
            )
            session.usesConfirmedDraftRail = true
            session.maySend = { [weak self] in MainActor.assumeIsolated { self?.maySendDraft ?? true } }
            bridge = KeyboardBridge(session: session, target: target)
            bridge?.isFieldEmptied = { [weak self] in MainActor.assumeIsolated { self?.focusGate.isEmptied ?? false } }
            if let bridge { inlineDraft.attach(bridge: bridge, lexicon: decoder) }
            inlineDraft.nearRanker = { Self.nearRanker(decoder) }
        } catch {
            status = "詞庫載入失敗"
        }
        // Item #170 Pure S2: the 1st 「說」 jumps to Taipo; later taps inside a live S2 session send `.start`.
        voice = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { [weak controller] in KeyboardModel.voiceStoreForTesting != nil || controller?.hasFullAccess ?? false },
            store: {
                KeyboardModel.voiceStoreForTesting ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: IOSAppGroup.id)
                    .map { VoiceStore(container: DirectoryContainer(url: $0.appendingPathComponent("voice"))) }
            },
            s2Enabled: { KeyboardModel.voiceS2Enabled() },
            now: { Date().timeIntervalSince1970 },
            newSessionID: { UUID().uuidString },
            responders: { [weak controller] in controller?.responderKinds() ?? [] },
            open: { [weak controller] route, url in controller?.open(route, url) },
            notifier: notifier,
            document: { [weak self] in self?.hostDocument },
            insert: { [weak self] text, field in self?.performVoiceInsert(text, into: field) ?? false },
            commitComposition: { [weak self] in
                self?.exitSegmentEditIfNeeded()
                self?.commitAnyComposition()
            },
            mayInsert: { [weak self] in (self?.enter(.later) ?? false) && (self?.focusGate.mayInsertResult() ?? false) },
            hasDraft: { [weak self] in self.map { $0.isDraftOpen || $0.focusGate.hasWaitingKeys } ?? false },
            onDiagnostic: { [weak self] event in
                MainActor.assumeIsolated { self?.handleVoiceDiagnostic(event) }
            }),
            memory: KeyboardModel.voiceMemory)
        wireInlineDraft()
        // Built on a heal too, which is not this controller's own event: never takes the silence.
        enter(.later)
        focusGate.match()
        KeyboardViewController.applySecureInputSilence(isSecureInput, from: controller, model: self, claim: false)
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

    /// Spec 071 Behavior 7 (trial on): the model stopped in the middle of a sentence: it is still sent once, as a whole.
    private var keepsDraftWhole: Bool {
        isTrialEnabled(.punctuationStays) && !isSecureInput && bridge?.session.isWholeSentenceDraft == true
    }

    /// Spec 054 Behavior 5: EN 26-key Key2Text slip rescue is on for the current input.
    var isKey2TextActiveForEnglish: Bool {
        key2TextEnabled
            && enKey2TextEnabled
            && !isSecureInput
            && activePage == .english
            && Self.key2TextEngine.isModelBundled
            && !Self.key2TextEngine.isHeldByMemoryWarning
            && Self.key2TextEngine.selectedModelVariant?.correctsEnglish == true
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

    // MARK: - Spec 065 Behavior 10: the entrance

    /// Who asks. `closing`: the proxy may no longer tell about the field, so only a password field counts.
    /// `key`: a key of the user that asks `DraftFocusGate.waits` before it does anything.
    enum Event { case user, key, host, later, closing }

    /// The first step of every key, tap, reply, timer and report: false in a password field. The change to or from one is
    /// made here (`fieldBecameSecure`), before anything else looks at the draft, asks the model or writes diagnostics.
    /// Spec 058 SB27: a key or a tap of the user tells which keyboard is in front and may lift the silence. A key that waited
    /// told it when it was pressed (Spec 053 MF22), and a notice of the host tells nothing about the user.
    /// Spec 053 MF22: also false behind a link that iOS cut (`user`; only the question about the field is asked then), and off
    /// screen for what comes late (`later`): the draft waits as it is. A `key` is not refused: the gate keeps it until it may write.
    @discardableResult
    func enter(_ event: Event) -> Bool {
        let isOrdinary = focusGate.enter(closing: event == .closing), isPress = event == .user || event == .key
        if isPress { lastInput = .now }
        KeyboardViewController.applySecureInputSilence(!isOrdinary, from: controller, model: self,
                                                       claim: isPress && !focusGate.isReplaying && controller?.shows(self) == true)
        // A key asks about its field itself (`onHeldBack`).
        if isPress, let controller, controller.refusesKeyBehindCutLink(), event == .user {
            if asksField() { controller.recordCutLink(of: self) }
            return false
        }
        return isOrdinary && !(event == .later && controller?.isOffScreen == true)
    }

    /// Spec 053 MF22: behind a cut link there is no field, and off screen nobody sees it. The draft stays, and nothing counts
    /// as sent. A normal close may come after the container left its window; it is not off screen then, and its commit is written.
    var mayReachHost: Bool {
        guard let controller else { return false }
        return !controller.isHostLinkCut && !controller.isOffScreen
    }

    /// Spec 053 MF22: what also works in a password field asks this too: `enter(.user)` is false for both.
    private var isLinkCut: Bool { controller?.isHostLinkCut == true }

    /// Spec 053 MF22: one look at the field for an event that writes nothing. True: surely an ordinary field, and the focus does
    /// not move.
    func asksField() -> Bool {
        enter(.host)
        focusGate.look()
        KeyboardViewController.applySecureInputSilence(isSecureInput, from: controller, model: self, claim: false)
        return controller?.isDiagnosticFieldConfirmed(for: self) == true
    }

    /// The only way to wait: what comes later enters first, and does nothing in a password field.
    func later(_ delay: TimeInterval, _ act: @escaping @MainActor (KeyboardModel) -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.enter(.later) else { return }
                act(self)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return work
    }

    /// The only way to take a reply of the engine, for the same reason.
    func reply<T>(_ act: @escaping @MainActor @Sendable (KeyboardModel, T) -> Void) -> @Sendable (T) -> Void {
        { [weak self] value in
            MainActor.assumeIsolated {
                guard let self, self.enter(.later) else { return }
                act(self, value)
            }
        }
    }

    var inputVCID: Int?
    var inputMountID: Int?
    var isFocusSettledForDiagnostics: Bool { focusGate.isFocusSettledForDiagnostics }
    /// Pure in-memory diagnostic eligibility (1.1 (29) R3): returns on line 1 when Developer Mode is off,
    /// NEVER calls the host proxy, and requires explicitly ordinary field + settled focus.
    var canTraceInput: Bool {
        guard key2TextSettings.developerModeEnabled else { return false }
        return cachedHostExplicitlyOrdinary && !isSecureInput && focusGate.isFocusSettledForDiagnostics && focusGate.mayCount(nil)
    }
    private var mayRecordAfterHost: Bool {
        key2TextSettings.developerModeEnabled && lastAnswerWasOrdinary && !isSecureInput && focusGate.isFocusSettledForDiagnostics
    }
    var bridgeReadyForDiagnostics: Bool { bridge != nil }

    /// `origin`: of the finger it is about, when there is one.
    func traceInput(_ event: IOSInputPipelineEvent, of origin: KeyTouchOrigin? = nil, count: Int = 1, elapsedMs: Int = 0) {
        guard key2TextSettings.developerModeEnabled, canTraceInput, focusGate.mayCount(origin) else { return }
        let validity = event.recordsSendBoundary ? currentMountValidityForDiagnostics() : nil
        IOSMemoryFlightRecorder.shared.countInput(event, count: count, elapsedMs: elapsedMs,
                                                  mountID: inputMountID, vcID: inputVCID, validity: validity)
    }

    /// Spec 053 MF20: what happened to a key while its field was not known, or without asking the host for it. Counted when the
    /// next finger lands in a confirmed ordinary field, and forgotten when the field turns out to be a password field.
    private var heldInput: [IOSInputPipelineEvent: Int] = [:]

    func holdInput(_ event: IOSInputPipelineEvent, of origin: KeyTouchOrigin? = nil, count: Int = 1) {
        guard key2TextSettings.developerModeEnabled, !isSecureInput, focusGate.mayCount(origin) else { return }
        heldInput[event, default: 0] += count
    }

    /// After `enter(.user)` and `match`.
    private func traceHeldInput() {
        guard !heldInput.isEmpty, canTraceInput else { return }
        let held = heldInput
        heldInput = [:]
        for (event, count) in held { traceInput(event, count: count) }
    }

    func traceDelay(_ delay: IOSInputDelay, seconds: TimeInterval, of origin: KeyTouchOrigin?) {
        guard key2TextSettings.developerModeEnabled, canTraceInput, focusGate.mayCount(origin), seconds.isFinite else { return }
        let limit = Double(Int32.max)
        IOSMemoryFlightRecorder.shared.recordDelay(delay, ms: Int(min(max(seconds * 1_000, 0), limit).rounded()))
    }

    private func takesKey() -> Bool {
        if focusGate.takesKey() { return true }
        holdInput(.keyDroppedCount)
        return false
    }

    private func keepsDraftFromSending() -> Bool {
        guard focusGate.keepsDraftFromSending() else { return false }
        holdInput(.sendKeptCount)
        return true
    }

    private func currentMountValidityForDiagnostics() -> IOSInputMountValidity {
        controller?.inputValidity(for: self) ?? IOSInputMountValidity(isActiveMount: false, controllerAlive: false, inPool: false)
    }

    private func recordSendSucceededDiagnostics() {
        guard key2TextSettings.developerModeEnabled, canTraceInput else { return }
        IOSMemoryFlightRecorder.shared.recordSendSucceeded(
            mountID: inputMountID,
            vcID: inputVCID,
            validity: currentMountValidityForDiagnostics()
        )
    }

    /// `field`: a result that goes in by itself, only into the field where the user finished it (Spec 037 OD20). Nil: the
    /// user tapped the button, for the field of now.
    private func performVoiceInsert(_ text: String, into field: UUID?) -> Bool {
        voiceInsertReachedProxy = false
        isVoiceInsertInFlight = true
        defer { isVoiceInsertInFlight = false }
        // `sendDraft` asks for the text after the host has told its field: much may have happened until then.
        let accepted = target.sendDraft(from: field ?? hostDocument) { voice.mayStillWrite ? text : nil }
        if accepted, !voiceInsertReachedProxy {
            traceVoiceTimeline(.voiceDeletedWithoutInsert)
        }
        return accepted
    }

    private func traceVoiceTimeline(
        _ kind: IOSTimelineEventKind,
        isVisible: Bool? = nil,
        reason: IOSVoiceCheckReason? = nil,
        ageSec: Int? = nil,
        claimMode: IOSVoiceClaimMode? = nil
    ) {
        guard key2TextSettings.developerModeEnabled, canTraceInput else { return }
        IOSMemoryFlightRecorder.shared.recordVoiceEvent(
            kind,
            mountID: inputMountID,
            vcID: inputVCID,
            validity: currentMountValidityForDiagnostics(),
            isVisible: isVisible,
            voiceReason: reason,
            voiceAgeSec: ageSec,
            voiceClaimMode: claimMode
        )
    }

    private func handleVoiceDiagnostic(_ event: KeyboardVoiceDiagnosticEvent) {
        guard key2TextSettings.developerModeEnabled, canTraceInput else { return }
        func mapReason(_ outcome: VoiceCheckOutcome) -> IOSVoiceCheckReason {
            switch outcome {
            case .noFile: .noFile
            case .staleExpired: .staleExpired
            case .alreadyInserted: .alreadyInserted
            case .deferredToButton: .deferredToButton
            case .autoClaiming: .autoClaiming
            case .manualClaiming: .manualClaiming
            case .skippedSecure: .skippedSecure
            case .skippedNoFullAccess: .skippedNoFullAccess
            }
        }
        func mapMode(_ trigger: VoiceClaimTrigger) -> IOSVoiceClaimMode {
            switch trigger {
            case .auto: .auto
            case .manual: .manual
            }
        }
        switch event {
        case let .notifyReceived(isVisible):
            traceVoiceTimeline(.voiceNotifyReceived, isVisible: isVisible)
        case let .checkResult(outcome, ageSec):
            traceVoiceTimeline(.voiceCheckResult, reason: mapReason(outcome), ageSec: ageSec)
        case let .resultRemoved(mode, _):
            traceVoiceTimeline(.voiceResultRemoved, claimMode: mapMode(mode))
        case let .insertAttempt(mode, _):
            traceVoiceTimeline(.voiceInsertAttempt, claimMode: mapMode(mode))
        case let .insertReturned(mode, _):
            traceVoiceTimeline(.voiceInsertReturned, claimMode: mapMode(mode))
        case let .insertRejected(mode, _):
            traceVoiceTimeline(.voiceInsertRejected, claimMode: mapMode(mode))
        case let .restoreSucceeded(mode):
            traceVoiceTimeline(.voiceRestoreSucceeded, claimMode: mapMode(mode))
        case let .restoreFailed(mode):
            traceVoiceTimeline(.voiceRestoreFailed, claimMode: mapMode(mode))
        }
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
        enter(.user)
        focusGate.match()
        if let resolved = resolveRustTouch(x: x, y: y, keys: keys, keyboardWidth: keyboardWidth,
                                           softKeys: isSoftKeyMixActive) {
            return resolved
        }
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

    /// Spec 080 Behavior 13: fingers go down. The field as it is before the letter of an earlier finger goes in, with the
    /// recording that runs in it. It writes nothing and lets no waiting key go.
    func fingersLand() -> KeyTouchOrigin {
        enter(.user)
        var origin = focusGate.touchOrigin()
        // The test field must tell the very identifier of the touch: what is unknown now is never recorded.
        if let document = origin.document, let field = profilingField, field.document == document {
            origin.recording = Self.activeProfilingBridge?.recording(in: field)
        }
        return origin
    }

    /// Spec 053 MF20: a finger goes down on a key that goes in wherever the focus is when it lifts. Only for the counts.
    func controlTouchDown() -> KeyTouchOrigin {
        enter(.user)
        return focusGate.touchOrigin()
    }

    /// What that finger does, or does not do. Nothing is counted when a password field came since it went down.
    func handleControlTouch(_ origin: KeyTouchOrigin?, _ act: () -> Void) {
        enter(.user)
        focusGate.counting(origin, act)
    }

    /// The field of one of these fingers, once the letter before it is in: a code field may have moved the focus on, and then
    /// this letter belongs there. It keeps the recording only in the field where it landed. `afterLetter`: this finger made that
    /// letter go in just now, so the focus may still move on.
    func beginKeyTouch(landed: KeyTouchOrigin, afterLetter: Bool = false) -> KeyTouchOrigin {
        enter(.user)
        focusGate.match()
        if key2TextSettings.developerModeEnabled { reloadSettingsIfStale() }  // looks for a clear before this finger is counted
        traceHeldInput()
        var origin = focusGate.touchOrigin()
        if origin.isSameField(as: landed) { origin.recording = landed.recording }
        origin.mayMoveOn = afterLetter && lastLetterWentIn && !isDraftOpen && !isSecureInput
        return origin
    }

    /// Spec 080 Behavior 14: one deletion of the finger that went down on `⌫` at `origin`. False: the finger deletes nothing
    /// more. Its field was left, or it went down while the focus moved: then no later field can be told from its own.
    func holdBackspace(from origin: KeyTouchOrigin, isControlTap: Bool = false) -> Bool {
        guard enter(.key) || isSecureInput else { return false }
        guard !focusGate.hasLeft(origin) else { return false }
        focusGate.during(origin) {
            if activePage == .zhuyin { press(.backspace) } else { pressDirectBackspace(isControlTap: isControlTap) }
        }
        return !origin.isOnTheWay && !focusGate.hasLeft(origin)
    }

    /// Commits a resolved Zhuyin grid touch and updates grip calibration. `waited`: the letter goes in later than the finger
    /// left, so it is not recorded.
    func commitResolvedZhuyinTouch(_ resolution: TouchResolution, needsHaptic: Bool = true, waited: Bool = false) {
        guard enter(.key) || isSecureInput else { return }  // Spec 058 SB27: the field may have changed between resolve and commit.
        lastLetterWentIn = false  // it goes into the draft
        focusGate.during(resolution.origin) {
            // Nothing is recorded before the field of the key is known: it may be a password field.
            if focusGate.waits({ [unowned self] in
                self.commitResolvedZhuyinTouch(resolution, needsHaptic: needsHaptic, waited: true)
            }) {
                holdInput(.focusWaitCount)
                return
            }
            focusGate.match()
            guard takesKey() else { return }
            countProfilingTouch(.sent, of: resolution.origin)
            if waited { countProfilingTouch(.notRecorded, of: resolution.origin) }
            if !waited { recordProfilingTap(resolution, mode: "zh", horizontalPadding: Double(GboardKeyboardMetrics.horizontalPadding)) }
            recordCalibrationTap(resolution.tapObservation)
            let softKey = (isSoftKeyMixActive && !isSecureInput) ? resolution.softKey : nil
            press(.char(resolution.key), softKey: softKey, needsHaptic: needsHaptic)
        }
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
        enter(.user)
        focusGate.match()
        if let resolved = resolveRustTouch(x: x, y: y, keys: keys, keyboardWidth: keyboardWidth,
                                           softKeys: isKey2TextActiveForEnglish && softKeyMixEnabled) {
            return resolved
        }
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
    func commitResolvedEnglishTouch(_ resolution: TouchResolution, needsHaptic: Bool = true) {
        guard enter(.key) || isSecureInput else { return }  // Spec 058 SB27: the field may have changed between resolve and commit.
        let text = shiftState != .off
            ? String(resolution.key).uppercased()
            : String(resolution.key)
        let before = target.keysWritten
        focusGate.during(resolution.origin) { commitEnglishTouch(resolution, as: text, needsHaptic: needsHaptic) }
        lastLetterWentIn = target.keysWritten != before
    }

    /// `text` is the letter as Shift was when the finger left it, also when the key waits. Recorded only once the
    /// field of the key is known: it may be a password field. `waited`: as for a Zhuyin key.
    private func commitEnglishTouch(_ resolution: TouchResolution, as text: String, needsHaptic: Bool, waited: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in
            self.commitEnglishTouch(resolution, as: text, needsHaptic: needsHaptic, waited: true)
        }) {
            holdInput(.focusWaitCount)
            return
        }
        focusGate.match()
        guard takesKey() else { return }
        countProfilingTouch(.sent, of: resolution.origin)
        if waited { countProfilingTouch(.notRecorded, of: resolution.origin) }
        if !waited { recordProfilingTap(resolution, mode: "en", horizontalPadding: Double(GboardKeyboardMetrics.englishHorizontalPadding)) }
        recordCalibrationTap(resolution.tapObservation)
        typeEnglishCharacter(text, softKey: resolution.softKey, needsHaptic: needsHaptic)
    }

    /// Spec 054 Behavior 5–7: one EN 26-key letter. EN AI active: joins the whole-sentence
    /// composition with its Top-3 soft key. Otherwise (disabled, Secure Input, no model):
    /// exactly the original `insertDirect(text, resetOneShotShift: true)`.
    func typeEnglishCharacter(_ text: String, softKey: Key2TextSoftKey? = nil, needsHaptic: Bool = true) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in self.typeEnglishCharacter(text, softKey: softKey, needsHaptic: needsHaptic) }) {
            holdInput(.focusWaitCount)
            return
        }
        reloadSettingsIfStale()
        focusGate.match()
        guard takesKey() else { return }
        if englishComposition.isEmpty, !isSecureInput {
            Self.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }
        guard isKey2TextActiveForEnglish, text.count == 1, let ch = text.first, ch.isASCII, ch.isLetter else {
            insertDirect(text, resetOneShotShift: true, needsHaptic: needsHaptic)
            return
        }
        dismissBannerOnTyping()
        exitSegmentEditIfNeeded()
        triggerHaptic(for: ch, needsHaptic: needsHaptic)
        if bridge?.session.buffer.isEmpty == false || englishComposition.isFull, keepsDraftFromSending() { return }
        if bridge?.session.buffer.isEmpty == false {
            commitAnyComposition()
        }
        if englishComposition.isFull {
            commitEnglishComposition()
        }
        if focusGate.waits({ [unowned self] in self.typeEnglishCharacter(text, softKey: softKey, needsHaptic: false) }) {
            holdInput(.focusWaitCount)
            return
        }
        guard takesKey() else { return }
        if shiftState == .once {
            shiftState = .off
        }
        // The field may have changed while the last sentence went out.
        guard enter(.key) else { return target.insert(text) }
        let wasEmpty = englishComposition.isEmpty
        englishTypingPrefix = ""
        let isLost = target.losesKey {
            englishComposition.append(ch, softKey: softKeyMixEnabled ? softKey : nil)
            refreshEnglishMarked()
        }
        if isLost { target.insert(text) }
        guard !isSecureInput else { return }
        update()
        if wasEmpty {
            Self.key2TextEngine.prewarmIfNeeded()
        }
        scheduleEnglishConversion()
    }

    private func observeConfirmation(_ event: IOSInputPipelineEvent) {
        guard key2TextSettings.developerModeEnabled, canTraceInput else { return }
        traceInput(event)
        if !isEnglishComposing, bridge?.session.buffer.isEmpty != false {
            traceInput(.commitEmptyDraft)
        }
    }

    func press(_ key: Key, softKey: Key2TextSoftKey? = nil, needsHaptic: Bool = true,
               isControlTap: Bool = false, confirming: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in
            self.press(key, softKey: softKey, needsHaptic: needsHaptic, isControlTap: isControlTap, confirming: confirming)
        }) {
            holdInput(.focusWaitCount)
            return
        }
        focusGate.match()
        if case .char(let ch) = key {
            triggerHaptic(for: ch, needsHaptic: needsHaptic)
        } else {
            triggerHaptic(needsHaptic: needsHaptic)
        }
        let documentBeforeKey = hostDocument, epochBeforeKey = railEpoch
        dismissBannerOnTyping()
        collapseDraftPicker()
        reloadSettingsIfStale()
        // After the look for a clear, which keeps only what is counted later (Spec 053 MF19).
        if isControlTap { traceInput(.controlButtonTapCount) }
        if confirming { observeConfirmation(.confirmKeyEnter) }
        focusGate.match()
        guard takesKey() else { return }
        if sendsDraft(key), keepsDraftFromSending() { return }

        switch key {
        case .backspace:
            cancelPendingCalibrationTap()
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
            cancelPendingCalibrationTap()
            spatialTouchBuffer.clear()
            directPassThrough(key)
            return
        }

        guard let bridge else {
            spatialTouchBuffer.clear()
            directPassThrough(key)
            return
        }

        // Bounded synchronous commit-wait on Enter / punctuation when Key2Text hasn't converted yet. The field changed
        // during that wait: the key starts over there.
        guard finishKey2TextBeforeCommitIfNeeded(for: key) else { return press(key, softKey: softKey, needsHaptic: false) }

        let bufferBefore = bridge.session.buffer
        let wasEmpty = bufferBefore.isEmpty
        if wasEmpty {
            Self.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }

        // The field may change while the key is written.
        if target.losesKey({ pressBridge(key, using: bridge) }) { directPassThrough(key) }
        guard !isSecureInput else { return }
        // The key began a draft: the last one had ended, however it did, or was full and went out with this key.
        // Backspace begins none; it may take back a step (Spec 069 SH16), which also counts in `railEpoch`.
        if wasEmpty || (key != .backspace && railEpoch != epochBeforeKey && bridge.session.buffer.count == 1) {
            draftStartDocument = documentBeforeKey
        }
        keepTouches(of: bufferBefore, appended: isSoftKeyMixActive ? softKey : nil, isBackspace: key == .backspace)
        update(railTyping: bufferBefore != bridge.session.buffer && !bridge.session.buffer.isEmpty ? true : nil)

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

    private func sendsDraft(_ key: Key) -> Bool {
        switch key {
        case .enter: true
        case .punctuation: !isTrialEnabled(.punctuationStays)
        default: false
        }
    }

    /// The touches follow the keys of the draft. Spec 069 SH16: Backspace that took back a step brings back the touches
    /// of that time.
    private func keepTouches(of previousBuffer: String, appended softKey: Key2TextSoftKey? = nil, isBackspace: Bool) {
        guard let session = bridge?.session else { return }
        if isBackspace, let touches = session.draftTouches {
            spatialTouchBuffer.adopt(touches, isSecureInput: isSecureInput)
        } else {
            spatialTouchBuffer.reconcile(previousBuffer: previousBuffer, currentBuffer: session.buffer,
                                         appendedSoftKey: softKey, isSecureInput: isSecureInput)
        }
    }

    func pressPunctuation(_ char: Character, needsHaptic: Bool = true, isControlTap: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in self.pressPunctuation(char, needsHaptic: needsHaptic, isControlTap: isControlTap) }) {
            holdInput(.focusWaitCount)
            return
        }
        exitSegmentEditIfNeeded()
        focusGate.match()
        if isSecureInput || activePage != .zhuyin {
            if isControlTap { traceInput(.controlButtonTapCount) }
            // Only the direct-insert branch fires here; `press(.punctuation)` fires its own haptic.
            triggerHaptic(needsHaptic: needsHaptic)
            if keepsDraftFromSending() { return }
            confirmPendingCalibrationTap(forcePersist: true)
            if isComposing {
                if isEnglishComposing {
                    if commitEnglishComposition(appending: String(char)) { return }
                } else {
                    commitAnyComposition()
                }
                if focusGate.waits({ [unowned self] in self.pressPunctuation(char, needsHaptic: false) }) {
                    holdInput(.focusWaitCount)
                    return
                }
            }
            target.insert(String(char))
            return
        }
        press(.punctuation(char), needsHaptic: needsHaptic, isControlTap: isControlTap)
    }

    /// Direct character insertion for English QWERTY and Numbers/Symbols sub-layouts.
    /// `isEmoji`: it goes into the recents once it was written into a field that the host calls ordinary, also when it waited.
    func insertDirect(_ text: String, resetOneShotShift: Bool = false, needsHaptic: Bool = true, isControlTap: Bool = false,
                      isEmoji: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in
            self.insertDirect(text, resetOneShotShift: resetOneShotShift, needsHaptic: needsHaptic, isControlTap: isControlTap,
                              isEmoji: isEmoji)
        }) {
            holdInput(.focusWaitCount)
            return
        }
        dismissBannerOnTyping()
        exitSegmentEditIfNeeded()
        reloadSettingsIfStale()
        // Homing bumps only exist on letter pages; Numbers/Symbols keep the standard click.
        let isLetterPage = activePage == .english || activePage == .zhuyin
        triggerHaptic(for: isLetterPage && text.count == 1 ? text.first : nil, needsHaptic: needsHaptic)
        focusGate.match()
        if isControlTap { traceInput(.controlButtonTapCount) }
        if keepsDraftFromSending() { return }
        if isComposing {
            commitAnyComposition()
            if focusGate.waits({ [unowned self] in
                self.insertDirect(text, resetOneShotShift: resetOneShotShift, needsHaptic: false, isEmoji: isEmoji)
            }) {
                holdInput(.focusWaitCount)
                return
            }
        }
        guard takesKey() else { return }
        target.insert(text)
        if isEmoji, proxyTarget.lastInsertWasOrdinary { emojiRecents.record(text) }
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

    func pressDirectBackspace(isControlTap: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in self.pressDirectBackspace(isControlTap: isControlTap) }) {
            holdInput(.focusWaitCount)
            return
        }
        collapseDraftPicker()
        focusGate.match()
        guard takesKey() else { return }
        if isControlTap { traceInput(.controlButtonTapCount) }
        cancelPendingCalibrationTap()
        if !isComposing || isEnglishComposing {
            triggerHaptic()
            // `press(.backspace)` counts the composing Zhuyin case itself.
            recordSpatialTelemetryBackspace()
        }
        if isEnglishComposing {
            let isLost = target.losesKey {
                englishComposition.deleteBackward()
                refreshEnglishMarked()
            }
            if isLost { target.deleteBackward() }
            guard !isSecureInput else { return }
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

    func pressDirectSpace(needsHaptic: Bool = true, isControlTap: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in self.pressDirectSpace(needsHaptic: needsHaptic, isControlTap: isControlTap) }) {
            holdInput(.focusWaitCount)
            return
        }
        focusGate.match()
        collapseDraftPicker()
        if activePage != .zhuyin || isSecureInput { triggerHaptic(needsHaptic: needsHaptic) }
        englishTypingPrefix = ""
        if activePage == .zhuyin && !isSecureInput {
            press(.space, needsHaptic: needsHaptic, isControlTap: isControlTap)
        } else if isEnglishComposing && isKey2TextActiveForEnglish {
            if isControlTap { traceInput(.controlButtonTapCount) }
            // Spec 054 Behavior 7: Space stays in the composition so v4 sees the whole sentence.
            confirmPendingCalibrationTap(forcePersist: false)
            if englishComposition.isFull {
                if keepsDraftFromSending() { return }
                if commitEnglishComposition(appending: " ") { return }
                if focusGate.waits({ [unowned self] in self.pressDirectSpace(needsHaptic: false) }) {
                    holdInput(.focusWaitCount)
                    return
                }
                target.insert(" ")
                return
            }
            let isLost = target.losesKey {
                englishComposition.appendSpace()
                refreshEnglishMarked()
            }
            if isLost { target.insert(" ") }
            guard !isSecureInput else { return }
            update()
            scheduleEnglishConversion()
        } else {
            if isControlTap { traceInput(.controlButtonTapCount) }
            if keepsDraftFromSending() { return }
            confirmPendingCalibrationTap(forcePersist: false)
            if isComposing {
                commitAnyComposition()
                if focusGate.waits({ [unowned self] in self.pressDirectSpace(needsHaptic: false) }) {
                    holdInput(.focusWaitCount)
                    return
                }
            }
            target.insert(" ")
        }
    }

    func pressDirectReturn(needsHaptic: Bool = true, isControlTap: Bool = false, confirming: Bool = false) {
        guard enter(.key) || isSecureInput else { return }
        if focusGate.waits({ [unowned self] in
            self.pressDirectReturn(needsHaptic: needsHaptic, isControlTap: isControlTap, confirming: confirming)
        }) {
            holdInput(.focusWaitCount)
            return
        }
        focusGate.match()
        collapseDraftPicker()
        if activePage != .zhuyin || isSecureInput { triggerHaptic(needsHaptic: needsHaptic) }
        if activePage != .zhuyin, keepsDraftFromSending() { return }
        englishTypingPrefix = ""
        if activePage == .zhuyin && !isSecureInput {
            press(.enter, needsHaptic: needsHaptic, isControlTap: isControlTap, confirming: confirming)
        } else if isEnglishComposing {
            if isControlTap { traceInput(.controlButtonTapCount) }
            if confirming { observeConfirmation(.confirmKeyEnter) }
            // Spec 054 Behavior 8: Return only commits the EN composition (no newline).
            confirmPendingCalibrationTap(forcePersist: true)
            if target.losesKey({ _ = commitEnglishComposition() }) {
                target.insert("\n")
            }
        } else {
            if isControlTap { traceInput(.controlButtonTapCount) }
            if confirming { observeConfirmation(.confirmKeyEnter) }
            confirmPendingCalibrationTap(forcePersist: true)
            if isComposing {
                commitAnyComposition()
                if focusGate.waits({ [unowned self] in self.pressDirectReturn(needsHaptic: false) }) {
                    holdInput(.focusWaitCount)
                    return
                }
            }
            target.insert("\n")
        }
    }

    func tap(_ index: Int) {
        guard enter(.user), focusGate.mayTapToSend() else { return }
        if isEnglishComposing {
            let options = englishComposition.candidates
            guard options.indices.contains(index) else { return }
            triggerHaptic()
            confirmPendingCalibrationTap(forcePersist: true)
            _ = commitEnglishText(options[index])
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

    /// Spec 060 SG1: touch-down on the spacebar warms the glide haptics (no latency on the first bump).
    func spacebarTouchDown() {
        enter(.user)
        guard !isComposing, !isEnglishComposing, key2TextSettings.hapticsEnabled else { return }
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

    /// Spec 060 SG1: the drag crossed the glide threshold (idle only): one `.medium` bump.
    func beginSpacebarGlide(needsHaptic: Bool = true) {
        enter(.user)
        guard !isComposing, !isEnglishComposing else { return }
        isSpacebarGliding = true
        glideStepTickSuppressed = true
        guard needsHaptic, key2TextSettings.hapticsEnabled else { return }
        let start = glideStartHaptic ?? UIImpactFeedbackGenerator(style: .medium)
        glideStartHaptic = start
        start.impactOccurred()
        start.prepare()
        glideHapticObserverForTesting?("start", nil)
    }

    /// Spec 060 SG2 / Spec 061 GL2–GL3: one tick per cursor step in the chosen style, at
    /// most one per 30 ms when the cooldown is on.
    func glideStepTick() {
        if glideStepTickSuppressed { glideStepTickSuppressed = false; return }
        guard key2TextSettings.hapticsEnabled,
              glideHapticThrottle.shouldFire(at: ProcessInfo.processInfo.systemUptime) else { return }
        fireGlideStepTicks(1)
    }

    private func fireGlideStepTicks(_ count: Int) {
        prepareGlideTickHaptic()
        for _ in 0..<count {
            if let intensity = glideHapticStyle.intensity {
                glideTickHaptic?.impactOccurred(intensity: CGFloat(intensity))
            } else {
                glideSelectionHaptic?.selectionChanged()
            }
            glideHapticObserverForTesting?("tick", glideHapticStyle)
        }
    }

    func endSpacebarGlide(cancelled: Bool = false) {
        enter(.user)
        isSpacebarGliding = false
        glideStepTickSuppressed = false
    }

    /// Gboard spacebar horizontal drag cursor glide (idle only; no-op while composing).
    func glideCursor(by offset: Int) {
        guard enter(.user) || isSecureInput, !isLinkCut else { return }
        guard offset != 0, !isComposing, !isEnglishComposing, focusGate.mayWriteNow() || !isDraftOpen else { return }
        glideStepTick()
        exitSegmentEditIfNeeded()
        englishTypingPrefix = ""
        target.moveCursor(by: offset)
    }

    /// Spec 051 Behavior 10: a candidate tap resolved against the list the finger started on.
    func tapCandidate(snapshotIndex: Int, text: String) {
        guard enter(.user) else { return }
        observeConfirmation(.confirmChipTap)
        guard focusGate.mayTapToSend() else { return }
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
        guard enter(.user), focusGate.mayTap(), isTrialEnabled(.segmentPrefixCommit), !isEnglishComposing,
              segmentPrefixes.contains(prefix) else { return }
        let finishesDraft = prefix.tailText.isEmpty
        guard !finishesDraft || maySendPickedSentence else { return }
        exitSegmentEditIfNeeded()
        triggerHaptic()
        confirmPendingCalibrationTap(forcePersist: true)
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        guard let bridge else { return update() }
        // A final pick goes straight from the updated draft to the commit, without a host preview.
        let locked = finishesDraft ? bridge.session.lockSegment(prefix) : bridge.lockSegment(prefix)
        guard locked else { return update() }
        if finishesDraft {
            sendPickedSentence()
            return
        }
        railEpoch += 1
        update(railTyping: false)
        // The forced reply can only change the unconfirmed part of this draft.
        runForcedDecode()
    }

    private var touchReader: DraftTouchReader {
        DraftTouchReader(spatialTouchBuffer, modelReadsTouches: isSoftKeyMixActive, isSecureInput: isSecureInput)
    }

    /// The touch probabilities of the draft's keys for the model; nil when the mix is off.
    private func draftSoftKeys(for keys: String) -> [Key2TextSoftKey]? { touchReader.forModel(keys) }

    /// Spec 062 SP4: the forced-prefix decode of the draft's keys while a part is locked (Beam 2, latest wins).
    /// Spec 043 KX56: after Backspace, of only the deleted Chinese syllable, with the untouched text left of it forced.
    private func runForcedDecode() {
        guard isKey2TextActive, let bridge,
              let request = bridge.session.backspaceForcedDecodeRequest ?? bridge.session.segmentForcedDecodeRequest else { return }
        let origin = draftOrigin(for: bridge.session)
        Self.key2TextEngine.decodeWithForcedPrefixResultAsync(
            keys: request.keys, softKeys: draftSoftKeys(for: request.keys), forcedPrefix: request.prefix,
            beamSize: min(max(beamSize, 1), 2), isSecureInput: isSecureInput,
            collectsCharacterMargins: collectsSpacebarConfidence,
            completion: reply { model, result in
                guard let session = model.bridge?.session, model.draftOrigin(for: session) == origin else { return }
                model.applyForcedDecode(result?.suffixes, for: request, scoredSuffixes: result?.scoredSuffixes ?? [])
            })
    }

    /// Spec 062 SP4/SP11: the forced decode's reply. After a failure the rest is decoded like an
    /// ordinary sentence. The locked text stays fixed.
    func applyForcedDecode(_ suffixes: [String]?, for request: SegmentForcedDecodeRequest,
                           scoredSuffixes: [Key2TextCandidate] = []) {
        guard enter(.later), focusGate.mayWriteLate(),
              let bridge, !inlineDraft.isPicking else { return }
        if bridge.session.backspaceForcedDecodeRequest == request {
            // Spec 043 KX56: without a fitting answer the Zhuyin stays.
            let before = bridge.session.markedText
            bridge.applyBackspaceForcedDecode(suffixes, for: request)
            if bridge.session.markedText != before { railEpoch += 1 }
            update(railTyping: false)
        } else if let suffixes {
            let current = bridge.session.segmentForcedDecodeRequest == request
            let before = bridge.session.markedText
            let changed = bridge.insertForcedContinuations(suffixes, for: request)
            if bridge.session.markedText != before { railEpoch += 1 }
            if current, collectsSpacebarConfidence, bridge === self.bridge {
                let session = bridge.session
                keepSpacebarScores(session.spacebarGrainScores(from: scoredSuffixes, after: request.prefix), in: session)
            }
            if current || changed { update(railTyping: false) }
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
        /// The results, while a finger holds the grid.
        var held: (texts: [String], scored: [Key2TextCandidate])?
    }
    private var recompute: Recompute?
    static let recomputeTimeout: TimeInterval = 3

    /// The host reported a change: ours (the marked text, perhaps late or cut short) keeps the recompute, any other ends it.
    private func endRecomputeIfTheHostMoved() {
        if recompute != nil, focusGate.match() != .same { recompute = nil }
    }

    /// A pick was written; `textBefore`: the draft before it. Beam 2 at most, latest wins; without a running model the
    /// pick stays alone.
    private func runInlineRecompute(after textBefore: String) {
        recompute = nil
        guard isTrialEnabled(.segmentPrefixCommit), isKey2TextActive,
              let session = bridge?.session, let request = session.inlineRecomputeRequest else { return }
        let started = ProcessInfo.processInfo.systemUptime
        recompute = Recompute(request: request, started: started, textBeforePick: textBefore)
        // A cancelled decode never replies.
        _ = later(Self.recomputeTimeout) { if $0.recompute?.started == started { $0.recompute = nil } }
        Self.key2TextEngine.decodeWithForcedPrefixResultAsync(
            keys: request.keys, softKeys: draftSoftKeys(for: session.buffer).map { Array($0.prefix(request.keys.count)) },
            forcedPrefix: request.prefix, beamSize: min(max(beamSize, 1), 2), isSecureInput: isSecureInput,
            collectsCharacterMargins: collectsSpacebarConfidence,
            completion: reply { model, result in
                model.finishInlineRecompute(result?.suffixes, for: request, scoredSuffixes: result?.scoredSuffixes ?? [])
            })
    }

    /// Spec 068 NR14, Spec 062 LK7: the only way for a result to change the draft by itself after the user picked something.
    private var mayWritePickLate: Bool { focusGate.mayWriteLate(startedIn: draftStartDocument) }

    /// The reply, best first: the first one is all of the text to the right, or nothing changes there; the others are
    /// offered on the rail (Spec 069 SH18). It waits while a finger is on the grid.
    func finishInlineRecompute(_ continuations: [String]?, for request: InlineRecomputeRequest,
                               scoredSuffixes: [Key2TextCandidate] = []) {
        guard enter(.later), let running = recompute, running.request == request else { return }
        guard let continuations, !continuations.isEmpty, isTrialEnabled(.segmentPrefixCommit), isKey2TextActive, mayWritePickLate,
              ProcessInfo.processInfo.systemUptime - running.started <= Self.recomputeTimeout else {
            recompute = nil
            return
        }
        if inlineDraft.isGridPressed {
            recompute?.held = (continuations, scoredSuffixes)
            return
        }
        recompute = nil
        guard bridge?.applyInlineRecompute(continuations, for: request) == true else { return }
        railEpoch += 1
        if collectsSpacebarConfidence, let session = bridge?.session {
            keepSpacebarScores(session.spacebarGrainScores(from: scoredSuffixes, after: request.prefix), in: session)
        }
        inlineDraft.followRecompute()
        update()
        syncTelemetry()
    }

    var recomputeForTesting: InlineRecomputeRequest? { recompute?.request }
    var touchBufferForTesting: SpatialTouchBuffer { spatialTouchBuffer }
    var pendingPauseForTesting: DispatchWorkItem? { pauseWork }

    /// Segmented commit candidate rail: store per-grain confidence margins so the rail can offer a
    /// safe cut before the least certain grain (shared with Spec 062, not spacebar flick).
    func keepSpacebarScores(_ scores: [SpacebarConfidence.GrainScore], in session: CompositionSession) {
        guard !scores.isEmpty, let draft = session.inlineDraft() else { spacebarConfidence = nil; return }
        spacebarConfidence = (draft.revision, draft.grains.map(\.text), scores)
    }

    /// Offer the safe cut before the least certain grain, then the first word, character and homophones.
    private func refreshSegmentPrefixes(_ session: CompositionSession) {
        guard isTrialEnabled(.segmentPrefixCommit), !session.buffer.isEmpty, !isSecureInput,
              !inlineDraft.isPicking else {
            if !segmentPrefixes.isEmpty { segmentPrefixes = [] }
            return
        }
        let doubtful = spacebarConfidence?.revision == session.draftRevision
            ? spacebarConfidence?.scores.first(where: { $0.index >= session.confirmedDraftPrefixCount })?.index
            : nil
        let words = session.caretSegmentPrefixes(before: doubtful)
        let homophones = session.firstSegmentCharacter.map { inlineDraft.homophones(of: $0) } ?? []
        let list = words + session.segmentHomophoneCandidates(Array(homophones.prefix(Self.railHomophoneLimit)))
        if list != segmentPrefixes { segmentPrefixes = list }
    }

    static let railHomophoneLimit = 3

    var candidateRailCurrentDraft: String? {
        guard isComposing, !isSecureInput, !isEnglishComposing, activePage == .zhuyin,
              let session = bridge?.session else { return nil }
        return session.unconfirmedDraftText
    }

    /// Spec 069 CR2: the chips of the rail while composing. With the trial on a text that is there twice goes before the
    /// list is cut, so a sentence is never hidden by its own copy.
    private var railWaitsForPause = false
    private var visibleTailRail: [RailCandidate] = []

    private var offeredTailRail: [RailCandidate] {
        let isTrialOn = isTrialEnabled(.segmentPrefixCommit)
        // Spec 059 EW1: an EN Key2Text composition also offers the fixes of its last word.
        let fixes = isEnglishComposing ? Array(englishWordChips.dropFirst()) : []
        let shown = isEnglishComposing ? englishComposition.markedText : bridge?.session.displayedRailCandidate
        let chips = RailCandidate.list(sentences: candidates, shown: shown, prefixes: isEnglishComposing ? [] : segmentPrefixes,
                                       fixes: fixes, typedLetters: isEnglishComposing ? nil : bridge?.session.typedLettersBehindChinese,
                                       isTrialOn: isTrialOn)
        guard !isEnglishComposing, let session = bridge?.session, !session.offersRestAfterPick,
              let modelTexts = session.generatedTextsForCurrentBuffer else { return chips }
        // An anchored partial depends on which answers arrived between key presses.
        return chips.filter { chip in
            guard case let .sentence(index) = chip.action, session.candidates.indices.contains(index),
                  session.candidates[index].source == .partial else { return true }
            return modelTexts.contains(chip.text)
        }
    }

    var railCandidates: [RailCandidate] {
        if let current = candidateRailCurrentDraft {
            let chips = visibleTailRail.filter { chip in
                guard case let .prefix(index) = chip.action else { return true }
                return isTrialEnabled(.segmentPrefixCommit) && segmentPrefixes.indices.contains(index)
                    && segmentPrefixes[index].text == chip.text
            }
            return RailCandidate.withCurrentDraft(current, before: chips)
        }
        let isTrialOn = isTrialEnabled(.segmentPrefixCommit)
        let chips = offeredTailRail
        return isTrialOn ? Array(chips.prefix(Self.railLimit)) : chips
    }

    static let railLimit = 12

    var currentDraftTapOrigin: DraftOrigin? {
        guard candidateRailCurrentDraft != nil, let session = bridge?.session else { return nil }
        return draftOrigin(for: session)
    }

    /// A candidate tap is for the displayed draft. It cannot become a Return key in another field.
    func tapCurrentDraft(from origin: DraftOrigin?) {
        guard enter(.user) else { return }
        observeConfirmation(.confirmChipTap)
        guard let origin, let bridge, draftOrigin(for: bridge.session) == origin,
              focusGate.mayTapToSend(), draftOrigin(for: bridge.session) == origin else { return }
        triggerHaptic()
        sendDraft(from: origin.field, asEnter: false)
    }

    /// Spec 062 TG5: the trial was switched off while composing: the prefix words and the locks go at
    /// once; the text on screen and every key stay, and the draft goes on as an ordinary sentence.
    private func endSegmentLocks() {
        railEpoch += 1
        if !segmentPrefixes.isEmpty { segmentPrefixes = [] }
        visibleTailRail.removeAll { chip in
            if case .prefix = chip.action { return true }
            return false
        }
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
        observeConfirmation(.confirmChipTap)
        guard maySendPickedSentence, let draftStartDocument else { return }
        sendDraft(from: draftStartDocument)
    }

    /// Spec 069 SH21: 「確認」 of the picker, for the draft and the field it was tapped on. Unlike CX3 the user asks for
    /// it, so a host that never told an identifier takes it too. Unlike ✓ it never waits: a key that waits could go into
    /// another field, or become a line break there.
    private func confirmPickedDraft() {
        observeConfirmation(.confirmKeyEnter)
        guard let bridge else { return }
        let origin = draftOrigin(for: bridge.session)
        guard focusGate.mayTapToSend(), self.bridge === bridge, draftOrigin(for: bridge.session) == origin else { return }
        triggerHaptic()
        sendDraft(from: origin.field)
    }

    /// The whole draft goes out now, into the field `start` of the tap, or not at all (Spec 065 Behavior 12). When it does
    /// not, it stays. An empty one would be a line break: nothing goes in then.
    @discardableResult
    private func sendDraft(from start: UUID?, asEnter: Bool = true) -> Bool {
        guard let bridge, !bridge.session.buffer.isEmpty else { return false }
        confirmPendingCalibrationTap(forcePersist: true)
        guard finishKey2TextBeforeCommitIfNeeded(for: .enter), self.bridge === bridge, !bridge.session.buffer.isEmpty,
              traceBridge({ bridge.sendDraft(from: start, asEnter: asEnter) }) else { return false }
        spatialTouchBuffer.clear()
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        update()
        persistSpatialState(force: true)
        return true
    }

    /// Spec 080 Behavior 9: how the draft left before another page opens. Only `sent` opens it.
    private enum PageChangeSend { case sent, refused, fieldChanged }

    /// The whole draft goes into the field `start` of the tap, or not at all, by the same way out as the other taps that
    /// send it (Spec 065 Behavior 12). `refused`: the draft is as it was. `fieldChanged`: it ended with its field.
    private func sendDraftForPageChange(from start: UUID?) -> PageChangeSend {
        // Without a controller there is no field: a write would vanish and nothing would tell.
        if controller != nil, focusGate.maySendNow(),
           isEnglishComposing ? sendEnglishDraft(from: start) : sendDraft(from: start, asEnter: false) {
            return .sent
        }
        return isComposing ? .refused : .fieldChanged
    }

    private func wireInlineDraft() {
        inlineDraftChange = inlineDraft.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        inlineDraft.enter = { [weak self] isUser in self?.enter(isUser ? .user : .later) ?? false }
        inlineDraft.mayEdit = { [weak self] in
            guard let self, self.enter(.user) else { return false }
            return self.focusGate.mayEdit()
        }
        inlineDraft.keepsPickerOpen = { [weak self] in self?.isTrialEnabled(.segmentPrefixCommit) ?? false }
        inlineDraft.isAnswerPending = { [weak self] in
            guard let self, self.isKey2TextActive, let session = self.bridge?.session else { return false }
            return !session.hasGeneratedForCurrentBuffer && Key2TextPolicy.shouldConvert(session)
        }
        inlineDraft.requestAnswer = { [weak self] in self?.schedulePauseConversion() }
        inlineDraft.maySendPick = { [weak self] in self?.maySendPickedSentence ?? false }
        inlineDraft.onPickedLast = { [weak self] in self?.sendPickedSentence() }
        inlineDraft.onConfirm = { [weak self] in self?.confirmPickedDraft() }
        inlineDraft.onPicked = { [weak self] in
            guard let self else { return }
            self.runInlineRecompute(after: self.inlineDraft.textBeforePick)
        }
        // Before anything decodes the draft again.
        inlineDraft.onSteppedBack = { [weak self] keys in self?.keepTouches(of: keys, isBackspace: true) }
        inlineDraft.onShowCandidates = { [weak self] in
            guard let self, let session = self.bridge?.session else { return }
            self.refreshSegmentPrefixes(session)
        }
        inlineDraft.onUserMoved = { [weak self] in self?.recompute = nil }
        inlineDraft.onGridReleased = { [weak self] in
            guard let self, let running = self.recompute, let held = running.held else { return }
            self.finishInlineRecompute(held.texts, for: running.request, scoredSuffixes: held.scored)
        }
        inlineDraft.draftTouches = { [weak self] in
            // NR7: they stay with the draft also while the model is gone; only what the model reads depends on it.
            guard let self, let session = self.bridge?.session else { return nil }
            return self.touchReader.forDraft(session.buffer)
        }
        inlineDraft.askNext = { [weak self] input, reply in
            guard let self, self.enter(.later), self.isKey2TextActive else { return reply(nil) }
            // The engine drops the touches when the model it loads cannot read them.
            Self.key2TextEngine.nextCharactersAsync(keys: input.keys, softKeys: self.softKeyMixEnabled ? input.softKeys : nil, prefix: input.prefix,
                                                    isSecureInput: self.isSecureInput) { next in
                MainActor.assumeIsolated { reply(next) }
            }
        }
        inlineDraft.cancelNext = { Self.key2TextEngine.cancelNextCharacters() }
        inlineDraft.mayWriteLate = { [weak self] in self?.mayWritePickLate ?? false }
        inlineDraft.afterWrite = { [weak self] in
            guard let self else { return }
            // Spec 068 NR7: before anything can look at the touches again (the host may answer a write at once).
            if let touches = self.bridge?.session.draftTouches {
                self.spatialTouchBuffer.adopt(touches, isSecureInput: self.isSecureInput)
            }
            // Not the number of steps: from the 64th on it stays the same.
            if self.isTrialEnabled(.segmentPrefixCommit) { self.railEpoch += 1 }
            guard self.focusGate.mayTap() else { return }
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
        spacebarConfidence = nil
        inlineDraft.dropWithoutWriting()
    }

    // EXP-TRIAL-1P1 Behavior 9–10
    func isTrialEnabled(_ feature: GboardTrialFeature) -> Bool { trialFeatures.contains(feature) }

    func toggleEmojiPanel() {
        guard enter(.user) || isSecureInput, !isLinkCut else { return }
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
        guard enter(.key) || isSecureInput else { return }
        insertDirect(emoji, isEmoji: true)
    }

    func insertIdlePunctuation(_ symbol: String) {
        guard enter(.key) || isSecureInput else { return }
        traceInput(.directPunctTap)
        insertDirect(symbol)
    }

    // MARK: - Sub-layouts & Controls

    /// `flush` puts the letters that are still held down into the draft; false: the page may not change any more. The field of
    /// the tap is read before that. The settings are not read again here (Spec 080 Behavior 9).
    func switchPage(_ page: KeyboardPage, isControlTap: Bool = false, after flush: () -> Bool = { true }) {
        guard enter(.user) || isSecureInput, !isLinkCut else { return }
        focusGate.userActs()
        let tapped = focusGate.touchOrigin()
        guard flush() else { return }
        if isControlTap { traceInput(.controlButtonTapCount) }
        exitSegmentEditIfNeeded()
        isEmojiPanelOpen = false
        triggerHaptic()
        focusGate.match()
        confirmPendingCalibrationTap(forcePersist: true)
        englishTypingPrefix = ""
        if isSecureInput && page == .zhuyin {
            activePage = .english
            return
        }
        // The field changed after the tap: it was for the page of the old field, with or without a draft.
        if page != activePage, focusGate.hasLeft(tapped) { return }
        // Keys that wait for the field belong to this page: the change must not overtake them (Spec 080 Behavior 8).
        if page != activePage, focusGate.hasWaitingKeys { return }
        if page != activePage, isComposing {
            // Not sent: its page stays, or ✓ of another page would not know this draft. Ended with its field: the tap was
            // for the page of that draft.
            guard sendDraftForPageChange(from: tapped.document) == .sent else { return }
            // The host may have changed the field while it took the text: a password field has no Zhuyin page.
            enter(.user)
            if isSecureInput, page == .zhuyin {
                activePage = .english
                return
            }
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
        guard enter(.user) || isSecureInput, !isLinkCut else { return }
        if isSecureInput {
            activePage = .english
            return
        }
        switchPage(activePage == .zhuyin ? .english : .zhuyin)
    }

    /// Scheme B one-tap `中/英` toggle: swaps ONLY the keycap visual protagonist (Zhuyin-Lead vs
    /// English-Lead) without clearing, committing, or leaving Key2Text v2.0 mixed composition.
    func toggleVisualLead() {
        enter(.user)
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
        enter(.user)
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

    func voiceKey() { guard enter(.user) || isSecureInput, !isLinkCut else { return }; focusGate.userActs(); exitSegmentEditIfNeeded(); triggerHaptic(); voice.voiceKeyTapped(); syncVoice() }
    func finishVoice() { enter(.user); voiceKey() }
    func cancelVoice() { enter(.user); guard !isLinkCut else { return }; triggerHaptic(); voice.cancelVoiceTapped(); syncVoice() }
    func insertResult() { guard enter(.user) || isSecureInput, !isLinkCut else { return }; triggerHaptic(); voice.insertButtonTapped(); syncVoice() }
    func previewUpdated() { enter(.later); voice.previewUpdatedSignal(); syncVoice() }

    func appeared() {
        // Spec 058 SB27: the Secure Input flag is current before settings (and a variant switch) apply. A heal
        // after an eviction also gets here, so this never takes the silence; the controller claims it.
        enter(.later)
        focusGate.match()
        KeyboardViewController.applySecureInputSilence(isSecureInput, from: controller, model: self, claim: false)
        reloadSettings()
        keyHaptics.prepare()
        syncHostReturnKeyType()
        voice.viewWillAppear()
        voice.refreshStatus()
        rustProbe?.cancel()
        rustProbe = IOSRustKeyboardDiagnostics.shared.runIfDue(
            hasFullAccess: controller?.hasFullAccess ?? false, rustActive: rustPersonalMemoryActive,
            isSecureInput: { [weak self] in
                guard let self, self.controller != nil else { return true }
                return self.isSecureInput || self.isFieldSecure
            })
        syncVoice()
        syncTelemetry()
        isAppeared = true
        syncUsage()
        cameOnScreen()
    }

    var takesVoiceTextForTesting: Bool { voice.isVisible }

    /// Spec 053 MF22: for everything an older keyboard can do late: it leaves, it closes, its field changes.
    private func cancelSharedDecode() {
        if KeyboardViewController.mayCancelSharedDecode(controller) { Self.key2TextEngine.cancelPending() }
    }

    /// Spec 053 MF22: the keyboard left the screen and may come back. The draft stays; a voice text waits (Spec 037 Behavior 6).
    /// No conversion may write into the field now: what is on its way is dropped and asked for again in `appeared`.
    func wentOffScreen() {
        enter(.later)
        voice.viewDidDisappear()
        pauseWork?.cancel()
        recompute = nil
        cancelSharedDecode()
        isAppeared = false
        syncUsage()
    }

    /// Spec 053 MF22: the container is in its window, or the app speaks again after a cut link. The keys that waited go in.
    /// Then it writes only what the field does not show yet, and asks for the answer the draft still lacks.
    func cameOnScreen() {
        enter(.later)
        focusGate.cameOnScreen()
        let hadDraft = isDraftOpen
        restoreKeptDraft()
        guard hadDraft, isDraftOpen, focusGate.mayWriteLate(), isDraftOpen else { return }
        resumeDraft(rewrite: false)
        if isEnglishComposing, englishComposition.converted == nil { scheduleEnglishConversion() }
    }

    /// Spec 053 MF13: `commitToHost` is `false` when another controller tears this one down;
    /// then nothing is written to the (possibly suspended) host.
    func disappeared(commitToHost: Bool) {
        enter(.closing)
        // Spec 053 MF21: when iOS already freed the controller nobody can be asked, so the last answer of the field counts.
        let mayRecord = controller == nil ? mayRecordAfterHost : canTraceInput, hadDraft = !shownMarked.isEmpty
        rustProbe?.cancel()
        // Without a commit nothing may reach the host: the keys that wait go first, before any check can let them go.
        if !commitToHost { focusGate.closed() }
        isAppeared = false
        railEpoch += 1
        usageMonitor.stop()
        defer { focusGate.closed() }
        closeSegmentEditWithoutWriting()
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        // Spec 053 MF11: this model is freed right after; commit what is shown so the host
        // keeps no orphaned marked text that the next model would overwrite.
        // Spec 065 Behavior 14: iOS may have taken the draft away before it told the keyboard; then this write reaches no field.
        var isKept = false, isWritten = false
        if !commitToHost {
            isKept = keepDraft(in: controller == nil ? nil : hostField, stillShown: true)
        } else if focusGate.mayWriteOnClose() {
            // One look for all three: whether it is the field of the draft, what is kept, and where the last write goes.
            let seen = hostField
            if !focusGate.isElsewhere(seen) {
                isKept = keepDraft(in: seen, stillShown: false)
                isClosing = true
                defer { isClosing = false }
                isWritten = target.only(into: { [unowned self] in $0 == seen.document && isStill(seen) }) {
                    if isEnglishComposing {
                        commitEnglishText(englishComposition.commitText)
                    }
                    bridge?.commitComposition()
                }
            }
            // Another field came in between: the draft goes into none, also when this keyboard is shown again.
            if !isWritten, isDraftOpen { dropDraft() }
        }
        // Asked again: the field may be another kind of field than before the write. With Developer Mode off too, so that a record
        // never asks the host (Spec 053 MF17, MF21).
        let isOrdinary = enter(.closing)
        if mayRecord, isOrdinary, controller == nil ? mayRecordAfterHost : canTraceInput {
            let outcome: IOSDraftOutcome = !hadDraft ? .noDraft : isKept ? (isWritten ? .keptAndWritten : .kept) : isWritten ? .written : .lost
            recordDraft(.draftClosed, IOSDraftRecord(hasDraft: hadDraft, outcome: outcome, secondsSinceInput: secondsSinceInput))
        }
        confirmPendingCalibrationTap(forcePersist: true)
        englishTypingPrefix = ""
        spatialTouchBuffer.clear()
        hostChangeGuard.reset()
        pauseWork?.cancel()
        cancelSharedDecode()
        voice.viewDidDisappear()
    }

    func resultReady() { enter(.later); voice.resultReadySignal(); syncVoice() }

    func refreshStatus() {
        enter(.later)
        focusGate.match()
        KeyboardViewController.applySecureInputSilence(isSecureInput, from: controller, model: self, claim: false)
        reloadSettings()
        voice.refreshStatus()
        syncVoice()
        syncTelemetry()
    }

    func hostChanged() {
        enter(.host)  // a field that changed its kind also cleared `hostChangeGuard`: such a report is never ignored
        focusGate.hostReported()
        let match = focusGate.match()
        KeyboardViewController.applySecureInputSilence(isSecureInput, from: controller, model: self, claim: false)
        endRecomputeIfTheHostMoved()
        if hostChangeGuard.shouldIgnoreHostChange(now: ProcessInfo.processInfo.systemUptime, currentBuffer: compositionGuardBuffer) {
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
            if showsDraft || !focusGate.knowsField { return }
        }
        cancelPendingCalibrationTap()
        persistSpatialState(force: true)
        englishTypingPrefix = ""
        if isEnglishComposing {
            // Spec 054 Behavior 8: a real host change (caret moved) keeps the typed text as is.
            pauseWork?.cancel()
            cancelSharedDecode()
            englishComposition.clear()
            englishShownMarked = ""
            target.writeDraft([.unmark])
            update()
        }
        spatialTouchBuffer.sync(toBuffer: bridge?.session.buffer ?? "", isSecureInput: isSecureInput)
    }

    func handleMemoryWarning() {
        enter(.later)
        recompute = nil
        pauseWork?.cancel()
        Self.key2TextEngine.unload(dueToMemoryWarning: true)
        Self.releaseMemoryWarningCaches()
        syncTelemetry()
    }

    // MARK: - Spec 065: the draft stays in its field

    var isDraftOpen: Bool { isEnglishComposing || bridge?.session.buffer.isEmpty == false || bridge?.showsDeletedDraft == true }
    private var shownMarked: String { isEnglishComposing ? englishComposition.markedText : bridge?.session.markedText ?? "" }
    /// What the field may show: the draft, or the one before the last pick while the host follows late.
    var shownDrafts: [String] { [shownMarked, recompute?.textBeforePick ?? ""] }

    /// The host may make its field a password field before the keyboard is told.
    var isFieldSecure: Bool {
        if let override = secureInputOverrideForTesting {
            cachedHostExplicitlyOrdinary = !override
            lastAnswerWasOrdinary = !override
            return override
        }
        guard let controller else {
            cachedHostExplicitlyOrdinary = false
            return false
        }
        let secure = controller.isHostFieldSecure
        cachedHostExplicitlyOrdinary = (controller.lastObservedHostSecure == false)
        lastAnswerWasOrdinary = cachedHostExplicitlyOrdinary
        return secure
    }

    var hostField: HostFieldSnapshot {
        // Nothing of a secure field is kept.
        if isSecureInput || isFieldSecure { return HostFieldSnapshot(document: hostDocument) }
        let text = hostTextContext
        return HostFieldSnapshot(document: hostDocument, before: text.before,
                                 after: controller?.hostProxy.documentContextAfterInput, selected: text.selected,
                                 hasText: controller?.hostProxy.hasText)
    }

    /// Behavior 14: the last look before a write, at the identifier and then at the text, twice: a host that changes the field
    /// while it tells an identifier then shows the text or the identifier of the new field.
    private func isStill(_ field: HostFieldSnapshot) -> Bool {
        for _ in 0 ..< 2 {
            guard hostDocument == field.document else { return false }
            var seen = HostFieldSnapshot(document: field.document)
            if !isSecureInput, !isFieldSecure {
                let text = hostTextContext
                seen = HostFieldSnapshot(document: field.document, before: text.before,
                                         after: controller?.hostProxy.documentContextAfterInput, selected: text.selected,
                                         hasText: controller?.hostProxy.hasText)
            }
            guard seen == field else { return false }
        }
        return true
    }

    /// Read by selector: the Swift property traps when the host has no document (while the focus moves).
    var hostDocument: UUID? {
        let selector = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard let proxy = controller?.hostProxy as? NSObject, proxy.responds(to: selector) else { return nil }
        return proxy.perform(selector)?.takeUnretainedValue() as? UUID
    }

    /// Shows the draft again, and asks for the answer it still lacks.
    func resumeDraft(rewrite: Bool) {
        if isEnglishComposing {
            if rewrite { englishShownMarked = "" }
            refreshEnglishMarked()
        } else {
            if rewrite { bridge?.reassertMarked() }
            bridge?.syncMarkedText()
        }
        // Its last character was deleted while nothing could be written: now its field is clean too.
        guard isDraftOpen else { return update() }
        if bridge?.session.hasGeneratedForCurrentBuffer == false { schedulePauseConversion() }
    }

    // MARK: Behavior 14: the keyboard was taken away and is back in the same field

    struct KeptDraft {
        let zhuyin: CompositionSession.KeptComposition?
        let english: EnglishKey2TextComposition
        let touches: SpatialTouchBuffer
        let startDocument: UUID?
    }
    /// One for the process: iOS builds a new keyboard when it comes back.
    static let draftKeeper = DraftKeeper<KeptDraft>()

    private func place(_ field: HostFieldSnapshot) -> DraftKeeper<KeptDraft>.Place {
        .init(field: field, clears: IOSDeviceRecords.clearMark())
    }

    /// The last thing the user did here. A time only.
    private var lastInput: ContinuousClock.Instant?
    private var secondsSinceInput: Int? { lastInput.map { Int((ContinuousClock.now - $0).components.seconds) } }

    private func recordDraft(_ event: IOSMemoryEvent, _ record: IOSDraftRecord) {
        guard !isSecureInput else { return }
        IOSMemoryFlightRecorder.shared.record(event, lifecycle: IOSKeyboardLifecycle(mountID: inputMountID ?? 0), draft: record)
    }

    @discardableResult
    private func keepDraft(in host: HostFieldSnapshot?, stillShown: Bool) -> Bool {
        guard !shownMarked.isEmpty, let field = focusGate.placeToKeep(host), isSurelyOrdinary else { return false }
        let zhuyin = isEnglishComposing ? nil : bridge?.session.keptComposition()
        guard isEnglishComposing || zhuyin != nil else { return false }
        Self.draftKeeper.keep(KeptDraft(zhuyin: zhuyin, english: englishComposition, touches: spatialTouchBuffer, startDocument: draftStartDocument),
                              in: place(field), stillShown: stillShown)
        return true
    }

    /// Not a password field, and the host said so itself: a host that does not tell is not enough. Without a controller the last
    /// answer counts.
    private var isSurelyOrdinary: Bool {
        guard controller != nil else { return lastAnswerWasOrdinary && !isSecureInput }
        return !isFieldSecure && cachedHostExplicitlyOrdinary && !isSecureInput
    }

    /// Looked at once, when the keyboard appears. Whatever does not fit is gone.
    /// Spec 053 MF22: `viewWillAppear` can come while the container is still in no window, or behind a cut link. Nothing can be
    /// written then, so the draft is neither looked at nor forgotten: `cameOnScreen` asks again.
    private func restoreKeptDraft() {
        guard Self.draftKeeper.holdsDraft, mayReachHost else { return }
        let age = Self.draftKeeper.age()
        func note(_ outcome: IOSDraftOutcome) {
            guard canTraceInput else { return }
            recordDraft(.draftChecked, IOSDraftRecord(hasDraft: true, outcome: outcome, secondsSinceClose: age))
        }
        enter(.later)
        focusGate.match()
        guard isSurelyOrdinary, !isDraftOpen, !focusGate.hasWaitingKeys, !focusGate.isMoving else {
            Self.draftKeeper.forget()
            return isDraftOpen ? note(.newDraft) : ()
        }
        let field = hostField
        guard let kept = Self.draftKeeper.take(in: place(field)) else {
            switch Self.draftKeeper.lastRefusal {
            case .noIdentifier, nil: return
            case .otherField: return note(.otherField)
            case .cleared: return note(.cleared)
            case .tooLate: return note(.tooLate)
            case .otherText: return note(.otherText)
            case .selection: return note(.selection)
            case .unsure: return note(.unsure)
            }
        }
        focusGate.putBack(into: field)
        var isBack = target.only(into: { [unowned self] in $0 == field.document && isStill(field) },
                                 isReady: { [unowned self] in isSurelyOrdinary }) {
            if let zhuyin = kept.zhuyin {
                _ = bridge?.restore(zhuyin)
            } else {
                englishComposition = kept.english
                refreshEnglishMarked()
            }
        }
        // The field became another one around the write itself. Nothing is taken out again: the marked text that is there now can
        // be the one of the new field, and the host does not tell whose it is.
        if isBack, hostDocument != field.document { isBack = false }
        guard isBack, isDraftOpen else {
            // The field became another one in between: the draft goes into none, now or later.
            dropDraft()
            focusGate.match()
            return note(.unsure)
        }
        note(.restoreCalled)
        if kept.zhuyin == nil { activePage = .english } else { spatialTouchBuffer = kept.touches }
        draftStartDocument = kept.startDocument
        railEpoch += 1
        update(railTyping: false)
        if isEnglishComposing {
            if englishComposition.converted == nil { scheduleEnglishConversion() }
        } else if bridge?.session.hasGeneratedForCurrentBuffer == false {
            schedulePauseConversion()
        }
    }

    /// The old field keeps the text it shows; the new one gets nothing, not even an empty marked text.
    func dropDraft() {
        pauseWork?.cancel()
        cancelSharedDecode()
        closeSegmentEditWithoutWriting()
        bridge?.discardComposition()
        englishComposition.clear()
        englishShownMarked = ""
        englishTypingPrefix = ""
        cancelPendingCalibrationTap()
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
        guard focusGate.maySendNow() else { return }
        if isEnglishComposing {
            commitEnglishComposition()
            return
        }
        guard finishKey2TextBeforeCommitIfNeeded(for: .enter) else { return }
        bridge?.commitComposition()
        spatialTouchBuffer.clear()
        update()
    }

    /// Spec 065 Behavior 11: the one gate of both drafts. Closing is the last chance to keep the text, so it is written.
    private var maySendDraft: Bool { isClosing || (mayReachHost && focusGate.knowsField) }
    private var isClosing = false

    /// Spec 054 Behavior 8: commits the v4 output for the current keys; without one, waits at most
    /// 0.25 s (beam 1), then falls back to the typed text.
    @discardableResult
    private func commitEnglishComposition(appending suffix: String = "") -> Bool {
        guard focusGate.maySendNow(), isEnglishComposing, finishEnglishConversion() else { return false }
        return commitEnglishText(englishComposition.commitText + suffix)
    }

    /// The same text into the field `start` of the tap, or not at all; a refusal leaves the draft as it was.
    private func sendEnglishDraft(from start: UUID?) -> Bool {
        guard finishEnglishConversion(), isEnglishComposing, maySendDraft else { return false }
        let sent = target.sendDraft(from: start) {
            let text = englishComposition.commitText
            englishComposition.clear()
            englishShownMarked = ""
            return text
        }
        guard sent else { return false }
        pauseWork?.cancel()
        Self.key2TextEngine.cancelPending()
        update()
        applyModelVariantIfIdle()
        return true
    }

    /// False: after the wait this is no longer the field of the draft, or not known to be. Nothing was written.
    private func finishEnglishConversion() -> Bool {
        pauseWork?.cancel()
        let keys = englishComposition.keys
        if englishComposition.converted == nil, !isSecureInput, key2TextEnabled,
           keys.contains(where: { !$0.isWhitespace }) {
            let conversion = Self.key2TextEngine.convertSync(
                keys: keys,
                softKeys: englishSoftKeysForModel(),
                beamSize: 1,
                timeout: 0.25
            )
            guard mayWriteAfterModelWait() else { return false }
            if let first = conversion?.candidateTexts.first {
                englishComposition.applyConversion(first, forKeys: keys)
                syncTelemetry()
            }
        }
        return true
    }

    @discardableResult
    private func commitEnglishText(_ text: String) -> Bool {
        guard maySendDraft else { return false }
        pauseWork?.cancel()
        cancelSharedDecode()
        englishComposition.clear()
        englishShownMarked = ""
        let written = target.commitDraft(text)
        update()
        applyModelVariantIfIdle()
        return written
    }

    private func refreshEnglishMarked() {
        let marked = englishComposition.markedText
        guard marked != englishShownMarked else { return }
        englishShownMarked = marked
        if !target.writeDraft([.marked(marked)]) { englishShownMarked = "" }
    }

    private func englishSoftKeysForModel() -> [Key2TextSoftKey]? {
        guard softKeyMixEnabled, !isSecureInput,
              englishComposition.softKeys.count == englishComposition.keys.count else { return nil }
        return englishComposition.softKeys
    }

    private func scheduleEnglishConversion() {
        pauseWork?.cancel()
        pauseWork = later(0.12) { model in
            guard model.isEnglishComposing, model.isKey2TextActiveForEnglish else { return }
            let keys = model.englishComposition.keys
            guard keys.contains(where: { !$0.isWhitespace }) else { return }
            Self.key2TextEngine.convertAsync(
                keys: keys,
                softKeys: model.englishSoftKeysForModel(),
                beamSize: Self.englishPauseBeamSize,
                completion: model.reply { model, result in
                    if case let .success(conversion) = result,
                       let first = conversion.candidateTexts.first,
                       model.englishComposition.applyConversion(first, forKeys: keys) {
                        model.update()
                    }
                    model.syncTelemetry()
                })
        }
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

    /// Shared with Spec 062 segmented commit: collects per-grain confidence margins for the candidate rail cut point.
    var collectsSpacebarConfidence: Bool {
        isKey2TextActive && isTrialEnabled(.segmentPrefixCommit)
    }

    private func schedulePauseConversion() {
        pauseWork?.cancel()
        pauseWork = later(0.12) { model in
            guard let bridge = model.bridge else { return }
            let session = bridge.session
            guard !session.buffer.isEmpty else { return }
            guard model.focusGate.mayWriteLate() else {
                model.update(railTyping: false)
                return
            }

            if !session.hasGeneratedForCurrentBuffer {
                let before = session.markedText
                bridge.pause()
                guard model.bridge === bridge else { return }
                if session.markedText != before {
                    model.railEpoch += 1
                    model.update(railTyping: true)
                }
            }

            guard model.isKey2TextActive,
                  !session.hasGeneratedForCurrentBuffer,
                  Key2TextPolicy.shouldConvert(session) else {
                model.update(railTyping: false)
                return
            }
            // Spec 043 Behavior 10 (KX56): after Backspace, decode only the deleted Chinese syllable
            // with the untouched left prefix forced; never re-decode the whole sentence until new keys arrive.
            if session.backspaceForcedDecodeRequest != nil {
                model.runForcedDecode()
                return
            }
            if session.suppressesUnconstrainedPauseDecode {
                model.update(railTyping: false)
                return
            }
            // Spec 062 SP4: with a lock the rest is decoded with the locked text forced.
            if session.segmentForcedDecodeRequest != nil {
                model.runForcedDecode()
                return
            }

            let input = session.key2TextInput
            let origin = model.draftOrigin(for: session)
            Self.key2TextEngine.convertAsync(
                keys: input,
                softKeys: model.draftSoftKeys(for: input),
                beamSize: model.beamSize,
                collectsCharacterMargins: model.collectsSpacebarConfidence,
                completion: model.reply { model, result in
                    model.applyPauseConversion(try? result.get(), from: origin)
                    model.syncTelemetry()
                })
        }
    }

    /// A late reply is for the same field and draft, outside the picker.
    func applyPauseConversion(_ conversion: IOSKey2TextConversion?, from origin: DraftOrigin) {
        guard enter(.later), let bridge, draftOrigin(for: bridge.session) == origin,
              !inlineDraft.isPicking,
              focusGate.mayWriteLate(), self.bridge === bridge, draftOrigin(for: bridge.session) == origin else { return }
        if let conversion, !conversion.candidates.isEmpty {
            let before = bridge.session.markedText
            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: conversion.keys, ifRevision: origin.revision)
            if bridge.session.markedText != before { railEpoch += 1 }
            if collectsSpacebarConfidence, self.bridge === bridge {
                let session = bridge.session
                keepSpacebarScores(session.spacebarGrainScores(from: conversion.candidates, forKeys: conversion.keys), in: session)
            }
        }
        update(railTyping: false)
    }

    struct DraftOrigin: Equatable {
        let field: UUID?
        let session: ObjectIdentifier
        let revision: Int
        let keys: String
        let text: String
        let confirmed: Int
    }

    private func draftOrigin(for session: CompositionSession) -> DraftOrigin {
        DraftOrigin(field: hostDocument, session: ObjectIdentifier(session), revision: session.draftRevision,
                          keys: session.buffer, text: session.markedText, confirmed: session.confirmedDraftPrefixCount)
    }

    /// The main thread stood still for up to 0.25 s: is this still the field of the draft?
    private func mayWriteAfterModelWait() -> Bool {
        modelWaitEndedForTesting?()
        return focusGate.mayWriteNow()
    }

    /// False: after the wait this is no longer the field of the draft, or not known to be. Nothing was written.
    private func finishKey2TextBeforeCommitIfNeeded(for key: Key) -> Bool {
        guard isKey2TextActive, let bridge else { return true }
        switch key {
        case .enter, .punctuation: break
        default: return true
        }
        let session = bridge.session
        guard !session.isEnglishMode, let request = session.draftCompletionRequest else { return true }

        pauseWork?.cancel()
        let origin = draftOrigin(for: session)
        let softKeys = draftSoftKeys(for: request.keys)
        let answer: String?
        if request.prefix.isEmpty {
            answer = Self.key2TextEngine.convertSync(keys: request.keys, softKeys: softKeys,
                                                      beamSize: 1, timeout: 0.25)?.candidateTexts.first
        } else {
            answer = Self.key2TextEngine.decodeWithForcedPrefixSync(
                keys: request.keys, softKeys: softKeys, forcedPrefix: request.prefix, timeout: 0.25)?.first
        }
        guard mayWriteAfterModelWait(), bridge === self.bridge, draftOrigin(for: session) == origin else { return false }
        if let answer {
            session.completeDraftTail(answer, for: request)
            syncTelemetry()
        }
        return true
    }

    /// Cheap keystroke hook: re-reads App Group settings at most once per 0.35 s.
    private func reloadSettingsIfStale() {
        if settingsReloadThrottle.shouldReload(now: ProcessInfo.processInfo.systemUptime) {
            applySettings(onKey: true)
        }
    }

    private func reloadSettings() {
        settingsReloadThrottle.markReloaded(now: ProcessInfo.processInfo.systemUptime)
        applySettings()
    }

    private func applySettings(onKey: Bool = false) {
        keyHaptics.apply(key2TextSettings.keyHapticPreset)
        let enabled = key2TextSettings.key2textEnabled
        let beam = key2TextSettings.key2textBeamSize
        let legendMode = key2TextSettings.keycapLegendMode
        let englishStyle = key2TextSettings.englishLegendStyle
        let alignment = key2TextSettings.zhuyinLayoutAlignment
        if englishStyle != englishLegendStyle { englishLegendStyle = englishStyle }
        if alignment != zhuyinLayoutAlignment { zhuyinLayoutAlignment = alignment }
        let trials = trialSettings.snapshot  // EXP-TRIAL-1P1
        if trials != trialFeatures {
            let endedSegmentTrial = trialFeatures.contains(.segmentPrefixCommit) && !trials.contains(.segmentPrefixCommit)
            trialFeatures = trials
            if !collectsSpacebarConfidence { spacebarConfidence = nil }
            if endedSegmentTrial { endSegmentLocks() }
        }
        if !trials.contains(.emojiPanel), isEmojiPanelOpen { isEmojiPanelOpen = false }
        let gripCalibration = key2TextSettings.gripCalibrationEnabled
        let resetGen = key2TextSettings.gripCalibrationResetGeneration
        let homingHaptics = key2TextSettings.homingHapticsEnabled
        let speedMode = key2TextSettings.glideSpeedMode
        if speedMode != glideSpeedMode { glideSpeedMode = speedMode }
        glideHapticStyle = key2TextSettings.glideHapticStyle
        glideHapticThrottle.isEnabled = key2TextSettings.glideHapticCooldownEnabled
        let developerMode = key2TextSettings.developerModeEnabled
        if !developerMode {
            heldInput = [:]
            inputMountID = nil
            inputVCID = nil
            controller?.clearInputMountForDiagnostics()
            IOSMemoryFlightRecorder.shared.configureInputPipeline(enabled: false)
        } else if canTraceInput {
            IOSMemoryFlightRecorder.shared.refreshInputPipeline(onKey: onKey)
            controller?.ensureInputDiagnosticsStarted(for: self)
        }
        let enKey2Text = key2TextSettings.enKey2TextEnabled
        // Turned off in the middle of a sentence: it counts from the next one on (Spec 080 Behavior 9).
        if enKey2Text != enKey2TextEnabled, enKey2Text || !isEnglishComposing { enKey2TextEnabled = enKey2Text }
        applyModelVariantIfIdle()
        let softKeyMix = key2TextSettings.softKeyMixEnabled
        if softKeyMix != softKeyMixEnabled {
            softKeyMixEnabled = softKeyMix
        }
        developerModeEnabled = developerMode
        // Every time, not only when Developer Mode changes: the switch alone can change while the keyboard stays loaded.
        syncUsage()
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
                cancelPendingCalibrationTap()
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

    /// Spec 055: one Touch Profiling tap line, written only in the test field of the Taipo app while its lock is
    /// valid, with Full Access, and never in a secure (password) field. The bridge asks for the field twice, and it must
    /// still be the field and the recording of the finger that went down.
    private func recordProfilingTap(_ resolution: TouchResolution, mode: String, horizontalPadding: Double) {
        guard !isSecureInput, let tap = resolution.tapObservation, let origin = resolution.origin,
              let recording = origin.recording else { return }
        Self.activeProfilingBridge?.recordKeyboardTap(
            in: { [weak self] in
                guard let self, let field = self.profilingField, field.document == origin.document,
                      !self.focusGate.hasLeft(origin) else { return nil }
                return field
            },
            recording: recording,
            mode: mode,
            key: String(resolution.key),
            x: tap.rawX,
            y: tap.rawY,
            keyCenterX: tap.keyCenterX,
            keyCenterY: tap.keyCenterY,
            keyboardWidth: tap.keyboardWidth + horizontalPadding * 2,
            calibrationMode: TouchProfilingCalibrationMode(appliedVariant: resolution.appliedCalibrationVariant),
            onNotRecorded: { [weak self] in self?.countProfilingTouch(.notRecorded, of: origin) }
        )
    }

    private var profilingField: TouchProfilingField? {
        guard let controller else { return nil }
        let contentType: UITextContentType?? = controller.hostProxy.textContentType
        let secure: Bool? = controller.secureInputOverrideForTesting ?? controller.hostProxy.isSecureTextEntry
        return TouchProfilingField(
            hasFullAccess: Self.fullAccessForTesting ?? controller.hasFullAccess,
            isSecureInput: isSecureInput || secure != false, // unknown counts as secure
            contentType: (contentType ?? nil)?.rawValue,
            document: hostDocument)
    }

    private let profilingCounter = TouchProfilingTouchCounter()

    /// Spec 055 Behavior 17: only for a finger that went down in the test field of a running recording, and never while the
    /// keyboard is in a password field or once it was in one since.
    func countProfilingTouch(_ code: TouchProfilingTouchCode, of origin: KeyTouchOrigin?) {
        guard !isSecureInput, focusGate.mayCount(origin), let recording = origin?.recording, let bridge = Self.activeProfilingBridge else { return }
        profilingCounter.count(code, recording: recording, in: bridge, mayWrite: { [weak self] in self?.mayWriteTouchCounts ?? false })
    }

    /// The host is asked again: no report may have come yet from a password field. Without an identifier the field is not known.
    private var mayWriteTouchCounts: Bool { profilingField.map { $0.hasFullAccess && !$0.isSecureInput && $0.document != nil } ?? false }

    private static let profilingBridge = TouchProfilingAppGroupBridge.appGroup()
    private static var activeProfilingBridge: TouchProfilingAppGroupBridge? { profilingBridgeForTesting ?? profilingBridge }
    /// Spec 055 unit-test seams: a folder in place of the App Group, and the answer of the system about Full Access. Two, so
    /// that a test folder alone allows nothing.
    static var profilingBridgeForTesting: TouchProfilingAppGroupBridge?
    static var fullAccessForTesting: Bool?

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

    private var rustTwoZoneSnapshot: RustSpatialPipeline.TwoZoneSnapshot {
        let snapshot = spatialCalibrator.twoZone.snapshot
        return ((snapshot.leftDx, snapshot.leftDy, UInt64(snapshot.leftCount)),
                (snapshot.rightDx, snapshot.rightDy, UInt64(snapshot.rightCount)))
    }

    private func resolveRustTouch(
        x: Double, y: Double, keys: [KeyGeometry], keyboardWidth: Double, softKeys: Bool
    ) -> TouchResolution? {
        guard let pipeline = RustInputSettings.ordinaryInput(
            isSecureInput: isSecureInput, backend: { rustSpatialPipeline }
        ), !keys.isEmpty else { return nil }
        _ = spatialLayout(keys: keys, width: keyboardWidth)
        guard rustSpatialLayoutReady else { return nil }
        let variant = gripCalibrationEnabled ? spatialCalibrator.variant : nil
        if variant == .hierarchical {
            let legacy = spatialCalibrator.twoZone.snapshot
            if pipeline.seed(left: (legacy.leftDx, legacy.leftDy, legacy.leftCount),
                             right: (legacy.rightDx, legacy.rightDy, legacy.rightCount)) {
                cacheHierarchicalState(newConfirmations: 0)
            }
        }
        let twoZone = variant == .twoZone ? rustTwoZoneSnapshot : nil
        guard let tap = pipeline.resolve(x: x, y: y, calibrated: variant == .hierarchical, twoZone: twoZone,
                                         softKeys: softKeys, secure: false) else { return nil }
        let key = keys[tap.index].char
        let softKey = tap.candidates.first.map { primary in
            Key2TextSoftKey(keys: tap.candidates.map { keys[$0.index].char },
                           probabilities: tap.candidates.map(\.probability),
                           fallbackKey: keys[primary.index].char)
        }
        let resolution = TouchResolution(key: key, geometricKey: key, wasAdapted: false, softKey: softKey)
        return attachCalibrationObservation(to: resolution, rawX: x, rawY: y, keys: keys,
                                            keyboardWidth: keyboardWidth, appliedCalibrationVariant: variant)
    }

    private func cancelPendingCalibrationTap() {
        spatialCalibrator.cancelPendingTap()
        rustSpatialPipeline?.cancelPendingTap()
    }

    private func spatialLayout(keys: [KeyGeometry], width: Double) -> HSBKeyLayout {
        if let cache = spatialLayoutCache, cache.width == width, cache.keys == keys { return cache.layout }
        let layout = HSBKeyLayout(keys: keys, gridWidth: width)
        spatialLayoutCache = (keys, width, layout)
        rustSpatialLayoutReady = rustSpatialPipeline?.setLayout(keys.map {
            .init(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height)
        }, gridWidth: width) ?? false
        return layout
    }

    private func recordCalibrationTap(_ tap: TouchOffsetCalibrator.PendingTap?) {
        guard gripCalibrationEnabled, !isSecureInput, let tap, let cache = spatialLayoutCache, let first = cache.keys.first else {
            cancelPendingCalibrationTap()
            return
        }
        // Divergence is computed here, at commit, from this tap's own raw point (several fingers can be down
        // between a touch's resolve and its commit), and before the tap changes either state.
        let rust = rustSpatialLayoutReady ? rustSpatialPipeline : nil
        let diverged: Bool
        if let rust {
            let legacy = rust.resolve(x: tap.rawX, y: tap.rawY, calibrated: false,
                                      twoZone: rustTwoZoneSnapshot,
                                      softKeys: false, secure: false).map { cache.keys[$0.index].char }
            let hierarchical = rust.resolve(x: tap.rawX, y: tap.rawY, calibrated: true,
                                            softKeys: false, secure: false).map { cache.keys[$0.index].char }
            diverged = legacy != hierarchical
        } else {
            diverged = spatialCalibrator.resolvePoint(x: tap.rawX, y: tap.rawY, keys: cache.keys, layout: cache.layout,
                                                      unitKeyWidth: first.frame.width, keyHeight: first.frame.height).diverged
        }
        recordSpatialTelemetryTap(diverged: diverged)
        var update = spatialCalibrator.recordTap(tap, layout: cache.layout, includesHierarchical: rustSpatialPipeline == nil)
        if let rust {
            update.hierarchical = rust.recordTap(x: tap.rawX, y: tap.rawY,
                                                centerX: tap.keyCenterX, centerY: tap.keyCenterY, secure: false)
        } else {
            rustSpatialPipeline?.cancelPendingTap()
        }
        noteSpatialUpdate(update)
        if update.any { persistSpatialState(force: false) }
    }

    private func confirmPendingCalibrationTap(forcePersist: Bool) {
        guard gripCalibrationEnabled, !isSecureInput else {
            cancelPendingCalibrationTap()
            return
        }
        var update = spatialCalibrator.confirmPendingTap(includesHierarchical: rustSpatialPipeline == nil)
        if let rustSpatialPipeline {
            update.hierarchical = rustSpatialPipeline.confirmPendingTap(secure: false)
        }
        noteSpatialUpdate(update)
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
        rustSpatialPipeline?.reset()
        Self.hsbSessionCache.invalidate()
        spatialTelemetry = SpatialCalibrationTelemetryPair()
        unpersistedCalibrationUpdates = 0
        unpersistedTelemetryUpdates = 0
    }

    /// Counts a calibrator update and copies the confirmed hierarchical statistics into the process cache.
    private func noteSpatialUpdate(_ update: SwitchableSpatialCalibrator.Update) {
        if update.twoZone { unpersistedCalibrationUpdates += 1 }
        if update.hierarchical {
            cacheHierarchicalState(newConfirmations: 1)
        }
    }

    private var currentHierarchicalState: HierarchicalSpatialCalibrator {
        guard let rustSpatialPipeline else { return spatialCalibrator.hierarchical }
        return HierarchicalSpatialCalibrator(snapshot: .decode(rustSpatialPipeline.snapshot))
    }

    private func cacheHierarchicalState(newConfirmations: Int) {
        Self.hsbSessionCache.record(currentHierarchicalState, generation: knownCalibrationResetGeneration,
                                    newConfirmations: newConfirmations)
    }

    /// Spec 058 SB27/SB30: applies a variant chosen in the App. In Secure Input nothing happens; the switch is
    /// applied when the field is left (`fieldBecameOrdinary()`). Both calibrator states and both telemetry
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
        guard enter(.closing), !isSecureInput, !spatialCalibrator.isSecureInput else { return }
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
           key2TextSettings.writeHierarchicalCalibration(currentHierarchicalState, generation: gen) {
            Self.hsbSessionCache.markWritten()
        }
    }

    /// Spec 065 Behavior 10: the one change from an ordinary field to a password field; `DraftFocusGate.enter` calls it
    /// once. It touches the keyboard's own memory only: no write to the host, not even an empty text.
    func fieldBecameSecure() {
        KeyboardViewController.applySecureInputSilence(true, from: controller, model: self, claim: false)
        isSecureInput = true
        rustProbe?.cancel()
        // Spec 058 SB27: drops both staged taps too.
        spatialCalibrator.setSecureInput(true)
        rustSpatialPipeline?.cancelPendingTap()
        heldInput = [:]
        profilingCounter.forget()
        traceInput(.dropSecureSwitch) // The secure-input gate deliberately suppresses this event.
        dropDraft()
        draftStartDocument = nil
        isEmojiPanelOpen = false
        hostChangeGuard.reset()
        Self.key2TextEngine.forgetText()
        voice?.fieldBecameSecure()
        (voicePreviewText, voiceAudioLevel) = ("", 0)
        if activePage != .english {
            pageBeforeSecureInput = activePage
            activePage = .english
        }
    }

    func fieldBecameOrdinary() {
        KeyboardViewController.applySecureInputSilence(false, from: controller, model: self, claim: false)
        isSecureInput = false
        spatialCalibrator.setSecureInput(false)
        voice?.fieldBecameOrdinary()
        hostChangeGuard.reset()
        if let prior = pageBeforeSecureInput {
            pageBeforeSecureInput = nil
            activePage = prior
        }
        // Spec 058 SB27: a variant switch made while in the secure field applies now.
        applySpatialVariantIfNeeded()
    }

    private func syncTelemetry() {
        let snapshot = Self.key2TextEngine.currentTelemetry()
        lastLatencyMs = snapshot.lastLatencyMs
        lastFootprintMiB = snapshot.lastFootprintMB
        supportsSoftKeyMix = snapshot.supportsSoftKeyMix
        lastSoftKeyCount = snapshot.lastSoftKeyCount
        let tag = Self.modelVariantTagForTesting ?? (Self.key2TextEngine.loadedModelVariant ?? Self.key2TextEngine.selectedModelVariant)?.displayTag ?? ""
        if tag != modelVariantTag {
            modelVariantTag = tag
        }
    }

    /// A deletion worked out from the text before the caret.
    func deleteBeforeCaret(_ count: Int) {
        cancelPendingCalibrationTap()
        englishTypingPrefix = ""
        target.writeDraft(Array(repeating: .deleteBackward, count: count))
    }

    /// The key the user just pressed, as it is.
    private func pressBridge(_ key: Key, using bridge: KeyboardBridge) {
        traceBridge { bridge.press(key) }
    }

    private func traceBridge<T>(_ body: () -> T) -> T {
        let start = ProcessInfo.processInfo.systemUptime
        traceInput(.bridgeEnter)
        let result = body()
        traceInput(.bridgeExit)
        let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1_000).rounded())
        traceInput(.bridgePressCount, elapsedMs: elapsedMs)
        return result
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

    private func triggerHaptic(for character: Character? = nil, needsHaptic: Bool = true) {
        keyHaptics.press(character, needsHaptic: needsHaptic)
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
    /// A result that waits then gets its button at once (Spec 037 IV81).
    /// Recording, 「辨識中…」 and 「插入語音結果」 (it has an action) never close on their own.
    static func isDismissibleBanner(_ banner: KeyboardVoiceBanner) -> Bool {
        switch banner {
        case .none, .insertResult, .recording, .recognizing: false
        case .needsFullAccess, .containerUnavailable, .cannotOpen, .interrupted, .error: true
        }
    }

    /// An error or a hint is on the rail, and the user has not closed it.
    var showsDismissibleBanner: Bool { bannerText != nil && Self.isDismissibleBanner(banner) }

    /// `✕` on the rail.
    func dismissBanner() {
        enter(.user)
        guard Self.isDismissibleBanner(banner) else { return }
        bannerDismissWork?.cancel()
        bannerDismissWork = nil
        hideBanner()
    }

    private func hideBanner() {
        dismissedBanner = banner
        voice.closeProblem()
        syncVoice()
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
            self?.enter(.later)  // the banner closes in a password field too
            guard let self, self.banner == new else { return }
            self.bannerDismissWork = nil
            self.hideBanner()
        }
        bannerDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bannerAutoDismissSeconds, execute: work)
    }

    /// TG7: the chips are for the keys as they were: one that is held while another finger types, deletes or sets a mark
    /// would send the old sentence and drop that key.
    private func noteRailKeys() {
        let keys = (isEnglishComposing ? englishComposition.keys : bridge?.session.buffer ?? "").hashValue
        guard keys != railKeys else { return }
        railKeys = keys
        railEpoch += 1
    }

    func update(railTyping: Bool? = nil) {
        refreshEnglishWordChips()
        focusGate.wrote(shownMarked)
        noteRailKeys()
        if isEnglishComposing {
            traceInput(.draftNonEmptyCount)
            isComposing = true
            candidates = englishComposition.candidates
            return
        }
        guard let session = bridge?.session else { return }
        if let railTyping { railWaitsForPause = railTyping }
        if session.buffer.isEmpty {
            railWaitsForPause = false
        }
        if spacebarConfidence?.revision != session.draftRevision { spacebarConfidence = nil }
        // LK7: the draft changed or ended: the recompute, and the keys it holds, are of no use.
        if let recompute, session.inlineRecomputeRequest != recompute.request { self.recompute = nil }
        isComposing = !session.buffer.isEmpty
        if isComposing { traceInput(.draftNonEmptyCount) }
        let isTrialOn = isTrialEnabled(.segmentPrefixCommit)
        // With the trial on `railCandidates` cuts the list.
        candidates = session.buffer.isEmpty ? [] : Array(session.currentDisplayCandidates.prefix(isTrialOn ? .max : Self.railLimit))
        let locked = isTrialOn ? session.lockedText : nil
        if locked != lockedText { lockedText = locked }
        syncKeycapVisualLead(session: session)
        if session.segmentLockCount != lastSegmentLockCount {
            lastSegmentLockCount = session.segmentLockCount
            railEpoch += 1
        }
        inlineDraft.sync()
        refreshSegmentPrefixes(session)
        let offered = offeredTailRail
        visibleTailRail = railWaitsForPause ? RailCandidate.retainingMatches(from: visibleTailRail, in: offered) : offered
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
        guard enter(.user) else { clearEnglishWordChips(); return }
        traceInput(.confirmChipTap)
        guard let typed = englishWordChips.first, englishWordChips.contains(text),
              let word = englishChipWord, word == typed else { return }
        guard focusGate.mayTapToSend() else { return }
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
            commitEnglishText(replaced + " ")
        } else {
            let fix: [DraftWrite] = text == word ? [] : Array(repeating: .deleteBackward, count: word.count) + [.insert(text)]
            target.writeDraft(fix + [.insert(" ")])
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
        enter(.host)
        focusGate.selectionChanged()
        focusGate.match()
        endRecomputeIfTheHostMoved()
        if hostChangeGuard.shouldIgnoreHostChange(now: ProcessInfo.processInfo.systemUptime,
                                                  currentBuffer: compositionGuardBuffer) {
            return
        }
        if !englishTypingPrefix.isEmpty, !hostEndsWithTypedWord(englishTypingPrefix) { clearEnglishWordChips() }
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
