import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private let punctCompRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func makeMultiClauseSession(
    wholeSentence: Bool = true,
    keepPunctuation: Bool = true,
    learning: Bool = true,
    lexicon: Lexicon? = nil
) throws -> (CompositionSession, Decoder, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-punct-comp-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let lex = try lexicon ?? spec049MinimalLexicon.get()
    let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { false },
        twoStageEnterReview: { false },
        vimEditNavigation: { false },
        keepPunctuationInComposition: { keepPunctuation }
    )
    return (session, decoder, dir)
}

@Suite("Non-Committing Multi-Clause Punctuation & Mixed Split Fallback")
struct PunctuationCompositionTests {

    @Test("PC1: Clause 1 + punctuation stays uncommitted, preserves Clause 1 Beam alternatives, and allows independent Clause 2 Key2Text + Tab editing across both clauses")
    func multiClausePunctuationAndCrossClauseTabEdit() throws {
        let (session, decoder, dir) = try makeMultiClauseSession(wholeSentence: true, keepPunctuation: true, learning: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var learnedCalls: [(String, String)] = []
        session.onLearn = { learnedCalls.append(($0, $1)) }

        // Clause 1: 先讓設定業 ("vu0 b;4gk42u/4u,4") with Beam #2 fixing 業 -> 頁
        for key in parseKeys("vu0{Space}b;4gk42u/4u,4") { _ = session.handle(key) }
        #expect(Key2TextPolicy.shouldConvert(session))
        #expect(session.key2TextInput == "vu0 b;4gk42u/4u,4")
        #expect(session.insertGenerated(["先讓設定業", "先讓設定頁"], ifBuffer: session.key2TextInput))

        // Press '<' (，): MUST NOT commit! Preserves Clause 1 split segments + Beam alternatives!
        #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業，")
        #expect(!session.buffer.isEmpty)
        #expect(session.key2TextInput.isEmpty)
        #expect(!Key2TextPolicy.shouldConvert(session), "empty tail after punctuation must not trigger Key2Text")
        #expect(!session.uncertainSegmentIndices.isEmpty, "Clause 1 Beam alternatives must be preserved across punctuation")

        // Clause 2: 能及時更新 ("s/6ru6g6e/4vup ") -> Key2Text receives ONLY Clause 2's keys (no '<'!)
        let clause2Keys = "s/6ru6g6e/4vup "
        for key in parseKeys("s/6ru6g6e/4vup{Space}") { _ = session.handle(key) }
        #expect(Key2TextPolicy.shouldConvert(session), "Clause 2 after punctuation must be eligible for Key2Text")
        #expect(session.key2TextInput == clause2Keys, "Key2Text input must contain ONLY Clause 2 keys without Clause 1 or '<'")
        #expect(session.insertGenerated(["能及時更新", "能即時更新"], ifBuffer: session.key2TextInput))
        #expect(session.markedText == "先讓設定業，能及時更新")

        // Press '>' (。): ALSO stays uncommitted!
        #expect(session.handle(.punctuation(">")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業，能及時更新。")
        #expect(session.uncertainSegmentIndices.count == 2,
                "both Clause 1 (業->頁) and Clause 2 (及時->即時) uncertain segments must be tracked: \(session.uncertainSegmentIndices) texts=\(session.segmentTexts)")

        // Tab jumps across BOTH clauses, skipping ， and 。!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil)) // focus 業 (Clause 1, rank 2, leftmost)
        let c1 = try #require(session.segmentCursor)
        #expect(session.segmentTexts[c1] == "業")
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil)) // swap 業 -> 頁
        #expect(session.markedText == "先讓設定頁，能及時更新。")

        // Space hops to Clause 2's uncertain segment (及時), skipping ，!
        #expect(session.handle(.space) == Response(consumed: true, commit: nil))
        let c2 = try #require(session.segmentCursor)
        #expect(c2 > c1)
        #expect(session.segmentTexts[c2] != "，" && session.segmentTexts[c2] != "。")
        #expect(session.markedText == "先讓設定頁，能及時更新。")
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil)) // swap 及時 -> 即時
        #expect(session.markedText == "先讓設定頁，能即時更新。")

        // Stepping via Space/←/→ never lands on ， or 。!
        for _ in 0 ..< session.segmentTexts.count {
            #expect(session.handle(.space) == Response(consumed: true, commit: nil))
            let cur = try #require(session.segmentCursor)
            #expect(session.segmentTexts[cur] != "，" && session.segmentTexts[cur] != "。",
                    "cursor must skip punctuation segments")
        }

        // Enter commits the ENTIRE multi-clause sentence and learns ONLY the 2 modified non-punctuation short segments!
        #expect(session.handle(.enter) == Response(consumed: true, commit: "先讓設定頁，能即時更新。"))
        #expect(session.buffer.isEmpty)
        #expect(learnedCalls.count == 2, "expected only 2 short non-punctuation segments learned, got: \(learnedCalls)")
        #expect(!learnedCalls.contains { $0.1 == "，" || $0.1 == "。" })
        let entries = decoder.listPersonalEntries()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.text.count <= 2 && $0.text != "，" && $0.text != "。" })
    }

    @Test("PC2: Backspace right after punctuation deletes only the punctuation without losing Clause 1 or Clause 2")
    func backspaceAfterPunctuation() throws {
        let (session, _, dir) = try makeMultiClauseSession(wholeSentence: true, keepPunctuation: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("vu0{Space}b;4gk42u/4u,4") { _ = session.handle(key) }
        #expect(session.insertGenerated(["先讓設定頁"], ifBuffer: session.key2TextInput))
        #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁，")

        // Backspace deletes ， cleanly without crashing or losing Clause 1!
        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(!session.markedText.hasSuffix("，"))
        #expect(!session.buffer.isEmpty && session.markedText.count >= 4)

        // Add ， then Clause 2 then 。, then backspace 。 -> Clause 1 + ， stays intact, Clause 2 remains!
        #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: nil))
        for key in parseKeys("su3cl3") { _ = session.handle(key) }
        #expect(session.markedText.hasSuffix("，你好"))
        #expect(session.handle(.punctuation(">")) == Response(consumed: true, commit: nil))
        #expect(session.markedText.hasSuffix("，你好。"))
        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(session.markedText.hasSuffix("，你好"))
        #expect(!session.markedText.hasSuffix("。"))
    }

    @Test("PC3: Empty buffer + punctuation still commits immediately, and ASCII word + comma keeps half-width without extra space")
    func emptyBufferAndASCIIPunctuation() throws {
        let (session, _, dir) = try makeMultiClauseSession(wholeSentence: true, keepPunctuation: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Empty buffer commits punctuation immediately (Spec 040).
        #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: "，"))
        #expect(session.buffer.isEmpty)

        // ASCII word + '<' -> half-width ',' attached directly with NO bogus space ("hello,").
        for key in parseKeys("hello") { _ = session.handle(key) }
        #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "hello,")
        #expect(session.handle(.enter) == Response(consumed: true, commit: "hello,"))
    }

    @Test("PC4: Mixed Chinese + raw literal run splits into multiple editable segments instead of one giant block")
    func mixedChineseAndLiteralRunSplitsCleanly() throws {
        let (session, _, dir) = try makeMultiClauseSession(wholeSentence: true, keepPunctuation: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Type valid Chinese + raw typo literal run + valid Chinese (>32 keys)
        let keys = "t;6ru45 {Space}x;3u03l/{Space}1aul3nji32u/4u61j8{Space}"
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated(["長句子裡眼睛1aul3nji3定游標"], ifBuffer: session.key2TextInput))
        #expect(session.segmentTexts.count == 1)

        // Pressing ← (or Tab) must split into multiple editable segments rather than highlighting the whole string as 1 block!
        #expect(session.handle(.left) == Response(consumed: true, commit: nil))
        #expect(session.segmentTexts.count > 1, "mixed Chinese + literal run must split into multiple segments: \(session.segmentTexts)")
        #expect(session.segmentCursor != nil)
    }

    @Test("PC5: Wiring check — keepPunctuationInComposition, key2TextInput, and iOS portability")
    func wiringAndPortability() throws {
        // ReviewSettings default for prototype branch.
        #expect(ReviewSettings.isKeepPunctuationInCompositionEnabled(in: nil))
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(ReviewSettings.isKeepPunctuationInCompositionEnabled(in: defaults))
        ReviewSettings.setKeepPunctuationInComposition(false, in: defaults)
        #expect(!ReviewSettings.isKeepPunctuationInCompositionEnabled(in: defaults))

        let main = try String(contentsOf: punctCompRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        // The app builds its session in the shared function.
        #expect(main.contains("CompositionSession.macOS("))
        let shared = try String(contentsOf: punctCompRepoRoot.appendingPathComponent("Sources/TaipoIME/CompositionSession+Mac.swift"), encoding: .utf8)
        #expect(shared.contains("keepPunctuationInComposition: { ReviewSettings.isKeepPunctuationInCompositionEnabled(in: settings()) }"))
        #expect(main.contains("session.key2TextInput"))
        #expect(!main.contains("SegmentFlashPanel"))

        for relPath in ["Sources/TaipoIME/CompositionSession.swift", "Sources/TaipoIME/Key2Text.swift", "Sources/TaipoIME/ReviewSettings.swift"] {
            let source = try String(contentsOf: punctCompRepoRoot.appendingPathComponent(relPath), encoding: .utf8)
            for forbidden in ["import AppKit", "import Carbon", "import InputMethodKit"] {
                #expect(!source.contains(forbidden), "\(relPath) must stay iOS-portable (no \(forbidden))")
            }
        }
    }
}
