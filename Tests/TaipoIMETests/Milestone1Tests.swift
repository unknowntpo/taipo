import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private let m1RepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func makeM1Session(
    wholeSentence: Bool = true,
    learning: Bool = true,
    keepPunctuation: Bool = false,
    lexicon: Lexicon? = nil
) throws -> (CompositionSession, Decoder, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-m1-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let lex = try lexicon ?? spec049MinimalLexicon.get()
    let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { false },
        vimEditNavigation: { false },
        keepPunctuationInComposition: { keepPunctuation }
    )
    return (session, decoder, dir)
}

@Suite("Milestone 1: In-place segment retype, whole-sentence personal memory, and cleanup")
struct Milestone1Tests {

    // MARK: - M1-2: In-place segment retype on Backspace while cursor != nil

    @Test("RT1: Backspace on segment 0 (蟑 in 蟑握政治權利) deletes only that segment in place, typing 5;3 inserts 掌, Enter commits 掌握政治權利")
    func inPlaceRetypeSegmentZeroAndCommit() throws {
        let (session, _, dir) = try makeM1Session(wholeSentence: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 蟑(5; ) 握(ji4) 政(5/4) 治(54) 權(fm06) 利(x4)
        for key in parseKeys("5;{Space}ji45/454fm06x4") { _ = session.handle(key) }
        #expect(session.insertGenerated(["蟑握政治權利"], ifBuffer: session.buffer))

        // Enter segment edit and move cursor to segment 0 ("蟑").
        _ = session.handle(.left)
        for _ in 0 ..< session.segmentTexts.count {
            if session.segmentCursor == 0 { break }
            _ = session.handle(.left)
        }
        try #require(session.segmentCursor == 0)
        try #require(session.segmentTexts[0] == "蟑")

        // Backspace deletes ONLY "蟑" in place, keeping "握政治權利" intact!
        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(session.isRetyping)
        #expect(session.markedText == "握政治權利")
        #expect(session.markedCaretLocation == 0)
        #expect(!session.showsCandidateWindow)

        // Pressing Backspace again on empty slot is a safe no-op that never deletes suffix.
        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "握政治權利")

        // Type 5;3 (ㄓㄤˇ): appears in place right before 握政治權利, then pick "掌" from candidates.
        for key in parseKeys("5;3") {
            #expect(session.handle(key) == Response(consumed: true, commit: nil))
        }
        #expect(session.isRetyping)
        #expect(session.markedText.hasSuffix("握政治權利"))
        #expect(session.markedText.count == "掌握政治權利".count)
        #expect(session.markedCaretLocation == 1)

        // Pick "掌" from the retype slot's candidates (via ↓/digit) so markedText becomes "掌握政治權利".
        let zhangIdx = try #require(session.displayCandidates.firstIndex(of: "掌"))
        if zhangIdx > 0 {
            _ = session.handle(.down)
            #expect(session.isSelecting && session.showsCandidateWindow)
            let digit = Character(String(zhangIdx + 1))
            #expect(session.handle(.char(digit)) == Response(consumed: true, commit: nil))
        }
        #expect(session.markedText == "掌握政治權利")

        // Enter merges & commits the full corrected sentence.
        #expect(session.handle(.enter) == Response(consumed: true, commit: "掌握政治權利"))
        #expect(!session.isRetyping && session.buffer.isEmpty)
    }

    @Test("RT2: Esc during in-place retype restores original segment and sentence without wiping")
    func inPlaceRetypeEscapeRestoresOriginal() throws {
        let (session, _, dir) = try makeM1Session(wholeSentence: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("5;{Space}ji45/454fm06x4") { _ = session.handle(key) }
        #expect(session.insertGenerated(["蟑握政治權利"], ifBuffer: session.buffer))

        _ = session.handle(.left)
        while let c = session.segmentCursor, c > 0 { _ = session.handle(.left) }
        try #require(session.segmentCursor == 0)

        _ = session.handle(.backspace)
        for key in parseKeys("5;3") { _ = session.handle(key) }
        #expect(session.isRetyping)
        #expect(session.markedText.hasSuffix("握政治權利"))
        #expect(session.markedText != "蟑握政治權利")

        // Esc cancels retype and restores exact pre-Backspace sentence & cursor.
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(!session.isRetyping)
        #expect(session.markedText == "蟑握政治權利")
        #expect(session.segmentCursor == 0)
        // Item #232 PD-08: back on the focused segment with its list closed.
        #expect(!session.showsCandidateWindow)
    }

    @Test("RT3: in-place retype supports ↓/1-9 candidate selection (with learning), tone-1 Space, and →/Space merge-to-next")
    func inPlaceRetypeSelectionTone1SpaceAndMergeNavigation() throws {
        let (session, decoder, dir) = try makeM1Session(wholeSentence: true, learning: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Test 1: ↓ + 1-9 inside retype slot locks & learns chosen non-#1 candidate, then →/Space moves to next segment.
        for key in parseKeys("5;{Space}ji45/454fm06x4") { _ = session.handle(key) }
        #expect(session.insertGenerated(["蟑握政治權利"], ifBuffer: session.buffer))
        _ = session.handle(.left)
        while let c = session.segmentCursor, c > 0 { _ = session.handle(.left) }

        _ = session.handle(.backspace)
        for key in parseKeys("5;3") { _ = session.handle(key) }
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.isSelecting && session.showsCandidateWindow)
        let altChar = try #require(session.displayCandidates.dropFirst().first)
        // Pick candidate #2 via digit key '2' -> finishes retype and stays on retyped segment without committing.
        #expect(session.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(!session.isRetyping)
        #expect(session.markedText == "\(altChar)握政治權利")
        #expect(session.segmentCursor == 0)
        #expect(session.lockedSegments.contains(0))

        // Commit via Enter -> learns the non-#1 selection for "5;3".
        #expect(session.handle(.enter).commit == "\(altChar)握政治權利")
        #expect(decoder.listPersonalEntries().contains { $0.keys == "5;3" && $0.text == altChar })

        // Test 2: Tone-1 Space completes syllable in retype slot; next Space merges and jumps to next segment!
        for key in parseKeys("5;{Space}ji45/454fm06x4") { _ = session.handle(key) }
        #expect(session.insertGenerated(["蟑握政治權利"], ifBuffer: session.buffer))
        _ = session.handle(.left)
        while let c = session.segmentCursor, c > 0 { _ = session.handle(.left) }
        _ = session.handle(.backspace)
        // Type "5;" then Space (tone 1 -> 張)
        for key in parseKeys("5;{Space}") { _ = session.handle(key) }
        #expect(session.isRetyping, "first Space is tone 1 for 5;, stays in retype slot")
        #expect(session.markedText.hasSuffix("握政治權利"))
        // Second Space (not tone 1) merges and moves cursor to next segment ("握")!
        #expect(session.handle(.space) == Response(consumed: true, commit: nil))
        #expect(!session.isRetyping)
        #expect(session.segmentCursor == 1)

        // Test 3: cursor == nil Backspace remains 100% unchanged (deletes last key from buffer).
        _ = session.handle(.escape)
        _ = session.handle(.escape)
        for key in parseKeys("ji3su3") { _ = session.handle(key) }
        #expect(session.segmentCursor == nil)
        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(!session.isRetyping)
        #expect(session.buffer == "ji3su")
    }

    // MARK: - M1-3: Whole-sentence personal memory sub-phrase application

    @Test("PM1: learned sub-phrase (李載成) applies to Key2Text whole sentence at #0 while keeping unpatched sentence at #1")
    func personalMemoryPatchesWholeSentenceAndKeepsOriginalAtIndex1() throws {
        let (session, decoder, dir) = try makeM1Session(wholeSentence: true, learning: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Teach "李載成" standalone for x3y94t/6.
        _ = try decoder.learn(input: "x3y94t/6", chosen: "李載成", precedingText: "")

        // Type whole sentence: 我(ji3) 跟(ekp ) 李(x3) 宰(y94) 城(t/6) 一(u ) 起(f3) 吃(t ) 飯(z04)
        let keys = "ji3ekp{Space}x3y94t/6u{Space}f3t{Space}z04"
        for key in parseKeys(keys) { _ = session.handle(key) }

        // Key2Text emits unpatched "我跟李宰城一起吃飯".
        #expect(session.insertGenerated(["我跟李宰城一起吃飯", "我跟李在城一起吃飯"], ifBuffer: session.buffer))
        #expect(session.markedText == "我跟李載成一起吃飯", "patched sentence must be #0")
        #expect(session.displayCandidates.count >= 2)
        #expect(session.displayCandidates[0] == "我跟李載成一起吃飯")
        #expect(session.displayCandidates[1] == "我跟李宰城一起吃飯", "unpatched Key2Text primary must remain at #1")
    }

    @Test("PM2: tombstoned entry is NOT applied, empty personal memory is a no-op, and multi-clause sentences apply cleanly")
    func personalMemoryRespectsTombstonesEmptyFastPathAndMultiClause() throws {
        let (session, decoder, dir) = try makeM1Session(wholeSentence: true, learning: true, keepPunctuation: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Empty personal memory -> zero patching.
        #expect(!decoder.hasPersonalEntries)
        let keys = "ji3ekp{Space}x3y94t/6u{Space}f3t{Space}z04"
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated(["我跟李宰城一起吃飯"], ifBuffer: session.buffer))
        #expect(session.markedText == "我跟李宰城一起吃飯")
        _ = session.handle(.escape)

        // 2. Teach then tombstone ("不再學") -> must NOT patch.
        _ = try decoder.learn(input: "x3y94t/6", chosen: "李載成", precedingText: "")
        let entryID = try #require(decoder.listPersonalEntries().first?.id)
        _ = try decoder.forget(entryID: entryID, addTombstone: true)
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated(["我跟李宰城一起吃飯"], ifBuffer: session.buffer))
        #expect(session.markedText == "我跟李宰城一起吃飯", "tombstoned entry must not apply")
        _ = session.handle(.escape)

        // 3. Coexisting `.auto` entry + matching `PersonalTombstone` in a v2 user.json on disk
        //    (e.g. merged/synced state): lookup guard at UserDictionary.bestMatch MUST skip the
        //    tombstoned `.auto` entry while still patching a non-tombstoned `.auto` entry in the same file.
        let coexistDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-m1-coexist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: coexistDir) }
        try FileManager.default.createDirectory(at: coexistDir, withIntermediateDirectories: true)
        let coexistURL = coexistDir.appendingPathComponent("user.json")
        let now = Date()
        let v2Payload = CoexistingUserDictV2(
            version: 2,
            entries: [
                PersonalEntry(
                    keys: "x3y94t/6",
                    contextPrefix: "",
                    text: "李載成",
                    language: .zh,
                    origin: .auto,
                    count: 3,
                    createdAt: now,
                    lastUsedAt: now,
                    distinctDays: 2
                ),
                PersonalEntry(
                    keys: "u f3",
                    contextPrefix: "",
                    text: "一齊",
                    language: .zh,
                    origin: .auto,
                    count: 3,
                    createdAt: now,
                    lastUsedAt: now,
                    distinctDays: 2
                ),
            ],
            tombstones: [
                PersonalTombstone(keys: "x3y94t/6", text: "李載成", createdAt: now),
            ],
            words: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(v2Payload).write(to: coexistURL, options: .atomic)

        let coexistDecoder = try Decoder(lexicon: spec049MinimalLexicon.get(), userDictionaryURL: coexistURL)
        #expect(coexistDecoder.listPersonalEntries().contains { $0.keys == "x3y94t/6" && $0.text == "李載成" && $0.origin == .auto },
                "precondition: tombstoned .auto entry coexists in entries")
        #expect(coexistDecoder.listPersonalTombstones().contains { $0.keys == "x3y94t/6" && $0.text == "李載成" },
                "precondition: matching tombstone is loaded")
        let coexistSession = CompositionSession(
            decoder: coexistDecoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true },
            isSecureInput: { false },
            vimEditNavigation: { false },
            keepPunctuationInComposition: { true }
        )
        for key in parseKeys(keys) { _ = coexistSession.handle(key) }
        #expect(coexistSession.insertGenerated(["我跟李宰城一起吃飯"], ifBuffer: coexistSession.buffer))
        #expect(coexistSession.markedText == "我跟李宰城一齊吃飯",
                "tombstoned .auto entry must be skipped even when coexisting in entries, while non-tombstoned .auto entry (一齊) still patches")

        // 4. Re-add manually (whitelist) and test Clause 2 of a multi-clause sentence (with comma kept in composition).
        _ = try decoder.addManualEntry(keys: "x3y94t/6", text: "李載成", language: .zh)
        for key in parseKeys("su3cl3") { _ = session.handle(key) }
        _ = session.handle(.punctuation("<"))  // "，" kept in composition
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated(["我跟李宰城一起吃飯"], ifBuffer: session.key2TextInput))
        #expect(session.markedText == "你好，我跟李載成一起吃飯")
    }

    @Test("WR9: main.swift wiring (in-place caret, no post-commit undo), Two-Stage Enter removal, and iOS portability stay 100% clean")
    func mainWiringAndIOSPortability() throws {
        let main = try String(contentsOf: m1RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(main.contains("session?.markedCaretLocation"))
        #expect(!main.contains("tryUndoLastCommit"))
        #expect(!main.contains("shiftBackspace"))
        #expect(!main.contains("clearLastCommitSnapshot"))

        // M1-5: deferred Two-Stage Enter toggle removed from Settings UI and ReviewSettings.
        let settings = try String(contentsOf: m1RepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        #expect(!settings.contains("兩段 Enter 整句審閱模式"))
        let reviewSettings = try String(contentsOf: m1RepoRoot.appendingPathComponent("Sources/TaipoIME/ReviewSettings.swift"), encoding: .utf8)
        #expect(!reviewSettings.contains("twoStageEnterReview"))

        // Positive control for iOS portability absence check: macOS app target genuinely imports the forbidden frameworks.
        let forbiddenImports = ["import AppKit", "import Carbon", "import InputMethodKit"]
        for forbidden in forbiddenImports {
            #expect(main.contains(forbidden), "positive control: TaipoIMEApp/main.swift must import \(forbidden)")
        }

        // iOS portability: zero AppKit/Carbon/InputMethodKit imports anywhere in Sources/TaipoCore or Sources/TaipoIME.
        var sawTaipoCoreImport = false
        for dirName in ["Sources/TaipoCore", "Sources/TaipoIME"] {
            let dirURL = m1RepoRoot.appendingPathComponent(dirName)
            let files = try FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            #expect(!files.isEmpty, "positive control: \(dirName) must contain Swift source files")
            for file in files {
                let src = try String(contentsOf: file, encoding: .utf8)
                #expect(!src.isEmpty, "positive control: \(file.lastPathComponent) must be non-empty")
                if src.contains("import TaipoCore") { sawTaipoCoreImport = true }
                for forbidden in forbiddenImports {
                    #expect(!src.contains(forbidden), "\(file.lastPathComponent) must remain iOS-portable (no \(forbidden))")
                }
            }
        }
        #expect(sawTaipoCoreImport, "positive control: Sources/TaipoIME must import TaipoCore")
    }
}

private struct CoexistingUserDictV2: Encodable {
    let version: Int
    let entries: [PersonalEntry]
    let tombstones: [PersonalTombstone]
    let words: [UserDictionary.Word]
}
