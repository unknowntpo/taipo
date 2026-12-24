import Foundation

public enum SpacebarFlickDirection: CaseIterable, Equatable, Sendable {
    case left, right, up, down

    public var candidateStep: Int? {
        switch self {
        case .up: 1
        case .down: -1
        case .left, .right: nil
        }
    }
}

public struct SpacebarFlickDistance: RawRepresentable, Equatable, Sendable {
    public static let range = 10...24
    public static let defaultDistance = Self(rawValue: 14)!
    public let rawValue: Int

    public init?(rawValue: Int) {
        guard Self.range.contains(rawValue), rawValue.isMultiple(of: 2) else { return nil }
        self.rawValue = rawValue
    }
}

/// A short flick may transition to a held horizontal slide. Time is supplied by the caller.
public struct SpacebarFlick {
    private let distance: SpacebarFlickDistance
    private let unfinished: Bool
    private var lastX = 0.0
    private var slideAnchor = 0.0
    private var verticalFlick = false
    public private(set) var fired = false
    public private(set) var isSliding = false
    public static let holdDuration = 0.3
    public static let stepDistance = 12.0
    public static let typingGrace = 0.4

    public static func isTypingTap(atHome: Bool, sinceLastCharacter elapsed: Double?) -> Bool {
        guard atHome, let elapsed else { return false }
        return elapsed >= 0 && elapsed < typingGrace
    }

    public init(distance: SpacebarFlickDistance = .defaultDistance, unfinished: Bool = false) {
        self.distance = distance
        self.unfinished = unfinished
    }

    public var insertsSpaceOnRelease: Bool { !fired && !isSliding }

    public mutating func preventSlide() { verticalFlick = true }

    @discardableResult
    public mutating func beginSlide(after seconds: Double, x: Double? = nil) -> Bool {
        guard !isSliding, !verticalFlick, !unfinished, seconds >= Self.holdDuration else { return false }
        isSliding = true
        if let x { lastX = x }
        slideAnchor = lastX
        return true
    }

    public mutating func update(x: Double, y: Double) -> SpacebarFlickDirection? {
        lastX = x
        guard !unfinished, !fired, !isSliding, hypot(x, y) >= Double(distance.rawValue) else { return nil }
        fired = true
        verticalFlick = abs(y) >= 0.7 * abs(x)
        if verticalFlick { return y < 0 ? .up : .down }
        return x < 0 ? .left : .right
    }

    public mutating func slide(x: Double, position: Int, grainCount: Int, lowerBound: Int = 0) -> Int {
        guard isSliding else { return 0 }
        let distance = x - slideAnchor
        if (position == lowerBound && x < lastX) || (position == grainCount && x > lastX) {
            slideAnchor = x
            lastX = x
            return 0
        }
        lastX = x
        let requested = Int(distance / Self.stepDistance)
        let next = min(grainCount, max(lowerBound, position + requested))
        let moved = next - position
        if moved != 0 && (next == lowerBound || next == grainCount) {
            slideAnchor = x
        } else {
            slideAnchor += Double(moved) * Self.stepDistance
        }
        return moved
    }
}

/// The boundary before a grain. Zero starts the draft; the grain count ends it.
public struct DraftCaret: Equatable {
    public private(set) var position: Int
    public private(set) var isFramed = false

    public let lowerBound: Int

    public init(atEndOf grainCount: Int, lowerBound: Int = 0) {
        position = grainCount
        self.lowerBound = min(lowerBound, grainCount)
    }

    public var leftIndex: Int? { position <= lowerBound ? nil : position - 1 }

    public func isAtHome(grainCount: Int) -> Bool { position == grainCount && !isFramed }

    /// Moves the caret and returns whether this flick also selects a neighboring candidate.
    @discardableResult
    public mutating func flick(_ direction: SpacebarFlickDirection, grainCount: Int, ranked: [Int]) -> Bool {
        guard grainCount > lowerBound else { return false }
        let doubtful = ranked.filter { (lowerBound..<grainCount).contains($0) }.prefix(3).map { $0 + 1 }
        if isAtHome(grainCount: grainCount) {
            guard direction != .right else { return false }
            position = doubtful.first ?? (direction == .left ? grainCount - 1 : grainCount)
            isFramed = position > lowerBound
            return direction == .up && isFramed
        }
        if direction.candidateStep != nil { return leftIndex != nil }
        let step = direction == .left ? -1 : 1
        let ahead = doubtful.filter { ($0 - position) * step > 0 }
        let next = step < 0 ? ahead.max() : ahead.min()
        position = min(grainCount, max(lowerBound, next ?? position + step))
        isFramed = position > lowerBound
        return false
    }

    public mutating func slide(by steps: Int, grainCount: Int) {
        guard grainCount > lowerBound else { return }
        position = min(grainCount, max(lowerBound, position + steps))
        isFramed = position > lowerBound
    }

    public mutating func deletedLeftGrain() {
        afterEditing(at: max(lowerBound, position - 1))
    }

    public mutating func afterEditing(at position: Int, restoredFrame: Bool = false) {
        self.position = max(lowerBound, position)
        isFramed = restoredFrame && position > lowerBound
    }

    public static func showsPhonetics(at caret: Self?, grainCount: Int, unfinished: Bool) -> Bool {
        guard unfinished, let caret else { return false }
        return caret.position < grainCount
    }

    public func utf16Offset(in tokens: [InlineDraftToken]) -> Int {
        let left = tokens.prefix(position)
        let total = left.reduce(0) { $0 + $1.text.utf16.count + $1.separatorAfter.utf16.count }
        // The confirmed prefix owns its separator. Elsewhere stop immediately after the word.
        if lowerBound > 0, position == lowerBound { return total }
        return position < tokens.count ? total - (left.last?.separatorAfter.utf16.count ?? 0) : total
    }

    public func utf16Selection(in tokens: [InlineDraftToken]) -> NSRange {
        guard isFramed, let index = leftIndex, tokens.indices.contains(index) else {
            return NSRange(location: utf16Offset(in: tokens), length: 0)
        }
        let start = tokens.prefix(index).reduce(0) { $0 + $1.text.utf16.count + $1.separatorAfter.utf16.count }
        return NSRange(location: start, length: tokens[index].text.utf16.count)
    }

    public func accessibilityLabel(in tokens: [InlineDraftToken]) -> String {
        guard let leftIndex, tokens.indices.contains(leftIndex) else {
            return lowerBound == 0 ? "游標在句首" : "游標在未確定文字的開頭"
        }
        return "游標在「\(tokens[leftIndex].text)」後面"
    }
}

/// Stable order for changing one grain and returning to the original.
public struct SpacebarCandidateLine: Equatable {
    public let choices: [NearCharacter]

    public init(shown: String, ranked: [NearCharacter]) {
        var seen: Set<String> = [shown]
        choices = [NearCharacter(text: shown, keys: nil)]
            + Array(ranked.filter { seen.insert($0.text).inserted }.prefix(3))
    }

    public func neighboring(_ direction: SpacebarFlickDirection, from text: String) -> NearCharacter? {
        guard let step = direction.candidateStep,
              let current = choices.firstIndex(where: { $0.text == text }) else { return nil }
        let next = current + step
        return choices.indices.contains(next) ? choices[next] : nil
    }

    public static func cachedChoices(in tokens: [InlineDraftToken], at index: Int, sentences: [String]) -> [NearCharacter] {
        guard tokens.indices.contains(index) else { return [] }
        return sentences.compactMap {
            let answer = InlineDraftToken.tokens(of: $0)
            guard answer.count == tokens.count, answer[index].isEditable,
                  answer[index].isEnglish == tokens[index].isEnglish else { return nil }
            return NearCharacter(text: answer[index].text, keys: nil)
        }
    }
}

extension CompositionSession {
    /// A misspelled grain can own the keys left over between exact readings of all its neighbours in
    /// the piece. Require a unique gap. Never use this to guess between competing key ranges.
    func spacebarAnchoredRange(at index: Int, in grains: [InlineDraftGrain]) -> Range<Int>? {
        let grain = grains[index]
        let range = grain.keyRange
        let keys = Array(buffer.utf8)
        guard !range.isEmpty, range.upperBound <= keys.count else { return nil }
        let neighbours = grains.indices.filter { grains[$0].pieceIndex == grain.pieceIndex }
        guard neighbours.count > 1 else { return nil }

        func boundaries(_ indices: [Int], from start: Int, reversed: Bool) -> Set<Int> {
            indices.reduce(into: Set([start])) { positions, i in
                let token = grains[i]
                let readings = token.isEnglish ? [token.text.lowercased()]
                    : token.text.first.map { decoder.zhuyinReadings(of: $0) } ?? []
                positions = Set(positions.flatMap { position in
                    readings.compactMap { text -> Int? in
                        let bytes = Array(text.utf8)
                        guard !bytes.isEmpty else { return nil }
                        let lo = reversed ? position - bytes.count : position
                        let hi = lo + bytes.count
                        guard range.lowerBound <= lo, hi <= range.upperBound,
                              keys[lo..<hi].elementsEqual(bytes) else { return nil }
                        return reversed ? lo : hi
                    }
                })
            }
        }

        let left = boundaries(neighbours.filter { $0 < index }, from: range.lowerBound, reversed: false)
        let right = boundaries(Array(neighbours.filter { $0 > index }.reversed()), from: range.upperBound, reversed: true)
        guard left.count == 1, right.count == 1, let start = left.first, let end = right.first, start < end else { return nil }
        return start..<end
    }
}
