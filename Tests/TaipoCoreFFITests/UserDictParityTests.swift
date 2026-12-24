// Item #232 Phase 1 (Spec 062): the Rust `TaipoUserDict` (through UniFFI) against the shipping Swift
// `UserDictionary` on the same user.json v2 files. Runs only in the opt-in package:
//   scripts/build-taipo-core-xcframework.sh && swift test --package-path Packages/TaipoCoreFFI
// Every test uses its own temporary directory; the real user.json is never read.
import Foundation
import TaipoCore
import TaipoRustCore
import XCTest

final class UserDictParityTests: XCTestCase {
    private var dir: URL!
    private let t0 = 1_765_000_000.0

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ffi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func url(_ name: String = "user.json") -> URL { dir.appendingPathComponent(name) }

    /// A Swift dictionary whose clock is `clock.now` (mutable through the box).
    private final class Clock { var now: Double; init(_ t: Double) { now = t } }

    private func swiftDict(_ u: URL, _ clock: Clock) -> UserDictionary {
        UserDictionary(url: u, now: { Date(timeIntervalSince1970: clock.now) })
    }

    private func rustDict(_ u: URL, _ now: Double) throws -> TaipoUserDict {
        try TaipoUserDict.openWithClock(path: u.path, now: now)
    }

    private func assertSameEntries(_ s: [PersonalEntry], _ r: [MemoryEntry], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.count, r.count, "entry count", file: file, line: line)
        for (a, b) in zip(s, r) {
            XCTAssertEqual(a.id.uuidString, b.id, file: file, line: line)
            XCTAssertEqual(a.keys, b.keys, file: file, line: line)
            XCTAssertEqual(a.contextPrefix, b.contextPrefix, file: file, line: line)
            XCTAssertEqual(a.text, b.text, file: file, line: line)
            XCTAssertEqual(a.language == .zh, b.language == .zh, file: file, line: line)
            XCTAssertEqual(a.origin == .manual, b.origin == .manual, file: file, line: line)
            XCTAssertEqual(a.count, Int(b.count), file: file, line: line)
            XCTAssertEqual(a.createdAt.timeIntervalSince1970, b.createdAt, accuracy: 1e-6, file: file, line: line)
            XCTAssertEqual(a.lastUsedAt.timeIntervalSince1970, b.lastUsedAt, accuracy: 1e-6, file: file, line: line)
            XCTAssertEqual(a.distinctDays, Int(b.distinctDays), file: file, line: line)
            XCTAssertEqual(a.lastUsedDay, Int(b.lastUsedDay), file: file, line: line)
        }
    }

    /// Every tombstone field, in list order (newest first, then id).
    private func assertSameTombstones(_ s: [PersonalTombstone], _ r: [MemoryTombstone], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.count, r.count, "tombstone count", file: file, line: line)
        for (a, b) in zip(s, r) {
            XCTAssertEqual(a.id.uuidString, b.id, file: file, line: line)
            XCTAssertEqual(a.keys, b.keys, file: file, line: line)
            XCTAssertEqual(a.text, b.text, file: file, line: line)
            XCTAssertEqual(a.createdAt.timeIntervalSince1970, b.createdAt, accuracy: 1e-6, file: file, line: line)
        }
    }

    private let queries: [(String, String)] = [
        ("su3cl3", ""), ("su3cl3", "我想"), ("su3cl3", "吃飯"), ("ji3", ""), ("ji3", "今天"), ("ji3", "a"),
        ("hello", ""), ("k", ""), ("k", "飯"), ("missing", ""),
    ]

    private func assertSameLookups(_ s: UserDictionary, _ r: TaipoUserDict, file: StaticString = #filePath, line: UInt = #line) {
        for (keys, ctx) in queries {
            XCTAssertEqual(s.bestMatch(keys: keys, precedingText: ctx)?.id.uuidString, r.bestMatch(keys: keys, precedingText: ctx)?.id,
                           "\(keys) | \(ctx)", file: file, line: line)
        }
    }

    private func bytes(_ u: URL) throws -> Data { try Data(contentsOf: u) }

    func testUF1SwiftWritesRustReadsSameEntriesAndLookups() throws {
        // "UF1: Swift writes user.json v2, Rust reads every entry, tombstone and lookup the same"
        let clock = Clock(t0)
        var s = swiftDict(url(), clock)
        try s.record(keys: "su3cl3", text: "你好")
        clock.now += 60
        try s.record(keys: "su3cl3", text: "妳好", precedingText: "我想")
        clock.now += 86_400
        try s.record(keys: "su3cl3", text: "妳好", precedingText: "我想")
        try s.record(keys: "hello", text: "hello")
        try s.addManualEntry(keys: "k", contextPrefix: "吃飯", text: "情境", language: .zh)
        clock.now += 30
        for _ in 0..<3 { try s.record(keys: "ji3", text: "幾") ; clock.now += 86_400 }
        guard case let .recorded(id) = try s.record(keys: "k", text: "忘記") else { return XCTFail("recorded") }
        clock.now += 7
        try s.forget(entryID: id, addTombstone: true)
        clock.now += 5
        guard case let .recorded(id2) = try s.record(keys: "x", text: "也忘") else { return XCTFail("recorded") }
        clock.now += 3
        try s.forget(entryID: id2, addTombstone: true)

        let r = try rustDict(url(), clock.now)
        assertSameEntries(s.listEntries(), r.listEntries())
        assertSameTombstones(s.listTombstones(), r.listTombstones())
        XCTAssertEqual(r.listTombstones().count, 2)
        assertSameLookups(s, r)
        XCTAssertEqual(try r.record(keys: "k", text: "忘記", precedingText: "", persist: false), .blockedByTombstone)
    }

    func testUF2RustWritesSwiftReadsWithoutQuarantine() throws {
        // "UF2: Rust writes user.json v2 atomically with mode 0600 and Swift loads it without quarantine"
        let r = try rustDict(url(), t0)
        _ = try r.record(keys: "su3cl3", text: "你好", precedingText: "", persist: true)
        try r.setNow(now: t0 + 90_000)
        _ = try r.record(keys: "su3cl3", text: "妳好", precedingText: "吃飯", persist: true)
        _ = try r.record(keys: "su3cl3", text: "妳好", precedingText: "我想", persist: true)
        _ = try r.addManualEntry(keys: "k", contextPrefix: "", text: "手動", language: .zh, persist: true)
        _ = try r.addManualEntry(keys: "k", contextPrefix: "吃飯", text: "情境", language: .zh, persist: true)
        try r.setNow(now: t0 + 200_000)
        for _ in 0..<3 { _ = try r.record(keys: "ji3", text: "幾", precedingText: "今天", persist: true) }
        _ = try r.record(keys: "hello", text: "hello", precedingText: "", persist: true)
        guard case let .recorded(id) = try r.record(keys: "x", text: "刪", precedingText: "", persist: true) else { return XCTFail() }
        try r.setNow(now: t0 + 200_100)
        XCTAssertTrue(try r.forget(entryId: id, addTombstone: true))

        let attrs = try FileManager.default.attributesOfItem(atPath: url().path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "user.json" }
        XCTAssertEqual(leftovers, [], "no temp, lock or quarantine file left")

        let clock = Clock(t0 + 200_100)
        let s = swiftDict(url(), clock)
        XCTAssertEqual(s.diagnostics, [])
        assertSameEntries(s.listEntries(), r.listEntries())
        assertSameTombstones(s.listTombstones(), r.listTombstones())
        XCTAssertEqual(r.listTombstones().count, 1)
        assertSameLookups(s, r)
        XCTAssertEqual(s.bestMatch(keys: "su3cl3", precedingText: "吃飯")?.text, "妳好")
    }

    /// Content of an entry without its id (ids differ between two independent stores).
    private struct Content: Equatable, CustomStringConvertible {
        let keys: String, text: String, context: String, manual: Bool, count: Int, lastUsedAt: Double
        var description: String { "\(keys)|\(text)|\(context)|\(manual ? "m" : "a")|\(count)|\(lastUsedAt)" }
    }

    private func content(_ e: PersonalEntry) -> Content {
        Content(keys: e.keys, text: e.text, context: e.contextPrefix, manual: e.origin == .manual, count: e.count,
                lastUsedAt: e.lastUsedAt.timeIntervalSince1970)
    }

    private func content(_ e: MemoryEntry) -> Content {
        Content(keys: e.keys, text: e.text, context: e.contextPrefix, manual: e.origin == .manual, count: Int(e.count), lastUsedAt: e.lastUsedAt)
    }

    /// The Swift `pickBest` order over every active entry of `keys` (what Rust `rankedEntries` must return).
    private func swiftRanked(_ s: UserDictionary, _ keys: String, now: Double) -> [Content] {
        let tombstoned = Set(s.listTombstones().map { "\($0.keys)\u{0}\($0.text)" })
        let date = Date(timeIntervalSince1970: now)
        return s.listEntries()
            .filter { $0.keys == keys && !($0.origin == .auto && tombstoned.contains("\($0.keys)\u{0}\($0.text)")) }
            .map { ($0, $0.origin == .manual ? Double.infinity : s.effectiveWeight(of: $0, at: date)) }
            .filter { $0.0.origin == .manual || $0.1 >= UserDictionary.activeThreshold }
            .sorted { l, r in
                if l.1 != r.1 { return l.1 > r.1 }
                if l.0.lastUsedAt != r.0.lastUsedAt { return l.0.lastUsedAt > r.0.lastUsedAt }
                return l.0.id.uuidString > r.0.id.uuidString
            }
            .map { content($0.0) }
    }

    func testUF3SameOperationsGiveSameLookupsAndRanking() throws {
        // "UF3: the same 400 record, manual, forget and clear operations give the same lookups in Swift and Rust"
        let clock = Clock(t0)
        var s = swiftDict(url("swift.json"), clock)
        let r = try rustDict(url("rust.json"), t0)
        let keys = ["su3", "cl3", "ji3", "hk4", "en", "k"]
        let texts = ["你", "妳", "擬", "好", "號", "hello", "台語", "台灣", "幾"]
        let contexts = ["", "我想", "吃飯", "a", "今天", "台"]
        var seed: UInt64 = 0x5EED
        func next(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        let clearSteps: Set<Int> = [120, 260]
        var clears = 0, forgets = 0, tombstoned = 0, rankedChecks = 0
        for step in 0..<400 {
            clock.now += Double(1 + next(3) * 40_000) // seconds to about 1 day per step, never equal
            try r.setNow(now: clock.now)
            let k = keys[next(keys.count)], t = texts[next(texts.count)], c = contexts[next(contexts.count)]
            let op = next(20)
            if clearSteps.contains(step) {
                try s.clearAutoEntries(persist: false)
                try r.clearAutoEntries()
                XCTAssertEqual(s.autoEntryCount, 0, "step \(step)")
                XCTAssertEqual(r.autoEntryCount(), 0, "step \(step)")
                XCTAssertEqual(r.entryCount(), UInt64(s.listEntries().count), "manual entries survive clear")
                clears += 1
            } else if op == 0 {
                _ = try s.addManualEntry(keys: k, contextPrefix: c, text: t, language: UserDictionary.inferLanguage(of: t), persist: false)
                _ = try r.addManualEntry(keys: k, contextPrefix: c, text: t, language: UserDictionary.inferLanguage(of: t) == .zh ? .zh : .en, persist: false)
            } else if op == 1 {
                // Forget the same (keys, text, origin, context) entry in both; ids differ between the two stores.
                if let se = s.listEntries().first(where: { $0.keys == k }),
                   let re = r.listEntries().first(where: { $0.keys == se.keys && $0.text == se.text && $0.contextPrefix == se.contextPrefix && ($0.origin == .manual) == (se.origin == .manual) }) {
                    let tomb = next(2) == 0
                    XCTAssertTrue(try s.forget(entryID: se.id, addTombstone: tomb, persist: false))
                    XCTAssertTrue(try r.forget(entryId: re.id, addTombstone: tomb))
                    forgets += 1
                    tombstoned += tomb ? 1 : 0
                }
            } else {
                let a = try s.record(keys: k, text: t, precedingText: c, persist: false)
                let b = try r.record(keys: k, text: t, precedingText: c, persist: false)
                XCTAssertEqual(a == .blockedByTombstone, b == .blockedByTombstone, "step \(step)")
            }
            XCTAssertEqual(s.listEntries().count, Int(r.entryCount()), "step \(step)")
            XCTAssertEqual(s.listTombstones().count, r.listTombstones().count, "step \(step)")
            for qk in keys {
                for qc in contexts {
                    XCTAssertEqual(s.bestMatch(keys: qk, precedingText: qc)?.text, r.lookupText(keys: qk, precedingText: qc),
                                   "step \(step) \(qk) | \(qc)")
                }
            }
            if step % 50 == 49 || step == 399 {
                for qk in keys {
                    let expected = swiftRanked(s, qk, now: clock.now)
                    XCTAssertEqual(r.rankedEntries(keys: qk).map(content), expected, "step \(step) ranked \(qk)")
                    rankedChecks += expected.count
                }
            }
        }
        // The schedule really ran every operation kind, and ranking compared real, non-empty lists.
        XCTAssertEqual(clears, 2)
        XCTAssertGreaterThanOrEqual(forgets, 5)
        XCTAssertGreaterThanOrEqual(tombstoned, 1)
        XCTAssertGreaterThanOrEqual(rankedChecks, 40)
        assertSameTombstoneContent(s.listTombstones(), r.listTombstones())
    }

    /// Tombstones of two independent stores: same (keys, text, createdAt) in the same order; ids differ.
    private func assertSameTombstoneContent(_ s: [PersonalTombstone], _ r: [MemoryTombstone], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.map { "\($0.keys)|\($0.text)|\($0.createdAt.timeIntervalSince1970)" },
                       r.map { "\($0.keys)|\($0.text)|\($0.createdAt)" }, file: file, line: line)
    }

    func testUF4CorruptOrUnknownFilesFailWithoutTouchingTheFile() throws {
        // "UF4: corrupt JSON or an unknown version makes Rust open fail with a typed error and leaves the file unchanged"
        var invalidUTF8 = Data(#"{"version":2,"entries":[],"words":[],"tombstones":[],"foo":"x"}"#.utf8)
        invalidUTF8[invalidUTF8.firstIndex(of: UInt8(ascii: "x"))!] = 0xFF
        let cases: [(Data, TaipoCoreError)] = [
            (Data("{not json".utf8), .Corrupt),
            (Data(#"{"version": 3, "entries": []}"#.utf8), .UnsupportedVersion(version: 3)),
            (Data(#"{"version": 2, "entries": []}"#.utf8), .Corrupt), // missing required keys
            (invalidUTF8, .Corrupt),
        ]
        for (body, expected) in cases {
            try body.write(to: url())
            XCTAssertThrowsError(try TaipoUserDict.open(path: url().path)) { error in
                XCTAssertEqual(error as? TaipoCoreError, expected)
                XCTAssertFalse(String(describing: error).contains("not json"), "error carries no file content")
            }
            XCTAssertEqual(try bytes(url()), body, "file unchanged")
        }
        XCTAssertThrowsError(try TaipoUserDict.open(path: "")) { XCTAssertEqual($0 as? TaipoCoreError, .InvalidArgument(reason: "empty path")) }
        XCTAssertThrowsError(try TaipoUserDict.open(path: dir.path)) { error in
            guard case .Io = error as? TaipoCoreError else { return XCTFail("directory: \(error)") }
        }
    }

    func testUF4V1FileMigratesToTheSameDeterministicIds() throws {
        // "UF4: a Swift v1 user.json migrates to the same deterministic ids in Rust and Swift"
        let v1 = #"{"version":1,"choices":{"su3":"你","cl3":"好","hello":"hello"},"words":[{"text":"台語","language":"zh","keys":"x"}]}"#
        try Data(v1.utf8).write(to: url())
        let clock = Clock(t0)
        let s = swiftDict(url(), clock)
        let r = try rustDict(url(), t0)
        assertSameEntries(s.listEntries(), r.listEntries())
        XCTAssertEqual(r.entryCount(), 3)
        XCTAssertEqual(r.listEntries().map(\.createdAt), [t0, t0, t0], "migration time is the clock")
        XCTAssertEqual(try bytes(url()), Data(v1.utf8), "open does not rewrite the v1 file")
        // Rust writes the migrated file; Swift reads the same entries and words back.
        try r.save()
        let s2 = swiftDict(url(), clock)
        XCTAssertEqual(s2.diagnostics, [])
        assertSameEntries(s2.listEntries(), r.listEntries())
        XCTAssertEqual(s2.words.map(\.text), s.words.map(\.text))
        XCTAssertEqual(s2.words.map { $0.lastUsedAt?.timeIntervalSince1970 }, [t0])
    }

    // MARK: - Spec 048 limits and tie-breaks on one shared file (same ids on both sides)

    private func uuid(_ i: Int) -> String { String(format: "00000000-0000-4000-8000-%012X", i) }

    private func entryJSON(_ i: Int, keys: String, text: String, count: Int, last: Double, origin: String = "auto") -> String {
        #"{"contextPrefix":"","count":\#(count),"createdAt":\#(last),"distinctDays":1,"id":"\#(uuid(i))","keys":"\#(keys)","language":"zh","lastUsedAt":\#(last),"lastUsedDay":\#(Int(floor(last / 86_400))),"origin":"\#(origin)","text":"\#(text)"}"#
    }

    private func writeV2(entries: [String], tombstones: [String] = []) throws {
        try Data(#"{"entries":[\#(entries.joined(separator: ","))],"tombstones":[\#(tombstones.joined(separator: ","))],"version":2,"words":[]}"#.utf8)
            .write(to: url())
    }

    func testUF4AutoPruneAt2000KeepsTheSameEntriesAsSwift() throws {
        // "UF4: 2,000-entry auto prune drops the same entries as Swift, equal weight and time broken by uuid"
        var entries: [String] = []
        for i in 0..<1_990 { entries.append(entryJSON(i, keys: "k\(i)", text: "字\(i % 7)", count: 1 + i % 5, last: t0 - Double(i % 30) * 3_600)) }
        // 10 expired entries (weight < 0.25) and 20 equal-weight, equal-time entries at the cut.
        for i in 1_990..<2_000 { entries.append(entryJSON(i, keys: "old\(i)", text: "舊", count: 1, last: t0 - 90 * 86_400)) }
        for i in 2_000..<2_020 { entries.append(entryJSON(i, keys: "tie\(i)", text: "同", count: 1, last: t0 - 40 * 3_600)) }
        entries.append(entryJSON(9_999, keys: "m", text: "手動", count: 1, last: t0 - 400 * 86_400, origin: "manual"))
        try writeV2(entries: entries)
        let clock = Clock(t0)
        var s = swiftDict(url(), clock)
        let r = try rustDict(url(), t0)
        XCTAssertEqual(r.autoEntryCount(), 2_020)
        _ = try s.record(keys: "new", text: "新", persist: false)
        _ = try r.record(keys: "new", text: "新", precedingText: "", persist: false)
        XCTAssertEqual(s.autoEntryCount, 2_000)
        XCTAssertEqual(r.autoEntryCount(), 2_000)
        let swiftIds = Set(s.listEntries().filter { $0.keys != "new" }.map(\.id.uuidString))
        let rustIds = Set(r.listEntries().filter { $0.keys != "new" }.map(\.id))
        XCTAssertEqual(swiftIds, rustIds)
        XCTAssertTrue(rustIds.contains(uuid(9_999)), "manual entry never evicted")
        XCTAssertFalse(rustIds.contains(uuid(1_995)), "expired entry evicted")
    }

    func testUF4TombstoneCapAt500DropsTheSameOldestAsSwift() throws {
        // "UF4: the 500-tombstone cap drops the same oldest tombstones as Swift, equal times broken by uuid"
        var tombs: [String] = []
        for i in 0..<500 {
            let created = t0 - Double(i < 10 ? 50_000 : i) // ten tombstones share the oldest time
            tombs.append(#"{"createdAt":\#(created),"id":"\#(uuid(10_000 + i))","keys":"t\#(i)","text":"墓"}"#)
        }
        try writeV2(entries: [entryJSON(1, keys: "k", text: "忘", count: 1, last: t0)], tombstones: tombs)
        let clock = Clock(t0)
        var s = swiftDict(url(), clock)
        let r = try rustDict(url(), t0)
        let fixedTomb = UUID()
        XCTAssertTrue(try s.forget(entryID: UUID(uuidString: uuid(1))!, addTombstone: true, tombstoneID: fixedTomb, persist: false))
        XCTAssertTrue(try r.forget(entryId: uuid(1), addTombstone: true))
        XCTAssertEqual(r.listTombstones().count, 500)
        let swiftIds = Set(s.listTombstones().map(\.id.uuidString)).subtracting([fixedTomb.uuidString])
        let rustIds = Set(r.listTombstones().filter { $0.keys != "k" }.map(\.id))
        XCTAssertEqual(swiftIds, rustIds)
        XCTAssertFalse(rustIds.contains(uuid(10_000)), "the smallest uuid among the oldest is dropped")
    }

    func testUF4EqualWeightAndTimeBreaksTiesByUuidLikeSwift() throws {
        // "UF4: equal weight and equal lastUsedAt pick the same entry as Swift (larger uuid string)"
        try writeV2(entries: [
            entryJSON(0xA, keys: "k", text: "甲甲", count: 2, last: t0),
            entryJSON(0xC, keys: "k", text: "乙乙", count: 2, last: t0),
            entryJSON(0xB, keys: "k", text: "丙丙", count: 2, last: t0),
            entryJSON(0x1, keys: "k", text: "丁丁", count: 1, last: t0),
        ])
        let s = swiftDict(url(), Clock(t0))
        let r = try rustDict(url(), t0)
        XCTAssertEqual(s.bestMatch(keys: "k")?.id.uuidString, uuid(0xC))
        XCTAssertEqual(r.bestMatch(keys: "k", precedingText: "")?.id, uuid(0xC))
        XCTAssertEqual(r.rankedEntries(keys: "k").map(\.id), [uuid(0xC), uuid(0xB), uuid(0xA), uuid(0x1)])
    }

    // MARK: - Regression tests from the Gate-2 audit

    func testUF12NonFiniteClockIsRejectedAndTheFileStaysReadable() throws {
        // "UF12: setNow(NaN or infinity) throws InvalidTimestamp; user.json stays unchanged and reopens in Swift and Rust"
        let r = try rustDict(url(), t0)
        _ = try r.record(keys: "k", text: "字", precedingText: "", persist: true)
        let before = try bytes(url())
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try r.setNow(now: bad)) { XCTAssertEqual($0 as? TaipoCoreError, .InvalidTimestamp) }
            XCTAssertThrowsError(try TaipoUserDict.openWithClock(path: url().path, now: bad)) {
                XCTAssertEqual($0 as? TaipoCoreError, .InvalidTimestamp)
            }
        }
        XCTAssertEqual(try bytes(url()), before, "file unchanged")
        // The clock is still t0: recording again writes finite numbers only.
        _ = try r.record(keys: "k", text: "字", precedingText: "", persist: true)
        XCTAssertFalse(try String(contentsOf: url(), encoding: .utf8).contains("null"))
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listEntries().first?.count, 2)
        let s = swiftDict(url(), Clock(t0))
        XCTAssertEqual(s.diagnostics, [])
        XCTAssertEqual(s.listEntries().first?.lastUsedAt.timeIntervalSince1970, t0)
    }

    func testUF13StaleHandleSaveKeepsAnotherHandlesForget() throws {
        // "UF13: a stale handle's save keeps another handle's forget and tombstone (0 entries, 1 tombstone)"
        let a = try rustDict(url(), t0)
        guard case let .recorded(id) = try a.record(keys: "k", text: "秘密", precedingText: "", persist: true) else { return XCTFail() }
        let b = try rustDict(url(), t0 + 1)
        XCTAssertEqual(b.entryCount(), 1)
        XCTAssertTrue(try a.forget(entryId: id, addTombstone: true))
        try b.save()
        let reopened = try TaipoUserDict.open(path: url().path)
        XCTAssertEqual(reopened.entryCount(), 0)
        XCTAssertEqual(reopened.listTombstones().count, 1)
        let s = swiftDict(url(), Clock(t0 + 2))
        XCTAssertEqual(s.listEntries().count, 0)
        XCTAssertEqual(s.listTombstones().count, 1)
        XCTAssertEqual(try b.record(keys: "k", text: "秘密", precedingText: "", persist: false), .blockedByTombstone)
    }

    func testUF13FailedReloadBlocksSaveAndKeepsANewerFileByteForByte() throws {
        // "UF13: after reload fails on a version 3 file, save throws WriteBlocked and the file stays byte for byte"
        let r = try rustDict(url(), t0)
        _ = try r.record(keys: "k", text: "字", precedingText: "", persist: true)
        let v3 = Data(#"{"version":3,"entries":[],"newField":true}"#.utf8)
        try v3.write(to: url())
        XCTAssertThrowsError(try r.reload()) { XCTAssertEqual($0 as? TaipoCoreError, .UnsupportedVersion(version: 3)) }
        XCTAssertTrue(r.isWriteBlocked())
        XCTAssertThrowsError(try r.save()) { XCTAssertEqual($0 as? TaipoCoreError, .WriteBlocked) }
        XCTAssertThrowsError(try r.record(keys: "k", text: "字", precedingText: "", persist: true)) {
            XCTAssertEqual($0 as? TaipoCoreError, .WriteBlocked)
        }
        XCTAssertThrowsError(try r.resetAll()) { XCTAssertEqual($0 as? TaipoCoreError, .WriteBlocked) }
        XCTAssertThrowsError(try r.clearAutoEntries()) { XCTAssertEqual($0 as? TaipoCoreError, .WriteBlocked) }
        // A blocked persistent call changes neither the disk nor what this handle reads.
        XCTAssertEqual(r.entryCount(), 1)
        XCTAssertEqual(r.listEntries().map(\.count), [1])
        XCTAssertEqual(try bytes(url()), v3)
        // A stale handle that never reloaded also refuses to overwrite it.
        let corrupt = Data("{broken".utf8)
        let other = try rustDict(url("other.json"), t0)
        _ = try other.record(keys: "k", text: "字", precedingText: "", persist: true)
        try corrupt.write(to: url("other.json"))
        XCTAssertThrowsError(try other.save()) { XCTAssertEqual($0 as? TaipoCoreError, .Corrupt) }
        XCTAssertThrowsError(try other.save()) { XCTAssertEqual($0 as? TaipoCoreError, .WriteBlocked) }
        XCTAssertEqual(try bytes(url("other.json")), corrupt)
    }

    func testUF14CanonicallyEquivalentTextIsBlockedByTheTombstoneInSwiftAndRust() throws {
        // "UF14: record é, forget with tombstone, record e + U+0301: Swift and Rust both block it (0 entries, 1 tombstone)"
        let clock = Clock(t0)
        var s = swiftDict(url("swift.json"), clock)
        let r = try rustDict(url("rust.json"), t0)
        guard case let .recorded(sid) = try s.record(keys: "k", text: "\u{e9}") else { return XCTFail() }
        guard case let .recorded(rid) = try r.record(keys: "k", text: "\u{e9}", precedingText: "", persist: true) else { return XCTFail() }
        XCTAssertTrue(try s.forget(entryID: sid, addTombstone: true))
        XCTAssertTrue(try r.forget(entryId: rid, addTombstone: true))
        XCTAssertEqual(try s.record(keys: "k", text: "e\u{301}"), .blockedByTombstone)
        XCTAssertEqual(try r.record(keys: "k", text: "e\u{301}", precedingText: "", persist: true), .blockedByTombstone)
        XCTAssertEqual(s.listEntries().count, 0)
        XCTAssertEqual(r.entryCount(), 0)
        XCTAssertEqual(r.listTombstones().map(\.text), ["\u{e9}"], "tombstone keeps the original string")
        // Lookups and bumps use the same equivalence: an NFD query finds and bumps the NFC entry.
        _ = try s.record(keys: "caf\u{e9}", text: "Caf\u{e9}")
        _ = try s.record(keys: "cafe\u{301}", text: "Cafe\u{301}")
        _ = try r.record(keys: "caf\u{e9}", text: "Caf\u{e9}", precedingText: "", persist: false)
        _ = try r.record(keys: "cafe\u{301}", text: "Cafe\u{301}", precedingText: "", persist: false)
        XCTAssertEqual(s.listEntries().map(\.count), [2])
        XCTAssertEqual(r.listEntries().map(\.count), [2])
        XCTAssertEqual(r.lookupText(keys: "cafe\u{301}", precedingText: ""), s.bestMatch(keys: "cafe\u{301}")?.text)
    }

    func testUF15InvalidUtf8OversizedFilesAndCountOverflowAreHandled() throws {
        // "UF15: invalid UTF-8, an oversized file or a count of Int64.max never crash, never change the file"
        var body = Data(#"{"version":2,"entries":[],"words":[],"tombstones":[],"foo":"x"}"#.utf8)
        body[body.firstIndex(of: UInt8(ascii: "x"))!] = 0xFF
        try body.write(to: url())
        XCTAssertThrowsError(try TaipoUserDict.open(path: url().path)) { XCTAssertEqual($0 as? TaipoCoreError, .Corrupt) }
        XCTAssertEqual(try bytes(url()), body)

        FileManager.default.createFile(atPath: url("big.json").path, contents: nil)
        let h = try FileHandle(forWritingTo: url("big.json"))
        try h.truncate(atOffset: 16 * 1024 * 1024 + 1) // sparse
        try h.close()
        XCTAssertThrowsError(try TaipoUserDict.open(path: url("big.json").path)) { XCTAssertEqual($0 as? TaipoCoreError, .TooLarge) }

        try writeV2(entries: [entryJSON(1, keys: "k", text: "字詞", count: Int(Int64.max), last: t0)])
        let r = try rustDict(url(), t0 + 86_400)
        _ = try r.record(keys: "k", text: "字詞", precedingText: "", persist: true)
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listEntries().first?.count, Int64.max, "saturates, never wraps")
        try writeV2(entries: [entryJSON(1, keys: "k", text: "字詞", count: -1, last: t0)])
        XCTAssertThrowsError(try TaipoUserDict.open(path: url().path)) { XCTAssertEqual($0 as? TaipoCoreError, .Corrupt) }

        // A 4-million-character context is cut to its tail, not copied per call.
        let huge = String(repeating: "a", count: 4_000_000) + "吃飯"
        _ = try r.addManualEntry(keys: "c", contextPrefix: "吃飯", text: "情境", language: .zh, persist: false)
        let start = Date()
        for _ in 0..<100 { XCTAssertEqual(r.lookupText(keys: "c", precedingText: huge), "情境") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }

    func testUF17PersistentRecordAndManualAddReturnTheEntryThatSurvivedTheMerge() throws {
        // "UF17: two handles learn the same word in either order; the returned id is the surviving one and forget(id) works"
        for (first, second) in [(200.0, 100.0), (100.0, 200.0)] {
            for manual in [false, true] {
                let u = url("survivor-\(Int(first))-\(manual).json")
                let h1 = try TaipoUserDict.openWithClock(path: u.path, now: first)
                let h2 = try TaipoUserDict.openWithClock(path: u.path, now: second)
                func learn(_ h: TaipoUserDict) throws -> String {
                    if manual { return try h.addManualEntry(keys: "k", contextPrefix: "", text: "word", language: .en, persist: true).id }
                    guard case let .recorded(id) = try h.record(keys: "k", text: "word", precedingText: "", persist: true) else {
                        XCTFail("blocked"); return ""
                    }
                    return id
                }
                _ = try learn(h1)
                let id = try learn(h2)
                XCTAssertEqual(try TaipoUserDict.open(path: u.path).listEntries().map(\.id), [id], "\(first) \(second) \(manual)")
                XCTAssertTrue(try h2.forget(entryId: id, addTombstone: true), "\(first) \(second) \(manual)")
                let reopened = try TaipoUserDict.open(path: u.path)
                XCTAssertEqual(reopened.entryCount(), 0, "\(first) \(second) \(manual)")
                XCTAssertEqual(reopened.listTombstones().count, 1, "\(first) \(second) \(manual)")
            }
        }
    }

    func testUF17StalePersistentRecordReportsAnotherHandlesTombstone() throws {
        // "UF17: A forgets with a tombstone, stale B records the word with persist: B gets blockedByTombstone (0 entries, 1 tombstone)"
        let a = try rustDict(url(), 200)
        let b = try rustDict(url(), 100)
        guard case let .recorded(id) = try a.record(keys: "k", text: "word", precedingText: "", persist: true) else { return XCTFail() }
        XCTAssertTrue(try a.forget(entryId: id, addTombstone: true))
        XCTAssertEqual(try b.record(keys: "k", text: "word", precedingText: "", persist: true), .blockedByTombstone)
        let reopened = try TaipoUserDict.open(path: url().path)
        XCTAssertEqual(reopened.entryCount(), 0)
        XCTAssertEqual(reopened.listTombstones().count, 1)
        let s = swiftDict(url(), Clock(t0))
        XCTAssertEqual(s.listEntries().count, 0)
        XCTAssertEqual(s.listTombstones().count, 1)
    }

    func testUF17PersistentWriteAfterAnotherHandlesPlainDeleteReturnsAnEntryOnDisk() throws {
        // "UF17: A deletes without a tombstone (forget, clearAutoEntries, resetAll), stale B writes: the returned id is on disk and forget works"
        for how in ["forget", "clearAuto", "resetAll"] {
            for manual in [false, true] {
                let tag = "\(how) manual=\(manual)"
                let u = url("plain-\(how)-\(manual).json")
                func learn(_ h: TaipoUserDict) throws -> String {
                    if manual { return try h.addManualEntry(keys: "k", contextPrefix: "", text: "word", language: .en, persist: true).id }
                    guard case let .recorded(id) = try h.record(keys: "k", text: "word", precedingText: "", persist: true) else {
                        XCTFail("\(tag): blocked"); return ""
                    }
                    return id
                }
                let a = try rustDict(u, 200)
                let x = try learn(a)
                let b = try rustDict(u, 300) // B has seen X
                switch how {
                case "forget": XCTAssertTrue(try a.forget(entryId: x, addTombstone: false), tag)
                case "clearAuto": try a.clearAutoEntries()
                default: try a.resetAll()
                }
                let keptByA = how == "clearAuto" && manual // clearing automatic entries keeps manual ones
                XCTAssertEqual(a.entryCount(), keptByA ? 1 : 0, tag)
                let id = try learn(b)
                let disk = try TaipoUserDict.open(path: u.path).listEntries()
                XCTAssertEqual(disk.map(\.id), [id], "\(tag): the returned id is on disk")
                XCTAssertEqual(disk.map(\.count), [keptByA ? 2 : 1], "\(tag): a deleted history does not come back")
                XCTAssertTrue(try b.forget(entryId: id, addTombstone: true), tag)
                let reopened = try TaipoUserDict.open(path: u.path)
                XCTAssertEqual(reopened.entryCount(), 0, tag)
                XCTAssertEqual(reopened.listTombstones().count, 1, tag)
                let s = swiftDict(u, Clock(300))
                XCTAssertEqual(s.listEntries().count, 0, tag)
                XCTAssertEqual(s.listTombstones().count, 1, tag)
            }
        }
    }

    func testUF18SaveOver16MiBFailsBeforeWritingAndKeepsTheFile() throws {
        // "UF18: a save whose output is over 16 MiB throws TooLarge, writes nothing, and the original file reopens"
        let limit = 16 * 1024 * 1024
        let r = try rustDict(url(), t0)
        _ = try r.record(keys: "k", text: "prior", precedingText: "", persist: true)
        let before = try bytes(url())
        let huge = String(repeating: "a", count: limit)
        XCTAssertThrowsError(try r.record(keys: "big", text: huge, precedingText: "", persist: true)) {
            XCTAssertEqual($0 as? TaipoCoreError, .TooLarge)
        }
        XCTAssertThrowsError(try r.addManualEntry(keys: "big", contextPrefix: "", text: huge, language: .en, persist: true)) {
            XCTAssertEqual($0 as? TaipoCoreError, .TooLarge)
        }
        XCTAssertEqual(try bytes(url()), before)
        XCTAssertEqual(r.entryCount(), 1, "the rejected entry is rolled back")
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listEntries().map(\.text), ["prior"])

        // A compact 16,777,211-byte file opens; pretty-printing it on save would pass the limit.
        let template = { (text: String) in
            #"{"entries":[\#(self.entryJSON(1, keys: "k", text: text, count: 1, last: self.t0))],"tombstones":[],"version":2,"words":[]}"#
        }
        let body = Data(template(String(repeating: "a", count: 16_777_211 - template("").utf8.count)).utf8)
        XCTAssertEqual(body.count, 16_777_211)
        try body.write(to: url("compact.json"))
        let c = try rustDict(url("compact.json"), t0)
        XCTAssertEqual(c.entryCount(), 1)
        XCTAssertThrowsError(try c.save()) { XCTAssertEqual($0 as? TaipoCoreError, .TooLarge) }
        XCTAssertEqual(try bytes(url("compact.json")), body)
        XCTAssertEqual(try TaipoUserDict.open(path: url("compact.json").path).entryCount(), 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(leftovers, [], "no temp file left")
    }

    // Two handles on one file (UF30-UF40). linux/rust/taipo-core/tests/personal_memory_tla_trace.rs has the same cases
    // with real processes; these check them through UniFFI.

    private func learn(_ d: TaipoUserDict, _ text: String) throws -> String {
        guard case let .recorded(id) = try d.record(keys: "k", text: text, precedingText: "", persist: true) else {
            XCTFail("\(text): blocked"); return ""
        }
        return id
    }

    private func texts() throws -> [String] { try TaipoUserDict.open(path: url().path).listEntries().map(\.text).sorted() }

    /// Runs `body` while another file descriptor holds the directory lock.
    private func whileLocked(_ body: () throws -> Void) throws {
        let fd = Darwin.open(dir.path, O_RDONLY)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer { close(fd) }
        try body()
    }

    private func assertTimesOut<T>(_ body: @autoclosure () throws -> T, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? TaipoCoreError, .Io(kind: "TimedOut"), line: line) }
    }

    func testUF30DeadWritersTempFileIsRemoved() throws {
        // "UF30: a temp file of a dead writer is gone after open, reload, save and resetAll, but stays while the lock is held"
        let d = try rustDict(url(), t0)
        _ = try learn(d, "word")
        let orphan = url(".user.json.0123456789abcdef.tmp")
        let steps: [() throws -> Void] = [{ _ = try self.rustDict(self.url(), self.t0) }, { try d.reload() }, { try d.save() },
                                          { try d.resetAll() }]
        for (i, step) in steps.enumerated() {
            try Data("secret".utf8).write(to: orphan)
            if i == 0 {
                try whileLocked {
                    assertTimesOut(try rustDict(url(), t0))
                    XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
                }
            }
            try step()
            XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "step \(i)")
        }
    }

    func testUF31ResetAndClearAreOnDiskAtOnceAndDeleteNothingLater() throws {
        // "UF31: B resets or clears: the file has no word when the call returns; A adds a word and uses an old one again, B learns: all three stay"
        for reset in [true, false] {
            try? FileManager.default.removeItem(at: url())
            let a = try rustDict(url(), t0)
            for t in ["old", "again"] { _ = try learn(a, t) }
            let b = try rustDict(url(), t0 + 1)
            if reset { try b.resetAll() } else { try b.clearAutoEntries() }
            XCTAssertEqual(try texts(), [], "reset=\(reset)")
            for t in ["again", "new"] { _ = try learn(a, t) }
            _ = try learn(b, "mine")
            XCTAssertEqual(try texts(), ["again", "mine", "new"], "reset=\(reset)")
        }
    }

    func testUF32FailedDeletesChangeNothing() throws {
        // "UF32: resetAll, clearAutoEntries, forget and removeTombstone time out: memory and disk stay, and a later save deletes nothing"
        let d = try rustDict(url(), t0)
        XCTAssertTrue(try d.forget(entryId: try learn(d, "never"), addTombstone: true))
        let id = try learn(d, "word")
        let tombstone = try XCTUnwrap(d.listTombstones().first?.id)
        let (entries, tombstones, file) = (d.listEntries(), d.listTombstones(), try bytes(url()))
        try whileLocked {
            assertTimesOut(try d.resetAll())
            assertTimesOut(try d.clearAutoEntries())
            assertTimesOut(try d.forget(entryId: id, addTombstone: true))
            assertTimesOut(try d.removeTombstone(tombstoneId: tombstone))
        }
        XCTAssertEqual(d.listEntries(), entries)
        XCTAssertEqual(d.listTombstones(), tombstones)
        try d.save()
        XCTAssertEqual(try bytes(url()), file)
    }

    func testUF33DeletesFollowTheWordWhenItsIDHasChanged() throws {
        // "UF33: B's entry or tombstone has replaced the one A knows: A's forget and removeTombstone still remove the word; a second call is false"
        let a = try rustDict(url(), t0)
        let old = try learn(a, "word")
        let b = try rustDict(url(), t0 + 1)
        XCTAssertTrue(try b.forget(entryId: old, addTombstone: false))
        let new = try learn(b, "word")
        XCTAssertNotEqual(old, new)
        XCTAssertTrue(try a.forget(entryId: old, addTombstone: true))
        XCTAssertEqual(try texts(), [])
        let first = try XCTUnwrap(a.listTombstones().first?.id)
        XCTAssertTrue(try b.forget(entryId: new, addTombstone: true)) // replaces the tombstone
        XCTAssertTrue(try a.removeTombstone(tombstoneId: first))
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listTombstones(), [])
        let before = try bytes(url())
        XCTAssertFalse(try b.removeTombstone(tombstoneId: try XCTUnwrap(b.listTombstones().first?.id)))
        XCTAssertEqual(b.listTombstones(), [])
        XCTAssertEqual(try bytes(url()), before)
    }

    func testUF34RemovedTombstoneDoesNotBlockAStaleHandle() throws {
        // "UF34: A removes a tombstone, stale B records the word: it is learned, and B's unsaved entry is still there"
        let a = try rustDict(url(), t0)
        XCTAssertTrue(try a.forget(entryId: try learn(a, "word"), addTombstone: true))
        let b = try rustDict(url(), t0 + 1)
        _ = try b.record(keys: "k", text: "unsaved", precedingText: "", persist: false)
        XCTAssertEqual(try b.record(keys: "k", text: "word", precedingText: "", persist: true), .blockedByTombstone)
        XCTAssertTrue(try a.removeTombstone(tombstoneId: try XCTUnwrap(a.listTombstones().first?.id)))
        _ = try learn(b, "word")
        XCTAssertEqual(try texts(), ["unsaved", "word"])
    }

    func testUF35ClearAutoCoversEntriesThisHandleHasNotLoaded() throws {
        // "UF35: B clears automatic entries it has not loaded; manual entries and tombstones stay, and so does what A learns later"
        let (a, b) = (try rustDict(url(), t0), try rustDict(url(), t0))
        XCTAssertTrue(try a.forget(entryId: try learn(a, "never"), addTombstone: true))
        _ = try learn(a, "auto")
        _ = try a.addManualEntry(keys: "k", contextPrefix: "", text: "manual", language: .en, persist: true)
        try b.clearAutoEntries()
        XCTAssertEqual(try texts(), ["manual"])
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listTombstones().map(\.text), ["never"])
        _ = try learn(a, "auto")
        try b.save()
        XCTAssertEqual(try texts(), ["auto", "manual"])
    }

    func testUF35ClearAutoKeepsAManualWordThatThisHandleLearnedAutomatically() throws {
        // "UF35: B learned a word automatically and has not saved it, A adds the same word by hand, B clears: the manual entry and the manual word stay"
        let (a, b) = (try rustDict(url(), t0 + 100), try rustDict(url(), t0))
        let word = MemoryWord(text: "x", language: .en, keys: "k", origin: .manual, lastUsedAt: t0 + 100)
        _ = try b.record(keys: "k", text: "x", precedingText: "", persist: false, newWord: word)
        _ = try a.addManualEntry(keys: "k", contextPrefix: "", text: "x", language: .en, persist: true, newWord: word)
        try b.clearAutoEntries()
        let d = try TaipoUserDict.open(path: url().path)
        XCTAssertEqual(d.listEntries().map(\.origin), [.manual])
        XCTAssertEqual(d.listWords(), [word])
        // The word is manual, not only still there: another clear keeps it too.
        try d.clearAutoEntries()
        XCTAssertEqual(try TaipoUserDict.open(path: url().path).listWords(), [word])
    }

    func testUF37ANewTombstoneIsNeverTheOneTheCapEvicts() throws {
        // "UF37: 500 tombstones are on disk, a handle whose clock is behind forgets a word with a tombstone: true, 500 tombstones, and the word is blocked after reopening"
        let a = try rustDict(url(), t0 + 100)
        try writeV2(entries: [], tombstones: (0..<500).map { #"{"createdAt":\#(t0 + 100),"id":"\#(uuid(10_000 + $0))","keys":"k","text":"w\#($0)"}"# })
        try a.reload()
        let x = try learn(a, "x")
        let b = try rustDict(url(), t0)
        XCTAssertTrue(try a.forget(entryId: x, addTombstone: false))
        XCTAssertTrue(try b.forget(entryId: x, addTombstone: true))
        XCTAssertTrue(try b.forget(entryId: try learn(b, "y"), addTombstone: true))
        let d = try TaipoUserDict.open(path: url().path)
        XCTAssertEqual(d.listTombstones().count, 500)
        for t in ["x", "y"] {
            XCTAssertEqual(try d.record(keys: "k", text: t, precedingText: "", persist: true), .blockedByTombstone, t)
        }
    }

    func testUF37TwoHandlesThatForgetOneWordKeepItsLaterTime() throws {
        // "UF37: at 500 tombstones A and then B, whose clock is behind, forget the same word with a tombstone: its time does not go back, and it is still blocked after one and two more tombstones"
        for later in [["y"], ["y", "z"]] {
            try? FileManager.default.removeItem(at: url())
            let a = try rustDict(url(), t0 + 100)
            try writeV2(entries: [], tombstones: (0..<500).map { #"{"createdAt":\#(t0 + 100),"id":"\#(uuid(10_000 + $0))","keys":"k","text":"w\#($0)"}"# })
            try a.reload()
            let x = try learn(a, "x")
            let b = try rustDict(url(), t0)
            XCTAssertTrue(try a.forget(entryId: x, addTombstone: true))
            let before = try XCTUnwrap(a.listTombstones().first { $0.text == "x" }).createdAt
            XCTAssertTrue(try b.forget(entryId: x, addTombstone: true))
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(b.listTombstones().first { $0.text == "x" }).createdAt, before)
            for t in later { XCTAssertTrue(try b.forget(entryId: try learn(b, t), addTombstone: true)) }
            let d = try TaipoUserDict.open(path: url().path)
            XCTAssertEqual(d.listTombstones().count, 500)
            for t in ["x"] + later {
                XCTAssertEqual(try d.record(keys: "k", text: t, precedingText: "", persist: true), .blockedByTombstone, t)
            }
        }
    }

    func testUF38ATombstoneWrittenAgainUnderItsIDSurvivesAnotherHandle() throws {
        // "UF38: B has the tombstone in memory or has reset the file, A writes it again with the same UUID and a later, equal or earlier clock, B saves: the word is still blocked and the time did not go back"
        for reset in [false, true] {
            for clock in [t0 + 100, t0, t0 - 100] {
                try? FileManager.default.removeItem(at: url())
                let a = try rustDict(url(), t0)
                XCTAssertTrue(try a.forget(entryId: try learn(a, "x"), addTombstone: true, tombstoneId: uuid(77)))
                let b = try rustDict(url(), t0)
                if reset { try b.resetAll() }
                try a.setNow(now: clock)
                let manual = try a.addManualEntry(keys: "k", contextPrefix: "", text: "x", language: .en, persist: true)
                XCTAssertTrue(try a.forget(entryId: manual.id, addTombstone: true, tombstoneId: uuid(77)))
                try b.save()
                let d = try TaipoUserDict.open(path: url().path)
                XCTAssertEqual(d.listTombstones().map(\.createdAt), [reset ? clock : max(clock, t0)])
                XCTAssertEqual(try d.record(keys: "k", text: "x", precedingText: "", persist: true), .blockedByTombstone)
            }
        }
    }

    func testUF40EveryDeleteIsOnDiskWhenItReturns() throws {
        // "UF40: after each of forget, removeTombstone, clearAutoEntries and resetAll, with no save: the file shows the result, and the save of another handle does not undo it"
        let a = try rustDict(url(), t0), stale = try rustDict(url(), t0 + 100)
        func disk(_ auto: [String], _ manual: [String], _ never: [String], _ step: String) throws {
            for name in ["after the call", "after another handle's save"] {
                let d = try TaipoUserDict.open(path: url().path)
                XCTAssertEqual(d.listEntries().filter { $0.origin == .auto }.map(\.text).sorted(), auto, "\(step) \(name)")
                XCTAssertEqual(d.listEntries().filter { $0.origin == .manual }.map(\.text), manual, "\(step) \(name)")
                XCTAssertEqual(d.listTombstones().map(\.text), never, "\(step) \(name)")
                try stale.save()
            }
        }
        let x = try learn(a, "x"), y = try learn(a, "y")
        _ = try learn(a, "z")
        _ = try a.addManualEntry(keys: "k", contextPrefix: "", text: "m", language: .en, persist: true)
        try stale.reload()
        XCTAssertTrue(try a.forget(entryId: y, addTombstone: false))
        try disk(["x", "z"], ["m"], [], "forget")
        XCTAssertTrue(try a.forget(entryId: x, addTombstone: true))
        try disk(["z"], ["m"], ["x"], "forget with a tombstone")
        try a.clearAutoEntries()
        try disk([], ["m"], ["x"], "clear")
        XCTAssertTrue(try a.removeTombstone(tombstoneId: try XCTUnwrap(a.listTombstones().first?.id)))
        try disk([], ["m"], [], "remove the tombstone")
        try a.resetAll()
        try disk([], [], [], "reset")
    }

    func testUF39TimesReadBackExactly() throws {
        // "UF39: times with many decimals read back as the same f64"
        for i in 0..<100 {
            try? FileManager.default.removeItem(at: url())
            let now = t0 + Double(i) * 12_345.678_912_3
            let a = try rustDict(url(), now)
            XCTAssertTrue(try a.forget(entryId: try learn(a, "never"), addTombstone: true))
            _ = try learn(a, "word")
            let other = try TaipoUserDict.open(path: url().path)
            XCTAssertEqual(other.listTombstones().map(\.createdAt), [now])
            XCTAssertEqual(other.listEntries(), a.listEntries())
        }
    }
}
