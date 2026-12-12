import Foundation

public enum LexiconError: Error, Equatable {
    case unreadable(URL)
    case malformed(URL, line: Int)
}

/// Immutable bundled dictionaries: Zhuyin key strings → phrases, and English words.
public final class Lexicon: Sendable {
    let zh: Trie
    let en: Trie

    /// zh rows: `keys<TAB>phrase<TAB>count`, grouped by keys; en rows: `word<TAB>scowlSize`.
    public init(zhURL: URL, enURL: URL) throws {
        zh = try Lexicon.load(zhURL, columns: 3) { cols in
            (cols[0], cols[1], Lexicon.integer(cols[2]).map { Double($0) + 1 })
        }
        en = try Lexicon.load(enURL, columns: 2) { cols in
            (cols[0], cols[0], Lexicon.integer(cols[1]).map { Lexicon.weight(scowlSize: Double($0)) })
        }
    }

    /// SCOWL size 35 is the most common tier; each +10 is ~10x rarer.
    static func weight(scowlSize: Double) -> Double { pow(10, (70 - scowlSize) / 10) }

    public static func bundled() throws -> Lexicon {
        guard let zh = Bundle.module.url(forResource: "zh", withExtension: "tsv"),
              let en = Bundle.module.url(forResource: "en", withExtension: "tsv")
        else { throw LexiconError.unreadable(Bundle.module.bundleURL) }
        return try Lexicon(zhURL: zh, enURL: en)
    }

    func containsEnglish(_ word: String) -> Bool {
        en.node(for: word.utf8).map(en.hasEntries) ?? false
    }

    func containsChinese(_ phrase: String, keys: String) -> Bool {
        guard let node = zh.node(for: keys.utf8) else { return false }
        return zh.entries(at: node).contains { $0.text == phrase }
    }

    /// Lightweight read-only English prefix max-logp index sharing `self.en`'s trie buffers.
    public struct EnglishPrefixIndex: Sendable {
        private let trie: Trie
        private let subtreeMaxLogp: [Float]
        public let maxWordLogp: Float
        public let minWordLogp: Float

        init(trie: Trie) {
            self.trie = trie
            self.subtreeMaxLogp = trie.buildSubtreeMaxLogp()
            var hi: Float = -.infinity
            var lo: Float = .infinity
            for entry in trie.entries {
                if entry.logp > hi { hi = entry.logp }
                if entry.logp < lo { lo = entry.logp }
            }
            self.maxWordLogp = hi.isFinite ? hi : 0
            self.minWordLogp = lo.isFinite ? lo : 0
        }

        /// Trie node matching `prefix` (lowercased ASCII), or `nil` if no English word starts with it.
        /// Empty prefix returns the root node (`0`).
        public func node(forPrefix prefix: String) -> Int32? {
            trie.node(for: prefix.utf8)
        }

        /// O(1) trie step from `node` by a single lowercased ASCII byte.
        public func child(of node: Int32, asciiByte byte: UInt8) -> Int32? {
            trie.child(of: node, byte)
        }

        /// O(1) lookup of max word `logp` extending an existing prefix node by one ASCII byte.
        public func maxLogp(extendingNode node: Int32, withASCIIByte byte: UInt8) -> Float? {
            guard let next = trie.child(of: node, byte) else { return nil }
            let value = subtreeMaxLogp[Int(next)]
            return value.isFinite ? value : nil
        }

        /// Convenience lookup of max word `logp` for a full prefix string.
        public func maxLogp(forPrefix prefix: String) -> Float? {
            guard !prefix.isEmpty, let node = trie.node(for: prefix.utf8) else { return nil }
            let value = subtreeMaxLogp[Int(node)]
            return value.isFinite ? value : nil
        }
    }

    /// Builds a compact English prefix frequency index over `en.tsv` (~0.87 MiB, O(len) lookup).
    public func makeEnglishPrefixIndex() -> EnglishPrefixIndex {
        EnglishPrefixIndex(trie: en)
    }

    /// Extracts all single-syllable Daqian Zhuyin keys (ending in tone `' '`, `'3'`, `'4'`, `'6'`, `'7'`)
    /// together with their highest entry `logp` from `zh.tsv`.
    public func singleSyllableZhuyinMaxLogP() -> [String: Float] {
        var result: [String: Float] = [:]
        result.reserveCapacity(1500)
        var path: [UInt8] = []
        path.reserveCapacity(4)

        func walk(_ node: Int32, depth: Int) {
            guard depth < 4 else { return }
            zh.forEachChild(of: node) { child, byte in
                path.append(byte)
                let isTone = byte == 32 || byte == 51 || byte == 52 || byte == 54 || byte == 55 // ' ', '3', '4', '6', '7'
                if isTone {
                    if let top = zh.entries(at: child).first {
                        result[String(decoding: path, as: UTF8.self)] = top.logp
                    }
                } else {
                    walk(child, depth: depth + 1)
                }
                path.removeLast()
            }
        }
        walk(Trie.root, depth: 0)
        return result
    }

    /// Spec 051 Behavior 3a: each single Chinese character → its Dachen key readings (tone key
    /// included), most frequent first. Single characters only live on single-syllable keys.
    public func singleCharacterReadings() -> [Character: [String]] {
        var found: [Character: [(keys: String, logp: Float)]] = [:]
        found.reserveCapacity(16_000)
        var path: [UInt8] = []
        func walk(_ node: Int32, depth: Int) {
            guard depth < 4 else { return }
            zh.forEachChild(of: node) { child, byte in
                path.append(byte)
                if byte == 32 || byte == 51 || byte == 52 || byte == 54 || byte == 55 { // ' ', '3', '4', '6', '7'
                    let keys = String(decoding: path, as: UTF8.self)
                    for entry in zh.entries(at: child) where entry.text.unicodeScalars.count == 1 {
                        found[entry.text.first!, default: []].append((keys, entry.logp))
                    }
                } else {
                    walk(child, depth: depth + 1)
                }
                path.removeLast()
            }
        }
        walk(Trie.root, depth: 0)
        return found.mapValues { readings in readings.sorted { $0.logp > $1.logp }.map(\.keys) }
    }

    typealias Field = UnsafeBufferPointer<UInt8>

    /// Single pass: each row yields (key, text, weight); log-probabilities are
    /// normalised by the total weight once all rows are read.
    private static func load(_ url: URL, columns: Int,
                             _ row: ([Field]) -> (key: Field, text: Field, weight: Double?)) throws -> Trie {
        guard let data = try? Data(contentsOf: url) else { throw LexiconError.unreadable(url) }
        var trie = Trie()
        var total = 0.0
        var lines = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            var fields: [Field] = []
            fields.reserveCapacity(columns)
            while start < bytes.count {
                var end = start
                while end < bytes.count, bytes[end] != 10 { end += 1 }
                if end > start {
                    lines += 1
                    fields.removeAll(keepingCapacity: true)
                    var fieldStart = start
                    for i in start...end where i == end || bytes[i] == 9 {
                        fields.append(Field(rebasing: bytes[fieldStart..<i]))
                        fieldStart = i + 1
                    }
                    guard fields.count == columns, !fields[0].isEmpty else { throw LexiconError.malformed(url, line: lines) }
                    let (key, text, weight) = row(fields)
                    guard let weight, weight > 0 else { throw LexiconError.malformed(url, line: lines) }
                    total += weight
                    let entry = Entry(text: String(decoding: text, as: UTF8.self), logp: Float(log(weight)))
                    guard trie.append(key: key, entry: entry) else { throw LexiconError.malformed(url, line: lines) }
                }
                start = end + 1
            }
        }
        if lines == 0 { throw LexiconError.malformed(url, line: 0) }
        trie.finish(logpOffset: -Float(log(total)))
        return trie
    }

    private static func integer(_ field: Field) -> Int? {
        guard !field.isEmpty else { return nil }
        var value = 0
        for byte in field {
            guard (48...57).contains(byte) else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value
    }
}
