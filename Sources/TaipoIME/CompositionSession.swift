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

        var isLocked: Bool { !isPunctuation && text != original }
        var isFixedBoundary: Bool { isLocked || isPunctuation }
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
        retype == nil && !tailKeys.isEmpty && (fixed.isEmpty || fixed.last?.isPunctuation == true)
    }

    /// Raw key slice of the active clause sent to Key2Text (`buffer` when `fixed` is empty, or
    /// `tailKeys` for subsequent clauses after a punctuation boundary).
    public var key2TextInput: String { tailKeys }

    /// Spec 043 Behavior 10: true when whole-sentence Key2Text mode is active and the current
    /// active clause already has a model result (so Enter and punctuation commit/continue with zero wait).
    public var hasGeneratedForCurrentBuffer: Bool {
        wholeSentenceKey2Text() && canConvertActiveTail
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
            return withMacPhysicalKeyboardPriors(withAmbiguousVerbatimFallback(withZhuyinLiteral(list)))
        }
        // Item #186 diagnostics (`taipo trace` / `taipo sim`): report each step that changed the list.
        let literal = withZhuyinLiteral(list)
        if literal != list { onGuardFired("withZhuyinLiteral") }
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
        let wholeSentence = wholeSentenceKey2Text()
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
            buffer.removeLast()
            wholeSentenceKeyFlags.removeLast()
            if buffer.isEmpty {
                bufferTaintedBySecureInput = false
                compositionPrecedingText = ""
            }
            // Spec 036 Behavior 9: a locked segment that lost a key is no longer locked;
            // punctuation pieces stay fixed boundaries until backspaced themselves.
            let keys = buffer.utf8.count
            fixed.removeAll { $0.end > keys }
            while let last = fixed.last, !last.isFixedBoundary { fixed.removeLast() }
            refresh()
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
        if isComposing { bufferTaintedBySecureInput = true }
        return true
    }

    /// Moves the highlight without committing (e.g. highlight in the candidate window).
    public func highlight(_ index: Int) {
        guard !secureInputTouch() else { return }
        guard currentList.indices.contains(index) else { return }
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
    public func promote(_ index: Int, ifBuffer expected: String) -> Bool {
        guard !isSelecting, fixed.isEmpty, cursor == nil, buffer == expected,
              candidates.indices.contains(index), index != 0,
              candidates[index].source != .zhuyin else { return false }
        // One assignment, so `withZhuyinLiteral` sees the finished list (Spec 052 Behavior 2).
        var list = candidates
        list.insert(list.remove(at: index), at: 0)
        candidates = list
        selectedIndex = 0
        syncTail()
        return true
    }

    /// Spec 043 Behavior 10 & Spec 046 Behavior 8: puts up to 4 deduplicated Key2Text texts at
    /// `#1–#K` when the buffer is still `expected` and the user is not selecting or editing a segment.
    /// Any text matching an existing rule-engine candidate reuses/promotes that candidate (preserving
    /// its segments and Spec 036 learning rules); remaining rule-engine candidates follow deduplicated.
    @discardableResult
    public func insertGenerated(_ texts: [String], ifBuffer expected: String) -> Bool {
        guard !isSelecting, canConvertActiveTail, cursor == nil, tailKeys == expected, !expected.isEmpty,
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
        return true
    }

    /// Returns and clears diagnostics collected since the last call.
    public func takeDiagnostics() -> [String] {
        defer { diagnostics.removeAll() }
        return diagnostics
    }

    /// Focus loss: commit what is shown (Behavior 12; Spec 048 OD-1 Red Line B blocks bare ASCII).
    public func commitComposition() -> String? {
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
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation,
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
        if !text.isEmpty { previousLanguage = Self.inferredLanguage(for: text) }
        clear()
        return text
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
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation,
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
                tail = aligned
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
           let syllablePieces = Self.splitByZhuyinSyllables(text: single.text, keys: keys, baseOffset: tailStart) {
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
                if let split = Self.splitByZhuyinSyllables(text: piece.text, keys: keys, baseOffset: piece.start) {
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
        let wholeSentence = wholeSentenceKey2Text()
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

    private func clear() {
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
            if let previous, !piece.isTail, !piece.isPunctuation, !previous.isPunctuation,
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
