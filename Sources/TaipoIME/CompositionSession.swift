import TaipoCore
import TaipoKey2Text

/// A key press as the composition state machine sees it (no AppKit types).
public enum Key: Equatable, Sendable {
    /// Unmodified layout key: a–z, A–Z, 0–9, `,` `.` `;` `/` `-`.
    case char(Character)
    /// Unmodified numeric keypad digit 1–9 (selects candidates in Stage 2; otherwise passes through).
    case keypadDigit(Int)
    case space, enter, escape, backspace, up, down, tab, shiftTab
    /// Unmodified ← / →: kept inside the composition while composing (Spec 002 Behavior 14).
    case left, right
    /// Unmodified PageUp / PageDown (pages candidate list by `pageSize` in Stage 2).
    case pageUp, pageDown
    /// Unmodified `=` key (pages forward by `pageSize` in Stage 2; commits & passes through in Stage 1).
    case equals
    /// Spec 040: a key in `Punctuation.rows`, as AppKit reports it (`<` for Shift+`,`).
    case punctuation(Character)
    /// Any other key, or any key with ⌘ / ⌃ / ⌥.
    case other

    public static func isLayoutCharacter(_ c: Character) -> Bool {
        guard c.isASCII, let v = c.asciiValue else { return false }
        return c.isLetter || c.isNumber || ",.;/-".utf8.contains(v)
    }

    /// Spec 040 Behavior 1: the key for the characters of an unmodified key press (after the
    /// caller has handled ⌘ / ⌃ / ⌥, the named keys and the keypad).
    public static func typed(_ characters: String?) -> Key {
        guard let characters, characters.count == 1, let c = characters.first else { return .other }
        if isLayoutCharacter(c) { return .char(c) }
        return Punctuation.isKey(c) ? .punctuation(c) : .other
    }
}

public struct Response: Equatable, Sendable {
    /// False means the app should receive the original key.
    public let consumed: Bool
    /// Text to insert into the client before anything else.
    public let commit: String?

    public init(consumed: Bool, commit: String?) {
        self.consumed = consumed
        self.commit = commit
    }
}

/// Composition state for one input client (Spec 002 Behavior 1–12, 14; Spec 036 Stage 1).
///
/// Spec 036: the composition is a list of segments. `fixed` holds the segments up to and including
/// the last locked one (a locked segment's text differs from its original text); the rest is the
/// tail, shown from `candidates[selectedIndex]`. With nothing locked, the tail is the whole buffer
/// and `candidates` is the whole-buffer list, exactly as before Spec 036.
public final class CompositionSession {
    /// Spec 072: iOS presents one draft with a confirmed prefix and an editable remainder.
    public var usesConfirmedDraftRail = false

    /// Spec 005: above this many keys, leading phrases are committed automatically…
    public static let autoCommitAbove = 24
    /// …keeping at least this many keys composing.
    public static let keepKeys = 12
    /// Spec 043 Behavior 10: hard key cap in whole-sentence Key2Text mode (`enc_len - 2`).
    public static let wholeSentenceMaxKeys = 158
    /// Spec 043 Behavior 10: from this many keys the sentence is sent as soon as a word is finished.
    public static let wholeSentenceSendFrom = 142
    /// Maximum character count for non-ASCII whole-tail auto-learning (prevents long-sentence pollution).
    public static let maxAutoLearnTailChars = 6
    /// Maximum key byte count for whole-tail auto-learning.
    public static let maxAutoLearnTailKeys = 20
    /// Spec 001 / `Decoder.maxKeys`: rule engine falls back to raw keys above this length.
    private static let decoderMaxKeys = 32

    /// One selectable entry in a segment's candidate list (`spanCount == 1` for single-segment,
    /// `2...4` for multi-segment phrases starting at `cursor`).
    struct SegmentChoice {
        let candidate: Candidate
        let spanCount: Int
        let originalSpanText: String
    }

    /// Multi-segment Beam phrase alternative starting at a segment (`spanCount` in `2...4`).
    struct MultiBeamAlternative: Equatable {
        let spanCount: Int
        let text: String
        var minRank: Int
    }

    /// Spec 036: one segment of the composition, with its key span in the buffer (UTF-8 offsets).
    struct Piece {
        var start: Int
        var end: Int
        var text: String
        let original: String
        var language: Language
        let originalLanguage: Language
        let isTail: Bool
        /// True for non-committing punctuation kept inside a multi-clause composition (never learned, skipped by word cursor stops).
        let isPunctuation: Bool
        /// Spec 036 Behavior 4 + cursor multi-segment phrases: built on first need, kept until invalidated.
        var segmentChoices: [SegmentChoice]?
        /// Contextual alternatives proposed for this segment by Key2Text Beam=4 candidates, in Beam rank order.
        var beamAlternatives: [String] = []
        /// Multi-segment contextual phrase alternatives proposed by Key2Text Beam=4 candidates starting at this segment.
        var multiBeamAlternatives: [MultiBeamAlternative] = []
        /// 1-based rank of the earliest Key2Text Beam candidate that disagreed on this segment.
        var minBeamDiffRank: Int? = nil

        init(start: Int, end: Int, text: String, original: String? = nil, language: Language, isTail: Bool, isPunctuation: Bool = false) {
            self.start = start
            self.end = end
            self.text = text
            self.original = original ?? text
            self.language = language
            originalLanguage = language
            self.isTail = isTail
            self.isPunctuation = isPunctuation
        }

        /// Spec 057 Behavior 3: after an inline edit every shown piece is pinned, so later keys decode
        /// only the new tail and never re-guess the edited sentence.
        var isPinned = false
        /// Spec 036 Behavior 17: pinned by the first key after a pick in the segment list (macOS), or by a
        /// punctuation mark kept in the composition. The next key may still finish the last such word (`ul` + `4`).
        var pinnedByPick = false
        /// Spec 057 Behavior 3: the user replaced this piece on the draft rail. No later decode
        /// ever changes it.
        var isUserLocked = false
        /// `join` adds no space after this piece: `text` ends with the shown space between two Chinese parts
        /// (Spec 062 LK1), or the sentence shows none there (我要2026, Spec 036 Behavior 2).
        var ownsSpaceAfter = false
        /// Spec 084 Behavior 7: whether `join` puts a space before this piece while it starts with a letter or digit;
        /// false holds only after Chinese. Nil: the languages decide. A copy of the piece, or of its first part, keeps this;
        /// another text gets its own (`setSpaceBefore`).
        var spaceBefore: Bool?
        /// Spec 084 Behavior 17: the user put an English word here, so `ownsSpaceAfter`, which tells of the text before it,
        /// does not count while it stands (加 line 喔); it counts again for LINE. Never true without `spacesEditedText`.
        var ignoresOwnedSpace = false
        /// Spec 084 Behavior 17: the spaces (offsets in `text`) that a picked English word got inside this text. They go when
        /// another word takes its place; the model's own spaces stay. Empty without `spacesEditedText`.
        var addedSpaces: Set<Int> = []
        /// Spec 062 LK7: the characters (offsets in `text`) the user picked or locked. No recompute changes them.
        var chosen: Set<Int> = []

        /// A space is shown between `previous` and this piece.
        func hasSpace(after previous: Piece) -> Bool {
            guard !isTail, !isPunctuation, !previous.isPunctuation else { return false }
            let own = text.first?.isASCII == true ? spaceBefore : nil, isAfterChinese = previous.text.last.map(SegmentCorrectionModel.isCJK) == true
            // `ownsSpaceAfter` may tell of a text that is gone (用LINE → 用 line); the answer for this text counts more.
            if previous.ownsSpaceAfter, !previous.ignoresOwnedSpace { return own == true && isAfterChinese }
            if let own, own || isAfterChinese { return own }
            return language == .en || previous.language == .en
        }

        var isLocked: Bool { !isPunctuation && text != original }
        var isFixedBoundary: Bool { isLocked || isPunctuation || isPinned }
        var isEditableStop: Bool { !isTail && !isPunctuation }
    }

    /// Snapshot taken when live segment candidate browsing starts (`↓`/`↑`/`Tab`/`j`/`k`/`PageDown`),
    /// so browsing between single-segment and multi-segment (`spanCount > 1`) choices or pressing `Esc`
    /// cleanly restores the exact original pieces without losing absorbed neighbor segments.
    private struct SelectingSnapshot {
        let fixed: [Piece]
        let tail: [Piece]
        let candidates: [Candidate]
        let selectedIndex: Int
        let cursor: Int
        let choices: [SegmentChoice]
        var choiceIndex: Int
    }

    private struct RetypeUndoSnapshot {
        let buffer: String
        let wholeSentenceKeyFlags: [Bool]
        let fixed: [Piece]
        let tail: [Piece]
        let candidates: [Candidate]
        let selectedIndex: Int
        let cursor: Int
        let enteredCursorViaTab: Bool
        let visitedUncertainSegments: Set<Int>
        let editJumpHistory: [Int]
        let lastGenerated: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)?
        let originalTargetKeys: String
        let originalTargetFlags: [Bool]
        let originalTargetText: String
        let originalTargetLanguage: Language
    }

    private struct RetypeState {
        let suffixPieces: [Piece]
        let suffixKeys: String
        let suffixFlags: [Bool]
        let undo: RetypeUndoSnapshot
        /// Single-character pinpoint candidates (以詞定字) extracted from multi-char retype words.
        var pinpointTexts: Set<String> = []
    }

    let decoder: Decoder
    private let draftRankings = Decoder.DraftRankings()
    public private(set) var buffer = ""
    /// The tail's candidates (the whole buffer's when nothing is locked).
    /// Spec 052 + v0.1.2: every assignment passes through `shaped(_:)` (`withZhuyinLiteral`, then
    /// `withAmbiguousVerbatimFallback`, then the Mac-only `withMacPhysicalKeyboardPriors`), the one
    /// shared place for both macOS and iOS.
    public private(set) var candidates: [Candidate] = [] {
        didSet { if !restoresCandidates { candidates = shaped(candidates) } }
    }
    /// True while a snapshot goes back: its list was shaped when it was made, so it returns row for row.
    private var restoresCandidates = false
    /// The selected tail candidate.
    public private(set) var selectedIndex = 0
    public private(set) var previousLanguage: Language?
    public private(set) var diagnostics: [String] = []
    /// Spec 013: while on, every key goes to the app untouched.
    public private(set) var isEnglishMode = false
    private var deepenedBuffer: String?
    /// Spec 036: segments before the tail; empty, or ending with a locked segment.
    private(set) var fixed: [Piece] = []
    /// Spec 036: the segments of `candidates[selectedIndex]`.
    private var tail: [Piece] = []
    /// Spec 036 Behavior 2: index into `fixed + tail`; nil is the end.
    private var cursor: Int?
    /// Spec 036 Behavior 10 + multi-segment preview: snapshot of segments & frozen choice list
    /// before ↓/↑/Tab/j/k started selecting on `cursor`, so switching spans and Esc restore cleanly.
    private var selectingSnapshot: SelectingSnapshot?
    /// Whole-sentence review: `selectedIndex` before Stage 2 began at the end, so Esc reverts cleanly.
    private var selectingFromIndex: Int?
    /// True when the current segment cursor was entered via `Tab` from composing (so 1st Esc both
    /// reverts the Tab-swapped segment and exits cursor/selection cleanly without clearing buffer).
    private var enteredCursorViaTab = false
    /// Uncertain segment indices already visited during the current `Tab` / `Space` review pass.
    private var visitedUncertainSegments: Set<Int> = []
    /// Stack of segment indices jumped from during segment editing, popped by `Shift+Tab`.
    private var editJumpHistory: [Int] = []
    /// Spec 036 Behavior 17: the user picked or retyped a segment and has not typed since. The next key
    /// that changes the buffer pins everything shown first; until then no model result replaces it.
    private var pickAwaitsPin = false
    /// Spec 036 Behavior 17: the draft before the punctuation marks at its end, for a Backspace right after
    /// them. One snapshot, also for several marks; nil once anything else is typed, picked or pinned.
    private var beforeMarks: InlineUndoSnapshot?
    /// Active in-place segment retype state entered by pressing `Backspace` while `cursor != nil`.
    private var retype: RetypeState?
    /// Tests: every `Decoder.learn` call, as (keys, text).
    var onLearn: ((String, String) -> Void)?
    /// Item #186 diagnostics only (`TaipoSim`): called with the name of a candidate-shaping step
    /// (`withZhuyinLiteral`, `withAmbiguousVerbatimFallback`, `withMacPhysicalKeyboardPriors`,
    /// `patchGeneratedWithPersonalMemory`) whenever it changed the list. Nil in the IME apps.
    public var onGuardFired: ((String) -> Void)?

    private let isLearningEnabled: () -> Bool
    /// Spec 047 / ADR-005 Red Line A (mirroring Spec 044 KP19): pure-Swift secure-input probe
    /// (wired to `IsSecureEventInputEnabled()` in `TaipoIMEApp/main.swift`).
    private let isSecureInput: () -> Bool
    /// True once any key, highlight, or selection in the current composition saw Secure Input
    /// active; cleared only when the buffer clears so a tainted buffer never learns after Secure
    /// Input turns off.
    private var bufferTaintedBySecureInput = false
    /// Spec 040 Behavior 5–7: read on every punctuation key, so a change applies at once.
    private let punctuationStyle: () -> PunctuationStyle
    /// Spec 043 Behavior 10: when true (Key2Text switch on), Space stays in buffer and 24-key
    /// auto-commit is replaced by `wholeSentenceMaxKeys`.
    private let wholeSentenceKey2Text: () -> Bool
    /// Whole-sentence review stage mode: false = Scheme B (Enter commits immediately, ↓/← reviews);
    /// true = Scheme A (1st Enter enters Stage 2 review, 2nd Enter commits).
    private let twoStageEnterReview: () -> Bool
    /// Optional two-layer Vim navigation (Item #179, see `handleVimLayer`): Normal mode
    /// (`cursor != nil`, window closed) moves with `h`/`l`; Popup mode (`isSelecting`) steps with
    /// `j`/`k` and pages with `h`/`l`. Off by default; never hijacks Zhuyin while plainly composing.
    private let vimEditNavigation: () -> Bool
    /// When true, punctuation typed while composing stays inside the composition (multi-clause)
    /// until `Enter` commits the full sentence. Defaults to false so Spec 040 tests stay unchanged.
    private let keepPunctuationInComposition: () -> Bool
    /// v0.1.2 Mac physical-keyboard priors (Safeguards 2 & 3): `true` only in the macOS IME app.
    /// iOS and the default stay `false`, so their candidate order is unchanged.
    private let preferMacPhysicalKeyboardPriors: () -> Bool
    /// Spec 084: one space between Chinese and English words in model texts. `true` in the macOS IME app and the
    /// iOS keyboard.
    private let spacesMixedText: Bool
    /// Spec 043 Behavior 10 (KX55–KX62) and Spec 084 Behavior 14 and 16 to 18: Backspace and a changed word leave the rest of
    /// the shown text as it is. Backspace opens only the last character, a later model answer does not rewrite the text
    /// before it, and a word put back gets the spaces it had. `false`: Backspace has the keys read again, as in v0.1.4.
    /// `true` only in the iOS keyboard.
    private let keepsShownTextWhileEditing: Bool
    /// Spec 084 Behavior 14 and 16 to 18: a changed word, the results after it and the segment panel get their spaces by
    /// the same rule.
    private var spacesEditedText: Bool { spacesMixedText && keepsShownTextWhileEditing }
    /// Spec 043 FK6/FK7: per-key flag aligned 1:1 with `buffer` (every layout key and Space is
    /// 1-byte ASCII), recording whether each key was typed while whole-sentence mode was enabled.
    /// Guarantees `contains(true)` is false whenever no whole-sentence keys remain in `buffer`
    /// after clear, Backspace, or autoCommit, regardless of arbitrary mid-composition toggles.
    private(set) var wholeSentenceKeyFlags: [Bool] = []
    /// Spec 043 Behavior 10 & Spec 046 Behavior 8: last model result(s) inserted for the active
    /// clause (`tailKeys` at `fixedCount`), preserved when typing past 32 keys or keys the rule engine cannot read
    /// (using `primary` as prefix, honoring any pinned `.learned` candidate at `#1`) or when backspacing back to `tailKeys`.
    private var lastGenerated: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)?
    /// Spec 043 Behavior 10 (KX55–KX62): key-to-grain alignment kept across Backspace and retyping,
    /// separate from `backspaceLocked` (which controls whether whole-sentence model re-decode is paused).
    private struct AlignedGrain {
        let text: String
        let separatorAfter: String
        /// Core key span (relative to `tailStart`): includes tone-1 space for toneless Chinese,
        /// excludes trailing spare separator spaces after explicit tones or English/digit tokens.
        let coreKeyRange: Range<Int>
        /// Full key span including trailing spare spaces up to the next grain's start.
        let fullKeyRange: Range<Int>
        let isChinese: Bool
        /// False when the keys may not be cut after this grain (`SegmentKeyAligner.Span.endIsCertain`): it then shares
        /// one segment with the next grain.
        var endIsCertain = true
    }
    private struct TailKeySlice {
        let intactGrains: [AlignedGrain]
        let prefixText: String
        let prefixKeys: String
        let consumedKeyCount: Int
        let remKeys: String
        let deletingGrain: AlignedGrain?
        let separatorBetween: String
        var deletingChinese: Bool { deletingGrain?.isChinese ?? false }
    }
    private struct TailKeyAlignment {
        let fixedCount: Int
        let originalKeys: String
        let grains: [AlignedGrain]
        /// The text came from the model, at least in part.
        let hasModelText: Bool

        func slice(for keys: String) -> TailKeySlice {
            let newCount = keys.utf8.count
            if let last = grains.lastIndex(where: { $0.coreKeyRange.upperBound <= newCount }) {
                let intact = Array(grains[...last])
                let rawPrefix = intact.map { $0.text + $0.separatorAfter }.joined()
                let prefixText = CompositionSession.trimOuterSpaces(rawPrefix, leading: false, trailing: true)
                let consumed = min(newCount, grains[last].fullKeyRange.upperBound)
                let prefixKeys = String(decoding: keys.utf8.prefix(consumed), as: UTF8.self)
                let remKeys = String(decoding: keys.utf8.dropFirst(consumed), as: UTF8.self)
                let deletingGrain = remKeys.isEmpty ? nil : (grains.indices.contains(last + 1) ? grains[last + 1] : nil)
                let separatorBetween = (prefixText.isEmpty || remKeys.isEmpty) ? "" : grains[last].separatorAfter
                return TailKeySlice(
                    intactGrains: intact, prefixText: prefixText, prefixKeys: prefixKeys,
                    consumedKeyCount: consumed, remKeys: remKeys, deletingGrain: deletingGrain,
                    separatorBetween: separatorBetween
                )
            }
            return TailKeySlice(
                intactGrains: [], prefixText: "", prefixKeys: "",
                consumedKeyCount: 0, remKeys: keys, deletingGrain: grains.first,
                separatorBetween: ""
            )
        }
    }
    /// The converted text the deletions started from, then, when the keys typed after a deletion were others, what was
    /// shown for those. The first one that starts with the tail's keys is shown, so the same keys always give the same text.
    private var tailAlignments: [TailKeyAlignment] = []
    /// The tail keys whose open syllable a decode already answered.
    private var answeredBackspaceKeys: String?
    /// True while editing backward via Backspace: freezes the untouched left characters and suppresses
    /// unconstrained whole-sentence re-decode until the user types a new key.
    private var backspaceLocked = false
    /// Spec 043 Behavior 10: cached decode of completed ≤ 32-key chunks when typing > 32 keys
    /// without an anchor, keeping each keystroke O(1) instead of re-decoding every earlier chunk.
    private var chunkCache: (keys: String, text: String, language: Language?, endsInTonedChinese: Bool)?
    /// Spec 040 Behavior 6: the character before the insertion point in the client; nil when the
    /// client does not say. Asked only when nothing is composing and the trial switch decides.
    public var precedingCharacter: () -> Character? = { nil }
    /// Spec 048 Behavior 2: text immediately before the insertion point when a composition starts;
    /// empty when the client does not expose surrounding text (e.g. Terminal).
    public var precedingText: () -> String = { "" }
    /// Called after `decoder.learn` successfully records or updates a personal memory entry
    /// (not when blocked by tombstone, Red Line A/B, disabled learning, candidate #1, or write failure).
    public var onPersonalMemoryUpdated: () -> Void = {}
    /// Captured once when `buffer` transitions from empty to non-empty so marked-text updates
    /// never shift the preceding-context window mid-composition.
    private var compositionPrecedingText = ""

    /// Spec 065 Behavior 11: asked before the draft or a part of it leaves, wherever that happens in here. False: the keys
    /// and the text stay, nothing is learned, and the key that wanted to send does nothing.
    public var maySend: () -> Bool = { true }
    /// The current key or tap wanted to send and was not allowed to.
    private var isHeld = false

    public init(decoder: Decoder, isLearningEnabled: @escaping () -> Bool = { LearningSettings.isEnabled() },
                punctuationStyle: @escaping () -> PunctuationStyle = { PunctuationSettings.current() },
                wholeSentenceKey2Text: @escaping () -> Bool = { false },
                isSecureInput: @escaping () -> Bool = { false },
                twoStageEnterReview: @escaping () -> Bool = { false },
                vimEditNavigation: @escaping () -> Bool = { false },
                keepPunctuationInComposition: @escaping () -> Bool = { false },
                preferMacPhysicalKeyboardPriors: @escaping () -> Bool = { false },
                spacesMixedText: Bool = false,
                keepsShownTextWhileEditing: Bool = false) {
        self.decoder = decoder
        self.isLearningEnabled = isLearningEnabled
        self.punctuationStyle = punctuationStyle
        self.wholeSentenceKey2Text = wholeSentenceKey2Text
        self.isSecureInput = isSecureInput
        self.twoStageEnterReview = twoStageEnterReview
        self.vimEditNavigation = vimEditNavigation
        self.keepPunctuationInComposition = keepPunctuationInComposition
        self.preferMacPhysicalKeyboardPriors = preferMacPhysicalKeyboardPriors
        self.spacesMixedText = spacesMixedText
        self.keepsShownTextWhileEditing = keepsShownTextWhileEditing
    }

    /// True while composing a regular buffer or retyping an in-place segment slot.
    public var isComposing: Bool { !buffer.isEmpty || isRetyping }

    /// True while editing an in-place segment slot created by pressing `Backspace` on a segment.
    public var isRetyping: Bool { retype != nil }

    /// True when the active tail has a key other than whitespace and does not extend a locked segment.
    /// Key2Text converts `key2TextInput` (`tailKeys`). In-place retype disables this path.
    /// Also false between a pick and the next key: the shown text is the user's (Spec 036 Behavior 17).
    public var canConvertActiveTail: Bool { tailIsConvertible && !pickAwaitsPin }

    private var tailIsConvertible: Bool {
        retype == nil && tailKeys.contains(where: { !$0.isWhitespace })
            && (fixed.isEmpty || fixed.last?.isPunctuation == true || fixed.last?.isPinned == true)
    }

    /// Raw key slice of the active clause sent to Key2Text (`buffer` when `fixed` is empty, or
    /// `tailKeys` for subsequent clauses after a punctuation boundary).
    public var key2TextInput: String { tailKeys }

    /// Whole-sentence rules apply: the mode is on, or a part of this draft was locked or picked while it
    /// was (Spec 062 LK6: a stopped model must not send such a draft in parts).
    private var usesWholeSentence: Bool { wholeSentenceKey2Text() || draftStaysWhole }

    /// Spec 071 Behavior 7: a key of this draft was typed under the whole-sentence rules, or the draft holds a
    /// punctuation mark. Read-only: the iPhone keyboard asks it to keep those rules when the model stops.
    public var isWholeSentenceDraft: Bool {
        wholeSentenceKeyFlags.contains(true) || fixed.contains(where: \.isPunctuation)
    }

    /// Spec 043 Behavior 10: true when whole-sentence Key2Text mode is active and the current
    /// active clause already has a model result (so Enter and punctuation commit/continue with zero wait).
    public var hasGeneratedForCurrentBuffer: Bool {
        usesWholeSentence && tailIsConvertible
            && lastGenerated?.fixedCount == fixed.count
            && lastGenerated?.tailKeys == tailKeys
    }

    /// The current model's alternatives, before the rule engine's fallback candidates.
    public var generatedTextsForCurrentBuffer: [String]? {
        hasGeneratedForCurrentBuffer ? lastGenerated?.texts : nil
    }

    // MARK: - Spec 052: literal Zhuyin candidate

    /// Spec 052 Behavior 2: the literal never sits later than this index, so it stays on the
    /// first iOS candidate bar (12) and the first macOS page.
    public static let zhuyinLiteralMaxPosition = 5
    /// Spec 052 Behavior 3: 注音文 is short; longer buffers (whole sentences) get no literal.
    public static let zhuyinLiteralMaxKeys = 16

    /// Spec 052 Behaviors 2–3: `list` with the literal Zhuyin of `tailKeys` added after the leading
    /// Chinese candidates (index 1…`zhuyinLiteralMaxPosition`). Unchanged when the list is empty or
    /// already has it, the keys are not all Dachen keys, the text duplicates a candidate, the
    /// composition is in English mode, a segment cursor or retype is active, the keys are longer
    /// than `zhuyinLiteralMaxKeys`, or the keys are longer than 2 and read as English (the top or
    /// the rule engine's top is pure ASCII).
    private func withZhuyinLiteral(_ list: [Candidate], keys: String) -> [Candidate] {
        guard let top = list.first, !list.contains(where: { $0.source == .zhuyin }),
              !isEnglishMode, retype == nil, cursor == nil else { return list }
        guard !PureDigitVerbatimGuard.isProtected(keys) else { return list }
        guard let literal = Layout.bopomofoLiteral(forKeys: keys),
              !list.contains(where: { $0.text == literal }) else { return list }
        let keyCount = keys.filter { $0 != " " }.count
        guard keyCount <= Self.zhuyinLiteralMaxKeys else { return list }
        // A pure-ASCII top means the keys are English, not 注音文; 1–2 keys (`i`, `cc`, `11`) always
        // get it. A Key2Text result at #1 does not hide the rule engine's own reading (`hello world`).
        let ruleTop = list.first { $0.source != .generated } ?? top
        if keyCount > 2, [top, ruleTop].contains(where: { $0.text.unicodeScalars.allSatisfy(\.isASCII) }) {
            return list
        }
        var position = 1
        while position < min(list.count, Self.zhuyinLiteralMaxPosition), list[position].language == .zh,
              list[position].source != .literal {
            position += 1
        }
        var out = list
        out.insert(Candidate(text: literal, language: .zh, edits: [], score: -.infinity, source: .zhuyin,
                             segments: [Candidate.Segment(text: literal, language: .zh, isTail: false, end: keys.utf8.count)]),
                   at: position)
        return out
    }

    /// Guarantees an ambiguous non-single-syllable verbatim candidate in the top 4 (`#4`, index 3)
    /// when not already present in `#1–#4`. Applies ONLY to short pure-ASCII letters with no exact
    /// Chinese hit (`rex`, `env`, `npm`, `zsh`) or symbol-leading mixed inputs (`- 測試`, `2. 測試`,
    /// `./`, `../`). Never pollutes valid single-syllable Zhuyin (`jo3`, `ji3`, `g4`) or normal
    /// Chinese sentences.
    private func withAmbiguousVerbatimFallback(_ list: [Candidate], keys: String) -> [Candidate] {
        guard !list.isEmpty, !isEnglishMode, retype == nil, cursor == nil else { return list }
        guard !keys.isEmpty, !PureDigitVerbatimGuard.isProtected(keys) else { return list }
        guard !decoder.isSingleZhuyinSyllable(Self.normalizedZhuyinKeys(keys), includePersonal: false) else { return list }

        guard let fallback = ambiguousVerbatimCandidate(for: keys, list: list) else { return list }
        if list.prefix(4).contains(where: { $0.text == fallback.text || displayText($0) == fallback.text }) {
            return list
        }
        var out = list
        let candidate: Candidate
        if let existingIndex = out.firstIndex(where: { $0.text == fallback.text }) {
            candidate = out.remove(at: existingIndex)
        } else {
            candidate = fallback
        }
        out.insert(candidate, at: min(3, out.count))
        return out
    }

    /// The full candidate-shaping chain applied on every `candidates` assignment (and by `deepen()`
    /// before it compares). Each step is idempotent. A restored snapshot is not shaped again:
    /// its list may have been shaped while the cursor was on a segment.
    private func shaped(_ list: [Candidate]) -> [Candidate] {
        var generated: Set<String> = []
        if let anchor = lastGenerated, anchor.tailKeys == tailKeys, anchor.fixedCount == fixed.count { generated = Set(anchor.texts) }
        return shaped(list, keys: tailKeys, generated: generated, onGuardFired: onGuardFired)
    }

    /// The same for the list of any `keys`; `generated`: the Key2Text texts for them.
    private func shaped(_ list: [Candidate], keys: String, generated: Set<String>, onGuardFired: ((String) -> Void)? = nil) -> [Candidate] {
        guard let onGuardFired else {
            return withMacPhysicalKeyboardPriors(withAmbiguousVerbatimFallback(
                withZhuyinLiteral(withoutGibberishVerbatim(list, generated: generated), keys: keys), keys: keys), keys: keys)
        }
        // Item #186 diagnostics (`taipo trace` / `taipo sim`): report each step that changed the list.
        let cleaned = withoutGibberishVerbatim(list, generated: generated)
        if cleaned != list { onGuardFired("withoutGibberishVerbatim") }
        let literal = withZhuyinLiteral(cleaned, keys: keys)
        if literal != cleaned { onGuardFired("withZhuyinLiteral") }
        let fallback = withAmbiguousVerbatimFallback(literal, keys: keys)
        if fallback != literal { onGuardFired("withAmbiguousVerbatimFallback") }
        let priors = withMacPhysicalKeyboardPriors(fallback, keys: keys)
        if priors != fallback { onGuardFired("withMacPhysicalKeyboardPriors") }
        return priors
    }

    // MARK: - v0.1.2 Mac physical-keyboard priors (Item #179 Safeguards 2 & 3)

    /// Daqian Zhuyin initial-consonant letter keys. No medial, final or tone key is in this set,
    /// so `su`, `ji`, `vm`, `g4` never qualify for Safeguard 3.
    private static let daqianInitialLetterKeys: Set<Character> = [
        "q", "a", "z", "w", "s", "x", "e", "d", "c", "r", "f", "v", "t", "g", "b", "y", "h", "n",
    ]

    /// Enough to hold every lexicon homophone of one syllable, so a rare but exact character the
    /// model picked (`煒` for `jo3`) is never mistaken for a slip.
    private static let exactSyllableLookupLimit = 256

    /// Mac profile only (`preferMacPhysicalKeyboardPriors`); unchanged when off, in English mode,
    /// during retype or segment cursor, for protected digits, or when a `.learned` entry is `#1`.
    /// Safeguard 3: a 2–5 letter tail made only of initial-consonant keys with no exact Chinese
    /// reading (`rex`, `zsh`, `ssh`) puts its verbatim literal at `#1`, Chinese suggestions after.
    /// Safeguard 2: a complete toned single syllable (`o4`) keeps an exact-reading character at
    /// `#1`; the model's slip candidate (`愛`) moves to right after it and is never removed.
    private func withMacPhysicalKeyboardPriors(_ list: [Candidate], keys: String) -> [Candidate] {
        guard let first = list.first, first.source != .learned, preferMacPhysicalKeyboardPriors(),
              !isEnglishMode, retype == nil, cursor == nil else { return list }
        guard !keys.isEmpty, !PureDigitVerbatimGuard.isProtected(keys) else { return list }

        if (2...5).contains(keys.utf8.count),
           keys.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
           keys.lowercased().allSatisfy(Self.daqianInitialLetterKeys.contains),
           decoder.exactChineseEntries(forKeys: keys.lowercased(), limit: 1).isEmpty {
            if first.text == keys, first.source == .literal { return list }
            var out = list
            let existing = out.firstIndex { $0.text == keys && $0.source == .literal }.map { out.remove(at: $0) }
            out.removeAll { $0.text == keys }
            out.insert(existing ?? Candidate(
                text: keys, language: .en, edits: [], score: -.infinity, source: .literal,
                segments: [Candidate.Segment(text: keys, language: .en, isTail: false, end: keys.utf8.count)]
            ), at: 0)
            return out
        }

        let normalized = Self.normalizedZhuyinKeys(keys)
        guard let tone = normalized.last, "3467 ".contains(tone),
              decoder.isSingleZhuyinSyllable(normalized) else { return list }
        let exacts = decoder.exactChineseEntries(forKeys: normalized, limit: Self.exactSyllableLookupLimit)
        let exactTexts = Set(exacts.map(\.text))
        guard !exactTexts.isEmpty, !exactTexts.contains(first.text) else { return list }
        var out = list
        if let index = out.firstIndex(where: { exactTexts.contains($0.text) && $0.source != .zhuyin }) {
            out.insert(out.remove(at: index), at: 0)
        } else if let top = exacts.first {
            out.removeAll { $0.text == top.text }
            out.insert(top, at: 0)
        }
        return out
    }

    private func ambiguousVerbatimCandidate(for keys: String, list: [Candidate]) -> Candidate? {
        let bytes = Array(keys.utf8)

        // 1. Short pure-ASCII letters with no exact Chinese hit (e.g. `rex`, `env`, `npm`, `zsh`).
        //    Item #188: only the bundled lexicon counts. A personal `.user` / `.learned` entry
        //    (a mistaken `yml → 準`) never locks out the verbatim escape.
        if (2...12).contains(bytes.count), bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) {
            let hasExactZh = decoder.hasExactLexiconChinese(forKeys: keys)
                || list.contains { $0.language == .zh && $0.edits.isEmpty && $0.source == .lexicon }
            guard !hasExactZh else { return nil }
            return Candidate(
                text: keys,
                language: .en,
                edits: [],
                score: -.infinity,
                source: .literal,
                segments: [Candidate.Segment(text: keys, language: .en, isTail: false, end: bytes.count)]
            )
        }

        // 2a. Symbol-leading list prefix (`- <rest>` or `<1–3 digits>. <rest>`).
        if let (prefix, restKeys) = Self.leadingListPrefix(keys) {
            let restText: String
            if let top = list.first, top.source == .generated {
                if top.text.hasPrefix(prefix) { return nil }
                let decodedRest = decodeChunked(restKeys, previousLanguage: .zh).text
                if !decodedRest.isEmpty, top.text.hasSuffix(decodedRest) {
                    restText = decodedRest
                } else if top.text.count > 1,
                          let first = top.text.first,
                          Self.containsCJKOrZhuyin(String(first)) {
                    restText = String(top.text.dropFirst())
                } else {
                    restText = decodedRest
                }
            } else {
                restText = decodeChunked(restKeys, previousLanguage: .zh).text
            }
            guard !restText.isEmpty else { return nil }
            let combined = prefix + restText
            let lang = Self.inferredLanguage(for: combined)
            return Candidate(
                text: combined,
                language: lang,
                edits: [],
                score: -.infinity,
                source: .literal,
                segments: [Candidate.Segment(text: combined, language: lang, isTail: false, end: bytes.count)]
            )
        }

        // 2b. Unambiguous symbol-leading pure-ASCII token (`./`, `../`, `./foo`, `/path`, `--flag`, `-v`).
        if Self.isSymbolLeadingASCIIToken(keys) {
            return Candidate(
                text: keys,
                language: .en,
                edits: [],
                score: -.infinity,
                source: .literal,
                segments: [Candidate.Segment(text: keys, language: .en, isTail: false, end: bytes.count)]
            )
        }

        return nil
    }

    /// Spec 056 Behavior 10 (UI/UX 設計師 P0 #1): while composing Chinese, drops the decoder's fallback
    /// `.literal` candidates whose text is positively raw Dachen keys (`b0c.jrm,2`, `xuvu0mup`), but
    /// only when `#1` already shows Chinese. Never drops `#1` (what Enter commits) or a text Key2Text
    /// itself produced for these keys. Idempotent.
    private func withoutGibberishVerbatim(_ list: [Candidate], generated: Set<String>) -> [Candidate] {
        guard list.count > 1, !isEnglishMode, list[0].text.contains(where: SegmentCorrectionModel.isCJK) else { return list }
        func drops(_ candidate: Candidate) -> Bool {
            candidate.source == .literal && !generated.contains(candidate.text)
                && Self.isGibberishVerbatimKeys(candidate.text, lexicon: decoder)
        }
        guard list.dropFirst().contains(where: drops) else { return list }
        return [list[0]] + list.dropFirst().filter { !drops($0) }
    }

    private static let dachenPunctuationKeys: Set<Character> = [",", ".", "/", ";", "-"]
    /// Dachen finals no English token puts right after a letter mid-word: ㄚ ㄞ ㄢ (`8 9 0`), ㄝ ㄤ (`, ;`).
    private static let attachedFinalKeys: Set<Character> = ["8", "9", "0", ",", ";"]

    /// Spec 056 Behavior 10: positive evidence that `keys` are raw Dachen keys of two or more
    /// Chinese syllables, not an English / URL / CLI token. The text (lowercase letters, digits,
    /// `,./;-`, no space; not `./`, `../`, `/`, `--`, `-x`, `://`, `www.` or protected digits) must
    /// split in Dachen slot order into at least two syllables, each a real syllable of the lexicon
    /// (a Chinese word, not a bare Zhuyin symbol; the last may be unfinished), and the split must show Chinese typing:
    /// - a final `8`/`9`/`0`/`,`/`;` right after a letter in one syllable and not the last key
    ///   (`b0` ㄖㄢ, `u0` ㄧㄢ, `u,` ㄧㄝ), or
    /// - two or more syllables ended by a tone key `3`/`4`/`6`/`7` (`su3cl3`).
    /// `log4j`, `k8s`, `h2o`, `3d`, `v5`, `gpt4`, `mp3`, `npm`, `x86`, `node.js`, `vue.js`, `ie9`, `m3u8` show
    /// neither and stay. 1–4 letters then 1–4 digits (`c99`, `c89`, `s25`, `a18`) always stay: such a
    /// name can split as Chinese (`c9`|`9` ㄏㄞ｜ㄞ) but is far likelier a name than raw keys.
    static func isGibberishVerbatimKeys(_ keys: String, lexicon: SegmentCorrectionLexicon?) -> Bool {
        guard keys.count >= 2,
              keys.allSatisfy({ ($0.isASCII && ($0.isLowercase || $0.isNumber)) || dachenPunctuationKeys.contains($0) }),
              keys.contains(where: \.isLetter),
              !isSymbolLeadingASCIIToken(keys), !keys.contains("://"), !keys.hasPrefix("www."),
              !PureDigitVerbatimGuard.isProtected(keys), !isShortLettersDigitsName(keys) else { return false }
        let chars = Array(keys)
        var realCache: [String: Bool] = [:]
        func isReal(_ syllable: String) -> Bool {
            guard let lexicon else { return true }
            let base = SegmentCorrectionModel.toneless(syllable)
            if let cached = realCache[base] { return cached }
            // The lexicon also lists bare Zhuyin symbols (`d` → ㄎ); only a Chinese word makes it real.
            let real = SegmentCorrectionModel.toneKeys.contains { tone in
                lexicon.exactChineseEntries(forKeys: base + String(tone), limit: 4)
                    .contains { $0.text.allSatisfy(SegmentCorrectionModel.isCJK) }
            }
            realCache[base] = real
            return real
        }
        /// What a split from `pos` on can show: (attached digit/punctuation final, tone-ended
        /// syllables capped at 2, syllables capped at 2).
        struct Evidence: Hashable { var attached: Bool; var toned: Int; var count: Int }
        var memo: [Int: Set<Evidence>] = [:]
        func splits(_ pos: Int) -> Set<Evidence> {
            if pos == chars.count { return [Evidence(attached: false, toned: 0, count: 0)] }
            if let cached = memo[pos] { return cached }
            var out: Set<Evidence> = []
            for length in 1...min(4, chars.count - pos) {
                let syllable = String(chars[pos..<(pos + length)])
                guard SegmentCorrectionModel.isDachenSyllable(syllable) else { continue }
                let rest = splits(pos + length)
                guard !rest.isEmpty else { continue }
                // An unfinished last syllable may stand, but only a real one counts as evidence.
                let real = isReal(syllable)
                guard real || pos + length == chars.count else { continue }
                let toned = real && syllable.last.map { "3467".contains($0) } ?? false
                var attached = false
                let body = Array(syllable)
                for i in body.indices where real && i > 0 && attachedFinalKeys.contains(body[i]) && body[i - 1].isLetter
                    && pos + i + 1 < chars.count { attached = true }
                for tail in rest {
                    out.insert(Evidence(attached: attached || tail.attached, toned: min(2, tail.toned + (toned ? 1 : 0)),
                                        count: min(2, tail.count + 1)))
                }
            }
            memo[pos] = out
            return out
        }
        return splits(0).contains { $0.count >= 2 && ($0.attached || $0.toned >= 2) }
    }

    /// `c99`, `gpt4`, `mp3`, `v5`: 1–4 ASCII letters followed by 1–4 digits.
    private static func isShortLettersDigitsName(_ keys: String) -> Bool {
        let letters = keys.prefix(while: { $0.isASCII && $0.isLetter }).count
        let digits = keys.count - letters
        return (1...4).contains(letters) && (1...4).contains(digits)
            && keys.dropFirst(letters).allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func leadingListPrefix(_ keys: String) -> (prefix: String, rest: String)? {
        if keys.hasPrefix("- "), keys.count > 2 {
            return ("- ", String(keys.dropFirst(2)))
        }
        let bytes = Array(keys.utf8)
        var i = 0
        while i < bytes.count, i < 3, (48...57).contains(bytes[i]) { i += 1 }
        if i >= 1, i + 2 < bytes.count, bytes[i] == 46 /* '.' */, bytes[i + 1] == 32 /* ' ' */ {
            let prefix = String(decoding: bytes[..<(i + 2)], as: UTF8.self)
            let rest = String(decoding: bytes[(i + 2)...], as: UTF8.self)
            return (prefix, rest)
        }
        return nil
    }

    private static func isSymbolLeadingASCIIToken(_ keys: String) -> Bool {
        let bytes = Array(keys.utf8)
        guard bytes.count >= 2, bytes.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }
        if keys.hasPrefix("./") || keys.hasPrefix("../") || keys.hasPrefix("/") || keys.hasPrefix("--") {
            return true
        }
        if bytes[0] == 45 /* '-' */, (65...90).contains(bytes[1]) || (97...122).contains(bytes[1]) {
            return true
        }
        return false
    }

    /// Spec 051 Behavior 12: the keys of the Key2Text sentence when it is the whole shown
    /// composition (no fixed clause before it); `nil` otherwise, so tail regeneration never
    /// conditions the model on keys that do not match the panel's text.
    public var key2TextKeysForWholeComposition: String? {
        guard fixed.isEmpty, hasGeneratedForCurrentBuffer, !tailKeys.isEmpty else { return nil }
        return tailKeys
    }

    /// All pieces currently shown in the composition area (including non-overlapping suffix pieces during in-place retype).
    private var displayPieces: [Piece] {
        guard let retype else { return pieces }
        let slotText = Self.join(tail).text
        let overlap = retypeSuffixOverlap(for: slotText, state: retype)?.pieceCount ?? 0
        return fixed + tail + Array(retype.suffixPieces.dropFirst(overlap))
    }

    /// What the composition area shows, and what every commit sends (Spec 036 F18).
    public var markedText: String { Self.join(displayPieces).text }

    /// Spec 072: confirmation may resolve only the unconverted last syllable.
    public var draftCompletionRequest: DraftCompletionRequest? {
        guard usesConfirmedDraftRail, !isSecureInput(), !bufferTaintedBySecureInput,
              retype == nil, cursor == nil, !isSelecting, let last = tail.last, last.isTail,
              last.end == buffer.utf8.count, last.start < last.end,
              !PureDigitVerbatimGuard.isProtected(buffer), buffer.utf8.count <= SegmentForcedDecodeRequest.maxKeys
        else { return nil }
        return DraftCompletionRequest(keys: buffer, prefix: Self.join(fixed + Array(tail.dropLast())).text, revision: draftRevision)
    }

    @discardableResult
    public func completeDraftTail(_ answer: String, for request: DraftCompletionRequest) -> Bool {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draftCompletionRequest == request, text.count == 1, text.allSatisfy(SegmentCorrectionModel.isCJK),
              let last = tail.last else { return false }
        tail[tail.count - 1] = Piece(start: last.start, end: last.end, text: text, language: .zh, isTail: false)
        draftRevision &+= 1
        return true
    }

    public var displayCandidates: [String] { candidates.map(displayText) }
    /// Candidates matching `currentList` (whole-sentence at end, segment choices when cursor is on a segment),
    /// guaranteed 1-to-1 with `select(_ index:)`.
    public var currentDisplayCandidates: [String] {
        if let rest = segmentRest() { return rest.sentences.map(\.shown) }
        return cursor == nil ? currentList.map(displayText) : currentList.map(\.text)
    }

    /// The chip that sends exactly the marked sentence, including any prefix outside the chip.
    public var displayedRailCandidate: String? {
        if let rest = segmentRest() { return rest.sentences.first?.shown }
        let list = currentDisplayCandidates
        return list.indices.contains(currentIndex) ? list[currentIndex] : nil
    }

    /// Spec 036 Behavior 1: the segment texts, in order.
    public var segmentTexts: [String] { displayPieces.map(\.text) }
    /// Spec 036 Behavior 2: the current segment's index; nil when the cursor is at the end.
    public var segmentCursor: Int? { cursor }
    /// UTF-16 caret position inside `markedText` (at the end of the active retype slot during
    /// in-place retype, at `segmentCursor`'s start during segment editing, else at the end).
    public var markedCaretLocation: Int {
        if retype != nil {
            return Self.join(fixed + tail).text.utf16.count
        }
        let ranges = segmentRanges
        if let cursor, ranges.indices.contains(cursor) {
            return ranges[cursor].lowerBound
        }
        return markedText.utf16.count
    }
    /// Spec 036 Behavior 5: indices of the locked segments.
    public var lockedSegments: [Int] { displayPieces.indices.filter { displayPieces[$0].isLocked } }
    /// Editable segments with at least one Key2Text Beam alternative, prioritized by earliest
    /// Beam disagreement (`minBeamDiffRank` ascending) and tie-broken left-to-right.
    public var uncertainSegmentIndices: [Int] {
        pieces.indices
            .filter { pieces[$0].isEditableStop && (!pieces[$0].beamAlternatives.isEmpty || !pieces[$0].multiBeamAlternatives.isEmpty) }
            .sorted { lhs, rhs in
                let lRank = pieces[lhs].minBeamDiffRank ?? Int.max
                let rRank = pieces[rhs].minBeamDiffRank ?? Int.max
                return lRank != rRank ? lRank < rRank : lhs < rhs
            }
    }
    /// Indices of segments the editing cursor may stop on (excludes unfinished tails and punctuation).
    private var editableStops: [Int] {
        pieces.indices.filter { pieces[$0].isEditableStop }
    }
    /// True when `Tab` at the end of a pure-ASCII/English composition should commit and pass through
    /// to the host app (preserving IDE indentation, form navigation, and Red Line B).
    public var shouldPassThroughTab: Bool {
        guard !buffer.isEmpty, cursor == nil else { return false }
        let activeBeamTexts = (tailIsConvertible && lastGenerated?.fixedCount == fixed.count && lastGenerated?.tailKeys == tailKeys)
            ? lastGenerated?.texts
            : nil
        let hasChineseBeam = activeBeamTexts?.contains(where: Self.containsCJKOrZhuyin) ?? false
        if hasChineseBeam { return false }
        if Self.containsCJKOrZhuyin(markedText) { return false }
        return shownLanguage == .en || markedText.unicodeScalars.allSatisfy(\.isASCII)
    }
    /// Spec 036 Behavior 3: each segment's UTF-16 range in `markedText`. The ranges cover the text;
    /// a space between English segments belongs to the segment before it.
    public var segmentRanges: [Range<Int>] { Self.join(displayPieces).ranges }
    /// The raw keys (UTF-8 slice of `buffer`) each shown segment owns; tests check key spans with it.
    var segmentKeys: [String] {
        let bytes = Array(buffer.utf8)
        return displayPieces.map { piece in
            let lo = min(max(piece.start, 0), bytes.count)
            return String(decoding: bytes[lo..<min(max(piece.end, lo), bytes.count)], as: UTF8.self)
        }
    }

    /// Spec 014: candidates per candidate-window page; digit keys 1–9 address one page.
    public static let pageSize = 9
    /// Spec 014: true after ↓/↑ (or 1st Enter in Scheme A) until the composition changes; digits then select instead of composing.
    public private(set) var isSelecting = false
    /// Stage 2 (Whole-Sentence Review / Segment Edit) is active whenever selecting candidates or editing a segment.
    public var isReviewing: Bool { isSelecting || cursor != nil }
    /// Candidate window visibility: hidden in Stage 1 composing, shown while a list is open
    /// (`isSelecting`) and holds at least one candidate. A focused segment or character with its
    /// list closed (`cursor != nil`, not selecting) keeps the window closed in both the regular and
    /// the Vim layer (Item #232 PD-08 owner ruling: `←` focuses a character, `↓` opens its list).
    public var showsCandidateWindow: Bool {
        isComposing && isSelecting && currentCount >= 1
    }
    /// True when Scheme A (`twoStageEnterReview`) is active and pressing Enter now opens Stage 2
    /// whole-sentence review instead of committing immediately. Unambiguous single bare-ASCII
    /// tokens (e.g. `ls`, `git`, login usernames with a single candidate) still commit on 1st Enter.
    public var willEnterReviewOnEnter: Bool {
        guard !buffer.isEmpty, twoStageEnterReview(), !isReviewing else { return false }
        if Self.isBareSingleTokenASCII(markedText), candidates.count <= 1, pieces.count <= 1 {
            return false
        }
        return candidates.count > 1 || hasEditableMultiCharTail
    }
    private var hasEditableMultiCharTail: Bool {
        if pieces.count > 1 { return true }
        let text = markedText
        return !Self.isBareSingleTokenASCII(text) && text.count > 1
    }
    /// Spec 036 Behavior 4: the list ↓/↑, digits, clicks and the window act on — the current
    /// segment's candidates, or the tail's at the end.
    var currentList: [Candidate] {
        if let cursor {
            if let snap = selectingSnapshot, snap.cursor == cursor {
                return snap.choices.map(\.candidate)
            }
            return segmentChoices(cursor).map(\.candidate)
        }
        return candidates
    }
    /// Item #186 diagnostics: `currentList` with sources (segment choices while the cursor is on a segment).
    public var currentCandidates: [Candidate] { segmentRest()?.sentences.map(\.candidate) ?? currentList }
    /// The highlighted row of `currentList`: where the current text is in it.
    public var currentIndex: Int {
        guard let cursor else { return selectedIndex }
        if let snap = selectingSnapshot, snap.cursor == cursor {
            return snap.choiceIndex
        }
        let text = pieces[cursor].text
        return segmentChoices(cursor).firstIndex { $0.candidate.text == text } ?? 0
    }
    /// Number of rows in `currentDisplayCandidates`.
    public var currentCount: Int { segmentRest()?.sentences.count ?? currentList.count }
    /// Spec 014: index of the first candidate on the selection's page.
    public var pageStart: Int { currentIndex / Self.pageSize * Self.pageSize }
    /// Spec 014: the candidates the window shows (the selection's page).
    public var visibleCandidates: [String] {
        let list = currentList
        let texts = cursor == nil ? list.map(displayText) : list.map(\.text)
        return Array(texts[min(pageStart, list.count)..<min(pageStart + Self.pageSize, list.count)])
    }

    public func handle(_ key: Key) -> Response {
        isHeld = false
        let response = respond(to: key)
        return isHeld ? Response(consumed: true, commit: nil) : response
    }

    private func respond(to key: Key) -> Response {
        draftRevision &+= 1
        if isEnglishMode { return pass() }
        let secureNow = isSecureInput()
        // Item #232 PD-04 owner ruling (ADR-005 Red Line A): under Secure Input every key passes
        // through to the app. Nothing composes and nothing learns; a composition that was open when
        // Secure Input turned on is discarded without a commit (the Rust core drops it the same way).
        if secureNow {
            if isComposing { clear() } else { draftRankings.clear() }
            return pass()
        }
        if !isComposing {
            bufferTaintedBySecureInput = false
        }
        if usesConfirmedDraftRail, key == .backspace, justConfirmedDraftPrefix, reopenConfirmedDraftPrefix() {
            return Response(consumed: true, commit: nil)
        }
        if usesConfirmedDraftRail {
            segmentLocks.justConfirmed = false
        }
        let wholeSentence = usesWholeSentence
        if retype != nil {
            return handleRetype(key, wholeSentence: wholeSentence, secureNow: secureNow)
        }
        if let response = handleVimLayer(key) { return response }
        let selectDigit: Int?
        switch key {
        case let .char(c):
            if let d = c.wholeNumberValue, (1...Self.pageSize).contains(d),
               isReviewing || (!wholeSentence && cursor == nil && digitSelectsDirectly(c)) {
                selectDigit = d
            } else {
                selectDigit = nil
            }
        case let .keypadDigit(d) where (1...Self.pageSize).contains(d) && isReviewing:
            selectDigit = d
        default:
            selectDigit = nil
        }
        if selectDigit != nil, cursor != nil, !isSelecting {
            // Item #232 PD-08: a focused segment with its list closed shows no rows, so a digit
            // picks nothing (the Vim Normal-mode rule); it is swallowed.
            return Response(consumed: true, commit: nil)
        }
        if let digit = selectDigit {
            // Spec 014 Behavior 2: a row past the last candidate swallows the key.
            let index = pageStart + digit - 1
            guard currentList.indices.contains(index) else { return Response(consumed: true, commit: nil) }
            if let cursor {
                // Spec 036 Behavior 5: on a segment, a digit changes that segment (or multi-segment span) and keeps composing/reviewing.
                confirmSegmentChoice(at: cursor, choiceIndex: index)
                return Response(consumed: true, commit: nil)
            }
            selectedIndex = index
            syncTail()
            return Response(consumed: true, commit: commitShown(learnLocked: true))
        }
        let addsKey: Bool = switch key {
        case .space: true
        case let .char(c): Key.isLayoutCharacter(c)
        default: false
        }
        if addsKey, takesNoMoreKeys(wholeSentence: wholeSentence), !maySend() {
            return Response(consumed: true, commit: nil)
        }
        switch key {
        case .char("-") where isReviewing:
            pageCandidates(delta: -Self.pageSize)
            return Response(consumed: true, commit: nil)
        case let .char(c) where Key.isLayoutCharacter(c):
            if wholeSentence {
                let committed = isLongDraftFull || isLongDraftAtWordEnd ? commitLongDraft() : nil
                typeKey(c, wholeSentence: wholeSentence, secure: secureNow)
                return Response(consumed: true, commit: committed)
            }
            typeKey(c, wholeSentence: wholeSentence, secure: secureNow)
            return Response(consumed: true, commit: autoCommit())
        case .space:
            guard !buffer.isEmpty else { return pass() }
            if let cursor {
                commitActiveSelectionMergeIfNeeded()
                pickAwaitsPin = true  // Space keeps this segment as shown
                endSelecting()
                visitedUncertainSegments.insert(cursor)
                let stops = editableStops
                let uncertain = uncertainSegmentIndices
                let nextTarget = uncertain.first { !visitedUncertainSegments.contains($0) }
                    ?? stops.first { $0 > cursor }
                    ?? stops.first
                if let nextTarget {
                    if nextTarget != cursor {
                        recordJumpHistory(cursor)
                    }
                    // Keep the current segment's chosen text (locked if changed) and move to the
                    // next segment WITHOUT auto-mutating it yet. Never commits while cursor != nil.
                    self.cursor = nextTarget
                    visitedUncertainSegments.insert(nextTarget)
                    beginSegmentSelecting(at: nextTarget)
                    isSelecting = true
                }
                return Response(consumed: true, commit: nil)
            }
            if wholeSentence {
                if isSelecting {
                    return Response(consumed: true, commit: commitShown(learnLocked: false, learnTail: true))
                }
                // The Space belongs to what is already typed (tone 1, or the end of an English word).
                let isFull = isLongDraftFull
                typeKey(" ", wholeSentence: wholeSentence, secure: secureNow)
                return Response(consumed: true, commit: isFull ? commitLongDraft() : nil)
            }
            // Spec 036 Behavior 7: tone 1 or commit is decided on the tail's keys.
            let keys = tailKeys
            if !keys.isEmpty, let top = decoder.decode(keys + " ", previousLanguage: tailLanguage).candidates.first,
               top.language == .zh, top.edits.isEmpty, top.source != .literal {
                typeKey(" ", wholeSentence: wholeSentence, secure: secureNow)
                return Response(consumed: true, commit: autoCommit())
            }
            // Space never commits an unfinished tail (Spec 003 X14): take the first candidate that
            // explains every key without edits. This is not the user's choice, so nothing is learned.
            // The text kept over a Backspace is `.partial` too, but it is what the user sees: it goes as it is (KX57). Its
            // list has other readings when the model stopped after the last key.
            var learn = true
            if !showsKeptText, candidates.indices.contains(selectedIndex), candidates[selectedIndex].source == .partial,
               let complete = candidates.firstIndex(where: { $0.edits.isEmpty && $0.source != .partial && $0.source != .literal && $0.source != .zhuyin }) {
                selectedIndex = complete
                syncTail()
                learn = false
            }
            let language = shownLanguage
            let text = commitShown(learnLocked: false, learnTail: learn)
            return Response(consumed: true, commit: language == .en ? text + " " : text)
        case .enter:
            guard !buffer.isEmpty else { return pass() }
            if willEnterReviewOnEnter {
                selectingFromIndex = selectedIndex
                isSelecting = true
                return Response(consumed: true, commit: nil)
            }
            return Response(consumed: true, commit: commitShown(learnLocked: true, blockBareASCII: true))
        case .escape:
            guard !buffer.isEmpty else { return pass() }
            // Spec 036 Behavior 10 (OD2 C): on a segment, Esc steps out one level.
            // When entered via AI-native Tab from composing, 1st Esc both reverts the swapped
            // segment and exits cursor/selection cleanly without wiping the typed sentence.
            if let cursor {
                if isSelecting {
                    if let snap = selectingSnapshot, snap.cursor == cursor {
                        fixed = snap.fixed
                        tail = snap.tail
                        candidates = snap.candidates
                        selectedIndex = snap.selectedIndex
                    }
                    endSelecting()
                    if enteredCursorViaTab {
                        self.cursor = nil
                        enteredCursorViaTab = false
                        visitedUncertainSegments.removeAll()
                        editJumpHistory.removeAll()
                    }
                } else {
                    self.cursor = nil
                    enteredCursorViaTab = false
                    visitedUncertainSegments.removeAll()
                    editJumpHistory.removeAll()
                }
                return Response(consumed: true, commit: nil)
            }
            // Stage 2 whole-sentence review: Esc steps back to Stage 1 without clearing the buffer.
            if isSelecting {
                if let fromIndex = selectingFromIndex, candidates.indices.contains(fromIndex) {
                    selectedIndex = fromIndex
                    syncTail()
                }
                endSelecting()
                return Response(consumed: true, commit: nil)
            }
            clear()
            return Response(consumed: true, commit: nil)
        case .backspace:
            guard !buffer.isEmpty else { return pass() }
            if let cursor {
                // Item #232 PD-23: an unconfirmed highlight on the focused segment is discarded
                // first (as Esc does), so an empty retype slot restores the original text.
                if isSelecting, let snap = selectingSnapshot, snap.cursor == cursor {
                    fixed = snap.fixed
                    tail = snap.tail
                    candidates = snap.candidates
                    selectedIndex = snap.selectedIndex
                }
                endSelecting()
                beginRetype(at: cursor)
                return Response(consumed: true, commit: nil)
            }
            // Spec 062 LK3, Spec 069 SH16: nothing typed since the last step: take that lock or pick back. The draft is
            // again what it was before the step, also when the model changed the rest or the lock was a homophone.
            // A lock left the keys alone; a pick of another reading (Spec 068) brings its old keys and touches back.
            if stepToTakeBack != nil, let step = segmentLocks.stack.last {
                let older = segmentLocks.stack.dropLast()
                restoreInline(step.before)
                segmentLocks.stack = Array(older)
                editedTouches = step.before.touches.map { (draftRevision, DraftTouches(keys: buffer, softKeys: $0)) }
                return Response(consumed: true, commit: nil)
            }
            // Spec 036 Behavior 17: after a pick only the word that loses its key is decoded again.
            if pickAwaitsPin { pinShownTextAfterPick() }
            if undoMarks() { return Response(consumed: true, commit: nil) }
            let removesSpareSpace = lastPickedWordEndsWithSpareSpace
            if !removesSpareSpace { splitLastPickedWord() }
            let opensPinnedPiece = !removesSpareSpace && captureBackspaceAlignmentIfNeeded()
            buffer.removeLast()
            wholeSentenceKeyFlags.removeLast()
            if buffer.isEmpty {
                clear()  // Spec 062 SP5: also the locks, the undo and the caches
                return Response(consumed: true, commit: nil)
            }
            if removesSpareSpace { fixed[fixed.count - 1].end -= 1 }
            // Spec 036 Behavior 9: a locked segment that lost a key is no longer locked;
            // punctuation pieces stay fixed boundaries until backspaced themselves.
            let keys = buffer.utf8.count
            let losesWord = opensPinnedPiece || fixed.contains { $0.end > keys && !$0.isPunctuation }
            fixed.removeAll { $0.end > keys }
            while let last = fixed.last, !last.isFixedBoundary { fixed.removeLast() }
            // Spec 068 Behavior 9: after a near reading was picked, the last character the user picked and the text before
            // it stay; the rest of the sentence is decoded again with them in front. Picking the shown text counts too. Not with the trial on (Spec 069 SH16):
            // everything picked or locked stays, also when its step is too old to be taken back.
            if losesWord, segmentLocks.lastEditIsNearPick, segmentLocks.forcesPrefix, !draftStaysWhole,
               let pick = fixed.lastIndex(where: { !$0.chosen.isEmpty || $0.isPunctuation }), !fixed[pick].isPunctuation {
                fixed.removeSubrange((pick + 1)...)
            }
            // LK3: back at the keys of the last step: exactly what was shown then.
            if let lock = segmentLocks.stack.last, lock.after.buffer == buffer,
               !usesConfirmedDraftRail || !lock.retainsEditedSuffix {
                let locks = segmentLocks
                restoreInline(lock.after)
                segmentLocks = locks
            } else {
                refresh()
            }
            return Response(consumed: true, commit: nil)
        case .up, .down:
            guard !buffer.isEmpty else { return pass() }
            let step = key == .down ? 1 : -1
            if let cursor, !isSelecting {
                // Item #232 PD-08/PD-09: the first `↓`/`↑` on a focused segment only opens its list
                // on the current text (like the sentence list, Spec 014); the next one steps.
                beginSegmentSelecting(at: cursor)
                visitedUncertainSegments.insert(cursor)
                isSelecting = true
            } else if let cursor {
                // Spec 036 Behavior 4: the highlighted segment candidate is the segment's text at once.
                stepSegmentChoice(at: cursor, delta: step, wrap: false)
            } else if !candidates.isEmpty {
                if isSelecting {
                    selectedIndex = min(max(selectedIndex + step, 0), candidates.count - 1)
                    syncTail()
                } else {
                    // Spec 014 (v0.1.3): the first `↓`/`↑` only opens the list on the shown row,
                    // like `Tab` and macOS Zhuyin; the composition does not change. The next steps.
                    selectingFromIndex = selectedIndex
                    isSelecting = true
                }
            }
            return Response(consumed: true, commit: nil)
        case .pageUp:
            guard !buffer.isEmpty else { return pass() }
            if isReviewing {
                pageCandidates(delta: -Self.pageSize)
                return Response(consumed: true, commit: nil)
            }
            return Response(consumed: false, commit: commitShown(learnLocked: false, blockBareASCII: true))
        case .pageDown, .equals:
            guard !buffer.isEmpty else { return pass() }
            if isReviewing {
                pageCandidates(delta: Self.pageSize)
                return Response(consumed: true, commit: nil)
            }
            // Item #232 PD-05: `=` passing through is not the user's choice, so it never learns.
            return Response(consumed: false, commit: commitShown(learnLocked: false, learnTail: key != .equals, blockBareASCII: true))
        case .tab:
            guard !buffer.isEmpty else { return pass() }
            if let cursor {
                stepSegmentChoice(at: cursor, delta: 1, wrap: true)
                return Response(consumed: true, commit: nil)
            }
            if shouldPassThroughTab {
                return Response(consumed: false, commit: commitShown(learnLocked: false, blockBareASCII: true))
            }
            // First Tab while composing Chinese / mixed CJK+EN: split monolithic tail and attach
            // Beam-diff alternatives, then focus the highest-priority uncertain segment (earliest
            // Beam disagreement, or last editable segment fallback) WITHOUT mutating its text yet.
            prepareSegmentsForReview()
            let stops = editableStops
            guard let target = uncertainSegmentIndices.first ?? stops.last else {
                return Response(consumed: true, commit: nil)
            }
            cursor = target
            enteredCursorViaTab = true
            visitedUncertainSegments = [target]
            editJumpHistory.removeAll()
            beginSegmentSelecting(at: target)
            isSelecting = true
            return Response(consumed: true, commit: nil)
        case .shiftTab:
            guard !buffer.isEmpty else { return pass() }
            if let cursor {
                commitActiveSelectionMergeIfNeeded()
                endSelecting()
                let stops = editableStops
                var target: Int?
                while let prev = editJumpHistory.popLast() {
                    if prev != cursor, stops.contains(prev) {
                        target = prev
                        break
                    }
                }
                if target == nil {
                    target = stops.last { $0 < cursor } ?? stops.last
                }
                if let target {
                    self.cursor = target
                    beginSegmentSelecting(at: target)
                    isSelecting = true
                }
                return Response(consumed: true, commit: nil)
            }
            return Response(consumed: false, commit: commitShown(learnLocked: false, blockBareASCII: true))
        case .left where isSelecting, .right where isSelecting:
            // TB23 (v0.1.3, replaces Item #179 arrow paging): with the candidate list open,
            // `←`/`→` walk characters and keep the list open; `-`/`=`/PageUp/PageDown (Vim `h`/`l`) page.
            return walkCharactersWithListOpen(left: key == .left)
        case .left, .right:
            guard !buffer.isEmpty else { return pass() }
            if cursor != nil {
                commitActiveSelectionMergeIfNeeded()
            }
            if key == .left, cursor == nil {
                // Item #232 PD-08 owner ruling: on a model sentence (the shared core's input), the
                // first `←` focuses the last character, not the whole word, and keeps the list
                // closed; ←/→ then walk characters. A rule-engine reading (no model) keeps its
                // lexicon word segments (Spec 036, TB21 word-level learning); it has no Rust analog.
                prepareSegmentsForReview(perCharacter: hasModelReplyForTail)
            }
            // Spec 036 Behavior 2: move between editable segments; unfinished tails and punctuation are not stops.
            let stops = editableStops
            let previousCursor = cursor
            if key == .left {
                cursor = cursor.map { c in stops.last { $0 < c } ?? c } ?? stops.last
            } else if let c = cursor {
                cursor = stops.first { $0 > c }
            }
            enteredCursorViaTab = false
            if cursor == nil {
                visitedUncertainSegments.removeAll()
                editJumpHistory.removeAll()
            } else if let previousCursor, previousCursor != cursor {
                recordJumpHistory(previousCursor)
            }
            endSelecting()
            return Response(consumed: true, commit: nil)
        case let .punctuation(c):
            if !buffer.isEmpty, keepPunctuationInComposition(), buffer.utf8.count < Self.wholeSentenceMaxKeys * 4 {
                appendPunctuationInComposition(c, wholeSentence: wholeSentence, secure: secureNow)
                return Response(consumed: true, commit: nil)
            }
            return Response(consumed: true, commit: punctuate(c))
        case .char, .keypadDigit, .other:
            guard !buffer.isEmpty else { return pass() }
            return Response(consumed: false, commit: commitShown(learnLocked: false, blockBareASCII: true))
        }
    }

    /// Spec 043 Behavior 10: how many more keys the part being typed, and the whole draft, can take.
    private var longDraftRoom: Int {
        min(Self.wholeSentenceMaxKeys - tailKeys.utf8.count, Self.wholeSentenceMaxKeys * 4 - buffer.utf8.count)
    }

    private var isLongDraftFull: Bool { longDraftRoom <= 0 }

    /// The next key would send a part of the draft to make room.
    private func takesNoMoreKeys(wholeSentence: Bool) -> Bool {
        wholeSentence ? isLongDraftFull : buffer.utf8.count >= Self.autoCommitAbove
    }

    /// Spec 043 Behavior 10: the draft is nearly full and its last word is finished, so it can be sent
    /// without cutting a word: after a Space, a tone key or a kept punctuation mark.
    private var isLongDraftAtWordEnd: Bool {
        guard longDraftRoom <= Self.wholeSentenceMaxKeys - Self.wholeSentenceSendFrom else { return false }
        if tailKeys.isEmpty, fixed.last?.isPunctuation == true { return true }
        guard Self.endsSyllable(buffer) else { return false }
        let endsInChinese = markedText.last?.isASCII == false
        // `v4` of `v4.2`: the digit is a digit, not a tone.
        guard buffer.last == " " else { return endsInChinese }
        // A Space after a finished Chinese word is shown only before English, and the next word is not known
        // yet: both stay in this draft while there is room for a word of 7 letters and its Space.
        let isSpareSpace = endsInChinese && Self.endsSyllable(String(buffer.dropLast()))
        return !isSpareSpace || longDraftRoom <= 8
    }

    /// Sends what is shown. The Space typed after an English word is sent too, once.
    private func commitLongDraft() -> String {
        let endsWithSpace = buffer.last == " "
        let text = commitShown(learnLocked: false)
        guard endsWithSpace, let last = text.last, last.isASCII, last != " " else { return text }
        return text + " "
    }

    /// Spec 017: without ↓/↑, a digit still selects when the first candidate is an English dictionary
    /// word and the digit does not continue a Chinese reading (`Decoder.continuesChinese`).
    private func digitSelectsDirectly(_ digit: Character) -> Bool {
        guard let first = candidates.first, first.language == .en,
              [.lexicon, .user, .learned].contains(first.source) else { return false }
        return !decoder.continuesChinese(tailKeys, with: digit, previousLanguage: tailLanguage)
    }

    // MARK: - Item #179: two-layer Vim mode (`vimEditNavigation` on only)

    /// Popup mode (`isSelecting`, window open, from `Tab`, `↓`, `↑` or Normal `j`): `j`/`k` step the
    /// highlight, `h`/`l` flip pages, and `Enter`/`Space`/digit/click confirm the pick. On a
    /// single-segment composition the pick commits at once; otherwise it closes the popup into
    /// Normal mode. `Esc` reverts the popup change.
    /// Normal mode (`cursor != nil`, window closed): `h`/`l` move between segments, `j`/`k`/`↓`/`↑`/
    /// `Tab` open the popup on the current segment, `Enter` commits the sentence, digits are
    /// swallowed (no list is visible). Returns nil for keys the regular handler keeps.
    private func handleVimLayer(_ key: Key) -> Response? {
        guard vimEditNavigation(), !buffer.isEmpty, cursor != nil || isSelecting else { return nil }
        let consumed = Response(consumed: true, commit: nil)
        if isSelecting {
            switch key {
            case .char("h"), .char("l"):
                // TB23: in the popup `h`/`l` walk characters exactly like `←`/`→` (home-row
                // parity); `-`/`=`/PageUp/PageDown page in both modes. Retype keeps its own rules.
                if retype != nil { return nil }
                return walkCharactersWithListOpen(left: key == .char("h"))
            case .char("j"), .down:
                stepPopupHighlight(1)
                return consumed
            case .char("k"), .up:
                stepPopupHighlight(-1)
                return consumed
            case .enter:
                return Response(consumed: true, commit: confirmPopup(index: currentIndex, blockBareASCII: true))
            case .space:
                return Response(consumed: true, commit: confirmPopup(index: currentIndex, blockBareASCII: false))
            case let .char(c):
                guard let d = c.wholeNumberValue, (1...Self.pageSize).contains(d) else { return nil }
                return Response(consumed: true, commit: confirmPopup(index: pageStart + d - 1, blockBareASCII: false))
            case let .keypadDigit(d) where (1...Self.pageSize).contains(d):
                return Response(consumed: true, commit: confirmPopup(index: pageStart + d - 1, blockBareASCII: false))
            case .escape:
                guard let cursor else { return nil }
                if let snap = selectingSnapshot, snap.cursor == cursor {
                    fixed = snap.fixed
                    tail = snap.tail
                    candidates = snap.candidates
                    selectedIndex = snap.selectedIndex
                }
                endSelecting()
                enteredCursorViaTab = false
                if editableStops.count <= 1 { exitSegmentCursor() }
                return consumed
            default:
                return nil
            }
        }
        guard let cursor else { return nil }
        switch key {
        case .char("h"), .char("l"):
            let stops = editableStops
            let target = key == .char("h") ? (stops.last { $0 < cursor } ?? cursor) : (stops.first { $0 > cursor } ?? cursor)
            if target != cursor {
                recordJumpHistory(cursor)
                self.cursor = target
            }
            endSelecting()
            return consumed
        case .char("j"), .char("k"), .down, .up, .tab:
            beginSegmentSelecting(at: cursor)
            visitedUncertainSegments.insert(cursor)
            isSelecting = true
            return consumed
        case let .char(c) where c.wholeNumberValue.map { (1...Self.pageSize).contains($0) } ?? false:
            return consumed
        case let .keypadDigit(d) where (1...Self.pageSize).contains(d):
            return consumed
        default:
            return nil
        }
    }

    /// Popup `j`/`k`: one row down/up, clamped, on the segment or on the whole-sentence list.
    private func stepPopupHighlight(_ delta: Int) {
        if let cursor {
            stepSegmentChoice(at: cursor, delta: delta, wrap: false)
        } else if !candidates.isEmpty {
            selectedIndex = min(max(selectedIndex + delta, 0), candidates.count - 1)
            syncTail()
        }
    }

    /// Popup confirm: applies row `index` of `currentList`. Commits (and returns the text) when the
    /// composition has at most one editable segment; otherwise lands in Normal mode and returns nil.
    /// ADR-005 Red Line B: `Enter` passes `blockBareASCII: true`; digits, Space and clicks pass false.
    private func confirmPopup(index: Int, blockBareASCII: Bool) -> String? {
        guard currentList.indices.contains(index) else { return nil }
        if let cursor {
            confirmSegmentChoice(at: cursor, choiceIndex: index)
            enteredCursorViaTab = false
            if editableStops.count <= 1 {
                return commitShown(learnLocked: true, blockBareASCII: blockBareASCII)
            }
            return nil
        }
        selectedIndex = index
        syncTail()
        // Split a monolithic tail only to count its segments; a single-segment commit then sees
        // exactly the state a non-Vim commit sees.
        let savedFixed = fixed
        let savedTail = tail
        prepareSegmentsForReview()
        let stops = editableStops
        guard stops.count > 1, let target = stops.last else {
            fixed = savedFixed
            tail = savedTail
            return commitShown(learnLocked: true, blockBareASCII: blockBareASCII)
        }
        pickAwaitsPin = true
        endSelecting()
        cursor = target
        enteredCursorViaTab = false
        visitedUncertainSegments = [target]
        editJumpHistory.removeAll()
        return nil
    }

    private func exitSegmentCursor() {
        cursor = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
    }

    /// Spec 013: commits what is shown (without learning) and flips English mode.
    public func toggleEnglishMode() -> String? {
        draftRevision &+= 1
        if retype != nil { finishRetype(moveCursor: .none) }
        let text = isComposing ? commitShown(learnLocked: false, learnTail: false) : nil
        isEnglishMode.toggle()
        return text
    }

    /// Row `index` of the current list was clicked in the candidate window. At the end it commits
    /// (Spec 014); on a segment (or inside an in-place retype slot) it changes that segment and keeps composing.
    public func select(_ index: Int) -> String? {
        isHeld = false
        let text = pickRow(index)
        return isHeld ? nil : text
    }

    private func pickRow(_ index: Int) -> String? {
        // Item #232 PD-04: under Secure Input nothing composes, so a click does nothing.
        guard !secureInputTouch() else { return nil }
        if let rest = segmentRest() {
            guard rest.sentences.indices.contains(index) else { return nil }
            draftRevision &+= 1
            // What is on screen goes as it is, like Enter.
            return index == 0 ? commitShown(learnLocked: true) : commitRest(rest, index)
        }
        guard currentList.indices.contains(index) else { return nil }
        draftRevision &+= 1
        if retype != nil {
            selectedIndex = index
            syncTail()
            finishRetype(moveCursor: .stayOnRetyped)
            return nil
        }
        if vimEditNavigation(), isSelecting {
            return confirmPopup(index: index, blockBareASCII: false)
        }
        if let cursor {
            confirmSegmentChoice(at: cursor, choiceIndex: index)
            return nil
        }
        selectedIndex = index
        syncTail()
        return commitShown(learnLocked: true)
    }

    /// A click on row `index` of the macOS candidate window. Item #232 PD-06 owner ruling: a click
    /// can only target a shown window, so a stray click while the window is hidden is a no-op (no
    /// commit, no state change, no learning). The iOS candidate bar is always shown and keeps
    /// `select(_:)`.
    public func selectInCandidateWindow(_ index: Int) -> String? {
        guard !secureInputTouch() else { return nil }
        guard showsCandidateWindow else { return nil }
        return select(index)
    }

    /// Item #232 PD-04 + Spec 047 FL2 / LP3: true while Secure Input is active. A click or highlight
    /// then does nothing, but the open composition was touched under Secure Input, so it is tainted
    /// and never learns, even after Secure Input turns off.
    private func secureInputTouch() -> Bool {
        guard isSecureInput() else { return false }
        draftRankings.clear()
        if isComposing {
            bufferTaintedBySecureInput = true
            draftRevision &+= 1  // Spec 057: prefix words and edit targets read before this are stale
        }
        return true
    }

    /// Moves the highlight without committing (e.g. highlight in the candidate window).
    public func highlight(_ index: Int) {
        guard !secureInputTouch() else { return }
        guard currentList.indices.contains(index) else { return }
        draftRevision &+= 1
        if let cursor {
            if var snap = selectingSnapshot, snap.cursor == cursor, snap.choices.indices.contains(index) {
                snap.choiceIndex = index
                selectingSnapshot = snap
                applySegmentChoice(at: cursor, choice: snap.choices[index], from: snap)
            } else {
                let list = segmentChoices(cursor)
                guard list.indices.contains(index) else { return }
                let shown = markedText
                applySegmentChoice(at: cursor, choice: list[index], from: nil)
                if markedText != shown { pickAwaitsPin = true }
            }
        } else {
            selectedIndex = index
            syncTail()
        }
    }

    /// Moves candidate `index` to the front when the buffer is still `buffer` (Spec 004 D4).
    /// Spec 014: never while the user is selecting, so a digit still names the row it shows.
    /// Spec 036 Stage 1: never with a locked segment or with the cursor on a segment.
    @discardableResult
    public func promote(_ index: Int, ifBuffer expected: String, ifRevision revision: Int? = nil) -> Bool {
        guard revision == nil || revision == draftRevision,
              !isSelecting, !pickAwaitsPin, fixed.isEmpty, cursor == nil, buffer == expected,
              candidates.indices.contains(index), index != 0,
              candidates[index].source != .zhuyin else { return false }
        // One assignment, so `withZhuyinLiteral` sees the finished list (Spec 052 Behavior 2).
        var list = candidates
        list.insert(list.remove(at: index), at: 0)
        candidates = list
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
        return true
    }

    /// Spec 043 Behavior 10 & Spec 046 Behavior 8: puts up to 4 deduplicated Key2Text texts at
    /// `#1–#K` when the buffer is still `expected` and the user is not selecting or editing a segment.
    /// Any text matching an existing rule-engine candidate reuses/promotes that candidate (preserving
    /// its segments and Spec 036 learning rules); remaining rule-engine candidates follow deduplicated.
    @discardableResult
    public func insertGenerated(_ texts: [String], ifBuffer expected: String, ifRevision revision: Int? = nil) -> Bool {
        // Spec 057 Behavior 4: a late result for an older revision never overwrites an inline edit,
        // even when the keys are the same.
        guard revision == nil || revision == draftRevision,
              !isSelecting, canConvertActiveTail, cursor == nil, tailKeys == expected, !expected.isEmpty,
              !PureDigitVerbatimGuard.isProtected(expected) else { return false }
        var unique: [String] = []
        var seen: Set<String> = []
        unique.reserveCapacity(min(texts.count, 4))
        // Item #188: a bogus space between two CJK characters (`我 覺得`) is removed before the
        // texts are deduplicated, shown or learned; the higher-ranked copy keeps its place.
        for text in spaced(texts.map(Key2TextOutputFilter.collapseInterCJKSpaces), keys: expected, from: tailStart)
            where !text.isEmpty && seen.insert(text).inserted {
            unique.append(text)
            if unique.count >= 4 { break }
        }
        // Spec 043 KX56: a reply that shows converted Chinese as its keys again covers nothing.
        if let raw = rawKeysOfConvertedStart(of: expected) { unique.removeAll { $0.hasPrefix(raw) } }
        guard !unique.isEmpty else { return false }

        if let slice = activeBackspaceSlice {
            return applyUnconstrainedBackspaceReply(unique, slice: slice)
        }

        // M1-3: apply personal memory sub-phrases onto the primary Key2Text sentence (O(1) skip when empty),
        // putting the patched sentence at #0 while preserving the unpatched Key2Text primary at #1.
        if decoder.hasPersonalEntries,
           let patched = patchGeneratedWithPersonalMemory(unique[0], keys: expected),
           patched != unique[0] {
            unique.removeAll { $0 == patched }
            unique.insert(patched, at: 0)
            onGuardFired?("patchGeneratedWithPersonalMemory")
        }

        if usesConfirmedDraftRail, candidates.indices.contains(selectedIndex),
           candidates[selectedIndex].text == expected,
           ambiguousVerbatimCandidate(for: expected, list: candidates)?.text == expected,
           [.lexicon, .user, .learned].contains(candidates[selectedIndex].source) || !readsAsTypedKeys(unique[0]) {
            // Spec 043 KX64: an English word of the dictionary or the user (git), and letters that the answer does not
            // read as (pdf → /doctor), stay ahead of the model. Toneless Zhuyin (sucl → 你好) does not.
            unique.removeAll { $0 == expected }
            unique.insert(expected, at: 0)
        }
        // Spec 084 Behavior 9: before the texts are kept, so every reader sees the user's own spelling.
        if spacesMixedText { unique = withoutSpacingCopies(unique, candidates).0 }
        let merged = mergeGeneratedCandidates(unique, with: candidates)
        forgetTailAlignment()
        lastGenerated = (tailKeys: expected, fixedCount: fixed.count, texts: unique, primary: merged.first?.text ?? unique[0])
        let unchanged = merged.count == candidates.count
            && zip(merged, candidates).allSatisfy { $0.text == $1.text && $0.source == $1.source }
        guard !unchanged else { return false }
        candidates = merged
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
        updateLastStep()
        return true
    }

    /// Spec 043 Behavior 10: single-candidate convenience wrapper around `insertGenerated(_:ifBuffer:)`.
    @discardableResult
    public func insertGenerated(_ text: String, ifBuffer expected: String) -> Bool {
        insertGenerated([text], ifBuffer: expected)
    }

    /// Spec 006: after a pause, decode the buffer again with the adaptive retry. Returns true when
    /// the candidates changed. Cheap no-op for short input, a buffer already deepened, or while selecting (Spec 014).
    /// Spec 036 Stage 1: also a no-op with a locked segment or with the cursor on a segment.
    @discardableResult
    public func deepen() -> Bool {
        guard tailAlignments.isEmpty,
              !isSelecting, !pickAwaitsPin, fixed.isEmpty, cursor == nil, !buffer.isEmpty, buffer != deepenedBuffer,
              !hasGeneratedForCurrentBuffer, !PureDigitVerbatimGuard.isProtected(buffer),
              Decoder.canDeepen(buffer) else { return false }
        deepenedBuffer = buffer
        let deeper = shaped(ruleCandidates(for: buffer, previousLanguage: previousLanguage,
                                           precedingText: compositionPrecedingText, deep: true))
        guard deeper.map(\.text) != candidates.map(\.text) else { return false }
        // Spec 043 Behavior 10: it still cannot read all keys, so the model's text stays.
        if chineseAnchor != nil, !readsAll(buffer, deeper.first) { return false }
        candidates = deeper
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
        return true
    }

    /// Returns and clears diagnostics collected since the last call.
    public func takeDiagnostics() -> [String] {
        defer { diagnostics.removeAll() }
        return diagnostics
    }

    /// Focus loss: commit what is shown (Behavior 12; Spec 048 OD-1 Red Line B blocks bare ASCII).
    public func commitComposition() -> String? {
        draftRevision &+= 1
        if retype != nil { finishRetype(moveCursor: .none) }
        guard isComposing else { return nil }
        isHeld = false
        let text = commitShown(learnLocked: false, blockBareASCII: true)
        return isHeld ? nil : text
    }

    /// Spec 065 Behavior 14: a whole draft, for another session of the same keyboard. Opaque: nothing in it can be read or stored.
    public struct KeptComposition {
        fileprivate let putInto: (CompositionSession) -> Void
    }

    /// The draft as it is shown, before this session goes away. Nil without one, and for keys of a password field.
    public func keptComposition() -> KeptComposition? {
        guard isComposing, !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        if retype != nil { finishRetype(moveCursor: .none) }
        guard !buffer.isEmpty else { return nil }
        let state = currentInlineUndo(), preceding = compositionPrecedingText, language = previousLanguage, whole = draftStaysWhole
        let marks = beforeMarks  // Spec 071 ST5: Backspace on the last mark brings the candidates of the sentence back
        return KeptComposition { session in
            session.restoreInline(state)
            session.compositionPrecedingText = preceding
            session.previousLanguage = language
            session.draftStaysWhole = whole
            session.beforeMarks = marks
            session.draftRevision = max(session.draftRevision, state.revision) &+ 1
        }
    }

    /// Puts it into this session, which must have no draft. The undo of the last edit does not come back.
    public func restore(_ kept: KeptComposition) -> Bool {
        guard !isComposing, !isSecureInput() else { return false }
        kept.putInto(self)
        return true
    }

    private func pass() -> Response { Response(consumed: false, commit: nil) }

    private func appendToBuffer(_ key: Character, wholeSentence: Bool, secure: Bool) {
        if !isComposing {
            compositionPrecedingText = String(precedingText().suffix(20))
        }
        buffer.append(key)
        wholeSentenceKeyFlags.append(wholeSentence)
        if secure { bufferTaintedBySecureInput = true }
    }

    /// A typed key or Space at the end of the composition. Spec 036 Behavior 17: after a pick, everything
    /// shown is pinned first, so the key only changes what is typed from here on.
    private func typeKey(_ key: Character, wholeSentence: Bool, secure: Bool) {
        commitActiveSelectionMergeIfNeeded()
        unlockBackspaceForTyping()
        if pickAwaitsPin { pinShownTextAfterPick() }
        beforeMarks = nil
        let keepsLastWord = joinLastPickedWord(key)
        appendToBuffer(key, wholeSentence: wholeSentence, secure: secure)
        if keepsLastWord { fixed[fixed.count - 1].end += 1 }
        refresh()
    }

    /// Spec 036 Behavior 17: `pinAllShownPieces()`, the step iPhone picks use, for a pick on macOS and for a
    /// punctuation mark on every platform.
    private func pinShownTextAfterPick() {
        pinAllShownPieces()
        for i in fixed.indices { fixed[i].pinnedByPick = true }
    }

    /// The last pinned word when nothing is typed after it yet, or nil.
    private var lastPickedWord: Piece? {
        guard let last = fixed.last, last.pinnedByPick, !last.isPunctuation, last.end > last.start,
              tailKeys.isEmpty else { return nil }
        return last
    }

    /// Spec 036 Behavior 17: `key` may still belong to the last shown word when the user did not change
    /// that word: a tone (`ul` + `4`), the rest of an English word (`meet` + `i`), or a Space after a
    /// finished word. True: the word keeps its text and takes the key. False: the key starts the new
    /// tail, or the unfinished word went back to the tail to be decoded with it.
    private func joinLastPickedWord(_ key: Character) -> Bool {
        guard lastPickedWord?.isLocked == false else { return false }
        splitLastPickedWord()
        guard let word = lastPickedWord else { return false }
        let keys = self.keys(of: word)
        let finished = word.language == .en ? keys.hasSuffix(" ") : Self.endsSyllable(keys)
        let continues: Bool
        if word.language == .en {
            if key == " " { return true }
            // A letter after digits (`2026` + `s`) starts a new word.
            continues = key.isASCII && !finished && (key.isNumber || key.isLetter && keys.last?.isLetter == true)
        } else {
            continues = !finished && decoder.startsChineseReading(keys + String(key))
            if key == " ", !continues { return true }
        }
        guard continues else { return false }
        if word.language == .zh, decoder.containsExactChinese(word.text, forKeys: keys + String(key)) { return true }
        fixed.removeLast()
        return false
    }

    /// Splits the last pinned word into characters unless the user changed it, so the next key or
    /// Backspace reaches its last character only.
    private func splitLastPickedWord() {
        guard let word = lastPickedWord, let characters = characterPieces(of: word) else { return }
        fixed.removeLast()
        fixed += characters
    }

    /// Spec 084 Behavior 7: the two keys before the key at `offset`: enough to tell a typed gap from the first tone, no
    /// matter which piece owns the Space.
    private func keysBefore(_ offset: Int) -> String { String(decoding: buffer.utf8.prefix(offset).suffix(2), as: UTF8.self) }

    /// Spec 084 Behavior 8, 9 and 14: model texts for `keys`, typed from `start` on, with their spaces. Of two that differ
    /// only in these the first one stays. Without the parameter they stay as they are.
    private func spaced(_ texts: [String], keys: String, from start: Int) -> [String] {
        guard spacesMixedText else { return texts }
        var seen: Set<String> = []
        return texts.map {
            Key2TextOutputFilter.spaceMixedText($0, keys: keys, before: keysBefore(start), isSyllable: decoder.isTonelessSyllable)
        }.filter { seen.insert(Key2TextOutputFilter.withoutMixedSpaces($0)).inserted }
    }

    /// Spec 084 Behavior 7: whether a space stands between a Chinese character and `text`, which has the keys `range`.
    private func spaceBefore(_ text: String, keys range: Range<Int>) -> Bool? {
        let keys = String(decoding: buffer.utf8.dropFirst(range.lowerBound).prefix(range.count), as: UTF8.self)
        return Key2TextOutputFilter.spaceBefore(text, keys: keys, before: keysBefore(range.lowerBound),
                                                endsDraft: range.upperBound >= buffer.utf8.count, isSyllable: decoder.isTonelessSyllable)
    }

    /// Spec 084 Behavior 14: what two results of the same keys are compared by. Only the spaces between Chinese characters
    /// and next to Chinese do not count: `bug fix` is not `bugfix`. Without `spacesEditedText` no space counts.
    private func comparable(_ text: String) -> String {
        guard spacesEditedText else { return text.filter { !$0.isWhitespace } }
        return Key2TextOutputFilter.withoutMixedSpaces(Key2TextOutputFilter.collapseInterCJKSpaces(Self.trimOuterSpaces(text)))
    }

    /// Spec 084 Behavior 17: `new` written over `range` of the text of `piece`, where `join` puts no space: what goes, with
    /// the added spaces between it and Chinese, and the spaces an English word gets next to Chinese.
    private func wordSpaces(_ new: [Character], over range: Range<Int>, of piece: Piece)
        -> (range: Range<Int>, before: [Character], after: [Character]) {
        let chars = Array(piece.text)
        guard spacesEditedText, new != Array(chars[range]) else { return (range, [], []) }
        func isChinese(_ i: Int) -> Bool { chars.indices.contains(i) && SegmentCorrectionModel.isCJK(chars[i]) }
        func isAdded(_ i: Int, before far: Int) -> Bool { piece.addedSpaces.contains(i) && isChinese(far) }
        let lower = range.lowerBound - (isAdded(range.lowerBound - 1, before: range.lowerBound - 2) ? 1 : 0)
        let upper = range.upperBound + (isAdded(range.upperBound, before: range.upperBound + 1) ? 1 : 0)
        let isWord = Key2TextOutputFilter.isEnglishWord(String(new))
        return (lower ..< upper, isWord && isChinese(lower - 1) ? [" "] : [], isWord && isChinese(upper) ? [" "] : [])
    }

    /// Spec 084 Behavior 7: the space between `all[index]` and the Chinese piece before it, from their texts and the typed
    /// keys. For a piece that starts what was typed after a pick, and for one with a new text.
    private func setSpaceBefore(_ index: Int, in all: inout [Piece]) {
        guard spacesMixedText, all.indices.contains(index) else { return }
        all[index].ignoresOwnedSpace = spacesEditedText && Key2TextOutputFilter.isEnglishWord(all[index].text)
        all[index].spaceBefore = nil
        guard index > 0, all[index - 1].text.last.map(SegmentCorrectionModel.isCJK) == true else { return }
        var text = all[index].text, end = all[index].end
        for next in index + 1 ..< max(index + 1, all.count) {
            guard !all[next].isTail, !all[next].isPunctuation, !all[next].hasSpace(after: all[next - 1]) else { break }
            text += all[next].text
            end = all[next].end
        }
        all[index].spaceBefore = spaceBefore(text, keys: all[index].start ..< max(end, all[index].start))
    }

    /// True when Backspace would only remove a Space that no syllable or English word needs.
    private var lastPickedWordEndsWithSpareSpace: Bool {
        guard let word = lastPickedWord else { return false }
        let keys = self.keys(of: word)
        guard keys.hasSuffix(" "), keys.utf8.count > 1 else { return false }
        return word.language == .en || Self.endsSyllable(String(keys.dropLast()))
    }

    /// Spec 036 Behavior 17: Backspace on the only mark typed since `beforeMarks` is an undo: the draft is what it
    /// was before the mark, with its candidates. False: nothing changed, the mark is deleted like any key.
    private func undoMarks() -> Bool {
        guard let before = beforeMarks, fixed.last?.isPunctuation == true, buffer.dropLast() == before.buffer,
              Self.join(Array(fixed.dropLast())).text == Self.join(before.fixed + before.tail).text else { return false }
        let locks = segmentLocks
        restoreInline(before)
        segmentLocks = locks
        beforeMarks = nil
        // No new guess: the shown text counts as the answer for these keys, also when none came before the mark.
        deepenedBuffer = buffer
        if usesWholeSentence, !pickAwaitsPin, !tailKeys.isEmpty, !hasGeneratedForCurrentBuffer {
            let text = Self.join(tail).text
            lastGenerated = (tailKeys: tailKeys, fixedCount: fixed.count, texts: [text], primary: text)
        }
        return true
    }

    private static func endsSyllable(_ keys: String) -> Bool {
        keys.last.map(isToneKey) ?? false
    }

    private func keys(of piece: Piece) -> String {
        String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
    }

    /// Spec 040 Behavior 2, 3, 5, 6: commit what is shown, then the punctuation, as one string.
    /// The client is asked for the character before the cursor only when the trial switch decides.
    /// Spec 036 Behavior 16: the same commit as Enter, wherever the segment cursor is.
    private func punctuate(_ key: Character) -> String {
        let text = buffer.isEmpty ? "" : commitShown(learnLocked: true)
        let style = punctuationStyle()
        let previous: Character? = style.halfWidth || !style.halfWidthAfterASCII ? nil
            : text.isEmpty ? precedingCharacter() : text.last
        return text + Punctuation.output(for: key, style: style, previous: previous)
    }

    /// Keeps punctuation inside the composition (multi-clause editing until `Enter`): splits the
    /// clause before the punctuation into editable segments preserving Key2Text Beam alternatives,
    /// freezes it + the punctuation `Piece` into `fixed`, and starts the next clause fresh in `tail`.
    private func appendPunctuationInComposition(_ key: Character, wholeSentence: Bool, secure: Bool) {
        commitActiveSelectionMergeIfNeeded()
        let currentMarked = markedText
        let style = punctuationStyle()
        let previous: Character? = style.halfWidth || !style.halfWidthAfterASCII ? nil : currentMarked.last
        let punctText = Punctuation.output(for: key, style: style, previous: previous)
        let punctLang: Language = punctText.unicodeScalars.allSatisfy(\.isASCII) ? .en : .zh

        let now = currentInlineUndo().withoutOlderLocks
        // A pick after the last mark: that mark is no undo any more, only the new one is.
        let undo = pickAwaitsPin ? now : beforeMarks ?? now
        // Spec 062 LK3: the text may have changed since the lock; the mark fixes what is shown now.
        if let last = segmentLocks.stack.indices.last, segmentLocks.stack[last].after.buffer == buffer {
            segmentLocks.stack[last].after = now
        }
        prepareSegmentsForReview()
        // Spec 036 Behavior 17: a mark pins the shown text like a pick does.
        pinShownTextAfterPick()
        beforeMarks = undo
        let prevEnd = buffer.utf8.count
        // The buffer holds one byte per key, also when the key is the full-width mark itself (iPhone).
        appendToBuffer(Punctuation.storedKey(for: key), wholeSentence: wholeSentence, secure: secure)
        let punctPiece = Piece(
            start: prevEnd,
            end: buffer.utf8.count,
            text: punctText,
            language: punctLang,
            isTail: false,
            isPunctuation: true
        )
        fixed = pieces + [punctPiece]
        tail = []
        candidates = []
        selectedIndex = 0
        lastGenerated = nil
        chunkCache = nil
        cursor = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        endSelecting()
    }

    /// Spec 005: once the buffer is longer than `autoCommitAbove` keys, commit the leading
    /// complete segments, keeping at least `keepKeys` keys composing.
    /// Without this, inputs beyond Spec 001's 32-key cap decode to raw keys.
    /// Spec 036 Behavior 12 (OD8 A): locked segments are committed like the others, without learning.
    private func autoCommit() -> String? {
        let keys = buffer.utf8.count
        guard keys > Self.autoCommitAbove else { return nil }
        let leading = Array(pieces.prefix { !$0.isTail && $0.end <= keys - Self.keepKeys })
        guard let last = leading.last, maySend() else { return nil }
        let text = Self.join(leading).text
        draftRankings.clear()
        buffer = String(decoding: buffer.utf8.dropFirst(last.end), as: UTF8.self)
        segmentLocks = SegmentLocks()
        previousLanguage = last.language
        compositionPrecedingText = String((compositionPrecedingText + text).suffix(20))
        fixed = fixed.dropFirst(min(leading.count, fixed.count)).map { piece in
            var piece = piece
            piece.start -= last.end
            piece.end -= last.end
            return piece
        }
        wholeSentenceKeyFlags.removeFirst(last.end)
        refresh()
        return text
    }

    // MARK: - Spec 036 segments

    private var pieces: [Piece] { fixed + tail }
    /// Where the tail starts in the buffer.
    var tailStart: Int { fixed.last?.end ?? 0 }
    private var tailKeys: String { String(decoding: buffer.utf8.dropFirst(tailStart), as: UTF8.self) }
    /// The language before the tail: the last locked segment's, or the one before the buffer.
    private var tailLanguage: Language? { fixed.last?.language ?? previousLanguage }
    /// The preceding text immediately before the tail (including any locked segments).
    private var tailPrecedingText: String {
        fixed.isEmpty ? compositionPrecedingText : compositionPrecedingText + Self.join(fixed).text
    }
    /// The language of the end of what is shown (Spec 002: the selected candidate's).
    private var shownLanguage: Language? {
        candidates.indices.contains(selectedIndex) ? candidates[selectedIndex].language : fixed.last?.language ?? previousLanguage
    }

    /// Joins segment texts as `Candidate.Segment.join` does, with each segment's UTF-16 range.
    static func join(_ pieces: [Piece]) -> (text: String, ranges: [Range<Int>]) {
        var text = ""
        var ranges: [Range<Int>] = []
        var previous: Piece?
        for piece in pieces {
            if let previous, piece.hasSpace(after: previous) {
                text += " "
                ranges[ranges.count - 1] = ranges[ranges.count - 1].lowerBound..<text.utf16.count
            }
            let start = text.utf16.count
            text += piece.text
            ranges.append(start..<text.utf16.count)
            previous = piece
        }
        return (text, ranges)
    }

    /// The segments of a tail candidate. A candidate without segments (`.learned`, `.literal`,
    /// English, single words) is one segment over the whole tail.
    private func pieces(of candidate: Candidate, from start: Int? = nil) -> [Piece] {
        let base = start ?? tailStart, end = buffer.utf8.count
        let shown = displayText(candidate)
        var result: [Piece] = []
        var start = base
        for segment in candidate.segments {
            result.append(Piece(start: start, end: base + segment.end, text: segment.text, language: segment.language, isTail: segment.isTail))
            start = base + segment.end
        }
        if shown != candidate.text, let first = result.first {
            result[0] = Piece(start: first.start, end: first.end, text: first.text.prefix(1).uppercased() + first.text.dropFirst(),
                              language: first.language, isTail: first.isTail)
        }
        if result.isEmpty || result.last?.end != end || Self.join(result).text != shown {
            result = [Piece(start: base, end: end, text: shown, language: candidate.language, isTail: false)]
        }
        if spacesMixedText, base == tailStart, let word = fixed.last {
            var all = [word] + result
            setSpaceBefore(1, in: &all)
            result[0].spaceBefore = all[1].spaceBefore
        }
        return result
    }

    private func syncTail() {
        tail = candidates.indices.contains(selectedIndex) ? pieces(of: candidates[selectedIndex]) : []
    }

    /// Spec 036 Behavior 4 + cursor multi-segment phrases + AI-Native Beam-diff suggestions:
    /// 1. `#1`: segment's original/shown text (`spanCount = 1`) — Spec 036 invariant.
    /// 2. Learned / user multi-segment phrases (`spanCount = 2...4`, longest/score-first).
    /// 3. Multi-segment Beam & exact lexicon phrases (`spanCount = 2...4`, capped at 3 total multi-segment items).
    /// 4. Single-segment Beam contextual alternatives (`spanCount = 1`).
    /// 5. Single-segment `.learned` / `.user` candidates (`spanCount = 1`).
    /// 6. Single-segment `.lexicon` / decoder candidates (`spanCount = 1`), deduplicated without raw keys or tails.
    private func segmentChoices(_ index: Int) -> [SegmentChoice] {
        if index < fixed.count, let list = fixed[index].segmentChoices { return list }
        if index >= fixed.count, let list = tail[index - fixed.count].segmentChoices { return list }
        let all = pieces
        let piece = all[index]
        let rawKeys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
        let before = index == 0 ? previousLanguage : all[index - 1].language
        let piecePreceding = index == 0 ? compositionPrecedingText : (compositionPrecedingText + Self.join(Array(all[..<index])).text)
        let decoded = decoder.decode(rawKeys, previousLanguage: before, precedingText: piecePreceding).candidates
        let original = decoded.first { $0.text == piece.original }
            ?? Candidate(text: piece.original, language: piece.originalLanguage, edits: [], score: 0, source: .lexicon)
        var seen: Set<String> = [piece.original]
        var list: [SegmentChoice] = [
            SegmentChoice(candidate: original, spanCount: 1, originalSpanText: piece.original)
        ]
        // TB21/TB24: when this segment is the whole composition, `Tab` uses the same source as `↓`:
        // the whole-buffer list (Key2Text Beam rows and the verbatim literal included), in `↓`
        // order, without the Spec 052 Zhuyin literal. Nothing is filtered by script or shape.
        if all.count == 1, fixed.isEmpty, !piece.isTail, !piece.isPunctuation,
           piece.start == 0, piece.end == buffer.utf8.count {
            for candidate in candidates where candidate.source != .zhuyin {
                if seen.insert(candidate.text).inserted {
                    list.append(SegmentChoice(candidate: candidate, spanCount: 1, originalSpanText: piece.original))
                }
            }
        }

        // Feature 2: multi-segment phrase candidates (span 2...4 consecutive non-punctuation Chinese segments).
        if piece.language == .zh, !piece.isPunctuation, !piece.isTail {
            var learnedMulti: [(choice: SegmentChoice, span: Int, score: Double)] = []
            var otherMulti: [(choice: SegmentChoice, isBeam: Bool, rank: Int, span: Int, score: Double)] = []
            let maxSpan = min(4, all.count - index)
            if maxSpan >= 2 {
                for span in 2...maxSpan {
                    let spanSlice = all[index..<(index + span)]
                    guard spanSlice.allSatisfy({ $0.language == .zh && !$0.isPunctuation && !$0.isTail }) else { break }
                    let currentSpanText = spanSlice.map(\.text).joined()
                    let originalSpanText = spanSlice.map(\.original).joined()
                    let spanKeys = spanSlice.map { p in
                        Self.normalizedZhuyinKeys(String(decoding: buffer.utf8.dropFirst(p.start).prefix(p.end - p.start), as: UTF8.self))
                    }.joined()
                    guard !spanKeys.isEmpty, spanKeys.utf8.count <= Self.decoderMaxKeys else { continue }

                    if let learned = decoder.learnedMatch(for: spanKeys, precedingText: piecePreceding),
                       learned.language == .zh, learned.text != currentSpanText, learned.text.count >= 2 {
                        let cand = Candidate(
                            text: learned.text,
                            language: .zh,
                            edits: [],
                            score: 1_000,
                            source: .learned,
                            segments: [.init(text: learned.text, language: .zh, isTail: false, end: spanKeys.utf8.count)]
                        )
                        learnedMulti.append((
                            SegmentChoice(candidate: cand, spanCount: span, originalSpanText: originalSpanText),
                            span,
                            1_000
                        ))
                    }

                    let exactEntries = decoder.exactChineseEntries(forKeys: spanKeys, limit: 6)
                    for entry in exactEntries where entry.text != currentSpanText && entry.text.count == currentSpanText.count {
                        let sc = SegmentChoice(candidate: entry, spanCount: span, originalSpanText: originalSpanText)
                        if entry.source == .user {
                            learnedMulti.append((sc, span, entry.score))
                        } else {
                            otherMulti.append((sc, false, Int.max, span, entry.score))
                        }
                    }

                    for mBeam in piece.multiBeamAlternatives where mBeam.spanCount == span && mBeam.text != currentSpanText {
                        let cand = Candidate(
                            text: mBeam.text,
                            language: Self.inferredLanguage(for: mBeam.text),
                            edits: [],
                            score: 0,
                            source: .generated
                        )
                        otherMulti.append((
                            SegmentChoice(candidate: cand, spanCount: span, originalSpanText: originalSpanText),
                            true,
                            mBeam.minRank,
                            span,
                            0
                        ))
                    }
                }
            }

            learnedMulti.sort { ($0.span, $0.score) > ($1.span, $1.score) }
            otherMulti.sort { lhs, rhs in
                if lhs.isBeam != rhs.isBeam { return lhs.isBeam }
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                if lhs.span != rhs.span { return lhs.span > rhs.span }
                return lhs.score > rhs.score
            }
            var multiAdded = 0
            let multiCap = 3
            for item in learnedMulti where multiAdded < multiCap {
                if seen.insert(item.choice.candidate.text).inserted {
                    list.append(item.choice)
                    multiAdded += 1
                }
            }
            for item in otherMulti where multiAdded < multiCap {
                if seen.insert(item.choice.candidate.text).inserted {
                    list.append(item.choice)
                    multiAdded += 1
                }
            }
        }

        for alt in piece.beamAlternatives {
            guard seen.insert(alt).inserted else { continue }
            let cand: Candidate
            if let existing = decoded.first(where: { $0.text == alt }) {
                cand = existing
            } else {
                cand = Candidate(text: alt, language: Self.inferredLanguage(for: alt), edits: [], score: 0, source: .generated)
            }
            list.append(SegmentChoice(candidate: cand, spanCount: 1, originalSpanText: piece.original))
        }
        for candidate in decoded where candidate.source == .learned || candidate.source == .user {
            if seen.insert(candidate.text).inserted {
                list.append(SegmentChoice(candidate: candidate, spanCount: 1, originalSpanText: piece.original))
            }
        }
        let normalizedPieceKeys = Self.normalizedZhuyinKeys(rawKeys)
        if piece.language == .zh, !piece.isPunctuation, !piece.isTail,
           decoder.isSingleZhuyinSyllable(normalizedPieceKeys) {
            for entry in decoder.exactChineseEntries(forKeys: normalizedPieceKeys, limit: .max) {
                if seen.insert(entry.text).inserted {
                    list.append(SegmentChoice(candidate: entry, spanCount: 1, originalSpanText: piece.original))
                }
            }
        }
        for candidate in decoded where candidate.source != .literal && candidate.source != .partial {
            if seen.insert(candidate.text).inserted {
                list.append(SegmentChoice(candidate: candidate, spanCount: 1, originalSpanText: piece.original))
            }
        }
        // Item #179: the same `#4` verbatim fallback as `withAmbiguousVerbatimFallback`, so `Tab`
        // and `←` on a segment typed as `npm` offer `npm` just like `↓` does on the whole tail.
        // `#1` stays the segment's own text (Spec 036), so a learned `npm` already sits there.
        // A segment's keys may carry the separating Space (`npm ` in `先跑 npm 安裝`); it is trimmed.
        // Keys with an inner Space (`2. g4` for 都是) are Zhuyin tone-1 syllables, never a list
        // prefix inside a segment, so they get no fallback.
        let verbatimKeys = rawKeys.trimmingCharacters(in: .whitespaces)
        if !isEnglishMode, !piece.isPunctuation, !piece.isTail, !verbatimKeys.isEmpty,
           !verbatimKeys.contains(" "),
           !PureDigitVerbatimGuard.isProtected(rawKeys), !PureDigitVerbatimGuard.isProtected(verbatimKeys),
           !decoder.isSingleZhuyinSyllable(normalizedPieceKeys, includePersonal: false),
           !decoder.isSingleZhuyinSyllable(Self.normalizedZhuyinKeys(verbatimKeys), includePersonal: false),
           let fallback = ambiguousVerbatimCandidate(for: verbatimKeys, list: decoded),
           !list.prefix(4).contains(where: { $0.candidate.text == fallback.text }) {
            list.removeAll { $0.candidate.text == fallback.text }
            list.insert(SegmentChoice(candidate: fallback, spanCount: 1, originalSpanText: piece.original),
                        at: min(3, list.count))
        }
        if index < fixed.count { fixed[index].segmentChoices = list } else { tail[index - fixed.count].segmentChoices = list }
        return list
    }

    @discardableResult
    private func beginSegmentSelecting(at index: Int) -> SelectingSnapshot {
        if let existing = selectingSnapshot, existing.cursor == index {
            return existing
        }
        let list = segmentChoices(index)
        let text = pieces[index].text
        let initial = list.firstIndex { $0.candidate.text == text } ?? 0
        let snap = SelectingSnapshot(
            fixed: fixed,
            tail: tail,
            candidates: candidates,
            selectedIndex: selectedIndex,
            cursor: index,
            choices: list,
            choiceIndex: initial
        )
        selectingSnapshot = snap
        return snap
    }

    private func stepSegmentChoice(at index: Int, delta: Int, wrap: Bool) {
        var snap = beginSegmentSelecting(at: index)
        guard !snap.choices.isEmpty else { return }
        let next: Int
        if wrap {
            next = (snap.choiceIndex + delta + snap.choices.count) % snap.choices.count
        } else {
            next = min(max(snap.choiceIndex + delta, 0), snap.choices.count - 1)
        }
        snap.choiceIndex = next
        selectingSnapshot = snap
        applySegmentChoice(at: index, choice: snap.choices[next], from: snap)
        isSelecting = true
    }

    private func confirmSegmentChoice(at index: Int, choiceIndex: Int) {
        let activeSnap = (selectingSnapshot?.cursor == index) ? selectingSnapshot : nil
        let list = activeSnap?.choices ?? segmentChoices(index)
        guard list.indices.contains(choiceIndex) else { return }
        let choice = list[choiceIndex]
        applySegmentChoice(at: index, choice: choice, from: activeSnap)
        if choice.spanCount > 1 {
            adjustIndicesForMergedSpan(at: index, absorbedCount: choice.spanCount - 1)
            invalidateNearbySegmentChoices(around: index, includeSelf: true)
        } else {
            invalidateNearbySegmentChoices(around: index, includeSelf: false)
        }
        pickAwaitsPin = true
        endSelecting()
    }

    private func commitActiveSelectionMergeIfNeeded() {
        guard let cursor, let snap = selectingSnapshot, snap.cursor == cursor,
              snap.choices.indices.contains(snap.choiceIndex) else { return }
        let choice = snap.choices[snap.choiceIndex]
        if choice.spanCount > 1 {
            adjustIndicesForMergedSpan(at: cursor, absorbedCount: choice.spanCount - 1)
            invalidateNearbySegmentChoices(around: cursor, includeSelf: true)
            pickAwaitsPin = true
        } else if choice.candidate.text != (snap.fixed + snap.tail)[cursor].text {
            invalidateNearbySegmentChoices(around: cursor, includeSelf: false)
            pickAwaitsPin = true
        }
    }

    private func adjustIndicesForMergedSpan(at index: Int, absorbedCount: Int) {
        guard absorbedCount > 0 else { return }
        let absorbedRange = (index + 1)...(index + absorbedCount)
        visitedUncertainSegments = Set(visitedUncertainSegments.compactMap { i in
            if absorbedRange.contains(i) { return nil }
            return i > index + absorbedCount ? i - absorbedCount : i
        })
        editJumpHistory = editJumpHistory.compactMap { i in
            if absorbedRange.contains(i) { return nil }
            return i > index + absorbedCount ? i - absorbedCount : i
        }
    }

    private func invalidateNearbySegmentChoices(around index: Int, includeSelf: Bool) {
        let low = max(0, index - 3)
        let high = min(pieces.count - 1, includeSelf ? index : index - 1)
        guard low <= high else { return }
        for i in low...high {
            if i < fixed.count {
                fixed[i].segmentChoices = nil
            } else {
                tail[i - fixed.count].segmentChoices = nil
            }
        }
    }

    private func applySegmentChoice(at index: Int, choice: SegmentChoice, from snapshot: SelectingSnapshot?) {
        if let snap = snapshot {
            fixed = snap.fixed
            tail = snap.tail
            candidates = snap.candidates
            selectedIndex = snap.selectedIndex
        }
        var all = pieces
        guard all.indices.contains(index) else { return }
        let span = max(1, min(choice.spanCount, all.count - index))
        if span == 1 {
            setText(index, choice.candidate.text, language: choice.candidate.language)
            return
        }
        let first = all[index]
        let last = all[index + span - 1]
        var merged = Piece(
            start: first.start,
            end: last.end,
            text: choice.candidate.text,
            original: choice.originalSpanText,
            language: choice.candidate.language,
            isTail: false,
            isPunctuation: false
        )
        merged.ownsSpaceAfter = last.ownsSpaceAfter
        all.replaceSubrange(index..<(index + span), with: [merged])
        setSpaceBefore(index, in: &all)
        let count = all.lastIndex(where: \.isFixedBoundary).map { $0 + 1 } ?? 0
        fixed = Array(all[..<count])
        if !tailIsConvertible { lastGenerated = nil }
        rebuildTail(Array(all[count...]))
    }

    /// Changes one segment's text, then moves the tail boundary to just after the last locked segment
    /// (Spec 036 Behavior 1, 5).
    private func setText(_ index: Int, _ text: String, language: Language? = nil) {
        let isNew = pieces[index].text != text
        if index < fixed.count {
            fixed[index].text = text
            fixed[index].language = language ?? (text == fixed[index].original ? fixed[index].originalLanguage : fixed[index].language)
        } else {
            let i = index - fixed.count
            tail[i].text = text
            tail[i].language = language ?? (text == tail[i].original ? tail[i].originalLanguage : tail[i].language)
        }
        var all = pieces
        if isNew {
            all[index].addedSpaces = []
            // Else `ignoresOwnedSpace` tells it, and the space counts again when the old word comes back.
            if spacesMixedText, !spacesEditedText, Key2TextOutputFilter.isEnglishWord(text) { all[index].ownsSpaceAfter = false }
            setSpaceBefore(index, in: &all)
            if index < fixed.count { fixed[index] = all[index] } else { tail[index - fixed.count] = all[index] }
        }
        let count = all.lastIndex(where: \.isFixedBoundary).map { $0 + 1 } ?? 0
        guard count != fixed.count else { return }
        fixed = Array(all[..<count])
        if !tailIsConvertible { lastGenerated = nil }
        rebuildTail(Array(all[count...]))
    }

    /// Spec 036 Behavior 1: after the tail boundary moves, the tail list is the tail's shown text
    /// first, then the candidates of the tail's keys. The shown text stays selected, so nothing changes on screen.
    private func rebuildTail(_ rest: [Piece]) {
        selectedIndex = 0
        let keys = tailKeys
        guard !keys.isEmpty, !rest.isEmpty else {
            candidates = []
            tail = []
            return
        }
        let decoded = decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates
        let text = Self.join(rest).text
        let match = decoded.first { $0.text == text }
        let segments = rest.map { Candidate.Segment(text: $0.text, language: $0.language, isTail: $0.isTail, end: $0.end - tailStart) }
        let shown = Candidate(text: text, language: match?.language ?? rest.last { !$0.isTail }?.language ?? .zh,
                              edits: match?.edits ?? [], score: match?.score ?? decoded.first?.score ?? 0,
                              source: match?.source ?? (rest.contains(where: \.isTail) ? .partial : .lexicon), segments: segments)
        candidates = [shown] + decoded.filter { $0.text != text }
        tail = rest
    }

    private func recordJumpHistory(_ index: Int) {
        if editJumpHistory.last != index {
            editJumpHistory.append(index)
        }
    }

    private func endSelecting() {
        isSelecting = false
        selectingSnapshot = nil
        selectingFromIndex = nil
    }

    private func pageCandidates(delta: Int) {
        let list = currentList
        guard !list.isEmpty else { return }
        let targetPageStart = pageStart + delta
        guard list.indices.contains(targetPageStart) else { return }
        if let cursor {
            var snap = beginSegmentSelecting(at: cursor)
            guard snap.choices.indices.contains(targetPageStart) else { return }
            snap.choiceIndex = targetPageStart
            selectingSnapshot = snap
            applySegmentChoice(at: cursor, choice: snap.choices[targetPageStart], from: snap)
            isSelecting = true
        } else {
            if !isSelecting { selectingFromIndex = selectedIndex }
            selectedIndex = targetPageStart
            syncTail()
            isSelecting = true
        }
    }

    /// Prepares `tail` for segment review (`Tab`, `←`, or non-committing punctuation): captures
    /// Key2Text Beam candidates before mutating `tail`, splits any monolithic `.generated`/`.partial`
    /// clause into editable segments, and attaches per-segment Beam-diff contextual alternatives.
    ///
    /// TB23: with `perCharacter` (only the open-list `←`/`→` walk passes it), every unlocked
    /// multi-character Chinese piece is then split into single-syllable pieces when its keys align
    /// 1:1 with its characters. `Tab`, the closed-list `←`, punctuation and the iOS panel keep
    /// word-level pieces (TB21, word-level learning).
    /// The Key2Text model answered for the current tail (the shown sentence is a model sentence,
    /// even when its text equals a lexicon reading).
    private var hasModelReplyForTail: Bool {
        tailIsConvertible && lastGenerated?.fixedCount == fixed.count && lastGenerated?.tailKeys == tailKeys
    }

    /// Splits the shown sentence for review; the shown text never changes (Spec 036 Behavior 2).
    private func prepareSegmentsForReview(perCharacter: Bool = false) {
        let beamTexts = hasModelReplyForTail
            ? (lastGenerated?.texts ?? [])
            : []
        splitKeepingText {
            splitChunkedFallbackPrefixForReview()
            splitMonolithicTailIfNeeded()
            if perCharacter { splitMultiCharacterTailPieces() }
        }
        if !beamTexts.isEmpty {
            attachBeamAlternatives(from: beamTexts)
        }
    }

    /// Spec 036 Behavior 2: the one check for every split (cursor keys, `Tab`, punctuation, the iPhone draft
    /// rail and segment panel). A split that would change the text on screen is undone.
    private func splitKeepingText(_ split: () -> Void) {
        let shown = markedText, savedFixed = fixed, savedTail = tail
        split()
        if markedText != shown {
            fixed = savedFixed
            tail = savedTail
        }
    }

    /// Spec 051 Behavior 1: a read-only view of the shown segments for the iOS segment-tap panel.
    /// Splits a monolithic Key2Text clause the same way `Tab` review does, reads the pieces, then
    /// restores `tail`, so the session and `markedText` are unchanged. Nil while retyping, under
    /// Secure Input, or without a composition.
    public func segmentEditSnapshot() -> SegmentEditSnapshot? {
        guard !buffer.isEmpty, retype == nil, !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        let shown = markedText
        let savedTail = tail
        let savedFixed = fixed
        defer {
            tail = savedTail
            fixed = savedFixed
        }
        if cursor == nil, !isSelecting { prepareSegmentsForReview() }
        // The panel spaces its segments like `join` and cannot tell 我要2026 from 我要 2026: it gets that unsplit.
        if tail.contains(where: \.ownsSpaceAfter) { tail = savedTail }
        let bytes = Array(buffer.utf8)
        let pieces = displayPieces.map { piece -> SegmentEditPiece in
            let lo = min(max(piece.start, 0), bytes.count)
            let hi = min(max(piece.end, lo), bytes.count)
            return SegmentEditPiece(
                text: piece.text,
                keys: String(decoding: bytes[lo..<hi], as: UTF8.self),
                language: piece.language,
                isPunctuation: piece.isPunctuation,
                isTail: piece.isTail,
                beamAlternatives: piece.beamAlternatives,
                spaceBefore: spacesEditedText ? piece.spaceBefore : nil
            )
        }
        // Spec 052 Behavior 5: the literal Zhuyin candidate is not a sentence alternative.
        let zhuyin = Set(currentList.filter { $0.source == .zhuyin }.map(\.text))
        return SegmentEditSnapshot(text: shown, pieces: pieces,
                                   sentenceAlternatives: currentDisplayCandidates.filter { !zhuyin.contains($0) })
    }

    /// Spec 051 Behavior 7: ends the composition with text the user edited in the segment panel.
    /// Never learns (the edit is not a candidate choice); returns `text` for the bridge to insert.
    public func finishWithEditedText(_ text: String) -> String {
        draftRevision &+= 1
        if !text.isEmpty { previousLanguage = Self.inferredLanguage(for: text) }
        clear()
        return text
    }

    // MARK: - Spec 057: iOS 1.1 draft rail (the one writable draft)

    /// Spec 057 Behavior 4: the state one inline edit replaced, valid only at `revision`.
    private struct InlineUndoSnapshot {
        let revision: Int
        let buffer: String
        let wholeSentenceKeyFlags: [Bool]
        let fixed: [Piece]
        let tail: [Piece]
        let candidates: [Candidate]
        let selectedIndex: Int
        let lastGenerated: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)?
        let locks: SegmentLocks
        let alternatives: RestAlternatives?
        /// `pickAwaitsPin` at that time.
        let awaitsPin: Bool
        /// Spec 043 KX61: the deletion state that belongs to `tail`.
        var alignments: [TailKeyAlignment] = []
        var backspaceLocked = false
        /// Spec 068 NR7: the touch of every key of `buffer`, when the edit changed keys.
        var touches: [Key2TextSoftKey]?

        func with(revision: Int? = nil, locks: SegmentLocks? = nil) -> InlineUndoSnapshot {
            InlineUndoSnapshot(revision: revision ?? self.revision, buffer: buffer, wholeSentenceKeyFlags: wholeSentenceKeyFlags,
                               fixed: fixed, tail: tail, candidates: candidates, selectedIndex: selectedIndex,
                               lastGenerated: lastGenerated, locks: locks ?? self.locks, alternatives: alternatives,
                               awaitsPin: awaitsPin, alignments: alignments, backspaceLocked: backspaceLocked, touches: touches)
        }

        var withoutOlderLocks: InlineUndoSnapshot {
            var flags = locks
            flags.stack = []
            return with(locks: flags)
        }
    }

    /// Spec 062 LK1/LK3, Spec 069 SH16: one step, a lock on the rail or a pick with the trial on, as the draft right
    /// before it and right after it. Their `locks` leave out the older steps: the stack holds them already (SP16).
    /// The locked text itself is ordinary pinned pieces in `fixed`.
    private struct SegmentLock {
        let before: InlineUndoSnapshot
        /// With the right side as it was decoded again after a pick (LK7). Taken again by a punctuation mark at the
        /// same keys (Spec 036 Behavior 17).
        var after: InlineUndoSnapshot
        /// The first character or word of the draft it covers.
        let place: Int
        let isPick: Bool
        var confirmsPrefix = false
        var retainsEditedSuffix = false
    }

    private struct SegmentLocks {
        /// The steps Backspace can still take back, oldest first. The oldest goes when there are too many.
        var stack: [SegmentLock] = []
        /// LK2: the rest is decoded with the fixed text forced as the start of the sentence.
        var forcesPrefix = false
        /// Spec 068 Behavior 9: the last edit picked a near reading, so Backspace decodes the rest again.
        var lastEditIsNearPick = false
        /// The leading grains actually locked by tapping words on the prefix rail.
        var leadingPrefixCount = 0
        var showsOnlyLeadingPrefix = false
        var justConfirmed = false

        mutating func keepPrefixStepsAfterCorrection() {
            stack.removeAll { !$0.confirmsPrefix }
            for i in stack.indices { stack[i].retainsEditedSuffix = true }
            justConfirmed = false
        }

        mutating func extendLeadingPrefix(from start: Int, count: Int) {
            if start == leadingPrefixCount { leadingPrefixCount += count }
        }

        mutating func push(_ step: SegmentLock) {
            stack.append(step)
            if stack.count > CompositionSession.maxSegmentLocks { stack.removeFirst() }
        }
    }

    /// Spec 057 Behavior 2: counts every change to the composition (keys, selections, model
    /// results, inline edits, undo). A target or a model request from another revision is stale.
    public private(set) var draftRevision = 0
    private var inlineUndo: InlineUndoSnapshot?
    /// The split `inlineDraft()` computed, valid only at that revision.
    private var inlineSplitCache: (revision: Int, fixed: [Piece], tail: [Piece])?

    public var canUndoInlineEdit: Bool { inlineUndo?.revision == draftRevision }

    private var segmentLocks = SegmentLocks()
    /// Spec 062 LK6: a part of this draft was locked, or picked with the trial on; stays true after
    /// Backspace, an edit or an undo took that back.
    private var draftStaysWhole = false
    /// Spec 062 SP16, Spec 069 SH16: how many steps Backspace can take back. One more drops the oldest.
    public static let maxSegmentLocks = 64
    private var segmentRestCache: (revision: Int, rest: SegmentRest?)?
    /// Spec 069 SH18: the other results of the last recompute (LK7) for the part from `start` on. A part of the draft:
    /// every step and the undo keep their own. They fit only the keys and the text they were made for.
    private struct RestAlternatives {
        let buffer: String
        let shown: String
        let start: Int
        let texts: [String]
    }
    private var restAlternatives: RestAlternatives?
    private var segmentPrefixCache: (revision: Int, all: [SegmentPrefixCandidate], first: SegmentFirstCharacter?)?

    /// Spec 057 Behavior 1: the draft as grains, read-only. Nil while retyping, under Secure Input,
    /// or without a composition. The session is unchanged.
    public func inlineDraft() -> InlineDraft? {
        guard !buffer.isEmpty, retype == nil, !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        let savedFixed = fixed, savedTail = tail
        defer { fixed = savedFixed; tail = savedTail }
        splitForInlineGrains()
        // The split costs a decode on a long Key2Text tail; the edit that follows reuses it.
        inlineSplitCache = (draftRevision, fixed, tail)
        return makeInlineDraft()
    }

    /// Spec 057 Behavior 2–4: the single write-back entry of the draft rail. Checks the revision,
    /// the grain's text, piece and keys, and Secure Input; `.stale` / `.invalid` change nothing.
    /// A replace or delete pins every shown piece (no tail re-guess), changes only the target grain
    /// (Spec 061 PK1), bumps the revision and keeps a one-step undo.
    /// `staysWhole` (the 「分段上字」 trial, Spec 062 LK6): from now on this draft is never sent in parts.
    @discardableResult
    public func applyInlineEdit(_ target: InlineEditTarget, _ operation: InlineEditOperation,
                                staysWhole: Bool = false) -> InlineEditResult {
        edit(target, operation, near: nil, staysWhole: staysWhole)
    }

    private func edit(_ target: InlineEditTarget, _ operation: InlineEditOperation, near: NearPick?,
                      staysWhole: Bool, prefixCount: Int = 0) -> InlineEditResult {
        guard target.revision == draftRevision, !buffer.isEmpty, retype == nil else { return .stale }
        guard !isSecureInput(), !bufferTaintedBySecureInput else { return .invalid }
        guard target.grainIndex >= confirmedDraftPrefixCount else { return .invalid }
        guard target.grain.isEditable else { return .invalid }
        if case let .replace(text) = operation, text.trimmingCharacters(in: .whitespaces).isEmpty { return .invalid }
        if case let .replaceRun(texts) = operation, texts.isEmpty { return .invalid }
        var before = currentInlineUndo()
        if let cache = inlineSplitCache, cache.revision == draftRevision {
            fixed = cache.fixed
            tail = cache.tail
        } else {
            splitForInlineGrains()
        }
        guard let draft = makeInlineDraft(), draft.text == Self.join(before.fixed + before.tail).text,
              draft.grains.indices.contains(target.grainIndex), draft.grains[target.grainIndex] == target.grain else {
            restoreInline(before)
            return .stale
        }
        let grain = target.grain
        // Spec 043 KX61: a grain that shares its piece has no keys of its own. Its text is never deleted without them:
        // both delete entries refuse before anything changed.
        if case .delete = operation, pieces.indices.contains(grain.pieceIndex),
           Self.trimOuterSpaces(pieces[grain.pieceIndex].text) != grain.text {
            fixed = before.fixed
            tail = before.tail
            return .invalid
        }
        pinAllShownPieces(keepsUnfinished: staysWhole && !grain.isUnfinished && draft.grains.last?.isUnfinished == true)
        var pickEnd: Int?
        var pickPiece = grain.pieceIndex
        var newTouches: DraftTouches?
        var all = pieces
        guard all.indices.contains(grain.pieceIndex) else {
            restoreInline(before)
            return .stale
        }
        switch operation {
        case let .replace(text) where near != nil:
            guard let near, let picked = writeNearPick(text, near, over: grain, in: &all, touches: &newTouches) else {
                restoreInline(before)
                return .stale
            }
            (pickPiece, pickEnd) = picked
            if newTouches != nil { before.touches = near.touches ?? before.buffer.map { .oneHot($0) } }
            adoptInlinePieces(all)
            segmentLocks.forcesPrefix = true
        case let .replace(text):
            let range = grain.characterOffset..<(grain.characterOffset + grain.text.count)
            guard let end = replaceCharacters(range, of: grain.pieceIndex, with: text, in: &all) else {
                restoreInline(before)
                return .stale
            }
            pickEnd = end
            adoptInlinePieces(all)
        case let .replaceRun(texts):
            guard let picked = writeRun(texts, from: target.grainIndex, of: draft.grains, in: &all) else {
                restoreInline(before)
                return .stale
            }
            (pickPiece, pickEnd) = picked
            adoptInlinePieces(all)
            segmentLocks.forcesPrefix = true
        case .delete:
            removePieceAndKeys(&all, at: grain.pieceIndex)
            adoptInlinePieces(all)
            if target.grainIndex < segmentLocks.leadingPrefixCount { segmentLocks.leadingPrefixCount -= 1 }
        }
        draftRevision &+= 1
        inlineUndo = before.with(revision: draftRevision)
        editedTouches = newTouches.map { (draftRevision, $0) }
        lastPick = pickEnd.map { (draftRevision, pickPiece, $0) }
        if staysWhole { draftStaysWhole = true }
        segmentLocks.lastEditIsNearPick = near != nil
        if prefixCount > 0 { segmentLocks.extendLeadingPrefix(from: target.grainIndex, count: prefixCount) }
        if staysWhole, pickEnd != nil {
            let confirmsPrefix = prefixCount > 0 && segmentLocks.leadingPrefixCount > before.locks.leadingPrefixCount
            if usesConfirmedDraftRail { segmentLocks.justConfirmed = confirmsPrefix }
            segmentLocks.push(SegmentLock(before: before.withoutOlderLocks, after: currentInlineUndo().withoutOlderLocks,
                                          place: target.grainIndex, isPick: true, confirmsPrefix: confirmsPrefix))
        } else {
            // Spec 062 LK4: the edit pins the whole draft; Backspace deletes keys again and never takes the edit back.
            segmentLocks.stack = []
        }
        if pieces.isEmpty {
            clear()
            return .applied(InlineDraft(revision: draftRevision, text: "", grains: [], canUndo: false))
        }
        return .applied(makeInlineDraft() ?? InlineDraft(revision: draftRevision, text: markedText, grains: [], canUndo: true))
    }

    /// Confidence scores per grain, shared with Spec 062 segmented commit to offer a safe cut
    /// before the least certain grain (not spacebar flick).
    public func spacebarGrainScores(from results: [Key2TextCandidate], forKeys keys: String) -> [SpacebarConfidence.GrainScore] {
        guard let generated = lastGenerated, generated.tailKeys == keys, tailKeys == keys,
              generated.fixedCount == fixed.count else { return [] }
        return spacebarGrainScores(from: results, matching: Self.join(tail).text.filter { !$0.isWhitespace })
    }

    /// A validated forced-prefix result supplies margins only for the text after the prefix.
    public func spacebarGrainScores(from results: [Key2TextCandidate], after prefix: String) -> [SpacebarConfidence.GrainScore] {
        let prefixText = prefix.filter { !$0.isWhitespace }
        let shown = markedText.filter { !$0.isWhitespace }
        guard shown.hasPrefix(prefixText) else { return [] }
        return spacebarGrainScores(from: results, matching: String(shown.dropFirst(prefixText.count)))
    }

    private func spacebarGrainScores(from results: [Key2TextCandidate], matching shownTail: String) -> [SpacebarConfidence.GrainScore] {
        guard !shownTail.isEmpty, let draft = inlineDraft() else { return [] }
        let scored = results.filter { $0.characterMargins.count == shownTail.count }
        if let match = scored.first(where: { $0.text.filter { !$0.isWhitespace } == shownTail }) {
            return SpacebarConfidence.rankedGrains(in: draft, tailMargins: match.characterMargins)
        }
        // The best model answer is not always the visible rule-engine text. Its margins still
        // apply when the reading boundaries and grain kinds agree.
        guard usesConfirmedDraftRail else { return [] }
        var remaining = shownTail.count
        let suffix = Array(draft.grains.reversed().prefix { grain in
            guard remaining > 0 else { return false }
            remaining -= grain.text.filter { !$0.isWhitespace }.count
            return true
        }.reversed())
        guard remaining == 0, let first = suffix.first, first.characterOffset == 0,
              !suffix.contains(where: \.isPunctuation),
              let visible = alignedGrains(suffix, from: first.keyRange.lowerBound),
              visible.allSatisfy({ !$0.keys.isEmpty }),
              let match = scored.first(where: { answer in
            let grains = inlineGrains(from: [Piece(start: 0, end: 0, text: answer.text, language: .zh, isTail: false)],
                                     keyBase: 0, pieceBase: 0)
            guard grains.count == visible.count, !grains.contains(where: \.isPunctuation),
                  let resolved = alignedGrains(grains, from: first.keyRange.lowerBound) else { return false }
            return zip(resolved, visible).allSatisfy { new, old in
                !new.keys.isEmpty && new.keyRange == old.keyRange && new.isEnglish == old.isEnglish
            }
        }) else { return [] }
        return SpacebarConfidence.rankedGrains(in: draft, tailMargins: match.characterMargins)
    }

    // MARK: - Spec 068: near readings

    /// The touches of `draftTouches.keys` after a pick changed keys, or its undo. The keyboard gives them to
    /// `SpatialTouchBuffer.adopt` right after `applyNearReading` and `undoInlineEdit`. They belong to that edit (and
    /// its `applyInlineRecompute`) only: nil after any other change, also when the same keys are typed again,
    /// after an edit that kept the keys, and under Secure Input.
    public var draftTouches: DraftTouches? {
        guard let edited = editedTouches, edited.revision == draftRevision,
              !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        return edited.touches
    }
    private var editedTouches: (revision: Int, touches: DraftTouches)?

    /// Where the picked character's keys are, and what to type there instead (nil: they stay).
    private struct NearPick {
        let range: Range<Int>
        let keys: String?
        let touches: [Key2TextSoftKey]?
    }

    /// NR2: what is known about the character the user opened: its own keys and the sentence the model reads.
    /// `touches`: the touch of every key of `buffer`. Changes nothing. Nil when the target is stale, under
    /// Secure Input, or when the keys of this part of the draft cannot be told apart at all.
    public func nearReadingRequest(for target: InlineEditTarget, touches: [Key2TextSoftKey]? = nil) -> NearReadingRequest? {
        guard target.revision == draftRevision, target.grain.isEditable, let grains = inlineDraft()?.grains,
              grains.indices.contains(target.grainIndex), grains[target.grainIndex] == target.grain else { return nil }
        guard let (range, isCertain) = keyRange(of: target.grainIndex, in: grains), !range.isEmpty else { return nil }
        let touches = touches?.count == buffer.utf8.count ? touches : nil
        let bytes = Array(buffer.utf8)
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        // The model reads one clause: up to the punctuation keys on both sides.
        func isBoundary(_ grain: InlineDraftGrain) -> Bool { grain.isPunctuation && !grain.keys.isEmpty }
        let first = grains[..<target.grainIndex].lastIndex(where: isBoundary).map { $0 + 1 } ?? 0
        let start = first == 0 ? 0 : grains[first - 1].keyRange.upperBound
        let end = grains[target.grainIndex...].first(where: isBoundary)?.keyRange.lowerBound ?? bytes.count
        var prefix = grains[first ..< target.grainIndex].map { $0.text + $0.separatorAfter }.joined()
        while let last = prefix.last, last.isWhitespace { prefix.removeLast() }
        let typed = touches.map { Array($0[range]) } ?? text(range).map { .oneHot($0) }
        return NearReadingRequest(
            model: end - start > SegmentForcedDecodeRequest.maxKeys ? nil
                : NearReadingModelInput(keys: text(start ..< end), softKeys: touches.map { Array($0[start ..< end]) }, prefix: prefix),
            typedKeys: text(range), typed: typed, shown: target.grain.text, keysAreCertain: isCertain, target: target, range: range,
            modelRange: range.lowerBound - start ..< range.upperBound - start, touches: touches)
    }

    /// The keys of grain `index`: its own, or its share of the piece it is in (Spec 062 SP13).
    private func keyRange(of index: Int, in grains: [InlineDraftGrain]) -> (Range<Int>, isCertain: Bool)? {
        let grain = grains[index]
        guard grain.keys.isEmpty else { return (grain.keyRange, true) }
        let mates = grains.indices.filter { grains[$0].pieceIndex == grain.pieceIndex }
        let tokens = mates.map { i in
            let isEnglish = grains[i].text.allSatisfy(\.isASCII)
            return SegmentKeyAligner.Token(
                spellings: isEnglish ? [Array(grains[i].text.utf8)]
                    : (grains[i].text.first.map { decoder.zhuyinReadings(of: $0) } ?? []).map { Array($0.utf8) },
                isEnglish: isEnglish)
        }
        let keys = Array(Array(buffer.utf8)[grain.keyRange])
        guard let at = mates.firstIndex(of: index), let spans = SegmentKeyAligner.align(tokens, keys: keys) else { return nil }
        let base = grain.keyRange.lowerBound
        return (base + spans[at].range.lowerBound ..< base + spans[at].range.upperBound,
                spans[at].endIsCertain && (at == 0 || spans[at - 1].endIsCertain))
    }

    /// NR5/NR6: writes one picked character (`NearCharacter`) over the character `request` was made for, in one
    /// edit: the text, its keys when `keys` is given, and its place among the user's choices. Nothing before
    /// or after it changes. One undo takes all of it back.
    @discardableResult
    public func applyNearReading(_ pick: NearCharacter, for request: NearReadingRequest, staysWhole: Bool = false) -> InlineEditResult {
        edit(request.target, .replace(pick.text), near: NearPick(range: request.range, keys: pick.keys, touches: request.touches),
             staysWhole: staysWhole)
    }

    /// Writes the pick as a piece of its own, with exactly its keys, between the rest of the piece it was in.
    /// So Backspace takes back the keys after it and never the pick (NR8). When the parts would be spaced
    /// differently than before, the piece stays in one part. Returns the piece of the pick and where the pick ends in it.
    /// `touches`: set when the keys changed.
    private func writeNearPick(_ text: String, _ near: NearPick, over grain: InlineDraftGrain, in all: inout [Piece],
                               touches: inout DraftTouches?) -> (Int, Int)? {
        let index = grain.pieceIndex, piece = all[index], chars = Array(piece.text)
        let new = Array(text.trimmingCharacters(in: .whitespaces))
        let from = grain.characterOffset, to = from + grain.text.count
        guard to <= chars.count, piece.start <= near.range.lowerBound, near.range.upperBound <= piece.end,
              near.range.upperBound <= buffer.utf8.count, wholeSentenceKeyFlags.count == buffer.utf8.count else { return nil }
        var length = near.range.count
        if let keys = near.keys {
            guard let swap = NearReadingKeySwap(keys: buffer, softKeys: near.touches, range: near.range, reading: keys) else { return nil }
            let flag = wholeSentenceKeyFlags[near.range].contains(true)
            if swap.keys != buffer { touches = DraftTouches(keys: swap.keys, softKeys: swap.softKeys) }
            buffer = swap.keys
            wholeSentenceKeyFlags.replaceSubrange(near.range, with: [Bool](repeating: flag, count: swap.range.count))
            length = swap.range.count
        }
        let shift = length - near.range.count
        for i in all.indices where i > index {
            all[i].start += shift
            all[i].end += shift
        }

        // The spaces on both sides go when a Chinese character now stands on each side of them (Item #188).
        func kept(_ space: ArraySlice<Character>, _ a: Character?, _ b: Character?) -> [Character] {
            guard let a, let b, SegmentCorrectionModel.isCJK(a), SegmentCorrectionModel.isCJK(b) else { return Array(space) }
            return []
        }
        let leftEnd = chars[..<from].lastIndex { !$0.isWhitespace }.map { $0 + 1 } ?? 0
        let rightStart = chars[to...].firstIndex { !$0.isWhitespace } ?? chars.count
        let left = Array(chars[..<leftEnd]), right = Array(chars[rightStart...])
        let word = wordSpaces(new, over: from ..< to, of: piece)
        let before = word.before + kept(chars[leftEnd ..< word.range.lowerBound], left.last, new.first)
        let after = word.after + kept(chars[word.range.upperBound ..< rightStart], new.last, right.first)
        // Spec 084 Behavior 17: no space there but one a pick put. The parts tell it as those of 加LINE喔 do.
        let isGluedBefore = !word.before.isEmpty || word.range.lowerBound < from
        let isGluedAfter = !word.after.isEmpty || word.range.upperBound > to
        // The added space of an English word next to this one stays: a cut there would lose its place.
        let cutsAddedSpace = piece.addedSpaces.contains(word.range.lowerBound - 1) || piece.addedSpaces.contains(word.range.upperBound)
        func part(_ own: [Character], space: [Character], next: [Character], keys: Range<Int>, chosen: Set<Int>, offset: Int) -> Piece {
            let language = Self.inferredLanguage(for: String(own))
            let isSpaced = language == .en || Self.inferredLanguage(for: String(next)) == .en
            let ownsSpace = !space.isEmpty && !isSpaced
            let shown = String(own + (ownsSpace ? space : []))
            let chosen = Set(chosen.filter { $0 >= offset && $0 < offset + own.count }.map { $0 - offset })
            var part = Piece(start: keys.lowerBound, end: keys.upperBound, text: shown,
                             original: piece.isLocked && !chosen.isEmpty ? "" : shown, language: language, isTail: false)
            part.isPinned = true
            part.isUserLocked = piece.isUserLocked && !chosen.isEmpty
            part.ownsSpaceAfter = ownsSpace
            part.chosen = chosen
            part.addedSpaces = Set(piece.addedSpaces.filter { $0 >= offset && $0 < offset + own.count }.map { $0 - offset })
            return part
        }
        let end = near.range.lowerBound + length
        var parts: [Piece] = []
        if !left.isEmpty {
            parts.append(part(left, space: before, next: new, keys: piece.start ..< near.range.lowerBound, chosen: piece.chosen, offset: 0))
        }
        let picked = part(new, space: right.isEmpty ? [] : after, next: right,
                          keys: (left.isEmpty ? piece.start : near.range.lowerBound) ..< (right.isEmpty ? piece.end + shift : end), chosen: [], offset: 0)
        var own = Piece(start: picked.start, end: picked.end, text: picked.text, original: grain.text, language: picked.language, isTail: false)
        own.isPinned = true
        own.isUserLocked = true
        // The last part ends where the piece ended, so the next piece stands as close to it as before (我要2026).
        // A space that was inside the piece is gone here; then `join` decides.
        own.ownsSpaceAfter = right.isEmpty && to == chars.count ? piece.ownsSpaceAfter : picked.ownsSpaceAfter
        own.chosen = Set(new.indices)
        own.ignoresOwnedSpace = spacesEditedText && Key2TextOutputFilter.isEnglishWord(String(new))
        if isGluedAfter { own.ownsSpaceAfter = true }
        if isGluedBefore, !left.isEmpty {
            parts[0].ownsSpaceAfter = true
            own.spaceBefore = !before.isEmpty
        }
        parts.append(own)
        if !right.isEmpty {
            var rest = part(right, space: [], next: [], keys: end ..< piece.end + shift, chosen: piece.chosen, offset: rightStart)
            rest.ownsSpaceAfter = piece.ownsSpaceAfter
            parts.append(rest)
        }
        let keepsStart = !left.isEmpty || new == Array(chars[from ..< to])
        if keepsStart { parts[0].spaceBefore = piece.spaceBefore }
        // Built step by step: Swift 6.2 cannot type-check this as one chain of `+`.
        var whole: [Character] = left
        whole.append(contentsOf: before)
        whole.append(contentsOf: new)
        if !right.isEmpty { whole.append(contentsOf: after) }
        whole.append(contentsOf: right)
        if !cutsAddedSpace, Self.join(parts).text == String(whole) {
            all.replaceSubrange(index ... index, with: parts)
            if !keepsStart { setSpaceBefore(index, in: &all) }
            return (index + (left.isEmpty ? 0 : 1), new.count)
        }
        all[index].end += shift
        return replaceCharacters(from ..< to, of: index, with: text, in: &all).map { (index, $0) }
    }

    /// Spec 069 SH7: a picked text may stand where `grain` does: the same text, or one Chinese character for another.
    static func fits(_ text: String, over grain: InlineDraftGrain) -> Bool {
        func isOne(_ text: String) -> Bool { text.count == 1 && text.allSatisfy(SegmentCorrectionModel.isCJK) }
        return grain.isEditable && (text == grain.text || isOne(text) && isOne(grain.text))
    }

    /// Spec 069 SH7: writes `texts` over as many grains from `first` on. The keys stay. Each is a piece of its own
    /// where its keys are known, as with `writeNearPick`, so Backspace takes back the keys after them and not them.
    /// One text alone may be of another length or language (`taipo` → 台北). Returns the piece and the place in it
    /// where the run ends; nil when it does not fit, or a character outside it or picked further right would change.
    private func writeRun(_ texts: [String], from first: Int, of grains: [InlineDraftGrain], in all: inout [Piece]) -> (Int, Int)? {
        let run = first ..< first + texts.count
        func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        guard run.upperBound <= grains.count, !texts.contains(where: { squeezed($0).isEmpty }),
              texts.count == 1 && grains[first].isEditable || zip(texts, grains[run]).allSatisfy(Self.fits),
              zip(texts, grains[run]).dropFirst().allSatisfy({ !$1.isChosen || $0 == $1.text }) else { return nil }
        // From the right: the places of the grains before it stay as they are.
        for (i, text) in zip(run, texts).reversed() {
            let grain = grains[i]
            var touches: DraftTouches?
            if let (keys, _) = keyRange(of: i, in: grains), !keys.isEmpty,
               writeNearPick(text, NearPick(range: keys, keys: nil, touches: nil), over: grain, in: &all, touches: &touches) != nil { continue }
            guard replaceCharacters(grain.characterOffset ..< grain.characterOffset + grain.text.count, of: grain.pieceIndex, with: text,
                                    in: &all) != nil else { return nil }
        }
        let after = inlineGrains(from: all, keyBase: 0, pieceBase: 0)
        let end = after.count - (grains.count - run.upperBound)
        guard end > first, after[..<first].map(\.text) == grains[..<first].map(\.text),
              after[end...].map(\.text) == grains[run.upperBound...].map(\.text),
              after[first ..< end].map(\.text).joined() == squeezed(texts.joined()) else { return nil }
        let last = after[end - 1]
        return (last.pieceIndex, last.characterOffset + last.text.count)
    }

    /// Spec 061 PK1: writes `text` over the characters `range` of piece `index` (a pick). Only those
    /// characters change, and the spaces next to a new English word (Spec 084): no grain before or after is decoded
    /// again. The piece keeps its keys and becomes the user's. Returns where `text` ends in it; nil when `range` is
    /// outside the piece.
    private func replaceCharacters(_ range: Range<Int>, of index: Int, with text: String, in all: inout [Piece]) -> Int? {
        guard all.indices.contains(index) else { return nil }
        var chars = Array(all[index].text)
        guard range.upperBound <= chars.count else { return nil }
        let new = Array(text.trimmingCharacters(in: .whitespaces)), spaces = wordSpaces(new, over: range, of: all[index])
        let written = spaces.before + new + spaces.after, start = spaces.range.lowerBound + spaces.before.count, end = start + new.count
        chars.replaceSubrange(spaces.range, with: written)
        all[index].text = String(chars)
        all[index].chosen = Self.offsets(all[index].chosen, replacing: spaces.range, count: written.count).union(start ..< end)
        all[index].addedSpaces = Self.offsets(all[index].addedSpaces, replacing: spaces.range, count: written.count)
        if !spaces.before.isEmpty { all[index].addedSpaces.insert(start - 1) }
        if !spaces.after.isEmpty { all[index].addedSpaces.insert(end) }
        all[index].language = Self.inferredLanguage(for: String(chars))
        all[index].isUserLocked = true
        if range.lowerBound == 0 { setSpaceBefore(index, in: &all) }
        return end
    }

    /// Character offsets after `range` was replaced by `count` characters; those inside `range` are gone.
    private static func offsets(_ offsets: Set<Int>, replacing range: Range<Int>, count: Int) -> Set<Int> {
        Set(offsets.compactMap { offset in
            offset < range.lowerBound ? offset : offset >= range.upperBound ? offset + count - range.count : nil
        })
    }

    /// Spec 062 LK7: `split`, the parts of `piece` in order, each with its share of `piece.chosen`.
    private static func carryChosen(from piece: Piece, to split: [Piece]) -> [Piece] {
        guard !piece.chosen.isEmpty else { return split }
        let chars = Array(piece.text)
        var at = 0
        return split.map { part in
            while at < chars.count, chars[at].isWhitespace, part.text.first?.isWhitespace != true { at += 1 }
            var part = part
            let count = part.text.count
            part.chosen = Set(piece.chosen.filter { (at ..< at + count).contains($0) }.map { $0 - at })
            at += count
            return part
        }
    }

    // MARK: - Spec 062 LK7: recompute the text to the right of a pick

    /// Where the last pick ended, valid only at that revision.
    private var lastPick: (revision: Int, piece: Int, end: Int)?

    /// Spec 069 SH5: the first character or word after the last pick, as the draft is now: a pick may change how many
    /// there are. Nil after any other change.
    var endOfLastPick: Int? {
        guard let pick = lastPick, pick.revision == draftRevision else { return nil }
        let grains = inlineGrains(from: pieces, keyBase: 0, pieceBase: 0)
        return grains.firstIndex { $0.pieceIndex > pick.piece || ($0.pieceIndex == pick.piece && $0.characterOffset >= pick.end) } ?? grains.count
    }

    /// The shown grains to the right of the pick that a recompute may change, and the keys they end at.
    /// Nil when nothing was picked at this revision.
    private func grainsAfterPick() -> (left: [InlineDraftGrain], right: [InlineDraftGrain], keyEnd: Int)? {
        guard let pick = lastPick, pick.revision == draftRevision, canUndoInlineEdit, retype == nil, cursor == nil, !isSelecting,
              !isSecureInput(), !bufferTaintedBySecureInput, let keyEnd = fixed.last?.end,
              !fixed.contains(where: \.isPunctuation) else { return nil }
        let grains = inlineGrains(from: fixed, keyBase: 0, pieceBase: 0)
        guard let cut = grains.firstIndex(where: { $0.pieceIndex > pick.piece || ($0.pieceIndex == pick.piece && $0.characterOffset >= pick.end) })
        else { return nil }
        return (Array(grains[..<cut]), Array(grains[cut...]), keyEnd)
    }

    /// Spec 062 LK7: the decode to run right after a pick. Nil when nothing to the right may change, after
    /// any other change, or when the keys are too long for the model.
    public var inlineRecomputeRequest: InlineRecomputeRequest? {
        guard let (left, right, keyEnd) = grainsAfterPick(), right.contains(where: { !$0.isPunctuation && !$0.isChosen }),
              keyEnd <= SegmentForcedDecodeRequest.maxKeys else { return nil }
        var prefix = left.map { $0.text + $0.separatorAfter }.joined()
        while let last = prefix.last, last.isWhitespace { prefix.removeLast() }
        guard !prefix.isEmpty else { return nil }
        return InlineRecomputeRequest(keys: String(decoding: buffer.utf8.prefix(keyEnd), as: UTF8.self), prefix: prefix,
                                      revision: draftRevision)
    }

    /// Spec 062 LK7: writes `continuation` over the text to the right of the pick, all of it or nothing: the
    /// same number of grains, each of the same kind, the same punctuation, every chosen character unchanged,
    /// and no certain key boundary moved. The keys and each grain's keys stay. One undo takes back the pick and this.
    @discardableResult
    public func applyInlineRecompute(_ continuation: String, for request: InlineRecomputeRequest) -> Bool {
        guard inlineRecomputeRequest == request, let (_, right, keyEnd) = grainsAfterPick(), let undo = inlineUndo else { return false }
        let text = Self.trimOuterSpaces(continuation)
        guard let fresh = fitting(text, over: right, keyEnd: keyEnd), fresh.map(\.text) != right.map(\.text) else { return false }

        var all = fixed
        for (new, old) in zip(fresh, right).reversed() where new.text != old.text {
            let range = old.characterOffset ..< old.characterOffset + old.text.count
            var chars = Array(all[old.pieceIndex].text)
            let piece = all[old.pieceIndex], word = Array(new.text), spaces = wordSpaces(word, over: range, of: piece)
            let written = spaces.before + word + spaces.after
            chars.replaceSubrange(spaces.range, with: written)
            let shown = String(chars)
            // Not the user's choice: the new text is the piece's own, unless the user picked another part of it.
            var changed = Piece(start: piece.start, end: piece.end, text: shown, original: piece.chosen.isEmpty ? shown : piece.original,
                                language: Self.inferredLanguage(for: shown), isTail: false)
            changed.isPinned = true
            changed.isUserLocked = piece.isUserLocked
            // Told of the text that is gone; an English word of the model has its own spaces.
            changed.ownsSpaceAfter = piece.ownsSpaceAfter && !(spacesEditedText && Key2TextOutputFilter.isEnglishWord(shown))
            changed.chosen = Self.offsets(piece.chosen, replacing: spaces.range, count: written.count)
            changed.addedSpaces = Self.offsets(piece.addedSpaces, replacing: spaces.range, count: written.count)
            all[old.pieceIndex] = changed
            setSpaceBefore(old.pieceIndex, in: &all)
        }
        func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        guard squeezed(Self.join(all).text) == squeezed(request.prefix + text) else { return false }
        adoptInlinePieces(all + tail)
        inlineSplitCache = nil
        if editedTouches?.revision == draftRevision { editedTouches?.revision = draftRevision &+ 1 }
        draftRevision &+= 1
        inlineUndo = undo.with(revision: draftRevision)
        // With the trial on the last step is this pick; without it there is none.
        updateLastStep()
        return true
    }

    /// The last step as Backspace brings it back once the keys typed after it are gone: with a decode that came later.
    private func updateLastStep() {
        guard let last = segmentLocks.stack.indices.last, segmentLocks.stack[last].after.buffer == buffer else { return }
        segmentLocks.stack[last].after = currentInlineUndo().withoutOlderLocks
    }

    /// `text` as grains that may stand where `right` does: the same number of them, each of the same kind, the same
    /// punctuation, every chosen character unchanged, and no certain key boundary moved. Nil when it does not fit.
    private func fitting(_ text: String, over right: [InlineDraftGrain], keyEnd: Int) -> [InlineDraftGrain]? {
        let fresh = inlineGrains(from: [Piece(start: 0, end: 0, text: text, language: .zh, isTail: false)], keyBase: 0, pieceBase: 0)
        func isEnglish(_ grain: InlineDraftGrain) -> Bool { grain.text.allSatisfy(\.isASCII) }
        /// Every punctuation mark of the grain and where it stands: `a.bc` is not `ab.c`.
        func punctuation(_ grain: InlineDraftGrain) -> [Int: Character] {
            Dictionary(uniqueKeysWithValues: grain.text.enumerated().filter { !($1.isLetter || $1.isNumber) }.map { ($0, $1) })
        }
        guard fresh.count == right.count,
              zip(fresh, right).allSatisfy({ new, old in
                  new.isPunctuation == old.isPunctuation && isEnglish(new) == isEnglish(old)
                      && punctuation(new) == punctuation(old)
                      && (new.text == old.text || !(old.isPunctuation || old.isChosen))
              }), keepsKeyBoundaries(fresh, of: right, keyEnd: keyEnd) else { return nil }
        return fresh
    }

    /// Spec 069 SH18: the same with every result of the decode, best first. The first one is written; the others, and the
    /// text it replaced, become chips of the rail when nothing before the right side is left to pick. True when the
    /// text or the chips changed.
    @discardableResult
    public func applyInlineRecompute(_ continuations: [String], for request: InlineRecomputeRequest) -> Bool {
        guard inlineRecomputeRequest == request, let first = continuations.first, let (left, right, keyEnd) = grainsAfterPick() else { return false }
        let old = Self.trimOuterSpaces(right.map { $0.text + $0.separatorAfter }.joined())
        let chips = segmentRest()?.sentences.map(\.shown), revision = draftRevision
        let changed = applyInlineRecompute(first, for: request)
        guard draftStaysWhole, left.allSatisfy(\.isChosen), right.first?.isChosen == false else { return changed }
        let base = right[0].keyRange.lowerBound, keys = String(decoding: buffer.utf8.dropFirst(base).prefix(keyEnd - base), as: UTF8.self)
        let texts = (continuations + [old]).map { Self.trimOuterSpaces($0) }.filter { !$0.isEmpty }
        restAlternatives = RestAlternatives(buffer: buffer, shown: markedText, start: left.count,
                                            texts: spacesEditedText ? spaced(texts, keys: keys, from: base) : texts)
        segmentRestCache = nil
        guard changed || segmentRest()?.sentences.map(\.shown) != chips else { return false }
        if !changed {
            // Only the chips are new: the undo and the touches of the pick stay good.
            draftRevision &+= 1
            inlineUndo = inlineUndo?.with(revision: draftRevision)
            if editedTouches?.revision == revision { editedTouches?.revision = draftRevision }
        }
        updateLastStep()
        return true
    }

    /// False when `fresh` would cut the keys somewhere else than `right` does, where both cuts are certain.
    /// With punctuation, or when the pick is inside an unsplit phrase, only the counts are compared.
    private func keepsKeyBoundaries(_ fresh: [InlineDraftGrain], of right: [InlineDraftGrain], keyEnd: Int) -> Bool {
        guard let first = right.first, first.characterOffset == 0, !right.contains(where: \.isPunctuation) else { return true }
        let base = first.keyRange.lowerBound
        let tokens = fresh.map { grain in
            let isEnglish = grain.text.allSatisfy(\.isASCII)
            return SegmentKeyAligner.Token(
                spellings: isEnglish ? [Array(grain.text.utf8)]
                    : (grain.text.first.map { decoder.zhuyinReadings(of: $0) } ?? []).map { Array($0.utf8) },
                isEnglish: isEnglish)
        }
        guard let spans = SegmentKeyAligner.align(tokens, keys: Array(buffer.utf8.dropFirst(base).prefix(keyEnd - base))) else { return false }
        return zip(spans, right).allSatisfy { span, old in
            old.keys.isEmpty || !span.endIsCertain || base + span.range.upperBound == old.keyRange.upperBound
        }
    }

    /// Spec 057 Behavior 4: reverts the last inline edit (one step), only if nothing changed since.
    /// Under Secure Input nothing changes.
    @discardableResult
    public func undoInlineEdit() -> InlineDraft? {
        guard let undo = inlineUndo, undo.revision == draftRevision, retype == nil,
              !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        restoreInline(undo)
        inlineUndo = nil
        draftRevision &+= 1
        editedTouches = undo.touches.map { (draftRevision, DraftTouches(keys: undo.buffer, softKeys: $0)) }
        return inlineDraft()
    }

    // MARK: - Spec 062: segment lock

    /// Spec 062 SP1: the prefix words of the part of the draft after the locked text. A boundary
    /// qualifies when its keys are certain (the grain owns its keys, or it ends its piece), it is a
    /// word boundary of the bundled lexicon, and English and Chinese do not touch there without a
    /// space; the first character qualifies also inside a word. The ends of the first 3 words, longest
    /// first (the owner's rule, 2026-12-18), then the first character; a longer prefix is reached by
    /// locking twice. Nothing across punctuation. Empty while selecting, retyping, in English mode,
    /// under Secure Input, or when one grain is left. Cached per revision.
    public func segmentPrefixCandidates() -> [SegmentPrefixCandidate] {
        let all = allSegmentPrefixes
        return all.filter { !$0.isInsideWord }.prefix(Self.offeredPrefixWords).reversed() + all.filter(\.isInsideWord)
    }

    /// The first word and character, optionally preceded by the safe cut before the least certain grain.
    public func caretSegmentPrefixes(before doubtful: Int?) -> [SegmentPrefixCandidate] {
        var seen: Set<String> = []
        var selected: [SegmentPrefixCandidate] = []
        if let doubtful, doubtful > confirmedDraftPrefixCount, let draft = inlineDraft(), let grains = prefixGrains(),
           grains.map(\.text) == draft.grains.suffix(grains.count).map(\.text) {
            let boundary = doubtful - (draft.grains.count - grains.count)
            if boundary > 0, grains.indices.contains(boundary),
               let cut = computeSegmentPrefixes(confidenceCut: boundary).all
                   .first(where: { $0.keyCount == grains[boundary].keyRange.lowerBound }) {
                selected.append(cut)
            }
        }
        if let word = allSegmentPrefixes.first(where: { !$0.isInsideWord }) { selected.append(word) }
        if let first = segmentPrefixes().first?.candidate, !first.tailText.isEmpty { selected.append(first) }
        return selected.filter { seen.insert($0.text).inserted }
    }

    static let offeredPrefixWords = 3

    /// Every place the part after the locked text can be cut, shortest first.
    var allSegmentPrefixes: [SegmentPrefixCandidate] { segmentPrefixes().all }

    /// Spec 062 SP14: the first character of the part after the locked text, when it can be locked on
    /// its own: what the keyboard looks up homophones for. Nil for an English word.
    public var firstSegmentCharacter: InlineDraftGrain? { segmentPrefixes().first?.grain }

    /// SP14: `texts` as candidates that replace the first character and lock it. Texts that are
    /// empty, equal to it, or not one character are left out.
    public func segmentHomophoneCandidates(_ texts: [String]) -> [SegmentPrefixCandidate] {
        guard let first = segmentPrefixes().first else { return [] }
        return texts.filter { $0.count == 1 && $0 != first.grain.text }.map {
            SegmentPrefixCandidate(text: $0, tailText: first.candidate.tailText, keyCount: first.candidate.keyCount,
                                   replacesFirstCharacter: true, isInsideWord: false, revision: draftRevision)
        }
    }

    private typealias SegmentFirstCharacter = (grain: InlineDraftGrain, candidate: SegmentPrefixCandidate)

    private func segmentPrefixes() -> (all: [SegmentPrefixCandidate], first: SegmentFirstCharacter?) {
        if let cache = segmentPrefixCache, cache.revision == draftRevision { return (cache.all, cache.first) }
        let (all, first) = computeSegmentPrefixes()
        segmentPrefixCache = (draftRevision, all, first)
        return (all, first)
    }

    private func computeSegmentPrefixes(confidenceCut: Int? = nil) -> (all: [SegmentPrefixCandidate], first: SegmentFirstCharacter?) {
        guard cursor == nil, !isSelecting, !isEnglishMode,
              let grains = prefixGrains(), let head = grains.first else { return ([], nil) }
        if grains.count == 1 {
            guard usesConfirmedDraftRail, head.isEditable, !head.isEnglish, head.text.count == 1,
                  !head.keys.isEmpty, head.keyRange.upperBound == buffer.utf8.count else { return ([], nil) }
            let last = SegmentPrefixCandidate(text: head.text, tailText: "", keyCount: buffer.utf8.count,
                                              replacesFirstCharacter: false, isInsideWord: false, revision: draftRevision)
            return ([], (head, last))
        }
        let start = segmentRest() == nil ? tailStart : grains[0].keyRange.lowerBound
        let bytes = Array(buffer.utf8)
        let wordEnds = Self.chineseWordEnds(grains, decoder: decoder)
        var all: [SegmentPrefixCandidate] = []
        var first: SegmentFirstCharacter?
        var shown = ""
        for i in 0 ..< (grains.count - 1) {
            let g = grains[i], n = grains[i + 1]
            guard !g.isPunctuation, !n.isPunctuation, g.isEditable else { break }
            shown += g.text
            defer { shown += g.separatorAfter }
            // Keys must be certain at the boundary: a grain of an unsplit phrase shares its piece's keys.
            guard !g.keys.isEmpty || g.pieceIndex != n.pieceIndex else { continue }
            var cut = g.keyRange.upperBound
            while cut < n.keyRange.lowerBound, cut < bytes.count, bytes[cut] == 0x20 { cut += 1 }
            guard cut == n.keyRange.lowerBound, cut > start, cut < bytes.count,
                  bytes[cut...].contains(where: { $0 != 0x20 }) else { continue }
            // `checku下`: English glued to Chinese is ambiguous; no prefix there.
            let gCJK = g.language == .zh && !g.isEnglish, nCJK = n.language == .zh && !n.isEnglish
            if gCJK != nCJK, g.separatorAfter.isEmpty { continue }
            let rest = grains[(i + 1)...].map { $0.text + $0.separatorAfter }.joined()
            let isInsideWord = gCJK && nCJK && !wordEnds.contains(i)
            let isFirstCharacter = i == 0 && gCJK
            let isConfidenceCut = confidenceCut == i + 1
            guard isFirstCharacter || !isInsideWord || isConfidenceCut else { continue }
            let candidate = SegmentPrefixCandidate(
                text: shown, tailText: String(rest.drop(while: \.isWhitespace)), keyCount: cut,
                replacesFirstCharacter: false, isInsideWord: isInsideWord && !isConfidenceCut, revision: draftRevision)
            if isFirstCharacter { first = (g, candidate) }
            all.append(candidate)
        }
        return (all, first)
    }

    /// The part of the draft after the locked text, as grains whose keys are known. The Key2Text tail
    /// is aligned with the typed keys by the readings of its characters (`SegmentKeyAligner`, SP13): a
    /// grain has keys only when its end is certain. The rule engine does not decode the sentence again
    /// (SP12), so a slipped key it cannot read does not take the prefix words away. Other tails: the
    /// split of `inlineDraft()`. After a pick (Spec 069 SH18): the part from the first grain nobody picked on.
    private func prefixGrains() -> [InlineDraftGrain]? {
        if let rest = segmentRest() {
            guard let first = rest.grains.first else { return nil }
            if usesConfirmedDraftRail, rest.grains.allSatisfy({ !$0.keys.isEmpty }) { return rest.grains }
            return first.characterOffset > 0 || rest.grains.contains(where: \.isPunctuation) ? rest.grains
                : alignedGrains(rest.grains, from: first.keyRange.lowerBound)
        }
        return tailGrains()
    }

    private func tailGrains() -> [InlineDraftGrain]? {
        let base = tailStart
        func split() -> [InlineDraftGrain]? {
            inlineDraft().flatMap { $0.text == markedText ? $0.grains.filter { $0.keyRange.lowerBound >= base } : nil }
        }
        if usesConfirmedDraftRail, !tail.isEmpty {
            let grains = inlineGrains(from: tail, keyBase: 0, pieceBase: fixed.count)
            if grains.allSatisfy({ !$0.keys.isEmpty }) { return grains }
            if !grains.contains(where: \.isPunctuation), let aligned = alignedGrains(grains, from: base) { return aligned }
        }
        guard tail.count == 1, let single = tail.first, !single.isTail, !single.isLocked, !single.isPunctuation,
              retype == nil, !isSecureInput(), !bufferTaintedBySecureInput else { return split() }
        let own = inlineGrains(from: tail, keyBase: 0, pieceBase: fixed.count)
        guard !own.isEmpty, own.allSatisfy({ !$0.isPunctuation }) else { return split() }
        return alignedGrains(own, from: base)
    }

    /// `own`, the end of the draft, with the keys from `base` on shared out among them.
    private func alignedGrains(_ own: [InlineDraftGrain], from base: Int) -> [InlineDraftGrain]? {
        let tokens = own.map { grain in
            let isEnglish = grain.text.allSatisfy(\.isASCII)
            return SegmentKeyAligner.Token(
                spellings: isEnglish ? [Array(grain.text.utf8)]
                    : (grain.text.first.map { decoder.zhuyinReadings(of: $0) } ?? []).map { Array($0.utf8) },
                isEnglish: isEnglish)
        }
        guard let spans = SegmentKeyAligner.align(tokens, keys: Array(buffer.utf8.dropFirst(base))) else { return nil }
        return zip(own, spans).map { grain, span in
            let range = (base + span.range.lowerBound)..<(base + span.range.upperBound)
            let keys = String(decoding: buffer.utf8.dropFirst(range.lowerBound).prefix(range.count), as: UTF8.self)
            return InlineDraftGrain(
                text: grain.text, separatorAfter: grain.separatorAfter, keys: span.endIsCertain ? keys : "",
                lookupKeys: String(decoding: span.spelling, as: UTF8.self), language: grain.language,
                isPunctuation: false, isEditable: grain.isEditable, isEdited: grain.isEdited, isChosen: grain.isChosen, beamAlternatives: [],
                pieceIndex: grain.pieceIndex, characterOffset: grain.characterOffset, keyRange: range)
        }
    }

    /// Indexes of grains that end a word: forward longest match (2–4 characters) over each run of
    /// Chinese grains with no space between them, against the bundled lexicon. A character that
    /// starts no word (a name such as 黃志偉) is a word by itself. Slipped keys count as the readings
    /// they fit best, so 銀行 typed without the tone of 行 is still one word.
    static func chineseWordEnds(_ grains: [InlineDraftGrain], decoder: Decoder) -> Set<Int> {
        func isCJK(_ g: InlineDraftGrain) -> Bool { g.language == .zh && !g.isEnglish && !g.isPunctuation && g.text.count == 1 }
        func typedKeys(_ g: InlineDraftGrain) -> String { g.keys.isEmpty ? g.lookupKeys : g.keys }
        func readingKeys(_ g: InlineDraftGrain) -> String {
            g.text.first.flatMap { decoder.zhuyinReadings(of: $0).first } ?? g.lookupKeys
        }
        var fitted: [Int: (isExact: Bool, spellings: [String])] = [:]
        func fit(_ index: Int) -> (isExact: Bool, spellings: [String]) {
            if let known = fitted[index] { return known }
            let typed = typedKeys(grains[index])
            let readings = grains[index].text.first.map { decoder.zhuyinReadings(of: $0) } ?? []
            let isExact = readings.isEmpty || readings.contains(typed)
            let best = isExact ? [] : SegmentKeyAligner.bestSpellings(readings.map { Array($0.utf8) }, keys: Array(typed.utf8))
            let result = (isExact, best.isEmpty ? [typed] : best.map { String(decoding: $0, as: UTF8.self) })
            fitted[index] = result
            return result
        }
        func isWordWithSlippedKeys(_ word: String, _ range: ClosedRange<Int>) -> Bool {
            guard range.contains(where: { !fit($0).isExact }) else { return false }
            var spellings = [""]
            for index in range { spellings = spellings.flatMap { head in fit(index).spellings.map { head + $0 } } }
            return spellings.contains { decoder.isBundledChineseWord(word, forKeys: $0) }
        }
        var ends: Set<Int> = []
        var i = 0
        while i < grains.count {
            guard isCJK(grains[i]) else { i += 1; continue }
            var length = 1
            var k = 4
            while k >= 2 {
                let last = i + k - 1
                if last < grains.count, (i ... last).allSatisfy({ isCJK(grains[$0]) }),
                   (i ..< last).allSatisfy({ grains[$0].separatorAfter.isEmpty }) {
                    let word = (i ... last).map { grains[$0].text }.joined()
                    let typed = (i ... last).map { typedKeys(grains[$0]) }.joined()
                    let read = (i ... last).map { readingKeys(grains[$0]) }.joined()
                    if decoder.isBundledChineseWord(word, forKeys: typed) || decoder.isBundledChineseWord(word, forKeys: read)
                        || isWordWithSlippedKeys(word, i ... last) {
                        length = k
                        break
                    }
                }
                k -= 1
            }
            ends.insert(i + length - 1)
            i += length
        }
        return ends
    }

    /// Spec 062 LK1: locks `prefix`: its text becomes pinned pieces (Spec 057 Behavior 3), so no later
    /// decode changes it, and the rest of the keys stays the tail, showing exactly what was on screen.
    /// Nothing leaves the composition. False (nothing changes) when the candidate is stale.
    @discardableResult
    public func lockSegment(_ prefix: SegmentPrefixCandidate) -> Bool {
        guard prefix.revision == draftRevision, retype == nil, cursor == nil, !isSelecting,
              !isSecureInput(), !bufferTaintedBySecureInput,
              prefix.replacesFirstCharacter ? prefix.keyCount == segmentPrefixes().first?.candidate.keyCount
                  : canLockSegmentBoundary(prefix) else { return false }
        if let rest = segmentRest() { return pickPrefix(prefix, of: rest) }
        guard var grains = prefixGrains() else { return false }
        let all = grains.map { $0.text + $0.separatorAfter }.joined()
        guard markedText.hasSuffix(all) else { return false }
        let expected = markedText.dropLast(all.count)
            + (prefix.replacesFirstCharacter ? prefix.text + all.dropFirst(grains[0].text.count) : all)
        let start = tailStart
        grains = grains.filter { $0.keyRange.lowerBound < prefix.keyCount }
        guard let last = grains.last else { return false }

        // One piece per grain where its keys are certain, so `⌄` still changes one character; grains
        // that `join` would space differently share a piece.
        var split: [Piece] = []
        var text = "", from = start
        for (i, g) in grains.enumerated() {
            text += g.text
            let next = i + 1 < grains.count ? grains[i + 1] : nil
            if let next {
                let spaced = g.isEnglish || next.isEnglish
                guard !g.keys.isEmpty || g.pieceIndex != next.pieceIndex, spaced == !g.separatorAfter.isEmpty else {
                    text += g.separatorAfter
                    continue
                }
            }
            let end = next?.keyRange.lowerBound ?? prefix.keyCount
            let shown = prefix.replacesFirstCharacter ? prefix.text : text
            var piece = Piece(start: from, end: end, text: shown, original: text,
                              language: Self.inferredLanguage(for: shown), isTail: false)
            piece.isPinned = true
            piece.isUserLocked = prefix.replacesFirstCharacter
            piece.chosen = Set(0 ..< shown.count)
            split.append(piece)
            text = ""
            from = end
        }
        let whole = String(grains.map { $0.text + $0.separatorAfter }.joined().dropLast(last.separatorAfter.count))
        var one = Piece(start: start, end: prefix.keyCount, text: whole, language: Self.inferredLanguage(for: whole), isTail: false)
        one.isPinned = true
        one.chosen = Set(0 ..< whole.count)
        if let shown = tail.first {
            split[0].spaceBefore = shown.spaceBefore
            one.spaceBefore = shown.spaceBefore
        }
        let before = currentInlineUndo()
        for pieces in prefix.replacesFirstCharacter ? [split] : [split, [one]] {
            for ownsSpace in last.separatorAfter.isEmpty ? [false] : [false, true] {
                var pieces = pieces
                if ownsSpace {
                    let i = pieces.count - 1
                    var spaced = Piece(start: pieces[i].start, end: pieces[i].end, text: pieces[i].text + last.separatorAfter,
                                       language: pieces[i].language, isTail: false)
                    spaced.isPinned = true
                    spaced.ownsSpaceAfter = true
                    spaced.chosen = pieces[i].chosen
                    spaced.spaceBefore = pieces[i].spaceBefore
                    pieces[i] = spaced
                }
                fixed = before.fixed + pieces
                showTail(prefix.tailText)
                if markedText == expected {
                    let place = inlineGrains(from: before.fixed, keyBase: 0, pieceBase: 0).count
                    segmentLocks.extendLeadingPrefix(from: place, count: grains.count)
                    let confirmsPrefix = segmentLocks.leadingPrefixCount > before.locks.leadingPrefixCount
                    if usesConfirmedDraftRail { segmentLocks.justConfirmed = confirmsPrefix }
                    segmentLocks.push(SegmentLock(before: before.withoutOlderLocks, after: currentInlineUndo().withoutOlderLocks,
                                                  place: place, isPick: false, confirmsPrefix: confirmsPrefix))
                    segmentLocks.forcesPrefix = true
                    draftStaysWhole = true
                    draftRevision &+= 1
                    return true
                }
            }
        }
        restoreInline(before)
        return false
    }

    private func canLockSegmentBoundary(_ prefix: SegmentPrefixCandidate) -> Bool {
        if allSegmentPrefixes.contains(prefix) { return true }
        guard usesConfirmedDraftRail,
              let boundary = prefixGrains()?.firstIndex(where: { $0.keyRange.lowerBound == prefix.keyCount }),
              boundary > 0 else { return false }
        return computeSegmentPrefixes(confidenceCut: boundary).all.contains(prefix)
    }

    // MARK: - Spec 069 SH18: the rail after a pick

    /// A pick pins every shown piece and leaves no candidates. The rail then offers what it would after a lock of
    /// everything before the first grain nobody picked, after the last punctuation mark if there is one. Which part that
    /// is comes from the draft alone, never from the steps Backspace can take back. Each chip holds the sentence a tap
    /// sends, so both come from one computation.
    private struct SegmentRest {
        struct Sentence {
            let candidate: Candidate
            /// The chip, and the whole sentence a tap on it sends.
            let shown: String
            let whole: String
        }
        /// That grain, and all grains from it on. No grains: everything is picked.
        let start: Int
        let grains: [InlineDraftGrain]
        /// The first one is the text on screen.
        let sentences: [Sentence]
    }

    /// Spec 069 SH18: the candidates and prefix words are those of the rest after a pick, so the keyboard offers the
    /// prefix words without a Key2Text result for a tail.
    public var offersRestAfterPick: Bool { segmentRest() != nil }

    /// Nil with the trial off, when nothing is picked, and when only the tail is left to pick: its own candidates are
    /// the rest.
    private func segmentRest() -> SegmentRest? {
        guard draftStaysWhole || (usesConfirmedDraftRail && segmentLocks.showsOnlyLeadingPrefix),
              !buffer.isEmpty, retype == nil, cursor == nil, !isSelecting,
              !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        if let cache = segmentRestCache, cache.revision == draftRevision { return cache.rest }
        let rest = segmentRest(of: currentInlineUndo())
        segmentRestCache = (draftRevision, rest)
        return rest
    }

    /// Writes nothing: `draft` is the draft as it is now.
    private func segmentRest(of draft: InlineUndoSnapshot) -> SegmentRest? {
        let shown = draft.fixed + draft.tail, all = Self.join(shown).text
        let grains = inlineGrains(from: shown, keyBase: 0, pieceBase: 0)
        guard grains.contains(where: \.isChosen) || (usesConfirmedDraftRail && draft.locks.showsOnlyLeadingPrefix)
        else { return nil }
        func generated(_ text: String) -> Candidate {
            Candidate(text: text, language: Self.inferredLanguage(for: text), edits: [], score: 0, source: .generated)
        }
        let editable = usesConfirmedDraftRail && draft.locks.showsOnlyLeadingPrefix
            ? grains.indices.dropFirst(draft.locks.leadingPrefixCount).first { !grains[$0].isPunctuation }
            : grains.firstLeft()
        guard let start = editable else {
            return SegmentRest(start: grains.count, grains: [], sentences: [.init(candidate: generated(all), shown: all, whole: all)])
        }
        let right = Array(grains[start...]), first = right[0]
        guard first.pieceIndex < draft.fixed.count else { return nil }
        let text = Self.trimOuterSpaces(right.map { $0.text + $0.separatorAfter }.joined())

        // What the model gave: the results of the recompute, or of the keys typed after the pick. The latter stand after
        // the same pinned text, so they change no picked character.
        var others: [String] = [], afterPinned: Set<String> = []
        if let known = draft.alternatives, known.buffer == draft.buffer, known.shown == all, known.start == start { others = known.texts }
        if !draft.tail.isEmpty {
            let pinned = grains[start...].filter { $0.pieceIndex < draft.fixed.count }.map { $0.text + $0.separatorAfter }.joined()
            others = draft.candidates.dropFirst().map { pinned + displayText($0) }
            afterPinned = Set(others)
        }
        var list: [Candidate]
        if first.characterOffset == 0 {
            let base = draft.fixed[first.pieceIndex].start, before = Array(draft.fixed[..<first.pieceIndex])
            list = restCandidates(text, others: others, keys: String(decoding: draft.buffer.utf8.dropFirst(base), as: UTF8.self),
                                  previousLanguage: before.last?.language ?? previousLanguage,
                                  precedingText: compositionPrecedingText + Self.join(before).text)
        } else {
            list = [generated(text)] + others.map(generated)  // inside a phrase whose keys nobody can tell apart
        }
        // Last of all, after everything that can add a candidate.
        if right.contains(where: { $0.isChosen || $0.isPunctuation }) {
            list = list.filter { candidate in
                if afterPinned.contains(candidate.text) { return true }
                let texts = InlineDraftToken.tokens(of: displayText(candidate)).map(\.text)
                return texts.count == right.count
                    && zip(texts, right).allSatisfy { !($1.isChosen || $1.isPunctuation) || $0 == $1.text }
            }
        }

        let left = grains[..<start].map { $0.text + $0.separatorAfter }.joined()
        let core = Self.trimOuterSpaces(left, leading: false)
        func isASCII(_ text: String) -> Bool { text.first?.isASCII == true }
        // Where the keys of the rest start, also inside a piece. Unknown: no keys, and the candidate alone decides.
        let restStart = first.characterOffset == 0 ? first.keyRange.lowerBound
            : spacesEditedText ? keyRange(of: start, in: grains)?.0.lowerBound ?? buffer.utf8.count : 0
        /// The space before the rest is the one on screen; where another kind of text starts now, the one `join` puts.
        func whole(_ shown: String) -> String {
            if spacesEditedText, isASCII(shown), core.last.map(SegmentCorrectionModel.isCJK) == true,
               let space = spaceBefore(shown, keys: restStart ..< max(restStart, buffer.utf8.count)) {
                return core + (space ? " " : "") + shown
            }
            guard !core.isEmpty, isASCII(shown) != isASCII(text) else { return left + shown }
            return core + (grains[start - 1].isPunctuation || !(isASCII(shown) || grains[start - 1].isEnglish) ? "" : " ") + shown
        }
        var seen: Set<String> = [text]
        var sentences = [SegmentRest.Sentence(candidate: list.first { $0.text == text } ?? generated(text), shown: text, whole: all)]
        for candidate in list {
            let shown = displayText(candidate)
            if seen.insert(shown).inserted { sentences.append(.init(candidate: candidate, shown: shown, whole: whole(shown))) }
        }
        return SegmentRest(start: start, grains: right, sentences: sentences)
    }

    /// The candidates of the part of the draft after picked or locked text, the same for both: `text` first, what the model
    /// gave (`others`), then what the rule engine reads in `keys`. `top`: the candidate on screen for `text`. Writes nothing.
    private func restCandidates(_ text: String, others: [String], keys: String, previousLanguage: Language?, precedingText: String,
                                top: Candidate? = nil) -> [Candidate] {
        let decoded = decodedCandidates(keys, previousLanguage: previousLanguage, precedingText: precedingText)
        let language = Self.inferredLanguage(for: text), end = keys.utf8.count
        let top = top ?? decoded.first { $0.text == text } ?? Candidate(
            text: text, language: language, edits: [], score: decoded.first?.score ?? 0, source: .generated,
            segments: [Candidate.Segment(text: text, language: language, isTail: false, end: end)])
        var fresh: [String] = []
        for other in others where comparable(other) != comparable(text) && !fresh.contains(other) { fresh.append(other) }
        // Spec 084 Behavior 14: neither `text` again nor a copy of it with other spaces.
        let form: (String) -> String = spacesEditedText ? comparable : { $0 }
        var list = decoded.filter { form($0.text) != form(text) }
        if !fresh.isEmpty { list = mergeGeneratedCandidates(fresh, with: list, keyCount: end) }
        return [top] + shaped([top] + list, keys: keys, generated: Set([text] + fresh)).filter { form($0.text) != form(text) }
    }

    /// Sends chip `index` of `rest`, and learns what a tap after a lock does.
    private func commitRest(_ rest: SegmentRest, _ index: Int) -> String {
        guard maySend() else { isHeld = true; return "" }
        let sentence = rest.sentences[index], first = rest.grains[0]
        if first.characterOffset == 0, mayLearn(text: sentence.whole, keys: String(decoding: buffer.utf8.dropFirst(first.keyRange.lowerBound), as: UTF8.self)) {
            let before = Array(fixed[..<first.pieceIndex])
            learnChangedPieces(before)
            learnTail(sentence.candidate, top: rest.sentences[0].candidate, after: before, blockBareASCII: false)
        }
        previousLanguage = sentence.candidate.language
        clear()
        return sentence.whole
    }

    /// A prefix word or homophone of the rest is a pick of its characters: everything right of it stays pinned, so a
    /// part picked earlier cannot change.
    private func pickPrefix(_ prefix: SegmentPrefixCandidate, of rest: SegmentRest) -> Bool {
        var texts: [String] = []
        if prefix.replacesFirstCharacter {
            texts = [prefix.text]
        } else {
            var shown = ""
            guard let last = rest.grains.firstIndex(where: { grain in
                defer { shown += grain.separatorAfter }
                shown += grain.text
                return shown == prefix.text
            }) else { return false }
            texts = rest.grains[...last].map(\.text)
        }
        guard let target = inlineDraft()?.target(at: rest.start),
              case .applied = edit(target, .replaceRun(texts), near: nil, staysWhole: true, prefixCount: texts.count)
        else { return false }
        return true
    }

    /// Decodes the tail keys and puts `text`, what the screen shows for them, first (SP3).
    private func showTail(_ text: String) {
        lastGenerated = nil
        chunkCache = nil
        guard !text.isEmpty, canConvertActiveTail else { return refresh() }
        resetSelection()
        showTail(text, others: [])
    }

    private func showTail(_ text: String, others: [String], top: Candidate? = nil) {
        lastGenerated = (tailKeys: tailKeys, fixedCount: fixed.count, texts: [text] + others.filter { $0 != text }, primary: text)
        candidates = restCandidates(text, others: others, keys: tailKeys, previousLanguage: tailLanguage, precedingText: tailPrecedingText, top: top)
        selectedIndex = 0
        syncTail()
    }

    /// Spec 062 TG5: the trial was switched off while composing: every lock ends, the text on screen and
    /// the keys stay. Characters the user changed on the draft rail before the first lock stay pinned.
    /// The undo of the last changed character still works and brings no lock back. False when this
    /// draft was never locked: nothing changes.
    @discardableResult
    public func endSegmentLocks() -> Bool {
        guard draftStaysWhole else { return false }
        draftStaysWhole = false
        var undo: InlineUndoSnapshot?
        if canUndoInlineEdit, let edit = inlineUndo {
            let now = currentInlineUndo()
            restoreInline(edit)
            releaseLocks()
            undo = currentInlineUndo()
            undo?.touches = edit.touches
            restoreInline(now)
        }
        releaseLocks()
        draftRevision &+= 1
        inlineUndo = undo?.with(revision: draftRevision)
        return true
    }

    /// The draft as it is shown, with no lock: the text locked since the last pick joins the tail again. A pick pins
    /// the whole draft, and what the user picked stays.
    private func releaseLocks() {
        let first = segmentLocks.stack.reversed().prefix { !$0.isPick }.last
        segmentLocks = SegmentLocks()
        beforeMarks = nil
        guard let first, retype == nil, cursor == nil, !buffer.isEmpty else { return }
        let shown = markedText, locked = fixed
        fixed = first.before.fixed
        // Spec 071 Behavior 8: a mark typed after the first lock pinned the text before it (Spec 036 Behavior 17):
        // everything up to the last mark stays, and is no part of the tail.
        if let mark = locked.lastIndex(where: \.isPunctuation), locked[mark].start >= fixed.last?.end ?? 0 {
            fixed = Array(locked[...mark])
        }
        let kept = Self.join(fixed).text
        if shown.hasPrefix(kept) { showTail(String(shown.dropFirst(kept.count).drop(while: \.isWhitespace))) }
        if markedText != shown {
            fixed = locked
            showTail(String(shown.dropFirst(Self.join(locked).text.count).drop(while: \.isWhitespace)))
        }
    }

    /// Spec 062 SP11: the forced decode failed: the rest is decoded like an ordinary sentence from
    /// now on. The draft and the locked text are unchanged.
    public func stopForcingLockedPrefix() { segmentLocks.forcesPrefix = false }

    /// Spec 069 CR3: the text of the label 「✓ 之前的東西」: the run of picked or locked text around the last step, the
    /// one Backspace takes back. Punctuation between two such parts is no gap. Nil without a step to take back and
    /// under Secure Input.
    public var lockedText: String? {
        guard retype == nil, !isSecureInput(), !bufferTaintedBySecureInput else { return nil }
        if segmentLocks.showsOnlyLeadingPrefix {
            guard segmentLocks.leadingPrefixCount > 0 else { return nil }
            let prefix = inlineGrains(from: fixed, keyBase: 0, pieceBase: 0)
                .prefix(segmentLocks.leadingPrefixCount).prefix { $0.isChosen || $0.isPunctuation }
            guard !prefix.isEmpty else { return nil }
            return Self.trimOuterSpaces(prefix.map { $0.text + $0.separatorAfter }.joined())
        }
        guard let step = segmentLocks.stack.last else { return nil }
        let grains = inlineGrains(from: fixed, keyBase: 0, pieceBase: 0)
        guard grains.indices.contains(step.place), grains[step.place].isChosen else { return nil }
        func isInRun(_ i: Int) -> Bool { grains[i].isChosen || grains[i].isPunctuation }
        let left = grains[...step.place].indices.reversed().prefix(while: isInRun).last { grains[$0].isChosen }
        let right = grains[step.place...].indices.prefix(while: isInRun).last { grains[$0].isChosen }
        guard let left, let right else { return nil }
        return Self.trimOuterSpaces(grains[left ... right].map { $0.text + $0.separatorAfter }.joined())
    }

    public var confirmedDraftPrefixCount: Int {
        guard usesConfirmedDraftRail, !isSecureInput(), !bufferTaintedBySecureInput else { return 0 }
        return segmentLocks.leadingPrefixCount
    }

    private var confirmedDraftPrefix: String {
        guard confirmedDraftPrefixCount > 0 else { return "" }
        return inlineGrains(from: displayPieces, keyBase: 0, pieceBase: 0).prefix(confirmedDraftPrefixCount)
            .map { $0.text + $0.separatorAfter }.joined()
    }

    public var confirmedDraftText: String {
        Self.trimOuterSpaces(confirmedDraftPrefix)
    }

    public var unconfirmedDraftText: String {
        String(markedText.dropFirst(confirmedDraftPrefix.count).drop(while: \.isWhitespace))
    }

    public var justConfirmedDraftPrefix: Bool { usesConfirmedDraftRail && segmentLocks.justConfirmed }

    /// Take back the last confirmed prefix. A normal immediate take-back uses the old snapshot.
    /// At the left boundary after an edit, open the prefix while keeping the current suffix.
    @discardableResult
    public func reopenConfirmedDraftPrefix() -> Bool {
        guard confirmedDraftPrefixCount > 0, retype == nil,
              let i = segmentLocks.stack.lastIndex(where: \.confirmsPrefix) else { return false }
        let step = segmentLocks.stack[i]
        let older = Array(segmentLocks.stack[..<i])
        if !step.retainsEditedSuffix, step.after.buffer == buffer, i == segmentLocks.stack.count - 1 {
            restoreInline(step.before)
            segmentLocks.stack = older
            if let touches = step.before.touches {
                editedTouches = (draftRevision &+ 1, DraftTouches(keys: buffer, softKeys: touches))
            }
        } else {
            let from = step.before.locks.leadingPrefixCount
            let to = confirmedDraftPrefixCount
            let locked = inlineGrains(from: pieces, keyBase: 0, pieceBase: 0)
            let previous = inlineGrains(from: step.before.fixed + step.before.tail, keyBase: 0, pieceBase: 0)
            var all = pieces
            for index in (from..<to).reversed() where locked.indices.contains(index) && previous.indices.contains(index) {
                let grain = locked[index], prior = previous[index]
                let chosenPreviously = prior.isChosen
                let range = grain.characterOffset..<(grain.characterOffset + grain.text.count)
                if !chosenPreviously {
                    all[grain.pieceIndex].chosen.subtract(range)
                }
                if prior.text != grain.text, prior.text.count == grain.text.count {
                    let start = all[grain.pieceIndex].text.index(all[grain.pieceIndex].text.startIndex, offsetBy: range.lowerBound)
                    let end = all[grain.pieceIndex].text.index(start, offsetBy: range.count)
                    all[grain.pieceIndex].text.replaceSubrange(start..<end, with: prior.text)
                    if !chosenPreviously {
                        all[grain.pieceIndex].isUserLocked = false
                        all[grain.pieceIndex].ignoresOwnedSpace = false
                    }
                }
            }
            adoptInlinePieces(all)
            segmentLocks.leadingPrefixCount = from
            segmentLocks.stack = older
            segmentLocks.forcesPrefix = step.before.locks.forcesPrefix
            segmentLocks.showsOnlyLeadingPrefix = true
            if editedTouches?.revision == draftRevision { editedTouches?.revision = draftRevision &+ 1 }
        }
        segmentLocks.justConfirmed = segmentLocks.stack.contains(where: \.confirmsPrefix)
        inlineUndo = nil
        lastPick = nil
        inlineSplitCache = nil
        draftRevision &+= 1
        return true
    }

    /// Spec 069 SH16: where the step starts that the next Backspace takes back; nil: it deletes a key.
    var stepToTakeBack: Int? {
        segmentLocks.stack.last.flatMap {
            guard $0.after.buffer == buffer else { return nil }
            if usesConfirmedDraftRail, $0.confirmsPrefix, $0.retainsEditedSuffix { return nil }
            return $0.place
        }
    }

    /// Spec 062 LK3: how many steps (locks, and picks with the trial on) Backspace can still take back.
    public var segmentLockCount: Int { segmentLocks.stack.count }

    /// True while any part is locked or forced.
    public var hasSegmentLock: Bool { segmentLocks.forcesPrefix || !segmentLocks.stack.isEmpty }

    /// Spec 062 SP4: the forced-prefix decode for the keys after the locked text. The prefix is every
    /// fixed piece (SP9) without its trailing space. Nil without a lock, when the active clause
    /// cannot convert, after punctuation, or when the keys are too long for the model (SP11): then
    /// the ordinary decode of the tail runs.
    public var segmentForcedDecodeRequest: SegmentForcedDecodeRequest? {
        guard segmentLocks.forcesPrefix, canConvertActiveTail, !fixed.contains(where: \.isPunctuation),
              !PureDigitVerbatimGuard.isProtected(tailKeys) else { return nil }
        var prefix = Self.join(fixed).text
        while let last = prefix.last, last.isWhitespace { prefix.removeLast() }
        guard !prefix.isEmpty, buffer.utf8.count <= SegmentForcedDecodeRequest.maxKeys else { return nil }
        return SegmentForcedDecodeRequest(keys: buffer, prefix: prefix, tailKeys: tailKeys, revision: draftRevision)
    }

    /// Spec 062 SP3/SP4: applies the forced decode's continuations to the draft revision the request
    /// was made for (SP10: the same keys at a later revision are stale). Right after a lock the first one replaces
    /// the shown tail, as after a pick (Spec 069 SH18), and the old text is offered after them; one that does not fit
    /// (`fitting`) is only offered. With the trial off the shown tail stays. After more keys: the continuations become
    /// the candidates like any Key2Text result. True when the text or the candidates changed.
    @discardableResult
    public func insertForcedContinuations(_ suffixes: [String], for request: SegmentForcedDecodeRequest) -> Bool {
        guard segmentForcedDecodeRequest == request else { return false }
        var texts = suffixes.map { String($0.drop(while: \.isWhitespace)) }.filter { !$0.isEmpty }
        if spacesEditedText { texts = spaced(texts, keys: request.tailKeys, from: tailStart) }
        guard !texts.isEmpty else { return false }
        guard hasGeneratedForCurrentBuffer, let shown = candidates.first?.text else {
            return insertGenerated(texts, ifBuffer: request.tailKeys)
        }
        if draftStaysWhole {
            let others = texts.map { Self.trimOuterSpaces($0) }, before = candidates
            let grains = tailGrains() ?? inlineGrains(from: tail, keyBase: 0, pieceBase: fixed.count)
            let isNew = comparable(others[0]) != comparable(shown) && fitting(others[0], over: grains, keyEnd: buffer.utf8.count) != nil
            // The same text keeps its pieces: read again, an unfinished syllable (一u) would be a word of its own (一 u).
            showTail(isNew ? others[0] : shown, others: others + [shown], top: isNew ? nil : before[0])
            guard candidates.map(\.text) != before.map(\.text) else { return false }
            draftRevision &+= 1
            updateLastStep()
            return true
        }
        var fresh: [String] = []
        for text in texts where comparable(text) != comparable(shown) && !fresh.contains(text) { fresh.append(text) }
        let rest = Array(candidates.dropFirst())
        guard !fresh.isEmpty, Array(rest.prefix(fresh.count).map(\.text)) != fresh else { return false }
        candidates = [candidates[0]] + mergeGeneratedCandidates(fresh, with: rest)
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
        return true
    }

    private func currentInlineUndo() -> InlineUndoSnapshot {
        InlineUndoSnapshot(revision: draftRevision, buffer: buffer, wholeSentenceKeyFlags: wholeSentenceKeyFlags,
                           fixed: fixed, tail: tail, candidates: candidates, selectedIndex: selectedIndex,
                           lastGenerated: lastGenerated, locks: segmentLocks, alternatives: restAlternatives,
                           awaitsPin: pickAwaitsPin, alignments: tailAlignments, backspaceLocked: backspaceLocked)
    }

    private func restoreInline(_ s: InlineUndoSnapshot) {
        tailAlignments = s.alignments
        backspaceLocked = s.backspaceLocked
        buffer = s.buffer
        wholeSentenceKeyFlags = s.wholeSentenceKeyFlags
        fixed = s.fixed
        tail = s.tail
        restoresCandidates = true
        candidates = s.candidates
        restoresCandidates = false
        selectedIndex = s.selectedIndex
        lastGenerated = s.lastGenerated
        segmentLocks = s.locks
        restAlternatives = s.alternatives
        pickAwaitsPin = s.awaitsPin
        chunkCache = nil
        cursor = nil
        endSelecting()
    }

    /// Splits monolithic and multi-character Chinese pieces into one piece per character where the
    /// keys align (the same split `Tab` review uses). The shown text never changes; when it would,
    /// the pieces stay as they were.
    private func splitForInlineGrains() {
        // A tail shown from an alignment has every cut that is certain (Spec 043 KX61).
        let tailIsAligned = alignedSlice != nil
        if cursor == nil, !isSelecting, !tailIsAligned { prepareSegmentsForReview(perCharacter: true) }
        splitKeepingText { fixed = fixed.flatMap { characterPieces(of: $0) ?? [$0] } }
        // A Key2Text clause that mixes English words and Chinese characters in one piece
        // (`有趣 i this is a good Exampen`) splits too, so every grain owns its keys and can retype.
        splitKeepingText {
            fixed = fixed.flatMap { splitMixedPiece($0) ?? [$0] }
            if !tailIsAligned { tail = tail.flatMap { splitMixedPiece($0) ?? [$0] } }
        }
    }

    /// Split unchanged Chinese text at proven key boundaries. Contextual retype can retain some
    /// boundaries even when the keys do not align character by character.
    private func characterPieces(of piece: Piece, keepsCertainKeyBoundaries: Bool = false) -> [Piece]? {
        guard piece.language == .zh, !piece.isTail, !piece.isPunctuation, !piece.isLocked, piece.text.count > 1 else { return nil }
        let keys = keys(of: piece)
        let split = splitIntoSyllablePieces(text: piece.text, keys: keys, baseOffset: piece.start)
            ?? (keepsCertainKeyBoundaries ? splitAtCertainKeyBoundaries(text: piece.text, keys: keys, baseOffset: piece.start) : nil)
        guard let split else { return nil }
        return Self.carryChosen(from: piece, to: split.map {
            var p = $0
            p.isPinned = piece.isPinned
            p.pinnedByPick = piece.pinnedByPick
            p.isUserLocked = piece.isUserLocked
            p.ownsSpaceAfter = piece.ownsSpaceAfter && p.end == piece.end
            p.spaceBefore = p.start == piece.start ? piece.spaceBefore : nil
            return p
        })
    }

    /// Spec 057 Behavior 1: one piece per English word and per Chinese character for a piece
    /// that holds both, when the keys align: an English word is its own keys (letter case aside)
    /// and a Chinese run splits by syllable (`splitIntoSyllablePieces`, or one reading for a single
    /// character). Spaces between two grains stay at the end of the earlier grain. Nil when the
    /// piece is one token, has other characters, or the keys do not align.
    private func splitMixedPiece(_ piece: Piece) -> [Piece]? {
        guard !piece.isTail, !piece.isPunctuation, !piece.isLocked, piece.end > piece.start else { return nil }
        // Runs: ASCII words and Chinese runs, in order. Two Chinese runs in a row (a space between
        // them) cannot be rebuilt by `join`, so they give up.
        var runs: [(text: String, english: Bool)] = []
        var current = "", currentEnglish = false
        func flush() { if !current.isEmpty { runs.append((current, currentEnglish)); current = "" } }
        for ch in piece.text {
            if ch.isWhitespace {
                flush()
            } else if ch.isASCII, ch.isLetter || ch.isNumber || ch == "'" {
                if !currentEnglish { flush() }
                currentEnglish = true
                current.append(ch)
            } else if SegmentCorrectionModel.isCJK(ch) {
                if currentEnglish { flush() }
                currentEnglish = false
                current.append(ch)
            } else {
                return nil
            }
        }
        flush()
        guard runs.count > 1, runs.contains(where: \.english) else { return nil }
        for i in runs.indices.dropFirst() where !runs[i].english && !runs[i - 1].english { return nil }

        let bytes = Array(buffer.utf8)
        guard piece.end <= bytes.count else { return nil }
        let keys = Array(bytes[piece.start..<piece.end])
        let base = piece.start
        func lower(_ b: UInt8) -> UInt8 { (0x41...0x5A).contains(b) ? b + 0x20 : b }
        func matches(_ word: [UInt8], at p: Int) -> Bool {
            guard p >= 0, p + word.count <= keys.count else { return false }
            return zip(word, keys[p..<(p + word.count)]).allSatisfy { lower($0) == lower($1) }
        }
        // First every Chinese character must be read by its own keys; only when no such split exists, the syllable
        // count is enough (the model corrected a slipped key). Last, a Chinese run whose count does not fit
        // either stays one piece on its own keys, next to the words.
        var needsReadings = true
        var keepsRunsWhole = false
        var budget = 256
        func align(_ r: Int, _ k: Int) -> [Piece]? {
            budget -= 1
            guard budget > 0 else { return nil }
            if r == runs.count {
                return keys[k...].allSatisfy({ $0 == 0x20 }) ? [] : nil
            }
            let run = runs[r]
            if run.english {
                var j = k
                if r > 0 { while j < keys.count, keys[j] == 0x20 { j += 1 } }
                let word = Array(run.text.utf8)
                guard matches(word, at: j) else { return nil }
                var next = j + word.count
                // Spaces after the word stay with it.
                while next < keys.count, keys[next] == 0x20 { next += 1 }
                guard let rest = align(r + 1, next) else { return nil }
                return [Piece(start: base + k, end: base + next, text: run.text,
                              language: Self.inferredLanguage(for: run.text), isTail: false)] + rest
            }
            // A Chinese run ends where the next English word's keys start (or at the end).
            let chars = Array(run.text)
            let ends: [Int]
            if r + 1 < runs.count {
                let word = Array(runs[r + 1].text.utf8)
                ends = stride(from: k + 1, to: keys.count, by: 1).filter { matches(word, at: $0) }
            } else {
                ends = [keys.count]
            }
            for e in ends {
                let sub = String(decoding: keys[k..<e], as: UTF8.self)
                var split: [Piece]?
                if chars.count == 1 {
                    let core = SegmentCorrectionModel.toneless(sub)
                    split = !core.isEmpty && decoder.zhuyinReadings(of: chars[0]).contains { SegmentCorrectionModel.toneless($0) == core }
                        ? [Piece(start: base + k, end: base + e, text: run.text, language: .zh, isTail: false)] : nil
                } else {
                    split = splitIntoSyllablePieces(text: run.text, keys: sub, baseOffset: base + k)
                }
                // Only when the next word's keys stand at one place: a short word may also be Zhuyin keys.
                if split == nil, keepsRunsWhole, ends.count == 1, sub.contains(where: { $0 != " " }) {
                    split = [Piece(start: base + k, end: base + e, text: run.text, language: .zh, isTail: false)]
                }
                guard let split, !needsReadings || alignedPiecesMatchReadings(split), let rest = align(r + 1, e) else { continue }
                return split + rest
            }
            return nil
        }
        var found = align(0, 0)
        if found == nil {
            needsReadings = false
            budget = 256
            found = align(0, 0)
        }
        if found == nil {
            keepsRunsWhole = true
            budget = 256
            found = align(0, 0)
        }
        guard let aligned = found, !aligned.isEmpty, var result = Self.spaced(aligned, like: piece.text) else { return nil }
        result[result.count - 1].end = piece.end
        result[result.count - 1].ownsSpaceAfter = piece.ownsSpaceAfter
        result[0].spaceBefore = piece.spaceBefore
        return Self.carryChosen(from: piece, to: result.map { var p = $0; p.isPinned = piece.isPinned; p.isUserLocked = piece.isUserLocked; return p })
    }

    /// `pieces` with the spacing of `shown`: where `join` would add a space that `shown` does not have
    /// (我要2026), the earlier piece owns its spacing. Nil when `shown` is not these pieces in order.
    private static func spaced(_ pieces: [Piece], like shown: String) -> [Piece]? {
        var pieces = pieces
        var rest = shown[...]
        for i in pieces.indices {
            guard rest.hasPrefix(pieces[i].text) else { return nil }
            rest = rest.dropFirst(pieces[i].text.count)
            guard i + 1 < pieces.count else { break }
            if rest.first == " " {
                rest = rest.dropFirst()
            } else if pieces[i].language == .en || pieces[i + 1].language == .en {
                pieces[i].ownsSpaceAfter = true
            }
        }
        return join(pieces).text == shown ? pieces : nil
    }

    /// Spec 057 Behavior 3 and Spec 036 Behavior 17: every shown piece becomes a fixed boundary; an
    /// unfinished trailing tail (bare Zhuyin still being typed) stays the tail. The one step that keeps
    /// the shown text after a pick, for every platform.
    /// `keepsUnfinished`: the last piece is such a tail too, read as letters (`InlineDraftGrain.isUnfinished`).
    private func pinAllShownPieces(keepsUnfinished: Bool = false) {
        pickAwaitsPin = false
        beforeMarks = nil
        var all = pieces
        let keep = keepsUnfinished ? all.count - 1 : all.lastIndex { !$0.isTail }.map { $0 + 1 } ?? 0
        for i in 0..<keep { all[i].isPinned = true }
        endSelecting()
        cursor = nil
        lastGenerated = nil
        forgetTailAlignment()
        chunkCache = nil
        fixed = Array(all[..<keep])
        let rest = Array(all[keep...])
        if rest.isEmpty {
            tail = []
            candidates = []
            selectedIndex = 0
        } else {
            rebuildTail(rest)
        }
    }

    /// The pinned pieces become `fixed`; an unfinished trailing tail stays the tail and is decoded
    /// again from its own keys, so the next key completes its syllable.
    private func adoptInlinePieces(_ all: [Piece]) {
        let keep = all.lastIndex { $0.isPinned }.map { $0 + 1 } ?? 0
        fixed = Array(all[..<keep])
        let rest = Array(all[keep...])
        if rest.isEmpty {
            tail = []
            candidates = []
            selectedIndex = 0
        } else {
            rebuildTail(rest)
        }
    }

    /// Removes a deleted piece and exactly its keys; later pieces shift left.
    private func removePieceAndKeys(_ all: inout [Piece], at index: Int) {
        let piece = all[index]
        let bytes = Array(buffer.utf8)
        let lo = min(max(piece.start, 0), bytes.count), hi = min(max(piece.end, lo), bytes.count)
        let length = hi - lo
        buffer = String(decoding: bytes[..<lo] + bytes[hi...], as: UTF8.self)
        if wholeSentenceKeyFlags.count >= hi { wholeSentenceKeyFlags.removeSubrange(lo..<hi) }
        all.remove(at: index)
        for i in index..<all.count {
            all[i].start -= length
            all[i].end -= length
        }
    }

    private func makeInlineDraft() -> InlineDraft? {
        let shown = displayPieces
        var grains = inlineGrains(from: shown, keyBase: 0, pieceBase: 0)
        for index in grains.indices.prefix(confirmedDraftPrefixCount) { grains[index].isEditable = false }
        if tailIsUnfinishedSyllable, grains.dropLast().contains(where: \.isEditable) { grains[grains.count - 1].isUnfinished = true }
        return InlineDraft(revision: draftRevision, text: Self.join(shown).text, grains: grains,
                           canUndo: canUndoInlineEdit)
    }

    /// The whole tail is how a Chinese syllable starts, without its tone, and is shown as typed. An English word is none;
    /// one letter is, as in `Decoder.mixedCandidates`.
    private var tailIsUnfinishedSyllable: Bool {
        guard tail.count == 1, !tail[0].isTail, !tail[0].isPunctuation, !tail[0].isFixedBoundary, candidates.indices.contains(selectedIndex) else { return false }
        let keys = tailKeys
        return tail[0].text == keys && (candidates[selectedIndex].source == .literal || keys.utf8.count == 1)
            && startsSyllable(keys)
    }

    /// Grains of `pieces`, spaced exactly like `join`. A piece that is one token keeps its keys; a
    /// piece with several tokens (an unsplittable phrase, mixed text) gives one grain per Chinese
    /// character or ASCII word, with a dictionary reading as lookup keys.
    private func inlineGrains(from list: [Piece], keyBase: Int, pieceBase: Int) -> [InlineDraftGrain] {
        let joined = Self.join(list)
        let utf16 = Array(joined.text.utf16)
        let bytes = Array(buffer.utf8)
        var grains: [InlineDraftGrain] = []
        for (index, piece) in list.enumerated() {
            let lo = min(max(piece.start, 0), bytes.count), hi = min(max(piece.end, lo), bytes.count)
            let keys = String(decoding: bytes[lo..<hi], as: UTF8.self)
            // Tokens: (text, character offset, separator after).
            var tokens: [(text: String, offset: Int, separator: String)] = []
            var word = "", wordStart = 0
            func flush() {
                if !word.isEmpty { tokens.append((word, wordStart, "")); word = "" }
            }
            for (offset, ch) in piece.text.enumerated() {
                if ch.isWhitespace {
                    flush()
                    if tokens.isEmpty { continue }
                    tokens[tokens.count - 1].separator.append(ch)
                } else if ch.isASCII {
                    if word.isEmpty { wordStart = offset }
                    word.append(ch)
                } else {
                    flush()
                    tokens.append((String(ch), offset, ""))
                }
            }
            flush()
            // The space `join` puts after this piece.
            let range = joined.ranges[index]
            let shownLength = piece.text.utf16.count
            if range.count > shownLength, let last = tokens.indices.last {
                let extra = utf16[(range.lowerBound + shownLength)..<range.upperBound]
                tokens[last].separator += String(decoding: extra, as: UTF16.self)
            }
            let whole = tokens.count == 1 && tokens[0].text == piece.text
            for token in tokens {
                let isCJK = token.text.allSatisfy(SegmentCorrectionModel.isCJK)
                let isASCIIWord = token.text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
                let punct = piece.isPunctuation || (!isCJK && !token.text.contains(where: { $0.isLetter || $0.isNumber }))
                let lookup: String
                if whole {
                    lookup = keys
                } else if isCJK, let ch = token.text.first {
                    lookup = decoder.zhuyinReadings(of: ch).first ?? ""
                } else {
                    lookup = ""
                }
                grains.append(InlineDraftGrain(
                    text: token.text, separatorAfter: token.separator, keys: whole ? keys : "",
                    lookupKeys: lookup,
                    language: isCJK ? .zh : (isASCIIWord ? .en : piece.language),
                    isPunctuation: punct, isEditable: !punct && !piece.isTail,
                    isEdited: piece.isLocked,
                    isChosen: !piece.chosen.isDisjoint(with: token.offset ..< token.offset + token.text.count),
                    beamAlternatives: whole ? piece.beamAlternatives : [],
                    pieceIndex: pieceBase + index, characterOffset: token.offset, keyRange: (keyBase + lo)..<(keyBase + hi)))
            }
        }
        return grains
    }

    /// Strips an inter-word space absorbed after an explicit Zhuyin tone key (`3`/`4`/`6`/`7`),
    /// while preserving tone-1 trailing spaces (e.g. `"u "` for 一).
    private static func normalizedZhuyinKeys(_ keys: String) -> String {
        guard keys.hasSuffix(" ") else { return keys }
        let beforeSpace = keys.dropLast().last
        if beforeSpace == "3" || beforeSpace == "4" || beforeSpace == "6" || beforeSpace == "7" {
            return String(keys.dropLast())
        }
        return keys
    }

    private static func trimOuterSpaces(_ s: String, leading: Bool = true, trailing: Bool = true) -> String {
        var sub = s[...]
        if leading { sub = sub.drop(while: \.isWhitespace) }
        if trailing {
            while let last = sub.last, last.isWhitespace { sub = sub.dropLast() }
        }
        return String(sub)
    }

    /// True when `text` is phonetically compatible with Chinese Zhuyin `keys` (either an exact
    /// entry in the full lexicon/user trie, or a non-literal/non-partial decoder candidate).
    private func isPhoneticallyCompatible(_ text: String, forZhuyinKeys keys: String) -> Bool {
        guard !text.isEmpty, !keys.isEmpty else { return false }
        if decoder.containsExactChinese(text, forKeys: keys) { return true }
        return decoder.decode(keys, previousLanguage: .zh).candidates.contains {
            $0.source != .literal && $0.source != .partial && $0.text == text
        }
    }

    /// Attaches deduplicated Beam contextual alternatives (single- and multi-segment) and earliest
    /// disagreement rank to each editable segment of `tail`, enforcing a phonetic sanity guard on
    /// single-syllable Chinese segments so shifted/unrelated characters can never bleed in.
    private func attachBeamAlternatives(from beamTexts: [String]) {
        guard !tail.isEmpty, !beamTexts.isEmpty else { return }
        let detailed = Self.beamSegmentDiffsDetailed(for: tail, beamTexts: beamTexts)
        for i in tail.indices {
            var changed = false
            let rawKeys = String(decoding: buffer.utf8.dropFirst(tail[i].start).prefix(tail[i].end - tail[i].start), as: UTF8.self)
            let pieceKeys = Self.normalizedZhuyinKeys(rawKeys)
            let enforceSingleSyllable = tail[i].language == .zh
                && !tail[i].isPunctuation
                && !tail[i].isTail
                && decoder.isSingleZhuyinSyllable(pieceKeys, includePersonal: false)

            for item in detailed[i].singles {
                if enforceSingleSyllable && !isPhoneticallyCompatible(item.text, forZhuyinKeys: pieceKeys) {
                    continue
                }
                if !tail[i].beamAlternatives.contains(item.text) {
                    tail[i].beamAlternatives.append(item.text)
                    changed = true
                }
                tail[i].minBeamDiffRank = min(tail[i].minBeamDiffRank ?? Int.max, item.rank)
            }

            for item in detailed[i].multis {
                guard i + item.spanCount <= tail.count else { continue }
                let spanSlice = tail[i..<(i + item.spanCount)]
                guard spanSlice.allSatisfy({ $0.language == .zh && !$0.isPunctuation && !$0.isTail }) else { continue }
                let spanKeys = spanSlice.map { p in
                    Self.normalizedZhuyinKeys(String(decoding: buffer.utf8.dropFirst(p.start).prefix(p.end - p.start), as: UTF8.self))
                }.joined()
                let exactMatch = decoder.containsExactChinese(item.text, forKeys: spanKeys)
                let anyCharMatches: Bool = {
                    let chars = Array(item.text)
                    guard chars.count == spanSlice.count else { return false }
                    for (offset, p) in spanSlice.enumerated() {
                        let pk = Self.normalizedZhuyinKeys(String(decoding: buffer.utf8.dropFirst(p.start).prefix(p.end - p.start), as: UTF8.self))
                        if decoder.containsExactChinese(String(chars[offset]), forKeys: pk) { return true }
                    }
                    return false
                }()
                guard exactMatch || anyCharMatches || isPhoneticallyCompatible(item.text, forZhuyinKeys: spanKeys) else {
                    continue
                }
                if let existingIdx = tail[i].multiBeamAlternatives.firstIndex(where: { $0.spanCount == item.spanCount && $0.text == item.text }) {
                    tail[i].multiBeamAlternatives[existingIdx].minRank = min(tail[i].multiBeamAlternatives[existingIdx].minRank, item.rank)
                } else {
                    tail[i].multiBeamAlternatives.append(MultiBeamAlternative(spanCount: item.spanCount, text: item.text, minRank: item.rank))
                    changed = true
                }
                tail[i].minBeamDiffRank = min(tail[i].minBeamDiffRank ?? Int.max, item.rank)
            }

            if changed { tail[i].segmentChoices = nil }
        }
    }

    /// Computes each piece's character range inside `Self.join(pieces).text`, excluding synthetic
    /// inter-segment spaces inserted around English segments.
    private static func characterRanges(of pieces: [Piece]) -> (chars: [Character], ranges: [Range<Int>]) {
        var chars: [Character] = []
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(pieces.count)
        var previous: Piece?
        for piece in pieces {
            if let previous, piece.hasSpace(after: previous) {
                chars.append(" ")
            }
            let start = chars.count
            chars.append(contentsOf: piece.text)
            ranges.append(start..<chars.count)
            previous = piece
        }
        return (chars, ranges)
    }

    /// Weighted LCS match pairs between `base` and `alt` (non-whitespace matches outweigh whitespace
    /// matches so shifted spaces never steal a real character match). Returns matched `(baseIdx, altIdx)`
    /// pairs in strictly increasing order.
    private static func lcsMatches(_ base: [Character], _ alt: [Character]) -> [(Int, Int)] {
        let n = base.count
        let m = alt.count
        guard n > 0, m > 0 else { return [] }
        // Guard DP table size for pathologically long inputs: fall back to shared prefix/suffix anchors.
        if n > 200 || m > 200 {
            let minLen = min(n, m)
            var prefixLen = 0
            while prefixLen < minLen && base[prefixLen] == alt[prefixLen] { prefixLen += 1 }
            var suffixLen = 0
            while suffixLen < minLen - prefixLen && base[n - 1 - suffixLen] == alt[m - 1 - suffixLen] { suffixLen += 1 }
            var pairs: [(Int, Int)] = []
            pairs.reserveCapacity(prefixLen + suffixLen)
            for k in 0..<prefixLen { pairs.append((k, k)) }
            for k in 0..<suffixLen {
                let offset = suffixLen - 1 - k
                pairs.append((n - 1 - offset, m - 1 - offset))
            }
            return pairs
        }
        let width = m + 1
        var dp = [Int](repeating: 0, count: (n + 1) * width)
        for i in stride(from: n - 1, through: 0, by: -1) {
            let row = i * width
            let nextRow = (i + 1) * width
            let b = base[i]
            let w = b.isWhitespace ? 1 : 2
            for j in stride(from: m - 1, through: 0, by: -1) {
                if b == alt[j] {
                    dp[row + j] = w + dp[nextRow + j + 1]
                } else {
                    let down = dp[nextRow + j]
                    let right = dp[row + j + 1]
                    dp[row + j] = down >= right ? down : right
                }
            }
        }
        var pairs: [(Int, Int)] = []
        pairs.reserveCapacity(min(n, m))
        var i = 0, j = 0
        while i < n && j < m {
            if base[i] == alt[j] {
                let w = base[i].isWhitespace ? 1 : 2
                if dp[i * width + j] == w + dp[(i + 1) * width + j + 1] {
                    pairs.append((i, j))
                    i += 1
                    j += 1
                    continue
                }
            }
            if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    private struct PieceBeamDiffs {
        var singles: [(text: String, rank: Int)] = []
        var multis: [(spanCount: Int, text: String, rank: Int)] = []
    }

    /// LCS-aligned Beam diff extraction: isolates true differing hunks between `B_0` (`tail`) and
    /// each Beam candidate `B_k`, mapping each hunk cleanly to either a single segment or a
    /// contiguous `2...4` Chinese multi-segment span (never slicing by naive equal-length index).
    private static func beamSegmentDiffsDetailed(for tail: [Piece], beamTexts: [String]) -> [PieceBeamDiffs] {
        var result = Array(repeating: PieceBeamDiffs(), count: tail.count)
        guard !tail.isEmpty, !beamTexts.isEmpty else { return result }
        let (baseChars, ranges) = characterRanges(of: tail)
        for (offset, beam) in beamTexts.enumerated() {
            let rank = offset + 1
            let altChars = Array(beam)
            guard !altChars.isEmpty, altChars != baseChars else { continue }

            let matches = lcsMatches(baseChars, altChars)
            var hunks: [(baseRange: Range<Int>, altRange: Range<Int>)] = []
            var prevB = 0
            var prevA = 0
            for (bi, aj) in matches {
                if bi > prevB || aj > prevA {
                    hunks.append((prevB..<bi, prevA..<aj))
                }
                prevB = bi + 1
                prevA = aj + 1
            }
            if prevB < baseChars.count || prevA < altChars.count {
                hunks.append((prevB..<baseChars.count, prevA..<altChars.count))
            }

            for hunk in hunks {
                let baseRange = hunk.baseRange
                let altRange = hunk.altRange
                if baseRange.isEmpty {
                    // Pure insertion at `pos`: map to the containing/rightmost touching piece (e.g. App→Apps, 蘋果→青蘋果).
                    let pos = baseRange.lowerBound
                    let rawAlt = String(altChars[altRange])
                    guard !rawAlt.allSatisfy(\.isWhitespace) else { continue }
                    let matching = tail.indices.filter {
                        !tail[$0].isTail && !tail[$0].isPunctuation
                            && ranges[$0].lowerBound <= pos && pos <= ranges[$0].upperBound
                    }
                    guard let i = matching.last else { continue }
                    let segRange = ranges[i]
                    let altPiece = trimOuterSpaces(rawAlt, leading: pos == segRange.lowerBound, trailing: pos == segRange.upperBound)
                    let replacement = String(baseChars[segRange.lowerBound..<pos])
                        + altPiece
                        + String(baseChars[pos..<segRange.upperBound])
                    guard !replacement.isEmpty, replacement != tail[i].text,
                          !replacement.allSatisfy(\.isWhitespace),
                          replacement.count <= tail[i].text.count + 3 else { continue }
                    if !result[i].singles.contains(where: { $0.text == replacement }) {
                        result[i].singles.append((replacement, rank))
                    }
                    continue
                }

                let overlapping = tail.indices.filter {
                    !tail[$0].isTail && !tail[$0].isPunctuation && ranges[$0].overlaps(baseRange)
                }
                if overlapping.count == 1, let i = overlapping.first {
                    let segRange = ranges[i]
                    let diffStart = max(baseRange.lowerBound, segRange.lowerBound)
                    let diffEnd = min(baseRange.upperBound, segRange.upperBound)
                    let rawAlt = String(altChars[altRange])
                    let altPiece = trimOuterSpaces(
                        rawAlt,
                        leading: diffStart == segRange.lowerBound,
                        trailing: diffEnd == segRange.upperBound
                    )
                    let replacement = String(baseChars[segRange.lowerBound..<diffStart])
                        + altPiece
                        + String(baseChars[diffEnd..<segRange.upperBound])
                    guard !replacement.isEmpty, replacement != tail[i].text,
                          !replacement.allSatisfy(\.isWhitespace),
                          replacement.count <= tail[i].text.count + 3 else { continue }
                    if !result[i].singles.contains(where: { $0.text == replacement }) {
                        result[i].singles.append((replacement, rank))
                    }
                } else if overlapping.count >= 2 && overlapping.count <= 4,
                          let firstIdx = overlapping.first,
                          let lastIdx = overlapping.last,
                          lastIdx - firstIdx + 1 == overlapping.count,
                          overlapping.allSatisfy({ tail[$0].language == .zh }) {
                    let spanStart = ranges[firstIdx].lowerBound
                    let spanEnd = ranges[lastIdx].upperBound
                    let diffStart = max(baseRange.lowerBound, spanStart)
                    let diffEnd = min(baseRange.upperBound, spanEnd)
                    let rawAlt = String(altChars[altRange])
                    let altPiece = trimOuterSpaces(
                        rawAlt,
                        leading: diffStart == spanStart,
                        trailing: diffEnd == spanEnd
                    )
                    let replacement = String(baseChars[spanStart..<diffStart])
                        + altPiece
                        + String(baseChars[diffEnd..<spanEnd])
                    let origSpanText = overlapping.map { tail[$0].text }.joined()
                    guard !replacement.isEmpty, replacement != origSpanText,
                          !replacement.allSatisfy(\.isWhitespace),
                          replacement.count <= origSpanText.count + 2 else { continue }
                    let spanCount = overlapping.count
                    if !result[firstIdx].multis.contains(where: { $0.spanCount == spanCount && $0.text == replacement }) {
                        result[firstIdx].multis.append((spanCount, replacement, rank))
                    }
                }
            }
        }
        return result
    }

    /// Aligns Key2Text Beam candidates (`B_1..B_k`) against the split editable segments of the
    /// active sentence (`B_0`), returning both per-segment deduplicated alternatives and the
    /// 1-based rank of the earliest Beam candidate that disagreed on each segment.
    static func beamSegmentDiffs(for tail: [Piece], beamTexts: [String]) -> [(alternatives: [String], minRank: Int?)] {
        beamSegmentDiffsDetailed(for: tail, beamTexts: beamTexts).map { entry in
            (alternatives: entry.singles.map(\.text), minRank: entry.singles.map(\.rank).min())
        }
    }

    static func beamSegmentAlternatives(for tail: [Piece], beamTexts: [String]) -> [[String]] {
        beamSegmentDiffs(for: tail, beamTexts: beamTexts).map(\.alternatives)
    }

    private static func containsCJKOrZhuyin(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3100...0x312F,   // Bopomofo
                 0x31A0...0x31BF,   // Bopomofo Extended
                 0x3400...0x4DBF,   // CJK Extension A
                 0x4E00...0x9FFF,   // CJK Unified Ideographs
                 0xF900...0xFAFF,   // CJK Compatibility Ideographs
                 0x20000...0x2FA1F: // CJK Extensions B–F & Compatibility Supplement
                return true
            default:
                return false
            }
        }
    }

    /// The protected literal already has its own span. Recover the preceding rule-engine
    /// spans for review when they preserve the chosen text and every key boundary.
    private func splitChunkedFallbackPrefixForReview() {
        let keys = tailKeys
        guard keys.utf8.count > Self.decoderMaxKeys, tail.count == 2, tail[0].language == .zh,
              tail[1].language == .en, candidates.indices.contains(selectedIndex),
              candidates[selectedIndex].source == .partial else { return }
        let prefix = tail[0]
        let prefixKeyCount = prefix.end - prefix.start
        var modelPiece: Piece?
        if let anchor = lastGenerated, anchor.fixedCount == fixed.count, keys.hasPrefix(anchor.tailKeys) {
            let end = prefix.start + anchor.tailKeys.utf8.count
            guard end < prefix.end else { return }
            modelPiece = Piece(start: prefix.start, end: end, text: anchor.primary,
                               language: Self.inferredLanguage(for: anchor.primary), isTail: false)
        }
        let start = modelPiece?.end ?? prefix.start
        let ruleKeys = String(decoding: keys.utf8.prefix(prefixKeyCount).dropFirst(start - prefix.start), as: UTF8.self)
        let rulePieces = decodeSegmentedPieces(ruleKeys, baseOffset: start,
                                               previousLanguage: modelPiece?.language ?? tailLanguage,
                                               precedingText: tailPrecedingText + (modelPiece?.text ?? ""))
        let pieces = (modelPiece.map { [$0] } ?? []) + rulePieces
        guard pieces.count > 1, pieces.first?.start == prefix.start, pieces.last?.end == prefix.end,
              var aligned = Self.alignText(prefix.text, onto: pieces) else { return }
        aligned[0].spaceBefore = prefix.spaceBefore
        let splitTail = aligned + [tail[1]]
        guard Self.join(fixed + splitTail).text == markedText else { return }
        tail = splitTail
    }

    /// Splits a monolithic Key2Text `.generated` (or >32-key `.partial`) tail into editable
    /// segments on `←` or `Tab` so segment editing works across the whole sentence while
    /// preserving every already-correct Key2Text character.
    private func splitMonolithicTailIfNeeded() {
        guard tail.count == 1, let single = tail.first, !single.isTail,
              candidates.indices.contains(selectedIndex) else { return }
        let source = candidates[selectedIndex].source
        guard source == .generated || source == .partial else { return }
        defer { tail[0].spaceBefore = single.spaceBefore }
        let keys = tailKeys
        guard !keys.isEmpty else { return }

        let rulePieces = decodeSegmentedPieces(
            keys,
            baseOffset: tailStart,
            previousLanguage: tailLanguage,
            precedingText: tailPrecedingText
        )
        if rulePieces.count > 1 {
            if let aligned = Self.alignText(single.text, onto: rulePieces), alignedPiecesSpellWords(aligned, onto: rulePieces) {
                // Spec 056 Behavior 12: the rule pieces' lengths can put a character on keys that are
                // not its reading (以教 on `ur`|`ul4`). Then a split whose every syllable is its
                // character's reading (`u`|`rul4`) wins; otherwise the alignment stays.
                if single.language == .zh, single.text.count > 1, !alignedPiecesMatchReadings(aligned),
                   let syllablePieces = splitIntoSyllablePieces(text: single.text, keys: keys, baseOffset: tailStart),
                   alignedPiecesMatchReadings(syllablePieces) {
                    tail = syllablePieces
                    return
                }
                // The same for a sentence with English or digits: its words are found in the keys first.
                if !alignedPiecesMatchReadings(aligned), let mixed = splitMixedPiece(single), alignedPiecesMatchReadings(mixed) {
                    tail = mixed
                    return
                }
                tail = aligned
                return
            }
            // Spec 056 Behavior 12: the keys still split into one syllable per shown character
            // (toneless `urul4` for 以教): keep the generated text and split it.
            if single.language == .zh, single.text.count > 1,
               let syllablePieces = splitIntoSyllablePieces(text: single.text, keys: keys, baseOffset: tailStart) {
                tail = syllablePieces
                return
            }
        }
        // The rule engine read some keys as other words (森 for `npm`, ㄉ玵 for `2026`). Its words are
        // never shown instead: split the shown text itself, or leave it in one piece.
        if let pieces = splitMixedPiece(single) ?? splitAroundOtherReading(single.text, rulePieces: rulePieces) {
            tail = pieces
            return
        }
        // Fallback when rule engine merged a multi-char generated phrase into 1 segment:
        // split by Zhuyin tone boundaries if syllable count matches character count.
        if single.language == .zh, single.text.count > 1,
           let syllablePieces = splitIntoSyllablePieces(text: single.text, keys: keys, baseOffset: tailStart) {
            tail = syllablePieces
        }
    }

    /// A Chinese sentence with a word that its keys do not spell (生育 on `npm`): the rule engine's words at
    /// both ends stay where the shown characters are their keys' readings, and the rest is one piece
    /// (先跑｜生育｜安裝). Nil when no word at either end fits.
    private func splitAroundOtherReading(_ shown: String, rulePieces: [Piece]) -> [Piece]? {
        let chars = Array(shown)
        guard chars.allSatisfy(SegmentCorrectionModel.isCJK) else { return nil }
        func word(_ range: Range<Int>, on rule: Piece) -> Piece? {
            guard rule.language == .zh, !rule.isTail, chars[range].allSatisfy({ !decoder.zhuyinReadings(of: $0).isEmpty }) else { return nil }
            let piece = Piece(start: rule.start, end: rule.end, text: String(chars[range]), language: .zh, isTail: false)
            return alignedPiecesMatchReadings([piece]) ? piece : nil
        }
        var head: [Piece] = [], end: [Piece] = []
        var rules = rulePieces[...]
        var lower = 0, upper = chars.count
        // At least one character and one rule piece stay in the middle.
        while rules.count > 1, let rule = rules.first, lower + rule.text.count < upper,
              let piece = word(lower..<(lower + rule.text.count), on: rule) {
            head.append(piece)
            lower += rule.text.count
            rules.removeFirst()
        }
        while rules.count > 1, let rule = rules.last, upper - rule.text.count > lower,
              let piece = word((upper - rule.text.count)..<upper, on: rule) {
            end.insert(piece, at: 0)
            upper -= rule.text.count
            rules.removeLast()
        }
        guard !head.isEmpty || !end.isEmpty, let first = rules.first, let last = rules.last else { return nil }
        let middle = Piece(start: first.start, end: last.end, text: String(chars[lower..<upper]), language: .zh, isTail: false)
        return head + [middle] + end
    }

    /// TB23: splits each unlocked multi-character Chinese tail piece (any source: Key2Text,
    /// lexicon, learned, user) into single-syllable pieces when its keys align 1:1 with its
    /// characters. A piece whose keys do not align (dropped-key typos) stays whole. Returns, for
    /// each old tail index, the range of new tail indices it became.
    @discardableResult
    private func splitMultiCharacterTailPieces() -> [ClosedRange<Int>] {
        var result: [Piece] = []
        var ranges: [ClosedRange<Int>] = []
        for piece in tail {
            let first = result.count
            if piece.language == .zh, !piece.isTail, !piece.isPunctuation, !piece.isLocked, piece.text.count > 1 {
                let keys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
                if var split = splitIntoSyllablePieces(text: piece.text, keys: keys, baseOffset: piece.start) {
                    split[split.count - 1].ownsSpaceAfter = piece.ownsSpaceAfter
                    split[0].spaceBefore = piece.spaceBefore
                    result.append(contentsOf: split)
                    ranges.append(first...(result.count - 1))
                    continue
                }
            }
            result.append(piece)
            ranges.append(first...first)
        }
        if result.count != tail.count { tail = result }
        return ranges
    }

    /// TB23: `←`/`→` while the candidate list is open (from `↓`, `↑` or `Tab`) walk single
    /// characters and keep the list open on the new stop. A word segment under the cursor (or the
    /// whole sentence, when the list is the sentence list) is split into characters first and is
    /// treated as standing on its last character: `←` lands on the character before it, `→` on the
    /// next stop after it (or its last character at the end). Nothing is committed, and the
    /// highlighted sentence stays as it is.
    private func walkCharactersWithListOpen(left: Bool) -> Response {
        let consumed = Response(consumed: true, commit: nil)
        guard !buffer.isEmpty else { return pass() }
        let span: ClosedRange<Int>
        var indicesMoved = false
        if let current = cursor {
            commitActiveSelectionMergeIfNeeded()
            endSelecting()
            var lower = current
            var upper = current
            if current >= fixed.count {
                let offset = fixed.count
                let before = tail.count
                let ranges = splitMultiCharacterTailPieces()
                if tail.count != before {
                    indicesMoved = true
                    reattachBeamAlternativesAfterSplit()
                    editJumpHistory.removeAll()
                    visitedUncertainSegments.removeAll()
                }
                let r = ranges[current - offset]
                lower = r.lowerBound + offset
                upper = r.upperBound + offset
            }
            span = lower...upper
        } else {
            // The highlighted sentence is kept (I30); its characters become the stops.
            endSelecting()
            prepareSegmentsForReview(perCharacter: true)
            let stops = editableStops
            guard let first = stops.first, let last = stops.last else { return consumed }
            span = first...last
            // Like a `Tab` entry: the first `Esc` returns to the sentence, the second clears.
            enteredCursorViaTab = true
            visitedUncertainSegments.removeAll()
            editJumpHistory.removeAll()
        }
        let stops = editableStops
        let target = left
            ? (stops.last { $0 < span.upperBound } ?? stops.first { $0 >= span.lowerBound })
            : (stops.first { $0 > span.upperBound } ?? stops.last { $0 <= span.upperBound })
        guard let target else { return consumed }
        if !indicesMoved, let previous = cursor, previous != target { recordJumpHistory(previous) }
        cursor = target
        visitedUncertainSegments.insert(target)
        beginSegmentSelecting(at: target)
        isSelecting = true
        return consumed
    }

    /// After a tail split: drops cached choices and multi-segment Beam spans (their segment counts
    /// changed) and attaches the Key2Text Beam alternatives again to the new pieces.
    private func reattachBeamAlternativesAfterSplit() {
        for i in fixed.indices { fixed[i].segmentChoices = nil }
        for i in tail.indices {
            tail[i].segmentChoices = nil
            tail[i].multiBeamAlternatives = []
        }
        if tailIsConvertible, let anchor = lastGenerated, anchor.fixedCount == fixed.count, anchor.tailKeys == tailKeys {
            attachBeamAlternatives(from: anchor.texts)
        }
    }

    /// Decodes `keys` of any length into contiguous rule-engine `Piece`s with UTF-8 offsets
    /// starting at `baseOffset` and ending at `baseOffset + keys.utf8.count`.
    private func decodeSegmentedPieces(_ keys: String, baseOffset: Int, previousLanguage: Language?, precedingText: String) -> [Piece] {
        let bytes = Array(keys.utf8)
        guard !bytes.isEmpty else { return [] }
        if bytes.count <= Self.decoderMaxKeys {
            return decodeSingleChunkPieces(keys, baseOffset: baseOffset, previousLanguage: previousLanguage, precedingText: precedingText)
        }
        var result: [Piece] = []
        var lang = previousLanguage
        var runningPreceding = precedingText
        var offset = 0
        while offset < bytes.count {
            let remaining = bytes.count - offset
            let step: Int
            let literalRun: Bool
            if remaining <= Self.decoderMaxKeys {
                step = remaining
                literalRun = false
            } else {
                let limit = offset + Self.decoderMaxKeys
                var split: Int?
                for i in stride(from: limit - 1, through: offset, by: -1) {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 {
                        split = i - offset + 1
                        break
                    }
                }
                if let split {
                    step = split
                    literalRun = false
                } else {
                    var end = limit
                    while end < bytes.count {
                        let b = bytes[end]
                        end += 1
                        if b == 0x20 { break }
                    }
                    step = end - offset
                    literalRun = true
                }
            }
            let chunkStart = baseOffset + offset
            let chunk = String(decoding: bytes[offset..<(offset + step)], as: UTF8.self)
            let leadingSpaces = chunk.prefix { $0 == " " }.utf8.count
            let trimmed = String(chunk.dropFirst(leadingSpaces))
            if leadingSpaces > 0, !result.isEmpty {
                result[result.count - 1].end += leadingSpaces
            }
            let chunkPieces: [Piece]
            let isFinalChunk = (offset + step) >= bytes.count
            if literalRun {
                let start = result.isEmpty ? chunkStart : chunkStart + leadingSpaces
                let text = result.isEmpty ? chunk : trimmed
                chunkPieces = text.isEmpty ? [] : [Piece(start: start, end: chunkStart + step, text: text, language: .en, isTail: false)]
            } else if trimmed.isEmpty {
                chunkPieces = result.isEmpty ? [Piece(start: chunkStart, end: chunkStart + step, text: chunk, language: lang ?? .en, isTail: false)] : []
            } else {
                let pieceBase = result.isEmpty && leadingSpaces > 0 ? chunkStart : chunkStart + leadingSpaces
                var decoded = decodeSingleChunkPieces(trimmed, baseOffset: chunkStart + leadingSpaces, previousLanguage: lang, precedingText: runningPreceding)
                if pieceBase < chunkStart + leadingSpaces, !decoded.isEmpty {
                    decoded[0].start = pieceBase
                }
                // Non-final chunks are interior clauses, never an unfinished end-of-buffer tail.
                if !isFinalChunk {
                    decoded = decoded.map { p in
                        p.isTail ? Piece(start: p.start, end: p.end, text: p.text, language: p.language, isTail: false) : p
                    }
                }
                chunkPieces = decoded
            }
            result.append(contentsOf: chunkPieces)
            if let last = chunkPieces.last {
                lang = last.language
                runningPreceding = String((runningPreceding + Self.join(chunkPieces).text).suffix(20))
            }
            offset += step
        }
        if !result.isEmpty, result[result.count - 1].end < baseOffset + bytes.count {
            result[result.count - 1].end = baseOffset + bytes.count
        }
        return result
    }

    private func decodeSingleChunkPieces(_ keys: String, baseOffset: Int, previousLanguage: Language?, precedingText: String) -> [Piece] {
        let decoded = decoder.decodeInDraft(keys, previousLanguage: previousLanguage, precedingText: precedingText,
                                            rankings: draftRankings).candidates
        let candidate = decoded.first(where: { $0.segments.count > 1 }) ?? decoded.first
        let end = baseOffset + keys.utf8.count
        guard let candidate else {
            return [Piece(start: baseOffset, end: end, text: keys, language: .en, isTail: false)]
        }
        var result: [Piece] = []
        var start = baseOffset
        for segment in candidate.segments {
            let segEnd = baseOffset + segment.end
            guard segEnd > start, segEnd <= end else { continue }
            result.append(Piece(start: start, end: segEnd, text: segment.text, language: segment.language, isTail: segment.isTail))
            start = segEnd
        }
        if !result.isEmpty, result[result.count - 1].end < end {
            result[result.count - 1].end = end
        }
        if result.count > 1, result.first?.start == baseOffset, result.last?.end == end {
            return result
        }
        // Fallback for chunks containing both valid Zhuyin and a raw unparseable/typo run (e.g.
        // `長句子裡眼睛1aul3nji3`): when the full chunk collapses to a single `.literal` candidate,
        // split along Zhuyin tone/space boundaries so decoded Chinese words and the literal run
        // become separate editable segments instead of highlighting the entire sentence as one block.
        if candidate.source == .literal || result.count <= 1,
           let splitFallback = decodeChunkByToneBoundaries(keys, baseOffset: baseOffset, previousLanguage: previousLanguage, precedingText: precedingText),
           splitFallback.count > 1 {
            return splitFallback
        }
        guard !result.isEmpty, result.first?.start == baseOffset, result.last?.end == end else {
            return [Piece(start: baseOffset, end: end, text: candidate.text, language: candidate.language, isTail: false)]
        }
        return result
    }

    private func decodeChunkByToneBoundaries(_ keys: String, baseOffset: Int, previousLanguage: Language?, precedingText: String) -> [Piece]? {
        let bytes = Array(keys.utf8)
        var spans: [(Int, Int)] = []
        var start = 0
        for (i, b) in bytes.enumerated() {
            if b == 0x20 || b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 {
                spans.append((start, i + 1))
                start = i + 1
            }
        }
        if start < bytes.count {
            spans.append((start, bytes.count))
        }
        guard spans.count > 1 else { return nil }
        var pieces: [Piece] = []
        var lang = previousLanguage
        var runningPreceding = precedingText
        var hasDecoded = false
        for (s, e) in spans {
            let subKeys = String(decoding: bytes[s..<e], as: UTF8.self)
            let top = decoder.decodeInDraft(subKeys, previousLanguage: lang, precedingText: runningPreceding,
                                             rankings: draftRankings).candidates.first
            let isLit = (top == nil || top?.source == .literal || top?.source == .partial)
            if isLit {
                // Coalesce adjacent raw literal spans (e.g. `1aul3` + `nji3` -> `1aul3nji3`) into one token.
                if let last = pieces.last, last.language == .en, last.text == String(decoding: bytes[(last.start - baseOffset)..<(last.end - baseOffset)], as: UTF8.self) {
                    pieces[pieces.count - 1].end = baseOffset + e
                    pieces[pieces.count - 1].text += subKeys
                } else {
                    pieces.append(Piece(start: baseOffset + s, end: baseOffset + e, text: subKeys, language: .en, isTail: false))
                }
                lang = .en
            } else if let top {
                hasDecoded = true
                pieces.append(Piece(start: baseOffset + s, end: baseOffset + e, text: top.text, language: top.language, isTail: false))
                lang = top.language
                runningPreceding = String((runningPreceding + top.text).suffix(20))
            }
        }
        guard hasDecoded, pieces.count > 1 else { return nil }
        return pieces
    }

    /// Aligns `shown` (e.g. Key2Text output) onto `rulePieces`'s key spans, preserving every
    /// character of `shown` whenever character counts match (accounting for spaces `Self.join`
    /// inserts around English segments).
    private static func alignText(_ shown: String, onto rulePieces: [Piece]) -> [Piece]? {
        guard rulePieces.count > 1 else { return nil }
        var idx = shown.startIndex
        var aligned: [Piece] = []
        aligned.reserveCapacity(rulePieces.count)
        var previous: Piece?
        for piece in rulePieces {
            if let previous, !piece.isTail, piece.language == .en || previous.language == .en {
                guard idx < shown.endIndex, shown[idx] == " " else { return nil }
                idx = shown.index(after: idx)
            }
            let len = piece.text.count
            guard let end = shown.index(idx, offsetBy: len, limitedBy: shown.endIndex) else { return nil }
            let slice = String(shown[idx..<end])
            aligned.append(Piece(start: piece.start, end: piece.end, text: slice, language: piece.language, isTail: piece.isTail))
            idx = end
            previous = piece
        }
        guard idx == shown.endIndex, Self.join(aligned).text == shown else { return nil }
        return aligned
    }

    /// Spec 043 KX64: true when the tail is only letters, `text` is only Chinese, every character has a reading, and those
    /// readings are the keys, tones ignored. `-g` is not toneless Zhuyin, and an unknown character is not a match.
    private func readsAsTypedKeys(_ text: String) -> Bool {
        let keys = tailKeys.utf8
        guard !keys.isEmpty, keys.allSatisfy({ (97...122).contains($0) }), !text.isEmpty,
              text.allSatisfy({ SegmentCorrectionModel.isCJK($0) && !decoder.zhuyinReadings(of: $0).isEmpty }) else { return false }
        return alignedPiecesMatchReadings([Piece(start: tailStart, end: buffer.utf8.count, text: text, language: .zh, isTail: false)])
    }

    /// Spec 043 KX64: the typed letters while Chinese that reads as them is shown (dj → 哭). The rail of the iPhone keeps
    /// them within reach. 2 to 12 letters, as in `ambiguousVerbatimCandidate`. Nil when a part is locked: the chips are then
    /// of the rest only.
    public var typedLettersBehindChinese: String? {
        guard usesConfirmedDraftRail, fixed.isEmpty, cursor == nil, (2...12).contains(tailKeys.utf8.count), candidates.indices.contains(selectedIndex),
              readsAsTypedKeys(candidates[selectedIndex].text), segmentRest() == nil else { return nil }
        return tailKeys
    }

    /// Spec 056 Behavior 12: false when an aligned all-Chinese piece sits on keys that do not split
    /// into its characters' readings (tone ignored). Pieces it cannot judge (English, mixed, a
    /// character without a known reading) count as matching.
    private func alignedPiecesMatchReadings(_ pieces: [Piece]) -> Bool {
        let bytes = Array(buffer.utf8)
        return pieces.allSatisfy { piece in
            let chars = Array(piece.text)
            guard piece.language == .zh, !piece.isTail, !chars.isEmpty, chars.allSatisfy(SegmentCorrectionModel.isCJK),
                  chars.allSatisfy({ !decoder.zhuyinReadings(of: $0).isEmpty }) else { return true }
            let lo = min(max(piece.start, 0), bytes.count)
            let hi = min(max(piece.end, lo), bytes.count)
            let keys = String(decoding: bytes[lo..<hi], as: UTF8.self)
            guard let syllables = SegmentCorrectionModel.zhuyinSyllables(keys, count: chars.count, text: chars,
                                                                           lexicon: decoder),
                  syllables.count == chars.count else { return false }
            return zip(syllables, chars).allSatisfy { syllable, ch in
                let base = SegmentCorrectionModel.toneless(syllable)
                return decoder.zhuyinReadings(of: ch).contains { SegmentCorrectionModel.toneless($0) == base }
            }
        }
    }

    /// Spec 036 Behavior 2: false when an aligned piece with English or digits sits on other keys than its own
    /// (2 on a Space): its keys must spell it. A word of letters may differ where the rule engine read a word
    /// too (the model corrected a slip); a piece that mixes Chinese and English never fits.
    private func alignedPiecesSpellWords(_ pieces: [Piece], onto rulePieces: [Piece]) -> Bool {
        zip(pieces, rulePieces).allSatisfy { piece, rule in
            // Chinese on a word that the rule engine reads as English: only `splitMixedPiece` can tell its keys.
            guard Self.hasASCIIWord(piece.text) else { return rule.language == .zh || !piece.text.contains(where: SegmentCorrectionModel.isCJK) }
            let word = piece.text.lowercased()
            if word.filter({ $0 != " " }) == keys(of: piece).lowercased().filter({ $0 != " " }) { return true }
            return rule.language == .en && word.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "'") }
        }
    }

    private static func hasASCIIWord(_ text: String) -> Bool {
        text.contains { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Spec 056 Behavior 12: one piece per character. Tone-key boundaries first; when they do not
    /// give one syllable per character (toneless or partly toned `urul4` for 以教), the Dachen
    /// slot-order split shared with the segment panel (`SegmentCorrectionModel.zhuyinSyllables`).
    /// The slot-order split is used only when every syllable, without its tone, is a reading of
    /// its character, so a guessed phrase (`npm` shown as 生育) stays whole and keeps the Item #179
    /// `npm` choice. Personal-memory alignment keeps the strict tone-key split only.
    /// Nil for a text with a digit or letter: it is no syllable, and counting would put it on its neighbour's
    /// keys (the 2 of 我要23 on the Space of `ji3ul4 23`).
    private func splitIntoSyllablePieces(text: String, keys: String, baseOffset: Int) -> [Piece]? {
        guard !Self.hasASCIIWord(text) else { return nil }
        if let strict = splitByZhuyinSyllables(text: text, keys: keys, baseOffset: baseOffset) { return strict }
        let chars = Array(text)
        guard chars.count > 1, chars.allSatisfy(SegmentCorrectionModel.isCJK),
              let syllables = SegmentCorrectionModel.zhuyinSyllables(keys, count: chars.count, text: chars, lexicon: decoder),
              syllables.count == chars.count,
              zip(syllables, chars).allSatisfy({ syllable, ch in
                  let base = SegmentCorrectionModel.toneless(syllable)
                  return decoder.zhuyinReadings(of: ch).contains { SegmentCorrectionModel.toneless($0) == base }
              }) else { return nil }
        // The syllables cover the keys after any leading spaces; the first piece keeps those spaces.
        let leading = keys.prefix { $0 == " " }.utf8.count
        var start = baseOffset
        var end = baseOffset + leading
        var pieces: [Piece] = []
        for (syllable, ch) in zip(syllables, chars) {
            end += syllable.utf8.count
            pieces.append(Piece(start: start, end: end, text: String(ch), language: .zh, isTail: false))
            start = end
        }
        guard end == baseOffset + keys.utf8.count else { return nil }
        return pieces
    }

    func splitByZhuyinSyllables(text: String, keys: String, baseOffset: Int) -> [Piece]? {
        let bytes = keys.utf8
        var spans: [(Int, Int)] = []
        var start = 0
        if let ends = decoder.zhuyinSyllableEnds(for: keys) {
            for end in ends {
                spans.append((baseOffset + start, baseOffset + end))
                start = end
            }
        } else {
            for (i, b) in bytes.enumerated() {
                if b == 0x20 || b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 {
                    spans.append((baseOffset + start, baseOffset + i + 1))
                    start = i + 1
                }
            }
        }
        if start < bytes.count {
            spans.append((baseOffset + start, baseOffset + bytes.count))
        }
        guard spans.count == text.count, spans.count > 1 else { return nil }
        return zip(spans, text).map { span, ch in
            Piece(start: span.0, end: span.1, text: String(ch), language: .zh, isTail: false)
        }
    }

    /// Preserve the cuts the aligner can prove before contextual rewriting changes the readings.
    /// Grains between uncertain cuts still share one piece and cannot acquire guessed key spans.
    private func splitAtCertainKeyBoundaries(text: String, keys: String, baseOffset: Int) -> [Piece]? {
        let characters = Array(text)
        guard characters.allSatisfy(SegmentCorrectionModel.isCJK) else { return nil }
        let tokens = characters.map {
            SegmentKeyAligner.Token(spellings: decoder.zhuyinReadings(of: $0).map { Array($0.utf8) }, isEnglish: false)
        }
        guard let spans = SegmentKeyAligner.align(tokens, keys: Array(keys.utf8)) else { return nil }
        let cuts = spans.indices.dropLast().filter { spans[$0].endIsCertain }
        guard !cuts.isEmpty else { return nil }
        var first = 0
        return (cuts + [spans.count - 1]).map { last in
            let start = baseOffset + spans[first].range.lowerBound
            let end = baseOffset + spans[last].range.upperBound
            let piece = Piece(start: start, end: end, text: String(characters[first...last]), language: .zh, isTail: false)
            first = last + 1
            return piece
        }
    }

    /// The buffer changed: decode the tail again; the cursor returns to the end (Spec 036 Behavior 2, 8).
    private func resetSelection() {
        selectedIndex = 0
        endSelecting()
        cursor = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        for i in fixed.indices { fixed[i].segmentChoices = nil }
    }

    private func refresh() {
        resetSelection()
        let wholeSentence = usesWholeSentence
        if !wholeSentence {
            lastGenerated = nil
            if !usesConfirmedDraftRail {
                forgetTailAlignment()
            }
        }
        let keys = tailKeys
        if let anchor = lastGenerated, anchor.fixedCount != fixed.count || !keys.hasPrefix(anchor.tailKeys) {
            lastGenerated = nil
        }
        if tailAlignments.contains(where: { $0.fixedCount != fixed.count }) {
            forgetTailAlignment()
        }
        guard !keys.isEmpty else {
            forgetTailAlignment()
            candidates = []
            syncTail()
            return
        }
        if PureDigitVerbatimGuard.isProtected(keys) {
            lastGenerated = nil
        }
        if let slice = alignedSlice {
            answeredBackspaceKeys = nil
            let shown = displayForTailAlignment(slice, keys: keys)
            // While Backspace deletes, the kept text is the only answer (KX55). Once the user types again, the other
            // readings come back behind it, so the original candidate can still be picked (KX53). Without the
            // whole-sentence rules Space may take a complete candidate (X14), so there the kept text stays alone.
            let others = wholeSentence && !backspaceLocked ? ordinaryCandidates(for: keys, wholeSentence: true) : []
            candidates = [shown] + others.filter { $0.text != shown.text }
            syncTail()
            return
        }
        if let anchor = divergedAlignmentAnchor(for: keys) {
            candidates = anchoredCandidates(anchor: anchor)
            syncTail()
            return
        }
        candidates = ordinaryCandidates(for: keys, wholeSentence: wholeSentence)
        syncTail()
    }

    /// The tail's candidates when no kept text decides them.
    private func ordinaryCandidates(for keys: String, wholeSentence: Bool) -> [Candidate] {
        if wholeSentence, canConvertActiveTail, let anchor = lastGenerated,
           keys == anchor.tailKeys || (keys.utf8.count > Self.decoderMaxKeys && keys.hasPrefix(anchor.tailKeys)) {
            return anchoredCandidates(anchor: anchor)
        }
        let decoded = decodedCandidates(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText, useCache: true)
        if let anchor = chineseAnchor, !readsAll(keys, decoded.first) {
            return anchoredCandidates(anchor: anchor, decoded: decoded)
        }
        return decoded
    }

    // MARK: - Spec 043 Behavior 10 (KX55–KX62): Key-aligned Backspace preservation & pronunciation guard

    private func forgetTailAlignment() {
        tailAlignments = []
        backspaceLocked = false
    }

    /// The part of the aligned text that the tail's keys still cover; nil: the tail is not shown from an alignment.
    private var alignedSlice: TailKeySlice? {
        guard !tailAlignments.isEmpty, canConvertActiveTail, !isEnglishMode, !isSecureInput(), !bufferTaintedBySecureInput
        else { return nil }
        let keys = tailKeys
        guard !keys.isEmpty else { return nil }
        return tailAlignments.first { $0.fixedCount == fixed.count && $0.originalKeys.hasPrefix(keys) }?.slice(for: keys)
    }

    /// An alignment covers the tail's keys, also after a pick, when `alignedSlice` is nil.
    private var showsKeptText: Bool {
        let keys = tailKeys
        return tailAlignments.contains { $0.fixedCount == fixed.count && $0.originalKeys.hasPrefix(keys) }
    }

    private var activeBackspaceSlice: TailKeySlice? { backspaceLocked ? alignedSlice : nil }

    /// True when Backspace is preserving an intact left prefix and an unconstrained pause decode must not run.
    public var suppressesUnconstrainedPauseDecode: Bool {
        guard let slice = activeBackspaceSlice else { return false }
        if PureDigitVerbatimGuard.isProtected(tailKeys) { return true }
        let hasPrefix = !fixed.isEmpty || !slice.prefixText.isEmpty
        if hasPrefix { return true }
        return !slice.deletingChinese || !canStandAloneAsChineseSyllable(slice.remKeys)
    }

    /// Forced-prefix decode for only the deleted Chinese syllable at the end of a backspaced draft,
    /// keeping the untouched left characters fixed (KX56, KX59, KX60). Nil at exact boundaries,
    /// for bare non-standalone initials, for protected pure-digit buffers, or for English/digit/URL tails.
    public var backspaceForcedDecodeRequest: SegmentForcedDecodeRequest? {
        guard let slice = activeBackspaceSlice, !slice.remKeys.isEmpty, slice.deletingChinese,
              !PureDigitVerbatimGuard.isProtected(tailKeys),
              canStandAloneAsChineseSyllable(slice.remKeys),
              answeredBackspaceKeys != tailKeys,
              !isSelecting, cursor == nil, !fixed.contains(where: \.isPunctuation),
              buffer.utf8.count <= SegmentForcedDecodeRequest.maxKeys else { return nil }
        let fixedText = Self.trimOuterSpaces(Self.join(fixed).text, leading: false, trailing: true)
        let fullPrefix: String
        if fixedText.isEmpty {
            fullPrefix = slice.prefixText
        } else if slice.prefixText.isEmpty {
            fullPrefix = fixedText
        } else {
            let needsSpace = (fixedText.unicodeScalars.last?.isASCII == true) != (slice.prefixText.unicodeScalars.first?.isASCII == true)
            fullPrefix = fixedText + (needsSpace ? " " : "") + slice.prefixText
        }
        guard !fullPrefix.isEmpty else { return nil }
        return SegmentForcedDecodeRequest(keys: buffer, prefix: fullPrefix, tailKeys: tailKeys, revision: draftRevision)
    }

    /// Applies a forced-prefix decode reply for a deleted Chinese tail syllable (KX56, KX60).
    /// Shares pronunciation validation with unconstrained replies; keeps Zhuyin when no candidate matches.
    @discardableResult
    public func applyBackspaceForcedDecode(_ suffixes: [String]?, for request: SegmentForcedDecodeRequest) -> Bool {
        guard backspaceForcedDecodeRequest == request, let slice = activeBackspaceSlice else { return false }
        guard let suffixes, let valid = matchingDeletedTailCharacter(in: suffixes, remKeys: slice.remKeys) else {
            return false
        }
        return commitBackspaceResolvedTail(valid, slice: slice)
    }

    private func applyUnconstrainedBackspaceReply(_ unique: [String], slice: TailKeySlice) -> Bool {
        guard !slice.remKeys.isEmpty, slice.deletingChinese,
              !PureDigitVerbatimGuard.isProtected(tailKeys),
              canStandAloneAsChineseSyllable(slice.remKeys) else {
            return false
        }
        let prefixTokens = slice.prefixText.isEmpty ? 0 : InlineDraftToken.tokens(of: slice.prefixText).count
        var extractedTails: [String] = []
        for text in unique {
            if slice.prefixText.isEmpty {
                extractedTails.append(text)
            } else if text.hasPrefix(slice.prefixText) {
                extractedTails.append(String(text.dropFirst(slice.prefixText.count)))
            } else if let last = text.last, SegmentCorrectionModel.isCJK(last),
                      InlineDraftToken.tokens(of: text).count == prefixTokens + 1 {
                extractedTails.append(String(last))
            }
        }
        guard let resolved = matchingDeletedTailCharacter(in: extractedTails, remKeys: slice.remKeys) else {
            return false
        }
        return commitBackspaceResolvedTail(resolved, slice: slice)
    }

    private func matchesDeletedSyllableReading(_ character: Character, forKeys keys: String) -> Bool {
        guard SegmentCorrectionModel.isCJK(character) else { return false }
        let trimmed = Self.trimOuterSpaces(keys)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII) else { return false }
        let readings = decoder.zhuyinReadings(of: character)
        guard !readings.isEmpty else { return false }
        if trimmed.last.map(Self.isToneKey) == true {
            let target = Self.normalizedZhuyinKeys(trimmed)
            return readings.contains { Self.normalizedZhuyinKeys($0) == target }
        }
        return readings.contains { SegmentCorrectionModel.toneless($0) == trimmed }
    }

    private func matchingDeletedTailCharacter(in candidates: [String], remKeys: String) -> String? {
        for raw in candidates {
            let trimmed = Self.trimOuterSpaces(raw)
            guard trimmed.count == 1, let ch = trimmed.first,
                  matchesDeletedSyllableReading(ch, forKeys: remKeys) else { continue }
            return trimmed
        }
        return nil
    }

    private func commitBackspaceResolvedTail(_ resolved: String, slice: TailKeySlice) -> Bool {
        let candidate = displayForTailAlignment(slice, keys: tailKeys, resolvedTail: resolved)
        answeredBackspaceKeys = tailKeys
        if candidates.first?.text == candidate.text { return false }
        candidates = [candidate] + candidates.filter { $0.text != candidate.text }
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
        updateLastStep()
        return true
    }

    /// Call before the last key goes. True when the last pinned piece went back to the tail (`releaseLastPinnedPiece`).
    private func captureBackspaceAlignmentIfNeeded() -> Bool {
        guard keepsShownTextWhileEditing, usesWholeSentence || usesConfirmedDraftRail,
              !isEnglishMode, !isSecureInput(), !bufferTaintedBySecureInput else { return false }
        if releaseLastPinnedPiece() { return true }
        guard canConvertActiveTail, !tail.isEmpty else { return false }
        let keys = tailKeys
        guard keys.utf8.count > 1 else { return false }
        let shortened = String(keys.dropLast())

        // Reuse an alignment whenever it still covers the shortened keys (delete -> retype -> delete).
        if let aligned = tailAlignments.first(where: { $0.fixedCount == fixed.count && $0.originalKeys.hasPrefix(shortened) }) {
            if isWordAgain(shortened, in: aligned) { forgetTailAlignment() } else { backspaceLocked = true }
            return false
        }

        // Preserve KX44 when deleting keys typed past a real model anchor without prior backspace alignment.
        if let anchor = lastGenerated, anchor.fixedCount == fixed.count,
           shortened.utf8.count >= anchor.tailKeys.utf8.count,
           shortened.hasPrefix(anchor.tailKeys) {
            return false
        }

        // Other keys than the aligned ones: what is shown for them is aligned too. The first alignment stays, for the
        // keys before them; without a second one the text left of the change still comes from it (`refresh`).
        guard Self.join(tail).text.contains(where: SegmentCorrectionModel.isCJK),
              !PureDigitVerbatimGuard.isProtected(keys), let grains = buildTailAlignmentGrains(keys: keys) else { return false }
        let aligned = TailKeyAlignment(fixedCount: fixed.count, originalKeys: keys, grains: grains,
                                       hasModelText: lastGenerated != nil || tailAlignments.first?.hasModelText == true)
        if isWordAgain(shortened, in: aligned) {
            forgetTailAlignment()
            return false
        }
        tailAlignments = tailAlignments.prefix(1) + [aligned]
        backspaceLocked = true
        return false
    }

    /// Spec 043 KX58: the deleted key had turned (a part of) the English word at the end into Chinese (`oauth8`: 迷,
    /// `docker8`: 價). Without model text the keys before it are read again, as when they were typed. A Chinese syllable
    /// that only looks like a word without its last key (`ap7`: 們, AP) still opens into Zhuyin (KX55).
    private func isWordAgain(_ keys: String, in aligned: TailKeyAlignment) -> Bool {
        guard !aligned.hasModelText,
              let reading = decodedCandidates(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText,
                                              useCache: true).first,
              reading.source != .literal, let word = reading.segments.last, word.language == .en, !word.isTail,
              !word.text.contains(where: SegmentCorrectionModel.isCJK) else { return false }
        let start = reading.segments.dropLast().last?.end ?? 0
        let slice = aligned.slice(for: keys)
        if let opened = slice.deletingGrain, opened.isChinese {
            return reading.edits.isEmpty && opened.coreKeyRange.lowerBound > start
        }
        return slice.intactGrains.contains { $0.isChinese && $0.coreKeyRange.upperBound > start }
    }

    /// Spec 043 KX61: with no tail the pinned text loses the key (a caret deletion pins all of it). Its last piece becomes
    /// the tail, aligned with its keys, so it opens into Zhuyin like any other. False: nothing changed.
    private func releaseLastPinnedPiece() -> Bool {
        guard tail.isEmpty, tailKeys.isEmpty, let last = fixed.last, last.isPinned, !last.isPunctuation else { return false }
        let saved = fixed
        fixed.removeLast()
        tail = [Piece(start: last.start, end: last.end, text: last.text, language: last.language, isTail: false)]
        let keys = tailKeys
        guard keys.utf8.count > 1, canConvertActiveTail, let grains = buildTailAlignmentGrains(keys: keys),
              grains.contains(where: \.isChinese) else {
            fixed = saved
            tail = []
            return false
        }
        // Pinned text is the user's: like the model's, it is not read again.
        tailAlignments = [TailKeyAlignment(fixedCount: fixed.count, originalKeys: keys, grains: grains, hasModelText: true)]
        backspaceLocked = true
        return true
    }

    private func buildTailAlignmentGrains(keys: String) -> [AlignedGrain]? {
        // A syllable that is open already.
        if tail.count == 1, tail[0].text == Layout.bopomofoLiteral(forKeys: keys) {
            let all = 0..<keys.utf8.count
            return [AlignedGrain(text: tail[0].text, separatorAfter: "", coreKeyRange: all, fullKeyRange: all, isChinese: true)]
        }
        let own = inlineGrains(from: tail, keyBase: 0, pieceBase: fixed.count)
        guard !own.isEmpty else { return nil }
        let base = tailStart
        let bytes = Array(keys.utf8)

        func makeGrain(_ grain: InlineDraftGrain, range: Range<Int>, endIsCertain: Bool = true) -> AlignedGrain {
            let lo = range.lowerBound, hi = range.upperBound
            let isChinese = grain.text.contains(where: SegmentCorrectionModel.isCJK)
            var nonSpaceEnd = hi
            while nonSpaceEnd > lo, bytes[nonSpaceEnd - 1] == 0x20 { nonSpaceEnd -= 1 }
            let coreEnd: Int
            if !isChinese {
                coreEnd = nonSpaceEnd > lo ? nonSpaceEnd : hi
            } else if nonSpaceEnd > lo, "3467".utf8.contains(bytes[nonSpaceEnd - 1]) {
                coreEnd = nonSpaceEnd
            } else if nonSpaceEnd < hi {
                coreEnd = nonSpaceEnd + 1
            } else {
                coreEnd = hi
            }
            return AlignedGrain(
                text: grain.text, separatorAfter: grain.separatorAfter,
                coreKeyRange: lo..<coreEnd, fullKeyRange: lo..<hi, isChinese: isChinese, endIsCertain: endIsCertain
            )
        }

        if own.allSatisfy({ !$0.keys.isEmpty }),
           own.first?.keyRange.lowerBound == base,
           own.last?.keyRange.upperBound == base + bytes.count {
            return own.map { g in
                makeGrain(g, range: (g.keyRange.lowerBound - base)..<(g.keyRange.upperBound - base))
            }
        }
        let tokens: [SegmentKeyAligner.Token] = own.map { grain in
            if grain.text.allSatisfy(\.isASCII) {
                return SegmentKeyAligner.Token(spellings: [Array(grain.text.utf8)], isEnglish: true)
            }
            let readings = grain.text.first.map { decoder.zhuyinReadings(of: $0) } ?? []
            if !readings.isEmpty {
                return SegmentKeyAligner.Token(spellings: readings.map { Array($0.utf8) }, isEnglish: false)
            }
            if !grain.lookupKeys.isEmpty {
                return SegmentKeyAligner.Token(spellings: [Array(grain.lookupKeys.utf8)], isEnglish: false)
            }
            return SegmentKeyAligner.Token(spellings: [], isEnglish: false)
        }
        guard let spans = SegmentKeyAligner.align(tokens, keys: bytes),
              spans.count == own.count,
              spans.last?.range.upperBound == bytes.count else { return nil }
        return zip(own, spans).map { makeGrain($0, range: $1.range, endIsCertain: $1.endIsCertain) }
    }

    private func displayForTailAlignment(_ slice: TailKeySlice, keys: String, resolvedTail: String? = nil) -> Candidate {
        let remText: String
        if slice.remKeys.isEmpty {
            remText = ""
        } else if let resolvedTail, !resolvedTail.isEmpty {
            remText = resolvedTail
        } else if slice.deletingChinese {
            remText = Layout.bopomofoLiteral(forKeys: slice.remKeys) ?? Self.trimOuterSpaces(slice.remKeys)
        } else {
            let trimmed = Self.trimOuterSpaces(slice.remKeys)
            if let grain = slice.deletingGrain, grain.text.lowercased().hasPrefix(trimmed.lowercased()) {
                remText = String(grain.text.prefix(trimmed.count))
            } else {
                remText = trimmed
            }
        }
        let fullText: String
        if slice.prefixText.isEmpty {
            fullText = remText
        } else if remText.isEmpty {
            fullText = slice.prefixText
        } else {
            // Preserve exact original screen separator without inventing spaces (KX61).
            fullText = slice.prefixText + slice.separatorBetween + remText
        }
        let language = Self.inferredLanguage(for: fullText)

        // Emit per-grain segments when Candidate.Segment.join matches `fullText` verbatim so
        // mid-draft caret deletion knows every grain's exact key boundaries (KX61). Grains on both sides of an
        // uncertain cut share one segment, as in `splitAtCertainKeyBoundaries`.
        var perGrain: [Candidate.Segment] = []
        var sharesKeys = false
        func add(_ text: String, _ language: Language, end: Int) {
            let shared = sharesKeys ? perGrain.popLast() : nil
            perGrain.append(Candidate.Segment(text: (shared?.text ?? "") + text, language: shared?.language ?? language,
                                              isTail: false, end: end))
        }
        for g in slice.intactGrains {
            add(g.text, g.isChinese ? .zh : Self.inferredLanguage(for: g.text), end: min(keys.utf8.count, g.fullKeyRange.upperBound))
            sharesKeys = !g.endIsCertain
        }
        if !remText.isEmpty {
            add(remText, slice.deletingChinese ? .zh : Self.inferredLanguage(for: remText), end: keys.utf8.count)
        }
        let segments: [Candidate.Segment]
        if !perGrain.isEmpty, perGrain.last?.end == keys.utf8.count, Candidate.Segment.join(perGrain) == fullText {
            segments = perGrain
        } else {
            segments = [Candidate.Segment(text: fullText, language: language, isTail: false, end: keys.utf8.count)]
        }
        return Candidate(text: fullText, language: language, edits: [], score: 0, source: .partial, segments: segments)
    }

    private func canStandAloneAsChineseSyllable(_ keys: String) -> Bool {
        let trimmed = Self.trimOuterSpaces(keys)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII) else { return false }
        if trimmed.last.map(Self.isToneKey) == true {
            return decoder.exactChineseEntries(forKeys: trimmed, limit: 4)
                .contains { $0.text.allSatisfy(SegmentCorrectionModel.isCJK) }
        }
        return SegmentCorrectionModel.toneKeys.contains { tone in
            decoder.exactChineseEntries(forKeys: trimmed + String(tone), limit: 4)
                .contains { $0.text.allSatisfy(SegmentCorrectionModel.isCJK) }
        }
    }

    /// When typing diverges from the first alignment's keys, or goes past them, keeps the intact converted Chinese
    /// prefix as an anchor so untouched left characters never flash back to raw keys.
    private func divergedAlignmentAnchor(for keys: String) -> (tailKeys: String, fixedCount: Int, texts: [String], primary: String)? {
        guard let aligned = tailAlignments.first, aligned.fixedCount == fixed.count, usesWholeSentence,
              canConvertActiveTail, !aligned.originalKeys.hasPrefix(keys) else { return nil }
        let common = zip(aligned.originalKeys.utf8, keys.utf8).prefix(while: ==).count
        guard common > 0 else { return nil }
        let prefixSlice = aligned.slice(for: String(decoding: keys.utf8.prefix(common), as: UTF8.self))
        guard !prefixSlice.prefixText.isEmpty,
              prefixSlice.prefixText.contains(where: SegmentCorrectionModel.isCJK),
              keys.hasPrefix(prefixSlice.prefixKeys) else { return nil }
        return (tailKeys: prefixSlice.prefixKeys, fixedCount: fixed.count,
                texts: [prefixSlice.prefixText], primary: prefixSlice.prefixText)
    }

    /// The first typed run of the aligned text that `keys` still start with, when it is Chinese and no English word can
    /// look like it (it has a digit or a symbol).
    private func rawKeysOfConvertedStart(of keys: String) -> String? {
        guard let aligned = tailAlignments.first, aligned.grains.first?.isChinese == true else { return nil }
        let common = zip(aligned.originalKeys.utf8, keys.utf8).prefix(while: ==).count
        let run = aligned.slice(for: String(decoding: keys.utf8.prefix(common), as: UTF8.self)).prefixKeys.prefix { $0 != " " }
        return run.contains(where: { !$0.isLetter }) ? String(run) : nil
    }

    private func unlockBackspaceForTyping() {
        backspaceLocked = false
    }

    /// Spec 043 Behavior 10: the last model result for the start of the tail, when it has Chinese that raw keys would hide.
    private var chineseAnchor: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)? {
        guard usesWholeSentence, canConvertActiveTail, let anchor = lastGenerated, anchor.fixedCount == fixed.count,
              tailKeys.hasPrefix(anchor.tailKeys), anchor.primary.contains(where: SegmentCorrectionModel.isCJK) else { return nil }
        return anchor
    }

    /// Spec 043 Behavior 10: `top`, the first reading of `keys` by the rule engine, shows none of them as typed, but for the
    /// start of one syllable at the end.
    private func readsAll(_ keys: String, _ top: Candidate?) -> Bool {
        guard let top else { return false }
        switch top.source {
        case .literal: return startsSyllable(keys)
        case .partial: return top.segments.last.map { !$0.isTail || startsSyllable($0.text) } ?? true
        default: return true
        }
    }

    /// The start of one Chinese syllable, without its tone.
    private func startsSyllable(_ keys: String) -> Bool {
        !keys.contains(where: Self.isToneKey) && decoder.startsChineseReading(keys)
    }

    private static func isToneKey(_ key: Character) -> Bool { " 3467".contains(key) }

    /// Spec 043 Behavior 10: the model may answer in the middle of a syllable (`su` → 你). The keys up to its tone (`3`) then
    /// belong to that character and are no new text: 你3 never shows. The character stays when it has that reading, else
    /// the first one that has it takes its place (`su4`). `used`: how many of the `next` keys that were.
    private func finishSyllable(of text: String, typed: String, next: String) -> (text: String, used: Int) {
        guard let last = text.last, SegmentCorrectionModel.isCJK(last), !Self.endsSyllable(typed),
              let tone = next.firstIndex(where: Self.isToneKey) else { return (text, 0) }
        let rest = String(next[...tone])
        let open = String(typed.reversed().prefix { !Self.isToneKey($0) }.reversed()), syllable = open + rest
        if decoder.isSingleZhuyinSyllable(syllable), !decoder.containsExactChinese(String(last), forKeys: syllable),
           let top = decoder.exactChineseEntries(forKeys: syllable).first(where: { $0.text.count == 1 }) {
            return (String(text.dropLast()) + top.text, rest.count)
        }
        // Keys typed by mistake may stand before the syllable (`5pk2tl ` is …超).
        if open.indices.contains(where: { decoder.containsExactChinese(String(last), forKeys: String(open[$0...]) + rest) }) {
            return (text, rest.count)
        }
        // A tone of no known syllable: the model reads it with the rest.
        return (text, rest == " " || rest.count > 1 ? 0 : 1)
    }

    /// What the rule engine reads in `keys`, before shaping.
    private func decodedCandidates(_ keys: String, previousLanguage: Language?, precedingText: String, useCache: Bool = false) -> [Candidate] {
        if PureDigitVerbatimGuard.isProtected(keys) {
            return [Candidate(text: keys, language: .en, edits: [], score: -.infinity, source: .literal)]
        }
        if usesWholeSentence || wholeSentenceKeyFlags.contains(true), keys.utf8.count > Self.decoderMaxKeys {
            let fallback = decodeChunked(keys, previousLanguage: previousLanguage, useCache: useCache,
                                         tailProtectionContext: precedingText)
            return chunkedFallbackCandidates(fallback, keyCount: keys.utf8.count)
        }
        return ruleCandidates(for: keys, previousLanguage: previousLanguage, precedingText: precedingText)
    }

    /// Spec 043 Behavior 15: protect the typed suffix while ranking rule candidates.
    /// Model insertion and explicit picks use their own order, including a model reply that
    /// matches the original fuzzy candidate.
    private func ruleCandidates(for keys: String, previousLanguage: Language?, precedingText: String,
                                deep: Bool = false) -> [Candidate] {
        let decoded = decoder.decodeInDraft(keys, previousLanguage: previousLanguage, precedingText: precedingText,
                                            deep: deep, rankings: draftRankings).candidates
        guard let first = decoded.first, let protected = macFallbackTailCandidate(
            for: keys, replacing: first, previousLanguage: previousLanguage, precedingText: precedingText
        ) else { return decoded }
        return [protected] + decoded.filter { $0.text != protected.text }
    }

    private static func isExplicitTone(_ key: UInt8) -> Bool {
        "3467 ".utf8.contains(key)
    }

    private static func isExactChinese(_ candidate: Candidate) -> Bool {
        candidate.language == .zh && candidate.edits.isEmpty && (candidate.source == .lexicon || candidate.source == .user)
    }

    private func macFallbackTailCandidate(
        for keys: String, replacing first: Candidate, previousLanguage: Language?, precedingText: String,
        afterTonedChinese: Bool = false
    ) -> Candidate? {
        guard preferMacPhysicalKeyboardPriors(), !isEnglishMode, retype == nil,
              first.source != .learned, !first.edits.isEmpty else { return nil }

        let bytes = keys.utf8
        let split: Int
        if let tone = bytes.lastIndex(where: Self.isExplicitTone) {
            split = bytes.distance(from: bytes.startIndex, to: tone) + 1
        } else {
            guard afterTonedChinese else { return nil }
            split = 0
        }
        let suffixKeys = bytes.dropFirst(split)
        guard !suffixKeys.isEmpty, suffixKeys.allSatisfy({ (97...122).contains($0) }),
              first.edits.contains(where: {
                  if case let .extra(position, _) = $0 { return position >= split }
                  return false
              }) else { return nil }

        var segments: [Candidate.Segment] = []
        if split > 0 {
            let prefix = String(decoding: bytes.prefix(split), as: UTF8.self)
            let readings = decoder.decode(prefix, previousLanguage: previousLanguage, precedingText: precedingText).candidates
            guard let reading = exactMacFallbackPrefix(prefix, readings: readings) else { return nil }
            segments = reading.segments.isEmpty
                ? [.init(text: reading.text, language: .zh, isTail: false, end: split)]
                : reading.segments
        }
        let literal = String(decoding: suffixKeys, as: UTF8.self)
        segments.append(.init(text: literal, language: .en, isTail: false, end: bytes.count))
        let protected = Candidate(text: Candidate.Segment.join(segments), language: .en, edits: [],
                                  score: first.score, source: .mixed, segments: segments)
        guard protected.text != first.text else { return nil }
        onGuardFired?("withMacFallbackTail")
        return protected
    }

    private func exactMacFallbackPrefix(_ prefix: String, readings: [Candidate]) -> Candidate? {
        let keys = prefix.utf8
        guard keys.last.map(Self.isExplicitTone) == true,
              let reading = readings.first, reading.edits.isEmpty else { return nil }
        if reading.source == .mixed {
            guard let last = reading.segments.last, last.language == .zh, !last.isTail,
                  last.end == keys.count else { return nil }
        } else if reading.source == .learned {
            // Memorized choices have no spans or edit metadata. Verify that these keys have an
            // exact Chinese reading, then use the same choice as decoding the prefix by itself.
            guard reading.language == .zh,
                  decoder.containsExactChinese(reading.text, forKeys: prefix)
                    || readings.dropFirst().contains(where: Self.isExactChinese) else { return nil }
        } else {
            guard Self.isExactChinese(reading) else { return nil }
        }

        return reading
    }

    private static func inferredLanguage(for text: String) -> Language {
        let isAllASCII = text.unicodeScalars.allSatisfy(\.isASCII)
        let hasASCIIAlnum = text.unicodeScalars.contains { $0.isASCII && (Character($0).isLetter || Character($0).isNumber) }
        return (isAllASCII && hasASCIIAlnum) ? .en : .zh
    }

    /// `keyCount`: how many keys the list is for; nil: the tail's.
    private func mergeGeneratedCandidates(_ unique: [String], with existing: [Candidate], keyCount: Int? = nil) -> [Candidate] {
        let (unique, existing) = spacesMixedText ? withoutSpacingCopies(unique, existing) : (unique, existing)
        let end = keyCount ?? tailKeys.utf8.count
        let baseScore = existing.first?.score ?? 0
        var existingByText: [String: Candidate] = [:]
        existingByText.reserveCapacity(existing.count)
        for candidate in existing where existingByText[candidate.text] == nil {
            existingByText[candidate.text] = candidate
        }
        var merged: [Candidate] = []
        merged.reserveCapacity(unique.count + existing.count)
        var included: Set<String> = []
        included.reserveCapacity(unique.count + existing.count)
        // Spec 047 / ADR-005: user-learned choices always stay pinned ahead of generated candidates.
        for candidate in existing where candidate.source == .learned {
            if included.insert(candidate.text).inserted {
                merged.append(candidate)
            }
        }
        // Keep a shown symbol-led literal ahead of a Mac model result that changes its leading
        // symbols. The result is still available for explicit selection.
        if preferMacPhysicalKeyboardPriors(), let literal = existing.first, literal.source == .literal,
           literal.text == tailKeys, Self.isSymbolLeadingASCIIToken(literal.text), let generated = unique.first {
            let isSymbol: (Character) -> Bool = { !$0.isLetter && !$0.isNumber && !$0.isWhitespace }
            if literal.text.prefix(while: isSymbol) != generated.prefix(while: isSymbol),
               included.insert(literal.text).inserted {
                merged.append(literal)
            }
        }
        for text in unique {
            guard included.insert(text).inserted else { continue }
            // A kept text is `.partial` too (KX57). As the model's answer it is a finished one.
            if let reused = existingByText[text], reused.source != .partial || !keepsShownTextWhileEditing {
                merged.append(reused)
            } else {
                let language = Self.inferredLanguage(for: text)
                merged.append(Candidate(
                    text: text, language: language, edits: [], score: baseScore, source: .generated,
                    segments: [Candidate.Segment(text: text, language: language, isTail: false, end: end)]
                ))
            }
        }
        for candidate in existing where !included.contains(candidate.text) {
            merged.append(candidate)
        }
        return merged
    }

    /// Spec 084 Behavior 9: texts that differ only in the spaces next to English are one candidate. The user's own
    /// word keeps its spelling; else the model's text stays and the rule engine's copy goes.
    private func withoutSpacingCopies(_ unique: [String], _ existing: [Candidate]) -> ([String], [Candidate]) {
        let form = Key2TextOutputFilter.withoutMixedSpaces
        var own: [String: String] = [:]
        for candidate in existing where [.learned, .user].contains(candidate.source) && own[form(candidate.text)] == nil {
            own[form(candidate.text)] = candidate.text
        }
        var seen: Set<String> = []
        let texts = unique.filter { seen.insert(form($0)).inserted }.map { own[form($0)] ?? $0 }
        let shown = Dictionary(texts.map { (form($0), $0) }, uniquingKeysWith: { first, _ in first })
        return (texts, existing.filter { shown[form($0.text)] == nil || shown[form($0.text)] == $0.text })
    }

    /// The model's text for the first keys, then what the rule engine reads in the keys after them. `decoded`: its
    /// reading of all keys, when it is known.
    private func anchoredCandidates(anchor: (tailKeys: String, fixedCount: Int, texts: [String], primary: String),
                                    decoded: [Candidate]? = nil) -> [Candidate] {
        let keys = tailKeys
        let typed = String(keys.dropFirst(anchor.tailKeys.count))
        let (primaryText, used) = finishSyllable(of: anchor.primary, typed: anchor.tailKeys, next: typed)
        let remainder = String(typed.dropFirst(used))
        if typed.isEmpty {
            let base = keys.utf8.count <= Self.decoderMaxKeys
                ? ruleCandidates(for: keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText)
                : []
            return mergeGeneratedCandidates(anchor.texts, with: base)
        }
        let leadingSpaces = remainder.prefix { $0 == " " }
        let rest = String(remainder.dropFirst(leadingSpaces.count))
        let prefixLang = Self.inferredLanguage(for: primaryText)
        let afterTonedChinese = leadingSpaces.isEmpty && (typed.prefix(used).utf8.last ?? anchor.tailKeys.utf8.last).map(Self.isExplicitTone) == true
            && primaryText.last(where: { $0.isLetter || $0.isNumber }).map(SegmentCorrectionModel.isCJK) == true
        let restFallback = decodeChunked(rest, previousLanguage: prefixLang,
                                         tailProtectionContext: tailPrecedingText + primaryText,
                                         afterTonedChinese: afterTonedChinese)
        let hadSpace = anchor.tailKeys.hasSuffix(" ") || typed.prefix(used).hasSuffix(" ") || !leadingSpaces.isEmpty
        let anchorEndsASCII = primaryText.unicodeScalars.last?.isASCII == true
        func withAnchor(_ restText: String) -> String {
            let restStartsASCII = restText.unicodeScalars.first?.isASCII == true
            let separator = restText.isEmpty
                ? (!leadingSpaces.isEmpty && anchorEndsASCII)
                : (hadSpace && (anchorEndsASCII || restStartsASCII))
            return primaryText + (separator ? " " : "") + restText
        }
        let text = restFallback.text == restFallback.protectedSuffix
            ? primaryText + (primaryText.hasSuffix(" ") ? "" : " ") + restFallback.text
            : withAnchor(restFallback.text)
        let fallback = chunkedFallbackCandidates(.init(text: text,
                                                       originalText: restFallback.originalText.map(withAnchor),
                                                       protectedSuffix: restFallback.protectedSuffix),
                                                 keyCount: keys.utf8.count)
        guard keys.utf8.count <= Self.decoderMaxKeys else { return fallback }
        let decoded = decoded ?? decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates
        return fallback + decoded.filter { candidate in !fallback.contains { $0.text == candidate.text } }
    }

    private struct ChunkedFallback {
        var text: String
        var originalText: String? = nil
        var protectedSuffix: String? = nil
    }

    private func chunkedFallbackCandidates(_ fallback: ChunkedFallback, keyCount end: Int) -> [Candidate] {
        let language = Self.inferredLanguage(for: fallback.text)
        let segments: [Candidate.Segment]
        if let suffix = fallback.protectedSuffix {
            // Keep the chosen display prefix intact, including any model text or chunk separators.
            // Giving the suffix its own span also prevents Tab/punctuation from re-decoding it.
            segments = [
                .init(text: String(fallback.text.dropLast(suffix.count + 1)), language: .zh,
                      isTail: false, end: end - suffix.utf8.count),
                .init(text: suffix, language: .en, isTail: false, end: end),
            ]
        } else {
            segments = [.init(text: fallback.text, language: language, isTail: false, end: end)]
        }
        let primary = Candidate(text: fallback.text, language: fallback.protectedSuffix == nil ? language : .en,
                                edits: [], score: 0, source: .partial, segments: segments)
        guard let original = fallback.originalText else { return [primary] }
        let originalLanguage = Self.inferredLanguage(for: original)
        return [primary, Candidate(text: original, language: originalLanguage, edits: [], score: 0, source: .partial,
                                   segments: [.init(text: original, language: originalLanguage, isTail: false, end: end)])]
    }

    /// Decodes a key slice of any length in ≤ 32-key chunks at tone/space boundaries so fail-open
    /// above `Decoder.maxKeys` avoids dumping raw Zhuyin keys into the document (Spec 043 Behavior 10).
    private func decodeChunked(
        _ keys: String, previousLanguage: Language?, useCache: Bool = false, tailProtectionContext: String? = nil,
        afterTonedChinese: Bool = false
    ) -> ChunkedFallback {
        let bytes = Array(keys.utf8)
        var result = ""
        var lang = previousLanguage
        var offset = 0
        var endsInTonedChinese = afterTonedChinese
        if useCache, let cached = chunkCache, keys.hasPrefix(cached.keys), cached.keys.utf8.count < bytes.count {
            result = cached.text
            lang = cached.language
            offset = cached.keys.utf8.count
            endsInTonedChinese = cached.endsInTonedChinese
        }
        // Preserve each existing chunk boundary and its language-dependent spacing.
        func joined(_ text: String, language: Language) -> String {
            if !result.isEmpty, !text.isEmpty, !result.hasSuffix(" "), !text.hasPrefix(" "),
               let prev = lang, prev != language {
                return result + " " + text
            }
            return result + text
        }

        while offset < bytes.count {
            let remaining = bytes.count - offset
            let isFinal = remaining <= Self.decoderMaxKeys
            let step: Int
            let literalRun: Bool
            if isFinal {
                step = remaining
                literalRun = false
            } else {
                let limit = offset + Self.decoderMaxKeys
                var split: Int?
                for i in stride(from: limit - 1, through: offset, by: -1) {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 {
                        split = i - offset + 1
                        break
                    }
                }
                if let split {
                    step = split
                    literalRun = false
                } else {
                    // No space or Zhuyin tone key in the first 32 keys: keep the uninterrupted
                    // literal token (e.g. URL/identifier) whole up to the next space or end so
                    // fuzzy decoding never drops or corrupts its tail.
                    var end = limit
                    while end < bytes.count {
                        let b = bytes[end]
                        end += 1
                        if b == 0x20 { break }
                    }
                    step = end - offset
                    literalRun = true
                }
            }
            let chunk = String(decoding: bytes[offset..<(offset + step)], as: UTF8.self)
            let leadingSpaces = bytes.count > Self.decoderMaxKeys ? String(chunk.prefix { $0 == " " }) : ""
            let trimmed = String(chunk.dropFirst(leadingSpaces.count))
            let decoded: (text: String, language: Language)
            if literalRun {
                decoded = (chunk, .en)
                endsInTonedChinese = false
            } else if trimmed.isEmpty {
                decoded = (leadingSpaces, lang ?? .en)
                endsInTonedChinese = false
            } else {
                let readings = decoder.decodeInDraft(trimmed, previousLanguage: lang, rankings: draftRankings).candidates
                let first = readings.first
                if isFinal, let tailProtectionContext, let first, let protected = macFallbackTailCandidate(
                    for: trimmed, replacing: first, previousLanguage: lang,
                    precedingText: tailProtectionContext + result + leadingSpaces,
                    afterTonedChinese: endsInTonedChinese && leadingSpaces.isEmpty
                ) {
                    return ChunkedFallback(
                        text: joined(leadingSpaces + protected.text, language: protected.segments[0].language),
                        originalText: joined(leadingSpaces + first.text, language: first.language),
                        protectedSuffix: protected.segments.last?.text
                    )
                }
                decoded = (leadingSpaces + (first?.text ?? trimmed), first?.language ?? .en)
                endsInTonedChinese = tailProtectionContext != nil && preferMacPhysicalKeyboardPriors() && !isFinal
                    && exactMacFallbackPrefix(trimmed, readings: readings) != nil
            }
            result = joined(decoded.text, language: decoded.language)
            if !trimmed.isEmpty { lang = decoded.language }
            offset += step
            if useCache, !isFinal, offset < bytes.count {
                chunkCache = (String(decoding: bytes[..<offset], as: UTF8.self), result, lang, endsInTonedChinese)
            }
        }
        return ChunkedFallback(text: result)
    }

    /// Drops the draft and everything kept for it, whatever is open (a list, a retype) and also when no
    /// key is left: a field change or Secure Input (Spec 062 SP5). Nothing is sent or learned.
    public func discardComposition() {
        draftRevision &+= 1
        clear()
    }

    private func clear() {
        draftRankings.clear()
        pickAwaitsPin = false
        beforeMarks = nil
        inlineUndo = nil
        editedTouches = nil
        lastPick = nil
        inlineSplitCache = nil
        segmentLocks = SegmentLocks()
        draftStaysWhole = false
        segmentPrefixCache = nil
        segmentRestCache = nil
        restAlternatives = nil
        buffer = ""
        candidates = []
        selectedIndex = 0
        fixed = []
        tail = []
        cursor = nil
        retype = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        wholeSentenceKeyFlags.removeAll()
        bufferTaintedBySecureInput = false
        compositionPrecedingText = ""
        lastGenerated = nil
        forgetTailAlignment()
        deepenedBuffer = nil
        chunkCache = nil
        endSelecting()
    }

    /// Spec 047 / ADR-005 Red Line B: a pure-ASCII single token (no CJK characters, no internal
    /// whitespace) committed via Enter is treated as a possible unmarked login/username/OTP field
    /// and never auto-learned into `UserDictionary`.
    static func isBareSingleTokenASCII(_ text: String) -> Bool {
        let trimmed = text.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace)
        guard !trimmed.isEmpty else { return !text.isEmpty && text.allSatisfy(\.isASCII) }
        return trimmed.allSatisfy { $0.isASCII && !$0.isWhitespace }
    }

    /// Guard against polluting `user.json` with long whole-sentence entries when the user picks
    /// a non-#1 tail candidate. Short words/phrases (<= 6 CJK/non-ASCII scalars and <= 20 keys)
    /// auto-learn; longer sentences do not.
    static func isShortAutoLearnableTail(keys: String, text: String) -> Bool {
        guard !keys.isEmpty, keys.utf8.count <= maxAutoLearnTailKeys else { return false }
        let nonASCIICount = text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 0 : 1) }
        return nonASCIICount <= maxAutoLearnTailChars && text.count <= maxAutoLearnTailKeys
    }

    /// When a long non-#1 rule-engine candidate differs from #1 in a single short key-aligned
    /// segment (1–4 chars, <= 20 keys), learn only that changed segment with its local preceding
    /// context instead of dumping the full sentence into `user.json`.
    private func learnChangedTailSegmentIfAligned(top: Candidate, chosen: Candidate, after before: [Piece], blockBareASCII: Bool) {
        let topPieces = pieces(of: top, from: before.last?.end ?? 0)
        let chosenPieces = pieces(of: chosen, from: before.last?.end ?? 0)
        guard topPieces.count == chosenPieces.count, chosenPieces.count > 1 else { return }
        var diffIndex: Int?
        for i in chosenPieces.indices {
            guard topPieces[i].start == chosenPieces[i].start,
                  topPieces[i].end == chosenPieces[i].end else { return }
            if topPieces[i].text != chosenPieces[i].text {
                if diffIndex != nil { return }
                diffIndex = i
            }
        }
        guard let i = diffIndex else { return }
        let piece = chosenPieces[i]
        guard !piece.isTail, piece.text.count <= 4 else { return }
        let pieceKeys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
        guard !pieceKeys.isEmpty, pieceKeys.utf8.count <= Self.maxAutoLearnTailKeys else { return }
        if blockBareASCII && Self.isBareSingleTokenASCII(piece.text) { return }
        if PureDigitVerbatimGuard.isProtected(pieceKeys) || PureDigitVerbatimGuard.isProtected(piece.text) { return }
        let preceding = before.isEmpty ? compositionPrecedingText : compositionPrecedingText + Self.join(before).text
        let piecePreceding = i == 0 ? preceding : (preceding + Self.join(Array(chosenPieces[..<i])).text)
        learn(pieceKeys, piece.text, precedingText: piecePreceding)
    }

    /// Spec 036 Behavior 11, 12: every commit sends what is shown. `learnLocked` (Enter, punctuation,
    /// digits and clicks at the end) also learns each locked segment; the tail candidate is learned
    /// as before Spec 036 when it is not the first (Spec 002 Behavior 8), guarded against long
    /// whole-sentence pollution.
    /// Spec 047 / Spec 048 OD-1 (ADR-005 Red Lines A & B): never learns when Secure Input touched the
    /// buffer or is active at commit time, and never learns a bare single-token pure-ASCII commit
    /// submitted via Enter, Tab (`.other`), or focus-loss (`commitComposition()`), even after ↓
    /// in selection mode; digits, Space-in-selection and clicks are the explicit learning paths.
    private func commitShown(learnLocked: Bool, learnTail: Bool = true, blockBareASCII: Bool = false) -> String {
        guard maySend() else { isHeld = true; return "" }
        let text = markedText
        if mayLearn(text: text, keys: tailKeys), !(blockBareASCII && Self.isBareSingleTokenASCII(text)) {
            if learnLocked { learnChangedPieces(fixed) }
            if learnTail, selectedIndex != 0, candidates.indices.contains(selectedIndex), let top = candidates.first {
                self.learnTail(candidates[selectedIndex], top: top, after: fixed, blockBareASCII: blockBareASCII)
            }
        }
        previousLanguage = shownLanguage
        clear()
        return text
    }

    /// `text`: the whole sentence that goes; `keys`: those of its last part.
    private func mayLearn(text: String, keys: String) -> Bool {
        isLearningEnabled() && !bufferTaintedBySecureInput && !isSecureInput()
            && !PureDigitVerbatimGuard.isProtected(keys) && !PureDigitVerbatimGuard.isProtected(text)
    }

    /// `pieces`: the start of the sentence.
    private func learnChangedPieces(_ pieces: [Piece]) {
        for (i, piece) in pieces.enumerated() where piece.isLocked {
            let segKeys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
            guard Self.isShortAutoLearnableTail(keys: segKeys, text: piece.text),
                  !PureDigitVerbatimGuard.isProtected(segKeys),
                  !PureDigitVerbatimGuard.isProtected(piece.text),
                  piece.text != Layout.bopomofoLiteral(forKeys: segKeys) else { continue }
            let piecePreceding = i == 0
                ? compositionPrecedingText
                : (compositionPrecedingText + Self.join(Array(pieces[..<i])).text)
            learn(segKeys, piece.text, precedingText: piecePreceding)
        }
    }

    /// `chosen`, not the first candidate, for all keys after the pieces `before`.
    private func learnTail(_ chosen: Candidate, top: Candidate, after before: [Piece], blockBareASCII: Bool) {
        let keys = String(decoding: buffer.utf8.dropFirst(before.last?.end ?? 0), as: UTF8.self)
        if chosen.source == .zhuyin {
            // Spec 052 Behavior 4: the literal Zhuyin candidate is never learned.
        } else if Self.isShortAutoLearnableTail(keys: keys, text: chosen.text) {
            // Item #179 Safeguard 1: short tails learn even when Key2Text produced them (`.generated`).
            learn(keys, chosen.text, precedingText: before.isEmpty ? compositionPrecedingText : compositionPrecedingText + Self.join(before).text)
        } else if chosen.source != .generated {
            // Long whole-sentence `.generated` strings never pollute `user.json`.
            learnChangedTailSegmentIfAligned(top: top, chosen: chosen, after: before, blockBareASCII: blockBareASCII)
        }
    }

    // MARK: - M1-2: In-place segment retype

    private enum RetypeFinishCursor {
        case none
        case stayOnRetyped
        case nextInSuffix
        case prevInPrefix
    }

    /// Deletes only the segment at `index` in place, preserving all preceding segments in `fixed`
    /// and all following segments in `retype.suffixPieces` so the user can type replacement keys
    /// directly inside the sentence without retyping the rest.
    private func beginRetype(at index: Int) {
        let all = pieces
        guard all.indices.contains(index) else { return }
        let target = all[index]
        let bufBytes = Array(buffer.utf8)
        guard target.start >= 0, target.end <= bufBytes.count, target.start <= target.end else { return }

        segmentLocks = SegmentLocks()
        let targetKeys = String(decoding: bufBytes[target.start..<target.end], as: UTF8.self)
        let targetFlags = Array(wholeSentenceKeyFlags[target.start..<target.end])
        let undo = RetypeUndoSnapshot(
            buffer: buffer,
            wholeSentenceKeyFlags: wholeSentenceKeyFlags,
            fixed: fixed,
            tail: tail,
            candidates: candidates,
            selectedIndex: selectedIndex,
            cursor: index,
            enteredCursorViaTab: enteredCursorViaTab,
            visitedUncertainSegments: visitedUncertainSegments,
            editJumpHistory: editJumpHistory,
            lastGenerated: lastGenerated,
            originalTargetKeys: targetKeys,
            originalTargetFlags: targetFlags,
            originalTargetText: target.original,
            originalTargetLanguage: target.language
        )

        var prefixPieces = Array(all[..<index])
        for i in prefixPieces.indices { prefixPieces[i].segmentChoices = nil }
        let prefixKeys = String(decoding: bufBytes[..<target.start], as: UTF8.self)
        let prefixFlags = Array(wholeSentenceKeyFlags.prefix(target.start))

        let suffixKeys = String(decoding: bufBytes[target.end...], as: UTF8.self)
        let suffixFlags = Array(wholeSentenceKeyFlags.dropFirst(target.end))
        let shiftedSuffix: [Piece] = all[(index + 1)...].map { p in
            var np = Piece(
                start: p.start - target.end,
                end: p.end - target.end,
                text: p.text,
                original: p.original,
                language: p.language,
                isTail: p.isTail,
                isPunctuation: p.isPunctuation
            )
            np.beamAlternatives = p.beamAlternatives
            np.multiBeamAlternatives = p.multiBeamAlternatives
            np.minBeamDiffRank = p.minBeamDiffRank
            np.isPinned = p.isPinned
            np.pinnedByPick = p.pinnedByPick
            np.isUserLocked = p.isUserLocked
            np.ownsSpaceAfter = p.ownsSpaceAfter
            np.spaceBefore = p.spaceBefore
            np.ignoresOwnedSpace = p.ignoresOwnedSpace
            np.addedSpaces = p.addedSpaces
            np.chosen = p.chosen
            return np
        }

        retype = RetypeState(
            suffixPieces: shiftedSuffix,
            suffixKeys: suffixKeys,
            suffixFlags: suffixFlags,
            undo: undo
        )
        fixed = prefixPieces
        buffer = prefixKeys
        wholeSentenceKeyFlags = prefixFlags
        tail = []
        candidates = []
        selectedIndex = 0
        cursor = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        lastGenerated = nil
        chunkCache = nil
        endSelecting()
    }

    private func handleRetype(_ key: Key, wholeSentence: Bool, secureNow: Bool) -> Response {
        if isSelecting {
            let selectDigit: Int?
            switch key {
            case let .char(c):
                if let d = c.wholeNumberValue, (1...Self.pageSize).contains(d) {
                    selectDigit = d
                } else {
                    selectDigit = nil
                }
            case let .keypadDigit(d) where (1...Self.pageSize).contains(d):
                selectDigit = d
            default:
                selectDigit = nil
            }
            if let digit = selectDigit {
                let index = pageStart + digit - 1
                guard candidates.indices.contains(index) else { return Response(consumed: true, commit: nil) }
                selectedIndex = index
                syncTail()
                finishRetype(moveCursor: .stayOnRetyped)
                return Response(consumed: true, commit: nil)
            }
        }

        switch key {
        case .char("-") where isSelecting:
            pageCandidates(delta: -Self.pageSize)
            return Response(consumed: true, commit: nil)
        case .pageUp where isSelecting:
            pageCandidates(delta: -Self.pageSize)
            return Response(consumed: true, commit: nil)
        case .pageDown, .equals:
            if isSelecting {
                pageCandidates(delta: Self.pageSize)
                return Response(consumed: true, commit: nil)
            }
            finishRetype(moveCursor: .none)
            // Item #232 PD-05: `=` passing through is not the user's choice, so it never learns.
            return Response(consumed: false, commit: commitShown(learnLocked: false, learnTail: key != .equals, blockBareASCII: true))
        case let .char(c) where Key.isLayoutCharacter(c):
            appendToBuffer(c, wholeSentence: wholeSentence, secure: secureNow)
            refreshRetypeSlot()
            return Response(consumed: true, commit: nil)
        case .space:
            let keys = tailKeys
            let lastChar = keys.last
            let endsWithToneOrSpace = lastChar == " " || lastChar == "3" || lastChar == "4" || lastChar == "6" || lastChar == "7"
            if !isSelecting, !keys.isEmpty, !endsWithToneOrSpace,
               let top = decoder.decode(keys + " ", previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates.first,
               top.language == .zh, top.edits.isEmpty, top.source != .literal {
                appendToBuffer(" ", wholeSentence: wholeSentence, secure: secureNow)
                refreshRetypeSlot()
                return Response(consumed: true, commit: nil)
            }
            finishRetype(moveCursor: .nextInSuffix)
            return Response(consumed: true, commit: nil)
        case .enter:
            finishRetype(moveCursor: .none)
            return Response(consumed: true, commit: commitShown(learnLocked: true, blockBareASCII: true))
        case .escape:
            cancelRetype()
            return Response(consumed: true, commit: nil)
        case .backspace:
            guard !tailKeys.isEmpty else { return Response(consumed: true, commit: nil) }
            buffer.removeLast()
            wholeSentenceKeyFlags.removeLast()
            refreshRetypeSlot()
            return Response(consumed: true, commit: nil)
        case .up, .down:
            guard !candidates.isEmpty else { return Response(consumed: true, commit: nil) }
            let step = key == .down ? 1 : -1
            if isSelecting {
                selectedIndex = min(max(selectedIndex + step, 0), candidates.count - 1)
                syncTail()
            } else {
                // Spec 014 (v0.1.3): the first `↓`/`↑` opens the retype list on the shown row.
                selectingFromIndex = selectedIndex
                isSelecting = true
            }
            return Response(consumed: true, commit: nil)
        case .tab:
            guard !candidates.isEmpty else { return Response(consumed: true, commit: nil) }
            if !isSelecting { selectingFromIndex = selectedIndex }
            selectedIndex = (selectedIndex + 1) % candidates.count
            syncTail()
            isSelecting = true
            return Response(consumed: true, commit: nil)
        case .left where isSelecting, .right where isSelecting:
            // TB23: the retyped slot is kept (like Space) and the list opens on the next/previous stop.
            finishRetype(moveCursor: key == .left ? .prevInPrefix : .nextInSuffix)
            if let cursor {
                beginSegmentSelecting(at: cursor)
                isSelecting = true
            }
            return Response(consumed: true, commit: nil)
        case .right:
            finishRetype(moveCursor: .nextInSuffix)
            return Response(consumed: true, commit: nil)
        case .left:
            finishRetype(moveCursor: .prevInPrefix)
            return Response(consumed: true, commit: nil)
        case let .punctuation(c):
            finishRetype(moveCursor: .none)
            if !buffer.isEmpty, keepPunctuationInComposition(), buffer.utf8.count < Self.wholeSentenceMaxKeys * 4 {
                appendPunctuationInComposition(c, wholeSentence: wholeSentence, secure: secureNow)
                return Response(consumed: true, commit: nil)
            }
            return Response(consumed: true, commit: punctuate(c))
        case .char, .keypadDigit, .shiftTab, .pageUp, .other:
            finishRetype(moveCursor: .none)
            return Response(consumed: false, commit: commitShown(learnLocked: false, blockBareASCII: true))
        }
    }

    private func refreshRetypeSlot() {
        selectedIndex = 0
        endSelecting()
        retype?.pinpointTexts = []
        let keys = tailKeys
        guard !keys.isEmpty else {
            candidates = []
            tail = []
            return
        }
        var decoded = decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates

        // Feature 1B (以詞定字): when retyping a single-syllable Chinese segment (e.g. `g4` for 是)
        // with a multi-character word (e.g. `hk4g4` -> 測試, `dl3g4` -> 考試), extract homophone
        // character(s) matching `originalTargetKeys` and surface them right after `#1`.
        if let state = retype, state.undo.originalTargetLanguage == .zh {
            let origKeys = Self.normalizedZhuyinKeys(state.undo.originalTargetKeys)
            if keys != state.undo.originalTargetKeys, keys != origKeys, decoder.isSingleZhuyinSyllable(origKeys) {
                var pinpoints: [Candidate] = []
                var pinpointSet: Set<String> = []
                let topText = decoded.first?.text
                for cand in decoded.prefix(8) where cand.language == .zh && cand.source != .literal && cand.source != .partial && cand.text.count >= 2 {
                    for ch in cand.text {
                        let chStr = String(ch)
                        guard chStr != state.undo.originalTargetText,
                              chStr != topText,
                              !pinpointSet.contains(chStr),
                              decoder.containsExactChinese(chStr, forKeys: origKeys) else { continue }
                        pinpointSet.insert(chStr)
                        pinpoints.append(Candidate(
                            text: chStr,
                            language: .zh,
                            edits: [],
                            score: 0,
                            source: .lexicon,
                            segments: [.init(text: chStr, language: .zh, isTail: false, end: keys.utf8.count)]
                        ))
                        if pinpoints.count >= 3 { break }
                    }
                    if pinpoints.count >= 3 { break }
                }
                if !pinpoints.isEmpty, let first = decoded.first {
                    let rest = decoded.dropFirst().filter { !pinpointSet.contains($0.text) }
                    decoded = [first] + pinpoints + rest
                    retype?.pinpointTexts = pinpointSet
                }
            }
        }

        candidates = decoded
        syncTail()
    }

    /// Feature 1A: detects when a retyped multi-character Chinese word ends with `1...3` leading
    /// Chinese suffix pieces AND its remaining prefix matches `originalTargetKeys` (e.g. `[是]打`
    /// retyped as `試打` -> absorbs leading `打` so the result is `試打`, never `試打打`).
    private func retypeSuffixOverlap(for text: String, state: RetypeState) -> (pieceCount: Int, suffixText: String, suffixKeyBytes: Int)? {
        guard state.undo.originalTargetLanguage == .zh,
              !state.suffixPieces.isEmpty,
              text.count >= 2 else { return nil }
        let origKeys = Self.normalizedZhuyinKeys(state.undo.originalTargetKeys)
        guard !origKeys.isEmpty else { return nil }
        let maxK = min(3, state.suffixPieces.count)
        for k in stride(from: maxK, through: 1, by: -1) {
            let slice = state.suffixPieces[0..<k]
            guard slice.allSatisfy({ $0.language == .zh && !$0.isPunctuation && !$0.isTail }) else { continue }
            let suffixText = slice.map(\.text).joined()
            guard !suffixText.isEmpty, text.count > suffixText.count, text.hasSuffix(suffixText) else { continue }
            let prefixText = String(text.dropLast(suffixText.count))
            guard isPhoneticallyCompatible(prefixText, forZhuyinKeys: origKeys) else { continue }
            guard let lastPiece = slice.last else { continue }
            return (k, suffixText, lastPiece.end)
        }
        return nil
    }

    private func cancelRetype() {
        guard let state = retype else { return }
        retype = nil
        let u = state.undo
        buffer = u.buffer
        wholeSentenceKeyFlags = u.wholeSentenceKeyFlags
        fixed = u.fixed
        tail = u.tail
        candidates = u.candidates
        selectedIndex = u.selectedIndex
        cursor = u.cursor
        enteredCursorViaTab = u.enteredCursorViaTab
        visitedUncertainSegments = u.visitedUncertainSegments
        editJumpHistory = u.editJumpHistory
        lastGenerated = u.lastGenerated
        chunkCache = nil
        endSelecting()
    }

    private func finishRetype(moveCursor: RetypeFinishCursor) {
        guard let state = retype else { return }
        // Item #232 PD-23 owner ruling: an empty retype slot (cleared with Backspace) cancels the
        // retype and restores the original text; it never deletes the focused range.
        guard !tailKeys.isEmpty else { return cancelRetype() }
        retype = nil
        pickAwaitsPin = true

        var slotPieces = tail
        let slotKeys = tailKeys
        let slotText = Self.join(slotPieces).text
        var absorbedSuffixPieces = 0
        var absorbedSuffixKeyBytes = 0

        if !slotPieces.isEmpty, candidates.indices.contains(selectedIndex),
           state.pinpointTexts.contains(candidates[selectedIndex].text) {
            // Feature 1B (以詞定字): restore the slot's raw keys to `originalTargetKeys` (e.g. `g4`,
            // NOT `hk4g4`) while locking the chosen pinpoint character (e.g. `試`).
            let chosenText = candidates[selectedIndex].text
            let prefixBytes = tailStart
            buffer = String(decoding: buffer.utf8.prefix(prefixBytes), as: UTF8.self) + state.undo.originalTargetKeys
            wholeSentenceKeyFlags = Array(wholeSentenceKeyFlags.prefix(prefixBytes)) + state.undo.originalTargetFlags
            let newEnd = buffer.utf8.count
            slotPieces = [Piece(
                start: prefixBytes,
                end: newEnd,
                text: chosenText,
                original: state.undo.originalTargetText,
                language: .zh,
                isTail: false
            )]
        } else if !slotPieces.isEmpty, let overlap = retypeSuffixOverlap(for: slotText, state: state) {
            // Feature 1A: absorb overlapping leading suffix piece(s) and lock the combined phrase
            // against `originalTargetText + overlap.suffixText` so commit learns `(slotKeys, slotText)`.
            absorbedSuffixPieces = overlap.pieceCount
            absorbedSuffixKeyBytes = overlap.suffixKeyBytes
            slotPieces = [Piece(
                start: tailStart,
                end: buffer.utf8.count,
                text: slotText,
                original: state.undo.originalTargetText + overlap.suffixText,
                language: .zh,
                isTail: false
            )]
        } else if slotPieces.count == 1 {
            let p = slotPieces[0]
            if selectedIndex != 0, let top = candidates.first, top.text != p.text {
                slotPieces[0] = Piece(start: p.start, end: p.end, text: p.text, original: top.text, language: p.language, isTail: p.isTail, isPunctuation: p.isPunctuation)
            } else if slotKeys == state.undo.originalTargetKeys, slotText != state.undo.originalTargetText {
                slotPieces[0] = Piece(start: p.start, end: p.end, text: p.text, original: state.undo.originalTargetText, language: p.language, isTail: p.isTail, isPunctuation: p.isPunctuation)
            }
        }

        let prefixPieces = fixed
        let suffixBase = buffer.utf8.count
        let remainingSuffixKeys = String(decoding: state.suffixKeys.utf8.dropFirst(absorbedSuffixKeyBytes), as: UTF8.self)
        let remainingSuffixFlags = Array(state.suffixFlags.dropFirst(absorbedSuffixKeyBytes))
        buffer += remainingSuffixKeys
        wholeSentenceKeyFlags += remainingSuffixFlags
        let restoredSuffix: [Piece] = state.suffixPieces.dropFirst(absorbedSuffixPieces).map { p in
            var np = Piece(
                start: p.start - absorbedSuffixKeyBytes + suffixBase,
                end: p.end - absorbedSuffixKeyBytes + suffixBase,
                text: p.text,
                original: p.original,
                language: p.language,
                isTail: p.isTail,
                isPunctuation: p.isPunctuation
            )
            np.beamAlternatives = p.beamAlternatives
            np.multiBeamAlternatives = p.multiBeamAlternatives
            np.minBeamDiffRank = p.minBeamDiffRank
            np.isPinned = p.isPinned
            np.pinnedByPick = p.pinnedByPick
            np.isUserLocked = p.isUserLocked
            np.ownsSpaceAfter = p.ownsSpaceAfter
            np.spaceBefore = p.spaceBefore
            np.ignoresOwnedSpace = p.ignoresOwnedSpace
            np.addedSpaces = p.addedSpaces
            np.chosen = p.chosen
            return np
        }

        var all = prefixPieces + slotPieces + restoredSuffix
        if !slotPieces.isEmpty { setSpaceBefore(prefixPieces.count, in: &all) }
        let fixedCount = all.lastIndex(where: \.isFixedBoundary).map { $0 + 1 } ?? 0
        fixed = Array(all[..<fixedCount])
        let rest = Array(all[fixedCount...])
        lastGenerated = nil
        chunkCache = nil
        if rest.isEmpty {
            candidates = []
            tail = []
            selectedIndex = 0
        } else {
            rebuildTail(rest)
        }

        let stops = editableStops
        let slotStartIdx = prefixPieces.count
        let suffixStartIdx = prefixPieces.count + slotPieces.count
        switch moveCursor {
        case .none:
            cursor = nil
        case .stayOnRetyped:
            cursor = stops.last { $0 >= slotStartIdx && $0 < suffixStartIdx }
                ?? stops.first { $0 >= suffixStartIdx }
                ?? stops.last
        case .nextInSuffix:
            cursor = stops.first { $0 >= suffixStartIdx }
        case .prevInPrefix:
            cursor = stops.last { $0 < slotStartIdx } ?? stops.first
        }
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        endSelecting()
    }

    // MARK: - M1-3: Whole-sentence personal memory sub-phrase application

    private struct AlignedUnit {
        let keys: String
        let text: String
        let language: Language
        let leadingSpace: Bool
        let isPunctuation: Bool
    }

    /// Scans `primary` (a Key2Text generated sentence for `keys`) left-to-right longest-match-first
    /// against `decoder.learnedMatch`, honoring Spec 048 context prefixes, tombstones, and
    /// single-syllable thresholds. Returns the patched sentence if any sub-phrase changed, else nil.
    private func patchGeneratedWithPersonalMemory(_ primary: String, keys: String) -> String? {
        guard !primary.isEmpty, !keys.isEmpty,
              let units = alignUnitsForPersonalMemory(primary: primary, keys: keys),
              !units.isEmpty else { return nil }

        var out = ""
        var changed = false
        var i = 0
        while i < units.count {
            let maxSpan = min(6, units.count - i)
            var matched: (len: Int, text: String)?
            if !units[i].isPunctuation {
                for spanLen in stride(from: maxSpan, through: 1, by: -1) {
                    var crossesBoundary = false
                    var subKeys = ""
                    for j in i..<(i + spanLen) {
                        if units[j].isPunctuation || (j > i && units[j].leadingSpace) {
                            crossesBoundary = true
                            break
                        }
                        subKeys += units[j].keys
                    }
                    if crossesBoundary || subKeys.isEmpty || subKeys.utf8.count > Self.maxAutoLearnTailKeys {
                        continue
                    }
                    let preceding = tailPrecedingText + out
                    if let hit = decoder.learnedMatch(for: subKeys, precedingText: preceding) {
                        matched = (spanLen, hit.text)
                        break
                    }
                    // For English/ASCII spans whose key slice kept a trailing separator space, also check trimmed keys.
                    if units[i + spanLen - 1].language == .en, subKeys.hasSuffix(" ") {
                        let trimmed = String(subKeys.dropLast())
                        if !trimmed.isEmpty, let hit = decoder.learnedMatch(for: trimmed, precedingText: preceding) {
                            matched = (spanLen, hit.text)
                            break
                        }
                    }
                }
            }

            if let match = matched {
                if units[i].leadingSpace { out += " " }
                var origText = ""
                for j in i..<(i + match.len) {
                    origText += units[j].text
                }
                if match.text != origText { changed = true }
                out += match.text
                i += match.len
            } else {
                if units[i].leadingSpace { out += " " }
                out += units[i].text
                i += 1
            }
        }

        return changed && out != primary ? out : nil
    }

    private func alignUnitsForPersonalMemory(primary: String, keys: String) -> [AlignedUnit]? {
        let keyBytes = Array(keys.utf8)
        // Fast path: pure Chinese sentence whose syllable count matches character count.
        if let syllables = splitByZhuyinSyllables(text: primary, keys: keys, baseOffset: 0) {
            return syllables.map { p in
                let k = String(decoding: keyBytes[p.start..<p.end], as: UTF8.self)
                return AlignedUnit(keys: k, text: p.text, language: .zh, leadingSpace: false, isPunctuation: false)
            }
        }

        // General path: segment via rule engine and align `primary` onto pieces (tolerating optional
        // ASCII spaces), then refine multi-character Chinese pieces into individual Zhuyin syllables
        // so personal memory matches even across rule-engine word boundaries.
        let rulePieces = decodeSegmentedPieces(
            keys,
            baseOffset: 0,
            previousLanguage: tailLanguage,
            precedingText: tailPrecedingText
        )
        guard !rulePieces.isEmpty else { return nil }

        var idx = primary.startIndex
        var units: [AlignedUnit] = []
        var previous: Piece?
        for piece in rulePieces {
            var hadSpace = false
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation, !previous.ownsSpaceAfter,
               piece.language == .en || previous.language == .en {
                if idx < primary.endIndex, primary[idx] == " " {
                    hadSpace = true
                    idx = primary.index(after: idx)
                }
            }
            let len = piece.text.count
            guard let end = primary.index(idx, offsetBy: len, limitedBy: primary.endIndex) else { return nil }
            let slice = String(primary[idx..<end])
            idx = end
            var pieceKeys = String(decoding: keyBytes[piece.start..<piece.end], as: UTF8.self)
            // If a trailing space after an explicit tone key (3/4/6/7) was absorbed into a Chinese
            // piece before an English token, trim that inter-word space so syllable/key alignment stays exact.
            if piece.language == .zh, pieceKeys.hasSuffix(" ") {
                let beforeSpace = pieceKeys.dropLast().last
                if beforeSpace == "3" || beforeSpace == "4" || beforeSpace == "6" || beforeSpace == "7" {
                    pieceKeys.removeLast()
                }
            }
            if piece.language == .zh, slice.count > 1,
               let subSyllables = splitByZhuyinSyllables(text: slice, keys: pieceKeys, baseOffset: 0) {
                let subKeyBytes = Array(pieceKeys.utf8)
                for (offset, sp) in subSyllables.enumerated() {
                    let sk = String(decoding: subKeyBytes[sp.start..<sp.end], as: UTF8.self)
                    units.append(AlignedUnit(
                        keys: sk,
                        text: sp.text,
                        language: .zh,
                        leadingSpace: offset == 0 ? hadSpace : false,
                        isPunctuation: false
                    ))
                }
            } else {
                units.append(AlignedUnit(
                    keys: pieceKeys,
                    text: slice,
                    language: piece.language,
                    leadingSpace: hadSpace,
                    isPunctuation: piece.isPunctuation
                ))
            }
            previous = piece
        }
        guard idx == primary.endIndex else { return nil }
        return units
    }

    private func learn(_ input: String, _ chosen: String, precedingText: String) {
        onLearn?(input, chosen)
        do {
            // Spec 084 Behavior 9: "never learn" for 用line also holds for 用 line.
            let form = Key2TextOutputFilter.withoutMixedSpaces
            let isSameWord: ((String) -> Bool)? = spacesMixedText ? { form($0) == form(chosen) } : nil
            if case .recorded = try decoder.learn(input: input, chosen: chosen, precedingText: precedingText, isSameWord: isSameWord) {
                onPersonalMemoryUpdated()
            }
        } catch {
            diagnostics.append("learn failed: \(error)")
        }
    }

    private func displayText(_ c: Candidate) -> String {
        guard c.language == .en, c.source != .literal,
              let first = buffer.first, first.isUppercase else { return c.text }
        return c.text.prefix(1).uppercased() + c.text.dropFirst()
    }
}

/// Routes keys to a session, or passes everything through when the session
/// could not be created (e.g. the lexicon failed to load; Spec 002 I13).
public final class KeyRouter {
    public let session: CompositionSession?
    public let failure: String?

    public init(provider: () throws -> CompositionSession) {
        do {
            session = try provider()
            failure = nil
        } catch {
            session = nil
            failure = "\(error)"
        }
    }

    public func handle(_ key: Key) -> Response {
        session?.handle(key) ?? Response(consumed: false, commit: nil)
    }
}
