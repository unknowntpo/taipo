import Foundation
import Testing
@testable import TaipoCore

private final class MutableClock {
    var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_733_400_000)) {
        self.current = start
    }
    func advance(days: Double) {
        current = current.addingTimeInterval(days * 86_400.0)
    }
    func advance(seconds: TimeInterval) {
        current = current.addingTimeInterval(seconds)
    }
}

private func makeTempDir(_ prefix: String = "taipo-048") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeMiniLexicon(in dir: URL) throws -> Lexicon {
    let zh = dir.appendingPathComponent("zh.tsv")
    let en = dir.appendingPathComponent("en.tsv")
    let zhRows = [
        "wj06\t團\t11320",
        "wj06\t糰\t45",
        "wj06\t摶\t10",
        "g4cl3\t是好\t482",
        "g4cl3\t示好\t7",
        "g4cl3\t嗜好\t5",
        "w8 y94\t他在\t569",
        "w8 y94\t她在\t139",
        "up \t因\t38348",
        "up \t音\t10860",
        "ji3\t我\t137357",
        "ji3\t婐\t1",
        "su3cl3\t你好\t121",
        "su3cl3\t妳好\t10",
    ].joined(separator: "\n") + "\n"
    let enRows = [
        "the\t35",
        "hello\t35",
        "hell\t35",
        "world\t35",
        "rice\t35",
    ].joined(separator: "\n") + "\n"
    try Data(zhRows.utf8).write(to: zh)
    try Data(enRows.utf8).write(to: en)
    return try Lexicon(zhURL: zh, enURL: en)
}

struct PersonalMemoryCase: Decodable, CustomTestStringConvertible, Sendable {
    let id: String
    let name: String
    let given: String
    let expect: String
    let learn: [[String]]
    let input: String
    let precedingText: String
    let expectTop1: String
    let expectTop1Source: String

    var testDescription: String { "\(id): \(name)" }

    static func load() throws -> [PersonalMemoryCase] {
        let url = try #require(Bundle.module.url(forResource: "personal-memory-cases", withExtension: "json", subdirectory: "Cases"))
        return try JSONDecoder().decode([PersonalMemoryCase].self, from: Data(contentsOf: url))
    }
}

@Suite struct PersonalMemoryTests {
    @Test("SL2: context-bound lookup priority (case file)", arguments: try PersonalMemoryCase.load())
    func contextLookupCases(_ c: PersonalMemoryCase) throws {
        let dir = try makeTempDir("sl2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeMiniLexicon(in: dir)
        let clock = MutableClock()
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
        for item in c.learn {
            clock.advance(seconds: 1)
            try decoder.learn(input: item[0], chosen: item[1], precedingText: item[2])
        }
        let result = decoder.decode(c.input, previousLanguage: nil, precedingText: c.precedingText)
        let first = try #require(result.candidates.first)
        #expect(first.text == c.expectTop1, "case=\(c.name) candidates=\(result.candidates.prefix(4).map { "\($0.text)(\($0.source.rawValue))" })")
        #expect(first.source.rawValue == c.expectTop1Source, "case=\(c.name)")
    }

    @Test("SL1: lossless v1 to v2 migration preserves all choices and words as auto and round-trips at version 2")
    func v1ToV2Migration() throws {
        let dir = try makeTempDir("sl1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("user.json")
        let v1JSON = """
        {
          "version": 1,
          "choices": {
            "g4cl3": "示好",
            "wj06": "糰"
          },
          "words": [
            { "text": "Taipo", "language": "en", "keys": "taipo" }
          ]
        }
        """
        try Data(v1JSON.utf8).write(to: url)

        let lex = try makeMiniLexicon(in: dir)
        let clock = MutableClock()
        let first = try Decoder(lexicon: lex, userDictionaryURL: url, now: { clock.current })
        #expect(first.diagnostics.isEmpty)

        let entries = first.listPersonalEntries()
        #expect(entries.count == 2)
        let g4 = try #require(entries.first { $0.keys == "g4cl3" })
        #expect(g4.text == "示好")
        #expect(g4.origin == .auto)
        #expect(g4.contextPrefix == "")
        #expect(g4.count == 1)
        #expect(g4.distinctDays == 1)

        let wj = try #require(entries.first { $0.keys == "wj06" })
        #expect(wj.text == "糰")
        #expect(wj.origin == .auto)
        #expect(wj.contextPrefix == "")

        // B1 / R02 / R03 / R04: reloading an un-migrated v1 file twice yields byte-identical deterministic UUIDs
        // pinned to the cross-process RFC 4122 v5 SHA-256 digest of (kind, keys, text).
        #expect(
            g4.id == UUID(uuidString: "4EAB0FC5-52D7-53A9-87BE-A2BFF1A22FAB"),
            "R02/R03/R04: migrated v1 UUID for (g4cl3, 示好) must match pinned cross-process digest"
        )
        let reloadedUnmigrated = try Decoder(lexicon: lex, userDictionaryURL: url, now: { clock.current })
        let reloadedEntries = reloadedUnmigrated.listPersonalEntries()
        #expect(reloadedEntries.first { $0.keys == "g4cl3" }?.id == g4.id)
        #expect(reloadedEntries.first { $0.keys == "wj06" }?.id == wj.id)
        #expect(g4.id != wj.id)

        // R02: two migrated v1 entries with different keys and identical text MUST receive distinct UUIDs.
        let sameTextDir = try makeTempDir("sl1-same-text")
        defer { try? FileManager.default.removeItem(at: sameTextDir) }
        let sameTextURL = sameTextDir.appendingPathComponent("user.json")
        let sameTextV1 = """
        {
          "version": 1,
          "choices": {
            "g4cl3": "示好",
            "g4cl4": "示好"
          },
          "words": []
        }
        """
        try Data(sameTextV1.utf8).write(to: sameTextURL)
        let sameTextEntries = UserDictionaryFile.listEntries(at: sameTextURL)
        try #require(sameTextEntries.count == 2)
        let sameTextK1 = try #require(sameTextEntries.first { $0.keys == "g4cl3" })
        let sameTextK2 = try #require(sameTextEntries.first { $0.keys == "g4cl4" })
        #expect(sameTextK1.id == UUID(uuidString: "4EAB0FC5-52D7-53A9-87BE-A2BFF1A22FAB"))
        #expect(sameTextK1.id != sameTextK2.id, "R02: different keys with identical text must yield distinct migration UUIDs")

        // M04: migrated v1 words MUST have origin == .auto (NOT .manual), so clearAutoEntries clears them.
        var rawDict = UserDictionary(url: url, now: { clock.current })
        let migratedWord = try #require(rawDict.words.first { $0.text == "Taipo" })
        #expect(migratedWord.origin == .auto, "M04: migrated v1 words must have origin == .auto")
        try rawDict.clearAutoEntries(persist: false)
        #expect(rawDict.words.isEmpty, "M04: clearAutoEntries must remove auto-migrated v1 words")

        // Multi-syllable choice and migrated user word work immediately after load.
        #expect(first.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")
        #expect(first.decode("taipi", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Taipo"))

        // First write persists schema version 2 atomically and round-trips cleanly.
        clock.advance(seconds: 5)
        try first.learn(input: "w8 y94", chosen: "她在")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(raw?["version"] as? Int == 2)

        let second = try Decoder(lexicon: lex, userDictionaryURL: url, now: { clock.current })
        #expect(second.diagnostics.isEmpty)
        #expect(second.listPersonalEntries().count == 3)
        #expect(second.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")
        #expect(second.decode("w8 y94", previousLanguage: nil).candidates.first?.text == "她在")
        #expect(second.decode("taipi", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Taipo"))
    }

    @Test("SL2: manual ctx2 tier beats manual ctx1, manual global, and auto ctx2; contextPrefix is CJK-only (zero ASCII/whitespace storage)")
    func manualCtx2PriorityAndCJKOnlyContext() throws {
        let dir = try makeTempDir("sl2-m13-n1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeMiniLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let clock = MutableClock()
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url, now: { clock.current })

        // M13: populate manual global, manual ctx1 ("氣"), manual ctx2 ("天氣"), and auto ctx2 ("天氣").
        _ = try decoder.addManualEntry(keys: "wj06", contextPrefix: "", text: "團", language: .zh)
        clock.advance(seconds: 1)
        _ = try decoder.addManualEntry(keys: "wj06", contextPrefix: "氣", text: "糰", language: .zh)
        clock.advance(seconds: 1)
        _ = try decoder.addManualEntry(keys: "wj06", contextPrefix: "天氣", text: "摶", language: .zh)
        clock.advance(seconds: 1)
        _ = try decoder.learn(input: "wj06", chosen: "糰", precedingText: "今天氣")

        let hitCtx2 = decoder.decode("wj06", previousLanguage: nil, precedingText: "今天氣").candidates.first
        #expect(hitCtx2?.text == "摶", "M13: manual ctx2 must beat manual ctx1, manual global, and auto ctx2")
        #expect(hitCtx2?.source == .learned)

        // Positive control for manual ctx1 when only last char matches ("生氣" -> ctx2="生氣", ctx1="氣").
        let hitCtx1 = decoder.decode("wj06", previousLanguage: nil, precedingText: "生氣").candidates.first
        #expect(hitCtx1?.text == "糰", "manual ctx1 matches when ctx2 differs")

        // N1: CJK-only extractContextPrefix / normalizeContext unit checks.
        #expect(UserDictionary.extractContextPrefix("買了一個飯") == "個飯")
        #expect(UserDictionary.extractContextPrefix("a飯") == "飯")
        // R16: second-to-last non-CJK char (punctuation, kana, etc.) must NOT be accepted.
        #expect(UserDictionary.extractContextPrefix("，飯") == "飯", "R16: preceding punctuation must not be accepted as 2nd context char")
        #expect(UserDictionary.extractContextPrefix("の飯") == "飯", "R16: preceding kana must not be accepted as 2nd context char")
        // R18: trailing non-CJK letters (fullwidth ASCII, kana, hangul) must NOT be accepted.
        #expect(UserDictionary.extractContextPrefix("ａｂ") == "", "R18: trailing fullwidth ASCII must reset context")
        #expect(UserDictionary.extractContextPrefix("かな") == "", "R18: trailing kana must reset context")
        #expect(UserDictionary.extractContextPrefix("한글") == "", "R18: trailing hangul must reset context")
        #expect(UserDictionary.extractContextPrefix("買了一個飯 ") == "", "trailing whitespace resets context")
        #expect(UserDictionary.extractContextPrefix("今天，") == "", "punctuation resets context")
        #expect(UserDictionary.extractContextPrefix("login zzsecret42 ") == "", "ASCII + whitespace resets context")
        #expect(UserDictionary.extractContextPrefix("login zzsecret42") == "", "ASCII alphanumeric resets context")
        #expect(UserDictionary.extractContextPrefix("rice") == "", "ASCII word resets context")

        // N1 privacy regression: preceding ASCII username/OTP/token MUST NEVER be stored in contextPrefix or user.json!
        let privDir = try makeTempDir("sl2-n1-privacy")
        defer { try? FileManager.default.removeItem(at: privDir) }
        let privURL = privDir.appendingPathComponent("user.json")
        let privDecoder = try Decoder(lexicon: lex, userDictionaryURL: privURL, now: { clock.current })
        _ = try privDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "login zzsecret42 ")
        let stored = try #require(privDecoder.listPersonalEntries().first)
        #expect(stored.contextPrefix == "", "N1: preceding ASCII/whitespace must store empty contextPrefix")
        let persisted = try String(contentsOf: privURL, encoding: .utf8)
        #expect(!persisted.contains("zzsecret42"), "N1: user.json must NEVER contain preceding ASCII token")
        #expect(!persisted.contains("login"), "N1: user.json must NEVER contain preceding ASCII word")

        // R21: addManualEntry must sanitize non-CJK contextPrefix (e.g. ASCII "abc") to "" before storing/persisting.
        let sanitizedManual = try privDecoder.addManualEntry(keys: "wj06", contextPrefix: "abc", text: "糰", language: .zh)
        #expect(sanitizedManual.contextPrefix == "", "R21: addManualEntry must sanitize non-CJK contextPrefix to empty")
        let storedManual = try #require(privDecoder.listPersonalEntries().first { $0.id == sanitizedManual.id })
        #expect(storedManual.contextPrefix == "", "R21: persisted manual entry must store sanitized empty contextPrefix")
        let persistedAfterManual = try String(contentsOf: privURL, encoding: .utf8)
        #expect(!persistedAfterManual.contains("\"abc\""), "R21: user.json must NEVER persist ASCII contextPrefix from addManualEntry")
    }

    @Test("SL3: 14-day half-life decay deactivates count=1 auto entries at 28.1d while keeping 27.9d and 365d manual entries active")
    func halfLifeDecayAndManualPermanence() throws {
        let dir = try makeTempDir("sl3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeMiniLexicon(in: dir)
        let clock = MutableClock()
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })

        try decoder.learn(input: "g4cl3", chosen: "示好")
        _ = try decoder.addManualEntry(keys: "wj06", contextPrefix: "", text: "糰", language: .zh)

        // Boundary inside threshold: 27.9 days -> weight = 0.5^(27.9/14) ≈ 0.2512 >= 0.25 -> STILL active.
        clock.advance(days: 27.9)
        let at27_9 = decoder.decode("g4cl3", previousLanguage: nil).candidates.first
        #expect(at27_9?.text == "示好")
        #expect(at27_9?.source == .learned)

        // Boundary past threshold: 28.1 days -> weight = 0.5^(28.1/14) ≈ 0.2488 < 0.25 -> EXPIRED.
        clock.advance(days: 0.2)
        let at28_1 = decoder.decode("g4cl3", previousLanguage: nil).candidates.first
        #expect(at28_1?.text == "是好")
        #expect(at28_1?.source == .lexicon)

        // Manual entry survives 365 days without decay.
        clock.advance(days: 336.9)
        let manualAt365 = decoder.decode("wj06", previousLanguage: nil).candidates.first
        #expect(manualAt365?.text == "糰")
        #expect(manualAt365?.source == .learned)
    }

    @Test("SL4: capacity cap of 2000 auto entries evicts lowest effectiveWeight auto entry and never evicts manual entries")
    func autoCapacityCapAndManualProtection() throws {
        let dir = try makeTempDir("sl4")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = MutableClock()
        var dict = UserDictionary(url: dir.appendingPathComponent("user.json"), now: { clock.current })

        // M21: assert literal capacity constant 2,000 (kills mutations changing maxAutoEntries to 2,001).
        #expect(UserDictionary.maxAutoEntries == 2_000)

        // Add the oldest manual entry first (day 0).
        let manual = try dict.addManualEntry(keys: "wj06", contextPrefix: "", text: "糰", language: .zh)

        // Advance 20 days, add lowest-weight auto entry (will be oldest and lowest weight).
        clock.advance(days: 20)
        let victimResult = try dict.record(keys: "victim0", text: "淘汰詞", precedingText: "", language: .zh, newWord: nil, persist: false)
        guard case let .recorded(victimID) = victimResult else { Issue.record("expected recorded"); return }

        // Advance 5 days and fill up to exactly 2,000 auto entries (1,999 more).
        clock.advance(days: 5)
        for i in 1..<2_000 {
            clock.advance(seconds: 0.01)
            _ = try dict.record(keys: "k\(i)", text: "詞\(i)", precedingText: "", language: .zh, newWord: nil, persist: false)
        }
        // Boundary: exactly 2,000 auto + 1 manual -> victim still present.
        let atCap = dict.listEntries()
        #expect(atCap.filter { $0.origin == .auto }.count == 2_000)
        #expect(atCap.contains { $0.id == victimID })
        #expect(atCap.contains { $0.id == manual.id })

        // Boundary +1: 2,001st auto entry evicts the lowest-weight auto entry (`victimID`), keeps manual!
        clock.advance(seconds: 1)
        let extra = try dict.record(keys: "k2000", text: "最新詞", precedingText: "", language: .zh, newWord: nil, persist: true)
        guard case let .recorded(extraID) = extra else { Issue.record("expected recorded"); return }

        let afterEvict = dict.listEntries()
        #expect(afterEvict.filter { $0.origin == .auto }.count == 2_000)
        #expect(!afterEvict.contains { $0.id == victimID }, "lowest effectiveWeight auto entry must be evicted")
        #expect(afterEvict.contains { $0.id == extraID })
        #expect(afterEvict.contains { $0.id == manual.id }, "manual entry must NEVER be evicted even when oldest")
    }

    @Test("SL5: forget removes entry immediately, tombstone blocks future auto learning, and removing tombstone restores learning")
    func forgetAndTombstoneLifecycle() throws {
        let dir = try makeTempDir("sl5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeMiniLexicon(in: dir)
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"))

        // 1. forget(addTombstone: false) removes entry and allows re-learning.
        let r1 = try decoder.learn(input: "g4cl3", chosen: "示好")
        guard case let .recorded(id1) = r1 else { Issue.record("expected recorded"); return }
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")

        #expect(try decoder.forget(entryID: id1, addTombstone: false))
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")
        #expect(decoder.listPersonalTombstones().isEmpty)

        // Positive control: can re-learn after forget without tombstone.
        let r2 = try decoder.learn(input: "g4cl3", chosen: "示好")
        guard case let .recorded(id2) = r2 else { Issue.record("expected re-learn after non-tombstone forget"); return }
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")

        // 2. forget(addTombstone: true) removes entry AND blocks future auto learning.
        #expect(try decoder.forget(entryID: id2, addTombstone: true))
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")
        let tombstones = decoder.listPersonalTombstones()
        try #require(tombstones.count == 1)
        #expect(tombstones[0].keys == "g4cl3")
        #expect(tombstones[0].text == "示好")

        let blocked = try decoder.learn(input: "g4cl3", chosen: "示好")
        #expect(blocked == .blockedByTombstone)
        #expect(decoder.listPersonalEntries().isEmpty)
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")

        // Positive control: removing tombstone restores learning.
        #expect(try decoder.removeTombstone(id: tombstones[0].id))
        #expect(decoder.listPersonalTombstones().isEmpty)
        let restored = try decoder.learn(input: "g4cl3", chosen: "示好")
        if case .recorded = restored {} else { Issue.record("expected learning restored after removeTombstone") }
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")
    }

    @Test("SL5: B4 never-learn tombstone purges ALL .auto entries sharing (keys, text) across all contexts, blocks lookup, and preserves .manual whitelist")
    func tombstonePurgesAllContextsAndBlocksLookup() throws {
        let dir = try makeTempDir("sl5-b4")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeMiniLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)

        // Learn same (keys, text) under two different CJK contexts ("今天", "明天").
        guard case let .recorded(todayID) = try decoder.learn(input: "g4cl3", chosen: "示好", precedingText: "今天") else {
            Issue.record("expected today entry"); return
        }
        guard case .recorded = try decoder.learn(input: "g4cl3", chosen: "示好", precedingText: "明天") else {
            Issue.record("expected tomorrow entry"); return
        }
        try #require(decoder.listPersonalEntries().count == 2)

        // Click "不再學習" on one entry -> BOTH .auto entries MUST be purged!
        #expect(try decoder.forget(entryID: todayID, addTombstone: true))
        #expect(decoder.listPersonalEntries().isEmpty, "B4: all .auto entries for (keys, text) must be purged across all contexts")
        #expect(decoder.listPersonalTombstones().count == 1)

        // Lookup under "今天", "明天", and empty context MUST return lexicon ("是好"), NOT .learned!
        for ctx in ["今天", "明天", ""] {
            let first = try #require(decoder.decode("g4cl3", previousLanguage: nil, precedingText: ctx).candidates.first)
            #expect(first.text == "是好", "B4: tombstoned pair must fall back to lexicon under ctx=\(ctx)")
            #expect(first.source == .lexicon)
        }
        #expect(try decoder.learn(input: "g4cl3", chosen: "示好", precedingText: "明天") == .blockedByTombstone)

        // Manual whitelist preservation: .manual entry for same (keys, text) is untouched by tombstone!
        let manualDir = try makeTempDir("sl5-b4-manual")
        defer { try? FileManager.default.removeItem(at: manualDir) }
        let manualURL = manualDir.appendingPathComponent("user.json")
        let manualDecoder = try Decoder(lexicon: lex, userDictionaryURL: manualURL)
        guard case let .recorded(autoCtx1ID) = try manualDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "今天") else {
            Issue.record("expected autoCtx1"); return
        }
        _ = try manualDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "明天")
        let manualEntry = try manualDecoder.addManualEntry(keys: "g4cl3", contextPrefix: "公司", text: "示好", language: .zh)
        try #require(manualDecoder.listPersonalEntries().count == 3)

        #expect(try manualDecoder.forget(entryID: autoCtx1ID, addTombstone: true))
        #expect(manualDecoder.listPersonalEntries().map(\.id) == [manualEntry.id], "B4: both .auto purged while .manual preserved")
        #expect(manualDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "公司").candidates.first?.text == "示好")
        #expect(manualDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "今天").candidates.first?.text == "是好")

        // Belt-and-suspenders lookup guard: even if a v2 file on disk has BOTH an .auto entry and a tombstone
        // for the same (keys, text), bestMatch() MUST ignore the tombstoned .auto entry!
        let beltDir = try makeTempDir("sl5-b4-belt")
        defer { try? FileManager.default.removeItem(at: beltDir) }
        let beltURL = beltDir.appendingPathComponent("user.json")
        let beltJSON = """
        {
          "version": 2,
          "entries": [
            {
              "id": "00000000-0000-0000-0000-000000000010",
              "keys": "g4cl3",
              "contextPrefix": "明天",
              "text": "示好",
              "language": "zh",
              "origin": "auto",
              "count": 5,
              "createdAt": 1733400000,
              "lastUsedAt": 1733400000,
              "distinctDays": 3,
              "lastUsedDay": 20062
            }
          ],
          "tombstones": [
            {
              "id": "00000000-0000-0000-0000-000000000020",
              "keys": "g4cl3",
              "text": "示好",
              "createdAt": 1733400000
            }
          ],
          "words": []
        }
        """
        try Data(beltJSON.utf8).write(to: beltURL)
        let beltClock = MutableClock(Date(timeIntervalSince1970: 1_733_400_100))
        let beltDecoder = try Decoder(lexicon: lex, userDictionaryURL: beltURL, now: { beltClock.current })
        let beltTop = try #require(beltDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "明天").candidates.first)
        #expect(beltTop.text == "是好", "B4 belt-and-suspenders: lookup must never return a tombstoned .auto entry")
        #expect(beltTop.source == .lexicon)
    }

    @Test("SL10: corrupt JSON, truncated JSON, and unknown schema version quarantine cleanly with zero user text in diagnostics")
    func corruptAndUnknownVersionRecovery() throws {
        let secretTerm = "機密詞條XYZ"
        let secretKey = "secretkey99"
        let secretEnum = "SUPER_SECRET_RAW_VALUE_XYZ"
        let cases: [(String, String)] = [
            ("malformed", "{ \"version\": 2, \"entries\": [\"\(secretTerm)\""),
            ("truncated", "{\"version\": 2, \"entries\": [{\"text\": \"\(secretTerm)\", \"keys\": \"\(secretKey)\""),
            ("unknown-version", "{\"version\": 99, \"entries\": [{\"text\": \"\(secretTerm)\", \"keys\": \"\(secretKey)\"}]}"),
            // M32: valid v2 JSON shape with an invalid enum value — DecodingError would embed the raw enum string if interpolated!
            ("invalid-enum", "{\"version\": 2, \"entries\": [{\"id\": \"00000000-0000-0000-0000-000000000001\", \"keys\": \"\(secretKey)\", \"contextPrefix\": \"\", \"text\": \"\(secretTerm)\", \"language\": \"\(secretEnum)\", \"origin\": \"auto\", \"count\": 1, \"createdAt\": 1733400000, \"lastUsedAt\": 1733400000, \"distinctDays\": 1, \"lastUsedDay\": 20062}], \"tombstones\": [], \"words\": []}"),
        ]
        for (label, payload) in cases {
            let dir = try makeTempDir("sl10-\(label)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            try Data(payload.utf8).write(to: url)

            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            #expect(decoder.listPersonalEntries().isEmpty, "\(label): starts empty")
            #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")
            #expect(!decoder.diagnostics.isEmpty, "\(label): emits diagnostic")
            for line in decoder.diagnostics {
                #expect(!line.contains(secretTerm), "\(label): diagnostic leaked user text")
                #expect(!line.contains(secretKey), "\(label): diagnostic leaked user keys")
                #expect(!line.contains(secretEnum), "\(label): diagnostic leaked raw enum value (M32)")
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(files.contains { $0.hasPrefix("user.json.corrupt-") }, "\(label): quarantined")
            #expect(!files.contains("user.json"), "\(label): original moved")
        }
    }

    @Test("SL11: read-only write failure keeps in-memory learn, forget, and tombstone effective with zero user text in errors")
    func readOnlyWriteFailureResilience() throws {
        let dir = try makeTempDir("sl11")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let lex = try makeMiniLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)

        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
        do {
            _ = try decoder.learn(input: "g4cl3", chosen: "示好", precedingText: "私密前文")
            Issue.record("expected writeFailed")
        } catch let error as UserDictionaryError {
            let desc = String(describing: error)
            #expect(!desc.contains("示好"))
            #expect(!desc.contains("g4cl3"))
            #expect(!desc.contains("私密前文"))
        }
        // In-memory learn still applies!
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")
        let entryID = try #require(decoder.listPersonalEntries().first?.id)

        // In-memory forget + tombstone still applies even when disk write fails!
        #expect(throws: UserDictionaryError.self) {
            _ = try decoder.forget(entryID: entryID, addTombstone: true)
        }
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")
        #expect(decoder.listPersonalTombstones().count == 1)
        // Blocked by in-memory tombstone (does not even attempt write).
        #expect(try decoder.learn(input: "g4cl3", chosen: "示好") == .blockedByTombstone)
    }

    @Test("SL13: tombstone capacity cap of 500 evicts oldest tombstone when adding the 501st")
    func tombstoneCapacityCap() throws {
        let dir = try makeTempDir("sl13")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = MutableClock()
        var dict = UserDictionary(url: dir.appendingPathComponent("user.json"), now: { clock.current })

        var firstTombstoneKey = ""
        for i in 0..<UserDictionary.maxTombstones {
            clock.advance(seconds: 1)
            let key = "tk\(i)"
            let text = "禁詞\(i)"
            if i == 0 { firstTombstoneKey = key }
            let r = try dict.record(keys: key, text: text, precedingText: "", language: .zh, newWord: nil, persist: false)
            guard case let .recorded(id) = r else { Issue.record("expected recorded"); return }
            _ = try dict.forget(entryID: id, addTombstone: true, persist: false)
        }
        // Boundary: 500 tombstones, oldest still present.
        #expect(dict.listTombstones().count == UserDictionary.maxTombstones)
        #expect(dict.listTombstones().contains { $0.keys == firstTombstoneKey })

        // Boundary +1: 501st tombstone evicts oldest (`tk0`), count remains 500.
        clock.advance(seconds: 1)
        let r500 = try dict.record(keys: "tk500", text: "禁詞500", precedingText: "", language: .zh, newWord: nil, persist: false)
        guard case let .recorded(id500) = r500 else { Issue.record("expected recorded"); return }
        _ = try dict.forget(entryID: id500, addTombstone: true, persist: true)

        let list = dict.listTombstones()
        #expect(list.count == UserDictionary.maxTombstones)
        #expect(!list.contains { $0.keys == firstTombstoneKey }, "oldest tombstone must be evicted")
        #expect(list.contains { $0.keys == "tk500" })
    }

    @Test("SL14: single-syllable global promotion requires distinctDays >= 2 AND count >= 3 (both sides of each boundary)")
    func singleSyllableGlobalPromotionBoundaries() throws {
        // Case A: count=1, days=1 -> NOT promoted.
        do {
            let dir = try makeTempDir("sl14-1-1")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "").candidates.first?.text == "團")
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first?.text == "團")
        }

        // Case B: count=2, days=2 -> NOT promoted (count < 3).
        do {
            let dir = try makeTempDir("sl14-2-2")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            clock.advance(days: 1)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "").candidates.first?.text == "團")
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first?.text == "團")
        }

        // Case C: count=3, days=1 -> NOT promoted (distinctDays < 2).
        do {
            let dir = try makeTempDir("sl14-3-1")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            for _ in 0..<3 {
                clock.advance(seconds: 60)
                try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            }
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "").candidates.first?.text == "團")
            #expect(decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first?.text == "團")
        }

        // Case D: count=3, days=2 -> PROMOTED globally (positive control!).
        do {
            let dir = try makeTempDir("sl14-3-2")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            clock.advance(days: 1)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")
            clock.advance(seconds: 60)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "")

            let terminal = decoder.decode("wj06", previousLanguage: nil, precedingText: "").candidates.first
            #expect(terminal?.text == "糰")
            #expect(terminal?.source == .learned)
            let otherCtx = decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first
            #expect(otherCtx?.text == "糰")
            #expect(otherCtx?.source == .learned)
        }

        // Case E (M45 & M46): cross-context accumulation across 3 distinct CJK contexts ("我", "你", "他")
        // spanning 2 distinct days -> each entry alone has count=1 & distinctDays=1, total count=3 & days=2 -> PROMOTES globally!
        do {
            let dir = try makeTempDir("sl14-cross-promote")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "我")
            clock.advance(seconds: 60)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "你")
            clock.advance(days: 1)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "他")

            try #require(decoder.listPersonalEntries().count == 3)
            let unseen = decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first
            #expect(unseen?.text == "糰", "M45/M46: cross-context count=3 across 2 days must promote globally")
            #expect(unseen?.source == .learned)
            let emptyCtx = decoder.decode("wj06", previousLanguage: nil, precedingText: "").candidates.first
            #expect(emptyCtx?.text == "糰")
            #expect(emptyCtx?.source == .learned)
        }

        // Case F (negative control): cross-context total count=3 on the SAME day -> NOT promoted.
        do {
            let dir = try makeTempDir("sl14-cross-same-day")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "我")
            clock.advance(seconds: 60)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "你")
            clock.advance(seconds: 60)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "他")

            let unseen = decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first
            #expect(unseen?.text == "團", "same-day cross-context count=3 must NOT promote globally")
            #expect(unseen?.source == .lexicon)
        }

        // Case G (negative control): cross-context total count=2 across 2 distinct days -> NOT promoted.
        do {
            let dir = try makeTempDir("sl14-cross-2-days-2-count")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeMiniLexicon(in: dir)
            let clock = MutableClock()
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"), now: { clock.current })
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "我")
            clock.advance(days: 1)
            try decoder.learn(input: "wj06", chosen: "糰", precedingText: "你")

            let unseen = decoder.decode("wj06", previousLanguage: nil, precedingText: "旅行").candidates.first
            #expect(unseen?.text == "團", "2-day cross-context count=2 must NOT promote globally")
            #expect(unseen?.source == .lexicon)
        }
    }
}
