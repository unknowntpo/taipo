// Spec 051 Behavior 10: rules that keep iOS candidate-bar taps reliable.

/// What a tap on a candidate chip means once the list may have changed under the finger.
public enum CandidateTapResolution: Equatable, Sendable {
    /// Select this index of the current list.
    case index(Int)
    /// The tapped text is gone from the list: commit it as shown.
    case literal(String)
    case ignore
}

public enum CandidateTapResolver {
    /// Resolves a tap made on `tappedText` at `snapshotIndex` against the `current` list.
    public static func resolve(tappedText: String, snapshotIndex: Int, current: [String]) -> CandidateTapResolution {
        guard !tappedText.isEmpty else { return .ignore }
        if current.indices.contains(snapshotIndex), current[snapshotIndex] == tappedText { return .index(snapshotIndex) }
        if let index = current.firstIndex(of: tappedText) { return .index(index) }
        return .literal(tappedText)
    }

    /// The text to commit for a `.literal` tap: the shown composition with its tail candidate
    /// (`currentTail`) swapped for the tapped text, keeping any fixed clause before it. Nil when the
    /// tail is not at the end of what is shown, so nothing typed can be lost.
    public static func literalCommitText(shown: String, currentTail: String, tapped: String) -> String? {
        guard !tapped.isEmpty, !currentTail.isEmpty, shown.hasSuffix(currentTail) else { return nil }
        return String(shown.dropLast(currentTail.count)) + tapped
    }
}

/// Holds list updates while a finger is on the strip and releases the latest one when it lifts.
public struct CandidateListFreezeGate<Item: Equatable> {
    public private(set) var isTouching = false
    private var pending: [Item]?

    public init() {}

    /// Returns the list to show now, or nil when it must wait for the touch to end.
    public mutating func offer(_ items: [Item]) -> [Item]? {
        guard isTouching else { return items }
        pending = items
        return nil
    }

    public mutating func beginTouch() { isTouching = true }

    /// Ends the touch; returns the list that arrived meanwhile, if any.
    public mutating func endTouch() -> [Item]? {
        isTouching = false
        defer { pending = nil }
        return pending
    }
}

public enum ChipTapTolerance {
    /// Thumb wobble up to this distance (points) still counts as a tap.
    public static let maxTapTravel: Double = 12

    public static func isTap(travel: Double) -> Bool { travel <= maxTapTravel }
}

/// Spec 051 Behavior 11: maps a finger's x on the segment strip to the segment under it.
public enum SegmentScrubResolver {
    /// Index of the chip whose horizontal span holds `x`. In a gap between chips, the nearer chip;
    /// left of the first or right of the last, that end chip. Nil without chips.
    public static func index(atX x: Double, spans: [ClosedRange<Double>]) -> Int? {
        guard !spans.isEmpty, x.isFinite else { return nil }
        var best = 0
        var bestDistance = Double.infinity
        for (index, span) in spans.enumerated() {
            if span.contains(x) { return index }
            let distance = x < span.lowerBound ? span.lowerBound - x : x - span.upperBound
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }
}

/// Spec 051 Behavior 11: one scrub gesture; reports an index only when it changes, so the
/// selection haptic ticks once per segment crossed.
public struct SegmentScrubTracker: Equatable, Sendable {
    public private(set) var current: Int?

    public init(current: Int? = nil) { self.current = current }

    /// Moves the finger to `x`; returns the new index on a transition, nil otherwise.
    public mutating func move(toX x: Double, spans: [ClosedRange<Double>]) -> Int? {
        guard let index = SegmentScrubResolver.index(atX: x, spans: spans), index != current else { return nil }
        current = index
        return index
    }
}

/// Spec 051 Behavior 6: the panel's bottom action bar (`返回鍵盤` · `刪除這詞` · `確認送出`).
/// Fixed proportions (0.3 · 0.3 · 0.4 of the space left after padding and gaps), so no button can
/// starve another at any keyboard width.
public enum SegmentEditActionBarGeometry {
    public static let horizontalPadding: Double = 8
    public static let spacing: Double = 8
    public static let height: Double = 52
    public static let buttonHeight: Double = 42
    public static let minimumButtonWidth: Double = 70
    static let shares: [Double] = [0.3, 0.3, 0.4]

    /// Widths of the cancel, delete and commit buttons, in that order.
    public static func buttonWidths(forKeyboardWidth width: Double) -> [Double] {
        let available = max(width - 2 * horizontalPadding - 2 * spacing, 0)
        return shares.map { (available * $0 * 2).rounded(.down) / 2 }
    }
}
