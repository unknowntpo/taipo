import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum UserDictionaryError: Error, CustomStringConvertible {
    case readFailed
    case writeFailed(URL, underlying: Error)

    /// Spec 048 SL11 / SL17: never include user words, keys, or context in error descriptions.
    public var description: String {
        switch self {
        case .readFailed:
            return "user dictionary read failed"
        case let .writeFailed(url, _):
            return "user dictionary write failed: \(url.lastPathComponent)"
        }
    }
}

/// Origin of a personal memory entry (Spec 048).
public enum PersonalEntryOrigin: String, Codable, Sendable, Equatable {
    case auto
    case manual
}

/// One context-aware personal memory entry stored in `user.json` v2 (Spec 048).
public struct PersonalEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let keys: String
    /// Normalized preceding context (`""` means global; otherwise 1–2 trailing CJK ideographs only — never ASCII/alphanumeric).
    public let contextPrefix: String
    public let text: String
    public let language: Language
    public let origin: PersonalEntryOrigin
    public var count: Int
    public let createdAt: Date
    public var lastUsedAt: Date
    public var distinctDays: Int
    /// UTC epoch day (`Int(floor(timeIntervalSince1970 / 86_400))`) of `lastUsedAt`.
    public var lastUsedDay: Int

    public init(
        id: UUID = UUID(),
        keys: String,
        contextPrefix: String,
        text: String,
        language: Language,
        origin: PersonalEntryOrigin,
        count: Int = 1,
        createdAt: Date,
        lastUsedAt: Date,
        distinctDays: Int = 1,
        lastUsedDay: Int? = nil
    ) {
        self.id = id
        self.keys = keys
        self.contextPrefix = contextPrefix
        self.text = text
        self.language = language
        self.origin = origin
        self.count = count
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.distinctDays = distinctDays
        self.lastUsedDay = lastUsedDay ?? UserDictionary.utcDay(lastUsedAt)
    }
}

/// A "never learn" tombstone blocking future `.auto` records for `(keys, text)` (Spec 048 SL5).
public struct PersonalTombstone: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let keys: String
    public let text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), keys: String, text: String, createdAt: Date) {
        self.id = id
        self.keys = keys
        self.text = text
        self.createdAt = createdAt
    }
}

/// Result of recording an automatic personal memory entry.
public enum PersonalMemoryRecordResult: Equatable, Sendable {
    case recorded(UUID)
    case blockedByTombstone
}

/// Opcode for ID/opcode-only cross-process sync notifications (Spec 048 SL12 / SL17).
public enum PersonalMemorySyncOpcode: String, Sendable, Equatable {
    case forget
    case forgetWithTombstone
    case removeTombstone
    case addManual
    case restoreEntry
    case clearAuto
    case resetAll
}

/// Privacy-safe cross-process sync payload carrying ONLY opcode and UUIDs — never user text, keys, or context.
public struct PersonalMemorySyncEvent: Equatable, Sendable {
    public let opcode: PersonalMemorySyncOpcode
    public let entryID: UUID?
    public let tombstoneID: UUID?

    public init(opcode: PersonalMemorySyncOpcode, entryID: UUID? = nil, tombstoneID: UUID? = nil) {
        self.opcode = opcode
        self.entryID = entryID
        self.tombstoneID = tombstoneID
    }

    public var userInfo: [String: String] {
        var dict: [String: String] = ["op": opcode.rawValue]
        if let entryID { dict["entryID"] = entryID.uuidString }
        if let tombstoneID { dict["tombstoneID"] = tombstoneID.uuidString }
        return dict
    }

    public static func from(userInfo: [AnyHashable: Any]?) -> PersonalMemorySyncEvent? {
        guard let rawOp = userInfo?["op"] as? String,
              let opcode = PersonalMemorySyncOpcode(rawValue: rawOp) else { return nil }
        let entryID = (userInfo?["entryID"] as? String).flatMap(UUID.init(uuidString:))
        let tombstoneID = (userInfo?["tombstoneID"] as? String).flatMap(UUID.init(uuidString:))
        return PersonalMemorySyncEvent(opcode: opcode, entryID: entryID, tombstoneID: tombstoneID)
    }
}

/// Personal memory store persisted as JSON (`version: 2`) at a caller-chosen path (Spec 001, 010, 048).
public struct UserDictionary {
    public static let schemaVersion = 2
    public static let defaultHalfLifeSeconds: TimeInterval = 14.0 * 86_400.0
    public static let activeThreshold: Double = 0.25
    public static let maxAutoEntries = 2_000
    public static let maxTombstones = 500
    public static let singleSyllableGlobalMinCount = 3
    public static let singleSyllableGlobalMinDays = 2

    public struct Word: Codable, Equatable, Sendable {
        public let text: String
        public let language: Language
        public let keys: String
        public var origin: PersonalEntryOrigin
        public var lastUsedAt: Date?

        public init(
            text: String,
            language: Language,
            keys: String,
            origin: PersonalEntryOrigin = .auto,
            lastUsedAt: Date? = nil
        ) {
            self.text = text
            self.language = language
            self.keys = keys
            self.origin = origin
            self.lastUsedAt = lastUsedAt
        }

        enum CodingKeys: String, CodingKey {
            case text, language, keys, origin, lastUsedAt
        }

        public init(from decoder: Swift.Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decode(String.self, forKey: .text)
            language = try c.decode(Language.self, forKey: .language)
            keys = try c.decode(String.self, forKey: .keys)
            origin = try c.decodeIfPresent(PersonalEntryOrigin.self, forKey: .origin) ?? .auto
            lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        }
    }

    private struct VersionEnvelope: Decodable {
        let version: Int
    }

    private struct FileV1: Decodable {
        let version: Int
        let choices: [String: String]
        let words: [WordV1]

        struct WordV1: Decodable {
            let text: String
            let language: Language
            let keys: String
        }
    }

    private struct FileV2: Codable {
        var version: Int = UserDictionary.schemaVersion
        var entries: [PersonalEntry] = []
        var tombstones: [PersonalTombstone] = []
        var words: [Word] = []
    }

    private struct TombstoneKey: Hashable {
        let keys: String
        let text: String
    }

    public let url: URL
    private let now: () -> Date
    private struct PendingLearning {
        let keys: String
        let text: String
        let precedingText: String
        let language: Language
        let newWord: Word?
        let date: Date
    }

    private var pendingLearning: [PendingLearning] = []
    // The disk snapshot before the first unsaved operation, or after the last successful read.
    private var pendingBase: FileV2?

    private var file = FileV2()
    private var entriesByKeys: [String: [Int]] = [:]
    private var tombstoneKeySet: Set<TombstoneKey> = []
    public private(set) var diagnostics: [String] = []

    public var words: [Word] { file.words }

    /// O(1) check whether any personal entries exist (fast-path skip when empty).
    public var hasEntries: Bool { !file.entries.isEmpty }

    /// True when the dictionary contains manual entries, manual words, or tombstones that Spec 010 clear must preserve.
    public var hasPreservedData: Bool {
        file.entries.contains { $0.origin == .manual }
            || file.words.contains { $0.origin == .manual }
            || !file.tombstones.isEmpty
    }

    public var autoEntryCount: Int {
        file.entries.reduce(0) { $0 + ($1.origin == .auto ? 1 : 0) }
    }

    public init(url: URL, now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
        loadFromDisk()
    }

    // MARK: - Helpers

    public static func utcDay(_ date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / 86_400.0))
    }

    public static func inferLanguage(of text: String) -> Language {
        text.unicodeScalars.allSatisfy(\.isASCII) ? .en : .zh
    }

    public static func isSingleSyllableZh(keys: String, text: String, language: Language) -> Bool {
        language == .zh && text.count == 1
    }

    public static func effectiveWeight(
        count: Int,
        lastUsedAt: Date,
        now: Date,
        halfLifeSeconds: TimeInterval = defaultHalfLifeSeconds
    ) -> Double {
        let age = max(0, now.timeIntervalSince(lastUsedAt))
        return Double(count) * pow(0.5, age / halfLifeSeconds)
    }

    public func effectiveWeight(of entry: PersonalEntry, at date: Date? = nil) -> Double {
        if entry.origin == .manual { return .infinity }
        return Self.effectiveWeight(count: entry.count, lastUsedAt: entry.lastUsedAt, now: date ?? now())
    }

    /// Pure-Swift SHA-256 (FIPS 180-4) used for deterministic v1→v2 migration UUIDs without platform imports.
    private static func sha256(_ message: [UInt8]) -> [UInt8] {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        var bytes = message
        let bitLen = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLen >> shift) & 0xFF))
        }
        @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(bytes[j]) << 24) | (UInt32(bytes[j + 1]) << 16) | (UInt32(bytes[j + 2]) << 8) | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in h {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    /// Deterministic RFC 4122 v5-shaped UUID derived from `(kind, keys, text)` for v1→v2 migration (Spec 048 B1).
    /// Reloading an un-migrated v1 `user.json` yields byte-identical UUIDs across loads and processes.
    public static func deterministicMigrationUUID(kind: String, keys: String, text: String) -> UUID {
        let digest = sha256(Array("taipo.userdict.v1:\(kind)\0\(keys)\0\(text)".utf8))
        var b = Array(digest.prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        ))
    }

    private static func isCJKIdeographScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2A6DF,
             0x2A700...0x2B73F,
             0x2B740...0x2B81F,
             0x2B820...0x2CEAF,
             0x2CEB0...0x2EE5F,
             0x2F800...0x2FA1F,
             0x30000...0x323AF:
            return true
        default:
            return false
        }
    }

    private static func isCJKIdeograph(_ c: Character) -> Bool {
        guard let first = c.unicodeScalars.first, isCJKIdeographScalar(first) else { return false }
        return c.unicodeScalars.dropFirst().allSatisfy {
            (0xFE00...0xFE0F).contains($0.value) || (0xE0100...0xE01EF).contains($0.value)
        }
    }

    /// Normalizes preceding text into `(ctx2, ctx1)` CJK-only context keys (Spec 048 Behavior 2, N1).
    /// - Only extracts the last 1–2 trailing CJK ideographs immediately before the cursor.
    /// - If the immediately preceding character is ASCII/alphanumeric, punctuation, symbol, or whitespace
    ///   (anything non-CJK), returns `("", "")` so usernames, OTPs, or tokens are never persisted.
    public static func normalizeContext(_ precedingText: String) -> (ctx2: String, ctx1: String) {
        guard let lastIdx = precedingText.indices.last else { return ("", "") }
        let lastChar = precedingText[lastIdx]
        guard isCJKIdeograph(lastChar) else { return ("", "") }
        var chars: [Character] = [lastChar]
        if lastIdx > precedingText.startIndex {
            let prevIdx = precedingText.index(before: lastIdx)
            let prevChar = precedingText[prevIdx]
            if isCJKIdeograph(prevChar) {
                chars.append(prevChar)
            }
        }
        if chars.count == 2 {
            return (String([chars[1], chars[0]]), String(chars[0]))
        }
        return ("", String(chars[0]))
    }

    /// Extracts the normalized CJK-only `contextPrefix` stored on `PersonalEntry` (`""` when non-CJK or empty).
    public static func extractContextPrefix(_ precedingText: String) -> String {
        let (ctx2, ctx1) = normalizeContext(precedingText)
        return !ctx2.isEmpty ? ctx2 : ctx1
    }

    // MARK: - Lookup

    /// Returns the highest-priority active entry for `(keys, precedingText)` (Spec 048 Behavior 2).
    public func bestMatch(keys: String, precedingText: String = "") -> PersonalEntry? {
        guard let indices = entriesByKeys[keys], !indices.isEmpty else { return nil }
        let current = now()
        var active: [(entry: PersonalEntry, weight: Double)] = []
        active.reserveCapacity(indices.count)
        for idx in indices {
            let entry = file.entries[idx]
            // Spec 048 B4: belt-and-suspenders — lookup never returns a tombstoned `.auto` entry
            // (`.manual` whitelist overrides tombstones).
            if entry.origin == .auto && tombstoneKeySet.contains(TombstoneKey(keys: entry.keys, text: entry.text)) {
                continue
            }
            let w = effectiveWeight(of: entry, at: current)
            if entry.origin == .manual || w >= Self.activeThreshold {
                active.append((entry, w))
            }
        }
        guard !active.isEmpty else { return nil }

        let (ctx2, ctx1) = Self.normalizeContext(precedingText)

        func pickBest(_ items: [(entry: PersonalEntry, weight: Double)]) -> PersonalEntry? {
            items.max { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight < rhs.weight }
                if lhs.entry.lastUsedAt != rhs.entry.lastUsedAt { return lhs.entry.lastUsedAt < rhs.entry.lastUsedAt }
                return lhs.entry.id.uuidString < rhs.entry.id.uuidString
            }?.entry
        }

        // Tier 1: Manual context matches (ctx2 > exact ctx1 > 2-char suffix matching ctx1).
        if !ctx2.isEmpty,
           let hit = pickBest(active.filter { $0.entry.origin == .manual && $0.entry.contextPrefix == ctx2 }) {
            return hit
        }
        if !ctx1.isEmpty {
            if let hit = pickBest(active.filter { $0.entry.origin == .manual && $0.entry.contextPrefix == ctx1 }) {
                return hit
            }
            if let hit = pickBest(active.filter {
                $0.entry.origin == .manual && $0.entry.contextPrefix.count == 2 && $0.entry.contextPrefix.hasSuffix(ctx1)
            }) {
                return hit
            }
        }

        // Tier 2: Auto context matches (ctx2 > exact ctx1 > 2-char suffix matching ctx1).
        if !ctx2.isEmpty,
           let hit = pickBest(active.filter { $0.entry.origin == .auto && $0.entry.contextPrefix == ctx2 }) {
            return hit
        }
        if !ctx1.isEmpty {
            if let hit = pickBest(active.filter { $0.entry.origin == .auto && $0.entry.contextPrefix == ctx1 }) {
                return hit
            }
            if let hit = pickBest(active.filter {
                $0.entry.origin == .auto && $0.entry.contextPrefix.count == 2 && $0.entry.contextPrefix.hasSuffix(ctx1)
            }) {
                return hit
            }
        }

        // Tier 3a: Manual global fallback.
        if let hit = pickBest(active.filter { $0.entry.origin == .manual && $0.entry.contextPrefix.isEmpty }) {
            return hit
        }

        // Tier 3b: Auto global fallback (OD-2=A).
        let autoActive = active.filter { $0.entry.origin == .auto }
        guard !autoActive.isEmpty else { return nil }

        // Multi-syllable or English entries qualify for global fallback on count == 1.
        let nonSingle = autoActive.filter { !Self.isSingleSyllableZh(keys: $0.entry.keys, text: $0.entry.text, language: $0.entry.language) }
        if !nonSingle.isEmpty {
            let explicitGlobal = nonSingle.filter { $0.entry.contextPrefix.isEmpty }
            if let hit = pickBest(explicitGlobal.isEmpty ? nonSingle : explicitGlobal) {
                return hit
            }
        }

        // Single-syllable Chinese auto entries promote to global fallback only when count >= 3 && distinctDays >= 2.
        let singleZh = autoActive.filter { Self.isSingleSyllableZh(keys: $0.entry.keys, text: $0.entry.text, language: $0.entry.language) }
        guard !singleZh.isEmpty else { return nil }

        var byText: [String: [(entry: PersonalEntry, weight: Double)]] = [:]
        for item in singleZh {
            byText[item.entry.text, default: []].append(item)
        }
        var promoted: [(entry: PersonalEntry, weight: Double)] = []
        for (_, group) in byText {
            let totalCount = group.reduce(0) { $0 + $1.entry.count }
            let maxRecordedDays = group.map(\.entry.distinctDays).max() ?? 0
            let distinctLastDays = Set(group.map(\.entry.lastUsedDay)).count
            let totalDays = max(maxRecordedDays, distinctLastDays)
            guard totalCount >= Self.singleSyllableGlobalMinCount,
                  totalDays >= Self.singleSyllableGlobalMinDays,
                  let rep = pickBest(group) else { continue }
            let totalWeight = group.reduce(0.0) { $0 + $1.weight }
            promoted.append((rep, totalWeight))
        }
        return pickBest(promoted)
    }

    // MARK: - Mutations

    /// Records an automatic user selection. Updates memory first so the choice applies even when saving fails (SL11).
    @discardableResult
    public mutating func record(
        keys: String,
        text: String,
        precedingText: String = "",
        language: Language? = nil,
        newWord: Word? = nil,
        persist: Bool = true
    ) throws -> PersonalMemoryRecordResult {
        try record(keys: keys, text: text, precedingText: precedingText, language: language,
                   newWord: newWord, persist: persist, at: now())
    }

    private mutating func record(
        keys: String, text: String, precedingText: String, language: Language?,
        newWord: Word?, persist: Bool, at current: Date
    ) throws -> PersonalMemoryRecordResult {
        if tombstoneKeySet.contains(TombstoneKey(keys: keys, text: text)) {
            return .blockedByTombstone
        }
        let day = Self.utcDay(current)
        let ctx = Self.extractContextPrefix(precedingText)
        let lang = language ?? Self.inferLanguage(of: text)

        let entryID: UUID
        var addedNewEntry = false
        if let idx = entriesByKeys[keys]?.first(where: {
            let e = file.entries[$0]
            return e.origin == .auto && e.contextPrefix == ctx && e.text == text
        }) {
            file.entries[idx].count += 1
            if day > file.entries[idx].lastUsedDay {
                file.entries[idx].distinctDays += 1
                file.entries[idx].lastUsedDay = day
            }
            file.entries[idx].lastUsedAt = current
            entryID = file.entries[idx].id
        } else {
            let entry = PersonalEntry(
                keys: keys,
                contextPrefix: ctx,
                text: text,
                language: lang,
                origin: .auto,
                count: 1,
                createdAt: current,
                lastUsedAt: current,
                distinctDays: 1,
                lastUsedDay: day
            )
            let newIdx = file.entries.count
            file.entries.append(entry)
            entriesByKeys[keys, default: []].append(newIdx)
            entryID = entry.id
            addedNewEntry = true
        }

        if let newWord {
            upsertWord(Word(text: newWord.text, language: newWord.language, keys: newWord.keys, origin: .auto, lastUsedAt: current))
        }

        if addedNewEntry && prune(at: current) {
            rebuildIndexes()
        }

        if persist {
            try saveToDisk()
        }
        return .recorded(entryID)
    }

    /// Adds or updates a manual entry that never decays and is never auto-evicted (SL3, SL4).
    @discardableResult
    public mutating func addManualEntry(
        keys: String,
        contextPrefix: String = "",
        text: String,
        language: Language,
        newWord: Word? = nil,
        persist: Bool = true
    ) throws -> PersonalEntry {
        let current = now()
        let day = Self.utcDay(current)
        let ctx = contextPrefix.isEmpty ? "" : Self.extractContextPrefix(contextPrefix)

        let result: PersonalEntry
        if let idx = file.entries.firstIndex(where: {
            $0.origin == .manual && $0.keys == keys && $0.contextPrefix == ctx && $0.text == text
        }) {
            file.entries[idx].count += 1
            if day > file.entries[idx].lastUsedDay {
                file.entries[idx].distinctDays += 1
                file.entries[idx].lastUsedDay = day
            }
            file.entries[idx].lastUsedAt = current
            result = file.entries[idx]
        } else {
            let entry = PersonalEntry(
                keys: keys,
                contextPrefix: ctx,
                text: text,
                language: language,
                origin: .manual,
                count: 1,
                createdAt: current,
                lastUsedAt: current,
                distinctDays: 1,
                lastUsedDay: day
            )
            file.entries.append(entry)
            result = entry
        }

        if let newWord {
            upsertWord(Word(text: newWord.text, language: newWord.language, keys: newWord.keys, origin: .manual, lastUsedAt: current))
        }

        rebuildIndexes()
        if persist {
            try saveToDisk()
        }
        return result
    }

    /// Removes a single entry by ID and optionally adds a "never learn" tombstone (SL5).
    /// When `addTombstone` is true, also purges ALL `.auto` entries sharing `(keys, text)` across every
    /// `contextPrefix` while keeping any `.manual` entry untouched (Spec 048 B4).
    @discardableResult
    public mutating func forget(
        entryID: UUID,
        addTombstone: Bool = false,
        tombstoneID: UUID? = nil,
        persist: Bool = true
    ) throws -> Bool {
        guard let idx = file.entries.firstIndex(where: { $0.id == entryID }) else { return false }
        let removed = file.entries.remove(at: idx)
        let current = now()

        if addTombstone {
            addOrUpdateTombstone(id: tombstoneID ?? UUID(), keys: removed.keys, text: removed.text, createdAt: current)
            file.entries.removeAll { $0.origin == .auto && $0.keys == removed.keys && $0.text == removed.text }
        }

        // Remove orphaned auto words no longer backed by any entry (or blocked by tombstone).
        if addTombstone || !file.entries.contains(where: { $0.keys == removed.keys && $0.text == removed.text }) {
            file.words.removeAll { $0.origin == .auto && $0.keys == removed.keys && $0.text == removed.text }
        }

        rebuildIndexes()
        if persist {
            try saveToDisk()
        }
        return true
    }

    /// Removes a tombstone by ID, restoring future automatic learning for `(keys, text)` (SL5).
    @discardableResult
    public mutating func removeTombstone(id: UUID, persist: Bool = true) throws -> Bool {
        guard let idx = file.tombstones.firstIndex(where: { $0.id == id }) else { return false }
        file.tombstones.remove(at: idx)
        rebuildIndexes()
        if persist {
            try saveToDisk()
        }
        return true
    }

    /// Spec 010 / Spec 048 OD-3: clears all `.auto` entries and words while preserving `.manual` entries and tombstones.
    public mutating func clearAutoEntries(persist: Bool = true) throws {
        file.entries.removeAll { $0.origin == .auto }
        file.words.removeAll { $0.origin == .auto }
        rebuildIndexes()
        if persist {
            try saveToDisk()
        }
    }

    /// Secondary reset action: clears ALL entries (auto + manual), words, and tombstones (SL15).
    public mutating func resetAll(persist: Bool = false) throws {
        file = FileV2()
        rebuildIndexes()
        if persist {
            try saveToDisk()
        }
    }

    private static func sortEntries(_ entries: [PersonalEntry]) -> [PersonalEntry] {
        entries.sorted { lhs, rhs in
            if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sortTombstones(_ tombstones: [PersonalTombstone]) -> [PersonalTombstone] {
        tombstones.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func listEntries() -> [PersonalEntry] {
        Self.sortEntries(file.entries)
    }

    public func listTombstones() -> [PersonalTombstone] {
        Self.sortTombstones(file.tombstones)
    }

    /// Applies an ID/opcode-only cross-process sync event so stale in-memory state cannot resurrect deleted entries (SL12).
    public mutating func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool = true) throws {
        switch event.opcode {
        case .forget:
            if let entryID = event.entryID, file.entries.contains(where: { $0.id == entryID }) {
                _ = try forget(entryID: entryID, addTombstone: false, persist: persist)
            } else {
                loadFromDisk()
            }
        case .forgetWithTombstone:
            if let entryID = event.entryID, file.entries.contains(where: { $0.id == entryID }) {
                _ = try forget(entryID: entryID, addTombstone: true, tombstoneID: event.tombstoneID, persist: persist)
            } else if let tombstoneID = event.tombstoneID,
                      let diskFile = try? Self.decodeFile(at: url, now: now),
                      let diskTombstone = diskFile.tombstones.first(where: { $0.id == tombstoneID }) {
                addOrUpdateTombstone(
                    id: diskTombstone.id,
                    keys: diskTombstone.keys,
                    text: diskTombstone.text,
                    createdAt: diskTombstone.createdAt
                )
                file.entries.removeAll { $0.origin == .auto && $0.keys == diskTombstone.keys && $0.text == diskTombstone.text }
                file.words.removeAll { $0.origin == .auto && $0.keys == diskTombstone.keys && $0.text == diskTombstone.text }
                rebuildIndexes()
                if persist { try saveToDisk() }
            } else {
                loadFromDisk()
            }
        case .removeTombstone:
            if let tombstoneID = event.tombstoneID, file.tombstones.contains(where: { $0.id == tombstoneID }) {
                _ = try removeTombstone(id: tombstoneID, persist: persist)
            } else {
                loadFromDisk()
            }
        case .addManual:
            if let entryID = event.entryID, let diskFile = try? Self.decodeFile(at: url, now: now) {
                if let manual = diskFile.entries.first(where: { $0.id == entryID }),
                   !file.entries.contains(where: { $0.id == entryID }) {
                    file.entries.append(manual)
                    for w in diskFile.words where w.origin == .manual && w.keys == manual.keys && w.text == manual.text {
                        upsertWord(w)
                    }
                    rebuildIndexes()
                    if persist { try saveToDisk() }
                }
            } else {
                loadFromDisk()
            }
        case .restoreEntry:
            try refreshFromDisk()
        case .clearAuto:
            try clearAutoEntries(persist: persist && hasPreservedData)
        case .resetAll:
            try resetAll(persist: false)
        }
    }

    // MARK: - Internal helpers & persistence

    private mutating func upsertWord(_ word: Word) {
        if let idx = file.words.firstIndex(where: { $0.keys == word.keys && $0.text == word.text && $0.language == word.language }) {
            if word.origin == .manual {
                file.words[idx].origin = .manual
            }
            file.words[idx].lastUsedAt = word.lastUsedAt
        } else {
            file.words.append(word)
        }
    }

    private mutating func addOrUpdateTombstone(id: UUID, keys: String, text: String, createdAt: Date) {
        file.tombstones.removeAll { $0.keys == keys && $0.text == text }
        file.tombstones.append(PersonalTombstone(id: id, keys: keys, text: text, createdAt: createdAt))
        if file.tombstones.count > Self.maxTombstones {
            file.tombstones.sort { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            file.tombstones.removeFirst(file.tombstones.count - Self.maxTombstones)
        }
    }

    @discardableResult
    private mutating func prune(at current: Date) -> Bool {
        let manualEntries = file.entries.filter { $0.origin == .manual }
        var autoEntries = file.entries.filter { $0.origin == .auto }
        guard autoEntries.count > Self.maxAutoEntries else { return false }

        // First evict expired auto entries below activeThreshold.
        let activeAuto = autoEntries.filter { effectiveWeight(of: $0, at: current) >= Self.activeThreshold }
        if activeAuto.count <= Self.maxAutoEntries {
            autoEntries = activeAuto
        } else {
            // Sort by lowest effectiveWeight, then oldest lastUsedAt, and drop excess.
            var weighted = activeAuto.map { ($0, effectiveWeight(of: $0, at: current)) }
            weighted.sort { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                if lhs.0.lastUsedAt != rhs.0.lastUsedAt { return lhs.0.lastUsedAt < rhs.0.lastUsedAt }
                return lhs.0.id.uuidString < rhs.0.id.uuidString
            }
            weighted.removeFirst(weighted.count - Self.maxAutoEntries)
            autoEntries = weighted.map(\.0)
        }

        file.entries = manualEntries + autoEntries

        // Clean up auto words whose backing entries were evicted.
        let survivingKeys = Set(file.entries.map { TombstoneKey(keys: $0.keys, text: $0.text) })
        file.words.removeAll { $0.origin == .auto && !survivingKeys.contains(TombstoneKey(keys: $0.keys, text: $0.text)) }
        return true
    }

    private mutating func rebuildIndexes() {
        entriesByKeys.removeAll(keepingCapacity: true)
        for (i, entry) in file.entries.enumerated() {
            entriesByKeys[entry.keys, default: []].append(i)
        }
        tombstoneKeySet = Set(file.tombstones.map { TombstoneKey(keys: $0.keys, text: $0.text) })
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public struct Snapshot: Equatable, Sendable {
        public let entries: [PersonalEntry]
        public let tombstones: [PersonalTombstone]
        public let entryCount: Int
        public let autoCount: Int
    }

    public enum EditError: Error {
        case conflict
        /// An old copy the user was not told about appeared; nothing was removed (Spec 010 Behavior 6).
        case unlistedOldCopies
    }

    /// Retains only the affected records, including sibling auto entries removed by a tombstone.
    public struct Undo: Sendable {
        public let entry: PersonalEntry
        public let stoppedLearning: Bool
        fileprivate let entriesBefore: [PersonalEntry]
        fileprivate let entriesAfter: [PersonalEntry]
        fileprivate let wordsBefore: [Word]
        fileprivate let wordsAfter: [Word]
        fileprivate let tombstonesBefore: [PersonalTombstone]
        fileprivate let tombstonesAfter: [PersonalTombstone]
    }

    public static func snapshot(at url: URL) throws -> Snapshot {
        let file = try readFile(at: url) ?? FileV2()
        let entryKeys = Set(file.entries.map { TombstoneKey(keys: $0.keys, text: $0.text) })
        let extraWords = file.words.filter { !entryKeys.contains(TombstoneKey(keys: $0.keys, text: $0.text)) }
        return Snapshot(entries: sortEntries(file.entries), tombstones: sortTombstones(file.tombstones),
                        entryCount: file.entries.count + extraWords.count,
                        autoCount: file.entries.filter { $0.origin == .auto }.count
                            + extraWords.filter { $0.origin == .auto }.count)
    }

    private static func readFile(at url: URL, now: () -> Date = Date.init) throws -> FileV2? {
        do {
            // V1 has no timestamps. Use the file timestamp so a read and the following edit
            // identify the same migrated record even when they occur seconds apart.
            return try decodeFile(at: url, now: {
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now()
            })
        } catch let error as NSError where
            (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)) {
            return nil
        } catch {
            throw UserDictionaryError.readFailed
        }
    }

    public mutating func refreshFromDisk(discardingPending: Bool = false) throws {
        if discardingPending {
            pendingLearning.removeAll()
            pendingBase = nil
        }
        let latest = try Self.readFile(at: url, now: now)
        file = latest ?? FileV2()
        rebuildIndexes()
        guard let base = pendingBase else { return }

        // A missing file after a nonempty snapshot can be a reset. Do not resurrect it.
        if latest == nil && (!base.entries.isEmpty || !base.words.isEmpty || !base.tombstones.isEmpty) {
            pendingLearning.removeAll()
        } else {
            let disk = file
            pendingLearning = pendingLearning.filter { learning in
                let matchesEntry = { (entry: PersonalEntry) in entry.keys == learning.keys && entry.text == learning.text }
                let matchesTombstone = { (item: PersonalTombstone) in item.keys == learning.keys && item.text == learning.text }
                let matchesWord = { (word: Word) in
                    word.text == learning.text && (word.keys == learning.keys || word.keys == learning.newWord?.keys)
                }
                return Self.sortEntries(base.entries.filter(matchesEntry)) == Self.sortEntries(disk.entries.filter(matchesEntry))
                    && base.tombstones.filter(matchesTombstone) == disk.tombstones.filter(matchesTombstone)
                    && base.words.filter(matchesWord) == disk.words.filter(matchesWord)
            }
        }
        pendingBase = pendingLearning.isEmpty ? nil : file
        for learning in pendingLearning {
            _ = try applyLearning(learning)
        }
    }

    /// Lock the parent directory, whose inode survives atomic replacement and moving the JSON to Trash.
    /// Not reentrant: a second call for the same folder inside `body` waits for the first and times out.
    /// `onBusy` runs each time the lock turns out to be held (tests wait for it).
    static func withDiskLock<T>(at url: URL, timeout: Duration = .milliseconds(120), onBusy: () -> Void = {},
                                _ body: () throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        let deadline = ContinuousClock.now + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EINTR else {
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            onBusy()
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return try body()
    }

    /// Preserve session learning across storage errors and replay only against unchanged related records.
    @discardableResult
    public mutating func recordOnDisk(
        keys: String, text: String, precedingText: String, language: Language, newWord: Word?
    ) throws -> PersonalMemoryRecordResult {
        let url = self.url
        let learning = PendingLearning(keys: keys, text: text, precedingText: precedingText,
                                       language: language, newWord: newWord, date: now())
        var appliedLearning = false
        do {
            return try Self.withDiskLock(at: url) {
                try refreshFromDisk()
                let result = try queueLearning(learning)
                appliedLearning = true
                if !pendingLearning.isEmpty {
                    try saveToDisk()
                    pendingLearning.removeAll()
                    pendingBase = nil
                }
                return result
            }
        } catch {
            if !appliedLearning {
                _ = try queueLearning(learning)
            }
            if let error = error as? UserDictionaryError { throw error }
            throw UserDictionaryError.writeFailed(url, underlying: error)
        }
    }

    private mutating func queueLearning(_ learning: PendingLearning) throws -> PersonalMemoryRecordResult {
        let base = pendingBase ?? file
        let result = try applyLearning(learning)
        if case .recorded = result {
            pendingBase = base
            pendingLearning.append(learning)
        }
        return result
    }

    private mutating func applyLearning(_ learning: PendingLearning) throws -> PersonalMemoryRecordResult {
        try record(keys: learning.keys, text: learning.text, precedingText: learning.precedingText,
                   language: learning.language, newWord: learning.newWord, persist: false, at: learning.date)
    }

    private init(editing url: URL, file: FileV2) {
        self.url = url
        // Match the seconds-since-1970 encoding before comparing the saved tombstone on undo.
        self.now = { Date(timeIntervalSince1970: Date().timeIntervalSince1970) }
        self.file = file
        rebuildIndexes()
    }

    private static func edit<T>(at url: URL, memory: PersonalMemoryProvider, _ body: (inout UserDictionary) throws -> T) throws -> T {
        try withDiskLock(at: url) {
            guard let file = try readFile(at: url) else { throw EditError.conflict }
            var dictionary = UserDictionary(editing: url, file: file)
            let result = try body(&dictionary)
            // Undo edits use the directory lock shared with Rust and preserve its first-write backup.
            if memory.isRustEnabled() { try GuardedPersonalMemoryStore.backUpLocked(url) }
            try dictionary.saveToDisk()
            return result
        }
    }

    public static func forgetForSettings(
        _ entry: PersonalEntry, addTombstone: Bool, tombstoneID: UUID?, at url: URL, memory: PersonalMemoryProvider = .swift
    ) throws -> Undo {
        try edit(at: url, memory: memory) { dictionary in
            let before = dictionary.file
            guard before.entries.contains(entry) else { throw EditError.conflict }
            try dictionary.forget(entryID: entry.id, addTombstone: addTombstone,
                                  tombstoneID: tombstoneID, persist: false)
            let after = dictionary.file
            return Undo(entry: entry, stoppedLearning: addTombstone,
                        entriesBefore: before.entries.filter { $0.keys == entry.keys && $0.text == entry.text },
                        entriesAfter: after.entries.filter { $0.keys == entry.keys && $0.text == entry.text },
                        wordsBefore: before.words.filter { $0.keys == entry.keys && $0.text == entry.text },
                        wordsAfter: after.words.filter { $0.keys == entry.keys && $0.text == entry.text },
                        tombstonesBefore: before.tombstones.filter {
                            ($0.keys == entry.keys && $0.text == entry.text) || !after.tombstones.contains($0)
                        },
                        tombstonesAfter: after.tombstones.filter { $0.keys == entry.keys && $0.text == entry.text })
        }
    }

    public static func restore(_ undo: Undo, at url: URL, memory: PersonalMemoryProvider = .swift) throws {
        try edit(at: url, memory: memory) { dictionary in
            let entry = undo.entry
            let file = dictionary.file
            let relatedEntries = file.entries.filter { $0.keys == entry.keys && $0.text == entry.text }
            let relatedWords = file.words.filter { $0.keys == entry.keys && $0.text == entry.text }
            let relatedTombstones = file.tombstones.filter { tombstone in
                (tombstone.keys == entry.keys && tombstone.text == entry.text)
                    || undo.tombstonesBefore.contains { $0.id == tombstone.id
                        || ($0.keys == tombstone.keys && $0.text == tombstone.text) }
            }
            let restoredIDs = Set(undo.entriesBefore.map(\.id))
            let retainedIDs = Set(undo.entriesAfter.map(\.id))
            guard sortEntries(relatedEntries) == sortEntries(undo.entriesAfter),
                  relatedWords == undo.wordsAfter,
                  sortTombstones(relatedTombstones) == sortTombstones(undo.tombstonesAfter),
                  !file.entries.contains(where: { restoredIDs.contains($0.id) && !retainedIDs.contains($0.id) }) else {
                throw EditError.conflict
            }
            dictionary.file.entries.removeAll { relatedEntries.contains($0) }
            dictionary.file.entries.append(contentsOf: undo.entriesBefore)
            dictionary.file.words.removeAll { relatedWords.contains($0) }
            dictionary.file.words.append(contentsOf: undo.wordsBefore)
            dictionary.file.tombstones.removeAll { relatedTombstones.contains($0) }
            dictionary.file.tombstones.append(contentsOf: undo.tombstonesBefore)
            guard dictionary.file.tombstones.count <= maxTombstones else { throw EditError.conflict }
        }
    }

    public static func removeTombstoneForSettings(id: UUID, at url: URL, memory: PersonalMemoryProvider = .swift) throws {
        try edit(at: url, memory: memory) { dictionary in
            guard try dictionary.removeTombstone(id: id, persist: false) else { throw EditError.conflict }
        }
    }

    /// Files next to `url` that hold an earlier dictionary (Spec 010 Behavior 6): the backup made before the first
    /// Rust write, and every quarantined corrupt file.
    public struct OldCopies: Equatable, Sendable {
        public var files: [URL] = []
        /// The same names on anything but a regular file (a folder, a link). Taipo did not make these and never moves them.
        public var skipped: [URL] = []
        public init() {}
    }

    /// Throws when the folder cannot be read, so a failed scan never looks like "no old copies".
    public static func oldCopies(of url: URL) throws -> OldCopies {
        var found = OldCopies()
        let directory = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return found }
        let backup = GuardedPersonalMemoryStore.backupURL(for: url).lastPathComponent
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        where name == backup || name.hasPrefix(url.lastPathComponent + ".corrupt-") {
            let copy = directory.appendingPathComponent(name)
            var info = stat()
            guard lstat(copy.path, &info) == 0 else {
                if errno == ENOENT { continue } // gone since the listing
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if info.st_mode & S_IFMT == S_IFREG { found.files.append(copy) } else { found.skipped.append(copy) }
        }
        return found
    }

    /// Old copies go first: when one cannot be removed, this throws with `url` untouched. `confirmed` is what the user
    /// was told about; another old copy throws `unlistedOldCopies` before anything is removed. With `onlyOldCopies` the user
    /// was asked about nothing else, so `url` is not even read: a word learned behind the dialog stays.
    /// Returns what it found.
    @discardableResult
    public static func clearForSettings(at url: URL, reset: Bool, confirmed: OldCopies, onlyOldCopies: Bool,
                                        remove: (URL) throws -> Void) throws -> OldCopies {
        try withDiskLock(at: url) {
            let file = try onlyOldCopies ? nil : readFile(at: url)
            let copies = try oldCopies(of: url)
            guard Set(copies.files).isSubset(of: confirmed.files) else { throw EditError.unlistedOldCopies }
            for copy in copies.files { try remove(copy) }
            guard let file else { return copies }
            if reset {
                try remove(url)
                return copies
            }
            var dictionary = UserDictionary(editing: url, file: file)
            if dictionary.hasPreservedData { try dictionary.clearAutoEntries() } else { try remove(url) }
            return copies
        }
    }

    private static func decodeFile(at url: URL, now: () -> Date) throws -> FileV2 {
        let data = try Data(contentsOf: url)
        let decoder = makeJSONDecoder()
        let envelope = try decoder.decode(VersionEnvelope.self, from: data)
        switch envelope.version {
        case 2:
            return try decoder.decode(FileV2.self, from: data)
        case 1:
            let v1 = try decoder.decode(FileV1.self, from: data)
            let migratedAt = now()
            let day = utcDay(migratedAt)
            let entries = v1.choices.sorted { $0.key < $1.key }.map { keys, text in
                PersonalEntry(
                    id: deterministicMigrationUUID(kind: "choice", keys: keys, text: text),
                    keys: keys,
                    contextPrefix: "",
                    text: text,
                    language: inferLanguage(of: text),
                    origin: .auto,
                    count: 1,
                    createdAt: migratedAt,
                    lastUsedAt: migratedAt,
                    distinctDays: 1,
                    lastUsedDay: day
                )
            }
            let words = v1.words.map { w in
                Word(text: w.text, language: w.language, keys: w.keys, origin: .auto, lastUsedAt: migratedAt)
            }
            return FileV2(version: schemaVersion, entries: entries, tombstones: [], words: words)
        default:
            throw UnsupportedVersionError(version: envelope.version)
        }
    }

    private struct UnsupportedVersionError: Error {
        let version: Int
    }

    private mutating func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: url.path) else {
            file = FileV2()
            rebuildIndexes()
            return
        }
        do {
            file = try Self.decodeFile(at: url, now: now)
            rebuildIndexes()
        } catch let unsupported as UnsupportedVersionError {
            quarantineCorruptFile(reason: "unknown schema version \(unsupported.version)")
        } catch {
            // SL10 / SL17: never interpolate DecodingError (which can carry raw JSON snippets).
            quarantineCorruptFile(reason: "corrupt json")
        }
    }

    private mutating func quarantineCorruptFile(reason: String) {
        let stamp = Int(now().timeIntervalSince1970)
        let quarantine = url.appendingPathExtension("corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: url, to: quarantine)
        diagnostics.append("user dictionary \(reason); moved to \(quarantine.lastPathComponent)")
        file = FileV2()
        rebuildIndexes()
    }

    private func saveToDisk() throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try Self.makeJSONEncoder().encode(file)
            try data.write(to: url, options: .atomic)
        } catch {
            throw UserDictionaryError.writeFailed(url, underlying: error)
        }
    }
}

extension UserDictionary {
    /// Read-only helpers for `UserDictionaryFile` that NEVER mutate or quarantine files on disk (Spec 048 N4).
    static func entryCount(at url: URL) -> Int {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? decodeFile(at: url, now: Date.init) else { return 0 }
        let entryKeys = Set(decoded.entries.map { TombstoneKey(keys: $0.keys, text: $0.text) })
        let extraWords = decoded.words.filter { !entryKeys.contains(TombstoneKey(keys: $0.keys, text: $0.text)) }.count
        return decoded.entries.count + extraWords
    }

    static func autoEntryCount(at url: URL) -> Int {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? decodeFile(at: url, now: Date.init) else { return 0 }
        return decoded.entries.reduce(0) { $0 + ($1.origin == .auto ? 1 : 0) }
    }

    static func listEntries(at url: URL) -> [PersonalEntry] {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? decodeFile(at: url, now: Date.init) else { return [] }
        return sortEntries(decoded.entries)
    }

    static func listTombstones(at url: URL) -> [PersonalTombstone] {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? decodeFile(at: url, now: Date.init) else { return [] }
        return sortTombstones(decoded.tombstones)
    }

    static func hasPreservedData(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let decoded = try? decodeFile(at: url, now: Date.init) else { return false }
        return decoded.entries.contains { $0.origin == .manual }
            || decoded.words.contains { $0.origin == .manual }
            || !decoded.tombstones.isEmpty
    }
}

/// Reads a saved user dictionary without loading the lexicon or mutating disk (Spec 010, Spec 048).
public enum UserDictionaryFile {
    public static func entryCount(at url: URL) -> Int { UserDictionary.entryCount(at: url) }
    public static func autoEntryCount(at url: URL) -> Int { UserDictionary.autoEntryCount(at: url) }
    public static func listEntries(at url: URL) -> [PersonalEntry] { UserDictionary.listEntries(at: url) }
    public static func listTombstones(at url: URL) -> [PersonalTombstone] { UserDictionary.listTombstones(at: url) }
    public static func hasPreservedData(at url: URL) -> Bool { UserDictionary.hasPreservedData(at: url) }
}
