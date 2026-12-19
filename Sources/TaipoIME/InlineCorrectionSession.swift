import Foundation
import TaipoCore

// Spec 056 Behavior 6–9: the iOS 1.1 "tap a character in the draft → pick from the full grid →
// collapse back to the keyboard" state machine. It never regenerates the tail (Spec 051
// Behavior 12 stays with `SegmentEditController`), so every other segment is left untouched.

/// The segment a picker was opened on, pinned to the revision and to that one opening.
public struct InlineCorrectionTarget: Equatable, Sendable {
    public let segmentIndex: Int
    /// The segment text when the picker opened; a different text at apply time means stale.
    public let segmentText: String
    let revision: Int
    /// Spec 056 Behavior 6: unique per `openPicker` call across all sessions, so a tap from an
    /// earlier opening (another segment, the same segment closed and opened again, or another
    /// session) is stale.
    let openID: UUID
}

public enum InlineCorrectionOutcome: Equatable, Sendable {
    /// `text` is the whole edited composition; `range` is the replaced segment's character range in it.
    case applied(text: String, range: Range<Int>)
    /// The target was revoked (another opening, close) or the session changed since it was taken
    /// (refresh, another apply, undo).
    case stale
    /// Empty replacement or punctuation target.
    case invalid
}

public final class InlineCorrectionSession {
    /// The current composition as an immutable value snapshot.
    public private(set) var model: SegmentCorrectionModel
    /// Counts every change, so a late tap or a late model refresh can tell it is stale.
    public private(set) var revision = 0
    /// The picker that is open now, if any.
    public private(set) var openTarget: InlineCorrectionTarget?
    /// Spec 056 Behavior 7: the snapshot before the last apply, valid only at `undoRevision`.
    private var undoSnapshot: SegmentCorrectionModel?
    private var undoRevision = -1
    private let lexicon: SegmentCorrectionLexicon?

    /// Nil without a snapshot, without segments, or under Secure Input (Spec 051 Behavior 5).
    public init?(snapshot: SegmentEditSnapshot?, isSecureInput: Bool, lexicon: SegmentCorrectionLexicon?) {
        guard !isSecureInput, let snapshot, !snapshot.text.isEmpty else { return nil }
        let built = SegmentCorrectionModel(snapshot: snapshot, lexicon: lexicon)
        guard !built.segments.isEmpty else { return nil }
        model = built
        self.lexicon = lexicon
    }

    /// The edited composition; equal to the shown text until the first apply.
    public var text: String { model.text }
    public var segments: [SegmentCorrectionModel.Segment] { model.segments }
    public var isEdited: Bool { model.isEdited }
    public var canUndo: Bool { undoSnapshot != nil && undoRevision == revision }

    /// Opens the picker on segment `index` and revokes the target of any earlier opening. Nil (and
    /// the earlier target still revoked) for an out-of-range or punctuation segment.
    @discardableResult
    public func openPicker(at index: Int) -> InlineCorrectionTarget? {
        openTarget = nil
        guard model.segments.indices.contains(index), !model.segments[index].isPunctuation else { return nil }
        let target = InlineCorrectionTarget(segmentIndex: index, segmentText: model.segments[index].text,
                                            revision: revision, openID: UUID())
        openTarget = target
        return target
    }

    /// Spec 056 Behavior 3: every replacement for the target, untruncated; empty when stale.
    public func candidates(for target: InlineCorrectionTarget) -> [SegmentCorrectionModel.Replacement] {
        guard isCurrent(target) else { return [] }
        return model.allReplacements(at: target.segmentIndex)
    }

    /// Spec 056 Behavior 5: one page of `candidates(for:)`.
    public func page(for target: InlineCorrectionTarget, index: Int, size: Int) -> CorrectionPage {
        CorrectionPage.slice(candidates(for: target), index: index, size: size)
    }

    /// Spec 056 Behavior 6: replaces only the target segment with `replacement` and closes the
    /// picker. No tail regeneration; a stale or invalid target changes nothing.
    @discardableResult
    public func apply(_ replacement: String, to target: InlineCorrectionTarget) -> InlineCorrectionOutcome {
        guard isCurrent(target) else { return .stale }
        guard !model.segments[target.segmentIndex].isPunctuation, !replacement.isEmpty else { return .invalid }
        let before = model
        guard model.replace(at: target.segmentIndex, with: replacement) else { return .invalid }
        revision += 1
        undoSnapshot = before
        undoRevision = revision
        openTarget = nil
        return .applied(text: model.text, range: model.characterRange(at: target.segmentIndex))
    }

    /// Spec 056 Behavior 8: closes the picker; applied replacements stay in `text`. The target of
    /// this opening is revoked: a late tap on it returns `.stale`.
    public func closePicker() {
        openTarget = nil
    }

    /// Spec 056 Behavior 7: reverts the last apply (one step). False when there is nothing to
    /// undo or anything changed since that apply.
    @discardableResult
    public func undoLastInlineCorrection() -> Bool {
        guard canUndo, let snapshot = undoSnapshot else { return false }
        model = snapshot
        undoSnapshot = nil
        revision += 1
        openTarget = nil
        return true
    }

    /// Spec 056 Behavior 9: adopts a newer composition (a late model result) only when nothing
    /// changed since `requestedAt`, no picker is open, and the user has applied no replacement.
    /// Accepting it bumps the revision, so any target taken earlier becomes stale.
    @discardableResult
    public func refresh(with snapshot: SegmentEditSnapshot, requestedAt: Int) -> Bool {
        guard requestedAt == revision, openTarget == nil, !model.isEdited, undoSnapshot == nil,
              !snapshot.text.isEmpty else { return false }
        let built = SegmentCorrectionModel(snapshot: snapshot, lexicon: lexicon)
        guard !built.segments.isEmpty else { return false }
        model = built
        revision += 1
        openTarget = nil
        return true
    }

    /// Spec 056 Behavior 6: the one validity check `apply`, `candidates` and `page` share — the
    /// target is the open picker's (same opening), and nothing changed since it opened.
    private func isCurrent(_ target: InlineCorrectionTarget) -> Bool {
        target == openTarget && target.revision == revision && model.segments.indices.contains(target.segmentIndex)
            && model.segments[target.segmentIndex].text == target.segmentText
    }
}
