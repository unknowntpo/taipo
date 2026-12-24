import Foundation
import TaipoKey2Text

/// Spec 068 NR14, NR15: decides when a tap, an answer or the end of the wait for it may change the open picker. A finger
/// that is down holds the lists, and only the last one to leave lets go of them. The clock comes from outside, so a test
/// can run every order of events without waiting.
@MainActor
public final class PickerGate {
    /// Something on the picker a finger can be on. Two fingers on the same one count as one.
    public enum Item: Hashable, Sendable { case reading(keys: String), cell(Int) }

    /// A tapped reading gets its most frequent character when the model has not answered by then.
    public static let readingTimeout: TimeInterval = 1

    public var near = NearReadingPicker()
    /// Counts the lists that were shown. A tap on a cell of an older one does nothing.
    public private(set) var epoch = 0
    public var ranker: () -> NearReadingRanker? = { nil }
    /// `near` changed, or wants a character written.
    public var onOutcome: (NearReadingPicker.Outcome) -> Void = { _ in }
    /// The last finger is gone, and what waited in `near` was told to `onOutcome`.
    public var onReleased: () -> Void = {}

    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var pressed: Set<Item> = []

    /// `after`: runs something later; 0 is the next turn, never at once.
    public init(after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void) { self.after = after }

    // MARK: - Fingers

    public var isPressed: Bool { !pressed.isEmpty }

    /// `epoch`: the list the cell belongs to. What is reported for an older one says nothing about the fingers on this one.
    public func press(_ item: Item, epoch: Int? = nil) { if isShown(epoch) { pressed.insert(item) } }

    public func lift(_ item: Item, epoch: Int? = nil) {
        guard isShown(epoch), pressed.remove(item) != nil, !isPressed else { return }
        // The tap of this finger runs first: it makes what waits stale.
        after(0) { [weak self] in
            guard let self, !self.isPressed else { return }
            self.onOutcome(self.near.released(ranker: self.ranker()))
            self.onReleased()
        }
    }

    /// Ask before a tap changes anything. False: the list it was on is gone, or another finger is still down: what is
    /// under that one must not change. The finger of the tap is up, also when that is reported only after the tap.
    public func mayTap(_ item: Item?, epoch: Int? = nil) -> Bool {
        guard isShown(epoch) else { return false }
        if let item { lift(item) }
        return !isPressed
    }

    private func isShown(_ epoch: Int?) -> Bool { epoch == nil || epoch == self.epoch }

    /// The picker closed: the cells under the fingers are gone, and may not say so.
    public func forgetFingers() { pressed = [] }

    /// The fingers were on cells of the older list. No answer or tap gets here while one is down; another character does.
    public func showedNewList() {
        epoch += 1
        forgetFingers()
    }

    // MARK: - Answers

    /// `limit`: stop waiting for the model then. The answer or the end of the wait counts, whichever comes first.
    public func ask(_ question: NearReadingPicker.Question, limit: TimeInterval? = nil,
                    model: (NearReadingModelInput, @escaping @MainActor (Key2TextNextCharacters?) -> Void) -> Void) {
        guard let input = question.input else { return answer(nil, to: question.id) }
        model(input) { [weak self] next in self?.answer(next, to: question.id) }
        if let limit { after(limit) { [weak self] in self?.answer(nil, to: question.id) } }
    }

    private func answer(_ next: Key2TextNextCharacters?, to id: Int) {
        onOutcome(near.answer(next, to: id, isPressed: isPressed, ranker: ranker()))
    }
}
