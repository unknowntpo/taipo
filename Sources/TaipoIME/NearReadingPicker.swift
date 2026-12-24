import Foundation
import TaipoKey2Text

/// Spec 068 NR13...NR15: what the picker of one character shows, and which answers of the model may still change it.
/// It holds no draft: the owner writes `Outcome.fill` through `CompositionSession.applyNearReading`. The ranker is
/// handed in each time and only looked at when a list has to be ranked: building its table is slow, and a memory
/// warning may have freed it while the picker is open.
public struct NearReadingPicker: Sendable {
    /// Ask the model this and give the reply to `answer` with the same `id`.
    public struct Question: Equatable, Sendable {
        public let id: Int
        /// Nil: the model cannot read it; answer with nil at once.
        public let input: NearReadingModelInput?
    }

    public enum Outcome: Equatable, Sendable {
        case nothing
        /// `column` and `cells` changed.
        case refreshed
        /// Write this character; then call `filled`.
        case fill(NearCharacter)
    }

    /// A syllable has at most 4 keys. With more than one key too many the word was not one character.
    static let maxTypedKeys = 5

    public private(set) var request: NearReadingRequest?
    /// The reading of the shown character first (when it is a Chinese character), then the near ones.
    public private(set) var column: [NearReading] = []
    /// The keys of the highlighted reading of `column`.
    public private(set) var selectedKeys: String?
    /// The first is always the text on screen.
    public private(set) var cells: [NearCharacter] = []

    private var others: [String] = []
    private var lastID = 0
    private var isWaiting = false
    /// The reading the user tapped, until its first character is written.
    private var tapped: NearReading?
    /// The characters of the reading that was just written.
    private var written: [NearCharacter] = []
    /// The first result that came while a finger was on the picker: the model's answer or, for a tapped reading, the
    /// end of the wait for it. It is settled; only showing it waits.
    private var held: Key2TextNextCharacters??

    public init() {}

    public var isOpen: Bool { request != nil }

    /// Every question asked before is void.
    public mutating func close() {
        lastID += 1
        isWaiting = false
        (request, column, selectedKeys, cells, others, tapped, written, held) = (nil, [], nil, [], [], nil, [], nil)
    }

    /// Shows what the touch alone says, at once. Not open afterwards when the keys cannot be one character.
    /// `others`: what the grid offers without the readings.
    public mutating func open(_ request: NearReadingRequest, others: [String], ranker: @autoclosure () -> NearReadingRanker?) -> Question? {
        close()
        guard request.typedKeys.filter({ $0 != " " }).count <= Self.maxTypedKeys, let ranker = ranker() else { return nil }
        self.request = request
        self.others = others
        show(request, next: nil, ranker: ranker)
        guard let input = request.model else { return nil }
        isWaiting = true
        return Question(id: lastID, input: input)
    }

    /// The user tapped a reading: it is highlighted and its characters show. The reply picks the first of them.
    public mutating func tap(_ reading: NearReading) -> Question? {
        guard let request, reading.keys != selectedKeys else { return nil }
        lastID += 1
        held = nil
        isWaiting = true
        tapped = reading
        selectedKeys = reading.keys
        cells = Self.list(first: request.shown, then: NearReadingRanker.characters(of: reading, next: nil))
        return Question(id: lastID, input: request.model(with: reading))
    }

    /// The reply to question `id`; nil: no answer. The first one counts, also while it still waits for `released`
    /// because a finger was on the picker. One to an older question changes nothing.
    public mutating func answer(_ next: Key2TextNextCharacters?, to id: Int, isPressed: Bool,
                                ranker: @autoclosure () -> NearReadingRanker?) -> Outcome {
        guard id == lastID, isWaiting, held == nil else { return .nothing }
        if isPressed {
            held = .some(next)
            return .nothing
        }
        return settle(next, ranker: ranker())
    }

    public mutating func released(ranker: @autoclosure () -> NearReadingRanker?) -> Outcome {
        guard let first = held else { return .nothing }
        held = nil
        return settle(first, ranker: ranker())
    }

    private mutating func settle(_ next: Key2TextNextCharacters?, ranker: @autoclosure () -> NearReadingRanker?) -> Outcome {
        guard let request else { return .nothing }
        isWaiting = false
        if let tapped {
            let characters = NearReadingRanker.characters(of: tapped, next: next)
            guard let first = characters.first else { return .nothing }
            written = characters
            cells = Self.list(first: request.shown, then: characters)
            return .fill(first)
        }
        guard let next, let ranker = ranker() else { return .nothing }
        let before = (column, cells)
        show(request, next: next, ranker: ranker)
        return before == (column, cells) ? .nothing : .refreshed
    }

    /// `Outcome.fill` was written; `request` is for the same place of the changed draft. The column stays as it was,
    /// so another reading is one tap away. The text before the pick is gone: it has no keys here any more; undo
    /// brings it back.
    public mutating func filled(_ request: NearReadingRequest) {
        tapped = nil
        self.request = request
        cells = Self.list(first: request.shown, then: written)
    }

    /// The text to the right was decoded again. True: the character and what the model reads are the same, so the
    /// lists and an answer on its way stay good. False: open again.
    public mutating func follow(_ request: NearReadingRequest) -> Bool {
        guard let old = self.request, old.shown == request.shown, old.typedKeys == request.typedKeys, old.model == request.model else { return false }
        self.request = request
        return true
    }

    private mutating func show(_ request: NearReadingRequest, next: Key2TextNextCharacters?, ranker: NearReadingRanker) {
        let choices = ranker.choices(for: request, next: next, others: others)
        let current = ranker.shownReading(of: request)
        column = (current.map { [$0] } ?? []) + choices.readings
        selectedKeys = current?.keys
        cells = choices.characters
    }

    private static func list(first text: String, then cells: [NearCharacter]) -> [NearCharacter] {
        [NearCharacter(text: text, keys: nil)] + cells.filter { $0.text != text }
    }
}
