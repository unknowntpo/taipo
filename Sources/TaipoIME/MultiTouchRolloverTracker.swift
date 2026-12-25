import Foundation

/// Opaque touch identifier (e.g. `UInt(bitPattern: ObjectIdentifier(uiTouch))` on iOS).
public typealias RolloverTouchID = UInt

/// Kind of touch tracked by `MultiTouchRolloverTracker`.
public enum RolloverTouchKind: Equatable, Sendable {
    case char(TouchResolution)
    case backspace
    case shift
}

/// Side-effect events emitted synchronously by `MultiTouchRolloverTracker`.
public enum RolloverEvent: Equatable, Sendable {
    /// Commit a resolved character key (in exact FIFO rollover order).
    case commitChar(TouchResolution)
    /// Perform an immediate single backspace deletion.
    case backspaceDelete
    /// Start the press-and-hold backspace repeat timer.
    case startBackspaceRepeat
    /// Stop the press-and-hold backspace repeat timer.
    case stopBackspaceRepeat
    /// Trigger a Shift key press immediately on touch-down (supports Shift + letter rollover).
    case triggerShift
}

/// Snapshot returned after each touch event processed by `MultiTouchRolloverTracker`.
public struct RolloverStepResult: Equatable, Sendable {
    public let events: [RolloverEvent]
    public let highlightedChar: TouchResolution?
    public let isBackspacePressed: Bool
    public let isShiftPressed: Bool

    public init(
        events: [RolloverEvent],
        highlightedChar: TouchResolution?,
        isBackspacePressed: Bool,
        isShiftPressed: Bool
    ) {
        self.events = events
        self.highlightedChar = highlightedChar
        self.isBackspacePressed = isBackspacePressed
        self.isShiftPressed = isShiftPressed
    }
}

/// Pure-Swift multi-touch rollover state machine for zero-dropped-key fast two-thumb typing.
///
/// When a second character touch begins while an earlier character touch is still down,
/// all earlier uncommitted character touches are immediately committed in FIFO order and
/// marked `committed = true` so their subsequent `touchEnded` is a clean no-op.
/// Backspace and Shift touches are tracked independently so they never corrupt character rollover.
public struct MultiTouchRolloverTracker: Sendable {
    private struct TrackedTouch: Sendable {
        let id: RolloverTouchID
        var kind: RolloverTouchKind
        var committed: Bool
        var isOffBounds: Bool
    }

    private var activeTouches: [TrackedTouch] = []

    public init() {}

    /// Currently highlighted (popup-preview) character resolution: the latest uncommitted,
    /// in-bounds character touch, or `nil` if none.
    public var highlightedChar: TouchResolution? {
        for touch in activeTouches.reversed() {
            if !touch.committed, !touch.isOffBounds, case let .char(resolution) = touch.kind {
                return resolution
            }
        }
        return nil
    }

    /// `true` while at least one active touch is on the Backspace key.
    public var isBackspacePressed: Bool {
        activeTouches.contains {
            if case .backspace = $0.kind { return true }
            return false
        }
    }

    /// `true` while at least one active touch is on the Shift key.
    public var isShiftPressed: Bool {
        activeTouches.contains {
            if case .shift = $0.kind { return true }
            return false
        }
    }

    /// `true` if any active character touch has not yet been committed.
    public var hasUncommittedCharTouch: Bool {
        activeTouches.contains {
            guard !$0.committed else { return false }
            if case .char = $0.kind { return true }
            return false
        }
    }

    /// `true` if `id` corresponds to a currently active, uncommitted `.char` touch.
    public func isUncommittedCharTouch(id: RolloverTouchID) -> Bool {
        guard let touch = activeTouches.first(where: { $0.id == id }), !touch.committed else {
            return false
        }
        if case .char = touch.kind { return true }
        return false
    }

    /// Number of currently tracked active touches.
    public var activeTouchCount: Int {
        activeTouches.count
    }

    /// Commits all currently active, uncommitted `.char` touches in FIFO order and marks them
    /// `committed = true`. Leaves `.backspace` and `.shift` touches untouched.
    ///
    /// Call before resolving a newly landed character touch (so `InvisibleTouchResolver` sees the
    /// up-to-date buffer) or before Row 5 actions (Space / Enter / Punctuation / EN-注 switch).
    @discardableResult
    public mutating func commitPendingCharTouches() -> RolloverStepResult {
        var events: [RolloverEvent] = []
        for idx in activeTouches.indices {
            guard !activeTouches[idx].committed else { continue }
            if case let .char(resolution) = activeTouches[idx].kind {
                activeTouches[idx].committed = true
                events.append(.commitChar(resolution))
            }
        }
        return makeResult(events: events)
    }

    /// Handles a new touch beginning on the key grid.
    @discardableResult
    public mutating func touchBegan(id: RolloverTouchID, kind: RolloverTouchKind) -> RolloverStepResult {
        var events: [RolloverEvent] = []

        // Defensive cleanup if the same touch ID re-enters without an end/cancel.
        if let existingIdx = activeTouches.firstIndex(where: { $0.id == id }) {
            let removed = activeTouches.remove(at: existingIdx)
            if case .backspace = removed.kind, !isBackspacePressed {
                events.append(.stopBackspaceRepeat)
            }
        }

        switch kind {
        case .char:
            // Commit any prior uncommitted `.char` touches in FIFO order so fast rollover never drops a key.
            for idx in activeTouches.indices {
                guard !activeTouches[idx].committed else { continue }
                if case let .char(priorResolution) = activeTouches[idx].kind {
                    activeTouches[idx].committed = true
                    events.append(.commitChar(priorResolution))
                }
            }
            activeTouches.append(TrackedTouch(id: id, kind: kind, committed: false, isOffBounds: false))

        case .backspace:
            let wasBackspaceActive = isBackspacePressed
            activeTouches.append(TrackedTouch(id: id, kind: .backspace, committed: false, isOffBounds: false))
            events.append(.backspaceDelete)
            if !wasBackspaceActive {
                events.append(.startBackspaceRepeat)
            }

        case .shift:
            activeTouches.append(TrackedTouch(id: id, kind: .shift, committed: false, isOffBounds: false))
            events.append(.triggerShift)
        }

        return makeResult(events: events)
    }

    /// Updates the resolved key for an active, uncommitted character touch as the finger slides.
    /// Passing `nil` hides the visual popup while preserving `lastResolution` for fallback on lift.
    @discardableResult
    public mutating func touchMoved(id: RolloverTouchID, resolution: TouchResolution?) -> RolloverStepResult {
        guard let idx = activeTouches.firstIndex(where: { $0.id == id }) else {
            return makeResult(events: [])
        }
        guard !activeTouches[idx].committed else {
            return makeResult(events: [])
        }
        if case let .char(first) = activeTouches[idx].kind {
            if let resolution {
                activeTouches[idx].kind = .char(resolution.keepingOrigin(of: first))
                activeTouches[idx].isOffBounds = false
            } else {
                activeTouches[idx].isOffBounds = true
            }
        }
        return makeResult(events: [])
    }

    /// Handles a touch lifting off the key grid.
    /// If the touch is an uncommitted `.char` touch, commits `resolution ?? lastResolution`.
    @discardableResult
    public mutating func touchEnded(id: RolloverTouchID, resolution: TouchResolution? = nil) -> RolloverStepResult {
        guard let idx = activeTouches.firstIndex(where: { $0.id == id }) else {
            return makeResult(events: [])
        }
        let touch = activeTouches.remove(at: idx)
        var events: [RolloverEvent] = []

        switch touch.kind {
        case let .char(lastResolution):
            if !touch.committed {
                events.append(.commitChar(resolution?.keepingOrigin(of: lastResolution) ?? lastResolution))
            }
        case .backspace:
            if !isBackspacePressed {
                events.append(.stopBackspaceRepeat)
            }
        case .shift:
            break
        }

        return makeResult(events: events)
    }

    /// Cancels an active touch without committing. Stops backspace repeat if it was the last backspace touch.
    @discardableResult
    public mutating func touchCancelled(id: RolloverTouchID) -> RolloverStepResult {
        guard let idx = activeTouches.firstIndex(where: { $0.id == id }) else {
            return makeResult(events: [])
        }
        let touch = activeTouches.remove(at: idx)
        var events: [RolloverEvent] = []
        if case .backspace = touch.kind, !isBackspacePressed {
            events.append(.stopBackspaceRepeat)
        }
        return makeResult(events: events)
    }

    /// Clears all active touches without committing (e.g. on keyboard page switch or disappear).
    @discardableResult
    public mutating func reset() -> RolloverStepResult {
        let hadBackspace = isBackspacePressed
        activeTouches.removeAll(keepingCapacity: true)
        return makeResult(events: hadBackspace ? [.stopBackspaceRepeat] : [])
    }

    private func makeResult(events: [RolloverEvent]) -> RolloverStepResult {
        RolloverStepResult(
            events: events,
            highlightedChar: highlightedChar,
            isBackspacePressed: isBackspacePressed,
            isShiftPressed: isShiftPressed
        )
    }
}
