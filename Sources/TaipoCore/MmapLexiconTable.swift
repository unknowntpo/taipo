import Foundation

/// Read-only memory-mapped sorted lexicon table (`zh.tlex` / `en.tlex`, format v1).
///
/// Loaded via `Data(contentsOf: url, options: .alwaysMapped)` so all pages stay clean
/// file-backed `external` memory (0% counted toward iOS Jetsam `phys_footprint`).
final class MmapLexiconTable: Sendable {
    enum Kind: UInt16, Sendable {
        case zh = 1
        case en = 2
    }

    static let magic: (UInt8, UInt8, UInt8, UInt8) = (0x54, 0x4C, 0x45, 0x58) // "TLEX"
    static let formatVersion: UInt16 = 1
    static let headerSize = 96
    static let blockSize = 32
    static let zhEntryStride = 10 // utf8Offset: UInt32, utf8Len: UInt16, logp: Float32

    private let data: Data
    let kind: Kind
    let sourceSHA256: Data
    let keyCount: Int
    let entryCount: Int
    private let keyIndexOffset: Int
    private let entryTableOffset: Int
    private let keyArenaOffset: Int
    private let keyArenaBytes: Int
    private let textArenaOffset: Int
    private let textArenaBytes: Int
    private let blockMaxOffset: Int
    private let blockMaxCount: Int
    let minWordLogp: Float
    let maxWordLogp: Float

    var sourceSHA256Hex: String {
        sourceSHA256.map { String(format: "%02x", $0) }.joined()
    }

    init(url: URL, expectedKind: Kind) throws {
        guard let mapped = try? Data(contentsOf: url, options: .alwaysMapped) else {
            throw LexiconError.unreadable(url)
        }
        guard mapped.count >= Self.headerSize else {
            throw LexiconError.malformed(url, line: 0)
        }

        var parsedKind: UInt16 = 0
        var parsedSHA = Data()
        var parsedKeyCount = 0
        var parsedEntryCount = 0
        var parsedKeyIndexOff = 0
        var parsedEntryTableOff = 0
        var parsedKeyArenaOff = 0
        var parsedKeyArenaBytes = 0
        var parsedTextArenaOff = 0
        var parsedTextArenaBytes = 0
        var parsedBlockMaxOff = 0
        var parsedBlockMaxCount = 0
        var parsedMinLogp: Float = 0
        var parsedMaxLogp: Float = 0

        let valid: Bool = mapped.withUnsafeBytes { raw in
            guard raw[0] == Self.magic.0,
                  raw[1] == Self.magic.1,
                  raw[2] == Self.magic.2,
                  raw[3] == Self.magic.3 else { return false }

            let version = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
            guard version == Self.formatVersion else { return false }

            parsedKind = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 6, as: UInt16.self))
            guard parsedKind == expectedKind.rawValue else { return false }

            parsedSHA = Data(raw[8..<40])
            parsedKeyCount = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
            parsedEntryCount = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 44, as: UInt32.self)))
            parsedKeyIndexOff = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 48, as: UInt32.self)))
            parsedEntryTableOff = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 52, as: UInt32.self)))
            parsedKeyArenaOff = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 56, as: UInt32.self)))
            parsedKeyArenaBytes = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 60, as: UInt32.self)))
            parsedTextArenaOff = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 64, as: UInt32.self)))
            parsedTextArenaBytes = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 68, as: UInt32.self)))
            parsedBlockMaxOff = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 72, as: UInt32.self)))
            parsedBlockMaxCount = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 76, as: UInt32.self)))
            let minBits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 80, as: UInt32.self))
            let maxBits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 84, as: UInt32.self))
            parsedMinLogp = Float(bitPattern: minBits)
            parsedMaxLogp = Float(bitPattern: maxBits)

            guard parsedKeyCount > 0, parsedEntryCount > 0 else { return false }
            let size = raw.count
            guard parsedKeyArenaOff <= size, parsedKeyArenaBytes <= size - parsedKeyArenaOff else { return false }
            guard parsedTextArenaOff <= size, parsedTextArenaBytes <= size - parsedTextArenaOff else { return false }

            switch expectedKind {
            case .zh:
                let keyIdxBytes = (parsedKeyCount + 1) * 8
                let entryBytes = parsedEntryCount * Self.zhEntryStride
                guard parsedKeyIndexOff <= size, keyIdxBytes <= size - parsedKeyIndexOff else { return false }
                guard parsedEntryTableOff <= size, entryBytes <= size - parsedEntryTableOff else { return false }
                let sentinelKeyOff = Int(UInt32(littleEndian: raw.loadUnaligned(
                    fromByteOffset: parsedKeyIndexOff + parsedKeyCount * 8, as: UInt32.self)))
                let sentinelEntry = Int(UInt32(littleEndian: raw.loadUnaligned(
                    fromByteOffset: parsedKeyIndexOff + parsedKeyCount * 8 + 4, as: UInt32.self)))
                guard sentinelKeyOff == parsedKeyArenaBytes, sentinelEntry == parsedEntryCount else { return false }
            case .en:
                guard parsedEntryCount == parsedKeyCount else { return false }
                let keyIdxBytes = (parsedKeyCount + 1) * 4
                let entryBytes = parsedKeyCount * 4
                let expectedBlocks = (parsedKeyCount + Self.blockSize - 1) / Self.blockSize
                guard parsedBlockMaxCount == expectedBlocks else { return false }
                let blockBytes = parsedBlockMaxCount * 4
                guard parsedKeyIndexOff <= size, keyIdxBytes <= size - parsedKeyIndexOff else { return false }
                guard parsedEntryTableOff <= size, entryBytes <= size - parsedEntryTableOff else { return false }
                guard parsedBlockMaxOff <= size, blockBytes <= size - parsedBlockMaxOff else { return false }
                let sentinelKeyOff = Int(UInt32(littleEndian: raw.loadUnaligned(
                    fromByteOffset: parsedKeyIndexOff + parsedKeyCount * 4, as: UInt32.self)))
                guard sentinelKeyOff == parsedKeyArenaBytes else { return false }
            }
            return true
        }

        guard valid else { throw LexiconError.malformed(url, line: 0) }

        self.data = mapped
        self.kind = expectedKind
        self.sourceSHA256 = parsedSHA
        self.keyCount = parsedKeyCount
        self.entryCount = parsedEntryCount
        self.keyIndexOffset = parsedKeyIndexOff
        self.entryTableOffset = parsedEntryTableOff
        self.keyArenaOffset = parsedKeyArenaOff
        self.keyArenaBytes = parsedKeyArenaBytes
        self.textArenaOffset = parsedTextArenaOff
        self.textArenaBytes = parsedTextArenaBytes
        self.blockMaxOffset = parsedBlockMaxOff
        self.blockMaxCount = parsedBlockMaxCount
        self.minWordLogp = parsedMinLogp
        self.maxWordLogp = parsedMaxLogp
    }

    var rootNode: LexiconNode {
        LexiconNode(lo: 0, hi: Int32(keyCount), depth: 0)
    }

    // MARK: - Low-level buffer accessors

    @inline(__always)
    private func loadUInt32(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private func loadUInt16(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always)
    private func loadFloat(_ raw: UnsafeRawBufferPointer, at offset: Int) -> Float {
        Float(bitPattern: loadUInt32(raw, at: offset))
    }

    @inline(__always)
    private func keyBounds(_ raw: UnsafeRawBufferPointer, index: Int) -> (start: Int, end: Int) {
        switch kind {
        case .zh:
            let base = keyIndexOffset + index * 8
            let start = Int(loadUInt32(raw, at: base))
            let end = Int(loadUInt32(raw, at: base + 8))
            return (start, end)
        case .en:
            let base = keyIndexOffset + index * 4
            let start = Int(loadUInt32(raw, at: base))
            let end = Int(loadUInt32(raw, at: base + 4))
            return (start, end)
        }
    }

    @inline(__always)
    private func keyLength(_ raw: UnsafeRawBufferPointer, index: Int) -> Int {
        let (start, end) = keyBounds(raw, index: index)
        return end - start
    }

    @inline(__always)
    private func keyByte(_ raw: UnsafeRawBufferPointer, index: Int, depth: Int) -> UInt8 {
        let start: Int
        switch kind {
        case .zh:
            start = Int(loadUInt32(raw, at: keyIndexOffset + index * 8))
        case .en:
            start = Int(loadUInt32(raw, at: keyIndexOffset + index * 4))
        }
        return raw[keyArenaOffset + start + depth]
    }

    @inline(__always)
    private func zhEntryRange(_ raw: UnsafeRawBufferPointer, keyIndex: Int) -> Range<Int> {
        let base = keyIndexOffset + keyIndex * 8
        let start = Int(loadUInt32(raw, at: base + 4))
        let end = Int(loadUInt32(raw, at: base + 12))
        return start..<end
    }

    @inline(__always)
    private func decodeString(_ raw: UnsafeRawBufferPointer, offset: Int, length: Int) -> String {
        let ptr = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return String(decoding: UnsafeBufferPointer(start: ptr, count: length), as: UTF8.self)
    }

    @inline(__always)
    private func readEntry(_ raw: UnsafeRawBufferPointer, keyIndex: Int, entryIndex: Int) -> Entry {
        switch kind {
        case .zh:
            let off = entryTableOffset + entryIndex * Self.zhEntryStride
            let utf8Off = Int(loadUInt32(raw, at: off))
            let utf8Len = Int(loadUInt16(raw, at: off + 4))
            let logp = loadFloat(raw, at: off + 6)
            return Entry(text: decodeString(raw, offset: textArenaOffset + utf8Off, length: utf8Len), logp: logp)
        case .en:
            let (start, end) = keyBounds(raw, index: keyIndex)
            let logp = loadFloat(raw, at: entryTableOffset + keyIndex * 4)
            return Entry(text: decodeString(raw, offset: keyArenaOffset + start, length: end - start), logp: logp)
        }
    }

    // MARK: - Trie-compatible operations (zero heap objects)

    func hasEntries(_ node: LexiconNode) -> Bool {
        let lo = Int(node.lo)
        let hi = Int(node.hi)
        guard lo < hi else { return false }
        return data.withUnsafeBytes { raw in
            keyLength(raw, index: lo) == Int(node.depth)
        }
    }

    func child(of node: LexiconNode, _ byte: UInt8) -> LexiconNode? {
        let depth = Int(node.depth)
        let hi = Int(node.hi)
        return data.withUnsafeBytes { raw in
            var lo = Int(node.lo)
            if lo < hi, keyLength(raw, index: lo) == depth {
                lo += 1
            }
            guard lo < hi else { return nil }

            // Lower bound: first index in lo..<hi where keyByte >= byte.
            var l = lo
            var r = hi
            while l < r {
                let mid = l + ((r - l) >> 1)
                if keyByte(raw, index: mid, depth: depth) < byte {
                    l = mid + 1
                } else {
                    r = mid
                }
            }
            guard l < hi, keyByte(raw, index: l, depth: depth) == byte else { return nil }
            let childLo = l

            // Upper bound: first index in (childLo + 1)..<hi where keyByte > byte.
            l = childLo + 1
            r = hi
            while l < r {
                let mid = l + ((r - l) >> 1)
                if keyByte(raw, index: mid, depth: depth) <= byte {
                    l = mid + 1
                } else {
                    r = mid
                }
            }
            return LexiconNode(lo: Int32(childLo), hi: Int32(l), depth: node.depth + 1)
        }
    }

    func forEachChild(of node: LexiconNode, _ body: (LexiconNode, UInt8) -> Void) {
        let depth = Int(node.depth)
        let hi = Int(node.hi)
        let nextDepth = node.depth + 1
        data.withUnsafeBytes { raw in
            var cur = Int(node.lo)
            if cur < hi, keyLength(raw, index: cur) == depth {
                cur += 1
            }
            while cur < hi {
                let byte = keyByte(raw, index: cur, depth: depth)
                // Galloping (exponential) search for the end of the run sharing `byte`.
                var left = cur
                var step = 1
                var right = cur + 1
                while right < hi, keyByte(raw, index: right, depth: depth) == byte {
                    left = right
                    step <<= 1
                    right = min(cur + step, hi)
                }
                var l = left + 1
                var r = right
                while l < r {
                    let mid = l + ((r - l) >> 1)
                    if keyByte(raw, index: mid, depth: depth) == byte {
                        l = mid + 1
                    } else {
                        r = mid
                    }
                }
                let next = l
                body(LexiconNode(lo: Int32(cur), hi: Int32(next), depth: nextDepth), byte)
                cur = next
            }
        }
    }

    func node(for key: some Sequence<UInt8>) -> LexiconNode? {
        data.withUnsafeBytes { raw in
            var lo = 0
            var hi = keyCount
            var depth = 0
            for byte in key {
                if lo < hi, keyLength(raw, index: lo) == depth {
                    lo += 1
                }
                guard lo < hi else { return nil }
                var l = lo
                var r = hi
                while l < r {
                    let mid = l + ((r - l) >> 1)
                    if keyByte(raw, index: mid, depth: depth) < byte {
                        l = mid + 1
                    } else {
                        r = mid
                    }
                }
                guard l < hi, keyByte(raw, index: l, depth: depth) == byte else { return nil }
                let childLo = l
                l = childLo + 1
                r = hi
                while l < r {
                    let mid = l + ((r - l) >> 1)
                    if keyByte(raw, index: mid, depth: depth) <= byte {
                        l = mid + 1
                    } else {
                        r = mid
                    }
                }
                lo = childLo
                hi = l
                depth += 1
            }
            return LexiconNode(lo: Int32(lo), hi: Int32(hi), depth: Int32(depth))
        }
    }

    func firstEntry(at node: LexiconNode) -> Entry? {
        let lo = Int(node.lo)
        let hi = Int(node.hi)
        guard lo < hi else { return nil }
        return data.withUnsafeBytes { raw in
            guard keyLength(raw, index: lo) == Int(node.depth) else { return nil }
            switch kind {
            case .zh:
                let range = zhEntryRange(raw, keyIndex: lo)
                guard !range.isEmpty else { return nil }
                return readEntry(raw, keyIndex: lo, entryIndex: range.lowerBound)
            case .en:
                return readEntry(raw, keyIndex: lo, entryIndex: lo)
            }
        }
    }

    func entries(at node: LexiconNode) -> [Entry] {
        let lo = Int(node.lo)
        let hi = Int(node.hi)
        guard lo < hi else { return [] }
        return data.withUnsafeBytes { raw in
            guard keyLength(raw, index: lo) == Int(node.depth) else { return [] }
            switch kind {
            case .zh:
                let range = zhEntryRange(raw, keyIndex: lo)
                var out: [Entry] = []
                out.reserveCapacity(range.count)
                for idx in range {
                    out.append(readEntry(raw, keyIndex: lo, entryIndex: idx))
                }
                return out
            case .en:
                return [readEntry(raw, keyIndex: lo, entryIndex: lo)]
            }
        }
    }

    func containsEntry(at node: LexiconNode, where predicate: (Entry) -> Bool) -> Bool {
        let lo = Int(node.lo)
        let hi = Int(node.hi)
        guard lo < hi else { return false }
        return data.withUnsafeBytes { raw in
            guard keyLength(raw, index: lo) == Int(node.depth) else { return false }
            switch kind {
            case .zh:
                let range = zhEntryRange(raw, keyIndex: lo)
                for idx in range {
                    if predicate(readEntry(raw, keyIndex: lo, entryIndex: idx)) { return true }
                }
                return false
            case .en:
                return predicate(readEntry(raw, keyIndex: lo, entryIndex: lo))
            }
        }
    }

    /// Zero-heap range maximum `logp` over `en.tlex` using precomputed 32-entry block maxima.
    func maxLogp(in node: LexiconNode) -> Float? {
        guard kind == .en else { return nil }
        var lo = Int(node.lo)
        let hi = Int(node.hi)
        guard lo < hi else { return nil }
        return data.withUnsafeBytes { raw in
            var best: Float = -.infinity
            let blockMask = Self.blockSize - 1
            // Leading partial block.
            while lo < hi, (lo & blockMask) != 0 {
                let v = loadFloat(raw, at: entryTableOffset + lo * 4)
                if v > best { best = v }
                lo += 1
            }
            // Full 32-word blocks.
            while lo + Self.blockSize <= hi {
                let blockIdx = lo >> 5
                let v = loadFloat(raw, at: blockMaxOffset + blockIdx * 4)
                if v > best { best = v }
                lo += Self.blockSize
            }
            // Trailing partial block.
            while lo < hi {
                let v = loadFloat(raw, at: entryTableOffset + lo * 4)
                if v > best { best = v }
                lo += 1
            }
            return best.isFinite ? best : nil
        }
    }
}
