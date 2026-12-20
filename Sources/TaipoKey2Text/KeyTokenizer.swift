import Foundation

/// Key2Text v4.2: the platform token sent right after `<bos>` (`<bos> <mac|ios> keys <eos>`).
/// `.none` sends no token. Models whose `key_tokenizer.json` has no `mac` / `ios` special id
/// (v2.0 / v3.x / v4) ignore the prefix, so their input stays byte-identical.
public enum Key2TextDomainPrefix: String, CaseIterable, Sendable {
    case none
    case mac
    case ios
}

/// Spec 043 Behavior 2: maps raw keys (printable ASCII, as typed) to encoder ids.
/// Matches `KeyTokenizer.encode` in training: `<bos>` + one id per key + `<eos>`.
/// Ids are read from `key_tokenizer.json`; in that file 3 is `<unk>` and 4 is the space key.
public struct KeyTokenizer: Equatable, Sendable {
    public let charToID: [Character: Int32]
    public let bos: Int32
    public let eos: Int32
    public let pad: Int32
    public let unk: Int32
    /// v4.2 `special_ids.mac` / `special_ids.ios`; `nil` for tokenizers that do not declare them.
    public let macID: Int32?
    public let iosID: Int32?

    public init(
        charToID: [Character: Int32],
        bos: Int32,
        eos: Int32,
        pad: Int32 = 0,
        unk: Int32 = 3,
        macID: Int32? = nil,
        iosID: Int32? = nil
    ) {
        self.charToID = charToID
        self.bos = bos
        self.eos = eos
        self.pad = pad
        self.unk = unk
        self.macID = macID
        self.iosID = iosID
    }

    /// The encoder id for `domain`, or `nil` when `domain` is `.none` or this tokenizer lacks the id.
    public func domainID(for domain: Key2TextDomainPrefix) -> Int32? {
        switch domain {
        case .none: return nil
        case .mac: return macID
        case .ios: return iosID
        }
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
        return KeyTokenizer(
            charToID: map,
            bos: bos,
            eos: eos,
            pad: pad,
            unk: unk,
            macID: file.special_ids["mac"],
            iosID: file.special_ids["ios"]
        )
    }

    /// Maps a `Key2TextSoftKey` into tokenized Top-3 `(ids, probs)` without leaking any probability
    /// mass onto `<pad>` or `<unk>`. Falls back to `.oneHot(id: fallbackID)` if no candidate maps.
    public func encodeSoftKey(
        _ softKey: Key2TextSoftKey,
        fallbackID: Int32
    ) -> Key2TextEncodedSoftKey {
        if let rust = SharedRustKey2Text.codec.active,
           let encoded = rust.encodeSoftKey(softKey.candidates.map { (charToID[$0.key], $0.probability) },
                                            fallbackID: fallbackID, padID: pad) {
            return encoded
        }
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
    /// `domainID` (from `domainID(for:)`) is inserted right after `<bos>` and takes one encoder slot.
    public func encode(_ keys: String, encLen: Int, domainID: Int32? = nil) throws -> [Int32] {
        if let rust = SharedRustKey2Text.codec.active,
           let ids = rust.encodeKeys(keys, asciiIDs: (0 ..< 128).map { charToID[Character(Unicode.Scalar($0))] },
                                     bos: bos, eos: eos, domainID: domainID, encLen: encLen) {
            return ids
        }
        let prefixCount = domainID == nil ? 1 : 2
        let limit = encLen - prefixCount - 1
        guard keys.count <= limit else { throw Key2TextError.tooManyKeys(keys.count) }
        var ids: [Int32] = [bos]
        ids.reserveCapacity(keys.count + prefixCount + 1)
        if let domainID { ids.append(domainID) }
        for key in keys {
            guard let id = charToID[key] else { throw Key2TextError.unsupportedKey }
            ids.append(id)
        }
        ids.append(eos)
        return ids
    }
}
