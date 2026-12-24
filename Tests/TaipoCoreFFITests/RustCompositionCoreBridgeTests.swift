// Spec 079 CP2, CP3, CP4: Swift-side real UniFFI bridge tests for revocable shared personal memory,
// LexiconSource/NFC parity, pressed-moment candidate snapshots, draft/snapshot bounds, and FFI boundary guards.
import Foundation
import TaipoCore
@testable import TaipoRustCore
import XCTest

final class RustCompositionCoreBridgeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        XCTAssertTrue(TaipoRustCoreInfo.isLinked, "CP2: TaipoRustCoreInfo.isLinked must be true")
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-cp234-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func repoRoot() -> URL {
        var cur = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: cur.appendingPathComponent("Sources/TaipoCore/Resources/zh.tsv").path) {
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return cur
    }

    private func decodeRequests(_ effects: [RustCompositionEffect]) -> [RustCompositionDecodeRequest] {
        effects.compactMap { fx in
            if case let .decode(req) = fx { return req }
            return nil
        }
    }

    private func scalarArray(_ s: String) -> [UInt32] {
        s.unicodeScalars.map(\.value)
    }

    private func typeKeys(_ core: RustCompositionCore, _ keys: String, clock: PersonalMemoryClockReading? = nil) {
        for ch in keys {
            _ = core.handle(.key(ch: String(ch), touch: nil), clock: clock)
        }
    }

    // MARK: - CP2(a): Public shared-memory lifecycle & replacement (zero @testable wiring, zero downcast)

    func testCP2aPublicSharedMemoryLifecycleAndReplacement() throws {
        // "CP2: shared memory owner lifecycle, zero-downcast factory, replaceStore, close/reopen, and backup rules"
        XCTAssertTrue(TaipoRustCoreInfo.isLinked, "CP2: TaipoRustCoreInfo.isLinked must be true")
        final class ClockBox { var t = Date(timeIntervalSince1970: 1_765_000_000) }
        final class FlagBox { var enabled = true; var secure = false }

        let clock = ClockBox()
        let flagsA = FlagBox()
        let flagsB = FlagBox()
        let urlA = url("a.json")
        let urlB = url("b.json")

        let providerA = PersonalMemoryProvider.rust(
            isEnabled: { flagsA.enabled },
            isSecureInput: { flagsA.secure }
        )
        let providerB = PersonalMemoryProvider.rust(
            isEnabled: { flagsB.enabled },
            isSecureInput: { flagsB.secure }
        )

        // Disabled provider returns nil from openGuarded.
        flagsA.enabled = false
        XCTAssertNil(providerA.openGuarded(url: urlA, now: { clock.t }))
        flagsA.enabled = true

        let guarded = try XCTUnwrap(providerA.openGuarded(url: urlA, now: { clock.t }))
        let handleA = try XCTUnwrap(guarded.currentReadHandle())
        let tokenA = handleA.token
        XCTAssertTrue(guarded.matchesCurrentToken(tokenA))
        XCTAssertFalse(tokenA.isRevoked)

        // Build cores via BOTH make and makeWithTsv BEFORE writing unpersisted memory entry (catches M1).
        let coreBundled = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: handleA,
            applier: .replaceAfterDecode
        ))
        let coreTsv = try XCTUnwrap(RustCompositionCoreFactory.makeWithTsv(
            settings: .init(segmentPrefix: false, learning: true),
            zhTsv: "fm06xu4\t權利\t10\n",
            memoryHandle: handleA,
            applier: .hintBeforeDecode
        ))

        // Unpersisted write (persist: false): file must not exist on disk yet, yet both cores see it immediately!
        _ = try guarded.record(
            keys: "fm06xu4",
            text: "權力",
            precedingText: "",
            language: .zh,
            newWord: nil,
            persist: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlA.path), "persist: false must not write disk")

        // Verify coreBundled sees unpersisted memory via ReplaceAfterDecode.
        typeKeys(coreBundled, "fm06xu4", clock: guarded.readClock())
        let pBundled = coreBundled.handle(.pause, clock: guarded.readClock())
        let reqBundled = try XCTUnwrap(decodeRequests(pBundled.effects).first)
        let replyBundled = coreBundled.handle(
            .decodeReply(id: reqBundled.id, rows: [.init(text: "權利")]),
            clock: guarded.readClock()
        )
        XCTAssertEqual(replyBundled.display.candidates.first?.text, "權力")
        XCTAssertEqual(replyBundled.display.candidates.first?.kind, .memory)

        // Verify coreTsv sees unpersisted memory via HintBeforeDecode.
        typeKeys(coreTsv, "fm06xu4", clock: guarded.readClock())
        let pTsv = coreTsv.handle(.pause, clock: guarded.readClock())
        let reqTsv = try XCTUnwrap(decodeRequests(pTsv.effects).first)
        XCTAssertEqual(reqTsv.hints, [.init(keys: "fm06xu4", text: "權力")])

        // In-place reload preserves original generation.
        try Data(#"{"version":2,"entries":[],"words":[],"tombstones":[]}"#.utf8).write(to: urlA)
        try guarded.applySyncEvent(.init(opcode: .resetAll), persist: false)
        XCTAssertTrue(guarded.matchesCurrentToken(tokenA))
        XCTAssertEqual(guarded.currentReadHandle()?.token.generation, tokenA.generation)

        // Replace with corrupt urlB -> initial open fails, tokenA revoked immediately, old cores stop reading.
        try Data(#"{"version":3}"#.utf8).write(to: urlB)
        XCTAssertThrowsError(try guarded.replaceStore(url: urlB, using: providerB)) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
        }
        XCTAssertTrue(tokenA.isRevoked)
        XCTAssertFalse(guarded.matchesCurrentToken(tokenA))
        XCTAssertNil(guarded.currentReadHandle())

        // Old core no longer reads memory after revocation.
        _ = coreTsv.handle(.cancel, clock: guarded.readClock())
        typeKeys(coreTsv, "fm06xu4", clock: guarded.readClock())
        let pAfterRevoke = coreTsv.handle(.pause, clock: guarded.readClock())
        let reqAfterRevoke = try XCTUnwrap(decodeRequests(pAfterRevoke.effects).first)
        XCTAssertTrue(reqAfterRevoke.hints.isEmpty)

        // Fix urlB (valid v2 file with initial content so backup is created on first write to B).
        let seedB = Data(#"{"version":2,"entries":[],"words":[],"tombstones":[]}"#.utf8)
        try seedB.write(to: urlB)
        let handleB = try XCTUnwrap(guarded.currentReadHandle())
        XCTAssertGreaterThan(handleB.token.generation, tokenA.generation)
        XCTAssertTrue(guarded.matchesCurrentToken(handleB.token))

        // B secure input blocks record and throws .secureInput.
        flagsB.secure = true
        XCTAssertThrowsError(try guarded.record(
            keys: "su3cl3", text: "妳好", precedingText: "", language: .zh, newWord: nil, persist: true
        )) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: GuardedPersonalMemoryStore.backupURL(for: urlB).path))

        // Disable B secure input: first persistent write backs up urlB (NOT urlA) and uses injected clock.
        flagsB.secure = false
        clock.t = Date(timeIntervalSince1970: 1_766_000_000)
        _ = try guarded.record(keys: "su3cl3", text: "妳好", precedingText: "", language: .zh, newWord: nil, persist: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: GuardedPersonalMemoryStore.backupURL(for: urlB).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: GuardedPersonalMemoryStore.backupURL(for: urlA).path))
        XCTAssertEqual(guarded.listEntries().first?.createdAt.timeIntervalSince1970, 1_766_000_000)

        // Disabled provider in replaceStore throws .unavailable and revokes B.
        flagsB.enabled = false
        XCTAssertThrowsError(try guarded.replaceStore(url: urlB, using: providerB)) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
        }
        XCTAssertTrue(handleB.token.isRevoked)
        flagsB.enabled = true
        let handleB2 = try XCTUnwrap(guarded.currentReadHandle())
        XCTAssertGreaterThan(handleB2.token.generation, handleB.token.generation)

        // close(): revokes handle, never auto-reopens on read/write/sync/currentReadHandle.
        guarded.close()
        XCTAssertTrue(handleB2.token.isRevoked)
        XCTAssertFalse(guarded.isAvailable)
        XCTAssertNil(guarded.currentReadHandle())
        XCTAssertFalse(guarded.matchesCurrentToken(handleB2.token))
        XCTAssertNil(guarded.bestMatch(keys: "su3cl3", precedingText: ""))
        XCTAssertEqual(guarded.listEntries(), [])
        XCTAssertThrowsError(try guarded.record(
            keys: "ji3", text: "婐", precedingText: "", language: .zh, newWord: nil, persist: false
        )) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
        }
        XCTAssertThrowsError(try guarded.applySyncEvent(.init(opcode: .resetAll), persist: false)) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
        }

        // isClosed && isSecureInput simultaneously true -> record throws .secureInput!
        flagsB.secure = true
        XCTAssertThrowsError(try guarded.record(
            keys: "ji3", text: "婐", precedingText: "", language: .zh, newWord: nil, persist: false
        )) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
        }
        flagsB.secure = false

        // Explicit reopen() reopens with new generation.
        try guarded.reopen()
        let handleB3 = try XCTUnwrap(guarded.currentReadHandle())
        XCTAssertGreaterThan(handleB3.token.generation, handleB2.token.generation)
        XCTAssertTrue(guarded.isAvailable)
        guarded.close()
    }

    // MARK: - CP2(b): Counting provider, isRustEnabled 3 cases, and all 10 reentrancy tests ①–⑩

    private final class CountingRustStore: ReloadablePersonalMemoryStore {
        private let inner: RustPersonalMemoryStore
        let onRecord: () -> Void
        let onReload: () -> Void

        init(url: URL, now: @escaping () -> Date, onRecord: @escaping () -> Void = {}, onReload: @escaping () -> Void = {}) throws {
            self.inner = try RustPersonalMemoryStore(url: url, now: now)
            self.onRecord = onRecord
            self.onReload = onReload
        }

        var isAvailable: Bool { inner.isAvailable }
        var diagnostics: [String] { inner.diagnostics }
        var words: [UserDictionary.Word] { inner.words }
        var hasEntries: Bool { inner.hasEntries }
        var hasPreservedData: Bool { inner.hasPreservedData }
        var autoEntryCount: Int { inner.autoEntryCount }
        var isWriteBlocked: Bool { inner.isWriteBlocked }

        func bindReadHandle(token: PersonalMemoryReadToken) -> (any PersonalMemoryReadHandle)? {
            inner.bindReadHandle(token: token)
        }
        func reload() throws {
            onReload()
            try inner.reload()
        }
        func bestMatch(keys: String, precedingText: String) -> PersonalEntry? {
            inner.bestMatch(keys: keys, precedingText: precedingText)
        }
        func listEntries() -> [PersonalEntry] { inner.listEntries() }
        func listTombstones() -> [PersonalTombstone] { inner.listTombstones() }
        func record(keys: String, text: String, precedingText: String, language: Language?,
                    newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalMemoryRecordResult {
            onRecord()
            return try inner.record(keys: keys, text: text, precedingText: precedingText, language: language, newWord: newWord, persist: persist)
        }
        func addManualEntry(keys: String, contextPrefix: String, text: String, language: Language,
                            newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalEntry {
            try inner.addManualEntry(keys: keys, contextPrefix: contextPrefix, text: text, language: language, newWord: newWord, persist: persist)
        }
        func forget(entryID: UUID, addTombstone: Bool, tombstoneID: UUID?, persist: Bool) throws -> Bool {
            try inner.forget(entryID: entryID, addTombstone: addTombstone, tombstoneID: tombstoneID, persist: persist)
        }
        func removeTombstone(id: UUID, persist: Bool) throws -> Bool {
            try inner.removeTombstone(id: id, persist: persist)
        }
        func clearAutoEntries(persist: Bool) throws { try inner.clearAutoEntries(persist: persist) }
        func resetAll(persist: Bool) throws { try inner.resetAll(persist: persist) }
        func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool) throws {
            try inner.applySyncEvent(event, persist: persist)
        }
    }

    func testCP2bCountingProviderAndIsRustEnabledReChecks1To3() throws {
        // Open counts: A == 1, B == 2 (fail + retry); ①, ②, ③ isRustEnabled re-checks.
        var opensA = 0
        var opensB = 0
        let enabledA = true
        let enabledB = true
        let urlA = url("cnt-a.json")
        let urlB = url("cnt-b.json")
        try Data(#"{"version":3}"#.utf8).write(to: urlB)

        let provA = PersonalMemoryProvider(isRustEnabled: { enabledA }, isSecureInput: { false }) { u, n in
            opensA += 1
            return try CountingRustStore(url: u, now: n)
        }
        let provB = PersonalMemoryProvider(isRustEnabled: { enabledB }, isSecureInput: { false }) { u, n in
            opensB += 1
            return try CountingRustStore(url: u, now: n)
        }

        let g = try XCTUnwrap(provA.openGuarded(url: urlA))
        XCTAssertEqual(opensA, 1)
        XCTAssertThrowsError(try g.replaceStore(url: urlB, using: provB))
        XCTAssertEqual(opensB, 1)
        try FileManager.default.removeItem(at: urlB)
        XCTAssertNotNil(g.currentReadHandle())
        XCTAssertEqual(opensA, 1)
        XCTAssertEqual(opensB, 2)
        g.close()

        // ① A initial open fails (count 1) -> disable isRustEnabled -> currentReadHandle() returns nil, count stays 1.
        let urlFail = url("fail-1.json")
        try Data(#"{"version":3}"#.utf8).write(to: urlFail)
        var opens1 = 0
        var en1 = true
        let prov1 = PersonalMemoryProvider(isRustEnabled: { en1 }, isSecureInput: { false }) { u, n in
            opens1 += 1
            return try CountingRustStore(url: u, now: n)
        }
        let g1 = try XCTUnwrap(prov1.openGuarded(url: urlFail))
        XCTAssertEqual(opens1, 1)
        try FileManager.default.removeItem(at: urlFail)
        en1 = false
        XCTAssertNil(g1.currentReadHandle())
        XCTAssertEqual(opens1, 1)
        // ③ Re-enable -> retry succeeds, count == 2.
        en1 = true
        XCTAssertNotNil(g1.currentReadHandle())
        XCTAssertEqual(opens1, 2)
        g1.close()

        // ② A opens (count 1, gen g1) -> close() -> disable isRustEnabled -> reopen() throws .unavailable, count 1, handle nil.
        let url2 = url("reopen-2.json")
        var opens2 = 0
        var en2 = true
        let prov2 = PersonalMemoryProvider(isRustEnabled: { en2 }, isSecureInput: { false }) { u, n in
            opens2 += 1
            return try CountingRustStore(url: u, now: n)
        }
        let g2 = try XCTUnwrap(prov2.openGuarded(url: url2))
        let gen1 = try XCTUnwrap(g2.currentReadHandle()?.token.generation)
        XCTAssertEqual(opens2, 1)
        g2.close()
        en2 = false
        XCTAssertThrowsError(try g2.reopen()) {
            XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
        }
        XCTAssertEqual(opens2, 1)
        XCTAssertNil(g2.currentReadHandle())
        // ③ Re-enable -> reopen() succeeds, count 2, new generation > gen1.
        en2 = true
        try g2.reopen()
        let gen2 = try XCTUnwrap(g2.currentReadHandle()?.token.generation)
        XCTAssertEqual(opens2, 2)
        XCTAssertGreaterThan(gen2, gen1)
        g2.close()
    }

    func testCP2bReentrancy4Through10() throws {
        // ④ tokenA.observeRevocation reentrant record (both A secure == true and A secure == false)
        final class UncheckedBox<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }
        for aSecure in [true, false] {
            var recordsA = 0
            var recordsB = 0
            let provA = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { aSecure }) { u, n in
                try CountingRustStore(url: u, now: n, onRecord: { recordsA += 1 })
            }
            let provB = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                try CountingRustStore(url: u, now: n, onRecord: { recordsB += 1 })
            }
            let g = try XCTUnwrap(provA.openGuarded(url: url("r4-a-\(aSecure).json")))
            let tokA = try XCTUnwrap(g.currentReadHandle()?.token)
            final class ErrBox: @unchecked Sendable { var error: Error? }
            let box = ErrBox()
            let gBox = UncheckedBox(g)
            tokA.observeRevocation {
                do {
                    _ = try gBox.value.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)
                } catch {
                    box.error = error
                }
            }
            try g.replaceStore(url: url("r4-b-\(aSecure).json"), using: provB)
            XCTAssertEqual(
                box.error as? PersonalMemoryStoreError,
                aSecure ? .secureInput : .unavailable,
                "CP2(b) ④ aSecure=\(aSecure)"
            )
            XCTAssertEqual(recordsA, 0)
            XCTAssertEqual(recordsB, 0)
            g.close()
        }

        // ⑤ tokenA.observeRevocation reentrant nested replaceStore(C) must fail without overwriting B
        do {
            var opensB = 0
            var opensC = 0
            var bSecure = true
            let urlB = url("r5-b.json")
            let urlC = url("r5-c.json")
            try Data(#"{"version":3}"#.utf8).write(to: urlB)

            let provA = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                try CountingRustStore(url: u, now: n)
            }
            let provB = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { bSecure }) { u, n in
                opensB += 1
                return try CountingRustStore(url: u, now: n)
            }
            let provC = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                opensC += 1
                return try CountingRustStore(url: u, now: n)
            }
            let g = try XCTUnwrap(provA.openGuarded(url: url("r5-a.json")))
            let tokA = try XCTUnwrap(g.currentReadHandle()?.token)
            final class ErrBox: @unchecked Sendable { var error: Error? }
            let nestedErr = ErrBox()
            let gBox = UncheckedBox(g)
            let provCBox = UncheckedBox(provC)
            tokA.observeRevocation {
                do {
                    try gBox.value.replaceStore(url: urlC, using: provCBox.value)
                } catch {
                    nestedErr.error = error
                }
            }
            XCTAssertThrowsError(try g.replaceStore(url: urlB, using: provB)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .unavailable)
            }
            XCTAssertEqual(nestedErr.error as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(opensC, 0)
            XCTAssertEqual(opensB, 1)

            // Repair B and retry -> must open B (not C) and enforce B's isSecureInput == true.
            try FileManager.default.removeItem(at: urlB)
            XCTAssertNotNil(g.currentReadHandle())
            XCTAssertEqual(opensB, 2)
            XCTAssertEqual(opensC, 0)
            XCTAssertThrowsError(try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
            }
            bSecure = false
            _ = try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: urlB.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: urlC.path))
            g.close()
        }

        // ⑥ B.isEnabled() reenters replaceStore(C) then returns true -> nested fails, B wins, only B backed up.
        do {
            var opensC = 0
            var recordsB = 0
            var bSecure = true
            let urlB = url("r6-b.json")
            let urlC = url("r6-c.json")
            let seed = Data(#"{"version":2,"entries":[],"words":[],"tombstones":[]}"#.utf8)
            try seed.write(to: urlB)
            try seed.write(to: urlC)

            let provA = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                try CountingRustStore(url: u, now: n)
            }
            let provC = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                opensC += 1
                return try CountingRustStore(url: u, now: n)
            }
            let g = try XCTUnwrap(provA.openGuarded(url: url("r6-a.json")))
            var nestedError: Error?
            var fireOnce = true
            let provB = PersonalMemoryProvider(
                isRustEnabled: {
                    if fireOnce {
                        fireOnce = false
                        do { try g.replaceStore(url: urlC, using: provC) } catch { nestedError = error }
                    }
                    return true
                },
                isSecureInput: { bSecure }
            ) { u, n in
                try CountingRustStore(url: u, now: n, onRecord: { recordsB += 1 })
            }
            try g.replaceStore(url: urlB, using: provB)
            XCTAssertEqual(nestedError as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(opensC, 0)
            XCTAssertThrowsError(try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: true)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
            }
            XCTAssertEqual(recordsB, 0)
            bSecure = false
            _ = try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: true)
            XCTAssertEqual(recordsB, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: GuardedPersonalMemoryStore.backupURL(for: urlB).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: GuardedPersonalMemoryStore.backupURL(for: urlC).path))

            // Same rule on reopen().
            g.close()
            nestedError = nil
            fireOnce = true
            try g.reopen()
            XCTAssertEqual(nestedError as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(opensC, 0)
            g.close()
        }

        // ⑦ Single-shot now() inside RustPersonalMemoryStore.record and isSecureInput() inside record reenter replaceStore(B).
        do {
            var opensB = 0
            let urlA = url("r7-a.json")
            let urlB = url("r7-b.json")
            let provB = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                opensB += 1
                return try CountingRustStore(url: u, now: n)
            }
            var gRef: GuardedPersonalMemoryStore?
            var nowErr: Error?
            var secErr: Error?
            var fireNow = false
            var fireSec = false

            let provA = PersonalMemoryProvider(
                isRustEnabled: { true },
                isSecureInput: {
                    if fireSec {
                        fireSec = false
                        do { try gRef?.replaceStore(url: urlB, using: provB) } catch { secErr = error }
                    }
                    return false
                }
            ) { u, n in
                try CountingRustStore(url: u, now: n)
            }
            let g = try XCTUnwrap(provA.openGuarded(url: urlA, now: {
                if fireNow {
                    fireNow = false
                    do { try gRef?.replaceStore(url: urlB, using: provB) } catch { nowErr = error }
                }
                return Date(timeIntervalSince1970: 1_765_000_000)
            }))
            gRef = g

            fireNow = true
            _ = try g.record(keys: "k1", text: "甲", precedingText: "", language: .zh, newWord: nil, persist: false)
            XCTAssertEqual(nowErr as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(opensB, 0)

            fireSec = true
            _ = try g.record(keys: "k2", text: "乙", precedingText: "", language: .zh, newWord: nil, persist: false)
            XCTAssertEqual(secErr as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(opensB, 0)
            XCTAssertEqual(g.listEntries().count, 2)
            g.close()
        }

        // ⑧ now() reentrancy during applySyncEvent/reload: zero SIGABRT, reads/writes blocked, outer reloads once.
        do {
            var reloads = 0
            var records = 0
            let urlA = url("r8-a.json")
            var gRef: GuardedPersonalMemoryStore?
            var armNow = false
            var sawHandle: (any PersonalMemoryReadHandle)? = nil
            var sawAvailable = true
            var sawDiagnostics: [String] = ["sentinel"]
            var nestedRecordErr: Error?
            var nestedManualErr: Error?

            let provA = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
                try CountingRustStore(url: u, now: n, onRecord: { records += 1 }, onReload: { reloads += 1 })
            }
            let g = try XCTUnwrap(provA.openGuarded(url: urlA, now: {
                if armNow, let gRef {
                    armNow = false
                    sawHandle = gRef.currentReadHandle()
                    sawAvailable = gRef.isAvailable
                    sawDiagnostics = gRef.diagnostics
                    do {
                        _ = try gRef.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)
                    } catch { nestedRecordErr = error }
                    do {
                        _ = try gRef.addManualEntry(keys: "k", contextPrefix: "", text: "字", language: .zh, newWord: nil, persist: false)
                    } catch { nestedManualErr = error }
                }
                return Date(timeIntervalSince1970: 1_765_000_000)
            }))
            gRef = g
            XCTAssertEqual(g.diagnostics, [])

            armNow = true
            try g.applySyncEvent(.init(opcode: .resetAll), persist: false)
            XCTAssertNil(sawHandle)
            XCTAssertFalse(sawAvailable)
            XCTAssertEqual(sawDiagnostics, [])
            XCTAssertEqual(nestedRecordErr as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(nestedManualErr as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(records, 0)
            XCTAssertEqual(reloads, 1)

            // Positive control: normal sync reloads cleanly and keeps store available.
            try g.applySyncEvent(.init(opcode: .resetAll), persist: false)
            XCTAssertEqual(reloads, 2)
            XCTAssertTrue(g.isAvailable)
            g.close()
        }

        // ⑨ Failed-initial-open record isSecureInput() calling currentReadHandle(): stays count 1, throws .secureInput.
        do {
            let urlA = url("r9-a.json")
            try Data(#"{"version":3}"#.utf8).write(to: urlA)
            var opens = 0
            var gRef: GuardedPersonalMemoryStore?
            var sawHandle: (any PersonalMemoryReadHandle)?
            var isSec = true

            let prov = PersonalMemoryProvider(
                isRustEnabled: { true },
                isSecureInput: {
                    if isSec {
                        sawHandle = gRef?.currentReadHandle()
                        return true
                    }
                    return false
                }
            ) { u, n in
                opens += 1
                return try CountingRustStore(url: u, now: n)
            }
            let g = try XCTUnwrap(prov.openGuarded(url: urlA))
            gRef = g
            XCTAssertEqual(opens, 1)
            try FileManager.default.removeItem(at: urlA)

            XCTAssertThrowsError(try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
            }
            XCTAssertNil(sawHandle)
            XCTAssertEqual(opens, 1)

            isSec = false
            XCTAssertNotNil(g.currentReadHandle())
            XCTAssertEqual(opens, 2)
            g.close()
        }

        // ⑩ Witness deinit reentrancy when replaceStore replaces old isSecureInput closure (R10-1).
        for aSecure in [true, false] {
            final class Witness {
                weak var owner: GuardedPersonalMemoryStore?
                let onDeinit: (Error?) -> Void
                init(onDeinit: @escaping (Error?) -> Void) { self.onDeinit = onDeinit }
                deinit {
                    var caught: Error?
                    do {
                        _ = try owner?.record(keys: "w", text: "見", precedingText: "", language: .zh, newWord: nil, persist: false)
                    } catch {
                        caught = error
                    }
                    onDeinit(caught)
                }
            }
            var deinitCount = 0
            var deinitError: Error?
            var recordsA = 0
            var recordsB = 0
            var opensB = 0
            var bSecure = true

            func makeStoreWithOwnedWitness() -> GuardedPersonalMemoryStore {
                let w = Witness { err in
                    deinitCount += 1
                    deinitError = err
                }
                let provA = PersonalMemoryProvider(
                    isRustEnabled: { true },
                    isSecureInput: {
                        _ = w
                        return aSecure
                    }
                ) { u, n in
                    try CountingRustStore(url: u, now: n, onRecord: { recordsA += 1 })
                }
                let store = provA.openGuarded(url: url("r10-strict-a-\(aSecure).json"))!
                w.owner = store
                return store
            }

            let g = makeStoreWithOwnedWitness()
            XCTAssertEqual(deinitCount, 0)

            let provB = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { bSecure }) { u, n in
                opensB += 1
                return try CountingRustStore(url: u, now: n, onRecord: { recordsB += 1 })
            }
            try g.replaceStore(url: url("r10-strict-b-\(aSecure).json"), using: provB)
            XCTAssertEqual(deinitCount, 1, "CP2(b) ⑩ witness must deinit exactly once during replaceStore")
            XCTAssertEqual(deinitError as? PersonalMemoryStoreError, .unavailable)
            XCTAssertEqual(recordsA, 0)
            XCTAssertEqual(recordsB, 0)
            XCTAssertEqual(opensB, 1)

            // Subsequent writes enforce B's isSecureInput.
            XCTAssertThrowsError(try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)) {
                XCTAssertEqual($0 as? PersonalMemoryStoreError, .secureInput)
            }
            bSecure = false
            _ = try g.record(keys: "k", text: "字", precedingText: "", language: .zh, newWord: nil, persist: false)
            XCTAssertEqual(recordsB, 1)
            g.close()
        }
    }

    // MARK: - CP2(c): Memory modes & NoMemory learning lockdown

    func testCP2cMemoryModesAndNoMemoryLockdown() throws {
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        let g = try XCTUnwrap(provider.openGuarded(url: url("modes.json")))
        _ = try g.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: "權力", language: .zh, newWord: nil, persist: false)
        let handle = try XCTUnwrap(g.currentReadHandle())

        // 1. ReplaceAfterDecode: no hints, reranks after decode.
        let cReplace = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: handle,
            applier: .replaceAfterDecode
        ))
        typeKeys(cReplace, "fm06xu4", clock: g.readClock())
        let reqR = try XCTUnwrap(decodeRequests(cReplace.handle(.pause, clock: g.readClock()).effects).first)
        XCTAssertTrue(reqR.hints.isEmpty)
        let repR = cReplace.handle(.decodeReply(id: reqR.id, rows: [.init(text: "權利")]), clock: g.readClock())
        XCTAssertEqual(repR.display.candidates.first?.text, "權力")

        // 2. HintBeforeDecode: emits hints, does not rerank after decode.
        let cHint = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: handle,
            applier: .hintBeforeDecode
        ))
        typeKeys(cHint, "fm06xu4", clock: g.readClock())
        let reqH = try XCTUnwrap(decodeRequests(cHint.handle(.pause, clock: g.readClock()).effects).first)
        XCTAssertEqual(reqH.hints, [.init(keys: "fm06xu4", text: "權力")])
        let repH = cHint.handle(.decodeReply(id: reqH.id, rows: [.init(text: "權利")]), clock: g.readClock())
        XCTAssertEqual(repH.display.candidates.first?.text, "權利")

        // 3. None mode with Some(dict): no hints, no rerank, still emits Effect::Learn when learning == true.
        let cNone = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: handle,
            applier: .none
        ))
        typeKeys(cNone, "fm06xu4", clock: g.readClock())
        let reqN = try XCTUnwrap(decodeRequests(cNone.handle(.pause, clock: g.readClock()).effects).first)
        XCTAssertTrue(reqN.hints.isEmpty)
        let repN = cNone.handle(.decodeReply(id: reqN.id, rows: [.init(text: "權利"), .init(text: "權力")]), clock: g.readClock())
        XCTAssertEqual(repN.display.candidates.first?.text, "權利")
        let chN = cNone.handle(.chooseCandidate(revision: repN.display.revision, text: "權力", kind: .sentence), clock: g.readClock())
        XCTAssertTrue(chN.effects.contains { if case .learn = $0 { return true }; return false })

        // 4. memoryHandle == nil: learning locked false even with settings.learning == true, SetLearning(true), and post-secure.
        let cNoMem = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: nil,
            applier: .replaceAfterDecode
        ))
        _ = cNoMem.handle(.setLearning(true))
        typeKeys(cNoMem, "fm06xu4")
        let req0 = try XCTUnwrap(decodeRequests(cNoMem.handle(.pause).effects).first)
        let rep0 = cNoMem.handle(.decodeReply(id: req0.id, rows: [.init(text: "權利"), .init(text: "權力")]))
        let ch0 = cNoMem.handle(.chooseCandidate(revision: rep0.display.revision, text: "權力", kind: .sentence))
        XCTAssertFalse(ch0.effects.contains { if case .learn = $0 { return true }; return false })

        _ = cNoMem.handle(.setSecure(true))
        _ = cNoMem.handle(.setLearning(true))
        _ = cNoMem.handle(.setSecure(false))
        typeKeys(cNoMem, "fm06xu4")
        let req1 = try XCTUnwrap(decodeRequests(cNoMem.handle(.pause).effects).first)
        let rep1 = cNoMem.handle(.decodeReply(id: req1.id, rows: [.init(text: "權利"), .init(text: "權力")]))
        let ch1 = cNoMem.handle(.chooseCandidate(revision: rep1.display.revision, text: "權力", kind: .sentence))
        XCTAssertFalse(ch1.effects.contains { if case .learn = $0 { return true }; return false })

        g.close()
    }

    // MARK: - CP2(d): CommitWait lifecycle survives revocation (DecodeReply & DecodeFailed)

    func testCP2dCommitWaitSurvivesRevocation() throws {
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        for failDecode in [false, true] {
            let g = try XCTUnwrap(provider.openGuarded(url: url("cw-\(failDecode).json")))
            _ = try g.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: "權力", language: .zh, newWord: nil, persist: false)
            let handle = try XCTUnwrap(g.currentReadHandle())
            let token = handle.token
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: true),
                memoryHandle: handle,
                applier: .replaceAfterDecode
            ))

            typeKeys(core, "fm06xu4", clock: g.readClock())
            let confirmStep = core.handle(.confirm, clock: g.readClock())
            let req = try XCTUnwrap(decodeRequests(confirmStep.effects).first)
            XCTAssertEqual(req.purpose, .commitWait)

            // Revoke memory while CommitWait is in flight!
            g.close()
            XCTAssertTrue(token.isRevoked)
            XCTAssertFalse(g.matchesCurrentToken(token))

            let settled: RustCompositionStep
            if failDecode {
                settled = core.handle(.decodeFailed(id: req.id), clock: g.readClock())
            } else {
                settled = core.handle(.decodeReply(id: req.id, rows: [.init(text: "權利")]), clock: g.readClock())
            }
            // Must NOT rerank to "權力" (revoked!) and MUST emit SendReady(confirm).
            let readyTokens: [UInt64] = settled.effects.compactMap { fx in
                if case let .sendReady(t, .confirm) = fx { return t }
                return nil
            }
            XCTAssertEqual(readyTokens.count, 1)
            let sendToken = readyTokens[0]
            XCTAssertEqual(settled.display.sendWait, .init(token: sendToken, kind: .confirm))
            XCTAssertEqual(settled.display.preedit, failDecode ? "fm06xu4" : "權利")

            // SendRejected does NOT cancel Confirm wait!
            let rej = core.handle(.sendRejected(token: sendToken), clock: g.readClock())
            XCTAssertTrue(rej.effects.isEmpty)
            XCTAssertEqual(rej.display.sendWait, .init(token: sendToken, kind: .confirm))

            // SendPicked commits exactly once; replay is a no-op.
            let picked = core.handle(.sendPicked(token: sendToken), clock: g.readClock())
            let commits: [String] = picked.effects.compactMap { fx in
                if case let .commit(text) = fx { return text }
                return nil
            }
            XCTAssertEqual(commits, [failDecode ? "fm06xu4" : "權利"])
            let replay = core.handle(.sendPicked(token: sendToken), clock: g.readClock())
            XCTAssertTrue(replay.effects.isEmpty)
        }
    }

    // MARK: - CP2(e): Swift-layer weak release & immediate unbind proof

    func testCP2eSwiftWeakReleaseAndImmediateUnbind() throws {
        weak var weakDict: TaipoUserDict?
        weak var weakHandle: (any PersonalMemoryReadHandle)?
        weak var weakCore: RustCompositionCore?
        weak var weakFFICore: TaipoCompositionCore?
        var tokenRef: PersonalMemoryReadToken?

        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        let g = try XCTUnwrap(provider.openGuarded(url: url("release-proof.json")))

        autoreleasepool {
            let handle = try! XCTUnwrap(g.currentReadHandle())
            let rustHandle = try! XCTUnwrap(handle as? RustPersonalMemoryReadHandle)
            let token = handle.token
            tokenRef = token

            let core = try! XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: true),
                memoryHandle: handle,
                applier: .replaceAfterDecode
            ))

            weakDict = rustHandle._debugDict()
            weakHandle = handle
            weakCore = core
            weakFFICore = core._debugFFICore()

            // Alive checks
            XCTAssertNotNil(weakDict)
            XCTAssertNotNil(weakHandle)
            XCTAssertNotNil(weakCore)
            XCTAssertNotNil(weakFFICore)
            XCTAssertTrue(RustReadBindingRegistry.shared.contains(token: token))

            // Start CommitWait, then revoke while STILL holding `handle` and `core`.
            typeKeys(core, "ji3", clock: g.readClock())
            let cwStep = core.handle(.confirm, clock: g.readClock())
            let req = try! XCTUnwrap(decodeRequests(cwStep.effects).first)

            g.close()

            // Immediately upon revocation (while `handle` and `core` are STILL in scope):
            XCTAssertFalse(RustReadBindingRegistry.shared.contains(token: token))
            XCTAssertNil(rustHandle._debugDict(), "CP2(e): oldHandle._debugDict() must clear immediately on revoke")
            XCTAssertNil(core.handleBox.get(), "CP2(e): handleBox must clear immediately on revoke")

            // Settled CommitWait still finishes cleanly via retained ffiCore.
            let rep = core.handle(.decodeReply(id: req.id, rows: [.init(text: "我")]), clock: g.readClock())
            let tok = rep.effects.compactMap { fx -> UInt64? in
                if case let .sendReady(t, .confirm) = fx { return t }
                return nil
            }.first
            XCTAssertNotNil(tok)
            if let tok {
                let done = core.handle(.sendPicked(token: tok), clock: g.readClock())
                XCTAssertEqual(done.effects, [.commit(text: "我")])
            }
        }

        // After settled adapter and handle exit scope: ALL 4 weak references must be nil!
        XCTAssertNil(weakDict, "CP2(e): TaipoUserDict must deallocate after revoke + adapter exit")
        XCTAssertNil(weakHandle, "CP2(e): read handle must deallocate")
        XCTAssertNil(weakCore, "CP2(e): RustCompositionCore must deallocate")
        XCTAssertNil(weakFFICore, "CP2(e): TaipoCompositionCore must deallocate")
        if let tokenRef {
            XCTAssertFalse(RustReadBindingRegistry.shared.contains(token: tokenRef))
        }
    }

    // MARK: - CP2(f): Invalid clock suppression & day 28 / day 42 decay (catches M-CLOCK)

    func testCP2fClockInvalidSuppressionAndDecayDay28Day42() throws {
        final class ClockBox { var seconds: Double = 1_700_000_000.0 }
        let clock = ClockBox()
        let t0 = clock.seconds
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        let g = try XCTUnwrap(provider.openGuarded(url: url("clock-decay.json"), now: {
            Date(timeIntervalSince1970: clock.seconds)
        }))
        let handle = try XCTUnwrap(g.currentReadHandle())
        let core = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: true),
            memoryHandle: handle,
            applier: .replaceAfterDecode
        ))

        // Record single-use multi-char auto word "舊詞" at T0 with empty context.
        _ = try g.record(keys: "fm06xu4", text: "舊詞", precedingText: "", language: .zh, newWord: nil, persist: false)

        // 1. PersonalMemoryClockReading.invalid suppresses lookup for a single call while still settling.
        typeKeys(core, "fm06xu4", clock: .invalid)
        let reqInv = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: .invalid).effects).first)
        let repInv = core.handle(.decodeReply(id: reqInv.id, rows: [.init(text: "權利")]), clock: .invalid)
        XCTAssertEqual(repInv.display.candidates.first?.text, "權利", "invalid clock suppresses lookup once")
        _ = core.handle(.cancel, clock: g.readClock())

        // 2. Finite clock restores lookup; Day 28 (weight 0.25 >= 0.25) hits! Query core FIRST, then Swift.
        clock.seconds = t0 + 28.0 * 86_400.0
        typeKeys(core, "fm06xu4", clock: g.readClock())
        let req28 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
        let rep28 = core.handle(.decodeReply(id: req28.id, rows: [.init(text: "權利")]), clock: g.readClock())
        XCTAssertEqual(rep28.display.candidates.first?.text, "舊詞", "day 28 (0.25) must hit in core before Swift")
        XCTAssertEqual(g.bestMatch(keys: "fm06xu4", precedingText: "")?.text, "舊詞")
        _ = core.handle(.cancel, clock: g.readClock())

        // 3. Day 42 (weight 0.125 < 0.25) misses! Query core FIRST (no timed/reload/reopen in between), then Swift.
        clock.seconds = t0 + 42.0 * 86_400.0
        typeKeys(core, "fm06xu4", clock: g.readClock())
        let req42 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
        let rep42 = core.handle(.decodeReply(id: req42.id, rows: [.init(text: "權利")]), clock: g.readClock())
        XCTAssertEqual(rep42.display.candidates.first?.text, "權利", "day 42 (0.125) must miss in core (M-CLOCK)")
        XCTAssertNil(g.bestMatch(keys: "fm06xu4", precedingText: ""))
        g.close()
    }

    // MARK: - CP2(g): Three-layer reload, WriteBlocked, cross-handle forget(tombstoneId: nil), Swift interop

    func testCP2gThreeLayerReloadAndTombstoneAndSwiftInterop() throws {
        let file = url("reload-3layer.json")
        var reloadCount = 0
        var recordCount = 0
        let countingProvider = PersonalMemoryProvider(isRustEnabled: { true }, isSecureInput: { false }) { u, n in
            try CountingRustStore(
                url: u,
                now: n,
                onRecord: { recordCount += 1 },
                onReload: { reloadCount += 1 }
            )
        }
        let g = try XCTUnwrap(countingProvider.openGuarded(url: file))
        _ = try g.record(keys: "su3cl3", text: "妳好", precedingText: "", language: .zh, newWord: nil, persist: true)
        XCTAssertEqual(g.bestMatch(keys: "su3cl3", precedingText: "")?.text, "妳好")
        XCTAssertEqual(reloadCount, 0)
        XCTAssertEqual(recordCount, 1)

        // Layer 1 (Guarded): corrupt disk -> reload enters isWriteBlocked (file untouched), fix on disk ->
        // direct persistent record (WITHOUT applySyncEvent) self-reloads once, backs up repaired file, and writes once.
        let validBytes = try Data(contentsOf: file)
        let corrupt = Data("{bad json".utf8)
        try corrupt.write(to: file)
        XCTAssertThrowsError(try g.applySyncEvent(.init(opcode: .resetAll), persist: false))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
        XCTAssertEqual(g.bestMatch(keys: "su3cl3", precedingText: "")?.text, "妳好")
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(recordCount, 1)

        try validBytes.write(to: file)
        let reloadsBeforeRecovery = reloadCount
        let recordsBeforeRecovery = recordCount
        let recoveryResult = try g.record(
            keys: "fm06xu4",
            text: "權力",
            precedingText: "",
            language: .zh,
            newWord: nil,
            persist: true
        )
        guard case .recorded = recoveryResult else {
            XCTFail("CP2(g): expected .recorded after corrupt-reload recovery, got \(recoveryResult)")
            return
        }
        XCTAssertEqual(reloadCount - reloadsBeforeRecovery, 1, "CP2(g): write after corrupt reload must self-reload once")
        XCTAssertEqual(recordCount - recordsBeforeRecovery, 1, "CP2(g): write after corrupt reload must record once")
        let backupURL = GuardedPersonalMemoryStore.backupURL(for: file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(try Data(contentsOf: backupURL), validBytes, "backup must hold repaired valid bytes before recovery write")
        XCTAssertEqual(g.bestMatch(keys: "su3cl3", precedingText: "")?.text, "妳好")
        XCTAssertEqual(g.bestMatch(keys: "fm06xu4", precedingText: "")?.text, "權力")
        let validAfterRecovery = try Data(contentsOf: file)
        XCTAssertNotEqual(validAfterRecovery, validBytes)
        XCTAssertNotEqual(validAfterRecovery, corrupt)

        // Layer 2 (Direct TaipoUserDict): corrupt reload keeps reads & throws exact TaipoCoreError.WriteBlocked on persist: true.
        let rawDict = try TaipoUserDict.open(path: file.path)
        XCTAssertEqual(rawDict.lookupText(keys: "su3cl3", precedingText: ""), "妳好")
        XCTAssertEqual(rawDict.lookupText(keys: "fm06xu4", precedingText: ""), "權力")
        try corrupt.write(to: file)
        XCTAssertThrowsError(try rawDict.reload())
        XCTAssertTrue(rawDict.isWriteBlocked())
        XCTAssertEqual(rawDict.lookupText(keys: "su3cl3", precedingText: ""), "妳好")
        do {
            _ = try rawDict.record(keys: "ji3", text: "婐", precedingText: "", persist: true, newWord: nil)
            XCTFail("expected TaipoCoreError.WriteBlocked")
        } catch TaipoCoreError.WriteBlocked {
            // expected exact error
        }
        try validAfterRecovery.write(to: file)
        try rawDict.reload()
        XCTAssertFalse(rawDict.isWriteBlocked())

        // Layer 3 (Cross-handle forget(..., tombstoneId: nil)): hit -> forget -> reload -> gone -> tombstone blocks once.
        let otherProvider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        let other = try XCTUnwrap(otherProvider.openGuarded(url: file))
        let entryID = try XCTUnwrap(other.listEntries().first { $0.text == "妳好" }?.id)
        XCTAssertTrue(try other.forget(entryID: entryID, addTombstone: true, tombstoneID: nil, persist: true))
        try g.applySyncEvent(.init(opcode: .resetAll), persist: false)
        XCTAssertNil(g.bestMatch(keys: "su3cl3", precedingText: ""))
        XCTAssertEqual(g.bestMatch(keys: "fm06xu4", precedingText: "")?.text, "權力")
        var tombstoneRejects = 0
        if try g.record(keys: "su3cl3", text: "妳好", precedingText: "", language: .zh, newWord: nil, persist: true) == .blockedByTombstone {
            tombstoneRejects += 1
        }
        XCTAssertEqual(tombstoneRejects, 1)

        // Switching back to Swift UserDictionary sees exact same entries & tombstones.
        let swiftDict = UserDictionary(url: file)
        XCTAssertEqual(swiftDict.listEntries(), g.listEntries())
        XCTAssertEqual(swiftDict.listTombstones().count, 1)
        XCTAssertEqual(swiftDict.listTombstones().first?.text, "妳好")

        other.close()
        g.close()
    }

    // MARK: - CP3: LexiconSource (Parsed vs Bundled), NFC, memory rerank, pressed-moment snapshot, Recompute :876

    private func extractSingleSyllableTsv() throws -> (tsv: String, keys: [String]) {
        let tsvURL = repoRoot().appendingPathComponent("Sources/TaipoCore/Resources/zh.tsv")
        let full = try String(contentsOf: tsvURL, encoding: .utf8)
        let tones: Set<Character> = ["3", "4", "6", "7", " "]
        var outLines: [String] = []
        var keySet: Set<String> = []
        for line in full.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let k = String(parts[0])
            let t = String(parts[1])
            guard t.unicodeScalars.count == 1, !k.isEmpty else { continue }
            // Single syllable: only the last key is a tone key (3, 4, 6, 7, space).
            guard let last = k.last, tones.contains(last) else { continue }
            if k.dropLast().contains(where: { tones.contains($0) }) { continue }
            outLines.append(String(line))
            keySet.insert(k)
        }
        return (outLines.joined(separator: "\n") + "\n", Array(keySet).sorted())
    }

    func testCP3LexiconSourcesNFCAndCandidateSnapshot() throws {
        // "CP3: Parsed vs Bundled lexicon, NFC memory rerank, pressed-moment candidate snapshot, Recompute :876"
        XCTAssertTrue(TaipoRustCoreInfo.isLinked, "CP3: TaipoRustCoreInfo.isLinked must be true")

        // (a) Parsed single-syllable zh.tsv retains 嗀/嗀 and 兀/兀 on empty decode reply (excluding Raw).
        let (singleTsv, singleKeys) = try extractSingleSyllableTsv()
        XCTAssertEqual(singleKeys.count, 1_361)
        let parsedCore = try XCTUnwrap(RustCompositionCoreFactory.makeWithTsv(
            settings: .init(segmentPrefix: false, learning: false),
            zhTsv: singleTsv,
            memoryHandle: nil,
            applier: .none
        ))
        func emptyReplyHomophones(_ core: RustCompositionCore, _ k: String) throws -> [String] {
            _ = core.handle(.cancel)
            typeKeys(core, k)
            let req = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let rep = core.handle(.decodeReply(id: req.id, rows: []))
            return rep.display.candidates.filter { $0.kind == .homophone }.map(\.text)
        }
        let parsedCji4 = try emptyReplyHomophones(parsedCore, "cji4")
        XCTAssertTrue(parsedCji4.contains { scalarArray($0) == [0x55C0] }, "Parsed cji4 must retain 嗀")
        XCTAssertTrue(parsedCji4.contains { scalarArray($0) == [0xFA0D] }, "Parsed cji4 must retain 嗀")
        let parsedJ4 = try emptyReplyHomophones(parsedCore, "j4")
        XCTAssertTrue(parsedJ4.contains { scalarArray($0) == [0x5140] }, "Parsed j4 must retain 兀")
        XCTAssertTrue(parsedJ4.contains { scalarArray($0) == [0xFA0C] }, "Parsed j4 must retain 兀")

        // (b) Bundled: 1,361 keys / 14,381 Homophone candidates (excluding Raw), jo3 == 45.
        let bundledCore = try XCTUnwrap(RustCompositionCoreFactory.make(
            settings: .init(segmentPrefix: false, learning: false),
            memoryHandle: nil,
            applier: .none
        ))
        var bundledTotalHomophones = 0
        var jo3Count = 0
        for k in singleKeys {
            let hs = try emptyReplyHomophones(bundledCore, k)
            bundledTotalHomophones += hs.count
            if k == "jo3" { jo3Count = hs.count }
        }
        XCTAssertEqual(bundledTotalHomophones, 14_381)
        XCTAssertEqual(jo3Count, 45)

        // (c) Bidirectional memory rerank with non-matching top-1 "誤" & fixed-prefix ["我誤", "我兀"] / ["我誤", "我兀"].
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        for (memText, wantScalars) in [("\u{FA0C}", [UInt32(0xFA0C)]), ("\u{5140}", [UInt32(0x5140)])] {
            let g = try XCTUnwrap(provider.openGuarded(url: url("cp3c-\(wantScalars[0]).json")))
            _ = try g.addManualEntry(keys: "j4", contextPrefix: "", text: memText, language: .zh, newWord: nil, persist: false)
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: true),
                memoryHandle: g.currentReadHandle(),
                applier: .replaceAfterDecode
            ))
            typeKeys(core, "j4", clock: g.readClock())
            let req = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let rep = core.handle(.decodeReply(id: req.id, rows: [.init(text: "誤")]), clock: g.readClock())
            let first = try XCTUnwrap(rep.display.candidates.first)
            XCTAssertEqual(first.kind, .memory)
            XCTAssertEqual(scalarArray(first.text), wantScalars)
            // :1245 deduplication: only one NFC-equivalent candidate between Memory("兀") and Homophone("兀").
            let equivCount = rep.display.candidates.filter {
                $0.text.precomposedStringWithCanonicalMapping == "\u{5140}"
            }.count
            XCTAssertEqual(equivCount, 1, "CP3(d) :1245 must deduplicate NFC-equivalent candidates")
            g.close()
        }

        // Fixed-prefix rerank (:731-743) with non-matching top-1 "我誤" in BOTH directions.
        for (memSentence, modelMatch, wantTailScalars) in [
            ("我\u{FA0C}", "我\u{5140}", [UInt32(0x5140)]),
            ("我\u{5140}", "我\u{FA0C}", [UInt32(0xFA0C)]),
        ] {
            let g = try XCTUnwrap(provider.openGuarded(url: url("cp3c-fp-\(wantTailScalars[0]).json")))
            _ = try g.addManualEntry(keys: "ji3j4", contextPrefix: "", text: memSentence, language: .zh, newWord: nil, persist: false)
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: true, learning: true),
                memoryHandle: g.currentReadHandle(),
                applier: .replaceAfterDecode
            ))
            typeKeys(core, "ji3j4", clock: g.readClock())
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let v0 = core.handle(.decodeReply(id: r0.id, rows: [.init(text: "我誤", margins: [0.9, 0.2])]), clock: g.readClock()).display
            let lockReq = try XCTUnwrap(decodeRequests(core.handle(.tapSegment(revision: v0.revision, text: "我"), clock: g.readClock()).effects).first)
            XCTAssertEqual(lockReq.purpose, .lock)
            _ = core.handle(.decodeFailed(id: lockReq.id), clock: g.readClock())

            let r1 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            XCTAssertNil(r1.forcedPrefix)
            let v1 = core.handle(
                .decodeReply(id: r1.id, rows: [
                    .init(text: "我誤", margins: [0.9, 0.2]),
                    .init(text: modelMatch, margins: [0.8, 0.42]),
                ]),
                clock: g.readClock()
            ).display
            XCTAssertEqual(scalarArray(v1.grains[1].text), wantTailScalars)
            XCTAssertEqual(v1.candidates.first?.kind, .sentence)
            XCTAssertEqual(try XCTUnwrap(v1.grains[1].margin), 0.42, accuracy: 1e-5)
            g.close()
        }

        // (d) Dual NFC-equivalent model rows deduplicated (:1245) & (e) Adapter-layer pressed-moment snapshot validation.
        do {
            let g = try XCTUnwrap(provider.openGuarded(url: url("cp3e-snap.json")))
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: true),
                memoryHandle: g.currentReadHandle(),
                applier: .replaceAfterDecode
            ))
            typeKeys(core, "j4", clock: g.readClock())
            let req = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let rep = core.handle(.decodeReply(id: req.id, rows: [.init(text: "\u{5140}"), .init(text: "\u{FA0C}")]), clock: g.readClock())
            let equivs = rep.display.candidates.filter { $0.text.precomposedStringWithCanonicalMapping == "\u{5140}" }
            XCTAssertEqual(equivs.count, 1)
            XCTAssertEqual(scalarArray(equivs[0].text), [0x5140])

            // Unshown NFC-equivalent compatibility char "\u{FA0C}" MUST be rejected by adapter snapshot validation!
            XCTAssertNil(core.captureCandidatePress(text: "\u{FA0C}", kind: .sentence))
            let rejected = core.handle(.chooseCandidate(revision: rep.display.revision, text: "\u{FA0C}", kind: .sentence), clock: g.readClock())
            XCTAssertTrue(rejected.effects.isEmpty)
            XCTAssertEqual(rejected.display.revision, rep.display.revision)

            // Same-revision reorder preserves pressed snapshot & kind (CaseVariant commits without Learn!).
            _ = core.handle(.cancel, clock: g.readClock())
            typeKeys(core, "line", clock: g.readClock())
            let rLine1 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let dLine1 = core.handle(.decodeReply(id: rLine1.id, rows: [.init(text: "line"), .init(text: "lien")]), clock: g.readClock()).display
            let pressedCase = try XCTUnwrap(core.captureCandidatePress(text: "LINE", kind: .caseVariant))
            XCTAssertEqual(pressedCase.revision, dLine1.revision)
            // Trigger another Pause + DecodeReply with different ordering (same revision because no key change? Wait:
            // trigger decode with hold or send DecodeReply for a pending decode: since `line` is already decoded, send
            // SetSegmentPrefix(false) — no revision change — or test pressed snapshot directly across a real DecodeReply).
            _ = core.handle(.cancel, clock: g.readClock())
            typeKeys(core, "line", clock: g.readClock())
            let rLine2 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let dLine2 = core.handle(.decodeReply(id: rLine2.id, rows: [.init(text: "line"), .init(text: "lien")]), clock: g.readClock()).display
            let snapCase = try XCTUnwrap(core.captureCandidatePress(text: "LINE", kind: .caseVariant))
            XCTAssertEqual(snapCase.revision, dLine2.revision)
            let chosenCase = core.chooseCandidate(snapCase, clock: g.readClock())
            XCTAssertTrue(chosenCase.effects.contains(.commit(text: "LINE")))
            XCTAssertFalse(chosenCase.effects.contains { if case .learn = $0 { return true }; return false })

            // Same-revision reorder during pending Lock: press candidate, receive DecodeReply (revision unchanged), commit pressed snapshot!
            typeKeys(core, "ji3j4", clock: g.readClock())
            let rReord = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let dReord0 = core.handle(.decodeReply(id: rReord.id, rows: [.init(text: "我誤", margins: [0.9, 0.1])]), clock: g.readClock()).display
            _ = core.handle(.setSegmentPrefix(true), clock: g.readClock())
            let lockStep = core.handle(.tapSegment(revision: dReord0.revision, text: "我"), clock: g.readClock())
            let lockReq = try XCTUnwrap(decodeRequests(lockStep.effects).first)
            // Capture pressed candidate BEFORE Lock DecodeReply arrives (same revision).
            let preReplyRev = lockStep.display.revision
            let firstCand = try XCTUnwrap(lockStep.display.candidates.first)
            XCTAssertEqual(firstCand.text, "誤")
            XCTAssertNotEqual(firstCand.kind, .caseVariant)
            let pressedBeforeReply = try XCTUnwrap(core.captureCandidatePress(text: firstCand.text, kind: firstCand.kind))
            let afterReply = core.handle(.decodeReply(id: lockReq.id, rows: [.init(text: "兀")]), clock: g.readClock())
            XCTAssertEqual(afterReply.display.revision, preReplyRev, "DecodeReply does not bump revision")
            XCTAssertEqual(afterReply.display.candidates.first?.text, "兀", "Lock reply reordered rank-1 to 兀")
            // Mismatched kind on the recorded old-tap snapshot must be rejected (no effects, unchanged draft).
            let wrongKindTap = core.handle(
                .chooseCandidate(revision: pressedBeforeReply.revision, text: pressedBeforeReply.text, kind: .caseVariant),
                clock: g.readClock()
            )
            XCTAssertTrue(wrongKindTap.effects.isEmpty, "CP3(e): old tap with mismatched kind must be rejected")
            XCTAssertEqual(wrongKindTap.display.revision, afterReply.display.revision)
            XCTAssertEqual(wrongKindTap.display.preedit, afterReply.display.preedit)
            XCTAssertEqual(core.keys(), "ji3j4")
            // Original recorded snapshot (matching kind) commits "我誤" once.
            let committedOldPress = core.chooseCandidate(pressedBeforeReply, clock: g.readClock())
            XCTAssertEqual(committedOldPress.effects, [.commit(text: "我誤")])

            // Framed equivalent replacement: keeps original text, does NOT cancel pending decode, sets chosen=true & margin=nil.
            _ = core.handle(.setSegmentPrefix(true), clock: g.readClock())
            typeKeys(core, "j4", clock: g.readClock())
            let rEq = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let dEq = core.handle(.decodeReply(id: rEq.id, rows: [.init(text: "\u{FA0C}", margins: [0.15])]), clock: g.readClock()).display
            XCTAssertEqual(scalarArray(dEq.grains[0].text), [0xFA0C])
            XCTAssertEqual(try XCTUnwrap(dEq.grains[0].margin), 0.15, accuracy: 1e-5)
            // :415 self-exclusion: homophones() must exclude NFC-equivalent "兀" when grain is "兀".
            XCTAssertFalse(dEq.homophones.contains { $0.precomposedStringWithCanonicalMapping == "\u{5140}" }, "CP3(d) :415 self-exclusion")
            let framedEq = core.handle(.step(.left), clock: g.readClock()).display
            XCTAssertTrue(framedEq.framed)
            // :422-426 grain_list preserves original "\u{FA0C}" at its exact position; choosing it keeps text, sets chosen=true, clears margin.
            let eqIdx = try XCTUnwrap(framedEq.candidates.firstIndex { scalarArray($0.text) == [0xFA0C] })
            XCTAssertGreaterThan(eqIdx, 0, "CP3(d) :1027 verify non-first position for cycle()")
            let eqCand = framedEq.candidates[eqIdx]
            let afterEq = core.handle(.chooseCandidate(revision: framedEq.revision, text: eqCand.text, kind: eqCand.kind), clock: g.readClock())
            XCTAssertEqual(scalarArray(afterEq.display.grains[0].text), [0xFA0C])
            XCTAssertTrue(afterEq.display.grains[0].chosen)
            XCTAssertNil(afterEq.display.grains[0].margin)
            // :1027 cycle() moves from non-first "\u{FA0C}" to its exact neighbor in grain_list.
            let cycledUp = core.handle(.flick(.up), clock: g.readClock()).display
            XCTAssertEqual(cycledUp.grains[0].text, framedEq.candidates[eqIdx + 1].text, "CP3(d) :1027 cycle neighbor")

            // :987 rank-1 NFC-equivalent does NOT learn.
            _ = core.handle(.cancel, clock: g.readClock())
            _ = core.handle(.setSegmentPrefix(false), clock: g.readClock())
            typeKeys(core, "j4", clock: g.readClock())
            let rRank1 = try XCTUnwrap(decodeRequests(core.handle(.pause, clock: g.readClock()).effects).first)
            let dRank1 = core.handle(.decodeReply(id: rRank1.id, rows: [.init(text: "\u{FA0C}")]), clock: g.readClock()).display
            let cRank1 = try XCTUnwrap(dRank1.candidates.first)
            let chosenRank1 = core.handle(.chooseCandidate(revision: dRank1.revision, text: cRank1.text, kind: cRank1.kind), clock: g.readClock())
            XCTAssertFalse(chosenRank1.effects.contains { if case .learn = $0 { return true }; return false }, "CP3(d) :987 rank-1 must not learn")
            g.close()
        }

        // (f) Recompute :876 equivalent tail preserves original text without overwriting, plus strip_ws (:845).
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: true, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            typeKeys(core, "ji3j4")
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let d0 = core.handle(.decodeReply(id: r0.id, rows: [.init(text: "我\u{FA0C}")])).display
            XCTAssertEqual(scalarArray(d0.grains[1].text), [0xFA0C])
            let pickStep = core.handle(.pickCharacter(revision: d0.revision, index: 0, text: "握"))
            let recomp = try XCTUnwrap(decodeRequests(pickStep.effects).first)
            XCTAssertEqual(recomp.purpose, .recompute)
            // Reply with NFC equivalent "\u{5140}" (with leading/trailing whitespace to also exercise :845 strip_ws).
            let d1 = core.handle(.decodeReply(id: recomp.id, rows: [.init(text: " \u{5140} ")])).display
            XCTAssertEqual(scalarArray(d1.grains[1].text), [0xFA0C], "CP3(f) :876 must keep original U+FA0C")
        }
    }

    // MARK: - CP4: Draft limits, self-select, 5-step Backspace & Segment lock, 66-grain j4, Swift FFI boundaries

    func testCP4BoundsSelfSelectBackspaceLocksAndBoundaries() throws {
        // "CP4: 17-char self-select, 4096B & NFD bounds, 5-step Backspace/Segment, 66-grain j4, and FFI boundaries"
        XCTAssertTrue(TaipoRustCoreInfo.isLinked, "CP4: TaipoRustCoreInfo.isLinked must be true")

        // (a) 17-letter Raw & En framed self-select succeed (keep text, chosen=true, margin=nil);
        // foreign 17-scalar rejected; 64B (16x4B) accepted.
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            let raw17 = String(repeating: "a", count: 17)
            typeKeys(core, raw17)
            let fRaw = core.handle(.step(.left)).display
            XCTAssertTrue(fRaw.framed)
            let rawCand = try XCTUnwrap(fRaw.candidates.first { $0.text == raw17 })
            let sRaw = core.handle(.chooseCandidate(revision: fRaw.revision, text: rawCand.text, kind: rawCand.kind)).display
            XCTAssertEqual(sRaw.grains[0].text, raw17)
            XCTAssertTrue(sRaw.grains[0].chosen)
            XCTAssertNil(sRaw.grains[0].margin)

            // 17-letter model En grain self-select
            _ = core.handle(.cancel)
            typeKeys(core, raw17)
            let req = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let dEn = core.handle(.decodeReply(id: req.id, rows: [.init(text: raw17, margins: [0.1])])).display
            let fEn = core.handle(.step(.left)).display
            let enCand = try XCTUnwrap(fEn.candidates.first { $0.text == raw17 })
            let sEn = core.handle(.chooseCandidate(revision: fEn.revision, text: enCand.text, kind: enCand.kind)).display
            XCTAssertEqual(sEn.grains[0].text, raw17)
            XCTAssertTrue(sEn.grains[0].chosen)
            XCTAssertNil(sEn.grains[0].margin)
            _ = dEn

            // Foreign 17-scalar PickCharacter rejected; 64B (16x4B emoji) accepted.
            let over17 = String(repeating: "b", count: 17)
            let rej17 = core.handle(.pickCharacter(revision: sEn.revision, index: 0, text: over17)).display
            XCTAssertEqual(rej17.grains[0].text, raw17)
            let ok64 = String(repeating: "😀", count: 16)
            XCTAssertEqual(ok64.utf8.count, 64)
            let acc64 = core.handle(.pickCharacter(revision: sEn.revision, index: 0, text: ok64)).display
            XCTAssertEqual(acc64.grains[0].text, ok64)
        }

        // (b) NFD "e\u{0301}" over NFC "é" at 4,096B rejected with endsDraft == false & sendWait preserved;
        // Space returns to end at 4,096B; non-space Key rejected keeping pending/sendWait; 64-layer-safe reopen_lock.
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            for _ in 0..<65 { typeKeys(core, "j4") }
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            var v = core.handle(.decodeReply(id: r0.id, rows: [.init(text: String(repeating: "誤", count: 65))])).display
            v = core.handle(.pickCharacter(revision: v.revision, index: 64, text: "\u{00E9}")).display
            let b64 = String(repeating: "😀", count: 16)
            for i in 0..<63 {
                v = core.handle(.pickCharacter(revision: v.revision, index: i, text: b64)).display
            }
            let b62 = String(repeating: "😀", count: 14) + "誤誤"
            v = core.handle(.pickCharacter(revision: v.revision, index: 63, text: b62)).display
            XCTAssertEqual(v.preedit.utf8.count, 4096)

            v = core.handle(.setSegmentPrefix(true)).display
            let legalEv = RustCompositionEvent.pickCharacter(revision: v.revision, index: 64, text: "\u{00E9}")
            XCTAssertTrue(core.endsDraft(legalEv))
            let sWait = core.handle(legalEv)
            let wait = try XCTUnwrap(sWait.display.sendWait)
            v = sWait.display

            let nfdEv = RustCompositionEvent.pickCharacter(revision: v.revision, index: 64, text: "e\u{0301}")
            XCTAssertFalse(core.endsDraft(nfdEv))
            let sNfd = core.handle(nfdEv)
            XCTAssertEqual(sNfd.display.preedit.utf8.count, 4096)
            XCTAssertEqual(sNfd.display.sendWait, wait)
            XCTAssertTrue(sNfd.effects.isEmpty)

            // Non-space key at 4096B rejected, sendWait preserved.
            let sKeyRej = core.handle(.key(ch: "a", touch: nil))
            XCTAssertEqual(sKeyRej.display.sendWait, wait)
            XCTAssertTrue(sKeyRej.effects.isEmpty)

            // Frame + Space at 4096B returns to end.
            _ = core.handle(.step(.left))
            let sSp = core.handle(.key(ch: " ", touch: nil)).display
            XCTAssertFalse(sSp.framed)
            XCTAssertEqual(sSp.caret, 65)

            // 64-layer-safe reopen_lock with headroom 1B < delta 3B.
            let rlCore = try XCTUnwrap(RustCompositionCoreFactory.makeWithTsv(
                settings: .init(segmentPrefix: false, learning: false),
                zhTsv: "j4\t\u{20000}\t100\nj4\tx\t50\n",
                memoryHandle: nil,
                applier: .none
            ))
            for _ in 0..<66 { typeKeys(rlCore, "j4") }
            let rr0 = try XCTUnwrap(decodeRequests(rlCore.handle(.pause).effects).first)
            var rv = rlCore.handle(.decodeReply(id: rr0.id, rows: [.init(text: String(repeating: "\u{20000}", count: 66))])).display
            rv = rlCore.handle(.pickCharacter(revision: rv.revision, index: 1, text: "a")).display
            for i in 2..<65 {
                rv = rlCore.handle(.pickCharacter(revision: rv.revision, index: i, text: b64)).display
            }
            rv = rlCore.handle(.setSegmentPrefix(true)).display
            rv = rlCore.handle(.tapHomophone(revision: rv.revision, text: "x")).display
            XCTAssertEqual(rv.locked, 1)
            let b62e = String(repeating: "😀", count: 15) + "\u{00E9}"
            rv = rlCore.handle(.pickCharacter(revision: rv.revision, index: 65, text: b62e)).display
            XCTAssertEqual(rv.preedit.utf8.count, 4096)
            for _ in 0..<65 { _ = rlCore.handle(.step(.left)) }
            rv = rlCore.handle(.backspace).display // deletes grain 1 ("a"), 4095B, caret == 1 == locked
            XCTAssertEqual(rv.preedit.utf8.count, 4095)
            XCTAssertEqual(rv.locked, 1)
            rv = rlCore.handle(.backspace).display // reopen_lock with headroom 1B < delta 3B
            XCTAssertEqual(rv.locked, 0)
            XCTAssertEqual(rv.grains[0].text, "x")
            XCTAssertEqual(rv.preedit.utf8.count, 4095)
        }

        // (c1) 5-step snapshot Backspace counterexample over UniFFI
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            for _ in 0..<64 { typeKeys(core, "j4") }
            typeKeys(core, "abc")
            XCTAssertEqual(core.keys().count, 131)
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            var v = core.handle(.decodeReply(id: r0.id, rows: [.init(text: String(repeating: "誤", count: 64) + "x")])).display
            let b64 = String(repeating: "😀", count: 16)
            for i in 0..<63 {
                v = core.handle(.pickCharacter(revision: v.revision, index: i, text: b64)).display
            }
            v = core.handle(.setSegmentPrefix(true)).display
            v = core.handle(.pickCharacter(revision: v.revision, index: 63, text: String(repeating: "😀", count: 14) + "誤誤")).display
            XCTAssertEqual(v.preedit.utf8.count, 4095)

            v = core.handle(.key(ch: "d", touch: nil)).display
            XCTAssertEqual(core.keys().count, 132)
            XCTAssertEqual(v.preedit.utf8.count, 4096)
            let r1 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            v = core.handle(.decodeReply(id: r1.id, rows: [.init(text: "x")])).display
            XCTAssertEqual(v.grains[64].start, 128)
            XCTAssertEqual(v.grains[64].end, 132)

            v = core.handle(.backspace).display // hits top.after -> 131 keys
            XCTAssertEqual(core.keys().count, 131)
            XCTAssertEqual(v.grains[64].end, 131)
            v = core.handle(.backspace).display // restores top.before
            XCTAssertEqual(v.grains[63].text, "誤")
            _ = core.handle(.step(.left))
            v = core.handle(.backspace).display // safely deletes 128..131
            XCTAssertEqual(core.keys().count, 128)
            XCTAssertEqual(v.grains.count, 64)
        }

        // (c2) 5-step Segment lock truncation + unlock over UniFFI
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            for _ in 0..<65 { typeKeys(core, "j4") }
            typeKeys(core, "abcd")
            XCTAssertEqual(core.keys().count, 134)
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            var v = core.handle(.decodeReply(id: r0.id, rows: [.init(text: String(repeating: "誤", count: 64) + "!x")])).display
            let b64 = String(repeating: "😀", count: 16)
            for i in 0..<63 {
                v = core.handle(.pickCharacter(revision: v.revision, index: i, text: b64)).display
            }
            v = core.handle(.pickCharacter(revision: v.revision, index: 63, text: String(repeating: "😀", count: 14) + "誤誤")).display
            XCTAssertEqual(v.preedit.utf8.count, 4096)
            v = core.handle(.setSegmentPrefix(true)).display
            let seg64 = v.grains.prefix(64).map(\.text).joined()
            XCTAssertEqual(seg64.utf8.count, 4094)
            v = core.handle(.tapSegment(revision: v.revision, text: seg64)).display
            XCTAssertEqual(v.locked, 64)
            _ = core.handle(.step(.left))
            _ = core.handle(.step(.left))
            _ = core.handle(.backspace) // delete "!"
            _ = core.handle(.key(ch: " ", touch: nil))
            v = core.handle(.backspace).display // truncates to 128 keys
            XCTAssertEqual(core.keys().count, 128)
            XCTAssertEqual(v.locked, 64)
            v = core.handle(.backspace).display // unlocks locked == 0, keeps 4094B text & 128 keys!
            XCTAssertEqual(v.locked, 0)
            XCTAssertEqual(core.keys().count, 128)
            XCTAssertEqual(v.preedit, seg64)
            let framed = core.handle(.step(.left)).display
            XCTAssertTrue(framed.framed)
            XCTAssertEqual(framed.caret, 64)
        }

        // (d) 66-grain j4 counterexample over UniFFI (shrink 65–66 first, then expand 1–64)
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            for _ in 0..<66 { typeKeys(core, "j4") }
            let r0 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            var v = core.handle(.decodeReply(id: r0.id, rows: [.init(text: String(repeating: "誤", count: 66))])).display
            v = core.handle(.pickCharacter(revision: v.revision, index: 64, text: "x")).display
            v = core.handle(.pickCharacter(revision: v.revision, index: 65, text: "x")).display
            let b64 = String(repeating: "😀", count: 16)
            for i in 0..<63 {
                v = core.handle(.pickCharacter(revision: v.revision, index: i, text: b64)).display
            }
            v = core.handle(.pickCharacter(revision: v.revision, index: 63, text: String(repeating: "😀", count: 14) + "誤誤")).display
            XCTAssertEqual(v.preedit.utf8.count, 4096)

            _ = core.handle(.setSegmentPrefix(true))
            _ = core.handle(.step(.left))
            let framed = core.handle(.step(.left)).display
            XCTAssertTrue(framed.framed)
            XCTAssertEqual(framed.caret, 65)
            XCTAssertFalse(framed.candidates.contains { $0.text == "兀" }, "CP4(d): over-limit '兀' must not appear in candidates")

            let afterFlick = core.handle(.flick(.up)).display
            XCTAssertEqual(afterFlick.preedit.utf8.count, 4096)
            XCTAssertEqual(afterFlick.grains[64].text, "x")

            let end = core.handle(.key(ch: " ", touch: nil)).display
            let longest = try XCTUnwrap(end.segments.last)
            XCTAssertEqual(longest.utf8.count, 4095)
            let locked = core.handle(.tapSegment(revision: end.revision, text: longest)).display
            XCTAssertEqual(locked.locked, 65)
        }

        // (e) Swift-side FFI boundary tests
        do {
            let core = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            // Invalid Key.ch rejected
            for badCh in ["", "ab", "你", "\n", "\u{7F}"] {
                _ = core.handle(.key(ch: badCh, touch: nil))
            }
            XCTAssertEqual(core.keys(), "")

            // KeyProb filtering: 17 entries truncated to 16; NaN/Inf/0/-1/non-ASCII dropped; NaN/Inf Touch -> nil.
            var probs: [RustCompositionKeyProb] = [
                .init(ch: "a", prob: .nan),
                .init(ch: "b", prob: .infinity),
                .init(ch: "c", prob: 0),
                .init(ch: "d", prob: -0.5),
                .init(ch: "你", prob: 0.5),
            ]
            for i in 0..<20 {
                probs.append(.init(ch: String(UnicodeScalar(97 + (i % 26))!), prob: 0.1))
            }
            let touchOk = RustCompositionTouch(x: 10, y: 20, keyProbs: probs)
            _ = core.handle(.key(ch: "a", touch: touchOk))
            _ = core.handle(.key(ch: "b", touch: .init(x: .nan, y: 1, keyProbs: [])))
            _ = core.handle(.key(ch: "c", touch: .init(x: 1, y: .infinity, keyProbs: [])))
            let pTouch = core.handle(.pause)
            let reqTouch = try XCTUnwrap(decodeRequests(pTouch.effects).first)
            XCTAssertEqual(reqTouch.touches.count, 3)
            XCTAssertEqual(reqTouch.touches[0]?.keyProbs.count, 11, "first 16 taken, 5 invalid dropped -> 11 kept")
            XCTAssertNil(reqTouch.touches[1])
            XCTAssertNil(reqTouch.touches[2])
            _ = core.handle(.cancel)

            // Exact-16 valid and exact-17 valid KeyProb boundary checks preserving exact order.
            let probs16: [RustCompositionKeyProb] = (0..<16).map { i in
                .init(ch: String(UnicodeScalar(97 + i)!), prob: Float(i + 1) * 0.01)
            }
            let probs17: [RustCompositionKeyProb] = (0..<17).map { i in
                .init(ch: String(UnicodeScalar(97 + i)!), prob: Float(i + 1) * 0.01)
            }
            _ = core.handle(.key(ch: "a", touch: .init(x: 1, y: 2, keyProbs: probs16)))
            _ = core.handle(.key(ch: "b", touch: .init(x: 3, y: 4, keyProbs: probs17)))
            let reqProbBounds = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            XCTAssertEqual(reqProbBounds.touches.count, 2)
            XCTAssertEqual(reqProbBounds.touches[0]?.keyProbs, probs16, "exact 16 valid KeyProbs kept in exact order")
            XCTAssertEqual(reqProbBounds.touches[1]?.keyProbs, Array(probs17.prefix(16)), "17th KeyProb truncated, first 16 kept in exact order")
            _ = core.handle(.cancel)

            // 256 / 257 keys
            for _ in 0..<256 { _ = core.handle(.key(ch: "a", touch: nil)) }
            XCTAssertEqual(core.keys().count, 256)
            _ = core.handle(.key(ch: "b", touch: nil))
            XCTAssertEqual(core.keys().count, 256)
            _ = core.handle(.cancel)

            // Negative & > UInt32.max Int index in PickCharacter (must NOT trap!)
            typeKeys(core, "ji3")
            let rNeg = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let dNeg = core.handle(.decodeReply(id: rNeg.id, rows: [.init(text: "我", margins: [.nan])])).display
            XCTAssertNil(dNeg.grains[0].margin, "NaN margin must degrade to nil")
            XCTAssertFalse(core.endsDraft(.pickCharacter(revision: dNeg.revision, index: -1, text: "握")))
            XCTAssertFalse(core.endsDraft(.pickCharacter(revision: dNeg.revision, index: Int(UInt32.max) + 1, text: "握")))
            let sNeg = core.handle(.pickCharacter(revision: dNeg.revision, index: -1, text: "握"))
            XCTAssertEqual(sNeg.display.grains[0].text, "我")
            let sOver = core.handle(.pickCharacter(revision: dNeg.revision, index: Int(UInt32.max) + 1, text: "握"))
            XCTAssertEqual(sOver.display.grains[0].text, "我")

            // Stale decode id is ignored with zero side effects.
            let stale = core.handle(.decodeReply(id: rNeg.id + 999, rows: [.init(text: "壞")]))
            XCTAssertEqual(stale.display.preedit, "我")
            XCTAssertTrue(stale.effects.isEmpty)

            // 32 rows accepted vs 33 rows -> DecodeFailed settling CommitWait; 512 vs 513 scalar row.
            _ = core.handle(.cancel)
            typeKeys(core, "ji3")
            let r32 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let rows32 = (0..<32).map { _ in RustCompositionReplyRow(text: "我", margins: []) }
            let d32 = core.handle(.decodeReply(id: r32.id, rows: rows32)).display
            XCTAssertEqual(d32.preedit, "我")

            _ = core.handle(.cancel)
            typeKeys(core, "ji3")
            let cw33 = try XCTUnwrap(decodeRequests(core.handle(.confirm).effects).first)
            let rows33 = (0..<33).map { _ in RustCompositionReplyRow(text: "我") }
            let s33 = core.handle(.decodeReply(id: cw33.id, rows: rows33))
            XCTAssertNil(core.pendingID())
            XCTAssertEqual(s33.display.preedit, "ji3", "CP4(e): 33-row reply must degrade to DecodeFailed")
            XCTAssertTrue(s33.effects.contains { if case .sendReady(_, .confirm) = $0 { return true }; return false })

            // Exact 512-scalar reply positive control: full 512-scalar preedit text preserved over real UniFFI.
            _ = core.handle(.cancel)
            typeKeys(core, "ji3")
            let r512 = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let okReply512 = String(repeating: "a", count: 512)
            let d512 = core.handle(.decodeReply(id: r512.id, rows: [.init(text: okReply512)])).display
            XCTAssertEqual(d512.preedit, okReply512, "CP4(e): exact 512-scalar reply must be accepted")

            for over513 in [String(repeating: "字", count: 513), String(repeating: "a", count: 513)] {
                _ = core.handle(.cancel)
                typeKeys(core, "ji3")
                let cw513 = try XCTUnwrap(decodeRequests(core.handle(.confirm).effects).first)
                let s513 = core.handle(.decodeReply(id: cw513.id, rows: [.init(text: over513)]))
                XCTAssertNil(core.pendingID())
                XCTAssertEqual(s513.display.preedit, "ji3", "CP4(e): 513-scalar reply must degrade to DecodeFailed")
                XCTAssertTrue(s513.effects.contains { if case .sendReady(_, .confirm) = $0 { return true }; return false })
            }

            // Exact 512-scalar manual memory accepted as hint; 513-scalar manual memory skipped (not truncated).
            let prov = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
            let gMem512 = try XCTUnwrap(prov.openGuarded(url: url("mem512.json")))
            let okMem512 = String(repeating: "字", count: 512)
            _ = try gMem512.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: okMem512, language: .zh, newWord: nil, persist: false)
            let cMem512 = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: gMem512.currentReadHandle(),
                applier: .hintBeforeDecode
            ))
            typeKeys(cMem512, "fm06xu4", clock: gMem512.readClock())
            let reqMem512 = try XCTUnwrap(decodeRequests(cMem512.handle(.pause, clock: gMem512.readClock()).effects).first)
            XCTAssertEqual(reqMem512.hints, [.init(keys: "fm06xu4", text: okMem512)], "CP4(e): exact 512-scalar manual memory must be accepted")
            gMem512.close()

            let gMem = try XCTUnwrap(prov.openGuarded(url: url("mem513.json")))
            _ = try gMem.addManualEntry(keys: "fm06xu4", contextPrefix: "", text: String(repeating: "字", count: 513), language: .zh, newWord: nil, persist: false)
            let cMem = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: gMem.currentReadHandle(),
                applier: .hintBeforeDecode
            ))
            typeKeys(cMem, "fm06xu4", clock: gMem.readClock())
            let reqMem513 = try XCTUnwrap(decodeRequests(cMem.handle(.pause, clock: gMem.readClock()).effects).first)
            XCTAssertTrue(reqMem513.hints.isEmpty, "513-scalar memory entry must be skipped, not truncated")
            gMem.close()

            // Text > 4,096B & SetContext > 65,536B rejected cleanly without panic, leaving state unchanged and 0 effects.
            _ = core.handle(.cancel)
            typeKeys(core, "ji3")
            let rOver = try XCTUnwrap(decodeRequests(core.handle(.pause).effects).first)
            let beforeOver = core.handle(.decodeReply(id: rOver.id, rows: [.init(text: "我")])).display
            XCTAssertEqual(beforeOver.preedit, "我")
            for overEvent in [
                RustCompositionEvent.setContext(String(repeating: "前", count: 25_000)), // 75,000B > 65,536B
                RustCompositionEvent.tapSegment(revision: beforeOver.revision, text: String(repeating: "a", count: 4097)),
                RustCompositionEvent.tapHomophone(revision: beforeOver.revision, text: String(repeating: "a", count: 4097)),
                RustCompositionEvent.pickCharacter(revision: beforeOver.revision, index: 0, text: String(repeating: "a", count: 4097)),
                RustCompositionEvent.chooseCandidate(revision: beforeOver.revision, text: String(repeating: "a", count: 4097), kind: .sentence),
            ] {
                let step = core.handle(overEvent)
                XCTAssertTrue(step.effects.isEmpty, "overlong event must produce 0 effects")
                XCTAssertEqual(step.display.revision, beforeOver.revision)
                XCTAssertEqual(step.display.preedit, beforeOver.preedit)
                XCTAssertEqual(step.display.grains, beforeOver.grains)
                XCTAssertEqual(step.display.locked, beforeOver.locked)
                XCTAssertEqual(step.display.candidates, beforeOver.candidates)
                XCTAssertEqual(core.keys(), "ji3")
            }

            // SetContext exact 65,536B legal upper bound (retaining tail 32 scalars) & 65,537B rejection
            // leaving prior context intact, proven end-to-end via Effect.learn.context over real UniFFI.
            let gCtx = try XCTUnwrap(prov.openGuarded(url: url("ctx-boundary.json")))
            let cCtx = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: true),
                memoryHandle: gCtx.currentReadHandle(),
                applier: .none
            ))
            typeKeys(cCtx, "fm06xu4", clock: gCtx.readClock())
            let legalCtx65536 = String(repeating: "a", count: 65_440) + String(repeating: "尾", count: 32)
            XCTAssertEqual(legalCtx65536.utf8.count, 65_536)
            _ = cCtx.handle(.setContext(legalCtx65536), clock: gCtx.readClock())
            let overCtx65537 = String(repeating: "x", count: 65_537)
            XCTAssertEqual(overCtx65537.utf8.count, 65_537)
            _ = cCtx.handle(.setContext(overCtx65537), clock: gCtx.readClock())
            let reqCtx = try XCTUnwrap(decodeRequests(cCtx.handle(.pause, clock: gCtx.readClock()).effects).first)
            let repCtx = cCtx.handle(
                .decodeReply(id: reqCtx.id, rows: [.init(text: "權利"), .init(text: "權力")]),
                clock: gCtx.readClock()
            )
            let chooseCtx = cCtx.handle(
                .chooseCandidate(revision: repCtx.display.revision, text: "權力", kind: .sentence),
                clock: gCtx.readClock()
            )
            let learnedContexts: [String] = chooseCtx.effects.compactMap { fx in
                if case let .learn(_, _, context) = fx { return context }
                return nil
            }
            XCTAssertEqual(
                learnedContexts,
                [String(repeating: "尾", count: 32)],
                "CP4(e): SetContext must accept 65,536B (tail 32) and reject 65,537B leaving prior context intact"
            )
            gCtx.close()

            // TSV checked limits & zero PII in error message.
            let secret = "PRIVATE_PII_TOKEN_CP4"
            for badTsv in [
                "\(secret)\t誤\n",
                "j4\t\(secret)\t-1\n",
                "j4\t\(secret)\t\(Int64.min)\n",
                "\(String(repeating: "a", count: 17))\t誤\t10\n",
            ] {
                do {
                    _ = try RustCompositionCoreFactory.makeWithTsv(
                        settings: .init(),
                        zhTsv: badTsv,
                        memoryHandle: nil,
                        applier: .none
                    )
                    XCTFail("expected invalid TSV error")
                } catch {
                    XCTAssertFalse(String(describing: error).contains(secret), "error must not leak TSV content")
                }
            }
            // > 256 homophones per key & > 32 readings per char & > 8 MiB TSV rejected
            let manyHomophones = (0...256).map { "j4\t\(UnicodeScalar(0x4E00 + $0)!)\t\($0)\n" }.joined()
            XCTAssertThrowsError(try RustCompositionCoreFactory.makeWithTsv(
                settings: .init(), zhTsv: manyHomophones, memoryHandle: nil, applier: .none
            ))
            let manyReadings = (0...32).map { i -> String in
                let a = UnicodeScalar(97 + (i / 26))!
                let b = UnicodeScalar(97 + (i % 26))!
                return "\(a)\(b)4\t誤\t10\n"
            }.joined()
            XCTAssertThrowsError(try RustCompositionCoreFactory.makeWithTsv(
                settings: .init(), zhTsv: manyReadings, memoryHandle: nil, applier: .none
            ))
            let hugeTsv = String(repeating: "a", count: 8 * 1024 * 1024 + 1)
            XCTAssertThrowsError(try RustCompositionCoreFactory.makeWithTsv(
                settings: .init(), zhTsv: hugeTsv, memoryHandle: nil, applier: .none
            ))

            // Instance endsDraft toggles on SetSegmentPrefix at the SAME revision (M-ENDS!).
            let endCore = try XCTUnwrap(RustCompositionCoreFactory.make(
                settings: .init(segmentPrefix: false, learning: false),
                memoryHandle: nil,
                applier: .none
            ))
            typeKeys(endCore, "j4")
            let rEnd = try XCTUnwrap(decodeRequests(endCore.handle(.pause).effects).first)
            let dOff = endCore.handle(.decodeReply(id: rEnd.id, rows: [.init(text: "誤")])).display
            let pickOk = RustCompositionEvent.pickCharacter(revision: dOff.revision, index: 0, text: "兀")
            XCTAssertFalse(endCore.endsDraft(pickOk))
            let dOn = endCore.handle(.setSegmentPrefix(true)).display
            XCTAssertEqual(dOn.revision, dOff.revision, "SetSegmentPrefix keeps same revision")
            XCTAssertTrue(endCore.endsDraft(pickOk), "M-ENDS: endsDraft must reflect updated segmentPrefix at same revision")
            let endStep = endCore.handle(pickOk)
            XCTAssertTrue(endStep.effects.contains { if case .sendReady(_, .endOfDraft) = $0 { return true }; return false })
        }
    }
}
