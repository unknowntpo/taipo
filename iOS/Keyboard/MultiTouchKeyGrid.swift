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
    let resolveChar: (Double, Double) -> TouchResolution?
    let onCharTouchDown: (TouchResolution) -> Bool
    let onCommitChar: (TouchResolution, Bool) -> Void
    let onBackspace: () -> Void
    var onShift: () -> Void = {}
    let onHighlightChange: (TouchResolution?) -> Void
    /// EXP-TRIAL-1P1 Behavior 12: words selected by sliding left from Backspace; `ended` on release.
    var onBackspaceSwipe: ((_ words: Int, _ ended: Bool) -> Void)? = nil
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
    var resolveChar: ((Double, Double) -> TouchResolution?)?
    var onCharTouchDown: ((TouchResolution) -> Bool)?
    var onCommitChar: ((TouchResolution, Bool) -> Void)?
    var onBackspace: (() -> Void)?
    var onShift: (() -> Void)?
    var onHighlightChange: ((TouchResolution?) -> Void)?
    var onBackspacePressedChange: ((Bool) -> Void)?
    var onShiftPressedChange: ((Bool) -> Void)?
    var onBackspaceSwipe: ((Int, Bool) -> Void)?
    /// EXP-TRIAL-1P1 Behavior 12: the Backspace touch's start x and the words selected so far.
    private var backspaceSwipe: (id: RolloverTouchID, startX: CGFloat, words: Int)?

    private var tracker = MultiTouchRolloverTracker()
    // A new character commits the previous contact first, so only one uncommitted character owns this flag.
    private var uncommittedCharNeedsHaptic = true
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
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else {
            return nil
        }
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
        apply(tracker.reset())
    }

    // MARK: - UIResponder Multi-Touch Events

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let ordered = sortedTouches(touches)
        for touch in ordered {
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            let id = touchID(for: touch)

            if hitsBackspace(x: x, y: y) {
                if onBackspaceSwipe != nil { backspaceSwipe = (id, pt.x, 0) }
                apply(tracker.touchBegan(id: id, kind: .backspace))
            } else if hitsShift(x: x, y: y) {
                apply(tracker.touchBegan(id: id, kind: .shift))
            } else {
                // Commit prior uncommitted char touch(es) FIRST so `resolveChar` sees the updated buffer!
                if tracker.hasUncommittedCharTouch {
                    apply(tracker.commitPendingCharTouches())
                }
                if let resolution = resolveChar?(x, y) {
                    uncommittedCharNeedsHaptic = onCharTouchDown?(resolution) ?? true
                    apply(tracker.touchBegan(id: id, kind: .char(resolution)))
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
                    onBackspaceSwipe?(words, false)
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
        let ordered = sortedTouches(touches)
        for touch in ordered {
            let id = touchID(for: touch)
            if let swipe = backspaceSwipe, swipe.id == id {
                backspaceSwipe = nil
                if swipe.words > 0 { onBackspaceSwipe?(swipe.words, true) }
            }
            let resolution: TouchResolution?
            if tracker.isUncommittedCharTouch(id: id) {
                let pt = touch.location(in: self)
                let x = Double(pt.x)
                let y = Double(pt.y)
                resolution = isWithinDragBounds(x: x, y: y) ? resolveChar?(x, y) : nil
            } else {
                resolution = nil
            }
            apply(tracker.touchEnded(id: id, resolution: resolution))
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if backspaceSwipe?.id == touchID(for: touch) { backspaceSwipe = nil }
            apply(tracker.touchCancelled(id: touchID(for: touch)))
        }
    }

    // MARK: - Helpers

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

    private func apply(_ result: RolloverStepResult) {
        for event in result.events {
            switch event {
            case let .commitChar(resolution):
                let needsHaptic = uncommittedCharNeedsHaptic
                uncommittedCharNeedsHaptic = true
                onCommitChar?(resolution, needsHaptic)
            case .backspaceDelete:
                onBackspace?()
            case .startBackspaceRepeat:
                startBackspaceRepeatTimer()
            case .stopBackspaceRepeat:
                stopBackspaceRepeatTimer()
            case .triggerShift:
                onShift?()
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
                    guard let self, self.tracker.isBackspacePressed else {
                        self?.stopBackspaceRepeatTimer()
                        return
                    }
                    self.onBackspace?()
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
