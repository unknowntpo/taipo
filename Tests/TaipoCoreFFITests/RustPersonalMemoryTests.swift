// Spec 062 Behaviors 8 and 9 with the real Rust store: the same `Decoder` calls on Swift and on Rust, and the
// device checks. Runs only in the opt-in package (see UserDictParityTests.swift). Temporary files only.
import Foundation
import TaipoCore
import TaipoIME
import TaipoRustCore
import XCTest

final class RustPersonalMemoryTests: XCTestCase {
    private var dir: URL!
    private let lexicon = Result { try Lexicon.bundled() }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ffi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
    private func provider(on: Bool = true, secure: @escaping () -> Bool = { false }) -> PersonalMemoryProvider {
        .rust(isEnabled: { on }, isSecureInput: secure)
    }

    private struct Row: Equatable {
        let keys, context, text, origin: String, count, days: Int
        init(_ e: PersonalEntry) {
            (keys, context, text) = (e.keys, e.contextPrefix, e.text)
            (origin, count, days) = (e.origin.rawValue, e.count, e.distinctDays)
        }
    }

    func testUF25DecoderGivesTheSameResultsOnSwiftAndRust() throws {
        // "UF25: the same learn, manual, forget and clear calls give the same entries, words and candidates on both stores"
        final class Clock { var t = Date(timeIntervalSince1970: 1_765_000_000) }
        let clock = Clock()
        let s = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("swift.json"), now: { clock.t })
        let r = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("rust.json"), now: { clock.t }, personalMemory: provider())
        XCTAssertFalse(s.usesRustPersonalMemory)
        XCTAssertTrue(r.usesRustPersonalMemory)
        func both(_ step: String, _ body: (Decoder) throws -> Void) throws {
            clock.t += 3_600 * 13
            try body(s)
            try body(r)
            XCTAssertEqual(s.listPersonalEntries().map(Row.init), r.listPersonalEntries().map(Row.init), step)
            XCTAssertEqual(s.listPersonalTombstones().map(\.text), r.listPersonalTombstones().map(\.text), step)
            XCTAssertEqual(s.hasPreservedPersonalData, r.hasPreservedPersonalData, step)
            XCTAssertEqual(s.hasPersonalEntries, r.hasPersonalEntries, step)
            for keys in ["su3cl3", "up ", "wj06", "taipoo", "g4cl3", "ji3"] {
                for before in ["", "我想", "x"] {
                    XCTAssertEqual(s.candidates(for: keys, previousLanguage: nil, precedingText: before),
                                   r.candidates(for: keys, previousLanguage: nil, precedingText: before), "\(step) \(keys) \(before)")
                }
            }
        }
        try both("learn") { try $0.learn(input: "su3cl3", chosen: "妳好", precedingText: "我想") }
        try both("again") { try $0.learn(input: "su3cl3", chosen: "妳好", precedingText: "我想") }
        try both("new word") { try $0.learn(input: "taipoo", chosen: "Taipoo") }
        XCTAssertTrue(r.candidates(for: "taipo", previousLanguage: nil).contains { $0.text == "Taipoo" }, "the word list reaches the decoder")
        for _ in 0..<3 { try both("single") { try $0.learn(input: "up ", chosen: "音") } }
        try both("manual") { try $0.addManualEntry(keys: "wj06", text: "糰", language: .zh) }
        try both("forget") { d in
            let id = try XCTUnwrap(d.listPersonalEntries().first { $0.text == "妳好" }?.id)
            XCTAssertTrue(try d.forget(entryID: id, addTombstone: true))
        }
        try both("blocked") { XCTAssertEqual(try $0.learn(input: "su3cl3", chosen: "妳好"), .blockedByTombstone) }
        try both("allow") { d in
            let id = try XCTUnwrap(d.listPersonalTombstones().first?.id)
            XCTAssertTrue(try d.removeTombstone(id: id))
        }
        // Swift reads what Rust wrote, entries and words.
        let back = UserDictionary(url: url("rust.json"))
        XCTAssertEqual(back.diagnostics, [])
        XCTAssertEqual(back.listEntries(), r.listPersonalEntries())
        XCTAssertEqual(back.words, UserDictionary(url: url("swift.json")).words)
        try both("clear") { $0.clearUserDictionary() }
        try both("reset") { $0.resetAllUserDictionary() }
        XCTAssertEqual(r.listPersonalEntries(), [])
    }

    func testUF24TwoProcessesOnOneFileFollowEachOther() throws {
        // "UF24: Settings forgets with a tombstone while the input method holds the entry; the next learn is blocked"
        let ime = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("user.json"), personalMemory: provider())
        try ime.learn(input: "up ", chosen: "音")
        try ime.learn(input: "su3cl3", chosen: "妳好")
        var settings = provider().open(url: url("user.json"))
        let id = try XCTUnwrap(settings.listEntries().first { $0.text == "音" }?.id)
        let tombstone = UUID()
        XCTAssertTrue(try settings.forget(entryID: id, addTombstone: true, tombstoneID: tombstone, persist: true))
        XCTAssertEqual(try ime.learn(input: "up ", chosen: "音"), .blockedByTombstone, "even before the sync event")
        try ime.applySyncEvent(.init(opcode: .forgetWithTombstone, entryID: id, tombstoneID: tombstone))
        XCTAssertEqual(ime.listPersonalTombstones().map(\.id), [tombstone])
        XCTAssertEqual(ime.listPersonalEntries().map(\.text), ["妳好"])
    }

    func testUF41AResetEventNeverWipesTheFile() throws {
        // "UF41: Settings writes a word after a reset; the late reset event makes the input method read the file, which stays the same, byte for byte"
        let ime = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("user.json"), personalMemory: provider())
        try ime.learn(input: "up ", chosen: "音")
        var settings = provider().open(url: url("user.json"))
        try settings.resetAll(persist: true)
        _ = try settings.addManualEntry(keys: "ji3", contextPrefix: "", text: "婐", language: .zh, newWord: nil, persist: true)
        let before = try Data(contentsOf: url("user.json"))
        try ime.applySyncEvent(.init(opcode: .resetAll))
        XCTAssertEqual(try Data(contentsOf: url("user.json")), before)
        XCTAssertEqual(ime.listPersonalEntries().map(\.text), ["婐"])
    }

    func testUF41ALateResetNotificationLeavesTheFileAndItsBackup() throws {
        // "UF41: Settings resets, another process adds a word, the reset notification comes late and twice: both files stay the same, byte for byte, and Rust reads the word"
        let (file, backup) = (url("user.json"), url("user.json.pre-rust.bak"))
        let removeFile: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
        let ime = try Decoder(lexicon: lexicon.get(), userDictionaryURL: file, personalMemory: provider())
        try ime.learn(input: "up ", chosen: "音")
        try UserDictionaryStore.resetAll(at: file, remove: removeFile, notify: {})
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])

        // A Swift writer first, so that the Rust write makes a real backup.
        try UserDictionaryStore.addManualEntry(keys: "wj06", text: "糰", language: .zh, at: file, notify: { _ in })
        try UserDictionaryStore.addManualEntry(keys: "ji3", text: "婐", language: .zh, at: file, memory: provider(), notify: { _ in })
        let before = try [file, backup].map { try Data(contentsOf: $0) }
        for _ in 0..<2 {
            var removed: [String] = []
            try UserDictionaryStore.receive(.init(opcode: .resetAll), decoder: ime, at: file, memory: provider(),
                                            remove: { removed.append($0.lastPathComponent); try removeFile($0) })
            XCTAssertEqual(removed, [])
            XCTAssertEqual([file, backup].map { try? Data(contentsOf: $0) }, before)
            XCTAssertEqual(Set(ime.listPersonalEntries().map(\.text)), ["糰", "婐"])
        }
    }

    func testUF22SecureInputNeverReachesRust() throws {
        // "UF22: record under Secure Input throws and leaves no file"
        let d = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("user.json"), personalMemory: provider(secure: { true }))
        XCTAssertThrowsError(try d.learn(input: "up ", chosen: "音")) { XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput) }
        XCTAssertFalse(d.hasPersonalEntries)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testUF23UnreadableFileIsLeftAlone() throws {
        // "UF23: a version 3 file is not moved, not backed up and not written; typing goes on"
        let newer = Data(#"{"version":3}"#.utf8)
        try newer.write(to: url("user.json"))
        let d = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("user.json"), personalMemory: provider())
        XCTAssertEqual(d.diagnostics.count, 1)
        XCTAssertThrowsError(try d.learn(input: "up ", chosen: "音")) { XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable) }
        XCTAssertFalse(d.candidates(for: "su3cl3", previousLanguage: nil).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["user.json"])
        XCTAssertEqual(try Data(contentsOf: url("user.json")), newer)
    }

    func testUF21AFolderAtTheBackupPathStopsTheWrite() throws {
        // "UF21: an empty folder named user.json.pre-rust.bak → record(persist: true) throws and user.json is the same, byte for byte"
        var swift = UserDictionary(url: url("user.json"))
        _ = try swift.record(keys: "su3cl3", text: "妳好")
        let before = try Data(contentsOf: url("user.json"))
        let backup = url("user.json.pre-rust.bak")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        var store = provider().open(url: url("user.json"))
        XCTAssertFalse(store is UserDictionary)
        XCTAssertThrowsError(try store.record(keys: "up ", text: "音", precedingText: "", language: .zh, newWord: nil, persist: true)) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .backupFailed(errno: EEXIST))
        }
        XCTAssertEqual(try Data(contentsOf: url("user.json")), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backup.path), [])
        // With the folder gone the same store makes a real copy and writes.
        try FileManager.default.removeItem(at: backup)
        _ = try store.record(keys: "up ", text: "音", precedingText: "", language: .zh, newWord: nil, persist: true)
        XCTAssertEqual(try Data(contentsOf: backup), before)
    }

    func testUF19AHeldFolderLockGivesAnErrorInsteadOfAHang() throws {
        // "UF19: another process holds the folder lock → the write fails after about 2 s and the file stays the same"
        let d = try Decoder(lexicon: lexicon.get(), userDictionaryURL: url("user.json"), personalMemory: provider())
        try d.learn(input: "su3cl3", chosen: "妳好")
        let before = try Data(contentsOf: url("user.json"))
        let held = open(dir.path, O_RDONLY)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        let start = Date()
        XCTAssertThrowsError(try d.learn(input: "up ", chosen: "音"))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertEqual(try Data(contentsOf: url("user.json")), before)
        flock(held, LOCK_UN)
        try d.learn(input: "up ", chosen: "音")
        XCTAssertEqual(d.listPersonalEntries().count, 2)
    }

    func testUF26AppChecksPassAndLeaveNothingBehind() throws {
        // "UF26: 20 of 20 concurrent writes survive, NFD is blocked, HSB math works, and the folder is gone after"
        let personal = Data(#"{"version":2,"entries":[],"words":[],"tombstones":[]}"#.utf8)
        try personal.write(to: url("user.json"))
        let checks = RustCoreProbe.appChecks(container: dir)
        XCTAssertEqual(checks.map(\.name), ["flock", "concurrency", "tombstone", "dictionary", "lookup", "hsb"])
        XCTAssertEqual(checks.filter { !$0.passed }, [])
        XCTAssertEqual(checks[1].detail, "20/20 saved, 0 stray files")
        XCTAssertEqual(RustCoreProbe.keyboardChecks(container: dir).filter { !$0.passed }, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["user.json"])
        XCTAssertEqual(try Data(contentsOf: url("user.json")), personal)
    }

    func testUF26AFolderThatCannotBeWrittenGivesTheErrnoAndACancelledRunStops() throws {
        // "UF26: no permission gives the errno; a run the system cancels takes no more locks"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        XCTAssertEqual(RustCoreProbe.keyboardChecks(container: dir), [RustCoreCheck("folder", false, "mkdir errno 13 (EACCES)")])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertEqual(RustCoreProbe.flockCheck(url("missing")).detail, "open errno 2 (ENOENT)")
        let held = open(dir.path, O_RDONLY)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        XCTAssertEqual(RustCoreProbe.flockCheck(dir).detail, "flock errno 35 (EWOULDBLOCK)")
        let cancelled = RustCoreProbe.appChecks(container: dir, isCancelled: { true })
        XCTAssertEqual(cancelled.first { $0.name == "concurrency" }?.passed, false)
    }

    private static let appCheckNames = ["flock", "concurrency", "tombstone", "dictionary", "lookup", "hsb"]

    func testUF26ARunCancelledBeforeItStartsTouchesNothing() throws {
        // "UF26: cancelled from the start → no check passes, no lock, no file"
        let cancelled = RustCoreProbe.appChecks(container: dir, isCancelled: { true })
        XCTAssertEqual(cancelled, Self.appCheckNames.map { RustCoreCheck($0, false, "cancelled") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testUF26ARunCancelledInTheMiddleStopsThereAndCleansUp() throws {
        // "UF26: cancelled at the n-th question → what passed before stays, all after is cancelled, the folder is gone"
        final class Countdown: @unchecked Sendable {
            private let lock = NSLock()
            private var left: Int
            init(_ n: Int) { left = n }
            /// `true` once only, at the n-th call: the probe must remember it.
            func next() -> Bool { lock.withLock { left -= 1; return left == 0 } }
        }
        var passedCounts = Set<Int>()
        // A full run asks 88 times; the last question comes before "hsb".
        for n in [1, 2, 3, 4, 5, 6, 12, 28, 30, 32, 34, 36, 40, 80, 88] {
            let countdown = Countdown(n)
            let checks = RustCoreProbe.appChecks(container: dir, isCancelled: { countdown.next() })
            XCTAssertEqual(checks.map(\.name), Self.appCheckNames, "\(n)")
            let passed = checks.prefix { $0.passed }.count
            passedCounts.insert(passed)
            XCTAssertLessThan(passed, checks.count, "\(n)")
            XCTAssertEqual(checks.dropFirst(passed).map(\.detail), Array(repeating: "cancelled", count: checks.count - passed), "\(n)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "\(n)")
        }
        XCTAssertTrue(passedCounts.isSuperset(of: [0, 1, 2, 3, 5]), "\(passedCounts)")
    }
}
