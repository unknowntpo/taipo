import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

@Suite struct V0p1p2CoreFixSessionTests {
    private func makeTestSession(
        wholeSentence: Bool = true,
        learning: Bool = true,
        macProfile: Bool = false
    ) throws -> (session: CompositionSession, userURL: URL, learned: () -> [(String, String)]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-v0p1p2-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { learning },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { wholeSentence },
            isSecureInput: { false },
            preferMacPhysicalKeyboardPriors: { macProfile }
        )
        var records: [(String, String)] = []
        session.onLearn = { records.append(($0, $1)) }
        return (session, url, { records })
    }

    private func typeRaw(_ text: String, into session: CompositionSession) {
        for ch in text {
            if ch == " " {
                _ = session.handle(.space)
            } else {
                _ = session.handle(.char(ch))
            }
        }
    }

    @Test("Pure-digit phones and numbers bypass Key2Text in 0 ms, emit verbatim, and strictly forbid writing to user.json")
    func pureDigitBypassAndPrivacyRedLine() throws {
        let cases = [
            "0912345678",
            "0911222333",
            "0988712903",
            "0919842310",
            "0987654321",
            "0912-345-678",
            "02-2345-6789",
            "2026",
            "482910",
        ]
        for input in cases {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw(input, into: session)

            #expect(!Key2TextPolicy.shouldConvert(session), "\(input) must bypass Key2Text")
            var convertCalls = 0
            let outcome = Key2TextPolicy.finishBeforeCommit(
                for: .enter,
                session: session,
                cancelPause: {},
                convertSync: { _, _ in
                    convertCalls += 1
                    return .success(Key2TextResult(text: "091234 植 8", helperMs: 1, roundTripMs: 1))
                }
            )
            #expect(outcome == .skipped)
            #expect(convertCalls == 0, "\(input) must never invoke AI model")
            #expect(!session.insertGenerated(["091234 植 8"], ifBuffer: input))
            #expect(session.candidates.map(\.text) == [input], "\(input) candidate window must show only verbatim")

            let committed = session.handle(.enter).commit
            #expect(committed == input)
            #expect(learned().isEmpty, "\(input) must NEVER learn")
            #expect(!FileManager.default.fileExists(atPath: url.path), "\(input) must NEVER create user.json")
        }

        // Even explicit manual selection (↓ -> 1 or click) on a protected pure-digit buffer must NEVER learn.
        for commitVia in ["digit", "click", "space"] {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("0912345678", into: session)
            let committed: String?
            switch commitVia {
            case "digit":
                _ = session.handle(.down)
                committed = session.handle(.char("1")).commit
            case "click":
                committed = session.select(0)
            default:
                _ = session.handle(.down)
                committed = session.handle(.space).commit
            }
            #expect(committed == "0912345678")
            #expect(learned().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("Valid pure-digit Zhuyin Chinese (184184, 28604, 284, 56) still routes to Key2Text with zero false skips")
    func pureDigitZhuyinStillGoesToAI() throws {
        let validZhuyin: [(String, String)] = [
            ("184184", "爸爸"),
            ("28604", "答案"),
            ("284", "大"),
            ("184", "爸"),
            ("56", "直"),
            ("54", "至"),
            ("g4", "是"),
            ("u4", "意"),
            ("ji3", "我"),
        ]
        for (keys, expected) in validZhuyin {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw(keys, into: session)
            #expect(Key2TextPolicy.shouldConvert(session), "\(keys) (\(expected)) must still convert via Key2Text")
            var called = false
            let outcome = Key2TextPolicy.finishBeforeCommit(
                for: .enter,
                session: session,
                cancelPause: {},
                convertSync: { buf, _ in
                    called = true
                    #expect(buf == keys)
                    return .success(Key2TextResult(text: expected, helperMs: 1, roundTripMs: 1))
                }
            )
            #expect(called, "\(keys) must invoke convertSync")
            if case .inserted = outcome {
                // expected
            } else {
                Issue.record("expected .inserted for \(keys), got \(outcome)")
            }
            #expect(session.handle(.enter).commit == expected)
        }
    }

    @Test("jo3 keeps Page 1 slots 1–9 unchanged without literal jo3, shows 煒 on Page 2, and unlocks 煒 in macOS segmentChoices")
    func jo3HomophonesAndSegmentChoices() throws {
        let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        typeRaw("jo3", into: session)
        #expect(session.insertGenerated(["尾", "唯", "偉", "我"], ifBuffer: "jo3"))

        // Page 1 slots 1–9 stay completely unchanged (same 9 candidates as v0.1.1-beta); NEVER inserts literal `jo3` into Page 1.
        _ = session.handle(.down)
        #expect(session.pageStart == 0)
        #expect(session.visibleCandidates == ["尾", "唯", "偉", "我", "委", "萎", "ㄨㄟˇ", "緯", "瑋"])
        #expect(!session.visibleCandidates.contains("jo3"))

        // Page 2 shows 煒 at #15 (index 14).
        _ = session.handle(.pageDown)
        #expect(session.pageStart == 9)
        #expect(session.visibleCandidates.contains("煒"), "Page 2 must contain 煒: \(session.visibleCandidates)")
        let weiIdx = try #require(session.displayCandidates.firstIndex(of: "煒"))
        #expect(weiIdx == 14)

        // Whole-sentence per-character correction (`張大偉` -> `張大煒`) via segmentChoices.
        let (segSession, segURL, _) = try makeTestSession(wholeSentence: true, learning: false)
        defer { try? FileManager.default.removeItem(at: segURL.deletingLastPathComponent()) }
        typeRaw("5; 284jo3", into: segSession)
        _ = segSession.insertGenerated(["張大偉"], ifBuffer: segSession.buffer)
        _ = segSession.handle(.left) // cursor on 偉
        #expect(segSession.segmentCursor != nil)
        let choices = segSession.currentDisplayCandidates
        let choiceIdx = try #require(choices.firstIndex(of: "煒"), "segmentChoices for 偉 must include 煒: \(choices)")
        #expect(segSession.select(choiceIdx) == nil)
        #expect(segSession.markedText == "張大煒")
        #expect(segSession.handle(.enter).commit == "張大煒")
    }

    @Test("Non-single-syllable ambiguous inputs (rex/env/npm/zsh, - 測試, 2. 測試, ./, ../) guarantee verbatim at #4 without polluting valid Zhuyin or Chinese sentences")
    func ambiguousVerbatimFallbackAtSlot4() throws {
        // 1. Short pure-ASCII letters with 4 Chinese Key2Text candidates -> verbatim at #4 (index 3).
        for token in ["rex", "env", "npm", "zsh"] {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw(token, into: session)
            #expect(session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: token))
            let top5 = Array(session.displayCandidates.prefix(5))
            #expect(top5[0...2] == ["趕快來", "出來", "回來"])
            #expect(top5[3] == token, "\(token) must be at #4, got \(top5)")
            #expect(session.displayCandidates.filter { $0 == token }.count == 1, "no duplicate \(token)")
        }

        // 2. `- 測試` (`- hk4g4`): direct Enter commits Chinese `兒測試`, while candidate window #4 offers `- 測試`.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("- hk4g4", into: session)
            #expect(session.insertGenerated(["兒測試", "安測試", "兒策是", "而測試"], ifBuffer: "- hk4g4"))
            #expect(session.markedText == "兒測試")
            #expect(Array(session.displayCandidates.prefix(4)) == ["兒測試", "安測試", "兒策是", "- 測試"])
            #expect(session.handle(.enter).commit == "兒測試")
        }

        // 3. `2. 測試` (`2. hk4g4`): when top 4 already contains `2. 測試` at #2, do NOT duplicate; when absent, insert at #4.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("2. hk4g4", into: session)
            #expect(session.insertGenerated(["都測試", "2. 測試", "都策是", "2. 策是"], ifBuffer: "2. hk4g4"))
            #expect(session.displayCandidates[0] == "都測試")
            #expect(session.displayCandidates[1] == "2. 測試")
            #expect(session.displayCandidates.filter { $0 == "2. 測試" }.count == 1)
        }
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("2. hk4g4", into: session)
            #expect(session.displayCandidates.prefix(4).contains("2. 測試"), "rule fallback must also surface 2. 測試 in top 4: \(session.displayCandidates.prefix(5))")
        }

        // 4. `./` and `../` rely ONLY on general #4 fallback (no bespoke path-skip special case).
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("./", into: session)
            #expect(Key2TextPolicy.shouldConvert(session), "./ must NOT have a bespoke path-skip bypass")
            #expect(session.insertGenerated(["..", "../", ".. /", "..."], ifBuffer: "./"))
            #expect(Array(session.displayCandidates.prefix(4)) == ["..", "../", ".. /", "./"])
            #expect(session.handle(.enter).commit == "..")
        }
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("../", into: session)
            #expect(Key2TextPolicy.shouldConvert(session), "../ must NOT have a bespoke path-skip bypass")
            #expect(session.insertGenerated(["..", "...", ".. /", "...."], ifBuffer: "../"))
            #expect(Array(session.displayCandidates.prefix(4)) == ["..", "...", ".. /", "../"])
        }

        // 5. Anti-pollution: single-syllable Zhuyin (`jo3`, `ji3`, `g4`) and normal Chinese sentences NEVER inject raw keys at #4.
        for (keys, generated) in [
            ("jo3", ["尾", "唯", "偉", "我"]),
            ("ji3", ["我", "握", "窩", "臥"]),
            ("g4", ["是", "事", "市", "室"]),
            ("ru0 w0 w0 q4cp3cl3", ["今天天氣很好", "今天天氣很號", "今天天起很好", "今天天汽很好"]),
        ] {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw(keys, into: session)
            _ = session.insertGenerated(generated, ifBuffer: keys)
            #expect(!session.displayCandidates.prefix(4).contains(keys), "\(keys) must NEVER pollute top 4: \(session.displayCandidates.prefix(5))")
        }
    }

    @Test("Learning Red Line (3-A): explicit ↓→4 or click on rex learns into user.json and ranks #1 next time; bare Enter blocks learning")
    func rexLearningRedLine3A() throws {
        // 1. Explicit ↓ -> 4 learns `rex`, and 2nd time `rex` ranks #1 even with Key2Text.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            #expect(session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: "rex"))
            #expect(session.displayCandidates[3] == "rex")
            _ = session.handle(.down)
            #expect(session.handle(.char("4")).commit == "rex")
            #expect(learned().contains { $0 == ("rex", "rex") })
            #expect(FileManager.default.fileExists(atPath: url.path))

            // 2nd time typing `rex`: ranked #1 (and stays #1 even after insertGenerated).
            typeRaw("rex", into: session)
            #expect(session.candidates.first?.text == "rex")
            #expect(session.candidates.first?.source == .learned)
            _ = session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: "rex")
            #expect(session.candidates.first?.text == "rex")
            #expect(session.handle(.enter).commit == "rex")
        }

        // 2. Explicit click (`select(3)`) also learns `rex`.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            #expect(session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: "rex"))
            #expect(session.select(3) == "rex")
            #expect(learned().contains { $0 == ("rex", "rex") })
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        // 3. Bare Enter (without opening candidate window, OR even Down*3 + Enter) preserves ADR-005 Red Line B (no learning).
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            // Direct Enter without opening candidate window.
            #expect(session.handle(.enter).commit == "rex")
            #expect(learned().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))

            // Even after Key2Text + Down*3 + Enter (selecting bare ASCII `rex` via Enter), Red Line B blocks learning.
            typeRaw("rex", into: session)
            #expect(session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: "rex"))
            for _ in 0 ... 3 { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            #expect(session.markedText == "rex")
            #expect(session.handle(.enter).commit == "rex")
            #expect(learned().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    // MARK: - Item #179: Fable × Codex zero-retrain Mac safeguards

    private func dump(_ session: CompositionSession) -> String {
        session.candidates.prefix(6).map { "\($0.text)/\($0.source)" }.joined(separator: ", ")
    }

    @Test("Safeguard 1: ↓…Space on #4 rex learns and pins #1 next time; ↓…Enter keeps ADR-005 Red Line B")
    func safeguard1DownSpaceLearnsRex() throws {
        let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // ↓…Enter on bare ASCII never learns (unmarked login/username fields).
        typeRaw("rex", into: session)
        #expect(session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex"))
        for _ in 0 ... 3 { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(session.handle(.enter).commit == "rex")
        #expect(learned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // ↓…Space in selection mode is an explicit pick and learns.
        typeRaw("rex", into: session)
        #expect(session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex"))
        for _ in 0 ... 3 { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(session.markedText == "rex")
        #expect(session.handle(.space).commit?.trimmingCharacters(in: .whitespaces) == "rex")
        #expect(learned().contains { $0 == ("rex", "rex") }, "↓…Space on #4 rex must learn")

        typeRaw("rex", into: session)
        _ = session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex")
        #expect(session.candidates.first?.text == "rex", "rex must be pinned at #1: \(dump(session))")
        #expect(session.handle(.enter).commit == "rex")
    }

    @Test("Safeguard 1: digit 4 / click on rex (Key2Text beam 4) learns and pins #1; a short .generated pick also learns")
    func safeguard1GeneratedRexDigitLearns() throws {
        for commitVia in ["digit", "click"] {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            #expect(session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex"))
            #expect(session.candidates.firstIndex { $0.text == "rex" } == 3, "\(dump(session))")
            let committed: String?
            if commitVia == "digit" {
                _ = session.handle(.down)
                committed = session.handle(.char("4")).commit
            } else {
                committed = session.select(3)
            }
            #expect(committed == "rex")
            #expect(learned().contains { $0 == ("rex", "rex") }, "\(commitVia): rex must learn")

            typeRaw("rex", into: session)
            _ = session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex")
            #expect(session.candidates.first?.text == "rex", "\(commitVia): \(dump(session))")
        }

        // A short tail whose chosen candidate is `.generated` (Key2Text beam 2) learns and pins #1.
        let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        typeRaw("rex", into: session)
        #expect(session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex"))
        #expect(session.candidates[1].text == "趕快")
        #expect(session.candidates[1].source == .generated, "precondition: \(dump(session))")
        _ = session.handle(.down)
        #expect(session.handle(.char("2")).commit == "趕快")
        #expect(learned().contains { $0 == ("rex", "趕快") }, "short .generated pick must learn")
        typeRaw("rex", into: session)
        _ = session.insertGenerated(["趕快來", "趕快", "趕來", "rex"], ifBuffer: "rex")
        #expect(session.candidates.first?.text == "趕快", "\(dump(session))")
    }

    @Test("Safeguard 1: bare Enter without selecting still blocks learning; long .generated sentence never learns")
    func safeguard1RedLinesPreserved() throws {
        // ADR-005 Red Line B: bare rex + Enter (no selection mode) never learns.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            #expect(session.handle(.enter).commit == "rex")
            #expect(learned().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        // ↓ then ↑ back to #1, Enter: still #1, nothing learned.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            #expect(session.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: "rex"))
            _ = session.handle(.down)
            _ = session.handle(.up)
            #expect(session.handle(.enter).commit == "趕快來")
            #expect(learned().isEmpty)
        }
        // Long whole-sentence .generated candidate picked at #2 never pollutes user.json.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let keys = "ru0 w0 w0 q4cp3cl3"
            let long = "今天天氣很號今天天氣很號今天天氣很號今天天氣很號"
            typeRaw(keys, into: session)
            #expect(session.insertGenerated(["今天天氣很好", long], ifBuffer: keys))
            #expect(session.candidates[1].text == long)
            #expect(session.candidates[1].source == .generated)
            #expect(session.select(1) == long)
            #expect(!learned().contains { $0.1 == long }, "long generated sentence must never learn")
        }
    }

    @Test("Safeguard 2: Mac profile keeps the exact toned single-syllable reading (欸 for o4) at #1")
    func safeguard2ExactToneSyllableAtTop() throws {
        // Mac profile: model slip 愛 is demoted behind exact 欸 but kept.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("o4", into: session)
            _ = session.insertGenerated(["愛", "欸"], ifBuffer: "o4")
            #expect(session.candidates.first?.text == "欸", "\(dump(session))")
            #expect(session.candidates.dropFirst().first?.text == "愛", "slip kept right after exact: \(dump(session))")
            #expect(session.candidates.filter { $0.text == "欸" }.count == 1)
            #expect(session.handle(.enter).commit == "欸")
        }
        // Default / iOS profile: model order unchanged.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("o4", into: session)
            _ = session.insertGenerated(["愛", "欸"], ifBuffer: "o4")
            #expect(Array(session.candidates.prefix(2).map(\.text)) == ["愛", "欸"], "\(dump(session))")
        }
        // Mac profile: exact reading already #1 (ji3 → 我) stays unchanged.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("ji3", into: session)
            _ = session.insertGenerated(["我", "握", "窩", "臥"], ifBuffer: "ji3")
            #expect(Array(session.candidates.prefix(4).map(\.text)) == ["我", "握", "窩", "臥"], "\(dump(session))")
        }
        // Mac profile: a learned choice at #1 still wins.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true, macProfile: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("o4", into: session)
            _ = session.insertGenerated(["愛", "欸"], ifBuffer: "o4")
            let aiIdx = try #require(session.candidates.firstIndex { $0.text == "愛" })
            #expect(session.select(aiIdx) == "愛")
            #expect(learned().contains { $0 == ("o4", "愛") })
            typeRaw("o4", into: session)
            _ = session.insertGenerated(["愛", "欸"], ifBuffer: "o4")
            #expect(session.candidates.first?.text == "愛", "learned must win: \(dump(session))")
            // The learned single character comes back from personal memory (`.learned` or `.user`).
            #expect([.learned, .user].contains(session.candidates.first?.source))
        }
    }

    @Test("Safeguard 3: Mac profile pins all-initial short ASCII (rex, env, zsh…) literal at #1 with Chinese at #2–#4")
    func safeguard3AllInitialLiteralAtTop() throws {
        let generated = ["趕快來", "出來", "回來", "起來"]
        for token in ["rex", "env", "zsh", "ssh", "css", "aws", "dns", "bash", "btw", "edx"] {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw(token, into: session)
            _ = session.insertGenerated(generated, ifBuffer: token)
            let top = Array(session.displayCandidates.prefix(4))
            #expect(top == [token, "趕快來", "出來", "回來"], "\(token): \(dump(session))")
            #expect(session.candidates.first?.source == .literal)
            #expect(session.displayCandidates.filter { $0 == token }.count == 1, "no duplicate \(token)")
            // Even before Key2Text answers, the literal sits at #1.
            let (plain, plainURL, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: true)
            defer { try? FileManager.default.removeItem(at: plainURL.deletingLastPathComponent()) }
            typeRaw(token, into: plain)
            #expect(plain.candidates.first?.text == token, "\(token) pre-Key2Text: \(dump(plain))")
        }

        // Anti-regression: medial/final keys, toned syllables, and Chinese sentences stay untouched.
        for (keys, gen) in [
            ("su", ["你", "尼", "泥", "擬"]),
            ("ji", ["我", "握", "窩", "臥"]),
            ("vm", ["很", "恨", "狠", "痕"]),
            ("g4", ["是", "事", "市", "室"]),
            ("ji3", ["我", "握", "窩", "臥"]),
            ("ru0 w0 w0 q4cp3cl3", ["今天天氣很好", "今天天氣很號", "今天天起很好", "今天天汽很好"]),
        ] {
            let (mac, macURL, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: true)
            defer { try? FileManager.default.removeItem(at: macURL.deletingLastPathComponent()) }
            let (base, baseURL, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: false)
            defer { try? FileManager.default.removeItem(at: baseURL.deletingLastPathComponent()) }
            typeRaw(keys, into: mac)
            typeRaw(keys, into: base)
            _ = mac.insertGenerated(gen, ifBuffer: keys)
            _ = base.insertGenerated(gen, ifBuffer: keys)
            #expect(mac.displayCandidates == base.displayCandidates, "\(keys) must be untouched: \(dump(mac))")
            #expect(mac.displayCandidates.first != keys)
        }

        // Default / iOS profile keeps the original #4 verbatim fallback.
        do {
            let (session, url, _) = try makeTestSession(wholeSentence: true, learning: false, macProfile: false)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("rex", into: session)
            _ = session.insertGenerated(generated, ifBuffer: "rex")
            #expect(Array(session.displayCandidates.prefix(4)) == ["趕快來", "出來", "回來", "rex"])
        }

        // A learned Chinese choice for an all-initial string still wins #1 on the Mac profile.
        do {
            let (session, url, learned) = try makeTestSession(wholeSentence: true, learning: true, macProfile: true)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            typeRaw("zsh", into: session)
            _ = session.insertGenerated(generated, ifBuffer: "zsh")
            #expect(session.candidates.first?.text == "zsh")
            #expect(session.select(2) == "出來")
            #expect(learned().contains { $0 == ("zsh", "出來") })
            typeRaw("zsh", into: session)
            _ = session.insertGenerated(generated, ifBuffer: "zsh")
            #expect(session.candidates.first?.text == "出來", "learned must win: \(dump(session))")
            #expect(session.candidates.first?.source == .learned)
        }
    }
}
