import TaipoCore

extension ZhuyinLexiconProvider {
    public static var rust: ZhuyinLexiconProvider? {
        #if canImport(taipo_core_ffiFFI)
        return ZhuyinLexiconProvider(
            readings: { zhuyinReadings(character: String($0)) },
            homophones: { zhuyinHomophones(keys: $0).map { ($0.text, $0.logp) } },
            syllableWeights: { zhuyinSyllableWeights().map { ($0.keys, $0.logWeight) } },
            syllableCharacters: { Array(zhuyinSyllableCharacters(keys: $0)) },
            syllableEnds: { zhuyinSyllableEnds(keys: $0).map(Int.init) }
        )
        #else
        return nil
        #endif
    }
}
