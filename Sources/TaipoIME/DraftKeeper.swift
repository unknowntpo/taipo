import Foundation

/// Spec 065 Behavior 14: the draft of a keyboard that iOS took away, until its own field shows the keyboard again.
/// Only the last one, in memory only, given back at most once. Never written to a file or a record.
@MainActor
public final class DraftKeeper<Draft> {
    /// What the host tells about the field, without the draft itself.
    public struct Place: Equatable {
        public var field: HostFieldSnapshot
        /// Changes when the user clears the records.
        public var clears: String

        public init(field: HostFieldSnapshot, clears: String) {
            self.field = field
            self.clears = clears
        }
    }

    /// Why the last draft was not given back. Tells nothing about the text.
    public enum Refusal: Equatable, Sendable, CaseIterable { case noIdentifier, otherField, cleared, tooLate, otherText, selection, unsure }

    /// Counts the time the phone sleeps too.
    public static var limit: Duration { .seconds(120) }

    private var kept: (draft: Draft, place: Place, stillShown: Bool, at: ContinuousClock.Instant, number: Int)?
    private var number = 0
    public private(set) var lastRefusal: Refusal?
    private let after: (Duration, @escaping @MainActor () -> Void) -> Void

    public init(after: ((Duration, @escaping @MainActor () -> Void) -> Void)? = nil) {
        self.after = after ?? { delay, act in
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(Int(delay.components.seconds))) { MainActor.assumeIsolated(act) }
        }
    }

    public var holdsDraft: Bool { kept != nil }

    /// `stillShown`: the keyboard was torn down without a write, so the field still shows the draft as marked text.
    public func keep(_ draft: Draft, in place: Place, stillShown: Bool = false, at now: ContinuousClock.Instant = .now) {
        forget()
        guard place.field.document != nil else { return }
        number += 1
        kept = (draft, place, stillShown, now, number)
        let mine = number
        after(Self.limit) { [weak self] in if self?.kept?.number == mine { self?.forget() } }
    }

    public func forget() { kept = nil }

    /// Whole seconds since the draft was put here.
    public func age(at now: ContinuousClock.Instant = .now) -> Int? { kept.map { Int((now - $0.at).components.seconds) } }

    /// The draft, when this is surely its field and nothing happened there meanwhile. It is gone afterwards either way.
    public func take(in place: Place, at now: ContinuousClock.Instant = .now) -> Draft? {
        guard let kept else { return nil }
        forget()
        let old = kept.place.field, field = place.field, age = now - kept.at
        // Without other text the field must say itself that the draft is gone, or that it is still there. Else the app may have
        // taken it, or something else is there.
        let isAlone = Self.text(field.before).isEmpty && Self.text(field.after).isEmpty
        lastRefusal = if field.document == nil { .noIdentifier }
            else if field.document != old.document { .otherField }
            else if place.clears != kept.place.clears { .cleared }
            else if age < .zero || age > Self.limit { .tooLate }
            else if Self.text(field.before) != Self.text(old.before) || Self.text(field.after) != Self.text(old.after) { .otherText }
            else if !Self.text(field.selected).isEmpty { .selection }
            else if isAlone, field.hasText != kept.stillShown { .unsure }
            else { nil }
        return lastRefusal == nil ? kept.draft : nil
    }

    private static func text(_ text: String?) -> String { text ?? "" }
}
