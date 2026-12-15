import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private final class MutableFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private final class MutableContext {
    var text: String
    init(_ text: String = "") { self.text = text }
}

private let personalMemoryRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func makeSessionTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeFastLexicon(in dir: URL) throws -> Lexicon {
    let zh = dir.appendingPathComponent("zh.tsv")
    let en = dir.appendingPathComponent("en.tsv")
    let zhRows = [
        "wj06\t團\t11320",
        "wj06\t糰\t45",
        "g4cl3\t是好\t482",
        "g4cl3\t示好\t7",
        "w8 y94\t他在\t569",
        "w8 y94\t她在\t139",
        "up \t因\t38348",
        "up \t音\t10860",
    ].joined(separator: "\n") + "\n"
    let enRows = [
        "the\t35",
        "hello\t35",
        "hell\t35",
        "world\t35",
    ].joined(separator: "\n") + "\n"
    try Data(zhRows.utf8).write(to: zh)
    try Data(enRows.utf8).write(to: en)
    return try Lexicon(zhURL: zh, enURL: en)
}

@Suite struct PersonalMemorySessionTests {
    @Test("SL6: context-matched learned candidate stays pinned at #1 ahead of Key2Text generated candidates; mismatched context yields to Key2Text")
    func contextLearnedPinnedAheadOfKey2Text() throws {
        let dir = try makeSessionTempDir("sl6")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: dir.appendingPathComponent("user.json"))
        let ctx = MutableContext("買了一個飯")
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true },
            isSecureInput: { false }
        )
        session.precedingText = { ctx.text }

        // Teach "wj06" -> "糰" in context "買了一個飯".
        for key in parseKeys("wj06{Down}{Down}{Enter}") { _ = session.handle(key) }

        // 1. Same context: #1 is .learned "糰", stays pinned ahead of Key2Text insertGenerated & commit-wait!
        for key in parseKeys("wj06") { _ = session.handle(key) }
        try #require(session.candidates.first?.text == "糰")
        try #require(session.candidates.first?.source == .learned)

        #expect(session.insertGenerated(["模型團", "糰", "模型二"], ifBuffer: session.buffer))
        #expect(session.candidates[0].text == "糰")
        #expect(session.candidates[0].source == .learned)
        #expect(session.candidates[1].text == "模型團")
        #expect(session.candidates[1].source == .generated)

        var helperCalled = 0
        let outcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { _, _ in
            helperCalled += 1
            return .success(.init(text: "團", helperMs: 4, roundTripMs: 5))
        }
        #expect(outcome == .skipped)
        #expect(helperCalled == 0)
        #expect(session.handle(.enter).commit == "糰")

        // 2. Unrelated context "參加旅行": NOT .learned, so Key2Text takes #1 normally!
        ctx.text = "參加旅行"
        for key in parseKeys("wj06") { _ = session.handle(key) }
        #expect(session.candidates.first?.text == "團")
        #expect(session.candidates.first?.source == .lexicon)
        #expect(session.insertGenerated(["模型旅行團"], ifBuffer: session.buffer))
        #expect(session.candidates.first?.text == "模型旅行團")
        #expect(session.candidates.first?.source == .generated)
        _ = session.handle(.escape)

        for key in parseKeys("wj06") { _ = session.handle(key) }
        let mismatchOutcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { _, _ in
            helperCalled += 1
            return .success(.init(text: "模型旅行團", helperMs: 4, roundTripMs: 5))
        }
        #expect(mismatchOutcome == .inserted(.init(text: "模型旅行團", helperMs: 4, roundTripMs: 5)))
        #expect(helperCalled == 1)
    }

    @Test("SL7: Sources/TaipoCore and Sources/TaipoIME contain zero Carbon, AppKit, or InputMethodKit imports")
    func pureSwiftPlatformBoundary() throws {
        let forbidden = ["import Carbon", "import AppKit", "import InputMethodKit"]
        var checkedFiles = 0
        for moduleDir in ["Sources/TaipoCore", "Sources/TaipoIME"] {
            let root = personalMemoryRepoRoot.appendingPathComponent(moduleDir)
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                checkedFiles += 1
                let source = try String(contentsOf: file, encoding: .utf8)
                for imp in forbidden {
                    #expect(!source.contains(imp), "\(file.lastPathComponent) must not contain \(imp)")
                }
            }
        }
        #expect(checkedFiles >= 10, "positive control: inspected TaipoCore and TaipoIME Swift files")
    }

    @Test("SL8: Red Line A blocks v2 entry writes across all commit methods when Secure Input taints the buffer; positive control writes after")
    func redLineABlocksV2Writes() throws {
        let dir = try makeSessionTempDir("sl8")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
        let secure = MutableFlag(true)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            isSecureInput: { secure.value }
        )
        session.precedingText = { "買了一個飯" }

        // Tainted buffer committed via Enter, Tab (.other), focus loss, click, Space -> 0 v2 entries!
        for action in ["enter", "other", "focusLoss", "select", "space"] {
            secure.value = true
            for key in parseKeys("g4cl3{Down}") { _ = session.handle(key) }
            secure.value = false // even if Secure Input turns off before commit!
            switch action {
            case "enter": _ = session.handle(.enter)
            case "other": _ = session.handle(.other)
            case "focusLoss": _ = session.commitComposition()
            case "select": _ = session.select(1)
            case "space": _ = session.handle(.space)
            default: break
            }
            #expect(decoder.listPersonalEntries().isEmpty, "action=\(action) must write 0 v2 entries")
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // Positive control: fresh clean buffer after Secure Input ends writes v2 entry.
        secure.value = false
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { _ = session.handle(key) }
        #expect(decoder.listPersonalEntries().count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("SL9: Red Line B extension blocks bare single-token ASCII on Enter, Tab (.other), non-layout .char, and focus-loss commitComposition; positive controls still learn")
    func redLineBExtendedGuard() throws {
        // 1. Bare single-token ASCII ("teh") blocked on Enter, Tab (.other), non-layout .char (R27), AND focus-loss (commitComposition).
        for commitWay in ["enter", "tabOther", "nonLayoutChar", "commitComposition"] {
            let dir = try makeSessionTempDir("sl9-\(commitWay)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, isSecureInput: { false })

            for key in parseKeys("teh") { _ = session.handle(key) }
            let idx = try #require(session.candidates.firstIndex { $0.text == "teh" })
            try #require(idx > 0)
            for _ in 0 ... idx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)

            let committed: String?
            switch commitWay {
            case "enter": committed = session.handle(.enter).commit
            case "tabOther": committed = session.handle(.other).commit
            case "nonLayoutChar": committed = session.handle(.char("\u{7F}")).commit
            case "commitComposition": committed = session.commitComposition()
            default: committed = nil
            }
            #expect(committed == "teh")
            #expect(decoder.listPersonalEntries().isEmpty, "\(commitWay) must NOT auto-learn bare single-token ASCII")
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // 2. Positive control A: Chinese word committed via Tab (.other), non-layout .char (R27), and commitComposition STILL learns.
        for commitWay in ["tabOther", "nonLayoutChar", "commitComposition"] {
            let dir = try makeSessionTempDir("sl9-zh-\(commitWay)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, isSecureInput: { false })
            for key in parseKeys("g4cl3{Down}{Down}") { _ = session.handle(key) }
            let committed: String?
            switch commitWay {
            case "tabOther": committed = session.handle(.other).commit
            case "nonLayoutChar": committed = session.handle(.char("\u{7F}")).commit
            case "commitComposition": committed = session.commitComposition()
            default: committed = nil
            }
            #expect(committed == "示好")
            #expect(decoder.listPersonalEntries().count == 1, "\(commitWay) must still learn Chinese word")
        }

        // 3. Positive control B: Multi-word English phrase committed via Tab (.other) and commitComposition STILL learns.
        for commitWay in ["tabOther", "commitComposition"] {
            let dir = try makeSessionTempDir("sl9-multi-\(commitWay)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, wholeSentenceKey2Text: { true }, isSecureInput: { false })
            for key in parseKeys("hello{Space}world") { _ = session.handle(key) }
            let literalIdx = try #require(session.candidates.firstIndex { $0.text == "hello world" })
            if literalIdx == 0 {
                #expect(session.insertGenerated("模型不同", ifBuffer: session.buffer))
                let idxAfter = try #require(session.candidates.firstIndex { $0.text == "hello world" })
                try #require(idxAfter > 0)
                for _ in 0 ... idxAfter { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            } else {
                for _ in 0 ... literalIdx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            }
            #expect(session.markedText == "hello world")
            let committed = commitWay == "tabOther" ? session.handle(.other).commit : session.commitComposition()
            #expect(committed == "hello world")
            #expect(decoder.listPersonalEntries().count == 1, "\(commitWay) must still learn multi-word English")
        }

        // 4. Positive control C (M86): Mixed CJK+ASCII committed via BOTH Tab (.other) AND focus-loss (commitComposition) STILL learns!
        for commitWay in ["tabOther", "commitComposition"] {
            let dir = try makeSessionTempDir("sl9-mixed-\(commitWay)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, isSecureInput: { false })
            for key in parseKeys("g4cl3hello") { _ = session.handle(key) }
            // Find a mixed CJK+ASCII candidate at index > 0 (or insert generated at #1 so #2 is mixed CJK+ASCII).
            var mixedIdx = session.candidates.dropFirst().firstIndex {
                !$0.text.allSatisfy(\.isASCII) && $0.text.contains(where: \.isASCII) && $0.source != .generated
            }
            if mixedIdx == nil {
                #expect(session.insertGenerated("模型替代", ifBuffer: session.buffer))
                mixedIdx = session.candidates.dropFirst().firstIndex {
                    !$0.text.allSatisfy(\.isASCII) && $0.text.contains(where: \.isASCII) && $0.source != .generated
                }
            }
            let targetIdx = try #require(mixedIdx, "expected mixed CJK+ASCII candidate at index > 0")
            for _ in 0 ... targetIdx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            let expected = session.markedText
            #expect(!expected.allSatisfy(\.isASCII) && expected.contains(where: \.isASCII), "must be mixed CJK+ASCII")
            let committed = commitWay == "tabOther" ? session.handle(.other).commit : session.commitComposition()
            #expect(committed == expected)
            #expect(decoder.listPersonalEntries().count == 1, "M86: \(commitWay) must still learn mixed CJK+ASCII")
        }

        // 5. Positive control D: Explicit Space / digit / click selection of single-token ASCII STILL learns.
        for commitWay in ["space", "digit", "click"] {
            let dir = try makeSessionTempDir("sl9-explicit-\(commitWay)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")
            let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, isSecureInput: { false })
            for key in parseKeys("teh") { _ = session.handle(key) }
            let idx = try #require(session.candidates.firstIndex { $0.text == "teh" })
            try #require(idx > 0)
            switch commitWay {
            case "space":
                for _ in 0 ... idx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
                #expect(session.handle(.space).commit == "teh ")
            case "digit":
                _ = session.handle(.down)
                #expect(session.handle(.char(Character("\(idx + 1)"))).commit == "teh")
            case "click":
                #expect(session.select(idx) == "teh")
            default: break
            }
            #expect(decoder.listPersonalEntries().count == 1, "explicit \(commitWay) must still learn ASCII word")
        }
    }

    @Test("SL12: cross-process deletion race is resolved when ID-only sync event arrives at IME and rewrites disk without deleted entry")
    func crossProcessDeletionRaceResolution() throws {
        let dir = try makeSessionTempDir("sl12")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")

        // IME starts with two entries: E1 ("g4cl3" -> "示好") and E2 ("w8 y94" -> "她在").
        let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
        guard case let .recorded(e1ID) = try imeDecoder.learn(input: "g4cl3", chosen: "示好") else {
            Issue.record("expected e1"); return
        }
        guard case let .recorded(e2ID) = try imeDecoder.learn(input: "w8 y94", chosen: "她在") else {
            Issue.record("expected e2"); return
        }

        // Settings deletes E1 with tombstone and captures the ID-only sync event (not delivered to IME yet!).
        var capturedEvent: PersonalMemorySyncEvent?
        let deleted = try UserDictionaryStore.forget(entryID: e1ID, addTombstone: true, at: url) { event in
            capturedEvent = event
        }
        #expect(deleted)
        let syncEvent = try #require(capturedEvent)

        // RACE: Before syncEvent arrives, IME learns E3 ("wj06" -> "糰" in context) and writes stale memory (resurrecting E1 on disk!).
        _ = try imeDecoder.learn(input: "wj06", chosen: "糰", precedingText: "一個飯")
        #expect(UserDictionaryStore.listEntries(at: url).contains { $0.id == e1ID }, "positive control: race resurrected E1 on disk")

        // Now syncEvent arrives at IME: IME deletes E1 from memory, adds tombstone, and rewrites disk!
        try imeDecoder.applySyncEvent(syncEvent, persist: true)

        // Verify both IME memory AND disk have E1 removed, tombstone present, and E2 + E3 intact!
        #expect(!imeDecoder.listPersonalEntries().contains { $0.id == e1ID })
        #expect(imeDecoder.listPersonalEntries().contains { $0.id == e2ID })
        #expect(imeDecoder.listPersonalEntries().contains { $0.keys == "wj06" && $0.text == "糰" })
        #expect(imeDecoder.listPersonalTombstones().contains { $0.keys == "g4cl3" && $0.text == "示好" })
        #expect(imeDecoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")

        let onDisk = UserDictionaryStore.listEntries(at: url)
        #expect(!onDisk.contains { $0.id == e1ID }, "E1 must be gone from disk after sync")
        #expect(onDisk.contains { $0.id == e2ID })
        #expect(UserDictionaryStore.listTombstones(at: url).contains { $0.keys == "g4cl3" && $0.text == "示好" })
    }

    @Test("SL1: B1 end-to-end v1 user.json listEntries -> forget(addTombstone: true) succeeds, persists v2, and notifies once")
    func v1ListAndForgetEndToEnd() throws {
        let dir = try makeSessionTempDir("sl1-b1-e2e")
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

        let listed = UserDictionaryStore.listEntries(at: url)
        let target = try #require(listed.first { $0.keys == "g4cl3" && $0.text == "示好" })
        // Reloading un-migrated v1 returns identical ID.
        #expect(UserDictionaryStore.listEntries(at: url).first { $0.keys == "g4cl3" }?.id == target.id)

        var notified = 0
        var captured: PersonalMemorySyncEvent?
        let removed = try UserDictionaryStore.forget(entryID: target.id, addTombstone: true, at: url) { event in
            notified += 1
            captured = event
        }
        #expect(removed, "B1: forget on v1 entry ID from listEntries MUST succeed")
        #expect(notified == 1, "B1: sync notification must be posted once")
        #expect(captured?.opcode == .forgetWithTombstone)
        #expect(captured?.entryID == target.id)

        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(raw?["version"] as? Int == 2, "B1: file must now be v2 on disk")
        #expect(!UserDictionaryStore.listEntries(at: url).contains { $0.keys == "g4cl3" && $0.text == "示好" })
        #expect(UserDictionaryStore.listTombstones(at: url).contains { $0.keys == "g4cl3" && $0.text == "示好" })
    }

    @Test("SL10: N4 corrupt user.json listEntries does not mutate disk and clear quarantines without throwing and posts notification")
    func corruptFileReadOnlyListAndCleanClear() throws {
        let dir = try makeSessionTempDir("sl10-n4")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("user.json")
        try Data("{corrupt json".utf8).write(to: url)

        // Read-only helpers (N4, R23, R24, R25) must NOT quarantine or move the corrupt file on disk.
        #expect(UserDictionaryStore.listEntries(at: url).isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path), "R23: read-only listEntries must not mutate corrupt file")
        #expect(UserDictionaryStore.listTombstones(at: url).isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path), "R24: read-only listTombstones must not mutate corrupt file")
        #expect(UserDictionaryStore.entryCount(at: url) == 0)
        #expect(FileManager.default.fileExists(atPath: url.path), "read-only entryCount must not mutate corrupt file")
        #expect(UserDictionaryStore.autoEntryCount(at: url) == 0)
        #expect(FileManager.default.fileExists(atPath: url.path), "R25: read-only autoEntryCount must not mutate corrupt file")
        #expect(!UserDictionaryFile.hasPreservedData(at: url))
        #expect(FileManager.default.fileExists(atPath: url.path), "read-only hasPreservedData must not mutate corrupt file")
        let filesBeforeClear = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!filesBeforeClear.contains { $0.hasPrefix("user.json.corrupt-") }, "N4: read-only helpers must create zero .corrupt-* files")

        // UserDictionaryStore.clear on corrupt file must NOT throw, must quarantine it, and must post notification!
        var posted = 0
        var removedCount = 0
        let cleared = try UserDictionaryStore.clear(
            at: url,
            remove: { u in
                removedCount += 1
                try FileManager.default.removeItem(at: u)
            },
            notify: { posted += 1 }
        )
        #expect(cleared)
        #expect(posted == 1, "N4: clear on corrupt file must still post notification")
        #expect(removedCount == 0, "N4: quarantined corrupt file must not trigger remove(url) fileNotFound")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("user.json.corrupt-") }, "N4: corrupt file must be quarantined")
        #expect(!files.contains("user.json"))
    }

    @Test("SL12: plain forget race (M59), multi-context tombstone sync (B4), removeTombstone sync (M62), and clearAuto sync (M63)")
    func syncEventsAllOpcodesAndMultiContextTombstone() throws {
        // 1. M59: Plain forget (addTombstone: false) cross-process race.
        do {
            let dir = try makeSessionTempDir("sl12-m59")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")

            let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            guard case let .recorded(e1ID) = try imeDecoder.learn(input: "g4cl3", chosen: "示好") else {
                Issue.record("expected e1"); return
            }
            guard case let .recorded(e2ID) = try imeDecoder.learn(input: "w8 y94", chosen: "她在") else {
                Issue.record("expected e2"); return
            }

            var capturedEvent: PersonalMemorySyncEvent?
            let deleted = try UserDictionaryStore.forget(entryID: e1ID, addTombstone: false, at: url) { event in
                capturedEvent = event
            }
            #expect(deleted)
            let syncEvent = try #require(capturedEvent)
            #expect(syncEvent.opcode == .forget)
            #expect(syncEvent.tombstoneID == nil)

            // RACE: IME persists another word before sync arrives, resurrecting E1 on disk.
            _ = try imeDecoder.learn(input: "wj06", chosen: "糰", precedingText: "一個飯")
            #expect(UserDictionaryStore.listEntries(at: url).contains { $0.id == e1ID })

            // Sync arrives -> E1 removed from IME RAM and disk, no tombstone added.
            try imeDecoder.applySyncEvent(syncEvent, persist: true)
            #expect(!imeDecoder.listPersonalEntries().contains { $0.id == e1ID }, "M59: E1 must be removed from IME RAM")
            #expect(imeDecoder.listPersonalTombstones().isEmpty)
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好")
            #expect(!UserDictionaryStore.listEntries(at: url).contains { $0.id == e1ID })
            #expect(imeDecoder.listPersonalEntries().contains { $0.id == e2ID })

            // Persisting another word afterward must NOT resurrect E1!
            _ = try imeDecoder.learn(input: "up ", chosen: "音", precedingText: "聲音")
            #expect(!UserDictionaryStore.listEntries(at: url).contains { $0.id == e1ID }, "M59: E1 must not resurrect on subsequent persist")
        }

        // 2. B4: Cross-process forgetWithTombstone sync purges ALL .auto entries for (keys, text) across contexts while keeping .manual.
        do {
            let dir = try makeSessionTempDir("sl12-b4-sync")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")

            let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            guard case let .recorded(todayID) = try imeDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "今天") else {
                Issue.record("expected today"); return
            }
            _ = try imeDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "明天")
            let manual = try imeDecoder.addManualEntry(keys: "g4cl3", contextPrefix: "公司", text: "示好", language: .zh)

            var syncEvent: PersonalMemorySyncEvent?
            #expect(try UserDictionaryStore.forget(entryID: todayID, addTombstone: true, at: url) { syncEvent = $0 })
            let event = try #require(syncEvent)
            try imeDecoder.applySyncEvent(event, persist: true)

            #expect(imeDecoder.listPersonalEntries().map(\.id) == [manual.id], "B4 sync: both .auto purged, .manual kept")
            #expect(imeDecoder.listPersonalTombstones().count == 1)
            #expect(imeDecoder.listPersonalTombstones().first?.id == event.tombstoneID)
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "明天").candidates.first?.text == "是好")
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "公司").candidates.first?.text == "示好")
        }

        // 3. M62: Direct applySyncEvent(.removeTombstone) updates IME RAM immediately and restores learning.
        do {
            let dir = try makeSessionTempDir("sl12-m62")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")

            let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            guard case let .recorded(eID) = try imeDecoder.learn(input: "g4cl3", chosen: "示好") else {
                Issue.record("expected eID"); return
            }
            #expect(try imeDecoder.forget(entryID: eID, addTombstone: true))
            let tombID = try #require(imeDecoder.listPersonalTombstones().first?.id)
            try #require(try imeDecoder.learn(input: "g4cl3", chosen: "示好") == .blockedByTombstone)

            var syncEvent: PersonalMemorySyncEvent?
            #expect(try UserDictionaryStore.removeTombstone(id: tombID, at: url) { syncEvent = $0 })
            let event = try #require(syncEvent)
            #expect(event.opcode == .removeTombstone)

            try imeDecoder.applySyncEvent(event, persist: true)
            #expect(imeDecoder.listPersonalTombstones().isEmpty, "M62: tombstone must be removed from IME RAM")
            if case .recorded = try imeDecoder.learn(input: "g4cl3", chosen: "示好") {} else {
                Issue.record("M62: learning must be restored immediately after removeTombstone sync")
            }
        }

        // 4. M63: Direct applySyncEvent(.clearAuto) updates IME RAM immediately while preserving .manual.
        do {
            let dir = try makeSessionTempDir("sl12-m63")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")

            let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            _ = try imeDecoder.learn(input: "g4cl3", chosen: "示好")
            let manual = try imeDecoder.addManualEntry(keys: "wj06", contextPrefix: "", text: "糰", language: .zh)
            try #require(imeDecoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")

            try imeDecoder.applySyncEvent(PersonalMemorySyncEvent(opcode: .clearAuto), persist: true)
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好", "M63: clearAuto sync must clear auto entries in IME RAM")
            #expect(imeDecoder.listPersonalEntries().map(\.id) == [manual.id], "M63: clearAuto sync must preserve manual entries")
        }
        // 5. R12: Disk-tombstone sync branch — IME RAM holds .auto entries for (keys, text) across contexts
        // with DIFFERENT entry IDs from event.entryID, while disk already holds the tombstone matching event.tombstoneID.
        do {
            let dir = try makeSessionTempDir("sl12-r12-disk-tombstone")
            defer { try? FileManager.default.removeItem(at: dir) }
            let lex = try makeFastLexicon(in: dir)
            let url = dir.appendingPathComponent("user.json")

            let imeDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            _ = try imeDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "今天")
            _ = try imeDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "明天")
            let manual = try imeDecoder.addManualEntry(keys: "g4cl3", contextPrefix: "公司", text: "示好", language: .zh)
            try #require(imeDecoder.listPersonalEntries().count == 3)

            // Another process writes a third .auto entry with a distinct entryID not present in imeDecoder's RAM,
            // then Settings forgets that entryID with a tombstone (persisting the tombstone to disk).
            let otherProcessDecoder = try Decoder(lexicon: lex, userDictionaryURL: url)
            guard case let .recorded(otherEntryID) = try otherProcessDecoder.learn(input: "g4cl3", chosen: "示好", precedingText: "後天") else {
                Issue.record("expected otherEntryID"); return
            }
            try #require(!imeDecoder.listPersonalEntries().contains { $0.id == otherEntryID })

            var syncEvent: PersonalMemorySyncEvent?
            #expect(try UserDictionaryStore.forget(entryID: otherEntryID, addTombstone: true, at: url) { syncEvent = $0 })
            let event = try #require(syncEvent)
            #expect(event.opcode == .forgetWithTombstone)
            #expect(event.entryID == otherEntryID)
            let tombstoneID = try #require(event.tombstoneID)
            try #require(UserDictionaryStore.listTombstones(at: url).contains { $0.id == tombstoneID })

            // Apply sync event to IME: takes the disk-tombstone branch and purges ALL .auto entries for (g4cl3, 示好)
            // from BOTH IME RAM and disk while preserving the .manual entry.
            try imeDecoder.applySyncEvent(event, persist: true)

            #expect(imeDecoder.listPersonalEntries().map(\.id) == [manual.id], "R12: disk-tombstone sync must purge all .auto entries from IME RAM while preserving .manual")
            #expect(UserDictionaryStore.listEntries(at: url).map(\.id) == [manual.id], "R12: disk-tombstone sync must purge all .auto entries from disk while preserving .manual")
            #expect(imeDecoder.listPersonalTombstones().map(\.id) == [tombstoneID])
            #expect(UserDictionaryStore.listTombstones(at: url).map(\.id) == [tombstoneID])
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "今天").candidates.first?.text == "是好")
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "明天").candidates.first?.text == "是好")
            #expect(imeDecoder.decode("g4cl3", previousLanguage: nil, precedingText: "公司").candidates.first?.text == "示好")
        }
    }

    private static func extractBraceBody(in source: String, after marker: String) throws -> String {
        let markerRange = try #require(source.range(of: marker), "missing marker: \(marker)")
        let openBrace = try #require(source.range(of: "{", range: markerRange.upperBound..<source.endIndex), "missing opening brace after \(marker)")
        var depth = 0
        var idx = openBrace.lowerBound
        while idx < source.endIndex {
            let ch = source[idx]
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[openBrace.lowerBound...idx])
                }
            }
            idx = source.index(after: idx)
        }
        Issue.record("unterminated brace body after \(marker)")
        return ""
    }

    @Test("SL2 & SL12: static source-wiring tests confirm TaipoIMEApp wires precedingText (M82) and personalMemorySynced (M84)")
    func imeAppStaticWiringForPrecedingTextAndSync() throws {
        let main = try String(contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)

        // M82: router wires session.precedingText to Self.textBeforeCursor.
        let routerStart = try #require(main.range(of: "private lazy var router = KeyRouter"))
        let routerEnd = try #require(main.range(of: "return session", range: routerStart.upperBound..<main.endIndex))
        let routerBody = main[routerStart.upperBound..<routerEnd.lowerBound]
        #expect(routerBody.contains("session.precedingText ="), "M82: TaipoIMEApp must wire session.precedingText")
        #expect(routerBody.contains("Self.textBeforeCursor("), "M82: session.precedingText must read textBeforeCursor")

        // M84: extract ONLY the closure body of `addObserver(forName: UserDictionaryStore.synced`
        // (bounded before its closing brace) so stubbing out only the synced observer FAILS this test.
        let syncedClosureBody = try Self.extractBraceBody(in: main, after: "addObserver(forName: UserDictionaryStore.synced")
        #expect(!syncedClosureBody.contains("addObserver("), "M84: extracted range must be scoped to synced observer closure only")
        #expect(syncedClosureBody.contains("PersonalMemorySyncEvent.from(userInfo:"), "M84: synced observer closure must parse PersonalMemorySyncEvent")
        #expect(syncedClosureBody.contains("applyPersonalMemoryNotification("), "M84: synced observer closure must call applyPersonalMemoryNotification")
        #expect(main.contains("decoder.applySyncEvent("), "M84: handler must call decoder.applySyncEvent")
    }

    @Test("SL5: static source test confirms TaipoSettingsApp forget and removeTombstone check Bool return values (R05, R06)")
    func settingsForgetAndRemoveTombstoneCheckReturnValues() throws {
        let settings = try String(
            contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"),
            encoding: .utf8
        )

        // R05: SettingsModel.forget(_:addTombstone:) must capture and branch on the Bool return value.
        let forgetBody = try Self.extractBraceBody(in: settings, after: "func forget(_ entry: PersonalEntry, addTombstone: Bool)")
        #expect(forgetBody.contains("let removed = try UserDictionaryStore.forget("), "R05: forget must capture Bool return value")
        #expect(forgetBody.contains("if removed {"), "R05: forget must branch directly on removed Bool")
        #expect(!forgetBody.contains("if true ||"), "R05: forget must not short-circuit removed check")
        #expect(forgetBody.contains("} else {"), "R05: forget must handle false return value")
        #expect(forgetBody.contains("操作失敗：找不到"), "R05: forget must report missing-entry failure status")

        // R06: SettingsModel.removeTombstone(_:) must capture and branch on the Bool return value.
        let removeBody = try Self.extractBraceBody(in: settings, after: "func removeTombstone(_ tombstone: PersonalTombstone)")
        #expect(removeBody.contains("let removed = try UserDictionaryStore.removeTombstone("), "R06: removeTombstone must capture Bool return value")
        #expect(removeBody.contains("if removed {"), "R06: removeTombstone must branch directly on removed Bool")
        #expect(!removeBody.contains("if true ||"), "R06: removeTombstone must not short-circuit removed check")
        #expect(removeBody.contains("} else {"), "R06: removeTombstone must handle false return value")
        #expect(removeBody.contains("操作失敗：找不到"), "R06: removeTombstone must report missing-tombstone failure status")
    }

    @Test("SL15: Spec 010 clear clears auto entries while preserving manual entries and tombstones; resetAll clears everything")
    func clearAutoPreservesManualAndTombstonesAndResetAllClearsAll() throws {
        let dir = try makeSessionTempDir("sl15")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)

        // Populate: 1 auto entry + 1 auto new word, 1 manual entry + 1 manual new word, 1 tombstone.
        guard case let .recorded(autoToTombstoneID) = try decoder.learn(input: "w8 y94", chosen: "她在") else {
            Issue.record("expected recorded"); return
        }
        #expect(try decoder.forget(entryID: autoToTombstoneID, addTombstone: true))
        _ = try decoder.learn(input: "g4cl3", chosen: "示好")
        _ = try decoder.learn(input: "taipo", chosen: "Taipo")
        let manual = try decoder.addManualEntry(keys: "wj06", contextPrefix: "", text: "糰", language: .zh)
        let manualWordEntry = try decoder.addManualEntry(keys: "zephyr", contextPrefix: "", text: "Zephyr", language: .en)

        try #require(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "示好")
        try #require(decoder.decode("wj06", previousLanguage: nil).candidates.first?.text == "糰")
        try #require(decoder.decode("taipi", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Taipo"))
        try #require(decoder.decode("zephye", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Zephyr"))
        try #require(decoder.listPersonalTombstones().count == 1)

        // 1. Spec 010 primary clear: clears auto entries & auto new words, preserves manual entries, manual new words, + tombstones!
        var clearPosted = 0
        var removedPaths: [URL] = []
        let cleared = try UserDictionaryStore.clear(at: url, remove: { removedPaths.append($0) }, notify: { clearPosted += 1 })
        #expect(cleared)
        #expect(clearPosted == 1)
        #expect(removedPaths.isEmpty, "file is rewritten preserving manual + tombstones rather than deleted")

        // Apply clearAuto to running IME memory.
        decoder.clearUserDictionary()
        #expect(decoder.decode("g4cl3", previousLanguage: nil).candidates.first?.text == "是好", "auto entry cleared immediately in memory")
        #expect(decoder.decode("wj06", previousLanguage: nil).candidates.first?.text == "糰", "manual entry preserved")
        // M51 & M52: auto fuzzy user word is removed while manual fuzzy user word is preserved!
        #expect(!decoder.decode("taipi", previousLanguage: nil).candidates.map(\.text).contains("Taipo"), "M51: .auto new word must be removed on clear")
        #expect(decoder.decode("zephye", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Zephyr"), "M52: .manual new word must be preserved on clear")
        #expect(Set(decoder.listPersonalEntries().map(\.id)) == Set([manual.id, manualWordEntry.id]))
        #expect(decoder.listPersonalTombstones().count == 1, "tombstone preserved")
        #expect(try decoder.learn(input: "w8 y94", chosen: "她在") == .blockedByTombstone, "preserved tombstone still blocks auto learn")

        // On disk: manual entries + manual new word + tombstone preserved, auto entries & auto new word gone.
        let reloaded = try Decoder(lexicon: lex, userDictionaryURL: url)
        #expect(Set(UserDictionaryStore.listEntries(at: url).map(\.id)) == Set([manual.id, manualWordEntry.id]))
        #expect(UserDictionaryStore.listTombstones(at: url).count == 1)
        #expect(!reloaded.decode("taipi", previousLanguage: nil).candidates.map(\.text).contains("Taipo"), "M51: .auto new word gone on disk")
        #expect(reloaded.decode("zephye", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("Zephyr"), "M52: .manual new word preserved on disk")

        // 2. Secondary resetAll: removes file (via injected remover) and clears manual + tombstones too!
        var resetPosted = 0
        let resetDone = try UserDictionaryStore.resetAll(
            at: url,
            remove: { removedPaths.append($0); try FileManager.default.removeItem(at: $0) },
            notify: { resetPosted += 1 }
        )
        #expect(resetDone)
        #expect(resetPosted == 1)
        #expect(removedPaths == [url])
        decoder.resetAllUserDictionary()
        #expect(decoder.listPersonalEntries().isEmpty)
        #expect(decoder.listPersonalTombstones().isEmpty)
        #expect(decoder.decode("wj06", previousLanguage: nil).candidates.first?.text == "團")
    }

    @Test("SL17: privacy audit confirms sync payloads, diagnostics, and IME logs never contain user words, keys, or context")
    func privacyAuditZeroUserTextLeakage() throws {
        let dir = try makeSessionTempDir("sl17")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)

        let secretWord = "示好"
        let secretKeys = "g4cl3"
        let secretCtx = "機密前文"
        guard case let .recorded(entryID) = try decoder.learn(input: secretKeys, chosen: secretWord, precedingText: secretCtx) else {
            Issue.record("expected recorded"); return
        }

        // Check every sync event payload contains ONLY op and UUIDs, ZERO user text/keys/context.
        var payloads: [[String: String]] = []
        _ = try UserDictionaryStore.forget(entryID: entryID, addTombstone: true, at: url) { event in
            payloads.append(event.userInfo)
        }
        let tombID = try #require(UserDictionaryStore.listTombstones(at: url).first?.id)
        _ = try UserDictionaryStore.removeTombstone(id: tombID, at: url) { event in
            payloads.append(event.userInfo)
        }
        _ = try UserDictionaryStore.addManualEntry(keys: secretKeys, contextPrefix: secretCtx, text: secretWord, language: .zh, at: url) { event in
            payloads.append(event.userInfo)
        }
        payloads.append(PersonalMemorySyncEvent(opcode: .clearAuto).userInfo)
        payloads.append(PersonalMemorySyncEvent(opcode: .resetAll).userInfo)

        try #require(payloads.count == 5)
        let allowedKeys: Set<String> = ["op", "entryID", "tombstoneID"]
        for payload in payloads {
            #expect(Set(payload.keys).isSubset(of: allowedKeys), "unexpected notification keys: \(payload.keys)")
            let serialized = payload.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            #expect(!serialized.contains(secretWord))
            #expect(!serialized.contains(secretKeys))
            #expect(!serialized.contains(secretCtx))
            if let eid = payload["entryID"] { #expect(UUID(uuidString: eid) != nil) }
            if let tid = payload["tombstoneID"] { #expect(UUID(uuidString: tid) != nil) }
        }

        // M85: static audit of TaipoIMEApp/main.swift logs confirming ZERO personal memory text/keys/contextPrefix/precedingText interpolation!
        let main = try String(contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let syncStart = try #require(main.range(of: "func applyPersonalMemoryNotification("))
        let syncSection = String(main[syncStart.lowerBound...])
        let syncLogLines = syncSection.components(separatedBy: .newlines).filter { $0.contains("log.") }
        try #require(syncLogLines.count >= 2, "positive control: personal memory sync has log statements")
        let allowedSyncInterpolations = ["event.opcode.rawValue", "String(describing: error)"]
        for line in syncLogLines {
            // Every interpolation inside personal memory sync logs must ONLY log opcode or error description.
            var search = line.startIndex
            while let open = line.range(of: "\\(", range: search..<line.endIndex) {
                let rest = line[open.upperBound...]
                let matchesAllowed = allowedSyncInterpolations.contains { rest.hasPrefix($0) }
                #expect(matchesAllowed, "M85: unexpected interpolation in personal memory log line: \(line)")
                search = open.upperBound
            }
        }
        let forbiddenInAnyLog = [
            "listPersonalEntries",
            "listPersonalTombstones",
            "listEntries",
            "listTombstones",
            "precedingText",
            "textBeforeCursor",
            "contextPrefix",
            "UserDictionaryStore",
            "entry.text",
            "entry.keys",
            "tombstone.text",
            "tombstone.keys",
        ]
        for line in main.components(separatedBy: .newlines) where line.contains("log.") || line.contains("voiceLog.") {
            for token in forbiddenInAnyLog {
                #expect(!line.contains(token), "M85: main.swift log line must never reference \(token): \(line)")
            }
        }
    }

    @Test("Live refresh: CompositionSession.onPersonalMemoryUpdated fires once on recorded learn and never when skipped, blocked, or failed")
    func onPersonalMemoryUpdatedFiresOnlyOnRecordedLearn() throws {
        let dir = try makeSessionTempDir("live-refresh-session")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lex = try makeFastLexicon(in: dir)
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
        let learningEnabled = MutableFlag(true)
        let secure = MutableFlag(false)
        let ctx = MutableContext("買了一個飯")
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { learningEnabled.value },
            isSecureInput: { secure.value }
        )
        session.precedingText = { ctx.text }

        var updatedCount = 0
        session.onPersonalMemoryUpdated = { updatedCount += 1 }

        // 1. Selecting candidate #1 must NOT fire.
        for key in parseKeys("g4cl3{Enter}") { _ = session.handle(key) }
        #expect(updatedCount == 0, "candidate #1 must not fire onPersonalMemoryUpdated")

        // 2. Learning disabled must NOT fire.
        learningEnabled.value = false
        for key in parseKeys("g4cl3{Down}{Enter}") { _ = session.handle(key) }
        #expect(updatedCount == 0, "disabled learning must not fire onPersonalMemoryUpdated")
        learningEnabled.value = true

        // 3. Red Line A (Secure Input tainted buffer) must NOT fire.
        secure.value = true
        for key in parseKeys("g4cl3{Down}") { _ = session.handle(key) }
        secure.value = false
        _ = session.handle(.enter)
        #expect(updatedCount == 0, "Secure Input taint must not fire onPersonalMemoryUpdated")

        // 4. Red Line B (bare single-token ASCII on Enter, Tab/.other, non-layout .char, focus-loss) must NOT fire.
        for commitWay in ["enter", "tabOther", "nonLayoutChar", "commitComposition"] {
            for key in parseKeys("teh") { _ = session.handle(key) }
            let idx = try #require(session.candidates.firstIndex { $0.text == "teh" })
            try #require(idx > 0)
            for _ in 0 ... idx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            switch commitWay {
            case "enter": _ = session.handle(.enter)
            case "tabOther": _ = session.handle(.other)
            case "nonLayoutChar": _ = session.handle(.char("\u{7F}"))
            case "commitComposition": _ = session.commitComposition()
            default: break
            }
            #expect(updatedCount == 0, "Red Line B (\(commitWay)) must not fire onPersonalMemoryUpdated")
        }

        // 5. Positive control: normal non-#1 learn fires ONCE.
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { _ = session.handle(key) }
        #expect(updatedCount == 1, "recorded non-#1 learn must fire onPersonalMemoryUpdated once")
        let learnedEntry = try #require(decoder.listPersonalEntries().first { $0.keys == "g4cl3" && $0.text == "示好" })

        // 6. Active tombstone blocks auto-learning and must NOT fire.
        #expect(try decoder.forget(entryID: learnedEntry.id, addTombstone: true))
        for key in parseKeys("g4cl3{Down}{Enter}") { _ = session.handle(key) }
        #expect(updatedCount == 1, "tombstone-blocked learn must not fire onPersonalMemoryUpdated")

        // 7. Write failure (decoder.learn throws) must NOT fire.
        let unwritableDir = try makeSessionTempDir("live-refresh-unwritable")
        defer { try? FileManager.default.removeItem(at: unwritableDir) }
        let blockingFile = unwritableDir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        let badURL = blockingFile.appendingPathComponent("user.json")
        let failingDecoder = try Decoder(lexicon: lex, userDictionaryURL: badURL)
        let failingSession = CompositionSession(decoder: failingDecoder, isLearningEnabled: { true }, isSecureInput: { false })
        var failingUpdates = 0
        failingSession.onPersonalMemoryUpdated = { failingUpdates += 1 }
        for key in parseKeys("wj06{Down}{Down}{Enter}") { _ = failingSession.handle(key) }
        #expect(failingUpdates == 0, "failed learn write must not fire onPersonalMemoryUpdated")
        #expect(failingSession.takeDiagnostics().contains { $0.contains("learn failed:") })

        // 8. Final positive control: a clean non-#1 learn after negative checks fires once more.
        for key in parseKeys("wj06{Down}{Down}{Enter}") { _ = session.handle(key) }
        #expect(updatedCount == 2, "subsequent recorded learn must fire onPersonalMemoryUpdated")
    }

    @Test("Live refresh & SL17: UserDictionaryStore.postUpdated posts updatedNotification with nil userInfo")
    func postUpdatedPostsZeroPayloadNotification() throws {
        var calls: [(Notification.Name, [AnyHashable: Any]?)] = []
        UserDictionaryStore.postUpdated { name, userInfo in
            calls.append((name, userInfo))
        }
        try #require(calls.count == 1)
        #expect(calls[0].0 == UserDictionaryStore.updatedNotification)
        #expect(calls[0].0.rawValue == "com.unknowntpo.inputmethod.Taipo.personalMemoryUpdated")
        #expect(calls[0].1 == nil, "SL17: updatedNotification must carry userInfo == nil")
        #expect(UserDictionaryStore.updatedNotification != UserDictionaryStore.synced)
        #expect(UserDictionaryStore.updatedNotification != UserDictionaryStore.cleared)

        // Verify production default delivers immediately and passes nil userInfo.
        let storeSource = try String(
            contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoIME/UserDictionaryStore.swift"),
            encoding: .utf8
        )
        let postUpdatedStart = try #require(storeSource.range(of: "public static func postUpdated("))
        let postUpdatedSlice = String(storeSource[postUpdatedStart.lowerBound...])
        #expect(postUpdatedSlice.contains("deliverImmediately: true"))
        #expect(postUpdatedSlice.contains("notify(updatedNotification, nil)"))
    }

    @Test("Live refresh: static wiring confirms IME posts updatedNotification without self-loop and Settings observes & refreshes")
    func liveRefreshStaticWiring() throws {
        func stripLineComments(_ code: String) -> String {
            code.components(separatedBy: .newlines).map { line in
                if let range = line.range(of: "//") {
                    return String(line[..<range.lowerBound])
                }
                return line
            }.joined(separator: "\n")
        }

        let main = stripLineComments(try String(
            contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"),
            encoding: .utf8
        ))
        let routerStart = try #require(main.range(of: "private lazy var router = KeyRouter"))
        let routerEnd = try #require(main.range(of: "return session", range: routerStart.upperBound..<main.endIndex))
        let routerBody = main[routerStart.upperBound..<routerEnd.lowerBound]
        #expect(routerBody.contains("session.onPersonalMemoryUpdated ="), "IME router must wire session.onPersonalMemoryUpdated")
        #expect(routerBody.contains("UserDictionaryStore.postUpdated()"), "IME router must call UserDictionaryStore.postUpdated()")
        #expect(!main.contains("UserDictionaryStore.updatedNotification"), "IME must NOT observe updatedNotification (no self-loop)")

        let settings = try String(
            contentsOf: personalMemoryRepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"),
            encoding: .utf8
        )

        let initBody = stripLineComments(try Self.extractBraceBody(in: settings, after: "init()"))
        #expect(initBody.contains("DistributedNotificationCenter.default()"))
        #expect(initBody.contains("UserDictionaryStore.updatedNotification"))
        #expect(initBody.contains("UserDictionaryStore.synced"))
        #expect(initBody.contains("UserDictionaryStore.cleared"))
        let distributedObserverBody = try Self.extractBraceBody(in: initBody, after: "distributed.addObserver(")
        #expect(distributedObserverBody.contains("refreshPersonalMemory()"), "Distributed notification observer must call refreshPersonalMemory()")
        #expect(initBody.contains("NSApplication.didBecomeActiveNotification"))
        let activeObserverBody = try Self.extractBraceBody(in: initBody, after: "NSApplication.didBecomeActiveNotification")
        #expect(activeObserverBody.contains("refreshPersonalMemory()"), "didBecomeActiveNotification observer must call refreshPersonalMemory()")

        let deinitBody = stripLineComments(try Self.extractBraceBody(in: settings, after: "deinit"))
        #expect(deinitBody.contains("removeObserver("), "SettingsModel.deinit must remove notification observers")

        let learnSection = stripLineComments(try Self.extractBraceBody(in: settings, after: "Section(\"個人常用詞\")"))
        let refreshButtonBody = try Self.extractBraceBody(in: learnSection, after: "Button(\"重新整理\")")
        #expect(refreshButtonBody.contains("model.refreshPersonalMemory()"), "Manual refresh button must call model.refreshPersonalMemory()")
    }
}
