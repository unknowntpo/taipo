import Foundation

public enum LexiconError: Error, Equatable {
    case unreadable(URL)
    case malformed(URL, line: Int)
}

/// Immutable bundled dictionaries: Zhuyin key strings → phrases, and English words.
public final class Lexicon: Sendable {
    let zh: LexiconStore
    let en: LexiconStore
    /// Spec 053 MF1: one `singleCharacterReadings()` map per process, shared by every `Decoder`
    /// on this lexicon (iOS builds a new `Decoder` for each keyboard view controller).
    private let readingsCache = CharacterReadingsCache()

    /// Spec 053 MF1: how many times the character-readings map was built (tests only).
    var characterReadingsBuildCount: Int { readingsCache.buildCount }
    /// Whether the lazy character-readings cache is currently resident in memory (tests only).
    var isCharacterReadingsLoaded: Bool { readingsCache.isLoaded }

    /// True when both tables are backed by read-only `mmap` binary files (`zh.tlex` + `en.tlex`).
    public var isMemoryMapped: Bool {
        if case .mmap = zh, case .mmap = en { return true }
        return false
    }

    /// Embedded source TSV SHA-256 hex digest from `zh.tlex` (nil for TSV-parsed lexicons).
    public var zhSourceSHA256Hex: String? {
        if case let .mmap(table) = zh { return table.sourceSHA256Hex }
        return nil
    }

    /// Embedded source TSV SHA-256 hex digest from `en.tlex` (nil for TSV-parsed lexicons).
    public var enSourceSHA256Hex: String? {
        if case let .mmap(table) = en { return table.sourceSHA256Hex }
        return nil
    }

    /// zh rows: `keys<TAB>phrase<TAB>count`, grouped by keys; en rows: `word<TAB>scowlSize`.
    public init(zhURL: URL, enURL: URL) throws {
        zh = .trie(try Lexicon.load(zhURL, columns: 3) { cols in
            (cols[0], cols[1], Lexicon.integer(cols[2]).map { Double($0) + 1 })
        })
        en = .trie(try Lexicon.load(enURL, columns: 2) { cols in
            (cols[0], cols[0], Lexicon.integer(cols[1]).map { Lexicon.weight(scowlSize: Double($0)) })
        })
    }

    /// Loads precompiled read-only memory-mapped binary lexicons (`zh.tlex` + `en.tlex`).
    public init(zhBinaryURL: URL, enBinaryURL: URL) throws {
        zh = .mmap(try MmapLexiconTable(url: zhBinaryURL, expectedKind: .zh))
        en = .mmap(try MmapLexiconTable(url: enBinaryURL, expectedKind: .en))
    }

    /// SCOWL size 35 is the most common tier; each +10 is ~10x rarer.
    static func weight(scowlSize: Double) -> Double { pow(10, (70 - scowlSize) / 10) }

    /// Loads the bundled lexicon, preferring read-only `mmap` binaries (`zh.tlex` + `en.tlex`,
    /// 0% iOS Jetsam `phys_footprint`) with TSV parsing as fallback.
    public static func bundled() throws -> Lexicon {
        if let zhBin = Bundle.module.url(forResource: "zh", withExtension: "tlex"),
           let enBin = Bundle.module.url(forResource: "en", withExtension: "tlex") {
            return try Lexicon(zhBinaryURL: zhBin, enBinaryURL: enBin)
        }
        return try bundledFromTSV()
    }

    /// URLs of the bundled source TSVs (`zh.tsv`, `en.tsv`) inside `TaipoCore`'s resource bundle.
    public static var bundledTSVURLs: (zh: URL, en: URL)? {
        guard let zh = Bundle.module.url(forResource: "zh", withExtension: "tsv"),
              let en = Bundle.module.url(forResource: "en", withExtension: "tsv")
        else { return nil }
        return (zh, en)
    }

    /// Loads the bundled lexicon directly by parsing `zh.tsv` and `en.tsv` (fallback and equivalence tests).
    public static func bundledFromTSV() throws -> Lexicon {
        guard let urls = bundledTSVURLs
        else { throw LexiconError.unreadable(Bundle.module.bundleURL) }
        return try Lexicon(zhURL: urls.zh, enURL: urls.en)
    }

    func containsEnglish(_ word: String) -> Bool {
        en.node(for: word.utf8).map(en.hasEntries) ?? false
    }

    func containsChinese(_ phrase: String, keys: String) -> Bool {
        guard let node = zh.node(for: keys.utf8) else { return false }
        return zh.containsEntry(at: node) { $0.text == phrase }
    }

    /// Lightweight read-only English prefix max-logp index.
    /// Zero heap allocations when backed by `en.tlex` (`mmap` block maxima).
    public struct EnglishPrefixIndex: Sendable {
        public struct PrefixNode: Sendable, Equatable {
            let node: LexiconNode
        }

        private enum Backing: Sendable {
            case trie(Trie, [Float])
            case mmap(MmapLexiconTable)
        }

        private let backing: Backing
        public let maxWordLogp: Float
        public let minWordLogp: Float

        init(store: LexiconStore) {
            switch store {
            case let .trie(trie):
                self.backing = .trie(trie, trie.buildSubtreeMaxLogp())
                var hi: Float = -.infinity
                var lo: Float = .infinity
                for entry in trie.entries {
                    if entry.logp > hi { hi = entry.logp }
                    if entry.logp < lo { lo = entry.logp }
                }
                self.maxWordLogp = hi.isFinite ? hi : 0
                self.minWordLogp = lo.isFinite ? lo : 0
            case let .mmap(table):
                self.backing = .mmap(table)
                self.maxWordLogp = table.maxWordLogp
                self.minWordLogp = table.minWordLogp
            }
        }

        /// Root node representing the empty English prefix.
        public var rootNode: PrefixNode {
            switch backing {
            case .trie: PrefixNode(node: LexiconNode(lo: Trie.root, hi: 0, depth: 0))
            case let .mmap(table): PrefixNode(node: table.rootNode)
            }
        }

        /// Prefix node matching `prefix` (lowercased ASCII), or `nil` if no English word starts with it.
        /// Empty prefix returns `rootNode`.
        public func prefixNode(forPrefix prefix: String) -> PrefixNode? {
            switch backing {
            case let .trie(trie, _):
                guard let n = trie.node(for: prefix.utf8) else { return nil }
                return PrefixNode(node: LexiconNode(lo: n, hi: 0, depth: 0))
            case let .mmap(table):
                guard let n = table.node(for: prefix.utf8) else { return nil }
                return PrefixNode(node: n)
            }
        }

        /// Step from `node` by a single lowercased ASCII byte.
        public func child(of node: PrefixNode, asciiByte byte: UInt8) -> PrefixNode? {
            switch backing {
            case let .trie(trie, _):
                guard let next = trie.child(of: node.node.lo, byte) else { return nil }
                return PrefixNode(node: LexiconNode(lo: next, hi: 0, depth: 0))
            case let .mmap(table):
                guard let next = table.child(of: node.node, byte) else { return nil }
                return PrefixNode(node: next)
            }
        }

        /// Lookup of max word `logp` extending an existing prefix node by one ASCII byte.
        public func maxLogp(extendingNode node: PrefixNode, withASCIIByte byte: UInt8) -> Float? {
            switch backing {
            case let .trie(trie, subtreeMaxLogp):
                guard let next = trie.child(of: node.node.lo, byte) else { return nil }
                let value = subtreeMaxLogp[Int(next)]
                return value.isFinite ? value : nil
            case let .mmap(table):
                guard let next = table.child(of: node.node, byte) else { return nil }
                return table.maxLogp(in: next)
            }
        }

        /// Convenience lookup of max word `logp` for a full prefix string.
        public func maxLogp(forPrefix prefix: String) -> Float? {
            guard !prefix.isEmpty, let node = prefixNode(forPrefix: prefix) else { return nil }
            switch backing {
            case let .trie(_, subtreeMaxLogp):
                let value = subtreeMaxLogp[Int(node.node.lo)]
                return value.isFinite ? value : nil
            case let .mmap(table):
                return table.maxLogp(in: node.node)
            }
        }
    }

    /// Builds a read-only English prefix frequency index over `en` (0 bytes heap for mmap).
    public func makeEnglishPrefixIndex() -> EnglishPrefixIndex {
        EnglishPrefixIndex(store: en)
    }

    /// Extracts all single-syllable Daqian Zhuyin keys (ending in tone `' '`, `'3'`, `'4'`, `'6'`, `'7'`)
    /// together with their highest entry `logp` from `zh`.
    public func singleSyllableZhuyinMaxLogP() -> [String: Float] {
        var result: [String: Float] = [:]
        result.reserveCapacity(1500)
        var path: [UInt8] = []
        path.reserveCapacity(4)

        func walk(_ node: LexiconNode, depth: Int) {
            guard depth < 4 else { return }
            zh.forEachChild(of: node) { child, byte in
                path.append(byte)
                let isTone = byte == 32 || byte == 51 || byte == 52 || byte == 54 || byte == 55 // ' ', '3', '4', '6', '7'
                if isTone {
                    if let top = zh.firstEntry(at: child) {
                        result[String(decoding: path, as: UTF8.self)] = top.logp
                    }
                } else {
                    walk(child, depth: depth + 1)
                }
                path.removeLast()
            }
        }
        walk(zh.root, depth: 0)
        return result
    }

    /// Spec 051 Behavior 3a: each single Chinese character → its Dachen key readings (tone key
    /// included), most frequent first. Single characters only live on single-syllable keys.
    public func singleCharacterReadings() -> [Character: [String]] {
        var found: [Character: [(keys: String, logp: Float)]] = [:]
        found.reserveCapacity(16_000)
        var path: [UInt8] = []
        func walk(_ node: LexiconNode, depth: Int) {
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
        walk(zh.root, depth: 0)
        return found.mapValues { readings in
            readings.sorted {
                if $0.logp != $1.logp { return $0.logp > $1.logp }
                return $0.keys < $1.keys
            }.map(\.keys)
        }
    }

    /// Spec 053 MF1: `singleCharacterReadings()` built on first use and shared by every caller.
    public func sharedCharacterReadings() -> [Character: [String]] {
        readingsCache.value(singleCharacterReadings)
    }

    /// Releases the lazily-built single-character readings map (~1.8 MB dirty heap) on memory warning.
    /// Rebuilt lazily if Segment Edit is reopened later.
    public func releaseCharacterReadingsCache() {
        readingsCache.clear()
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

/// Spec 053 MF1: lock-guarded lazy storage for `Lexicon.sharedCharacterReadings()`.
final class CharacterReadingsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [Character: [String]]?
    private var builds = 0

    var buildCount: Int { lock.withLock { builds } }
    var isLoaded: Bool { lock.withLock { readings != nil } }

    func value(_ build: () -> [Character: [String]]) -> [Character: [String]] {
        lock.withLock {
            if let readings { return readings }
            let built = build()
            builds += 1
            readings = built
            return built
        }
    }

    func clear() {
        lock.withLock {
            readings = nil
        }
    }
}
