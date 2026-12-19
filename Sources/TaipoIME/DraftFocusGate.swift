import Foundation

/// The keyboard as `DraftFocusGate` sees it.
@MainActor
public protocol DraftFocusOwner: AnyObject {
    /// Nil while the host has no field to write to.
    var hostDocument: UUID? { get }
    var hostField: HostFieldSnapshot { get }
    var isDraftOpen: Bool { get }
    /// What the field may show now: the draft, and the one before the last pick.
    var shownDrafts: [String] { get }
    /// A tap that began under another number is ignored: its candidate belongs to an older draft.
    var railEpoch: Int { get set }
    /// The draft belongs to another field: forget it. Nothing is written.
    func dropDraft()
    /// The draft's field is known again: show the draft there, and ask for the answer it still lacks.
    func resumeDraft()
}

/// Spec 065: decides when the draft, a key, a tap or a late result may be written. All of it is here, so that one
/// test can run it through any order of events (DF7).
///
/// - `settled`: the host has an identifier, or never had one.
/// - `moving`: the host had an identifier and has none now. Keys wait, nothing is written.
/// - `overdue`: the wait ended and there is still no identifier. Only keys and taps are written.
@MainActor
public final class DraftFocusGate {
    /// Measured in the simulator: at most 111 ms, once 1.6 s under heavy load.
    public static let limit: TimeInterval = 0.3

    private final class Move { var keys: [@MainActor () -> Void] = [] }
    private enum State { case settled, moving(Move), overdue }

    private weak var owner: (any DraftFocusOwner)?
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var state = State.settled
    private var field: HostDraftField?
    private var hostChangedSinceWrite = false
    private var hostHasIdentifiers = false
    /// Our writes and the host's reports since the last send or deletion.
    private var moments = mostLate + 1
    /// A host shows our writes after a moment. Until it had more than this many it may still show the text from before:
    /// enough for one that is 3 writes behind (DF7).
    private static let mostLate = 4
    private var mayBeLate: Bool { moments <= Self.mostLate }

    public init(owner: any DraftFocusOwner, after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void) {
        self.owner = owner
        self.after = after
    }

    public var isMoving: Bool { if case .moving = state { true } else { false } }
    /// The field of the draft had an identifier and the host has none now: the focus may be anywhere.
    public var isFieldLost: Bool { field?.hasDocument == true && owner?.hostDocument == nil }

    /// Runs before everything that may write. Without a draft it takes the field for the next one. In another field
    /// the draft is dropped here, before anything is written.
    @discardableResult
    public func match() -> HostDraftField.Match {
        guard let owner else { return .unknown }
        if isMoving, owner.hostDocument != nil { endMove() }
        let host = owner.hostField
        // Any sight of an identifier ends the last wait: the next move has a wait of its own.
        var wasOverdue = false
        if let document = host.document {
            hostHasIdentifiers = true
            if case .overdue = state { (state, wasOverdue) = (.settled, true) }
        }
        guard owner.isDraftOpen, var known = field else {
            take(host)
            return .unknown
        }
        guard known.match(host, drafts: owner.shownDrafts, mayBeLate: mayBeLate) != .moved else {
            owner.railEpoch += 1
            owner.dropDraft()
            field = known  // the dropped draft cleared it; `take` compares the two fields
            take(host)
            return .moved
        }
        known.observe(host, mayBeLate: mayBeLate)
        field = known
        if wasOverdue { owner.resumeDraft() }
        return known.match(host, drafts: owner.shownDrafts, mayBeLate: mayBeLate)
    }

    private func take(_ host: HostFieldSnapshot) {
        // Another field shows its own text at once.
        if let old = field?.document, let new = host.document, old != new { moments = Self.mostLate + 1 }
        field = HostDraftField(host)
    }

    // MARK: - What the host does

    /// The host reported a change.
    public func hostReported() {
        guard let owner else { return }
        field?.newMoment()
        if owner.hostDocument != nil { moments += 1 }
        if owner.hostDocument != nil {
            endMove()
        } else if owner.isDraftOpen {
            waitIfAway()
        }
    }

    /// The identifier is gone, whether the host has reported it or not. A host that never had one is never slower.
    private func waitIfAway() {
        guard case .settled = state, hostHasIdentifiers, owner?.hostDocument == nil else { return }
        let move = Move()
        state = .moving(move)
        after(Self.limit) { [weak self] in self?.timeIsUp(move) }
    }

    /// The change was not an echo of our own write.
    public func hostChanged() { hostChangedSinceWrite = true }

    private func timeIsUp(_ move: Move) {
        guard case let .moving(current) = state, current === move else { return }
        guard owner?.hostDocument == nil else { return endMove() }
        state = .overdue
        // Nobody typed: nothing is written before the field is known.
        if !move.keys.isEmpty { replay(move) }
    }

    /// The field is known again: the draft is dropped or goes on, then the keys follow in order.
    private func endMove() {
        guard case let .moving(move) = state else { return }
        state = .settled
        replay(move)
    }

    private func replay(_ move: Move) {
        if match() != .moved, let owner, owner.isDraftOpen { owner.resumeDraft() }
        // The draft is another one after these keys: a tap on an older candidate is void.
        if !move.keys.isEmpty { owner?.railEpoch += 1 }
        move.keys.forEach { $0() }
    }

    // MARK: - What the user does

    /// True when `key` was put aside until the field is known.
    public func waits(_ key: @escaping @MainActor () -> Void) -> Bool {
        waitIfAway()
        guard case let .moving(move) = state else { return false }
        if owner?.hostDocument != nil {
            endMove()
            return false
        }
        move.keys.append(key)
        return true
    }

    /// Before an edit or a commit is written: not into another field, and not while the focus moves.
    public func mayWriteNow() -> Bool {
        waitIfAway()
        return mayWrite()
    }

    private func mayWrite() -> Bool {
        if isMoving {
            guard owner?.hostDocument != nil else { return false }
            endMove()
        }
        return match() != .moved
    }

    /// Before a tap on something the keyboard showed. The check may find another field, or let keys go that waited:
    /// then what was tapped belongs to an older draft.
    public func mayTap() -> Bool {
        let epoch = owner?.railEpoch
        return mayWriteNow() && owner?.railEpoch == epoch
    }

    /// A result nobody is waiting for with a finger. When the host tells too little: not after a change that was
    /// not ours, unless the draft is seen there.
    public func mayWriteLate() -> Bool {
        guard !isMoving, !isFieldLost, let owner else { return false }
        return switch match() {
        case .same: true
        case .moved: false
        case .unknown: !hostChangedSinceWrite || HostDraftField.shows(owner.shownDrafts, owner.hostField) == true
        }
    }

    /// The keyboard closes: nobody asked for this write.
    public func mayWriteOnClose() -> Bool {
        if case .overdue = state, isFieldLost { return false }
        // Without a report this is the last chance to keep the draft: it is written, as before.
        return mayWrite()
    }

    /// The keyboard is closed: the keys that waited have no field any more.
    public func closed() { if isMoving { state = .settled } }

    // MARK: - What the keyboard writes

    public func willWrite() {
        hostChangedSinceWrite = false
        moments += 1
    }
    /// The draft, a part of it or a key of its own was sent, or a character before the caret was deleted.
    public func edited() {
        moments = 0
        field?.sent()
    }
    /// The draft as it is shown now; empty when there is none.
    public func wrote(_ draft: String) {
        guard let owner else { return }
        if owner.isDraftOpen { field?.wrote(draft); return }
        // A late host that counts marked text may still show the draft that was just deleted.
        if field != nil { moments = min(moments, 0) }
        field = nil
    }
}
