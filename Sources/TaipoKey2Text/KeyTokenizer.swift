import Foundation

/// Spec 043 Behavior 2: maps raw keys (printable ASCII, as typed) to encoder ids.
/// Matches `KeyTokenizer.encode` in training: `<bos>` + one id per key + `<eos>`.
/// Ids are read from `key_tokenizer.json`; in that file 3 is `<unk>` and 4 is the space key.
public struct KeyTokenizer: Equatable, Sendable {
    public let charToID: [Character: Int32]
    public let bos: Int32
    public let eos: Int32

    public init(charToID: [Character: Int32], bos: Int32, eos: Int32) {
        self.charToID = charToID
        self.bos = bos
        self.eos = eos
    }

    struct File: Decodable {
        let special_ids: [String: Int32]
        let char_to_id: [String: Int32]
    }

    public static func load(_ url: URL) throws -> KeyTokenizer {
        guard let file = try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)),
              let bos = file.special_ids["bos"], let eos = file.special_ids["eos"] else {
            throw Key2TextError.badModelFiles
        }
        var map: [Character: Int32] = [:]
        for (key, id) in file.char_to_id where key.count == 1 {
            map[Character(key)] = id
        }
        return KeyTokenizer(charToID: map, bos: bos, eos: eos)
    }

    /// The encoder input for `keys`. Throws instead of truncating (Behavior 3): a cut-off
    /// sentence would be converted wrongly, and the rule engine's candidates stay correct.
    public func encode(_ keys: String, encLen: Int) throws -> [Int32] {
        let limit = encLen - 2
        guard keys.count <= limit else { throw Key2TextError.tooManyKeys(keys.count) }
        var ids: [Int32] = [bos]
        ids.reserveCapacity(keys.count + 2)
        for key in keys {
            guard let id = charToID[key] else { throw Key2TextError.unsupportedKey }
            ids.append(id)
        }
        ids.append(eos)
        return ids
    }
}
