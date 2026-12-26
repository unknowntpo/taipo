import Foundation

/// Spec 069 CR2: a candidate that can change or send the draft.
public struct RailCandidate: Equatable, Sendable {
    /// The index in the unfiltered source list.
    public enum Action: Equatable, Sendable { case currentDraft, sentence(Int), prefix(Int), fix(Int) }

    public let text: String
    public let action: Action
    public let accessibilityLabel: String?

    /// With segmentation on, the prefix words, first character and homophones precede the English fixes
    /// and other sentences. The sentence already in the field has no chip in either mode.
    /// Spec 043 KX64: `typedLetters` (dj, shown as 哭) are at the latest in the 4th place, the shown draft being the first.
    public static func list(sentences: [String], shown: String?, prefixes: [SegmentPrefixCandidate],
                            fixes: [String] = [], typedLetters: String? = nil, isTrialOn: Bool) -> [RailCandidate] {
        let alternatives = sentences.enumerated().map { index, text in
            RailCandidate(text: text, action: .sentence(index), accessibilityLabel: "送出「\(text)」")
        }
        let corrections = fixes.enumerated().map { index, text in
            RailCandidate(text: text, action: .fix(index), accessibilityLabel: nil)
        }
        func chip(for i: Int) -> RailCandidate {
            let prefix = prefixes[i]
            return RailCandidate(text: prefix.text, action: .prefix(i),
                                 accessibilityLabel: prefix.replacesFirstCharacter
                                     ? "第一個字改成「\(prefix.text)」並鎖住" : "鎖住「\(prefix.text)」")
        }
        let words = prefixes.indices.filter { prefixes[$0].isWord }
        let characters = prefixes.indices.filter { !prefixes[$0].isWord }
        let ordered = isTrialOn
            ? words.map(chip(for:)) + characters.map(chip(for:)) + corrections + alternatives
            : alternatives + corrections
        var seen = Set(shown.map { [$0] } ?? [])
        var rail = ordered.filter { seen.insert($0.text).inserted }
        if let typedLetters, let place = rail.firstIndex(where: { $0.text == typedLetters }), place > 2 {
            rail.insert(rail.remove(at: place), at: 2)
        }
        return rail
    }

    /// Spec 072 SC18: the current result is the leftmost chip while typing. It confirms the draft.
    public static func withCurrentDraft(_ text: String, before candidates: [Self]) -> [Self] {
        guard !text.isEmpty else { return candidates }
        let current = Self(text: text, action: .currentDraft, accessibilityLabel: "確認「\(text)」")
        return [current] + candidates.filter { $0.text != text }
    }

    /// Keep the old order while typing, but always bind each surviving chip to the new draft.
    public static func retainingMatches(from old: [Self], in current: [Self]) -> [Self] {
        let byLabel = Dictionary(grouping: current, by: \.text)
        return old.compactMap { chip in
            byLabel[chip.text]?.first { $0.accessibilityLabel == chip.accessibilityLabel && $0.action != .currentDraft }
        }
    }
}

/// Spec 072: show the latest typing while keeping room to the right for the next candidate.
public enum DraftRailReveal {
    public static func offset(endOfDraft: Double, viewport: Double, content: Double) -> Double {
        max(0, min(endOfDraft - viewport * 0.60, content - viewport))
    }
}

/// Spec 069 CR3: 「✓ 之前的東西」 left of the candidates while a part of the draft is locked. It does not scroll and
/// is not a button. Its text is `CompositionSession.lockedText`.
public struct RailLockedLabel: Equatable, Sendable {
    /// CR4: the widest the label gets, its padding included: 「✓ …的東西」.
    public static let maxWidth = 88.0
    public static let horizontalPadding = 4.0
    /// Between the label and the candidates.
    public static let gap = 6.0

    /// All locked text, also when less is drawn.
    public let text: String

    public init?(lockedText: String?) {
        guard let lockedText, !lockedText.isEmpty else { return nil }
        text = lockedText
    }

    public var accessibilityLabel: String { "已鎖住：\(text)" }

    /// CR6: the limit when the label and the candidates share `width`. The label gives way first: it leaves the
    /// candidates what they need (`candidates`), but keeps its `least` width. It goes below that, down to nothing, only
    /// when the first sentence would not have the place for its last two characters (`sentence`).
    public static func limit(sharing width: Double, least: Double, sentence: Double, candidates: Double) -> Double {
        let room = width - gap
        guard room - least >= sentence else { return min(maxWidth, max(0, room - sentence)) }
        return min(maxWidth, max(least, room - candidates))
    }

    /// CR6: the width of 「✓ …東西」: the last two characters or words, or one word when two are wider than the widest label.
    public func leastWidth(measure: (String) -> Double) -> Double {
        shown(within: Self.maxWidth, atMost: 2, measure: measure).map { measure($0) + 2 * Self.horizontalPadding } ?? 0
    }

    /// CR4: what is drawn within `limit`: everything, or 「…」 and as many whole characters and words from the end
    /// as fit; of a last word that is too long alone, its end. Not one character fits: 「✓」 alone; nil: not even
    /// that, and the label is not there. `count`: no more characters and words than that.
    public func shown(within limit: Double, atMost count: Int = .max, measure: (String) -> Double) -> String? {
        let room = limit - 2 * Self.horizontalPadding
        let full = "✓ " + text, tokens = InlineDraftToken.tokens(of: text)
        if tokens.count <= count, measure(full) <= room { return full }
        var end = "", best = "✓ …"
        for token in tokens.suffix(count).reversed() {
            end = token.text + (end.isEmpty ? "" : token.separatorAfter) + end
            guard measure("✓ …" + end) <= room else { break }
            best = "✓ …" + end
        }
        if best == "✓ …" {
            for ch in end.reversed() {
                let more = "✓ …" + String(ch) + best.dropFirst(3)
                guard measure(more) <= room else { break }
                best = more
            }
        }
        if best == "✓ …" { return measure("✓") <= room ? "✓" : nil }
        return best
    }
}

extension SegmentPrefixCandidate {
    /// A prefix word, not the first character alone or a homophone of it.
    var isWord: Bool { !isInsideWord && !replacesFirstCharacter }
}
