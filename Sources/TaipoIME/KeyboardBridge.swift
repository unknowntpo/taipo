import Foundation
import TaipoCore

/// The host app's text field as an iOS keyboard sees it (`UITextDocumentProxy`), reduced to
/// what Taipo needs, so the keyboard logic is testable on any platform (Spec 009).
public protocol TextTarget: AnyObject {
    /// Inserts ordinary text, replacing marked text when present.
    func insert(_ string: String)
    /// Replaces the current marked (composing) text; "" removes it.
    func setMarked(_ string: String)
    /// Commits the marked text as ordinary text.
    func unmark()
    func deleteBackward()
    /// Moves the insertion point by `offset` characters (Spec 037 IV1: `.left`, `.right`).
    func moveCursor(by offset: Int)
    /// Spec 065 Behavior 10: text the keyboard holds, written in steps. False: the field refused a step; that one and
    /// the ones after it were not written. `insert` and `deleteBackward` alone are for the key the user just pressed.
    @discardableResult
    func writeDraft(_ steps: [DraftWrite]) -> Bool
    /// Spec 065 Behavior 12: the whole draft, only into the field `start`. False: `take` did not run, nothing was written.
    @discardableResult
    func sendDraft(from start: UUID?, _ take: () -> String?) -> Bool
}

/// One step of `TextTarget.writeDraft`.
public enum DraftWrite: Equatable, Sendable {
    case marked(String)
    case unmark, insert(String), deleteBackward
}

public extension TextTarget {
    /// Final text replaces the current mark in one guarded operation.
    @discardableResult
    func commitDraft(_ text: String) -> Bool { writeDraft([.insert(text)]) }

    @discardableResult
    func writeDraft(_ steps: [DraftWrite]) -> Bool {
        steps.forEach(write)
        return true
    }

    @discardableResult
    func sendDraft(from start: UUID?, _ take: () -> String?) -> Bool {
        if let text = take() { insert(text) }
        return true
    }

    internal func write(_ step: DraftWrite) {
        switch step {
        case let .marked(text): setMarked(text)
        case .unmark: unmark()
        case let .insert(text): insert(text)
        case .deleteBackward: deleteBackward()
        }
    }
}

/// Connects a `CompositionSession` to a `TextTarget`: the iOS counterpart of the macOS
/// controller's `apply` (Spec 009 K1–K5).
public final class KeyboardBridge {
    public let session: CompositionSession
    private let target: TextTarget
    /// Set before the write: the host may answer inside it, and then the draft may be gone when the write returns.
    private var shownMarked = ""
    /// Spec 065 Behavior 13: the app emptied the field: an answer still changes the draft, but does not write it there. The next
    /// key does, if the draft goes on.
    public var isFieldEmptied: () -> Bool = { false }

    public init(session: CompositionSession, target: TextTarget) {
        self.session = session
        self.target = target
    }

    /// Spec 065 Behavior 8: the draft was deleted to its last character while nothing could be written: its field still
    /// shows it. `syncMarkedText` takes it away there, `discardComposition` forgets it.
    public var showsDeletedDraft: Bool { !shownMarked.isEmpty && session.markedText.isEmpty }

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

    /// Spec 065 Behavior 12: a tap sends the whole draft into the field `start`, or not at all. False: the draft is as it
    /// was. `asEnter`: learns the picks as Enter does.
    public func sendDraft(from start: UUID?, asEnter: Bool) -> Bool {
        let sent = target.sendDraft(from: start) {
            let text = asEnter ? session.handle(.enter).commit : session.commitComposition()
            if text != nil { shownMarked = "" }
            return text
        }
        if sent { refreshMarked() }
        return sent
    }

    /// Commits the composition, if any, before voice input starts (Spec 037 Behavior 4).
    public func commitComposition() {
        if let text = session.commitComposition() { commit(text) }
        refreshMarked()
    }

    /// Called after a short pause in typing: the deep search of Spec 006.
    public func pause() {
        if session.deepen() { showAnswer() }
    }

    /// Inserts Key2Text candidates into the session and updates marked text if changed.
    @discardableResult
    public func insertGenerated(_ texts: [String], ifBuffer expected: String, ifRevision revision: Int? = nil) -> Bool {
        let changed = session.insertGenerated(texts, ifBuffer: expected, ifRevision: revision)
        if changed { showAnswer() }
        return changed
    }

    /// Refreshes marked text on the target to match the current session state.
    public func syncMarkedText() {
        refreshMarked()
    }

    /// Spec 051 Behavior 6: shows the segment panel's edited sentence as the marked text.
    public func previewMarked(_ text: String) {
        guard text != shownMarked else { return }
        mark(text)
    }

    /// Spec 051 Behavior 5: writes the composition to the host again, skipping the "already shown"
    /// check. The dedupe trusts that the host still holds what was last written; a host that
    /// dropped its marked text (e.g. a re-render of a SwiftUI `TextEditor`) would otherwise show
    /// nothing while the panel is open.
    public func reassertMarked() {
        let marked = session.markedText
        guard !marked.isEmpty else { return }
        mark(marked)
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
        if changed { showAnswer() }
        return changed
    }

    /// Spec 043 Behavior 10 (KX56): applies a forced-prefix decode for a deleted Chinese tail syllable.
    @discardableResult
    public func applyBackspaceForcedDecode(_ suffixes: [String]?, for request: SegmentForcedDecodeRequest) -> Bool {
        let changed = session.applyBackspaceForcedDecode(suffixes, for: request)
        if changed { showAnswer() }
        return changed
    }

    /// Spec 062 LK7: the text to the right of a pick, decoded again. Only the marked text changes.
    @discardableResult
    public func applyInlineRecompute(_ continuation: String, for request: InlineRecomputeRequest) -> Bool {
        let changed = session.applyInlineRecompute(continuation, for: request)
        if changed { refreshMarked() }
        return changed
    }

    /// Spec 069 SH18: the same with every result, so the rail can offer the others.
    @discardableResult
    public func applyInlineRecompute(_ continuations: [String], for request: InlineRecomputeRequest) -> Bool {
        let changed = session.applyInlineRecompute(continuations, for: request)
        if changed { refreshMarked() }
        return changed
    }

    /// Spec 051 Behavior 7: submits the edit or clears the mark if the edit deleted the whole draft.
    public func commitEdited(_ text: String) {
        guard session.maySend() else { return }
        let final = session.finishWithEditedText(text)
        if !final.isEmpty { return commit(final) }
        shownMarked = ""
        target.writeDraft([.marked(""), .unmark])
    }

    /// Spec 065 Behavior 14: puts a kept draft back and shows it.
    public func restore(_ kept: CompositionSession.KeptComposition) -> Bool {
        guard session.restore(kept) else { return false }
        shownMarked = ""
        refreshMarked()
        return true
    }

    /// Drops an active composition after an external cursor or field change in the host app.
    public func discardComposition() {
        session.discardComposition()
        shownMarked = ""
    }

    private func commit(_ text: String) {
        shownMarked = ""
        // Replacing the mark with ordinary text moves the host caret after it and discards its styling.
        target.commitDraft(text)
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

    private func showAnswer() { if !isFieldEmptied() { refreshMarked() } }

    private func refreshMarked() {
        let marked = session.markedText
        guard marked != shownMarked else { return }
        mark(marked)
    }

    private func mark(_ text: String) {
        shownMarked = text
        if !target.writeDraft([.marked(text)]) { shownMarked = "" }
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
