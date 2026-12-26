import SwiftUI
import TaipoIME
import TaipoIOSShared
import UIKit

/// Bridge allowing Row 5 controls (Space, Return, Punctuation, EN/注 switch) to flush any
/// currently held-down character thumb BEFORE firing their action, preserving exact key order
/// even when the user's opposite thumb hits Spacebar while lifting off the previous letter.
@MainActor
final class MultiTouchRolloverFlusher: ObservableObject {
    weak var captureView: MultiTouchCaptureUIView?

    func flushPendingCharTouches() {
        captureView?.flushPendingCharTouches()
    }
}

/// Thin UIKit `UIViewRepresentable` overlay providing native `isMultipleTouchEnabled = true`
/// rollover typing over the 4-row Zhuyin grid or 3-row 26-key English QWERTY grid.
struct MultiTouchTouchCaptureView: UIViewRepresentable {
    let backspaceFrame: PanelRect
    var shiftFrame: PanelRect? = nil
    var flusher: MultiTouchRolloverFlusher? = nil
    var keyLayoutCount = 0
    var onDiagnostics: (IOSInputPipelineEvent, KeyTouchOrigin?) -> Void = { _, _ in }
    var onLostTouch: (KeyTouchOrigin?) -> Void = { _ in }
    var onProfilingTouch: (TouchProfilingTouchCode, KeyTouchOrigin?) -> Void = { _, _ in }
    var timesInput: () -> Bool = { false }
    var onDelay: (IOSInputDelay, TimeInterval, KeyTouchOrigin?) -> Void = { _, _, _ in }
    var onCaptureLayout: (Int, Int, Int) -> Void = { _, _, _ in }
    /// Asked first when fingers go down, before the letter of an earlier finger goes in (Spec 080 Behavior 13).
    let fingersLand: () -> KeyTouchOrigin
    /// Asked once for each of these fingers, after that letter. True: this finger made it go in.
    let touchOrigin: (KeyTouchOrigin, Bool) -> KeyTouchOrigin
    let resolveChar: (Double, Double) -> TouchResolution?
    let onCharTouchDown: (TouchResolution) -> Bool
    let onCommitChar: (TouchResolution, Bool) -> Void
    /// False: this finger deletes nothing more (Spec 080 Behavior 14).
    let onBackspace: (KeyTouchOrigin) -> Bool
    var onShift: () -> Void = {}
    let onHighlightChange: (TouchResolution?) -> Void
    /// EXP-TRIAL-1P1 Behavior 12: words selected by sliding left from Backspace; `ended` on release.
    var onBackspaceSwipe: ((_ words: Int, _ ended: Bool, _ origin: KeyTouchOrigin) -> Void)? = nil
    let onBackspacePressedChange: (Bool) -> Void
    var onShiftPressedChange: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> MultiTouchCaptureUIView {
        let view = MultiTouchCaptureUIView()
        applyConfig(to: view)
        flusher?.captureView = view
        return view
    }

    func updateUIView(_ uiView: MultiTouchCaptureUIView, context: Context) {
        applyConfig(to: uiView)
        flusher?.captureView = uiView
    }

    private func applyConfig(to view: MultiTouchCaptureUIView) {
        view.backspaceFrame = backspaceFrame
        view.shiftFrame = shiftFrame
        view.onDiagnostics = onDiagnostics
        view.onLostTouch = onLostTouch
        view.onProfilingTouch = onProfilingTouch
        view.timesInput = timesInput
        view.onDelay = onDelay
        view.onCaptureLayout = onCaptureLayout
        view.keyLayoutCount = keyLayoutCount
        view.reportCaptureLayout()
        view.fingersLand = fingersLand
        view.touchOrigin = touchOrigin
        view.resolveChar = resolveChar
        view.onCharTouchDown = onCharTouchDown
        view.onCommitChar = onCommitChar
        view.onBackspace = onBackspace
        view.onShift = onShift
        view.onHighlightChange = onHighlightChange
        view.onBackspacePressedChange = onBackspacePressedChange
        view.onShiftPressedChange = onShiftPressedChange
        view.onBackspaceSwipe = onBackspaceSwipe
    }
}

/// Native UIKit multi-touch capture surface backed by `MultiTouchRolloverTracker`.
///
/// Key guarantees:
/// - `isMultipleTouchEnabled = true`, `isExclusiveTouch = false` (supports simultaneous two-thumb rollover
///   AND seamless overlap with Row 5 Spacebar/Return/EN-注 taps).
/// - `hitTest(_:with:)` strictly limits capture to `bounds` so Row 5 & top bar are never swallowed.
/// - `isAccessibilityElement = false` + `accessibilityElementsHidden = true` so VoiceOver & XCUITest
///   continue to discover the underlying SwiftUI keycap accessibility elements cleanly.
/// - Backspace press-and-hold repeats after 0.35 s delay every 0.085 s until that specific touch ends/cancels.
final class MultiTouchCaptureUIView: UIView {
    var backspaceFrame = PanelRect(x: 0, y: 0, width: 0, height: 0)
    var shiftFrame: PanelRect?
    /// Spec 053 MF17, Spec 058 SB27: called only after a callback of the same event that asks for the field: `fingersLand`,
    /// or the one of the key. Before that a touch may already be in a password field, so hit tests are not counted at all.
    var onDiagnostics: (IOSInputPipelineEvent, KeyTouchOrigin?) -> Void = { _, _ in }
    /// Spec 053 MF20: a finger is gone and its letter goes nowhere. Nothing asks for the field here.
    var onLostTouch: (KeyTouchOrigin?) -> Void = { _ in }
    /// Spec 055 Behavior 17: what happened to a letter finger, with where it went down. Nothing asks for the field here.
    var onProfilingTouch: (TouchProfilingTouchCode, KeyTouchOrigin?) -> Void = { _, _ in }
    /// Whether `onDelay` counts now.
    var timesInput: () -> Bool = { false }
    var onDelay: (IOSInputDelay, TimeInterval, KeyTouchOrigin?) -> Void = { _, _, _ in }
    /// When the event that is handled now came in; nil outside of one.
    private var receivedAt: TimeInterval?
    var onCaptureLayout: (Int, Int, Int) -> Void = { _, _, _ in }
    var keyLayoutCount = 0
    private var lastCaptureSize: CGSize = .zero
    private var lastKeyLayoutCount = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        reportCaptureLayout()
    }

    func reportCaptureLayout() {
        let size = bounds.size
        guard size.width > 0, size.height > 0,
              size != lastCaptureSize || keyLayoutCount != lastKeyLayoutCount else { return }
        lastCaptureSize = size
        lastKeyLayoutCount = keyLayoutCount
        onCaptureLayout(Int(size.width.rounded()), Int(size.height.rounded()), keyLayoutCount)
    }

    var fingersLand: (() -> KeyTouchOrigin)?
    var touchOrigin: ((KeyTouchOrigin, Bool) -> KeyTouchOrigin)?
    var resolveChar: ((Double, Double) -> TouchResolution?)?
    var onCharTouchDown: ((TouchResolution) -> Bool)?
    var onCommitChar: ((TouchResolution, Bool) -> Void)?
    var onBackspace: ((KeyTouchOrigin) -> Bool)?
    var onShift: (() -> Void)?
    var onHighlightChange: ((TouchResolution?) -> Void)?
    var onBackspacePressedChange: ((Bool) -> Void)?
    var onShiftPressedChange: ((Bool) -> Void)?
    var onBackspaceSwipe: ((Int, Bool, KeyTouchOrigin) -> Void)?
    /// The fingers on `⌫` whose field is still there, in the order they went down. The repeats belong to the first.
    private var deleting: [(id: RolloverTouchID, origin: KeyTouchOrigin)] = []
    /// EXP-TRIAL-1P1 Behavior 12: the Backspace touch's start x and the words selected so far.
    private var backspaceSwipe: (id: RolloverTouchID, startX: CGFloat, words: Int)?

    private var tracker = MultiTouchRolloverTracker()
    // A new character commits the previous contact first, so only one uncommitted character owns this flag.
    private var uncommittedCharNeedsHaptic = true
    /// Where the finger of that character went down.
    private var uncommittedOrigin: KeyTouchOrigin?
    private var lastHighlightedChar: TouchResolution?
    private var lastBackspacePressed = false
    private var lastShiftPressed = false

    private var backspaceDelayWork: DispatchWorkItem?
    private var backspaceRepeatTimer: Timer?

    private static let backspaceRepeatDelay: TimeInterval = 0.35
    private static let backspaceRepeatInterval: TimeInterval = 0.085
    private static let dragMargin: Double = 28.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    deinit {
        backspaceDelayWork?.cancel()
        backspaceRepeatTimer?.invalidate()
    }

    private func configure() {
        // On iOS 27.3 the remote keyboard can skip hitTest entirely for a clear
        // UIViewRepresentable over SwiftUI keycaps with allowsHitTesting(false).
        // On-device, contentShape(.interaction, Rectangle()) and the default
        // UIInputViewController background both still skipped the capture view.
        // This 1/255 fill restores hits with no visible color change in Liquid Glass
        // or Spotlight. Remove it when iOS 1.2 combines the 41 keycaps and multitouch
        // capture into one UIKit layer.
        backgroundColor = UIColor.black.withAlphaComponent(1.0 / 255.0)
        isOpaque = false
        alpha = 1.0
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else { return nil }
        return self
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            resetAllTouches()
        }
    }

    /// Commits any active uncommitted character touches in FIFO order without ending their UIKit tracking.
    func flushPendingCharTouches() {
        guard tracker.hasUncommittedCharTouch else { return }
        apply(tracker.commitPendingCharTouches())
    }

    /// Cancels all active touches and stops any repeat timers (e.g., when view detaches on page switch).
    func resetAllTouches() {
        deleting = []
        if tracker.hasUncommittedCharTouch { loseTouch() }
        apply(tracker.reset())
    }

    // MARK: - UIResponder Multi-Touch Events

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let received = ProcessInfo.processInfo.systemUptime
        receivedAt = received
        defer { receivedAt = nil }
        let ordered = sortedTouches(touches)
        let landed = fingersLand?()
        for touch in ordered {
            // After the field of this finger is known.
            func count(_ origin: KeyTouchOrigin?) {
                onDiagnostics(.touchesBeganCount, origin)
                onDelay(.touchToKeyboard, received - touch.timestamp, origin)
            }
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            let id = touchID(for: touch)

            if hitsBackspace(x: x, y: y) {
                if onBackspaceSwipe != nil { backspaceSwipe = (id, pt.x, 0) }
                deleting.removeAll { $0.id == id }
                let origin = landed.flatMap { touchOrigin?($0, false) }
                if let origin { deleting.append((id, origin)) }
                count(origin)
                apply(tracker.touchBegan(id: id, kind: .backspace), finger: id)
                // A finger that lost its field stopped the repeats and is still down: this one begins its own.
                if backspaceDelayWork == nil, deleting.first?.id == id { startBackspaceRepeatTimer() }
            } else if hitsShift(x: x, y: y) {
                apply(tracker.touchBegan(id: id, kind: .shift))
                count(nil)
            } else {
                // Commit prior uncommitted char touch(es) FIRST so `resolveChar` sees the updated buffer!
                let isAfterLetter = tracker.hasUncommittedCharTouch
                if isAfterLetter {
                    apply(tracker.commitPendingCharTouches())
                }
                let origin = landed.flatMap { touchOrigin?($0, isAfterLetter) }
                count(origin)
                onProfilingTouch(.down, origin)
                if var resolution = resolveChar?(x, y) {
                    resolution.origin = origin
                    uncommittedOrigin = origin
                    uncommittedCharNeedsHaptic = onCharTouchDown?(resolution) ?? true
                    apply(tracker.touchBegan(id: id, kind: .char(resolution)))
                } else {
                    onDiagnostics(.resolveNilCount, origin)
                    onProfilingTouch(.notRecorded, origin)
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = touchID(for: touch)
            if let swipe = backspaceSwipe, swipe.id == id {
                // Sliding left takes over from the repeat timer; one callback per word step.
                let words = BackspaceSwipeDelete.words(forTranslation: touch.location(in: self).x - swipe.startX)
                if words > 0 { stopBackspaceRepeatTimer() }
                if words != swipe.words {
                    backspaceSwipe?.words = words
                    if let origin = origin(ofDeleting: id) { onBackspaceSwipe?(words, false, origin) }
                }
                continue
            }
            guard tracker.isUncommittedCharTouch(id: id) else { continue }
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            if isWithinDragBounds(x: x, y: y) {
                let resolution = resolveChar?(x, y)
                apply(tracker.touchMoved(id: id, resolution: resolution))
            } else {
                apply(tracker.touchMoved(id: id, resolution: nil))
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        receivedAt = ProcessInfo.processInfo.systemUptime
        defer { receivedAt = nil }
        let ordered = sortedTouches(touches)
        for touch in ordered {
            let id = touchID(for: touch)
            if let swipe = backspaceSwipe, swipe.id == id {
                backspaceSwipe = nil
                if swipe.words > 0, let origin = origin(ofDeleting: id) { onBackspaceSwipe?(swipe.words, true, origin) }
            }
            deleting.removeAll { $0.id == id }
            let resolution: TouchResolution?
            var isOut = false
            if tracker.isUncommittedCharTouch(id: id) {
                let pt = touch.location(in: self)
                let x = Double(pt.x)
                let y = Double(pt.y)
                isOut = !isWithinDragBounds(x: x, y: y)
                resolution = isOut ? nil : resolveChar?(x, y)
            } else {
                resolution = nil
            }
            apply(tracker.touchEnded(id: id, resolution: resolution))
            if isOut {
                onDiagnostics(.touchSlidOutCount, uncommittedOrigin)  // its last letter went in, which asked for the field
                onProfilingTouch(.slidOut, uncommittedOrigin)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if backspaceSwipe?.id == touchID(for: touch) { backspaceSwipe = nil }
            deleting.removeAll { $0.id == touchID(for: touch) }
            if tracker.isUncommittedCharTouch(id: touchID(for: touch)) { loseTouch() }
            apply(tracker.touchCancelled(id: touchID(for: touch)))
        }
    }

    // MARK: - Helpers

    private func loseTouch() {
        onLostTouch(uncommittedOrigin)
        onProfilingTouch(.cancelled, uncommittedOrigin)
    }

    private func touchID(for touch: UITouch) -> RolloverTouchID {
        UInt(bitPattern: ObjectIdentifier(touch))
    }

    private func sortedTouches(_ touches: Set<UITouch>) -> [UITouch] {
        guard touches.count > 1 else { return Array(touches) }
        return touches.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            return touchID(for: lhs) < touchID(for: rhs)
        }
    }

    private func hitsBackspace(x: Double, y: Double) -> Bool {
        guard backspaceFrame.width > 0, backspaceFrame.height > 0 else { return false }
        // Backspace sits in the bottom-right corner of the grid; extending to the right/bottom
        // edge eliminates any sub-point edge misses while never intruding on `/` or `M`.
        return x >= backspaceFrame.minX && y >= backspaceFrame.minY
    }

    private func hitsShift(x: Double, y: Double) -> Bool {
        guard let shiftFrame, shiftFrame.width > 0, shiftFrame.height > 0 else { return false }
        // Shift sits in the bottom-left corner of the 3-row English grid.
        return x <= shiftFrame.maxX && y >= shiftFrame.minY
    }

    private func isWithinDragBounds(x: Double, y: Double) -> Bool {
        x >= -Self.dragMargin
            && x <= Double(bounds.width) + Self.dragMargin
            && y >= -Self.dragMargin
            && y <= Double(bounds.height) + Self.dragMargin
    }

    private func origin(ofDeleting id: RolloverTouchID) -> KeyTouchOrigin? { deleting.first { $0.id == id }?.origin }

    /// One deletion of the finger `id`. False ends the repeats and the slide over words for this finger only.
    private func deleteOnce(_ id: RolloverTouchID) {
        guard let origin = origin(ofDeleting: id), onBackspace?(origin) == false else { return }
        deleting.removeAll { $0.id == id }
        if deleting.isEmpty { stopBackspaceRepeatTimer() }
    }

    /// `finger`: the one that went down, for a deletion.
    private func apply(_ result: RolloverStepResult, finger: RolloverTouchID? = nil) {
        for event in result.events {
            switch event {
            case let .commitChar(resolution):
                let needsHaptic = uncommittedCharNeedsHaptic
                uncommittedCharNeedsHaptic = true
                onCommitChar?(resolution, needsHaptic)
                if resolution.origin?.isOfPasswordField == true { continue }
                onDiagnostics(.commitCharCount, resolution.origin)
                if let receivedAt { timeUntilScreen(from: receivedAt, of: resolution.origin) }
            case .backspaceDelete:
                let origin = finger.flatMap { self.origin(ofDeleting: $0) }
                if let finger { deleteOnce(finger) }
                onDiagnostics(.gridBackspace, origin)
            case .startBackspaceRepeat:
                if !deleting.isEmpty { startBackspaceRepeatTimer() }
            case .stopBackspaceRepeat:
                stopBackspaceRepeatTimer()
            case .triggerShift:
                onShift?()
                onDiagnostics(.gridShift, nil)
            }
        }

        if result.highlightedChar != lastHighlightedChar {
            lastHighlightedChar = result.highlightedChar
            onHighlightChange?(result.highlightedChar)
        }
        if result.isBackspacePressed != lastBackspacePressed {
            lastBackspacePressed = result.isBackspacePressed
            onBackspacePressedChange?(result.isBackspacePressed)
        }
        if result.isShiftPressed != lastShiftPressed {
            lastShiftPressed = result.isShiftPressed
            onShiftPressedChange?(result.isShiftPressed)
        }
    }

    /// Runs once, at the first screen update after the work of this event.
    private final class NextFrame: NSObject {
        let act: () -> Void
        init(_ act: @escaping () -> Void) { self.act = act }
        @objc func tick(_ link: CADisplayLink) {
            link.invalidate()
            act()
        }
    }

    private func timeUntilScreen(from received: TimeInterval, of origin: KeyTouchOrigin?) {
        guard timesInput() else { return }
        let next = NextFrame { [weak self] in
            self?.onDelay(.liftToScreen, ProcessInfo.processInfo.systemUptime - received, origin)
        }
        CADisplayLink(target: next, selector: #selector(NextFrame.tick)).add(to: .main, forMode: .common)
    }

    private func startBackspaceRepeatTimer() {
        stopBackspaceRepeatTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.tracker.isBackspacePressed else { return }
            self.backspaceRepeatTimer?.invalidate()
            self.backspaceRepeatTimer = Timer.scheduledTimer(
                withTimeInterval: Self.backspaceRepeatInterval,
                repeats: true
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.tracker.isBackspacePressed, let first = self.deleting.first else {
                        self?.stopBackspaceRepeatTimer()
                        return
                    }
                    self.deleteOnce(first.id)
                }
            }
        }
        backspaceDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backspaceRepeatDelay, execute: work)
    }

    private func stopBackspaceRepeatTimer() {
        backspaceDelayWork?.cancel()
        backspaceDelayWork = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }
}
