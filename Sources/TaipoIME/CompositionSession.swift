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
    /// Spec 005: above this many keys, leading phrases are committed automatically…
    public static let autoCommitAbove = 24
    /// …keeping at least this many keys composing.
    public static let keepKeys = 12
    /// Spec 043 Behavior 10: hard key cap in whole-sentence Key2Text mode (`enc_len - 2`).
    public static let wholeSentenceMaxKeys = 158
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
        /// Spec 057 Behavior 3: the user replaced this piece on the draft rail. No later decode
        /// ever changes it.
        var isUserLocked = false
        /// Spec 062 LK1: `text` ends with the shown space between two Chinese parts, so `join` adds none.
        var ownsSpaceAfter = false
        /// Spec 062 LK7: the characters (offsets in `text`) the user picked or locked. No recompute changes them.
        var chosen: Set<Int> = []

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

    private let decoder: Decoder
    public private(set) var buffer = ""
    /// The tail's candidates (the whole buffer's when nothing is locked).
    /// Spec 052 + v0.1.2: every assignment passes through `shaped(_:)` (`withZhuyinLiteral`, then
    /// `withAmbiguousVerbatimFallback`, then the Mac-only `withMacPhysicalKeyboardPriors`), the one
    /// shared place for both macOS and iOS.
    public private(set) var candidates: [Candidate] = [] {
        didSet { candidates = shaped(candidates) }
    }
    /// The selected tail candidate.
    public private(set) var selectedIndex = 0
    public private(set) var previousLanguage: Language?
    public private(set) var diagnostics: [String] = []
    /// Spec 013: while on, every key goes to the app untouched.
    public private(set) var isEnglishMode = false
    private var deepenedBuffer: String?
    /// Spec 036: segments before the tail; empty, or ending with a locked segment.
    private var fixed: [Piece] = []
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
    /// Spec 043 FK6/FK7: per-key flag aligned 1:1 with `buffer` (every layout key and Space is
    /// 1-byte ASCII), recording whether each key was typed while whole-sentence mode was enabled.
    /// Guarantees `contains(true)` is false whenever no whole-sentence keys remain in `buffer`
    /// after clear, Backspace, or autoCommit, regardless of arbitrary mid-composition toggles.
    private var wholeSentenceKeyFlags: [Bool] = []
    /// Spec 043 Behavior 10 & Spec 046 Behavior 8: last model result(s) inserted for the active
    /// clause (`tailKeys` at `fixedCount`), preserved when typing past 32 keys (using `primary` as
    /// prefix, honoring any pinned `.learned` candidate at `#1`) or when backspacing back to `tailKeys`.
    private var lastGenerated: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)?
    /// Spec 043 Behavior 10: cached decode of completed ≤ 32-key chunks when typing > 32 keys
    /// without an anchor, keeping each keystroke O(1) instead of re-decoding every earlier chunk.
    private var chunkCache: (keys: String, text: String, language: Language?)?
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

    public init(decoder: Decoder, isLearningEnabled: @escaping () -> Bool = { LearningSettings.isEnabled() },
                punctuationStyle: @escaping () -> PunctuationStyle = { PunctuationSettings.current() },
                wholeSentenceKey2Text: @escaping () -> Bool = { false },
                isSecureInput: @escaping () -> Bool = { false },
                twoStageEnterReview: @escaping () -> Bool = { false },
                vimEditNavigation: @escaping () -> Bool = { false },
                keepPunctuationInComposition: @escaping () -> Bool = { false },
                preferMacPhysicalKeyboardPriors: @escaping () -> Bool = { false }) {
        self.decoder = decoder
        self.isLearningEnabled = isLearningEnabled
        self.punctuationStyle = punctuationStyle
        self.wholeSentenceKey2Text = wholeSentenceKey2Text
        self.isSecureInput = isSecureInput
        self.twoStageEnterReview = twoStageEnterReview
        self.vimEditNavigation = vimEditNavigation
        self.keepPunctuationInComposition = keepPunctuationInComposition
        self.preferMacPhysicalKeyboardPriors = preferMacPhysicalKeyboardPriors
    }

    /// True while composing a regular buffer or retyping an in-place segment slot.
    private var isComposing: Bool { !buffer.isEmpty || retype != nil }

    /// True while editing an in-place segment slot created by pressing `Backspace` on a segment.
    public var isRetyping: Bool { retype != nil }

    /// True when the active tail has non-empty keys and no locked segments of its own (either
    /// `fixed` is empty or `fixed` ends at a punctuation clause boundary), so Key2Text may convert
    /// `key2TextInput` (`tailKeys`). Disabled during in-place segment retype.
    public var canConvertActiveTail: Bool {
        retype == nil && !tailKeys.isEmpty
            && (fixed.isEmpty || fixed.last?.isPunctuation == true || fixed.last?.isPinned == true)
    }

    /// Raw key slice of the active clause sent to Key2Text (`buffer` when `fixed` is empty, or
    /// `tailKeys` for subsequent clauses after a punctuation boundary).
    public var key2TextInput: String { tailKeys }

    /// Whole-sentence rules apply: the mode is on, or a part of this draft was locked or picked while it
    /// was (Spec 062 LK6: a stopped model must not send such a draft in parts).
    private var usesWholeSentence: Bool { wholeSentenceKey2Text() || draftStaysWhole }

    /// Spec 043 Behavior 10: true when whole-sentence Key2Text mode is active and the current
    /// active clause already has a model result (so Enter and punctuation commit/continue with zero wait).
    public var hasGeneratedForCurrentBuffer: Bool {
        usesWholeSentence && canConvertActiveTail
            && lastGenerated?.fixedCount == fixed.count
            && lastGenerated?.tailKeys == tailKeys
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
    private func withZhuyinLiteral(_ list: [Candidate]) -> [Candidate] {
        guard let top = list.first, !list.contains(where: { $0.source == .zhuyin }),
              !isEnglishMode, retype == nil, cursor == nil else { return list }
        let keys = tailKeys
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
    private func withAmbiguousVerbatimFallback(_ list: [Candidate]) -> [Candidate] {
        guard !list.isEmpty, !isEnglishMode, retype == nil, cursor == nil else { return list }
        let keys = tailKeys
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
    /// before it compares). Each step is idempotent, so re-shaping a restored snapshot is a no-op.
    private func shaped(_ list: [Candidate]) -> [Candidate] {
        guard let onGuardFired else {
            return withMacPhysicalKeyboardPriors(withAmbiguousVerbatimFallback(withZhuyinLiteral(withoutGibberishVerbatim(list))))
        }
        // Item #186 diagnostics (`taipo trace` / `taipo sim`): report each step that changed the list.
        let cleaned = withoutGibberishVerbatim(list)
        if cleaned != list { onGuardFired("withoutGibberishVerbatim") }
        let literal = withZhuyinLiteral(cleaned)
        if literal != cleaned { onGuardFired("withZhuyinLiteral") }
        let fallback = withAmbiguousVerbatimFallback(literal)
        if fallback != literal { onGuardFired("withAmbiguousVerbatimFallback") }
        let priors = withMacPhysicalKeyboardPriors(fallback)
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
    private func withMacPhysicalKeyboardPriors(_ list: [Candidate]) -> [Candidate] {
        guard let first = list.first, first.source != .learned, preferMacPhysicalKeyboardPriors(),
              !isEnglishMode, retype == nil, cursor == nil else { return list }
        let keys = tailKeys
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
                let decodedRest = decodeChunked(restKeys, previousLanguage: .zh)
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
                restText = decodeChunked(restKeys, previousLanguage: .zh)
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
    private func withoutGibberishVerbatim(_ list: [Candidate]) -> [Candidate] {
        guard list.count > 1, !isEnglishMode, list[0].text.contains(where: SegmentCorrectionModel.isCJK) else { return list }
        var generated: Set<String> = []
        if let anchor = lastGenerated, anchor.tailKeys == tailKeys, anchor.fixedCount == fixed.count {
            generated = Set(anchor.texts)
        }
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

    public var displayCandidates: [String] { candidates.map(displayText) }
    /// Candidates matching `currentList` (whole-sentence at end, segment choices when cursor is on a segment),
    /// guaranteed 1-to-1 with `select(_ index:)`.
    public var currentDisplayCandidates: [String] {
        cursor == nil ? currentList.map(displayText) : currentList.map(\.text)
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
        let activeBeamTexts = (canConvertActiveTail && lastGenerated?.fixedCount == fixed.count && lastGenerated?.tailKeys == tailKeys)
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
    public var currentCandidates: [Candidate] { currentList }
    /// The highlighted row of `currentList`: where the current text is in it.
    public var currentIndex: Int {
        guard let cursor else { return selectedIndex }
        if let snap = selectingSnapshot, snap.cursor == cursor {
            return snap.choiceIndex
        }
        let text = pieces[cursor].text
        return segmentChoices(cursor).firstIndex { $0.candidate.text == text } ?? 0
    }
    /// Number of rows in `currentList`.
    public var currentCount: Int { currentList.count }
    /// Spec 014: index of the first candidate on the selection's page.
    public var pageStart: Int { currentIndex / Self.pageSize * Self.pageSize }
    /// Spec 014: the candidates the window shows (the selection's page).
    public var visibleCandidates: [String] {
        let list = currentList
        let texts = cursor == nil ? list.map(displayText) : list.map(\.text)
        return Array(texts[min(pageStart, list.count)..<min(pageStart + Self.pageSize, list.count)])
    }

    public func handle(_ key: Key) -> Response {
        draftRevision &+= 1
        if isEnglishMode { return pass() }
        let secureNow = isSecureInput()
        // Item #232 PD-04 owner ruling (ADR-005 Red Line A): under Secure Input every key passes
        // through to the app. Nothing composes and nothing learns; a composition that was open when
        // Secure Input turned on is discarded without a commit (the Rust core drops it the same way).
        if secureNow {
            if isComposing { clear() }
            return pass()
        }
        if !isComposing {
            bufferTaintedBySecureInput = false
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
        switch key {
        case .char("-") where isReviewing:
            pageCandidates(delta: -Self.pageSize)
            return Response(consumed: true, commit: nil)
        case let .char(c) where Key.isLayoutCharacter(c):
            if wholeSentence {
                let committed = (tailKeys.utf8.count >= Self.wholeSentenceMaxKeys || buffer.utf8.count >= Self.wholeSentenceMaxKeys * 4)
                    ? commitShown(learnLocked: false)
                    : nil
                appendToBuffer(c, wholeSentence: wholeSentence, secure: secureNow)
                refresh()
                return Response(consumed: true, commit: committed)
            }
            appendToBuffer(c, wholeSentence: wholeSentence, secure: secureNow)
            refresh()
            return Response(consumed: true, commit: autoCommit())
        case .space:
            guard !buffer.isEmpty else { return pass() }
            if let cursor {
                commitActiveSelectionMergeIfNeeded()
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
                if tailKeys.utf8.count >= Self.wholeSentenceMaxKeys || buffer.utf8.count >= Self.wholeSentenceMaxKeys * 4 {
                    let text = commitShown(learnLocked: false)
                    return Response(consumed: true, commit: text + " ")
                }
                appendToBuffer(" ", wholeSentence: wholeSentence, secure: secureNow)
                refresh()
                return Response(consumed: true, commit: nil)
            }
            // Spec 036 Behavior 7: tone 1 or commit is decided on the tail's keys.
            let keys = tailKeys
            if !keys.isEmpty, let top = decoder.decode(keys + " ", previousLanguage: tailLanguage).candidates.first,
               top.language == .zh, top.edits.isEmpty, top.source != .literal {
                appendToBuffer(" ", wholeSentence: wholeSentence, secure: secureNow)
                refresh()
                return Response(consumed: true, commit: autoCommit())
            }
            // Space never commits an unfinished tail (Spec 003 X14): take the first candidate that
            // explains every key without edits. This is not the user's choice, so nothing is learned.
            var learn = true
            if candidates.indices.contains(selectedIndex), candidates[selectedIndex].source == .partial,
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
            // Spec 062 LK3: nothing typed since the last lock: take that lock back, keys and text stay.
            if let lock = segmentLocks.stack.last, lock.before.buffer == buffer {
                let older = segmentLocks.stack.dropLast()
                restoreInline(lock.before)
                segmentLocks.stack = Array(older)
                return Response(consumed: true, commit: nil)
            }
            buffer.removeLast()
            wholeSentenceKeyFlags.removeLast()
            if buffer.isEmpty {
                clear()  // Spec 062 SP5: also the locks, the undo and the caches
                return Response(consumed: true, commit: nil)
            }
            // Spec 036 Behavior 9: a locked segment that lost a key is no longer locked;
            // punctuation pieces stay fixed boundaries until backspaced themselves.
            let keys = buffer.utf8.count
            fixed.removeAll { $0.end > keys }
            while let last = fixed.last, !last.isFixedBoundary { fixed.removeLast() }
            // LK3: back at the keys of the last lock: exactly what was shown then.
            if let lock = segmentLocks.stack.last, lock.after.buffer == buffer {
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
        // Item #232 PD-04: under Secure Input nothing composes, so a click does nothing.
        guard !secureInputTouch() else { return nil }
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
                applySegmentChoice(at: cursor, choice: list[index], from: nil)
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
              !isSelecting, fixed.isEmpty, cursor == nil, buffer == expected,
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
        for text in texts.map(Key2TextOutputFilter.collapseInterCJKSpaces) where !text.isEmpty {
            if seen.insert(text).inserted {
                unique.append(text)
                if unique.count >= 4 { break }
            }
        }
        guard !unique.isEmpty else { return false }

        // M1-3: apply personal memory sub-phrases onto the primary Key2Text sentence (O(1) skip when empty),
        // putting the patched sentence at #0 while preserving the unpatched Key2Text primary at #1.
        if decoder.hasPersonalEntries,
           let patched = patchGeneratedWithPersonalMemory(unique[0], keys: expected),
           patched != unique[0] {
            unique.removeAll { $0 == patched }
            unique.insert(patched, at: 0)
            onGuardFired?("patchGeneratedWithPersonalMemory")
        }

        let merged = mergeGeneratedCandidates(unique, with: candidates)
        lastGenerated = (tailKeys: expected, fixedCount: fixed.count, texts: unique, primary: merged.first?.text ?? unique[0])
        let unchanged = merged.count == candidates.count
            && zip(merged, candidates).allSatisfy { $0.text == $1.text && $0.source == $1.source }
        guard !unchanged else { return false }
        candidates = merged
        selectedIndex = 0
        syncTail()
        draftRevision &+= 1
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
        guard !isSelecting, fixed.isEmpty, cursor == nil, !buffer.isEmpty, buffer != deepenedBuffer,
              !hasGeneratedForCurrentBuffer, !PureDigitVerbatimGuard.isProtected(buffer),
              Decoder.canDeepen(buffer) else { return false }
        deepenedBuffer = buffer
        let deeper = shaped(decoder.decode(buffer, previousLanguage: previousLanguage,
                                           precedingText: compositionPrecedingText, deep: true).candidates)
        guard deeper.map(\.text) != candidates.map(\.text) else { return false }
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
        return isComposing ? commitShown(learnLocked: false, blockBareASCII: true) : nil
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
        let currentMarked = markedText
        let style = punctuationStyle()
        let previous: Character? = style.halfWidth || !style.halfWidthAfterASCII ? nil : currentMarked.last
        let punctText = Punctuation.output(for: key, style: style, previous: previous)
        let punctLang: Language = punctText.unicodeScalars.allSatisfy(\.isASCII) ? .en : .zh

        prepareSegmentsForReview()
        let prevEnd = buffer.utf8.count
        appendToBuffer(key, wholeSentence: wholeSentence, secure: secure)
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
        guard let last = leading.last else { return nil }
        let text = Self.join(leading).text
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
    private var tailStart: Int { fixed.last?.end ?? 0 }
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
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation, !previous.ownsSpaceAfter,
               piece.language == .en || previous.language == .en {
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
    private func pieces(of candidate: Candidate) -> [Piece] {
        let base = tailStart, end = buffer.utf8.count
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
        guard !result.isEmpty, result.last?.end == end, Self.join(result).text == shown else {
            return [Piece(start: base, end: end, text: shown, language: candidate.language, isTail: false)]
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
        endSelecting()
    }

    private func commitActiveSelectionMergeIfNeeded() {
        guard let cursor, let snap = selectingSnapshot, snap.cursor == cursor,
              snap.choices.indices.contains(snap.choiceIndex) else { return }
        let choice = snap.choices[snap.choiceIndex]
        if choice.spanCount > 1 {
            adjustIndicesForMergedSpan(at: cursor, absorbedCount: choice.spanCount - 1)
            invalidateNearbySegmentChoices(around: cursor, includeSelf: true)
        } else if choice.candidate.text != (snap.fixed + snap.tail)[cursor].text {
            invalidateNearbySegmentChoices(around: cursor, includeSelf: false)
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
        let merged = Piece(
            start: first.start,
            end: last.end,
            text: choice.candidate.text,
            original: choice.originalSpanText,
            language: choice.candidate.language,
            isTail: false,
            isPunctuation: false
        )
        all.replaceSubrange(index..<(index + span), with: [merged])
        let count = all.lastIndex(where: \.isFixedBoundary).map { $0 + 1 } ?? 0
        fixed = Array(all[..<count])
        if !canConvertActiveTail { lastGenerated = nil }
        rebuildTail(Array(all[count...]))
    }

    /// Changes one segment's text, then moves the tail boundary to just after the last locked segment
    /// (Spec 036 Behavior 1, 5).
    private func setText(_ index: Int, _ text: String, language: Language? = nil) {
        if index < fixed.count {
            fixed[index].text = text
            fixed[index].language = language ?? (text == fixed[index].original ? fixed[index].originalLanguage : fixed[index].language)
        } else {
            let i = index - fixed.count
            tail[i].text = text
            tail[i].language = language ?? (text == tail[i].original ? tail[i].originalLanguage : tail[i].language)
        }
        let all = pieces
        let count = all.lastIndex(where: \.isFixedBoundary).map { $0 + 1 } ?? 0
        guard count != fixed.count else { return }
        fixed = Array(all[..<count])
        if !canConvertActiveTail { lastGenerated = nil }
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
        canConvertActiveTail && lastGenerated?.fixedCount == fixed.count && lastGenerated?.tailKeys == tailKeys
    }

    private func prepareSegmentsForReview(perCharacter: Bool = false) {
        let beamTexts = hasModelReplyForTail
            ? (lastGenerated?.texts ?? [])
            : []
        splitMonolithicTailIfNeeded()
        if perCharacter { splitMultiCharacterTailPieces() }
        if !beamTexts.isEmpty {
            attachBeamAlternatives(from: beamTexts)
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
        var display = displayPieces
        if Self.join(display).text != shown {
            tail = savedTail
            display = displayPieces
        }
        let bytes = Array(buffer.utf8)
        let pieces = display.map { piece -> SegmentEditPiece in
            let lo = min(max(piece.start, 0), bytes.count)
            let hi = min(max(piece.end, lo), bytes.count)
            return SegmentEditPiece(
                text: piece.text,
                keys: String(decoding: bytes[lo..<hi], as: UTF8.self),
                language: piece.language,
                isPunctuation: piece.isPunctuation,
                isTail: piece.isTail,
                beamAlternatives: piece.beamAlternatives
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

        func with(revision: Int? = nil, locks: SegmentLocks? = nil) -> InlineUndoSnapshot {
            InlineUndoSnapshot(revision: revision ?? self.revision, buffer: buffer, wholeSentenceKeyFlags: wholeSentenceKeyFlags,
                               fixed: fixed, tail: tail, candidates: candidates, selectedIndex: selectedIndex,
                               lastGenerated: lastGenerated, locks: locks ?? self.locks)
        }

        var withoutOlderLocks: InlineUndoSnapshot { with(locks: SegmentLocks(forcesPrefix: locks.forcesPrefix)) }
    }

    /// Spec 062 LK1/LK3: one lock, as the draft right before it and right after it. Their `locks` leave
    /// out the older locks: the stack holds them already (SP16). The locked text itself is ordinary
    /// pinned pieces in `fixed`.
    private struct SegmentLock {
        let before: InlineUndoSnapshot
        let after: InlineUndoSnapshot
    }

    private struct SegmentLocks {
        /// The locks Backspace can still take back, oldest first.
        var stack: [SegmentLock] = []
        /// LK2: the rest is decoded with the fixed text forced as the start of the sentence.
        var forcesPrefix = false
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
    /// Spec 062 SP16: at this many locks no more prefix words are offered.
    public static let maxSegmentLocks = 64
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
        guard target.revision == draftRevision, !buffer.isEmpty, retype == nil else { return .stale }
        guard !isSecureInput(), !bufferTaintedBySecureInput, target.grain.isEditable else { return .invalid }
        if case let .replace(text) = operation, text.trimmingCharacters(in: .whitespaces).isEmpty { return .invalid }
        let before = currentInlineUndo()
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
        pinAllShownPieces()
        let grain = target.grain
        var pickEnd: Int?
        var all = pieces
        guard all.indices.contains(grain.pieceIndex) else {
            restoreInline(before)
            return .stale
        }
        switch operation {
        case let .replace(text):
            let range = grain.characterOffset..<(grain.characterOffset + grain.text.count)
            guard replaceCharacters(range, of: grain.pieceIndex, with: text, in: &all) else {
                restoreInline(before)
                return .stale
            }
            pickEnd = grain.characterOffset + text.trimmingCharacters(in: .whitespaces).count
            adoptInlinePieces(all)
        case .delete:
            var chars = Array(all[grain.pieceIndex].text)
            let range = grain.characterOffset..<(grain.characterOffset + grain.text.count)
            guard range.upperBound <= chars.count else { restoreInline(before); return .stale }
            chars.removeSubrange(range)
            let rest = String(chars).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                removePieceAndKeys(&all, at: grain.pieceIndex)
            } else {
                all[grain.pieceIndex].text = rest
                all[grain.pieceIndex].chosen = Self.offsets(all[grain.pieceIndex].chosen, replacing: range, count: 0)
                all[grain.pieceIndex].language = Self.inferredLanguage(for: rest)
            }
            adoptInlinePieces(all)
        }
        draftRevision &+= 1
        inlineUndo = before.with(revision: draftRevision)
        lastPick = pickEnd.map { (draftRevision, grain.pieceIndex, $0) }
        if staysWhole { draftStaysWhole = true }
        // Spec 062 LK4: the edit pins the whole draft; Backspace deletes keys again and never takes the edit back.
        segmentLocks.stack = []
        if pieces.isEmpty {
            clear()
            return .applied(InlineDraft(revision: draftRevision, text: "", grains: [], canUndo: false))
        }
        return .applied(makeInlineDraft() ?? InlineDraft(revision: draftRevision, text: markedText, grains: [], canUndo: true))
    }

    /// Spec 061 PK1: writes `text` over the characters `range` of piece `index` (a pick). Only those
    /// characters change: no grain before or after is decoded again. The piece keeps its keys and
    /// becomes the user's. False when `range` is outside the piece.
    private func replaceCharacters(_ range: Range<Int>, of index: Int, with text: String, in all: inout [Piece]) -> Bool {
        guard all.indices.contains(index) else { return false }
        var chars = Array(all[index].text)
        guard range.upperBound <= chars.count else { return false }
        let new = Array(text.trimmingCharacters(in: .whitespaces))
        chars.replaceSubrange(range, with: new)
        all[index].text = String(chars)
        all[index].chosen = Self.offsets(all[index].chosen, replacing: range, count: new.count)
            .union(range.lowerBound ..< range.lowerBound + new.count)
        all[index].language = Self.inferredLanguage(for: String(chars))
        all[index].isUserLocked = true
        return true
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

    private func isChosen(_ grain: InlineDraftGrain) -> Bool {
        !fixed[grain.pieceIndex].chosen.isDisjoint(with: grain.characterOffset ..< grain.characterOffset + grain.text.count)
    }

    /// Spec 062 LK7: the decode to run right after a pick. Nil when nothing to the right may change, after
    /// any other change, or when the keys are too long for the model.
    public var inlineRecomputeRequest: InlineRecomputeRequest? {
        guard let (left, right, keyEnd) = grainsAfterPick(), right.contains(where: { !$0.isPunctuation && !isChosen($0) }),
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
        let fresh = inlineGrains(from: [Piece(start: 0, end: 0, text: text, language: .zh, isTail: false)], keyBase: 0, pieceBase: 0)
        func isEnglish(_ grain: InlineDraftGrain) -> Bool { grain.text.allSatisfy(\.isASCII) }
        /// Every punctuation mark of the grain and where it stands: `a.bc` is not `ab.c`.
        func punctuation(_ grain: InlineDraftGrain) -> [Int: Character] {
            Dictionary(uniqueKeysWithValues: grain.text.enumerated().filter { !($1.isLetter || $1.isNumber) }.map { ($0, $1) })
        }
        guard fresh.count == right.count, fresh.map(\.text) != right.map(\.text),
              zip(fresh, right).allSatisfy({ new, old in
                  new.isPunctuation == old.isPunctuation && isEnglish(new) == isEnglish(old)
                      && punctuation(new) == punctuation(old)
                      && (new.text == old.text || !(old.isPunctuation || isChosen(old)))
              }), keepsKeyBoundaries(fresh, of: right, keyEnd: keyEnd) else { return false }

        var all = fixed
        for (new, old) in zip(fresh, right).reversed() where new.text != old.text {
            let range = old.characterOffset ..< old.characterOffset + old.text.count
            var chars = Array(all[old.pieceIndex].text)
            chars.replaceSubrange(range, with: Array(new.text))
            let piece = all[old.pieceIndex], shown = String(chars)
            // Not the user's choice: the new text is the piece's own, unless the user picked another part of it.
            var changed = Piece(start: piece.start, end: piece.end, text: shown, original: piece.chosen.isEmpty ? shown : piece.original,
                                language: Self.inferredLanguage(for: shown), isTail: false)
            changed.isPinned = true
            changed.isUserLocked = piece.isUserLocked
            changed.ownsSpaceAfter = piece.ownsSpaceAfter
            changed.chosen = Self.offsets(piece.chosen, replacing: range, count: new.text.count)
            all[old.pieceIndex] = changed
        }
        func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        guard squeezed(Self.join(all).text) == squeezed(request.prefix + text) else { return false }
        adoptInlinePieces(all + tail)
        inlineSplitCache = nil
        draftRevision &+= 1
        inlineUndo = undo.with(revision: draftRevision)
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
    @discardableResult
    public func undoInlineEdit() -> InlineDraft? {
        guard let undo = inlineUndo, undo.revision == draftRevision, retype == nil else { return nil }
        restoreInline(undo)
        inlineUndo = nil
        draftRevision &+= 1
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

    private func computeSegmentPrefixes() -> (all: [SegmentPrefixCandidate], first: SegmentFirstCharacter?) {
        guard cursor == nil, !isSelecting, !isEnglishMode, segmentLocks.stack.count < Self.maxSegmentLocks,
              let grains = prefixGrains(), grains.count >= 2 else { return ([], nil) }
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
            guard cut == n.keyRange.lowerBound, cut > tailStart, cut < bytes.count,
                  bytes[cut...].contains(where: { $0 != 0x20 }) else { continue }
            // `checku下`: English glued to Chinese is ambiguous; no prefix there.
            let gCJK = g.language == .zh && !g.isEnglish, nCJK = n.language == .zh && !n.isEnglish
            if gCJK != nCJK, g.separatorAfter.isEmpty { continue }
            let rest = grains[(i + 1)...].map { $0.text + $0.separatorAfter }.joined()
            let isInsideWord = gCJK && nCJK && !wordEnds.contains(i)
            let isFirstCharacter = i == 0 && gCJK
            guard isFirstCharacter || !isInsideWord else { continue }
            let candidate = SegmentPrefixCandidate(
                text: shown, tailText: String(rest.drop(while: \.isWhitespace)), keyCount: cut,
                replacesFirstCharacter: false, isInsideWord: isInsideWord, revision: draftRevision)
            if isFirstCharacter { first = (g, candidate) }
            all.append(candidate)
        }
        return (all, first)
    }

    /// The part of the draft after the locked text, as grains whose keys are known. The Key2Text tail
    /// is aligned with the typed keys by the readings of its characters (`SegmentKeyAligner`, SP13): a
    /// grain has keys only when its end is certain. The rule engine does not decode the sentence again
    /// (SP12), so a slipped key it cannot read does not take the prefix words away. Other tails: the
    /// split of `inlineDraft()`.
    private func prefixGrains() -> [InlineDraftGrain]? {
        let base = tailStart
        func split() -> [InlineDraftGrain]? {
            inlineDraft().flatMap { $0.text == markedText ? $0.grains.filter { $0.keyRange.lowerBound >= base } : nil }
        }
        guard tail.count == 1, let single = tail.first, !single.isTail, !single.isLocked, !single.isPunctuation,
              retype == nil, !isSecureInput(), !bufferTaintedBySecureInput else { return split() }
        let own = inlineGrains(from: tail, keyBase: 0, pieceBase: fixed.count)
        guard !own.isEmpty, own.allSatisfy({ !$0.isPunctuation }) else { return split() }
        let tokens = own.map { grain in
            let isEnglish = grain.text.allSatisfy(\.isASCII)
            return SegmentKeyAligner.Token(
                spellings: isEnglish ? [Array(grain.text.utf8)]
                    : (grain.text.first.map { decoder.zhuyinReadings(of: $0) } ?? []).map { Array($0.utf8) },
                isEnglish: isEnglish)
        }
        guard let spans = SegmentKeyAligner.align(tokens, keys: Array(tailKeys.utf8)) else { return nil }
        return zip(own, spans).map { grain, span in
            let range = (base + span.range.lowerBound)..<(base + span.range.upperBound)
            let keys = String(decoding: buffer.utf8.dropFirst(range.lowerBound).prefix(range.count), as: UTF8.self)
            return InlineDraftGrain(
                text: grain.text, separatorAfter: grain.separatorAfter, keys: span.endIsCertain ? keys : "",
                lookupKeys: String(decoding: span.spelling, as: UTF8.self), language: grain.language,
                isPunctuation: false, isEditable: grain.isEditable, isEdited: grain.isEdited, beamAlternatives: [],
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
                  : allSegmentPrefixes.contains(prefix),
              var grains = prefixGrains() else { return false }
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
                    pieces[i] = spaced
                }
                fixed = before.fixed + pieces
                showTail(prefix.tailText)
                if markedText == expected {
                    segmentLocks.stack.append(SegmentLock(before: before.withoutOlderLocks, after: currentInlineUndo().withoutOlderLocks))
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

    /// Decodes the tail keys and puts `text`, what the screen shows for them, first (SP3).
    private func showTail(_ text: String) {
        lastGenerated = nil
        chunkCache = nil
        refresh()
        guard !text.isEmpty, canConvertActiveTail else { return }
        let language = Self.inferredLanguage(for: text)
        let shown = candidates.first { $0.text == text } ?? Candidate(
            text: text, language: language, edits: [], score: candidates.first?.score ?? 0, source: .generated,
            segments: [Candidate.Segment(text: text, language: language, isTail: false, end: tailKeys.utf8.count)])
        candidates = [shown] + candidates.filter { $0.text != text }
        lastGenerated = (tailKeys: tailKeys, fixedCount: fixed.count, texts: [text], primary: text)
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
            restoreInline(now)
        }
        releaseLocks()
        draftRevision &+= 1
        inlineUndo = undo?.with(revision: draftRevision)
        return true
    }

    /// The draft as it is shown, with no lock: the text locked since the first lock joins the tail again.
    private func releaseLocks() {
        let first = segmentLocks.stack.first
        segmentLocks = SegmentLocks()
        guard let first, retype == nil, cursor == nil, !buffer.isEmpty else { return }
        let shown = markedText, locked = fixed
        fixed = first.before.fixed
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

    /// Spec 062 LK3: how many locks Backspace can still take back.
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
    /// was made for (SP10: the same keys at a later revision are stale). Right after a lock (the shown tail is the first
    /// candidate): the same text changes nothing; a different text is added after the shown tail,
    /// never over it. After more keys: the continuations become the candidates like any Key2Text
    /// result. True when the candidates changed.
    @discardableResult
    public func insertForcedContinuations(_ suffixes: [String], for request: SegmentForcedDecodeRequest) -> Bool {
        guard segmentForcedDecodeRequest == request else { return false }
        let texts = suffixes.map { String($0.drop(while: \.isWhitespace)) }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return false }
        guard hasGeneratedForCurrentBuffer, let shown = candidates.first?.text else {
            return insertGenerated(texts, ifBuffer: request.tailKeys)
        }
        func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        var fresh: [String] = []
        for text in texts where squeezed(text) != squeezed(shown) && !fresh.contains(text) { fresh.append(text) }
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
                           lastGenerated: lastGenerated, locks: segmentLocks)
    }

    private func restoreInline(_ s: InlineUndoSnapshot) {
        buffer = s.buffer
        wholeSentenceKeyFlags = s.wholeSentenceKeyFlags
        fixed = s.fixed
        tail = s.tail
        candidates = s.candidates
        selectedIndex = s.selectedIndex
        lastGenerated = s.lastGenerated
        segmentLocks = s.locks
        chunkCache = nil
        cursor = nil
        endSelecting()
    }

    /// Splits monolithic and multi-character Chinese pieces into one piece per character where the
    /// keys align (the same split `Tab` review uses). The shown text never changes; when it would,
    /// the pieces stay as they were.
    private func splitForInlineGrains() {
        let shown = markedText
        let savedFixed = fixed, savedTail = tail
        if cursor == nil, !isSelecting { prepareSegmentsForReview(perCharacter: true) }
        fixed = fixed.flatMap { piece -> [Piece] in
            guard piece.language == .zh, !piece.isTail, !piece.isPunctuation, !piece.isLocked, piece.text.count > 1 else { return [piece] }
            let keys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
            guard let split = splitIntoSyllablePieces(text: piece.text, keys: keys, baseOffset: piece.start) else { return [piece] }
            return Self.carryChosen(from: piece, to: split.map { var p = $0; p.isPinned = piece.isPinned; p.isUserLocked = piece.isUserLocked; return p })
        }
        if markedText != shown {
            fixed = savedFixed
            tail = savedTail
        }
        // A Key2Text clause that mixes English words and Chinese characters in one piece
        // (`有趣 i this is a good Exampen`) splits too, so every grain owns its keys and can retype.
        let splitFixed = fixed, splitTail = tail
        fixed = fixed.flatMap { splitMixedPiece($0) ?? [$0] }
        tail = tail.flatMap { splitMixedPiece($0) ?? [$0] }
        if markedText != shown {
            fixed = splitFixed
            tail = splitTail
        }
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
                let split: [Piece]?
                if chars.count == 1 {
                    let core = SegmentCorrectionModel.toneless(sub)
                    split = !core.isEmpty && decoder.zhuyinReadings(of: chars[0]).contains { SegmentCorrectionModel.toneless($0) == core }
                        ? [Piece(start: base + k, end: base + e, text: run.text, language: .zh, isTail: false)] : nil
                } else {
                    split = splitIntoSyllablePieces(text: run.text, keys: sub, baseOffset: base + k)
                }
                guard let split, let rest = align(r + 1, e) else { continue }
                return split + rest
            }
            return nil
        }
        guard var result = align(0, 0), !result.isEmpty else { return nil }
        result[result.count - 1].end = piece.end
        return Self.carryChosen(from: piece, to: result.map { var p = $0; p.isPinned = piece.isPinned; p.isUserLocked = piece.isUserLocked; return p })
    }

    /// Spec 057 Behavior 3: every shown piece becomes a fixed boundary; an unfinished trailing
    /// tail (bare Zhuyin still being typed) stays the tail.
    private func pinAllShownPieces() {
        var all = pieces
        let keep = all.lastIndex { !$0.isTail }.map { $0 + 1 } ?? 0
        for i in 0..<keep { all[i].isPinned = true }
        endSelecting()
        cursor = nil
        lastGenerated = nil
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
        let grains = inlineGrains(from: shown, keyBase: 0, pieceBase: 0)
        return InlineDraft(revision: draftRevision, text: Self.join(shown).text, grains: grains,
                           canUndo: canUndoInlineEdit)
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
                    isEdited: piece.isLocked, beamAlternatives: whole ? piece.beamAlternatives : [],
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
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation, !previous.ownsSpaceAfter,
               piece.language == .en || previous.language == .en {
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

    /// Splits a monolithic Key2Text `.generated` (or >32-key `.partial`) tail into editable
    /// segments on `←` or `Tab` so segment editing works across the whole sentence while
    /// preserving every already-correct Key2Text character.
    private func splitMonolithicTailIfNeeded() {
        guard tail.count == 1, let single = tail.first, !single.isTail,
              candidates.indices.contains(selectedIndex) else { return }
        let source = candidates[selectedIndex].source
        guard source == .generated || source == .partial else { return }
        let keys = tailKeys
        guard !keys.isEmpty else { return }

        let rulePieces = decodeSegmentedPieces(
            keys,
            baseOffset: tailStart,
            previousLanguage: tailLanguage,
            precedingText: tailPrecedingText
        )
        if rulePieces.count > 1 {
            if let aligned = Self.alignText(single.text, onto: rulePieces) {
                // Spec 056 Behavior 12: the rule pieces' lengths can put a character on keys that are
                // not its reading (以教 on `ur`|`ul4`). Then a split whose every syllable is its
                // character's reading (`u`|`rul4`) wins; otherwise the alignment stays.
                if single.language == .zh, single.text.count > 1, !alignedPiecesMatchReadings(aligned),
                   let syllablePieces = splitIntoSyllablePieces(text: single.text, keys: keys, baseOffset: tailStart),
                   alignedPiecesMatchReadings(syllablePieces) {
                    tail = syllablePieces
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
            // Character count differed: fall back to rule-engine segments if they are decoded (not raw literal).
            let hasDecodedSegment = rulePieces.contains { piece in
                let pieceKeys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
                return !piece.isTail && piece.text != pieceKeys
            }
            if hasDecodedSegment {
                tail = rulePieces
                return
            }
        }
        // Fallback when rule engine merged a multi-char generated phrase into 1 segment:
        // split by Zhuyin tone boundaries if syllable count matches character count.
        if single.language == .zh, single.text.count > 1,
           let syllablePieces = splitIntoSyllablePieces(text: single.text, keys: keys, baseOffset: tailStart) {
            tail = syllablePieces
        }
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
                if let split = splitIntoSyllablePieces(text: piece.text, keys: keys, baseOffset: piece.start) {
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
        if canConvertActiveTail, let anchor = lastGenerated, anchor.fixedCount == fixed.count, anchor.tailKeys == tailKeys {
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
        let decoded = decoder.decode(keys, previousLanguage: previousLanguage, precedingText: precedingText).candidates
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
            let top = decoder.decode(subKeys, previousLanguage: lang, precedingText: runningPreceding).candidates.first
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

    /// Spec 056 Behavior 12: one piece per character. Tone-key boundaries first; when they do not
    /// give one syllable per character (toneless or partly toned `urul4` for 以教), the Dachen
    /// slot-order split shared with the segment panel (`SegmentCorrectionModel.zhuyinSyllables`).
    /// The slot-order split is used only when every syllable, without its tone, is a reading of
    /// its character, so a guessed phrase (`npm` shown as 生育) stays whole and keeps the Item #179
    /// `npm` choice. Personal-memory alignment keeps the strict tone-key split only.
    private func splitIntoSyllablePieces(text: String, keys: String, baseOffset: Int) -> [Piece]? {
        if let strict = Self.splitByZhuyinSyllables(text: text, keys: keys, baseOffset: baseOffset) { return strict }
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

    private static func splitByZhuyinSyllables(text: String, keys: String, baseOffset: Int) -> [Piece]? {
        let bytes = Array(keys.utf8)
        var spans: [(Int, Int)] = []
        var start = 0
        for (i, b) in bytes.enumerated() {
            if b == 0x20 || b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 {
                spans.append((baseOffset + start, baseOffset + i + 1))
                start = i + 1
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

    /// The buffer changed: decode the tail again; the cursor returns to the end (Spec 036 Behavior 2, 8).
    private func refresh() {
        selectedIndex = 0
        endSelecting()
        cursor = nil
        enteredCursorViaTab = false
        visitedUncertainSegments.removeAll()
        editJumpHistory.removeAll()
        for i in fixed.indices { fixed[i].segmentChoices = nil }
        let wholeSentence = usesWholeSentence
        if !wholeSentence {
            lastGenerated = nil
        }
        let keys = tailKeys
        if let anchor = lastGenerated, anchor.fixedCount != fixed.count || !keys.hasPrefix(anchor.tailKeys) {
            lastGenerated = nil
        }
        guard !keys.isEmpty else {
            candidates = []
            syncTail()
            return
        }
        if PureDigitVerbatimGuard.isProtected(keys) {
            lastGenerated = nil
            candidates = [Candidate(text: keys, language: .en, edits: [], score: -.infinity, source: .literal)]
            syncTail()
            return
        }
        if wholeSentence, canConvertActiveTail, let anchor = lastGenerated,
           keys == anchor.tailKeys || (keys.utf8.count > Self.decoderMaxKeys && keys.hasPrefix(anchor.tailKeys)) {
            candidates = anchoredCandidates(anchor: anchor)
            syncTail()
            return
        }
        if wholeSentence || wholeSentenceKeyFlags.contains(true), keys.utf8.count > Self.decoderMaxKeys {
            let fallback = decodeChunked(keys, previousLanguage: tailLanguage, useCache: true)
            let language = Self.inferredLanguage(for: fallback)
            candidates = [Candidate(
                text: fallback, language: language, edits: [], score: 0, source: .partial,
                segments: [Candidate.Segment(text: fallback, language: language, isTail: false, end: keys.utf8.count)]
            )]
            syncTail()
            return
        }
        candidates = decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates
        syncTail()
    }

    private static func inferredLanguage(for text: String) -> Language {
        let isAllASCII = text.unicodeScalars.allSatisfy(\.isASCII)
        let hasASCIIAlnum = text.unicodeScalars.contains { $0.isASCII && (Character($0).isLetter || Character($0).isNumber) }
        return (isAllASCII && hasASCIIAlnum) ? .en : .zh
    }

    private func mergeGeneratedCandidates(_ unique: [String], with existing: [Candidate]) -> [Candidate] {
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
            if let reused = existingByText[text] {
                merged.append(reused)
            } else {
                let language = Self.inferredLanguage(for: text)
                merged.append(Candidate(
                    text: text, language: language, edits: [], score: baseScore, source: .generated,
                    segments: [Candidate.Segment(text: text, language: language, isTail: false, end: tailKeys.utf8.count)]
                ))
            }
        }
        for candidate in existing where !included.contains(candidate.text) {
            merged.append(candidate)
        }
        return merged
    }

    private func anchoredCandidates(anchor: (tailKeys: String, fixedCount: Int, texts: [String], primary: String)) -> [Candidate] {
        let keys = tailKeys
        let primaryText = anchor.primary
        let remainder = String(keys.dropFirst(anchor.tailKeys.count))
        if remainder.isEmpty {
            let base = keys.utf8.count <= Self.decoderMaxKeys
                ? decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates
                : []
            return mergeGeneratedCandidates(anchor.texts, with: base)
        }
        let leadingSpaces = remainder.prefix { $0 == " " }
        let rest = String(remainder.dropFirst(leadingSpaces.count))
        let prefixLang = Self.inferredLanguage(for: primaryText)
        let restText = rest.isEmpty ? "" : decodeChunked(rest, previousLanguage: prefixLang)
        let hadSpace = anchor.tailKeys.hasSuffix(" ") || !leadingSpaces.isEmpty
        let anchorEndsASCII = primaryText.unicodeScalars.last?.isASCII == true
        let restStartsASCII = restText.unicodeScalars.first?.isASCII == true
        let separator: String
        if restText.isEmpty {
            separator = (!leadingSpaces.isEmpty && anchorEndsASCII) ? " " : ""
        } else {
            separator = (hadSpace && (anchorEndsASCII || restStartsASCII)) ? " " : ""
        }
        let text = primaryText + separator + restText
        let language = Self.inferredLanguage(for: text)
        let primary = Candidate(
            text: text, language: language, edits: [], score: 0, source: .partial,
            segments: [Candidate.Segment(text: text, language: language, isTail: false, end: keys.utf8.count)]
        )
        guard keys.utf8.count <= Self.decoderMaxKeys else { return [primary] }
        let decoded = decoder.decode(keys, previousLanguage: tailLanguage, precedingText: tailPrecedingText).candidates
        return [primary] + decoded.filter { $0.text != text }
    }

    /// Decodes a key slice of any length in ≤ 32-key chunks at tone/space boundaries so fail-open
    /// above `Decoder.maxKeys` avoids dumping raw Zhuyin keys into the document (Spec 043 Behavior 10).
    private func decodeChunked(_ keys: String, previousLanguage: Language?, useCache: Bool = false) -> String {
        let bytes = Array(keys.utf8)
        if bytes.count <= Self.decoderMaxKeys {
            return decodeSingleChunk(keys, previousLanguage: previousLanguage).text
        }
        var result = ""
        var lang = previousLanguage
        var offset = 0
        if useCache, let cached = chunkCache, keys.hasPrefix(cached.keys), cached.keys.utf8.count < bytes.count {
            result = cached.text
            lang = cached.language
            offset = cached.keys.utf8.count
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
            let leadingSpaces = chunk.prefix { $0 == " " }
            let trimmed = String(chunk.dropFirst(leadingSpaces.count))
            let decoded: (text: String, language: Language)
            if literalRun {
                decoded = (chunk, .en)
            } else if trimmed.isEmpty {
                decoded = (String(leadingSpaces), lang ?? .en)
            } else {
                let d = decodeSingleChunk(trimmed, previousLanguage: lang)
                decoded = (String(leadingSpaces) + d.text, d.language)
            }
            // Only insert a separator when language flips (.en <-> .zh), never splitting one
            // continuous ASCII/alnum run that happened to contain a digit 3/4/6/7.
            if !result.isEmpty, !decoded.text.isEmpty, !result.hasSuffix(" "), !decoded.text.hasPrefix(" "),
               let prev = lang, prev != decoded.language {
                result += " "
            }
            result += decoded.text
            if !trimmed.isEmpty { lang = decoded.language }
            offset += step
            if useCache, !isFinal, offset < bytes.count {
                chunkCache = (String(decoding: bytes[..<offset], as: UTF8.self), result, lang)
            }
        }
        return result
    }

    private func decodeSingleChunk(_ keys: String, previousLanguage: Language?) -> (text: String, language: Language) {
        if let first = decoder.decode(keys, previousLanguage: previousLanguage).candidates.first {
            return (first.text, first.language)
        }
        return (keys, .en)
    }

    /// Drops the draft and everything kept for it, whatever is open (a list, a retype) and also when no
    /// key is left: a field change or Secure Input (Spec 062 SP5). Nothing is sent or learned.
    public func discardComposition() {
        draftRevision &+= 1
        clear()
    }

    private func clear() {
        inlineUndo = nil
        lastPick = nil
        inlineSplitCache = nil
        segmentLocks = SegmentLocks()
        draftStaysWhole = false
        segmentPrefixCache = nil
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
    private func learnChangedTailSegmentIfAligned(top: Candidate, chosen: Candidate, blockBareASCII: Bool) {
        let topPieces = pieces(of: top)
        let chosenPieces = pieces(of: chosen)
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
        let piecePreceding = i == 0
            ? tailPrecedingText
            : (tailPrecedingText + Self.join(Array(chosenPieces[..<i])).text)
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
        let text = markedText
        let blockedBySecureInput = bufferTaintedBySecureInput || isSecureInput()
        let blockedByBareASCII = blockBareASCII && Self.isBareSingleTokenASCII(text)
        let blockedByProtectedDigits = PureDigitVerbatimGuard.isProtected(tailKeys) || PureDigitVerbatimGuard.isProtected(text)
        if isLearningEnabled(), !blockedBySecureInput, !blockedByBareASCII, !blockedByProtectedDigits {
            if learnLocked {
                for (i, piece) in fixed.enumerated() where piece.isLocked {
                    let segKeys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
                    guard Self.isShortAutoLearnableTail(keys: segKeys, text: piece.text),
                          !PureDigitVerbatimGuard.isProtected(segKeys),
                          !PureDigitVerbatimGuard.isProtected(piece.text),
                          piece.text != Layout.bopomofoLiteral(forKeys: segKeys) else { continue }
                    let piecePreceding = i == 0
                        ? compositionPrecedingText
                        : (compositionPrecedingText + Self.join(Array(fixed[..<i])).text)
                    learn(segKeys, piece.text, precedingText: piecePreceding)
                }
            }
            if learnTail, selectedIndex != 0, candidates.indices.contains(selectedIndex) {
                let chosen = candidates[selectedIndex]
                if chosen.source == .zhuyin {
                    // Spec 052 Behavior 4: the literal Zhuyin candidate is never learned.
                } else if Self.isShortAutoLearnableTail(keys: tailKeys, text: chosen.text) {
                    // Item #179 Safeguard 1: short tails learn even when Key2Text produced them (`.generated`).
                    learn(tailKeys, chosen.text, precedingText: tailPrecedingText)
                } else if chosen.source != .generated, let top = candidates.first {
                    // Long whole-sentence `.generated` strings never pollute `user.json`.
                    learnChangedTailSegmentIfAligned(top: top, chosen: chosen, blockBareASCII: blockBareASCII)
                }
            }
        }
        previousLanguage = shownLanguage
        clear()
        return text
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
            np.isUserLocked = p.isUserLocked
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
            np.isUserLocked = p.isUserLocked
            np.chosen = p.chosen
            return np
        }

        let all = prefixPieces + slotPieces + restoredSuffix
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
        if let syllables = Self.splitByZhuyinSyllables(text: primary, keys: keys, baseOffset: 0) {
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
               let subSyllables = Self.splitByZhuyinSyllables(text: slice, keys: pieceKeys, baseOffset: 0) {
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
            if case .recorded = try decoder.learn(input: input, chosen: chosen, precedingText: precedingText) {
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
