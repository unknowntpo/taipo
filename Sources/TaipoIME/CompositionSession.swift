import TaipoCore

/// A key press as the composition state machine sees it (no AppKit types).
public enum Key: Equatable, Sendable {
    /// Unmodified layout key: a–z, A–Z, 0–9, `,` `.` `;` `/` `-`.
    case char(Character)
    case space, enter, escape, backspace, up, down
    /// Unmodified ← / →: kept inside the composition while composing (Spec 002 Behavior 14).
    case left, right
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
    /// Spec 001 / `Decoder.maxKeys`: rule engine falls back to raw keys above this length.
    private static let decoderMaxKeys = 32

    /// Spec 036: one segment of the composition, with its key span in the buffer (UTF-8 offsets).
    struct Piece {
        var start: Int
        var end: Int
        var text: String
        let original: String
        var language: Language
        let originalLanguage: Language
        let isTail: Bool
        /// Spec 036 Behavior 4: built on first need, kept until the buffer changes.
        var choices: [Candidate]?

        init(start: Int, end: Int, text: String, language: Language, isTail: Bool) {
            self.start = start
            self.end = end
            self.text = text
            original = text
            self.language = language
            originalLanguage = language
            self.isTail = isTail
        }

        var isLocked: Bool { text != original }
    }

    private let decoder: Decoder
    public private(set) var buffer = ""
    /// The tail's candidates (the whole buffer's when nothing is locked).
    public private(set) var candidates: [Candidate] = []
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
    /// Spec 036 Behavior 10: the segment's text before ↓/↑ started selecting on it.
    private var selectingFrom: String?
    /// Tests: every `Decoder.learn` call, as (keys, text).
    var onLearn: ((String, String) -> Void)?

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
    /// Spec 043 FK6/FK7: per-key flag aligned 1:1 with `buffer` (every layout key and Space is
    /// 1-byte ASCII), recording whether each key was typed while whole-sentence mode was enabled.
    /// Guarantees `contains(true)` is false whenever no whole-sentence keys remain in `buffer`
    /// after clear, Backspace, or autoCommit, regardless of arbitrary mid-composition toggles.
    private var wholeSentenceKeyFlags: [Bool] = []
    /// Spec 043 Behavior 10 & Spec 046 Behavior 8: last model result(s) inserted for this composition,
    /// preserved when typing past 32 keys (using `primary` as prefix, honoring any pinned `.learned`
    /// candidate at `#1`) or when backspacing back to `buffer`.
    private var lastGenerated: (buffer: String, texts: [String], primary: String)?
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
                isSecureInput: @escaping () -> Bool = { false }) {
        self.decoder = decoder
        self.isLearningEnabled = isLearningEnabled
        self.punctuationStyle = punctuationStyle
        self.wholeSentenceKey2Text = wholeSentenceKey2Text
        self.isSecureInput = isSecureInput
    }

    /// Spec 043 Behavior 10: true when whole-sentence Key2Text mode is active and the current
    /// non-empty buffer already has a model result (so Enter and punctuation commit with zero wait).
    public var hasGeneratedForCurrentBuffer: Bool {
        wholeSentenceKey2Text() && !buffer.isEmpty && lastGenerated?.buffer == buffer
    }

    /// What the composition area shows, and what every commit sends (Spec 036 F18).
    public var markedText: String { Self.join(pieces).text }

    public var displayCandidates: [String] { candidates.map(displayText) }

    /// Spec 036 Behavior 1: the segment texts, in order.
    public var segmentTexts: [String] { pieces.map(\.text) }
    /// Spec 036 Behavior 2: the current segment's index; nil when the cursor is at the end.
    public var segmentCursor: Int? { cursor }
    /// Spec 036 Behavior 5: indices of the locked segments.
    public var lockedSegments: [Int] { pieces.indices.filter { pieces[$0].isLocked } }
    /// Spec 036 Behavior 3: each segment's UTF-16 range in `markedText`. The ranges cover the text;
    /// a space between English segments belongs to the segment before it.
    public var segmentRanges: [Range<Int>] { Self.join(pieces).ranges }

    /// Spec 014: candidates per candidate-window page; digit keys 1–9 address one page.
    public static let pageSize = 9
    /// Spec 014: true after ↓/↑ until the composition changes; digits then select instead of composing.
    public private(set) var isSelecting = false
    /// Spec 036 Behavior 4: the list ↓/↑, digits, clicks and the window act on — the current
    /// segment's candidates, or the tail's at the end.
    var currentList: [Candidate] { cursor.map(choices) ?? candidates }
    /// The highlighted row of `currentList`: where the current text is in it.
    public var currentIndex: Int {
        guard let cursor else { return selectedIndex }
        let text = pieces[cursor].text
        return choices(cursor).firstIndex { $0.text == text } ?? 0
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
        if buffer.isEmpty {
            bufferTaintedBySecureInput = false
        }
        if secureNow {
            bufferTaintedBySecureInput = true
        }
        let wholeSentence = wholeSentenceKey2Text()
        if case let .char(c) = key, let digit = c.wholeNumberValue, (1...Self.pageSize).contains(digit),
           isSelecting || (!wholeSentence && cursor == nil && digitSelectsDirectly(c)) {
            // Spec 014 Behavior 2: a row past the last candidate swallows the key.
            let index = pageStart + digit - 1
            guard currentList.indices.contains(index) else { return Response(consumed: true, commit: nil) }
            if let cursor {
                // Spec 036 Behavior 5: on a segment, a digit changes that segment and keeps composing.
                setPiece(cursor, to: choices(cursor)[index])
                endSelecting()
                return Response(consumed: true, commit: nil)
            }
            selectedIndex = index
            syncTail()
            return Response(consumed: true, commit: commitShown(learnLocked: true))
        }
        switch key {
        case let .char(c) where Key.isLayoutCharacter(c):
            if wholeSentence {
                let committed = buffer.utf8.count >= Self.wholeSentenceMaxKeys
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
            if wholeSentence {
                if isSelecting {
                    return Response(consumed: true, commit: commitShown(learnLocked: false, learnTail: true))
                }
                if buffer.utf8.count >= Self.wholeSentenceMaxKeys {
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
               let complete = candidates.firstIndex(where: { $0.edits.isEmpty && $0.source != .partial && $0.source != .literal }) {
                selectedIndex = complete
                syncTail()
                learn = false
            }
            let language = shownLanguage
            let text = commitShown(learnLocked: false, learnTail: learn)
            return Response(consumed: true, commit: language == .en ? text + " " : text)
        case .enter:
            guard !buffer.isEmpty else { return pass() }
            return Response(consumed: true, commit: commitShown(learnLocked: true, blockBareASCII: true))
        case .escape:
            guard !buffer.isEmpty else { return pass() }
            // Spec 036 Behavior 10 (OD2 C): on a segment, Esc steps out one level.
            if let cursor {
                if isSelecting {
                    if let from = selectingFrom { setText(cursor, from) }
                    endSelecting()
                } else {
                    self.cursor = nil
                }
                return Response(consumed: true, commit: nil)
            }
            clear()
            return Response(consumed: true, commit: nil)
        case .backspace:
            guard !buffer.isEmpty else { return pass() }
            buffer.removeLast()
            wholeSentenceKeyFlags.removeLast()
            if buffer.isEmpty {
                bufferTaintedBySecureInput = false
                compositionPrecedingText = ""
            }
            // Spec 036 Behavior 9: a locked segment that lost a key is no longer locked.
            let keys = buffer.utf8.count
            fixed.removeAll { $0.end > keys }
            while let last = fixed.last, !last.isLocked { fixed.removeLast() }
            refresh()
            return Response(consumed: true, commit: nil)
        case .up, .down:
            guard !buffer.isEmpty else { return pass() }
            let step = key == .down ? 1 : -1
            if let cursor {
                // Spec 036 Behavior 4: the highlighted segment candidate is the segment's text at once.
                let list = choices(cursor)
                if !isSelecting { selectingFrom = pieces[cursor].text }
                setPiece(cursor, to: list[min(max(currentIndex + step, 0), list.count - 1)])
            } else if !candidates.isEmpty {
                selectedIndex = min(max(selectedIndex + step, 0), candidates.count - 1)
                syncTail()
            }
            isSelecting = true
            return Response(consumed: true, commit: nil)
        case .left, .right:
            guard !buffer.isEmpty else { return pass() }
            // Spec 036 Behavior 2: move between segments; an unfinished tail is not a stop (OD9 A).
            let stops = pieces.indices.filter { !pieces[$0].isTail }
            if key == .left {
                cursor = cursor.map { c in stops.last { $0 < c } ?? c } ?? stops.last
            } else if let c = cursor {
                cursor = stops.first { $0 > c }
            }
            endSelecting()
            return Response(consumed: true, commit: nil)
        case let .punctuation(c):
            return Response(consumed: true, commit: punctuate(c))
        case .char, .other:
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

    /// Spec 013: commits what is shown (without learning) and flips English mode.
    public func toggleEnglishMode() -> String? {
        let text = buffer.isEmpty ? nil : commitShown(learnLocked: false, learnTail: false)
        isEnglishMode.toggle()
        return text
    }

    /// Row `index` of the current list was clicked in the candidate window. At the end it commits
    /// (Spec 014); on a segment it changes that segment and keeps composing (Spec 036 Behavior 5).
    public func select(_ index: Int) -> String? {
        guard currentList.indices.contains(index) else { return nil }
        if isSecureInput() { bufferTaintedBySecureInput = true }
        if let cursor {
            setPiece(cursor, to: choices(cursor)[index])
            endSelecting()
            return nil
        }
        selectedIndex = index
        syncTail()
        return commitShown(learnLocked: true)
    }

    /// Moves the highlight without committing (e.g. highlight in the candidate window).
    public func highlight(_ index: Int) {
        guard currentList.indices.contains(index) else { return }
        if isSecureInput() { bufferTaintedBySecureInput = true }
        if let cursor {
            setPiece(cursor, to: choices(cursor)[index])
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
              candidates.indices.contains(index), index != 0 else { return false }
        let chosen = candidates.remove(at: index)
        candidates.insert(chosen, at: 0)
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
        guard !isSelecting, fixed.isEmpty, cursor == nil, buffer == expected, !buffer.isEmpty else { return false }
        var unique: [String] = []
        var seen: Set<String> = []
        unique.reserveCapacity(min(texts.count, 4))
        for text in texts where !text.isEmpty {
            if seen.insert(text).inserted {
                unique.append(text)
                if unique.count >= 4 { break }
            }
        }
        guard !unique.isEmpty else { return false }

        let merged = mergeGeneratedCandidates(unique, with: candidates)
        lastGenerated = (buffer: expected, texts: unique, primary: merged.first?.text ?? unique[0])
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
              !hasGeneratedForCurrentBuffer, Decoder.canDeepen(buffer) else { return false }
        deepenedBuffer = buffer
        let deeper = decoder.decode(buffer, previousLanguage: previousLanguage, precedingText: compositionPrecedingText, deep: true).candidates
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
        buffer.isEmpty ? nil : commitShown(learnLocked: false, blockBareASCII: true)
    }

    private func pass() -> Response { Response(consumed: false, commit: nil) }

    private func appendToBuffer(_ key: Character, wholeSentence: Bool, secure: Bool) {
        if buffer.isEmpty {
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
            if let previous, !piece.isTail, piece.language == .en || previous.language == .en {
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

    /// Spec 036 Behavior 4: the segment's original text first, then the candidates of its keys
    /// without duplicates, raw keys or unfinished tails. Fixed until the buffer changes.
    private func choices(_ index: Int) -> [Candidate] {
        if index < fixed.count, let list = fixed[index].choices { return list }
        if index >= fixed.count, let list = tail[index - fixed.count].choices { return list }
        let piece = pieces[index]
        let keys = String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self)
        let before = index == 0 ? previousLanguage : pieces[index - 1].language
        let piecePreceding = index == 0 ? compositionPrecedingText : (compositionPrecedingText + Self.join(Array(pieces[..<index])).text)
        let decoded = decoder.decode(keys, previousLanguage: before, precedingText: piecePreceding).candidates
        let original = decoded.first { $0.text == piece.original }
            ?? Candidate(text: piece.original, language: piece.originalLanguage, edits: [], score: 0, source: .lexicon)
        var seen: Set<String> = [piece.original]
        let list = [original] + decoded.filter { $0.source != .literal && $0.source != .partial && seen.insert($0.text).inserted }
        if index < fixed.count { fixed[index].choices = list } else { tail[index - fixed.count].choices = list }
        return list
    }

    private func setPiece(_ index: Int, to candidate: Candidate) {
        setText(index, candidate.text, language: candidate.language)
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
        let count = all.lastIndex(where: \.isLocked).map { $0 + 1 } ?? 0
        guard count != fixed.count else { return }
        fixed = Array(all[..<count])
        if !fixed.isEmpty { lastGenerated = nil }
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

    private func endSelecting() {
        isSelecting = false
        selectingFrom = nil
    }

    /// The buffer changed: decode the tail again; the cursor returns to the end (Spec 036 Behavior 2, 8).
    private func refresh() {
        selectedIndex = 0
        endSelecting()
        cursor = nil
        for i in fixed.indices { fixed[i].choices = nil }
        let wholeSentence = wholeSentenceKey2Text()
        if !wholeSentence {
            lastGenerated = nil
        }
        if let anchor = lastGenerated, !buffer.hasPrefix(anchor.buffer) {
            lastGenerated = nil
        }
        let keys = tailKeys
        guard !keys.isEmpty else {
            candidates = []
            syncTail()
            return
        }
        if wholeSentence, fixed.isEmpty, let anchor = lastGenerated,
           buffer == anchor.buffer || (buffer.utf8.count > Self.decoderMaxKeys && buffer.hasPrefix(anchor.buffer)) {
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
                    segments: [Candidate.Segment(text: text, language: language, isTail: false, end: buffer.utf8.count)]
                ))
            }
        }
        for candidate in existing where !included.contains(candidate.text) {
            merged.append(candidate)
        }
        return merged
    }

    private func anchoredCandidates(anchor: (buffer: String, texts: [String], primary: String)) -> [Candidate] {
        let primaryText = anchor.primary
        let remainder = String(buffer.dropFirst(anchor.buffer.count))
        if remainder.isEmpty {
            let base = buffer.utf8.count <= Self.decoderMaxKeys
                ? decoder.decode(buffer, previousLanguage: previousLanguage, precedingText: compositionPrecedingText).candidates
                : []
            return mergeGeneratedCandidates(anchor.texts, with: base)
        }
        let leadingSpaces = remainder.prefix { $0 == " " }
        let rest = String(remainder.dropFirst(leadingSpaces.count))
        let prefixLang = Self.inferredLanguage(for: primaryText)
        let restText = rest.isEmpty ? "" : decodeChunked(rest, previousLanguage: prefixLang)
        let hadSpace = anchor.buffer.hasSuffix(" ") || !leadingSpaces.isEmpty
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
            segments: [Candidate.Segment(text: text, language: language, isTail: false, end: buffer.utf8.count)]
        )
        guard buffer.utf8.count <= Self.decoderMaxKeys else { return [primary] }
        let decoded = decoder.decode(buffer, previousLanguage: previousLanguage, precedingText: compositionPrecedingText).candidates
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

    /// Spec 036 Behavior 11, 12: every commit sends what is shown. `learnLocked` (Enter, punctuation,
    /// digits and clicks at the end) also learns each locked segment; the tail candidate is learned
    /// as before Spec 036 when it is not the first (Spec 002 Behavior 8).
    /// Spec 047 / Spec 048 OD-1 (ADR-005 Red Lines A & B): never learns when Secure Input touched the
    /// buffer or is active at commit time, and never learns a bare single-token pure-ASCII commit
    /// submitted via Enter, Tab (`.other`), or focus-loss (`commitComposition()`).
    private func commitShown(learnLocked: Bool, learnTail: Bool = true, blockBareASCII: Bool = false) -> String {
        let text = markedText
        let blockedBySecureInput = bufferTaintedBySecureInput || isSecureInput()
        let blockedByBareASCII = blockBareASCII && Self.isBareSingleTokenASCII(text)
        if isLearningEnabled(), !blockedBySecureInput, !blockedByBareASCII {
            if learnLocked {
                for (i, piece) in fixed.enumerated() where piece.isLocked {
                    let piecePreceding = i == 0
                        ? compositionPrecedingText
                        : (compositionPrecedingText + Self.join(Array(fixed[..<i])).text)
                    learn(
                        String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self),
                        piece.text,
                        precedingText: piecePreceding
                    )
                }
            }
            if learnTail, selectedIndex != 0, candidates.indices.contains(selectedIndex),
               candidates[selectedIndex].source != .generated {
                learn(tailKeys, candidates[selectedIndex].text, precedingText: tailPrecedingText)
            }
        }
        previousLanguage = shownLanguage
        clear()
        return text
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
