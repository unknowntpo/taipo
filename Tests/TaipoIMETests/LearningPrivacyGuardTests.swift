import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private final class SecureInputFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private let privacyRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

@Suite struct LearningPrivacyGuardTests {
    private func makeGuardSession(
        secure: SecureInputFlag,
        wholeSentence: Bool = false,
        minimalLexicon: Bool = false
    ) throws -> (CompositionSession, URL, () -> [(String, String)]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-047-privacy-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("user.json")
        let lexicon: Lexicon
        if minimalLexicon {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let zhURL = dir.appendingPathComponent("zh.tsv")
            let enURL = dir.appendingPathComponent("en.tsv")
            try Data("up \t因\t100\nup \t音\t50\n".utf8).write(to: zhURL)
            try Data("the\t35\n".utf8).write(to: enURL)
            lexicon = try Lexicon(zhURL: zhURL, enURL: enURL)
        } else {
            lexicon = try sharedLexicon.get()
        }
        let decoder = try Decoder(lexicon: lexicon, userDictionaryURL: url)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { wholeSentence },
            isSecureInput: { secure.value }
        )
        var learned: [(String, String)] = []
        session.onLearn = { learned.append(($0, $1)) }
        return (session, url, { learned })
    }

    @Test("LP3: Secure Input blocks learning on any tainted buffer (even if Secure Input turns off before Enter, click, digit, punctuation, or Space); positive control learns normally")
    func secureInputBlocksLearning() throws {
        // 1. Positive control: identical buffer & selection learns normally when isSecureInput() == false.
        let controlFlag = SecureInputFlag(false)
        let (control, controlURL, controlLearned) = try makeGuardSession(secure: controlFlag)
        defer { try? FileManager.default.removeItem(at: controlURL.deletingLastPathComponent()) }
        var committed = ""
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { committed += control.handle(key).commit ?? "" }
        #expect(committed == "示好")
        let controlRecords = controlLearned()
        try #require(controlRecords.count == 1)
        #expect(controlRecords[0] == ("g4cl3", "示好"))
        #expect(FileManager.default.fileExists(atPath: controlURL.path))
        for key in parseKeys("g4cl3") { _ = control.handle(key) }
        #expect(control.markedText == "示好")

        // Item #232 PD-04 owner ruling (ADR-005 Red Line A): under Secure Input every key passes
        // through to the app. Nothing composes, so nothing can be learned; a composition that is
        // open when Secure Input turns on is discarded without a commit.

        // 2. Secure Input true on the entire buffer -> every key passes, nothing commits or learns.
        let alwaysFlag = SecureInputFlag(true)
        let (always, alwaysURL, alwaysLearned) = try makeGuardSession(secure: alwaysFlag)
        defer { try? FileManager.default.removeItem(at: alwaysURL.deletingLastPathComponent()) }
        committed = ""
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") {
            let r = always.handle(key)
            #expect(!r.consumed)
            committed += r.commit ?? ""
        }
        #expect(committed == "")
        #expect(always.buffer.isEmpty)
        #expect(alwaysLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: alwaysURL.path))

        // 3. Secure Input true ONLY on the first key: that key goes to the app, not into a
        //    composition. The next buffer typed after Secure Input ends is clean and learns.
        let startOnlyFlag = SecureInputFlag(true)
        let (startOnly, startOnlyURL, startOnlyLearned) = try makeGuardSession(secure: startOnlyFlag)
        defer { try? FileManager.default.removeItem(at: startOnlyURL.deletingLastPathComponent()) }
        #expect(startOnly.handle(.char("u")) == Response(consumed: false, commit: nil))
        #expect(startOnly.buffer.isEmpty)
        startOnlyFlag.value = false
        committed = ""
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") { committed += startOnly.handle(key).commit ?? "" }
        #expect(committed == "音")
        #expect(startOnlyLearned().count == 1)
        #expect(FileManager.default.fileExists(atPath: startOnlyURL.path))

        // 4. Row 2 (音) is highlighted outside Secure Input; Enter on it learns (step 3 is the
        //    positive control). A highlight while Secure Input is active is a no-op, but it taints
        //    the composition: Enter after Secure Input turns off sends 音 and learns nothing
        //    (Spec 047 FL2; Item #232 Gate-2 P0).
        let midFlag = SecureInputFlag(false)
        let (mid, midURL, midLearned) = try makeGuardSession(secure: midFlag)
        defer { try? FileManager.default.removeItem(at: midURL.deletingLastPathComponent()) }
        for key in parseKeys("up{Space}{Down}{Down}") { _ = mid.handle(key) }
        #expect(mid.markedText == "音")
        midFlag.value = true
        mid.highlight(0)
        #expect(mid.markedText == "音", "a highlight under Secure Input changes nothing")
        midFlag.value = false
        #expect(mid.handle(.enter).commit == "音")
        #expect(midLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: midURL.path))

        // 5. Secure Input turns on at commit time: a commit key passes through and discards the
        //    composition; a click does nothing; focus-loss commitComposition still sends the text
        //    and does not learn.
        for commitAction in ["enter", "select", "digit", "punctuation", "space", "commitComposition"] {
            let flag = SecureInputFlag(false)
            let (s, url, learned) = try makeGuardSession(secure: flag)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            for key in parseKeys("up{Space}{Down}{Down}") { _ = s.handle(key) }
            flag.value = true
            switch commitAction {
            case "enter": #expect(s.handle(.enter) == Response(consumed: false, commit: nil))
            case "select":
                #expect(s.select(1) == nil)
                #expect(s.buffer == "up ", "a click under Secure Input changes nothing")
                #expect(s.selectInCandidateWindow(1) == nil)
                flag.value = false
                #expect(s.handle(.enter).commit == "音", "the clicked composition stays, but it is tainted")
            case "digit": #expect(s.handle(.char("2")) == Response(consumed: false, commit: nil))
            case "punctuation": #expect(s.handle(.punctuation("<")) == Response(consumed: false, commit: nil))
            case "space": #expect(s.handle(.space) == Response(consumed: false, commit: nil))
            case "commitComposition": #expect(s.commitComposition() == "音")
            default: break
            }
            if !["select", "commitComposition"].contains(commitAction) {
                #expect(s.buffer.isEmpty, "commitAction=\(commitAction) discards the composition")
            }
            #expect(learned().isEmpty, "commitAction=\(commitAction) must not learn while Secure Input is active")
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // 6. Spec 036 locked segment: segment 0 is locked to the learnable non-first choice 她
        //    outside Secure Input. Positive control: Enter learns it. Negative: a click and a
        //    highlight under Secure Input do nothing but taint the composition, so Enter after
        //    Secure Input turns off sends the same sentence and learns nothing.
        let lockKeys = "w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}"
        let lockControlFlag = SecureInputFlag(false)
        let (lockControl, lockControlURL, lockControlLearned) = try makeGuardSession(secure: lockControlFlag)
        defer { try? FileManager.default.removeItem(at: lockControlURL.deletingLastPathComponent()) }
        for key in parseKeys(lockKeys) { _ = lockControl.handle(key) }
        #expect(lockControl.select(1) == nil)
        #expect(!lockControl.lockedSegments.isEmpty)
        #expect(lockControl.handle(.enter).commit == "她在公園三不")
        #expect(!lockControlLearned().isEmpty, "positive control: the locked 她 is learnable")

        let lockFlag = SecureInputFlag(false)
        let (locked, lockedURL, lockedLearned) = try makeGuardSession(secure: lockFlag)
        defer { try? FileManager.default.removeItem(at: lockedURL.deletingLastPathComponent()) }
        for key in parseKeys(lockKeys) { _ = locked.handle(key) }
        #expect(locked.select(1) == nil)
        #expect(!locked.lockedSegments.isEmpty)
        lockFlag.value = true
        #expect(locked.select(0) == nil)
        locked.highlight(0)
        lockFlag.value = false
        #expect(locked.handle(.enter).commit == "她在公園三不")
        #expect(lockedLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: lockedURL.path))
    }

    @Test("LP3: a composition tainted by a click under Secure Input stays tainted through an in-place retype (Item #232 Gate-2 P0)")
    func secureTaintSurvivesRetype() throws {
        let flag = SecureInputFlag(false)
        let (session, url, learned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for key in parseKeys("up{Space}{Down}{Down}") { _ = session.handle(key) }
        flag.value = true
        #expect(session.select(1) == nil)
        flag.value = false
        for key in parseKeys("{Left}{BS}") { _ = session.handle(key) }
        #expect(session.isRetyping)
        var committed = ""
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") { committed += session.handle(key).commit ?? "" }
        #expect(!committed.isEmpty)
        #expect(!session.isRetyping)
        #expect(learned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("LP3: Secure Input active only on a non-append key ({Down}) passes it through and discards the composition (Item #232 PD-04)")
    func secureInputOnNonAppendKeyBlocksLearning() throws {
        let flag = SecureInputFlag(false)
        let (session, url, learned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for key in parseKeys("up{Space}") { _ = session.handle(key) }
        flag.value = true
        #expect(session.handle(.down) == Response(consumed: false, commit: nil))
        #expect(session.buffer.isEmpty)
        flag.value = false
        #expect(session.handle(.down) == Response(consumed: false, commit: nil))
        #expect(session.handle(.enter) == Response(consumed: false, commit: nil))
        #expect(learned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("LP3: keys typed under Secure Input never reach a buffer, so Backspace afterwards passes through (Item #232 PD-04)")
    func backspaceLeavingNonEmptyBufferRetainsTaint() throws {
        let flag = SecureInputFlag(true)
        let (session, url, learned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for key in parseKeys("up") { #expect(session.handle(key) == Response(consumed: false, commit: nil)) }
        flag.value = false
        #expect(session.handle(.backspace) == Response(consumed: false, commit: nil))
        #expect(session.buffer.isEmpty)
        #expect(learned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("LP3: Secure Input keys never accumulate (no 158-key overflow), so the next clean buffer learns (Item #232 PD-04)")
    func overflowClearResetsTaintForFreshCleanBuffer() throws {
        let flag = SecureInputFlag(true)
        let (session, url, learned) = try makeGuardSession(secure: flag, wholeSentence: true, minimalLexicon: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // Uninterrupted non-alphanumeric layout keys avoid 158× full-lexicon Zhuyin Viterbi while
        // keeping `inferredLanguage == .zh` and preserving exact 158-key overflow semantics.
        let chunk = String(repeating: "/", count: CompositionSession.wholeSentenceMaxKeys)
        try #require(chunk.utf8.count == CompositionSession.wholeSentenceMaxKeys)
        for c in chunk {
            #expect(session.handle(.char(c)) == Response(consumed: false, commit: nil))
        }
        flag.value = false
        let overflow = session.handle(.char("u"))
        #expect(overflow.commit == nil)
        #expect(session.buffer == "u")
        var committed = ""
        for key in parseKeys("p{Space}{Down}{Down}{Enter}") { committed += session.handle(key).commit ?? "" }
        #expect(committed == "音")
        let records = learned()
        try #require(records.count == 1)
        #expect(records[0] == ("up ", "音"))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("LP4: TaipoIMEApp wires CompositionSession to IsSecureEventInputEnabled() and TaipoIME/TaipoCore stay Carbon/AppKit-free")
    func secureInputWiringAndPortability() throws {
        let main = try String(contentsOf: privacyRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let routerStart = try #require(main.range(of: "private lazy var router = KeyRouter"))
        let routerEnd = try #require(main.range(of: "return session", range: routerStart.upperBound ..< main.endIndex))
        let body = main[routerStart.upperBound ..< routerEnd.lowerBound]
        #expect(body.contains("CompositionSession.macOS("))
        #expect(body.contains("isSecureInput: { IsSecureEventInputEnabled() }"))
        // The shared function hands the probe on as it is.
        let shared = try String(contentsOf: privacyRepoRoot.appendingPathComponent("Sources/TaipoIME/CompositionSession+Mac.swift"), encoding: .utf8)
        #expect(shared.contains("isSecureInput: isSecureInput,"))

        for relPath in ["Sources/TaipoIME/CompositionSession.swift", "Sources/TaipoIME/CompositionSession+Mac.swift", "Sources/TaipoCore/UserDictionary.swift"] {
            let source = try String(contentsOf: privacyRepoRoot.appendingPathComponent(relPath), encoding: .utf8)
            #expect(!source.contains("import Carbon"), "\(relPath) must stay iOS-portable (no Carbon)")
            #expect(!source.contains("import AppKit"), "\(relPath) must stay iOS-portable (no AppKit)")
            #expect(!source.contains("import InputMethodKit"), "\(relPath) must stay iOS-portable (no InputMethodKit)")
        }
    }

    @Test("LP5: bare single-token ASCII English committed via Enter never writes to UserDictionary; Chinese, mixed, multi-word, and non-Enter selections still learn")
    func bareSingleTokenASCIIEnterGuard() throws {
        // Predicate unit checks.
        for blocked in ["unknowntpo", "admin123", "teh", "Hell", "user_01", "OTP-9821", " admin123 "] {
            #expect(CompositionSession.isBareSingleTokenASCII(blocked), "\(blocked) should be classified as bare single-token ASCII")
        }
        for allowed in ["音", "她在", "這個 tricky", "Kafka 消費", "taipo輸入法", "hello world", "consumer group", ""] {
            #expect(!CompositionSession.isBareSingleTokenASCII(allowed), "\(allowed) must NOT be blocked as bare single-token ASCII")
        }

        // 1. Bare single-token ASCII English via Enter: "teh" (fuzzy #1 "the", literal #2 "teh") -> Down + Enter must NOT learn.
        let flag = SecureInputFlag(false)
        let (tehSession, tehURL, tehLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: tehURL.deletingLastPathComponent()) }
        for key in parseKeys("teh") { _ = tehSession.handle(key) }
        let tehIdx = try #require(tehSession.candidates.firstIndex { $0.text == "teh" })
        try #require(tehIdx > 0)
        for _ in 0 ... tehIdx { _ = tehSession.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(tehSession.handle(.enter).commit == "teh")
        #expect(tehLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tehURL.path))

        // 2. "Hello{Down}{Enter}" and locked segment "Hello{Left}{Down}2{Enter}" commit "Hell" (bare single-token ASCII) -> must NOT learn.
        let (helloSession, helloURL, helloLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: helloURL.deletingLastPathComponent()) }
        var committed = ""
        for key in parseKeys("Hello{Down}{Down}{Enter}") { committed += helloSession.handle(key).commit ?? "" }
        #expect(committed == "Hell")
        #expect(helloLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: helloURL.path))

        let (lockedAscii, lockedAsciiURL, lockedAsciiLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: lockedAsciiURL.deletingLastPathComponent()) }
        for key in parseKeys("Hello{Left}{Down}2") { _ = lockedAscii.handle(key) }
        try #require(!lockedAscii.lockedSegments.isEmpty)
        let lockedCommitted = try #require(lockedAscii.handle(.enter).commit)
        #expect(CompositionSession.isBareSingleTokenASCII(lockedCommitted))
        #expect(lockedAsciiLearned().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: lockedAsciiURL.path))

        // 3. "unknowntpo" / "admin123" even if a pre-existing choice puts literal at index > 0 -> selecting it + Enter must NOT call learn.
        for token in ["unknowntpo", "admin123"] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-047-ascii-\(UUID().uuidString)")
            let url = dir.appendingPathComponent("user.json")
            defer { try? FileManager.default.removeItem(at: dir) }
            let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
            try decoder.learn(input: token, chosen: "placeholder")
            let s = CompositionSession(decoder: decoder, isLearningEnabled: { true }, isSecureInput: { false })
            var calls: [(String, String)] = []
            s.onLearn = { calls.append(($0, $1)) }
            for c in token { _ = s.handle(.char(c)) }
            let idx = try #require(s.candidates.firstIndex { $0.text == token })
            try #require(idx > 0)
            for _ in 0 ... idx { _ = s.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
            #expect(s.handle(.enter).commit == token)
            #expect(calls.isEmpty, "\(token) via Enter must never trigger learn")
        }

        // 4. Positive control A: Chinese word via Enter STILL learns.
        let (zhSession, zhURL, zhLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: zhURL.deletingLastPathComponent()) }
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") { _ = zhSession.handle(key) }
        let zhRecords = zhLearned()
        try #require(zhRecords.count == 1)
        #expect(zhRecords[0] == ("up ", "音"))
        #expect(FileManager.default.fileExists(atPath: zhURL.path))

        // 5. Positive control B: Mixed Chinese + English phrase via Enter STILL learns.
        let (mixedSession, mixedURL, mixedLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: mixedURL.deletingLastPathComponent()) }
        for key in parseKeys("w8{Space}y94hello{Left}{Left}{Down}2{Enter}") { _ = mixedSession.handle(key) }
        let mixedRecords = mixedLearned()
        try #require(mixedRecords.count == 1)
        #expect(mixedRecords[0] == ("w8 y94", "她在"))
        #expect(FileManager.default.fileExists(atPath: mixedURL.path))

        // 6. Positive control C: Multi-word English phrase via Enter STILL learns.
        let (multiSession, multiURL, multiLearned) = try makeGuardSession(secure: flag, wholeSentence: true)
        defer { try? FileManager.default.removeItem(at: multiURL.deletingLastPathComponent()) }
        for key in parseKeys("hello{Space}world") { _ = multiSession.handle(key) }
        // Insert a non-generated candidate at index 1 or move to existing candidate containing a space.
        let literalIdx = try #require(multiSession.candidates.firstIndex { $0.text == "hello world" })
        if literalIdx == 0 {
            // Insert a generated candidate at #1 so the existing multi-word rule/literal candidate sits at #2.
            #expect(multiSession.insertGenerated("模型不同", ifBuffer: multiSession.buffer))
            try #require(multiSession.candidates.count > 1)
            #expect(multiSession.candidates[1].text == "hello world")
            #expect(multiSession.candidates[1].source != .generated)
            _ = multiSession.handle(.down); _ = multiSession.handle(.down)
        } else {
            for _ in 0 ... literalIdx { _ = multiSession.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        }
        #expect(multiSession.handle(.enter).commit == "hello world")
        let multiRecords = multiLearned()
        try #require(multiRecords.count == 1)
        #expect(multiRecords[0] == ("hello world", "hello world"))
        #expect(FileManager.default.fileExists(atPath: multiURL.path))

        // 7. Positive control D: Non-Enter Space commit on English STILL learns (matches Spec 002 I10).
        let (spaceEn, spaceEnURL, spaceEnLearned) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: spaceEnURL.deletingLastPathComponent()) }
        for key in parseKeys("Hello{Down}{Down}{Space}") { _ = spaceEn.handle(key) }
        let spaceEnRecords = spaceEnLearned()
        try #require(spaceEnRecords.count == 1)
        #expect(spaceEnRecords[0] == ("Hello", "hell"))
        #expect(FileManager.default.fileExists(atPath: spaceEnURL.path))
    }

    @Test("LP6: Secure Input edge cases (empty-buffer pass-through, Backspace pass-through, and a 158-key buffer discarded by a key under Secure Input)")
    func secureInputEdgeCases() throws {
        // 1. Empty-buffer pass-through keys under Secure Input do NOT poison the next clean buffer.
        let flag = SecureInputFlag(true)
        let (s1, url1, learned1) = try makeGuardSession(secure: flag)
        defer { try? FileManager.default.removeItem(at: url1.deletingLastPathComponent()) }
        #expect(s1.handle(.enter) == Response(consumed: false, commit: nil))
        #expect(s1.handle(.space) == Response(consumed: false, commit: nil))
        flag.value = false
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") { _ = s1.handle(key) }
        #expect(learned1().count == 1)
        #expect(FileManager.default.fileExists(atPath: url1.path))

        // 2. Typing and Backspace under Secure Input pass through, then typing cleanly learns normally.
        let flag2 = SecureInputFlag(true)
        let (s2, url2, learned2) = try makeGuardSession(secure: flag2)
        defer { try? FileManager.default.removeItem(at: url2.deletingLastPathComponent()) }
        #expect(s2.handle(.char("u")) == Response(consumed: false, commit: nil))
        #expect(s2.handle(.backspace) == Response(consumed: false, commit: nil))
        #expect(s2.buffer.isEmpty)
        flag2.value = false
        for key in parseKeys("up{Space}{Down}{Down}{Enter}") { _ = s2.handle(key) }
        #expect(learned2().count == 1)

        // 3. Whole-sentence 158-key buffer, then Secure Input turns on: key #159 passes through and
        //    discards the open buffer (Item #232 PD-04); nothing is committed or learned.
        let flag3 = SecureInputFlag(false)
        let (s3, url3, learned3) = try makeGuardSession(secure: flag3, wholeSentence: true, minimalLexicon: true)
        defer { try? FileManager.default.removeItem(at: url3.deletingLastPathComponent()) }
        // Uninterrupted non-alphanumeric layout keys avoid 158× full-lexicon Zhuyin Viterbi while
        // keeping `inferredLanguage == .zh` and preserving exact 158-key overflow semantics.
        let chunk = String(repeating: "/", count: CompositionSession.wholeSentenceMaxKeys)
        try #require(chunk.utf8.count == CompositionSession.wholeSentenceMaxKeys)
        for c in chunk { _ = s3.handle(.char(c)) }
        flag3.value = true
        let overflow = s3.handle(.char("u")) // key #159 while Secure Input is active
        #expect(overflow == Response(consumed: false, commit: nil))
        #expect(s3.buffer.isEmpty)
        flag3.value = false
        #expect(learned3().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url3.path))
    }
}
