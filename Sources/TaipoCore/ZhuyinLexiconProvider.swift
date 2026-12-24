/// Read-only single-character data from the bundled Zhuyin lexicon.
public struct ZhuyinLexiconProvider: Sendable {
    public let readings: @Sendable (Character) -> [String]
    public let homophones: @Sendable (String) -> [(text: String, logp: Float)]
    public let syllableWeights: @Sendable () -> [(keys: String, logWeight: Double)]
    public let syllableCharacters: @Sendable (String) -> [Character]
    public let syllableEnds: @Sendable (String) -> [Int]

    public init(
        readings: @escaping @Sendable (Character) -> [String],
        homophones: @escaping @Sendable (String) -> [(text: String, logp: Float)],
        syllableWeights: @escaping @Sendable () -> [(keys: String, logWeight: Double)],
        syllableCharacters: @escaping @Sendable (String) -> [Character],
        syllableEnds: @escaping @Sendable (String) -> [Int]
    ) {
        self.readings = readings
        self.homophones = homophones
        self.syllableWeights = syllableWeights
        self.syllableCharacters = syllableCharacters
        self.syllableEnds = syllableEnds
    }
}
