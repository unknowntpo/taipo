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
    /// False for punctuation and for an unfinished tail (bare Zhuyin still being typed).
    public let isEditable: Bool
    /// True when the user changed this grain's piece (`text != original`).
    public let isEdited: Bool
    /// Key2Text Beam alternatives for the grain's piece, when the grain is the whole piece.
    public let beamAlternatives: [String]
    /// Identity inside the session: piece index, character offset in the piece, UTF-8 key range.
    let pieceIndex: Int
    let characterOffset: Int
    let keyRange: Range<Int>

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
