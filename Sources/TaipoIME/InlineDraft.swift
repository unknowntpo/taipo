import Foundation
import TaipoCore

// Spec 057: the iOS 1.1 draft rail. `CompositionSession` owns the only writable draft; these are
// read-only projections of it and the identity of one edit. The UI never holds a draft of its own.

/// One tappable unit of the draft rail. Chinese is one character per grain; an English word or a
/// run of digits stays whole (`meeting`, `v5`, `0912345678`); punctuation is its own grain.
public struct InlineDraftGrain: Equatable, Sendable {
    public let text: String
    /// The whitespace `markedText` shows right after this grain, so `text + separatorAfter` over all
    /// grains is exactly `markedText`.
    public let separatorAfter: String
    /// The raw keys this grain owns; empty when the grain is part of a piece whose keys do not
    /// split per character (then `lookupKeys` is a dictionary reading).
    public let keys: String
    /// Keys for the homophone query: `keys`, or a reading of the character when `keys` is empty.
    public let lookupKeys: String
    public let language: Language
    public let isPunctuation: Bool
    /// False for confirmed grains, punctuation, and the unfinished Zhuyin tail.
    public internal(set) var isEditable: Bool
    /// True when the user changed this grain's piece (`text != original`).
    public let isEdited: Bool
    /// Spec 062 LK7: the user picked or locked it, also when the text stayed the same. No recompute changes it.
    public let isChosen: Bool
    /// Key2Text Beam alternatives for the grain's piece, when the grain is the whole piece.
    public let beamAlternatives: [String]
    /// Identity inside the session: piece index, character offset in the piece, UTF-8 key range.
    let pieceIndex: Int
    let characterOffset: Int
    let keyRange: Range<Int>
    /// Spec 069 SH19: the letters of a syllable still being typed (`u.`, the next key may make it 有) that the decoder reads
    /// as a word of their own, because nothing Chinese is decoded together with them: after a mark or a pick.
    public internal(set) var isUnfinished = false

    /// What the picker of Spec 069 may open and change.
    public var isPickable: Bool { isEditable && !isUnfinished }

    public var isEnglish: Bool { language == .en && !isPunctuation }
}

/// The draft at one revision.
public struct InlineDraft: Equatable, Sendable {
    public let revision: Int
    public let text: String
    public let grains: [InlineDraftGrain]
    /// Spec 057 Behavior 4: one-step undo of the last inline edit is available.
    public let canUndo: Bool

    /// The target for grain `index`, pinned to this revision; nil for a non-editable grain.
    public func target(at index: Int) -> InlineEditTarget? {
        guard grains.indices.contains(index), grains[index].isEditable else { return nil }
        return InlineEditTarget(revision: revision, grainIndex: index, grain: grains[index])
    }

    /// Spec 069 SH19: the grain `⌄` opens with the 「分段上字」 trial on: the first one nobody picked, where the rail starts;
    /// with everything picked the first one that can be changed.
    public var placeToPick: Int? { grains.firstLeft(where: \.isPickable) ?? grains.firstIndex(where: \.isPickable) }
}

extension [InlineDraftGrain] {
    /// Spec 069 SH18, SH19: the first grain nobody picked. The clause being typed comes first (Spec 071 Behavior 8); the
    /// clauses before it only when nothing is left there.
    func firstLeft(where isAllowed: (InlineDraftGrain) -> Bool = { _ in true }) -> Int? {
        func isLeft(_ i: Int) -> Bool { !self[i].isChosen && !self[i].isPunctuation && isAllowed(self[i]) }
        let clause = lastIndex(where: \.isPunctuation).map { $0 + 1 } ?? 0
        return (clause ..< count).first(where: isLeft) ?? indices.first(where: isLeft)
    }
}

/// What one edit applies to: the revision, the grain's position, its keys and its text. Any change
/// since (a key, a late model result, another edit, undo) makes it `.stale`.
public struct InlineEditTarget: Equatable, Sendable {
    public let revision: Int
    public let grainIndex: Int
    public let grain: InlineDraftGrain
}

public enum InlineEditOperation: Equatable, Sendable {
    /// Replace the grain's text. Multi-character Chinese shows as single-character grains after.
    case replace(String)
    /// Spec 069 SH7: one text for the grain and each one after it, in one edit. The number of grains and the keys stay.
    case replaceRun([String])
    /// Remove the grain.
    case delete
}

public enum InlineEditResult: Equatable, Sendable {
    case applied(InlineDraft)
    /// The target is from an older revision or no longer matches the draft. Nothing changed.
    case stale
    /// Empty replacement, a non-editable grain, Secure Input.
    case invalid
}

/// Spec 057 Behavior 7: what the rail draws while nobody is picking. A cheap split of `markedText`
/// with the same rules as the grains (one Chinese character, one ASCII word, one punctuation
/// mark), so the rail does not run the per-character key split on every key.
public struct InlineDraftToken: Equatable, Sendable {
    public let text: String
    public let separatorAfter: String
    public let isEnglish: Bool
    public let isEditable: Bool
    public let isEdited: Bool

    public init(text: String, separatorAfter: String, isEnglish: Bool, isEditable: Bool, isEdited: Bool) {
        self.text = text
        self.separatorAfter = separatorAfter
        self.isEnglish = isEnglish
        self.isEditable = isEditable
        self.isEdited = isEdited
    }

    public init(_ grain: InlineDraftGrain) {
        self.init(text: grain.text, separatorAfter: grain.separatorAfter, isEnglish: grain.isEnglish,
                  isEditable: grain.isEditable, isEdited: grain.isEdited)
    }

    /// Spec 069 SH2: `index` was touched on the list `old`; the strip may show `new` by the time the finger lifts. True when
    /// that place still shows the same text: as many tokens as before, or the same ones up to it.
    public static func isSamePlace(_ index: Int, from old: [InlineDraftToken], to new: [InlineDraftToken]) -> Bool {
        guard old.indices.contains(index), new.indices.contains(index), old[index].text == new[index].text else { return false }
        return old.count == new.count || zip(old, new).prefix(index).allSatisfy { $0.text == $1.text }
    }

    /// Character offset of each token in the joined text.
    public static func offsets(_ tokens: [InlineDraftToken]) -> [Int] {
        var out: [Int] = []
        var at = 0
        for token in tokens {
            out.append(at)
            at += token.text.count + token.separatorAfter.count
        }
        return out
    }

    public static func tokens(of text: String) -> [InlineDraftToken] {
        var out: [(text: String, separator: String)] = []
        var word = ""
        func flush() { if !word.isEmpty { out.append((word, "")); word = "" } }
        for ch in text {
            if ch.isWhitespace {
                flush()
                if !out.isEmpty { out[out.count - 1].separator.append(ch) }
            } else if ch.isASCII {
                word.append(ch)
            } else {
                flush()
                out.append((String(ch), ""))
            }
        }
        flush()
        return out.map { token in
            let isCJK = token.text.allSatisfy(SegmentCorrectionModel.isCJK)
            let wordLike = token.text.contains { $0.isLetter || $0.isNumber }
            return InlineDraftToken(text: token.text, separatorAfter: token.separator,
                                    isEnglish: !isCJK && wordLike && token.text.allSatisfy(\.isASCII),
                                    isEditable: isCJK || wordLike, isEdited: false)
        }
    }
}

/// Spec 062 LK7: after a pick, the decode of the shown text to its right. The encoder sees `keys`;
/// the decoder is forced to start with `prefix`, the picked character and everything before it.
/// Valid only for the draft `revision` right after the pick.
public struct InlineRecomputeRequest: Equatable, Sendable {
    public let keys: String
    public let prefix: String
    let revision: Int
}
