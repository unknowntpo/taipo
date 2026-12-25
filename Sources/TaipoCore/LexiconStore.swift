import Foundation

/// Uniform node handle for both in-memory `Trie` and read-only `MmapLexiconTable`.
/// For `Trie`, `lo` is the node index (`hi` and `depth` are 0).
/// For `MmapLexiconTable`, `[lo ..< hi)` is the lexicographic key range at prefix byte length `depth`,
/// and when `hasEntries` is true `lo` is the exact key index (strictly increasing in lexicographic order).
struct LexiconNode: Sendable, Equatable {
    let lo: Int32
    let hi: Int32
    let depth: Int32
}

/// Backing store for a language table in `Lexicon` or `Decoder`.
/// Uses `.mmap` for bundled lexicons (0% Jetsam `phys_footprint`) and `.trie` for small in-memory
/// user dictionaries and custom TSV test fixtures.
enum LexiconStore: Sendable {
    case trie(Trie)
    case mmap(MmapLexiconTable)

    @inline(__always)
    var root: LexiconNode {
        switch self {
        case .trie: LexiconNode(lo: Trie.root, hi: 0, depth: 0)
        case let .mmap(table): table.rootNode
        }
    }

    @inline(__always)
    func isRoot(_ node: LexiconNode) -> Bool {
        switch self {
        case .trie: node.lo == Trie.root
        case .mmap: node.depth == 0
        }
    }

    /// Unique, lexicographically-ordered node ID for a node that has entries.
    @inline(__always)
    func entryNodeID(_ node: LexiconNode) -> Int32 {
        node.lo
    }

    @inline(__always)
    func hasEntries(_ node: LexiconNode) -> Bool {
        switch self {
        case let .trie(t): t.hasEntries(node.lo)
        case let .mmap(m): m.hasEntries(node)
        }
    }

    @inline(__always)
    func child(of node: LexiconNode, _ byte: UInt8) -> LexiconNode? {
        switch self {
        case let .trie(t):
            guard let next = t.child(of: node.lo, byte) else { return nil }
            return LexiconNode(lo: next, hi: 0, depth: 0)
        case let .mmap(m):
            return m.child(of: node, byte)
        }
    }

    @inline(__always)
    func forEachChild(of node: LexiconNode, _ body: (LexiconNode, UInt8) -> Void) {
        switch self {
        case let .trie(t):
            t.forEachChild(of: node.lo) { child, byte in
                body(LexiconNode(lo: child, hi: 0, depth: 0), byte)
            }
        case let .mmap(m):
            m.forEachChild(of: node, body)
        }
    }

    @inline(__always)
    func node(for key: some Sequence<UInt8>) -> LexiconNode? {
        switch self {
        case let .trie(t):
            guard let n = t.node(for: key) else { return nil }
            return LexiconNode(lo: n, hi: 0, depth: 0)
        case let .mmap(m):
            return m.node(for: key)
        }
    }

    @inline(__always)
    func firstEntry(at node: LexiconNode) -> Entry? {
        switch self {
        case let .trie(t): t.entries(at: node.lo).first
        case let .mmap(m): m.firstEntry(at: node)
        }
    }

    @inline(__always)
    func entries(at node: LexiconNode) -> [Entry] {
        switch self {
        case let .trie(t): Array(t.entries(at: node.lo))
        case let .mmap(m): m.entries(at: node)
        }
    }

    @inline(__always)
    func containsEntry(at node: LexiconNode, where predicate: (Entry) -> Bool) -> Bool {
        switch self {
        case let .trie(t): t.entries(at: node.lo).contains(where: predicate)
        case let .mmap(m): m.containsEntry(at: node, where: predicate)
        }
    }

    /// The `logp` of a count-0 entry in the Zhuyin lexicon (`-log(totalWeight)`).
    var zeroFrequencyLogp: Float {
        switch self {
        case let .trie(t): t.logpOffset
        case let .mmap(m): m.minWordLogp
        }
    }
}
