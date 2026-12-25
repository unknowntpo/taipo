import Foundation

/// One legal Zhuyin syllable with its tone key, and the single characters the lexicon reads that way.
public struct LexiconSyllable: Equatable, Sendable {
    /// Dachen keys, the tone key included (the first tone is a space): `10 ` is ㄅㄢ.
    public let keys: String
    /// Most frequent first.
    public let characters: [Character]
    /// Lexicon log-probability of each entry in `characters` (1:1, or empty when constructed without scores).
    public let characterLogps: [Float]
    /// Leading entries in `characters` whose lexicon frequency is > 0; entries from here on have frequency 0.
    public let frequentCount: Int
    /// Log of the summed frequency of `characters`.
    public let logWeight: Double

    public init(keys: String, characters: [Character], logWeight: Double,
                characterLogps: [Float] = [], frequentCount: Int? = nil) {
        self.keys = keys
        self.characters = characters
        self.characterLogps = characterLogps
        self.frequentCount = min(max(frequentCount ?? characters.count, 0), characters.count)
        self.logWeight = logWeight
    }
}

extension Lexicon {
    /// The `logp` assigned to count-0 entries in the bundled Zhuyin lexicon.
    public var zhZeroFrequencyLogp: Float { zh.zeroFrequencyLogp }

    /// Every syllable that types at least one Chinese character (U+4E00...U+9FFF), in key order.
    /// One walk of the table; nothing is cached here.
    public func singleCharacterSyllables() -> [LexiconSyllable] {
        var found: [LexiconSyllable] = []
        found.reserveCapacity(1_400)
        var path: [UInt8] = []
        let zeroFloor = zh.zeroFrequencyLogp + 1e-4
        func walk(_ node: LexiconNode, depth: Int) {
            guard depth < 4 else { return }
            zh.forEachChild(of: node) { child, byte in
                path.append(byte)
                defer { path.removeLast() }
                guard byte == 32 || byte == 51 || byte == 52 || byte == 54 || byte == 55 else { // ' ', '3', '4', '6', '7'
                    return walk(child, depth: depth + 1)
                }
                let entries = zh.entries(at: child).filter {
                    $0.text.unicodeScalars.count == 1 && (0x4E00 ... 0x9FFF).contains($0.text.unicodeScalars.first!.value)
                }.sorted { $0.logp != $1.logp ? $0.logp > $1.logp : $0.text < $1.text }
                guard let top = entries.first else { return }
                let sum = entries.reduce(0.0) { $0 + exp(Double($1.logp - top.logp)) }
                let frequentCount = entries.firstIndex { $0.logp <= zeroFloor } ?? entries.count
                found.append(LexiconSyllable(keys: String(decoding: path, as: UTF8.self),
                                             characters: entries.map { $0.text.first! },
                                             logWeight: Double(top.logp) + log(sum),
                                             characterLogps: entries.map(\.logp),
                                             frequentCount: frequentCount))
            }
        }
        walk(zh.root, depth: 0)
        return found.sorted { $0.keys < $1.keys }
    }
}
