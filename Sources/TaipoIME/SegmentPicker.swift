import Foundation

// Spec 069: the picker `⌄` opens with 「分段上字」 on, without a screen: the sentence on top, phrases and
// characters in the middle, pages. The readings on the left are `NearReadingPicker` (Spec 068); the owner hands
// its characters in. Nothing here writes: `CompositionSession` owns the draft.

/// SH1: one cell of the middle area.
public struct SegmentPickCell: Equatable, Sendable {
    /// One text for each character or English word of the draft it covers, from the open one on.
    public let texts: [String]
    public let text: String
    /// The text on screen now: picking it changes no character and confirms them.
    public let isShown: Bool
    /// Spec 068: the keys that replace the typed ones; nil: they stay.
    let keys: String?
    /// SH9: the draft and the place it was offered for. It is written nowhere else.
    let revision: Int
    let place: Int

    public var isPhrase: Bool { texts.count > 1 }
}

/// SH4: how cells fill pages: a long phrase takes more than one column, no cell is cut by a row or a page.
public struct SegmentPickGrid: Equatable, Sendable {
    /// Half-width units that fit one column: three Chinese characters.
    static let columnUnits = 6

    public let columns: Int
    public let rows: Int

    public init(columns: Int = 4, rows: Int = 4) {
        self.columns = max(columns, 1)
        self.rows = max(rows, 1)
    }

    public func width(of text: String) -> Int {
        let units = text.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        return min(columns, max(1, (units + Self.columnUnits - 1) / Self.columnUnits))
    }

    /// Pages of rows of indexes into `texts`, in order. At least one page.
    public func pages(_ texts: [String]) -> [[[Int]]] {
        var lines: [[Int]] = []
        var used = columns
        for (i, text) in texts.enumerated() {
            let width = width(of: text)
            if used + width > columns {
                lines.append([])
                used = 0
            }
            lines[lines.count - 1].append(i)
            used += width
        }
        guard !lines.isEmpty else { return [[]] }
        return stride(from: 0, to: lines.count, by: rows).map { Array(lines[$0 ..< min($0 + rows, lines.count)]) }
    }
}

/// SH6: what the top shows at rest, so that the open character is on screen and no word is cut in half.
public struct SegmentHeaderWindow: Equatable, Sendable {
    /// The units that are completely visible. The view draws no other one while nobody scrolls.
    public let whole: Range<Int>
    /// Scroll offset: the left edge of the first of them.
    public let offset: Double

    /// `widths`: every unit with the space after it. `previous`: the window before; it stays while the open unit
    /// and the one after it are inside, so the top does not jump at every pick.
    public static func make(widths: [Double], open: Int, viewport: Double, previous: SegmentHeaderWindow? = nil) -> SegmentHeaderWindow {
        guard widths.indices.contains(open) else { return SegmentHeaderWindow(whole: 0 ..< 0, offset: 0) }
        func window(from first: Int) -> SegmentHeaderWindow { starting(at: first, widths: widths, viewport: viewport) }
        func shows(_ window: SegmentHeaderWindow, _ i: Int) -> Bool { window.whole.contains(i) }
        if let previous, widths.indices.contains(previous.whole.lowerBound) {
            let same = window(from: previous.whole.lowerBound)
            if shows(same, open), open == widths.count - 1 || shows(same, open + 1) { return same }
        }
        // One unit before the open one; further left only as far as the end of the sentence stays visible.
        var first = open > 0 && shows(window(from: open - 1), open) ? open - 1 : open
        while first > 0, window(from: first - 1).whole.upperBound == widths.count { first -= 1 }
        return window(from: first)
    }

    /// `first` at the left edge, also after the user scrolled there. Wider than the screen: it is the only one, cut.
    public static func starting(at first: Int, widths: [Double], viewport: Double) -> SegmentHeaderWindow {
        var end = first, used = 0.0
        while end < widths.count, used + widths[end] <= viewport { used += widths[end]; end += 1 }
        return SegmentHeaderWindow(whole: first ..< min(max(end, first + 1), widths.count), offset: widths[..<first].reduce(0, +))
    }
}

public struct SegmentPicker: Sendable {
    /// SH3: one character, English word or punctuation mark of the whole sentence on top.
    public struct Unit: Equatable, Sendable {
        public let text: String
        public let separatorAfter: String
        public let isOpen: Bool
        /// The user picked or locked it. No later result changes it.
        public let isChosen: Bool
        /// A tap goes there. False for punctuation and for a syllable that is still being typed.
        public let isEditable: Bool
    }

    public enum Action: Equatable, Sendable {
        case open(Int)
        /// Nothing further to the right is left to pick: the same place opens again, with what was written.
        case stay
        case sendSentence
    }

    public let grid: SegmentPickGrid
    public private(set) var header: [Unit] = []
    /// What `CompositionSession.applySegmentPick` writes to; nil: closed.
    public private(set) var target: InlineEditTarget?
    public private(set) var showsOnlyCharacters = false
    public private(set) var pageIndex = 0

    private var draft: InlineDraft?
    private var phrases: (shown: [SegmentPickCell], others: [SegmentPickCell]) = ([], [])
    private var characters: [SegmentPickCell] = []
    /// The model's other sentences. A pick fixes the draft and the session drops them, so they are kept while the
    /// picker is open and the keys are the same.
    private var sentences: (keys: String, texts: [[String]]) = ("", [])

    public init(grid: SegmentPickGrid = SegmentPickGrid()) { self.grid = grid }

    /// SH2: opens character or word `index` of the draft: after `⌄`, after a pick, or a tap on the top.
    /// False (nothing changes) where nothing can be picked, such as punctuation; without a draft, also under Secure
    /// Input, the picker closes.
    /// `characters`: what the grid offers for it alone, the near readings included.
    @discardableResult
    public mutating func open(_ index: Int, in session: CompositionSession, characters: [NearCharacter]) -> Bool {
        guard let draft = session.inlineDraft() else {
            close()
            return false
        }
        guard let target = draft.target(at: index), target.grain.isPickable else { return false }
        let now = session.otherSentences(for: draft)
        if !now.isEmpty || sentences.keys != session.buffer { sentences = (session.buffer, now) }
        // A pick may change the number of characters with the same keys (`taipo` → 台北).
        sentences.texts.removeAll { !Self.isAligned($0, with: draft) }
        // The same character opened again, after the right side was decoded again: the page stays.
        let page = self.target?.grainIndex == index && self.target?.grain.text == target.grain.text ? pageIndex : 0
        self.draft = draft
        self.target = target
        phrases = session.phrases(at: index, in: draft, sentences: sentences.texts)
        header = draft.grains.enumerated().map { i, grain in
            Unit(text: grain.text, separatorAfter: grain.separatorAfter, isOpen: i == index, isChosen: grain.isChosen,
                 isEditable: grain.isPickable)
        }
        pageIndex = page
        setCharacters(characters)
        return true
    }

    /// One text for each character or word of `draft`, each of the same kind.
    static func isAligned(_ texts: [String], with draft: InlineDraft) -> Bool {
        texts.count == draft.grains.count
            && zip(texts, draft.grains).allSatisfy { $0.allSatisfy(\.isASCII) == $1.text.allSatisfy(\.isASCII) }
    }

    /// The characters of the open place changed: the model answered, or another reading was tapped. `keepsPhrases`:
    /// false while a tapped reading is not written yet: the phrases are for the old one.
    public mutating func setCharacters(_ list: [NearCharacter], keepsPhrases: Bool = true) {
        guard let target else { return }
        let shown = target.grain.text
        if !keepsPhrases { phrases = ([], []) }
        characters = ([NearCharacter(text: shown, keys: nil)] + list.filter { $0.text != shown })
            .map { SegmentPickCell(texts: [$0.text], text: $0.text, isShown: $0.text == shown, keys: $0.keys,
                                   revision: target.revision, place: target.grainIndex) }
        pageIndex = min(pageIndex, pageCount - 1)
    }

    /// SH1: what is on screen first, longest first; then what it can become, longest first; then the other characters.
    /// A text is offered once.
    public var cells: [SegmentPickCell] {
        var seen: Set<String> = []
        // Built step by step: Swift 6.2 cannot type-check slices and arrays in one chain of `+`.
        var all: [SegmentPickCell] = []
        if showsOnlyCharacters {
            all = characters
        } else {
            all.append(contentsOf: phrases.shown)
            all.append(contentsOf: characters.prefix(1))
            all.append(contentsOf: phrases.others)
            all.append(contentsOf: characters.dropFirst())
        }
        return all.filter { seen.insert($0.text).inserted }
    }

    /// SH4: the rows of the page on screen.
    public var rows: [[SegmentPickCell]] {
        let cells = cells
        return grid.pages(cells.map(\.text))[pageIndex].map { $0.map { cells[$0] } }
    }

    public var pageCount: Int { grid.pages(cells.map(\.text)).count }

    public mutating func turnPage(by offset: Int) {
        pageIndex = min(max(pageIndex + offset, 0), pageCount - 1)
    }

    /// 「只看單字」. Stays on from character to character until it is switched off or the picker closes.
    public mutating func showOnlyCharacters(_ isOn: Bool) {
        showsOnlyCharacters = isOn
        pageIndex = 0
    }

    /// SH5: true when `cell` ends the sentence, so picking it sends it: what to ask before it is written.
    public func endsSentence(_ cell: SegmentPickCell) -> Bool {
        guard let draft, let target, cell.place == target.grainIndex else { return false }
        return cell.place + cell.texts.count >= draft.grains.count
    }

    /// SH5: what to do once a cell was written, by the draft as it is now: the next place the user has not picked yet,
    /// also after a jump back. Picked text stays inside the draft; the host gets the whole sentence once, when its end
    /// is picked.
    public static func actionAfterPick(in session: CompositionSession) -> Action {
        guard let end = session.endOfLastPick, let grains = session.inlineDraft()?.grains else { return .stay }
        guard end < grains.count else { return .sendSentence }
        return grains.indices.first { $0 >= end && grains[$0].isPickable && !grains[$0].isChosen }.map(Action.open) ?? .stay
    }

    /// Holds nothing of the draft afterwards.
    public mutating func close() { self = SegmentPicker(grid: grid) }
}

extension CompositionSession {
    /// Other phrases a place offers: one row of the grid, so the characters start on the first page.
    static let otherPhraseLimit = 4
    static let longestPhrase = 4

    /// The model's other sentences, one text for each character or word of `draft`. One with another number of them
    /// does not fit and is left out.
    func otherSentences(for draft: InlineDraft) -> [[String]] {
        let head = draft.grains.prefix { $0.keyRange.lowerBound < tailStart }.map(\.text)
        let shown = draft.grains.map(\.text)
        return candidates.filter { $0.source == .generated }
            .map { head + InlineDraftToken.tokens(of: $0.text).map(\.text) }
            .filter { $0.count == shown.count && $0 != shown }
    }

    /// SH1: the phrases that start at `index`. `shown`: the ends of the next 3 words of the sentence (as Spec 062
    /// SP1), longest first. `others`: the same number of characters with the same keys, from `sentences` and the
    /// lexicon, longest first. None changes a character further right that the user picked.
    func phrases(at index: Int, in draft: InlineDraft, sentences: [[String]]) -> (shown: [SegmentPickCell], others: [SegmentPickCell]) {
        let ahead = Array(draft.grains[index...].prefix(Self.offeredPrefixWords * Self.longestPhrase).prefix(while: \.isPickable))
        let chinese = Self.chineseWordEnds(ahead, decoder: decoder)
        let ends = ahead.indices.filter { ahead[$0].isEnglish || chinese.contains($0) }.prefix(Self.offeredPrefixWords)
        /// With the spaces that are on screen between them: they stay.
        func cell(_ texts: [String], isShown: Bool) -> SegmentPickCell {
            let text = zip(texts, ahead).map { $0 + $1.separatorAfter }.joined().dropLast(ahead[texts.count - 1].separatorAfter.count)
            return SegmentPickCell(texts: texts, text: String(text), isShown: isShown, keys: nil, revision: draft.revision, place: index)
        }
        let shown = ends.filter { $0 > 0 }.reversed().map { cell(ahead[...$0].map(\.text), isShown: true) }

        let now = ahead.map(\.text)
        var found: [[String]] = []
        for sentence in sentences where sentence.count == draft.grains.count {
            // From the open character to the end of the first difference.
            let other = Array(sentence[index...].prefix(ahead.count))
            guard let from = now.indices.first(where: { other[$0] != now[$0] }) else { continue }
            found.append(Array(other[..<(now.indices.first { $0 > from && other[$0] == now[$0] } ?? now.count)]))
        }
        var slipped: [[String]] = []
        let run = ahead.prefix { $0.language == .zh && !$0.isEnglish && $0.text.count == 1 }.count
        let joined = ahead.firstIndex { !$0.separatorAfter.isEmpty }.map { $0 + 1 } ?? run
        for count in (2 ... Self.longestPhrase).reversed() where count <= min(run, joined) {
            let keys = ahead[..<count].map { SegmentCorrectionModel.normalizedKeys($0.keys.isEmpty ? $0.lookupKeys : $0.keys) }.joined()
            let text = now[..<count].joined()
            for hit in SegmentCorrectionModel.rankHomophones(SegmentCorrectionModel.queryHomophones(of: text, keys: keys, lexicon: decoder),
                                                             excluding: text) {
                let texts = hit.text.map(String.init)
                if hit.toneMatch == .exact { found.append(texts) } else { slipped.append(texts) }
            }
        }
        var seen: Set<[String]> = []
        let others = (found + slipped).filter { texts in
            (2 ... Self.longestPhrase).contains(texts.count) && texts.count <= ahead.count && seen.insert(texts).inserted
                && texts.indices.dropFirst().allSatisfy { !ahead[$0].isChosen || texts[$0] == now[$0] }
                && texts.indices.allSatisfy { Self.fits(texts[$0], over: ahead[$0]) }
        }.prefix(Self.otherPhraseLimit)
        return (shown, (2 ... Self.longestPhrase).reversed().flatMap { count in others.filter { $0.count == count } }
            .map { cell($0, isShown: false) })
    }

    /// SH7: writes one picked cell as one edit with one undo: the characters it covers are the user's from now on.
    /// `near`: the request of the near readings for the open character (Spec 068), when it has one. `.stale`, and nothing
    /// changes, when the cell or `near` was made for another draft or place.
    @discardableResult
    public func applySegmentPick(_ cell: SegmentPickCell, at target: InlineEditTarget, near: NearReadingRequest? = nil) -> InlineEditResult {
        guard cell.revision == target.revision, cell.place == target.grainIndex, near == nil || near?.target == target else { return .stale }
        if !cell.isPhrase, let near { return applyNearReading(NearCharacter(text: cell.text, keys: cell.keys), for: near, staysWhole: true) }
        return applyInlineEdit(target, .replaceRun(cell.texts), staysWhole: true)
    }

    /// SH16: 「刪除」 in the picker, the same as Backspace on the keyboard: the last pick or lock is taken back, with
    /// every key still there; with none left the last key goes. `open`: the open place. Returns the place to open now,
    /// the start of what was taken back; nil: close the picker, nothing is left to pick.
    public func stepBackInPicker(at open: Int) -> Int? {
        guard inlineDraft() != nil else { return nil }
        let place = stepToTakeBack
        _ = handle(.backspace)
        guard let grains = inlineDraft()?.grains else { return nil }
        if let place, grains.indices.contains(place), grains[place].isPickable { return place }
        return grains.indices.last { $0 <= open && grains[$0].isPickable } ?? grains.firstIndex(where: \.isPickable)
    }
}
