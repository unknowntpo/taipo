import Foundation

/// One decoder pass over one encoded key sequence. The CoreML implementation lives in
/// `TaipoKey2TextCoreML`, so this target (and the IME) never links CoreML (Spec 043 Behavior 1).
public protocol Key2TextDecoding {
    /// Feeds `token` at `position` and returns the best next id, never one of `Key2TextTokens.banned`.
    mutating func next(token: Int, position: Int) throws -> Int
}

public protocol Key2TextNetwork {
    var config: Key2TextConfig { get }
    /// Runs the encoder once for `keyIDs` (`<bos>` … `<eos>`, at most `config.encLen` ids).
    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding
}

/// Spec 043 Behavior 2, 3, 4: keys in, one sentence out, greedy decoding.
public struct Key2TextConverter {
    public let network: any Key2TextNetwork
    public let tokenizer: KeyTokenizer
    public let decoder: ByteLevelDecoder

    public init(network: any Key2TextNetwork, tokenizer: KeyTokenizer, decoder: ByteLevelDecoder) {
        self.network = network
        self.tokenizer = tokenizer
        self.decoder = decoder
    }

    /// The raw model output for `keys`, before `Key2TextOutputFilter`.
    public func decodeIDs(_ keys: String) throws -> [Int] {
        let config = network.config
        let keyIDs = try tokenizer.encode(keys, encLen: config.encLen)
        var pass = try network.start(keyIDs: keyIDs)
        var output: [Int] = []
        var token = Key2TextTokens.bos
        // Position 0 holds `<bos>`; each later position holds one generated token.
        for position in 0 ..< config.cacheLen {
            let next = try pass.next(token: token, position: position)
            if next == Key2TextTokens.eos { break }
            output.append(next)
            token = next
        }
        return output
    }

    /// The whole sentence runs inside one `autoreleasepool` (Behavior 6); only a Swift string leaves it.
    public func convert(_ keys: String) throws -> String {
        try autoreleasepool {
            Key2TextOutputFilter.apply(decoder.decode(try decodeIDs(keys)), keys: keys)
        }
    }
}

/// Spec 043 Behavior 4.
public enum Key2TextOutputFilter {
    /// Phase 1 weights sometimes start a sentence with a list marker `- ` learned from FineWeb2.
    /// Remove this rule when the Stage 2 (3M clean corpus) weights replace them.
    public static let phase1ListMarker = "- "

    public static func apply(_ text: String, keys: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keys.hasPrefix("-"), out.hasPrefix(phase1ListMarker) {
            out = String(out.dropFirst(phase1ListMarker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }
}

/// Spec 043 Behavior 2: the best id in `logits`, skipping banned ids. Ties keep the lowest id.
public enum Key2TextArgmax {
    public static func best<T: BinaryFloatingPoint>(_ logits: UnsafeBufferPointer<T>,
                                                    banned: Set<Int> = Key2TextTokens.banned) -> Int {
        var bestID = Key2TextTokens.eos
        var bestValue = -Double.infinity
        for i in 0 ..< logits.count where !banned.contains(i) {
            let value = Double(logits[i])
            if value > bestValue {
                bestValue = value
                bestID = i
            }
        }
        return bestID
    }
}
