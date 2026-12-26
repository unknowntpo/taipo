import Foundation

/// Spec 065 Behavior 10: the only way from the keyboard to the host's text field. It tells two things apart:
///
/// - What the keyboard holds (a draft, a voice result, a deletion worked out from the text of the field) goes through
///   `writeDraft`. Before every step the field is asked again; in a password field, or in another field than the one of
///   the first step, nothing more of it is written. A tap that sends the whole draft goes through `sendDraft`, which
///   knows the field from the tap on.
/// - The key the user just pressed goes through `insert`, `deleteBackward` and `moveCursor`, in any field; the key of a
///   finger only in the field where it went down (`mayTakeKey`, Spec 080).
public final class HostOutlet: TextTarget {
    /// `documentUnknown`: the field or the one of the tap has no identifier, so nothing tells whether they are the same.
    public enum Refusal: Equatable, Sendable { case notOrdinary, epochChanged, documentMismatch, documentUnknown }

    /// Diagnostic observer. Receives only a reason, never the rejected write or field.
    public var onRefusal: ((Refusal) -> Void)?
    private let host: TextTarget
    /// Nil: the field takes no draft now. Otherwise the number of the field's kind, which grows with every change.
    private let ordinaryField: () -> Int?
    /// The identifier of the field. Nil proves nothing.
    private let document: () -> UUID?
    /// Spec 080 Behavior 13, 14: whether the key that is handled now may go into the field with this identifier.
    private let mayTakeKey: (UUID?) -> Bool
    /// Set by `only(into:)`: the last look at the field before a draft goes in.
    private var isItsField: ((UUID?) -> Bool)?
    /// Set with it: the last question of all.
    private var isReady: () -> Bool = { true }
    /// Keys that went to the host as they are.
    public private(set) var keysWritten = 0
    private var draftStepsWritten = 0
    /// Draft writes of which not even the first step was taken.
    private var refusals = 0

    public init(host: TextTarget, ordinaryField: @escaping () -> Int?, document: @escaping () -> UUID? = { nil },
                mayTakeKey: @escaping (UUID?) -> Bool = { _ in true }) {
        self.host = host
        self.ordinaryField = ordinaryField
        self.document = document
        self.mayTakeKey = mayTakeKey
    }

    @discardableResult
    public func writeDraft(_ steps: [DraftWrite]) -> Bool {
        var field: Int?, first: UUID?
        for (index, step) in steps.enumerated() {
            // Asked after the possibly re-entrant `document()` query: this answer is the last one before the write.
            let current = document()
            let ordinary = ordinaryField()
            guard let now = ordinary, field == nil || field == now else {
                if index == 0 { refusals += 1 }
                onRefusal?(ordinary == nil ? .notOrdinary : .epochChanged)
                return false
            }
            guard mayTakeKey(current) else {
                if index == 0 { refusals += 1 }
                onRefusal?(current == nil ? .documentUnknown : .documentMismatch)
                return false
            }
            // Looked at last, and only before the first step: the step itself changes the text of the field.
            if let isItsField {
                guard isItsField(current), ordinaryField() == now, isReady() else {
                    if index == 0 { refusals += 1 }
                    onRefusal?(current == nil ? .documentUnknown : .documentMismatch)
                    return false
                }
                self.isItsField = { $0 == current }
            }
            field = now
            if let current {
                if let first, first != current {
                    onRefusal?(.documentMismatch)
                    return false
                }
                first = current
            }
            draftStepsWritten += 1
            host.write(step)
        }
        return true
    }

    /// Behavior 14: the draft writes in `writes` belong to one field, looked at before. `isIt` gets the identifier read for the
    /// write, and looks at the whole field once more. `isReady` is asked after it, last before each write: `ordinaryField` lets
    /// a field pass whose kind the host does not tell. True: the host was called to write, and nothing was refused; it does not
    /// tell whether the text reached the field.
    public func only(into isIt: @escaping (UUID?) -> Bool, isReady: @escaping () -> Bool = { true }, _ writes: () -> Void) -> Bool {
        let outer = (isItsField, self.isReady), before = (steps: draftStepsWritten, refusals: refusals)
        (isItsField, self.isReady) = (isIt, isReady)
        defer { (isItsField, self.isReady) = outer }
        writes()
        return draftStepsWritten > before.steps && refusals == before.refusals
    }

    /// Behavior 12: `take` ends the draft and gives its text. It runs only after the field was found to be `start`, so a
    /// refusal leaves the draft as it is. A host that never tells an identifier has nil both times.
    @discardableResult
    public func sendDraft(from start: UUID?, _ take: () -> String?) -> Bool {
        let current = document()
        let isOrdinary = ordinaryField() != nil
        guard isOrdinary, current == start else {
            refusals += 1
            onRefusal?(!isOrdinary ? .notOrdinary : current == nil || start == nil ? .documentUnknown : .documentMismatch)
            return false
        }
        guard let text = take() else { return false }
        draftStepsWritten += 1
        host.write(.insert(text))
        return true
    }

    /// Runs `handle` for a key that goes into the draft. True: the field became a password field meanwhile and the key
    /// is gone with the draft. The caller writes it as it is, so every key goes in once.
    public func losesKey(_ handle: () -> Void) -> Bool {
        let before = (keys: keysWritten, refusals: refusals, steps: draftStepsWritten)
        handle()
        guard keysWritten == before.keys else { return false }
        return refusals != before.refusals || (draftStepsWritten == before.steps && ordinaryField() == nil)
    }

    public func setMarked(_ string: String) { writeDraft([.marked(string)]) }
    public func unmark() { writeDraft([.unmark]) }

    public func insert(_ string: String) { writeKey { host.insert(string) } }
    public func deleteBackward() { writeKey { host.deleteBackward() } }
    public func moveCursor(by offset: Int) { writeKey { host.moveCursor(by: offset) } }

    /// The key of a finger goes only into its field, asked for right before the write as for a draft.
    private func writeKey(_ write: () -> Void) {
        let current = document()
        _ = ordinaryField()
        guard mayTakeKey(current) else {
            refusals += 1
            onRefusal?(current == nil ? .documentUnknown : .documentMismatch)
            return
        }
        keysWritten += 1
        write()
    }
}
