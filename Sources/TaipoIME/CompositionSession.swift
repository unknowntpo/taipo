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
    /// Spec 040 Behavior 5–7: read on every punctuation key, so a change applies at once.
    private let punctuationStyle: () -> PunctuationStyle
    /// Spec 040 Behavior 6: the character before the insertion point in the client; nil when the
    /// client does not say. Asked only when nothing is composing and the trial switch decides.
    public var precedingCharacter: () -> Character? = { nil }

    public init(decoder: Decoder, isLearningEnabled: @escaping () -> Bool = { LearningSettings.isEnabled() },
                punctuationStyle: @escaping () -> PunctuationStyle = { PunctuationSettings.current() }) {
        self.decoder = decoder
        self.isLearningEnabled = isLearningEnabled
        self.punctuationStyle = punctuationStyle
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
        if case let .char(c) = key, let digit = c.wholeNumberValue, (1...Self.pageSize).contains(digit),
           isSelecting || (cursor == nil && digitSelectsDirectly(c)) {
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
            buffer.append(c)
            refresh()
            return Response(consumed: true, commit: autoCommit())
        case .space:
            guard !buffer.isEmpty else { return pass() }
            // Spec 036 Behavior 7: tone 1 or commit is decided on the tail's keys.
            let keys = tailKeys
            if !keys.isEmpty, let top = decoder.decode(keys + " ", previousLanguage: tailLanguage).candidates.first,
               top.language == .zh, top.edits.isEmpty, top.source != .literal {
                buffer += " "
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
            return Response(consumed: true, commit: commitShown(learnLocked: true))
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
            return Response(consumed: false, commit: commitShown(learnLocked: false))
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

    /// Spec 043 Behavior 10: puts the Key2Text text first when the buffer is still `expected` and the
    /// user is not selecting or editing a segment. A candidate with the same text is moved instead,
    /// keeping its segments; an empty text or the current first text changes nothing.
    @discardableResult
    public func insertGenerated(_ text: String, ifBuffer expected: String) -> Bool {
        guard !isSelecting, fixed.isEmpty, cursor == nil, buffer == expected, !buffer.isEmpty,
              !text.isEmpty, candidates.first?.text != text else { return false }
        if let index = candidates.firstIndex(where: { $0.text == text }) {
            return promote(index, ifBuffer: expected)
        }
        let generated = Candidate(
            text: text, language: .zh, edits: [], score: candidates.first?.score ?? 0, source: .generated,
            segments: [Candidate.Segment(text: text, language: .zh, isTail: false, end: buffer.utf8.count)]
        )
        candidates.insert(generated, at: 0)
        selectedIndex = 0
        syncTail()
        return true
    }

    /// Spec 006: after a pause, decode the buffer again with the adaptive retry. Returns true when
    /// the candidates changed. Cheap no-op for short input, a buffer already deepened, or while selecting (Spec 014).
    /// Spec 036 Stage 1: also a no-op with a locked segment or with the cursor on a segment.
    @discardableResult
    public func deepen() -> Bool {
        guard !isSelecting, fixed.isEmpty, cursor == nil, !buffer.isEmpty, buffer != deepenedBuffer,
              Decoder.canDeepen(buffer) else { return false }
        deepenedBuffer = buffer
        let deeper = decoder.decode(buffer, previousLanguage: previousLanguage, deep: true).candidates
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

    /// Focus loss: commit what is shown (Behavior 12).
    public func commitComposition() -> String? {
        buffer.isEmpty ? nil : commitShown(learnLocked: false)
    }

    private func pass() -> Response { Response(consumed: false, commit: nil) }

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
        fixed = fixed.dropFirst(min(leading.count, fixed.count)).map { piece in
            var piece = piece
            piece.start -= last.end
            piece.end -= last.end
            return piece
        }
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
        let decoded = decoder.decode(keys, previousLanguage: before).candidates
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
        let decoded = decoder.decode(keys, previousLanguage: tailLanguage).candidates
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
        let keys = tailKeys
        candidates = keys.isEmpty ? [] : decoder.decode(keys, previousLanguage: tailLanguage).candidates
        syncTail()
    }

    private func clear() {
        buffer = ""
        candidates = []
        selectedIndex = 0
        fixed = []
        tail = []
        cursor = nil
        endSelecting()
    }

    /// Spec 036 Behavior 11, 12: every commit sends what is shown. `learnLocked` (Enter, punctuation,
    /// digits and clicks at the end) also learns each locked segment; the tail candidate is learned
    /// as before Spec 036 when it is not the first (Spec 002 Behavior 8).
    private func commitShown(learnLocked: Bool, learnTail: Bool = true) -> String {
        let text = markedText
        if isLearningEnabled() {
            if learnLocked {
                for piece in fixed where piece.isLocked {
                    learn(String(decoding: buffer.utf8.dropFirst(piece.start).prefix(piece.end - piece.start), as: UTF8.self), piece.text)
                }
            }
            if learnTail, selectedIndex != 0, candidates.indices.contains(selectedIndex) {
                learn(tailKeys, candidates[selectedIndex].text)
            }
        }
        previousLanguage = shownLanguage
        clear()
        return text
    }

    private func learn(_ input: String, _ chosen: String) {
        onLearn?(input, chosen)
        do {
            try decoder.learn(input: input, chosen: chosen)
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
