import Foundation

/// The keyboard as `DraftFocusGate` sees it.
@MainActor
public protocol DraftFocusOwner: AnyObject {
    /// Nil while the host has no field to write to.
    var hostDocument: UUID? { get }
    var hostField: HostFieldSnapshot { get }
    /// Spec 053 MF22: false while the keyboard is off screen or its link to the app is cut. Keys then wait, whatever the
    /// identifier says.
    var mayReachHost: Bool { get }
    /// The host says now that the field is a password field. Always read from the host: its report can come late.
    var isFieldSecure: Bool { get }
    /// Also true while the field still shows a draft that was deleted to its last character and could not be written.
    var isDraftOpen: Bool { get }
    /// What the field may show now: the draft, and the one before the last pick.
    var shownDrafts: [String] { get }
    /// A tap that began under another number is ignored: its candidate belongs to an older draft.
    var railEpoch: Int { get set }
    /// The draft belongs to another field: forget it. Nothing is written.
    func dropDraft()
    /// Spec 065 Behavior 10: the field became a password field. Forget the draft and everything kept for it, so that no
    /// work on its way can bring it back. This must not call the host to write, not even an empty text.
    func fieldBecameSecure()
    func fieldBecameOrdinary()
    /// The draft's field is known again: show the draft there, and ask for the answer it still lacks.
    /// `rewrite`: it was last written while no field was known, so the field may not show it: write it once more.
    func resumeDraft(rewrite: Bool)
}

public extension DraftFocusOwner {
    var mayReachHost: Bool { true }
}

/// Spec 080 Behavior 13, 14: the field of a letter or of `⌫`, read once when the finger goes down on it. Moving, lifting, another key that
/// takes the letter first, and a wait for the field all use this one.
public struct KeyTouchOrigin: Equatable, Sendable {
    /// Nil: the host told no identifier.
    public let document: UUID?
    /// `DraftFocusGate.changes`: odd in a password field.
    fileprivate let changes: Int
    /// The host has identifiers and told none: the finger went down on the way to the next field.
    public let isOnTheWay: Bool
    /// The touch recording that ran in this field then (Spec 055 Behavior 15). Nil: the letter is never recorded.
    public var recording: String?
    /// A letter that went straight into this field when the finger came down may be moving the focus on, as in a code field:
    /// then this letter may go into the next ordinary field.
    public var mayMoveOn = false

    /// The finger went down in a password field: nothing about its key may be counted (Spec 053 MF20).
    public var isOfPasswordField: Bool { changes % 2 == 1 }

    /// Both fingers went down in this one, known field.
    public func isSameField(as other: KeyTouchOrigin) -> Bool {
        document != nil && document == other.document && changes == other.changes
    }
}

/// Spec 065: decides when the draft, a key, a tap or a late result may be written. All of it is here, so that one
/// test can run it through any order of events (DF7).
///
/// Every event starts with `enter()`. The questions below ask it too, before they look at identifiers or at the draft.
///
/// - `settled`: the host has an identifier, or never had one.
/// - `moving`: the host had an identifier and has none now, or the keyboard may not write. Keys wait, nothing is written.
/// - `overdue`: the wait ended and there is still no identifier. Only keys of the draft are written; it is not sent.
@MainActor
public final class DraftFocusGate {
    public enum DraftDrop: Equatable, Sendable { case focusMismatch, focusTimeout, documentChanged }

    /// Diagnostic observer. Called on existing discard paths and receives no draft or field data.
    public var onDraftDrop: ((DraftDrop) -> Void)?
    /// Diagnostic observer: this many keys that waited go nowhere. Only the keys whose own fingers may be counted (`mayCount`).
    public var onWaitingKeysDrop: ((Int) -> Void)?
    /// Diagnostic observer (Spec 053 MF22): the keyboard may not write now, and the first key is about to wait. The host has just
    /// told about the field for that key; afterwards the field counts as one that is not known.
    public var onHeldBack: (() -> Void)?
    /// Measured in the simulator: at most 111 ms, once 1.6 s under heavy load.
    public static let limit: TimeInterval = 0.3

    /// A key that waits, with both fingers it may belong to: `finger` and `countedFinger` of the moment it was put aside.
    private typealias WaitingKey = (finger: KeyTouchOrigin?, counted: KeyTouchOrigin?, act: @MainActor () -> Void)
    private final class Move {
        var keys: [WaitingKey] = []
        /// Spec 053 MF22: the time runs only while the keyboard may write.
        var isTimed = false
    }
    private enum State { case settled, moving(Move), overdue }

    private weak var owner: (any DraftFocusOwner)?
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let now: () -> TimeInterval
    /// Spec 065 Behavior 13: a host may change its text with an empty field for a moment, in the simulator at most 227 ms.
    public static let quiet: TimeInterval = 0.3
    /// The last sight of text in the field of the draft, or the last report of the host.
    private var lastChange = -TimeInterval.infinity
    private var state = State.settled
    private var field: HostDraftField?
    /// The finger whose key is handled now.
    private var finger: KeyTouchOrigin?
    /// The finger of a key that goes in wherever the focus is when it lifts, as the spacebar does. Only `mayCount` looks at it.
    private var countedFinger: KeyTouchOrigin?
    private var hostChangedSinceWrite = false
    private var hostHasIdentifiers = false
    /// Last document-identifier presence observed by normal flow (read by diagnostics and `willWrite` with zero host calls).
    private var lastObservedHasDocument = false
    /// Something was written while the host had no identifier: perhaps no field got it.
    private var wroteToNoField = false
    /// Our writes and the host's reports since the last send or deletion.
    private var moments = mostLate + 1
    /// A host shows our writes after a moment. Until it had more than this many it may still show the text from before:
    /// enough for one that is 3 writes behind (DF7).
    private static let mostLate = 4
    private var mayBeLate: Bool { moments <= Self.mostLate }
    /// The field is a password field, as the last `enter` found it.
    public private(set) var isSecure = false
    /// How often the field changed between ordinary and password field.
    private var changes = 0
    /// How often a password field was left.
    private var timesLeft: Int { changes / 2 }
    /// The last identifier of the password field: keys pressed there belong there and nowhere else.
    private var secureDocument: UUID?

    public init(owner: any DraftFocusOwner, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void) {
        self.owner = owner
        self.now = now
        self.after = after
    }

    /// Keys were put aside until the field is known; they go in later, in order.
    public var hasWaitingKeys: Bool { if case let .moving(move) = state { !move.keys.isEmpty } else { false } }

    /// A key that waited goes in now. The user pressed it before: it does not tell which keyboard is in use.
    public private(set) var isReplaying = false

    public var isMoving: Bool { if case .moving = state { true } else { false } }
    /// The field of the draft had an identifier and the host has none now: the focus may be anywhere.
    public var isFieldLost: Bool { field?.hasDocument == true && owner?.hostDocument == nil }
    /// Read-only in-memory focus check for diagnostics: NEVER calls `owner` or the host proxy.
    /// True only when not secure, settled (neither moving nor overdue), and the last host read observed an identifier.
    public var isFocusSettledForDiagnostics: Bool {
        guard !isSecure, lastObservedHasDocument else { return false }
        if case .settled = state { return true }
        return false
    }

    // MARK: - Password fields

    /// The first step of every event: is this an ordinary field now? The host is asked each time, with or without an
    /// identifier or a draft. The change to or from a password field is made here, once, and nowhere else.
    ///
    /// A password field without an identifier may be on its way out: that the host calls it ordinary counts when the
    /// identifier is back or the wait for it is over. `closing`: it does not count at all.
    @discardableResult
    public func enter(closing: Bool = false) -> Bool { enter(closing: closing, document: owner?.hostDocument) }

    /// `document`: read here only in a password field, unless the caller has read it already.
    @discardableResult
    private func enter(closing: Bool = false, document: @autoclosure () -> UUID?) -> Bool {
        guard let owner else { return false }
        let now = owner.isFieldSecure || (isSecure && (closing || isAway(document())))
        guard now != isSecure else { return !now }
        isSecure = now
        changes += 1
        (field, secureDocument) = (nil, nil)
        if now {
            // Keys that wait were pressed on the way here: they belong to this field (Behavior 8) and go in as they are.
            owner.railEpoch += 1
            owner.fieldBecameSecure()
        } else {
            // Keys of a password field go into no other field.
            forgetKeys()
            owner.fieldBecameOrdinary()
        }
        return !isSecure
    }

    /// What `HostOutlet` asks before each step of a draft.
    public func ordinaryField() -> Int? { enter() ? changes : nil }

    /// The host had an identifier and has none now, and the wait for it is not over.
    private func isAway(_ now: @autoclosure () -> UUID?) -> Bool {
        if case .overdue = state { return false }
        guard hostHasIdentifiers else { return false }
        lastObservedHasDocument = now() != nil
        return !lastObservedHasDocument
    }

    private func forgetKeys() { if case let .moving(move) = state { move.keys = [] } }

    /// Spec 053 MF22: one look at the field for an event that writes nothing: its kind, and whether it has an identifier.
    public func look() {
        let now = owner?.hostDocument
        enter(document: now)
        lastObservedHasDocument = now != nil
    }

    // MARK: - The field of the draft

    /// Runs before everything that may write. Without a draft it takes the field for the next one. In another field, or
    /// in one that became a password field, the draft is dropped here, before anything is written. A key typed there
    /// after that is no part of a draft: it goes in as it is.
    @discardableResult
    public func match() -> HostDraftField.Match {
        guard let owner else { return .unknown }
        let before = changes
        enter()
        if isMoving { endMoveIfKnown(owner.hostDocument) }
        let host = owner.hostField
        lastObservedHasDocument = (host.document != nil)
        // Any sight of an identifier ends the last wait: the next move has a wait of its own.
        var wasOverdue = false
        if let document = host.document {
            hostHasIdentifiers = true
            if isSecure { secureDocument = document }
            if case .overdue = state { (state, wasOverdue) = (.settled, true) }
        }
        if owner.isDraftOpen, let known = field,
           known.match(host, drafts: owner.shownDrafts, mayBeLate: mayBeLate) == .moved {
            owner.railEpoch += 1
            if let observe = onDraftDrop {
                let documentChanged = known.document.map { old in
                    host.document.map { $0 != old } ?? false
                } ?? false
                observe(documentChanged ? .documentChanged : .focusMismatch)
            }
            owner.dropDraft()
            field = known  // the dropped draft cleared it; `take` compares the two fields
            take(host)
            return .moved
        }
        guard owner.isDraftOpen, var known = field else {
            take(host)
            return changes == before ? .unknown : .moved
        }
        let isItsField = known.document != nil && known.document == host.document
        known.observe(host, mayBeLate: mayBeLate)
        field = known
        if known.showsText(host) { lastChange = now() }
        if wasOverdue {
            let rewrite = isItsField && wroteToNoField && HostDraftField.shows(owner.shownDrafts, host) != true
            wroteToNoField = false
            during(nil) { owner.resumeDraft(rewrite: rewrite) }  // the draft is not the key of the finger
        }
        return known.match(host, drafts: owner.shownDrafts, mayBeLate: mayBeLate)
    }

    private func take(_ host: HostFieldSnapshot) {
        // Another field shows its own text at once.
        if let old = field?.document, let new = host.document, old != new { moments = Self.mostLate + 1 }
        field = HostDraftField(host)
    }

    /// The app took the text out of the field of the draft, for good or for a moment.
    public var isEmptied: Bool { owner.map { field?.isEmptied($0.hostField) == true } ?? false }

    /// Spec 065 Behavior 13: the user presses a key or taps, and the app has emptied the field of the draft: the draft ends
    /// first. Nothing else ends it for that reason, and not while the identifier is gone. After `enter`.
    /// Spec 053 MF22: nor off screen or behind a cut link, where the host may tell an empty field for one that is not.
    public func userActs() {
        guard case .settled = state, let owner, owner.mayReachHost, owner.isDraftOpen, now() - lastChange >= Self.quiet, isEmptied else { return }
        owner.railEpoch += 1
        onDraftDrop?(.focusMismatch)
        owner.dropDraft()
    }

    // MARK: - What the host does

    /// The host reported that the caret or the selection moved.
    public func selectionChanged() { lastChange = now() }

    /// The host reported a change.
    public func hostReported() {
        lastChange = now()
        guard let owner else { return }
        enter()
        field?.reported()
        let document = owner.hostDocument
        lastObservedHasDocument = document != nil
        if document != nil { moments += 1 }
        if !endMoveIfKnown(document), document == nil, owner.isDraftOpen || isSecure { waitIfAway(document) }
    }

    /// The identifier is gone, whether the host has reported it or not. A host that never had one is never slower.
    /// Spec 053 MF22: or the keyboard may not write now. `now`: one answer of the host, used for the whole key; the next
    /// answer can be another one.
    private func waitIfAway(_ now: UUID?) {
        let mayReach = owner?.mayReachHost != false
        switch state {
        case .moving: return
        case .overdue where mayReach: return
        case .settled where mayReach && !hostHasIdentifiers: return
        default: break
        }
        lastObservedHasDocument = now != nil
        guard now == nil || !mayReach else { return }
        if !mayReach { onHeldBack?() }
        let move = Move()
        state = .moving(move)
        startTime(move)
    }

    private func startTime(_ move: Move) {
        guard !move.isTimed, owner?.mayReachHost != false else { return }
        move.isTimed = true
        after(Self.limit) { [weak self] in self?.timeIsUp(move) }
    }

    /// Spec 053 MF22: the keyboard may not write now, but it sees a field: the keys that wait belong to that one and to no
    /// other (`takes`), as the key of a finger that went down there.
    private func bind(_ move: Move, to now: UUID?) {
        guard let now else { return }
        for i in move.keys.indices where move.keys[i].finger?.document == nil {
            move.keys[i].finger = KeyTouchOrigin(document: now, changes: changes, isOnTheWay: false, recording: move.keys[i].finger?.recording)
        }
    }

    /// The change was not an echo of our own write.
    public func hostChanged() { hostChangedSinceWrite = true }

    private func timeIsUp(_ move: Move) {
        guard case let .moving(current) = state, current === move else { return }
        enter()
        guard !endMoveIfKnown(owner?.hostDocument) else { return }
        // Spec 053 MF22: the keys wait on, and the time starts again when the keyboard may write.
        guard owner?.mayReachHost != false else { return move.isTimed = false }
        state = .overdue
        // Nobody typed: nothing is written before the field is known.
        if move.keys.isEmpty { enter() } else { replay(move) }
    }

    /// The field is known again and may be written: the draft is dropped or goes on, then the keys follow in order.
    /// False: no wait ended here.
    @discardableResult
    private func endMoveIfKnown(_ now: UUID?) -> Bool {
        guard case let .moving(move) = state, let owner else { return false }
        lastObservedHasDocument = now != nil
        guard owner.mayReachHost else {
            bind(move, to: now)
            return false
        }
        guard now != nil || !hostHasIdentifiers else {
            startTime(move)
            return false
        }
        state = .settled
        replay(move)
        return true
    }

    /// Spec 053 MF22: the keyboard is on screen again. What waited goes in now, or has the whole time from now on: a time that
    /// began before belongs to the old `Move`.
    public func cameOnScreen() {
        enter()
        guard !endMoveIfKnown(owner?.hostDocument), case let .moving(old) = state else { return }
        let move = Move()
        move.keys = old.keys
        state = .moving(move)
        startTime(move)
    }

    private func replay(_ move: Move) {
        let before = timesLeft
        var keys = move.keys
        move.keys = []  // the timer still holds `move`
        if isSecure, let own = secureDocument, let now = owner?.hostDocument, own != now { keys = [] }
        if match() != .moved, let owner, owner.isDraftOpen { during(nil) { owner.resumeDraft(rewrite: false) } }
        guard !keys.isEmpty else { return }
        // The draft is another one after these keys: a tap on an older candidate is void.
        owner?.railEpoch += 1
        // Before each key: still the field they go into? That field may become a password field meanwhile.
        let document = isSecure ? secureDocument : owner?.hostDocument
        for (index, key) in keys.enumerated() {
            enter()
            let now = owner?.hostDocument
            guard timesLeft == before, document == nil || now == nil || now == document else {
                if timesLeft == before { tellDrop(of: keys[index...]) }
                return
            }
            // Of a known field: only there. While no field is known, only into the draft of that field.
            if let finger = key.finger, finger.document != nil, !takes(finger, now: now) {
                tellDrop(of: keys[index ... index])
                continue
            }
            isReplaying = true
            defer { isReplaying = false }
            during(key.finger) { counting(key.counted) { key.act() } }
        }
    }

    /// Spec 053 MF20: each key is asked about its own fingers. The finger that is handled now is not the one of these keys.
    private func tellDrop(of keys: ArraySlice<WaitingKey>) {
        let count = keys.filter { mayCount(all: [$0.finger, $0.counted]) }.count
        guard count > 0 else { return }
        during(nil) { counting(nil) { onWaitingKeysDrop?(count) } }
    }

    // MARK: - What the user does

    /// Where a finger that goes down now is. After `enter`, and after `match` when the field may be new.
    public func touchOrigin() -> KeyTouchOrigin {
        let document = owner?.hostDocument
        return KeyTouchOrigin(document: document, changes: changes, isOnTheWay: hostHasIdentifiers && document == nil)
    }

    /// Runs `body` for a key of the finger that went down at `origin` (nil: any other key). Every question below and every
    /// write inside belongs to that finger, also when the key waits and goes in later.
    public func during(_ origin: KeyTouchOrigin?, _ body: () -> Void) {
        let outer = finger
        finger = origin
        defer { finger = outer }
        body()
    }

    /// This is surely another field than the one of `origin`, or it became or stopped being a password field meanwhile.
    /// A key pressed on the way belongs to the next field, whatever that is, but not past a password field. After `enter`.
    public func hasLeft(_ origin: KeyTouchOrigin) -> Bool { hasLeft(origin, now: owner?.hostDocument) }

    /// `now`: one answer of the host, used for the whole decision.
    private func hasLeft(_ origin: KeyTouchOrigin, now: UUID?) -> Bool {
        guard origin.changes == changes || (origin.isOnTheWay && origin.changes / 2 == timesLeft) else { return true }
        guard let pressed = origin.document, let now else { return false }
        return pressed != now
    }

    /// Runs `body` for a key of the finger that went down at `origin`, only for `mayCount`: where the key goes does not depend on it.
    public func counting(_ origin: KeyTouchOrigin?, _ body: () -> Void) {
        let outer = countedFinger
        countedFinger = origin
        defer { countedFinger = outer }
        body()
    }

    /// Spec 053 MF20: whether something may be counted now, about the finger that went down at `origin` or (nil) about no other one
    /// than the key that is handled. Not in a password field, and not once one came after any of these fingers went down: what
    /// happens may belong to it. Memory only: the host is not asked.
    public func mayCount(_ origin: KeyTouchOrigin?) -> Bool { mayCount(all: [origin, finger, countedFinger]) }

    private func mayCount(all fingers: [KeyTouchOrigin?]) -> Bool {
        !isSecure && fingers.allSatisfy { ($0?.changes ?? changes) == changes }
    }

    /// Before the key of a finger goes in, after `waits` and `match`: not in another field. While no field is known it may
    /// only join the draft of its own field. Always true for any other key.
    public func takesKey() -> Bool {
        guard let finger else { return true }
        let now = owner?.hostDocument
        enter()
        return takes(finger, now: now)
    }

    private func takes(_ origin: KeyTouchOrigin, now: UUID?) -> Bool {
        guard !hasLeft(origin, now: now) || (origin.mayMoveOn && origin.changes == changes) else { return false }
        guard let pressed = origin.document, now == nil else { return true }
        return owner?.isDraftOpen == true && field?.document == pressed
    }

    /// The same for `HostOutlet`, with the identifier it read for this write; it asked `ordinaryField` after that. The host is
    /// not asked again. An identifier that went away just now is no field to write to: the draft shows its key later.
    public func mayWriteKey(into now: UUID?) -> Bool {
        guard let finger else { return true }
        if finger.document != nil, now == nil {
            guard case .overdue = state else { return false }
        }
        return takes(finger, now: now)
    }

    /// True when `key` was put aside until the field is known.
    public func waits(_ key: @escaping @MainActor () -> Void) -> Bool {
        let now = owner?.hostDocument  // read once: a second answer can be another one
        enter(document: now)
        userActs()
        waitIfAway(now)
        guard case let .moving(move) = state else {
            // The wait is over and the old draft was deleted to its last character: this key begins another draft, in
            // the field the host shows now. Counted for the old field, it would wait for that identifier for ever.
            // The key of a finger whose field is known begins no draft elsewhere.
            if case .overdue = state, finger?.document == nil, let owner, now == nil, owner.isDraftOpen, owner.shownDrafts.allSatisfy(\.isEmpty) {
                take(owner.hostField)
            }
            return false
        }
        if endMoveIfKnown(now) { return false }
        move.keys.append((finger, countedFinger, key))
        bind(move, to: now)  // nil while the keyboard may write
        return true
    }

    /// Before an edit or a commit is written: not into another field or a password field, and not while the focus moves.
    public func mayWriteNow() -> Bool {
        guard enter() else { return false }
        let now = owner?.hostDocument
        waitIfAway(now)
        return mayWrite(now)
    }

    private func mayWrite(_ now: UUID?) -> Bool {
        if isMoving, !endMoveIfKnown(now) { return false }
        return match() != .moved
    }

    /// Before a tap on something the keyboard showed. The check may find another field, or let keys go that waited:
    /// then what was tapped belongs to an older draft.
    public func mayTap() -> Bool {
        let epoch = owner?.railEpoch
        enter()
        userActs()
        return mayWriteNow() && owner?.railEpoch == epoch
    }

    /// The host had an identifier and has none now, also after the wait: a write may reach no field, and nothing tells.
    private var hasNoField: Bool {
        lastObservedHasDocument = owner?.hostDocument != nil
        return !knowsField
    }

    /// Behavior 11, the one question before a draft leaves the keyboard, wherever that happens. It uses the last answer of
    /// the host, which every event asks for first: the host is not asked again between a check and its write.
    public var knowsField: Bool { !hostHasIdentifiers || lastObservedHasDocument }

    /// Before a voice result is written: it goes in as a whole or waits for the next tap.
    public func mayInsertResult() -> Bool { enter() && !hasNoField && owner?.mayReachHost != false }

    /// Spec 065 Behavior 11: before a key that would send the draft where no field is known. The draft stays, and the key
    /// does nothing.
    public func keepsDraftFromSending() -> Bool {
        guard enter(), let owner, owner.isDraftOpen else { return false }
        // A draft deleted to its last character has nothing to send.
        return hasNoField && owner.shownDrafts.contains { !$0.isEmpty }
    }

    /// Before the draft is sent: as `mayWriteNow`, and only into a known field.
    public func maySendNow() -> Bool { mayWriteNow() && !hasNoField }

    /// Before a tap that sends the draft: as `mayTap`, and only into a known field.
    public func mayTapToSend() -> Bool { mayTap() && !hasNoField }

    /// Before a tap changes the draft itself: afterwards a draft that became empty no longer tells its field. While the
    /// host has no identifier the keyboard may change its own draft; nothing is written then.
    public func mayEdit() -> Bool {
        guard enter() else { return false }
        if isMoving {
            let hasDoc = owner?.hostDocument != nil
            lastObservedHasDocument = hasDoc
            if !hasDoc { return true }
        }
        let epoch = owner?.railEpoch
        userActs()
        return match() != .moved && owner?.railEpoch == epoch
    }

    /// A result nobody is waiting for with a finger. When the host tells too little: not after a change that was
    /// not ours, unless the draft is seen there.
    public func mayWriteLate() -> Bool {
        guard enter(), !isMoving, !isFieldLost, let owner, owner.mayReachHost else { return false }
        return switch match() {
        case .same: true
        case .moved: false
        case .unknown: !hostChangedSinceWrite || HostDraftField.shows(owner.shownDrafts, owner.hostField) == true
        }
    }

    /// Spec 068 NR14, Spec 062 LK7: a late result that changes the draft by itself, long after the tap. Only with proof:
    /// the host told the identifier `start` before the first key of the draft, and tells the same one now. That is looked
    /// at before `match`, which can take an identifier that came later for the one of the draft, and again after it.
    public func mayWriteLate(startedIn start: UUID?) -> Bool {
        func isStart() -> Bool { start != nil && owner?.hostDocument == start }
        return enter() && isStart() && !isMoving && !isFieldLost && !isEmptied && match() == .same && isStart()
    }

    /// The keyboard closes: nobody asked for this write.
    public func mayWriteOnClose() -> Bool {
        guard enter(closing: true) else {
            forgetKeys()
            return false
        }
        if case .overdue = state, isFieldLost {
            // The caller releases the draft on close. Expiry by itself does not discard it.
            if let observe = onDraftDrop, owner?.isDraftOpen == true { observe(.focusTimeout) }
            return false
        }
        // Without a report this is the last chance to keep the draft: it is written, as before.
        return mayWrite(owner?.hostDocument)
    }

    /// Behavior 14: the field of the open draft as it looks without the draft, or nil when that is not sure. Before the last
    /// write: the proxy tells that write back even when it reached no field. It writes nothing and drops nothing.
    /// `host`: the one look at the field that the last write uses too. Nil: iOS freed the controller first, so nobody can be
    /// asked, and the last answer counts.
    public func placeToKeep(_ host: HostFieldSnapshot?) -> HostFieldSnapshot? {
        guard enter(closing: true), !isMoving, let owner, owner.isDraftOpen else { return nil }
        return field?.around(host, drafts: owner.shownDrafts)
    }

    /// Behavior 14: `host`, the last look before the keyboard closes, is another field than the one of the open draft. An
    /// identifier that was there a moment ago and is gone counts too; after the wait for it (`overdue`) the draft is written, as before.
    public func isElsewhere(_ host: HostFieldSnapshot) -> Bool {
        guard let owner, owner.isDraftOpen, let field else { return false }
        if field.hasDocument, host.document == nil {
            guard case .overdue = state else { return true }
        }
        return field.match(host, drafts: owner.shownDrafts, mayBeLate: mayBeLate) == .moved
    }

    /// Behavior 14: the kept draft goes back into `host`, the field it was just compared with. The host is not asked again: a
    /// second answer could be about another field.
    public func putBack(into host: HostFieldSnapshot) {
        hostHasIdentifiers = true
        lastObservedHasDocument = true
        field = HostDraftField(host)
    }

    /// The keyboard is closed: the keys that waited have no field any more.
    public func closed() {
        forgetKeys()
        if isMoving { state = .settled }
    }

    // MARK: - What the keyboard writes

    public func willWrite() {
        hostChangedSinceWrite = false
        // The host is not asked again: the field was checked just before, and the write belongs to that answer.
        wroteToNoField = !knowsField
        moments += 1
    }
    /// The draft goes into the field as marked text.
    public func marksDraft() { field?.marked() }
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
