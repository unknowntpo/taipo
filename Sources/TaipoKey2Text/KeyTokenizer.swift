import Foundation

/// Spec 043 Behavior 2: maps raw keys (printable ASCII, as typed) to encoder ids.
/// Matches `KeyTokenizer.encode` in training: `<bos>` + one id per key + `<eos>`.
/// Ids are read from `key_tokenizer.json`; in that file 3 is `<unk>` and 4 is the space key.
public struct KeyTokenizer: Equatable, Sendable {
    public let charToID: [Character: Int32]
    public let bos: Int32
    public let eos: Int32
    public let pad: Int32
    public let unk: Int32

    public init(
        charToID: [Character: Int32],
        bos: Int32,
        eos: Int32,
        pad: Int32 = 0,
        unk: Int32 = 3
    ) {
        self.charToID = charToID
        self.bos = bos
        self.eos = eos
        self.pad = pad
        self.unk = unk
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
        let pad = file.special_ids["pad"] ?? 0
        let unk = file.special_ids["unk"] ?? 3
        var map: [Character: Int32] = [:]
        for (key, id) in file.char_to_id where key.count == 1 {
            map[Character(key)] = id
        }
        return KeyTokenizer(charToID: map, bos: bos, eos: eos, pad: pad, unk: unk)
    }

    /// Maps a `Key2TextSoftKey` into tokenized Top-3 `(ids, probs)` without leaking any probability
    /// mass onto `<pad>` or `<unk>`. Falls back to `.oneHot(id: fallbackID)` if no candidate maps.
    public func encodeSoftKey(
        _ softKey: Key2TextSoftKey,
        fallbackID: Int32
    ) -> Key2TextEncodedSoftKey {
        var ids: [Int32] = []
        var probs: [Double] = []
        ids.reserveCapacity(Key2TextEncodedSoftKey.slots)
        probs.reserveCapacity(Key2TextEncodedSoftKey.slots)

        for cand in softKey.candidates {
            guard ids.count < Key2TextEncodedSoftKey.slots,
                  let id = charToID[cand.key],
                  cand.probability.isFinite,
                  cand.probability > 0 else {
                continue
            }
            ids.append(id)
            probs.append(Double(cand.probability))
        }

        let denom = probs.reduce(0.0, +)
        guard !ids.isEmpty, denom.isFinite, denom > 0 else {
            return .oneHot(id: fallbackID, padID: pad)
        }

        let norm = probs.map { Float($0 / denom) }
        return Key2TextEncodedSoftKey(
            id0: ids[0],
            id1: ids.count > 1 ? ids[1] : pad,
            id2: ids.count > 2 ? ids[2] : pad,
            prob0: norm[0],
            prob1: norm.count > 1 ? norm[1] : 0.0,
            prob2: norm.count > 2 ? norm[2] : 0.0
        )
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
