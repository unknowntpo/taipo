import TaipoCore

/// The host app's text field as an iOS keyboard sees it (`UITextDocumentProxy`), reduced to
/// what Taipo needs, so the keyboard logic is testable on any platform (Spec 009).
public protocol TextTarget: AnyObject {
    func insert(_ string: String)
    /// Replaces the current marked (composing) text; "" removes it.
    func setMarked(_ string: String)
    /// Commits the marked text as ordinary text.
    func unmark()
    func deleteBackward()
    /// Moves the insertion point by `offset` characters (Spec 037 IV1: `.left`, `.right`).
    func moveCursor(by offset: Int)
}

/// Connects a `CompositionSession` to a `TextTarget`: the iOS counterpart of the macOS
/// controller's `apply` (Spec 009 K1–K5).
public final class KeyboardBridge {
    public let session: CompositionSession
    private let target: TextTarget
    private var shownMarked = ""

    public init(session: CompositionSession, target: TextTarget) {
        self.session = session
        self.target = target
    }

    public func press(_ key: Key) {
        let response = session.handle(key)
        if let text = response.commit { commit(text) }
        if !response.consumed { passThrough(key) }
        refreshMarked()
    }

    /// A tap on candidate `index` in the candidate bar.
    public func tapCandidate(_ index: Int) {
        if let text = session.select(index) { commit(text) }
        refreshMarked()
    }

    /// Commits the composition, if any, before voice input starts (Spec 037 Behavior 4).
    public func commitComposition() {
        if let text = session.commitComposition() { commit(text) }
        refreshMarked()
    }

    /// Called after a short pause in typing: the deep search of Spec 006.
    public func pause() {
        if session.deepen() { refreshMarked() }
    }

    /// Inserts Key2Text candidates into the session and updates marked text if changed.
    @discardableResult
    public func insertGenerated(_ texts: [String], ifBuffer expected: String, ifRevision revision: Int? = nil) -> Bool {
        let changed = session.insertGenerated(texts, ifBuffer: expected, ifRevision: revision)
        if changed { refreshMarked() }
        return changed
    }

    /// Refreshes marked text on the target to match the current session state.
    public func syncMarkedText() {
        refreshMarked()
    }

    /// Spec 051 Behavior 6: shows the segment panel's edited sentence as the marked text.
    public func previewMarked(_ text: String) {
        guard text != shownMarked else { return }
        target.setMarked(text)
        shownMarked = text
    }

    /// Spec 051 Behavior 5: writes the composition to the host again, skipping the "already shown"
    /// check. The dedupe trusts that the host still holds what was last written; a host that
    /// dropped its marked text (e.g. a re-render of a SwiftUI `TextEditor`) would otherwise show
    /// nothing while the panel is open.
    public func reassertMarked() {
        let marked = session.markedText
        guard !marked.isEmpty else { return }
        target.setMarked(marked)
        shownMarked = marked
    }

    /// Spec 062 LK1: locks a prefix word inside the composition. Nothing is sent: the marked text
    /// stays the whole sentence (it changes only when a homophone replaces the first character).
    /// False when the prefix is stale.
    @discardableResult
    public func lockSegment(_ prefix: SegmentPrefixCandidate) -> Bool {
        guard session.lockSegment(prefix) else { return false }
        refreshMarked()
        return true
    }

    /// Spec 062 SP3/SP4: applies a forced-prefix decode and re-marks the draft when it changed.
    @discardableResult
    public func insertForcedContinuations(_ suffixes: [String], for request: SegmentForcedDecodeRequest) -> Bool {
        let changed = session.insertForcedContinuations(suffixes, for: request)
        if changed { refreshMarked() }
        return changed
    }

    /// Spec 062 LK7: the text to the right of a pick, decoded again. Only the marked text changes.
    @discardableResult
    public func applyInlineRecompute(_ continuation: String, for request: InlineRecomputeRequest) -> Bool {
        let changed = session.applyInlineRecompute(continuation, for: request)
        if changed { refreshMarked() }
        return changed
    }

    /// Spec 051 Behavior 7: commits the edited sentence with `insertText` (clear marked, unmark,
    /// insert) so search and URL fields that dislike marked text still get the final string.
    public func commitEdited(_ text: String) {
        let final = session.finishWithEditedText(text)
        target.setMarked("")
        target.unmark()
        if !final.isEmpty { target.insert(final) }
        shownMarked = ""
    }

    /// Drops an active composition after an external cursor or field change in the host app.
    public func discardComposition() {
        session.discardComposition()
        shownMarked = ""
    }

    private func commit(_ text: String) {
        target.setMarked(text)
        target.unmark()
        shownMarked = ""
    }

    private func passThrough(_ key: Key) {
        switch key {
        case .space: target.insert(" ")
        case .enter: target.insert("\n")
        case .backspace: target.deleteBackward()
        case let .char(c), let .punctuation(c): target.insert(String(c))
        case let .keypadDigit(d): target.insert(String(d))
        case .equals: target.insert("=")
        case .left: target.moveCursor(by: -1)
        case .right: target.moveCursor(by: 1)
        case .tab: target.insert("\t")
        case .shiftTab, .escape, .up, .down, .pageUp, .pageDown, .other: break
        }
    }

    private func refreshMarked() {
        let marked = session.markedText
        guard marked != shownMarked else { return }
        target.setMarked(marked)
        shownMarked = marked
    }
}

/// The Dachen layout drawn by the iOS keyboard: number row first (Zhuyin and tones live there).
public enum KeyboardLayout {
    public static let rows: [[Character]] = [
        Array("1234567890-"),
        Array("qwertyuiop"),
        Array("asdfghjkl;"),
        Array("zxcvbnm,./"),
    ]
}

/// Spec 037 Behavior 2: the keyboard's fixed height and what its content needs.
public enum KeyboardMetrics {
    public static let height: Double = 330
    public static let candidateBar: Double = 44
    public static let keyRow: Double = 46
    public static let keyRows = 5
    public static let rowSpacing: Double = 9
    public static let verticalPadding: Double = 8
    /// 44 + 5 × 46 + 4 × 9 + 2 × 8 = 326 pt.
    public static var contentHeight: Double {
        candidateBar + Double(keyRows) * keyRow + Double(keyRows - 1) * rowSpacing + 2 * verticalPadding
    }
}
