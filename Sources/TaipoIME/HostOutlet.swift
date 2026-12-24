import Foundation

/// Spec 065 Behavior 10: the only way from the keyboard to the host's text field. It tells two things apart:
///
/// - What the keyboard holds (a draft, a voice result, a deletion worked out from the text of the field) goes through
///   `writeDraft`. Before every step the field is asked again; in a password field, or in another field than the one of
///   the first step, nothing more of it is written.
/// - The key the user just pressed goes through `insert`, `deleteBackward` and `moveCursor`, in any field.
public final class HostOutlet: TextTarget {
    private let host: TextTarget
    /// Nil: the field takes no draft now. Otherwise the number of the field's kind, which grows with every change.
    private let ordinaryField: () -> Int?
    /// The identifier of the field. Nil proves nothing.
    private let document: () -> UUID?
    /// Keys that went to the host as they are.
    private var keysWritten = 0
    private var draftStepsWritten = 0
    /// Draft writes of which not even the first step was taken.
    private var refusals = 0

    public init(host: TextTarget, ordinaryField: @escaping () -> Int?, document: @escaping () -> UUID? = { nil }) {
        self.host = host
        self.ordinaryField = ordinaryField
        self.document = document
    }

    @discardableResult
    public func writeDraft(_ steps: [DraftWrite]) -> Bool {
        var field: Int?, first: UUID?
        for (index, step) in steps.enumerated() {
            guard let now = ordinaryField(), field == nil || field == now else {
                if index == 0 { refusals += 1 }
                return false
            }
            field = now
            if let current = document() {
                if let first, first != current { return false }
                first = current
            }
            draftStepsWritten += 1
            host.write(step)
        }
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
    public func setMarked(_ string: String, selectedRange: NSRange) { writeDraft([.markedSelection(string, selectedRange)]) }
    public func unmark() { writeDraft([.unmark]) }

    public func insert(_ string: String) { keysWritten += 1; host.insert(string) }
    public func deleteBackward() { keysWritten += 1; host.deleteBackward() }
    public func moveCursor(by offset: Int) { keysWritten += 1; host.moveCursor(by: offset) }
}
