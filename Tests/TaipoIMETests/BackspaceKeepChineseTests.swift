import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

/// Spec 043 Behavior 10 (KX55–KX57): Backspace keeps already-converted Chinese on screen, never jumps
/// untouched characters on the left, and shows Zhuyin (never raw ASCII keys) for a deleted Chinese syllable.
@Suite struct BackspaceKeepChineseTests {
    private final class Field: TextTarget {
        var shown: [String] = []
        var sent = ""
        func insert(_ string: String) { sent += string }
        func setMarked(_ string: String) { shown.append(string) }
        func unmark() { sent += shown.last ?? "" }
        func deleteBackward() {}
        func moveCursor(by offset: Int) {}
    }

    private final class Toggle { var value: Bool; init(_ value: Bool) { self.value = value } }

    private static let longKeys = "ji3yji6wu0 fm4d042u04u/3u.4d02ls8eku0"
    private static let longText = "我昨天去看電影又看到那個眼"

    private static let mixedKeys = "sugji w8apnetflix g41j6"
    private static let mixedText = "你說他們 netflix 是不"

    private func makeSession(
        wholeSentence: @escaping () -> Bool = { true },
        secure: @escaping () -> Bool = { false },
        confirmedRail: Bool = true
    ) throws -> CompositionSession {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-bs-\(UUID().uuidString)/user.json")
        let session = CompositionSession(
            decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: file),
            isLearningEnabled: { false },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: wholeSentence,
            isSecureInput: secure,
            keepsShownTextWhileEditing: true
        )
        session.usesConfirmedDraftRail = confirmedRail
        return session
    }

    private func type(_ bridge: KeyboardBridge, _ keys: String) {
        for ch in keys { bridge.press(ch == " " ? .space : .char(ch)) }
    }

    @Test("KX55: 10 consecutive Backspaces on the 37-key sentence keep converted Chinese, show Zhuyin for the deleted tail, and confirm sends the shown text")
    func longSentenceTenBackspacesAndConfirm() throws {
        let field = Field()
        let session = try makeSession()
        let bridge = KeyboardBridge(session: session, target: field)

        type(bridge, Self.longKeys)
        #expect(bridge.insertGenerated([Self.longText], ifBuffer: session.key2TextInput))
        #expect(session.markedText == Self.longText)
        field.shown = []

        // 10 consecutive Backspaces (simulating rapid tap / hold-to-delete with no model replies in between).
        let expected: [String] = [
            "我昨天去看電影又看到那個ㄧ", // deleted 0 (眼 u0)
            "我昨天去看電影又看到那個",   // deleted u
            "我昨天去看電影又看到那ㄍ",   // deleted k (個 ek)
            "我昨天去看電影又看到那",     // deleted e
            "我昨天去看電影又看到ㄋ",     // deleted 8 (那 s8) — Zhuyin ㄋ, never 's'
            "我昨天去看電影又看到",       // deleted s
            "我昨天去看電影又看ㄉ",       // deleted l (到 2l)
            "我昨天去看電影又看",         // deleted 2
            "我昨天去看電影又ㄎ",         // deleted 0 (看 d0)
            "我昨天去看電影又",           // deleted d
        ]

        var expectedLen = Self.longKeys.count
        for (step, want) in expected.enumerated() {
            bridge.press(.backspace)
            expectedLen -= 1
            #expect(session.buffer.count == expectedLen, "step \(step + 1): deletes 1 key")
            #expect(session.markedText == want, "step \(step + 1): got \(session.markedText)")
            #expect(session.currentDisplayCandidates.first == want, "step \(step + 1): rail #1")
            #expect(session.unconfirmedDraftText == want, "step \(step + 1): unconfirmedDraftText")
            #expect(field.shown.last == want, "step \(step + 1): host markedText")
            let hasASCII = session.markedText.contains(where: \.isASCII)
            #expect(!hasASCII, "step \(step + 1): no ASCII keys")
            bridge.pause()
            #expect(session.markedText == want, "step \(step + 1): pause must not revert to raw keys")
        }

        // Confirm mid-delete at a partial Zhuyin tail (step 5: …看到ㄋ) sends exact shown text.
        let field2 = Field()
        let session2 = try makeSession()
        let bridge2 = KeyboardBridge(session: session2, target: field2)
        type(bridge2, Self.longKeys)
        _ = bridge2.insertGenerated([Self.longText], ifBuffer: session2.key2TextInput)
        for _ in 0..<5 { bridge2.press(.backspace) }
        #expect(session2.markedText == "我昨天去看電影又看到ㄋ")
        bridge2.press(.enter)
        #expect(field2.sent == "我昨天去看電影又看到ㄋ")
        #expect(session2.buffer.isEmpty)
    }

    @Test("KX55: mixed Chinese+English sentence keeps Chinese and real English (netflix), digits, and URLs verbatim on Backspace")
    func mixedEnglishDigitsAndURLBackspace() throws {
        let field = Field()
        let session = try makeSession()
        let bridge = KeyboardBridge(session: session, target: field)

        type(bridge, Self.mixedKeys)
        #expect(bridge.insertGenerated([Self.mixedText], ifBuffer: session.key2TextInput))
        #expect(session.markedText == Self.mixedText)

        let expected: [String] = [
            "你說他們 netflix 是ㄅㄨ", // deleted 6 (不 1j6)
            "你說他們 netflix 是ㄅ",   // deleted j
            "你說他們 netflix 是",     // deleted 1
            "你說他們 netflix ㄕ",     // deleted 4 (是 g4)
            "你說他們 netflix",        // deleted g
            "你說他們 netflix",        // deleted trailing space after netflix
            "你說他們 netfli",         // deleted x — real English stays ASCII
            "你說他們 netfl",          // deleted i
        ]
        for (step, want) in expected.enumerated() {
            bridge.press(.backspace)
            #expect(session.markedText == want, "mixed step \(step + 1): got \(session.markedText)")
            #expect(session.currentDisplayCandidates.first == want, "mixed step \(step + 1): rail #1")
        }

        // Pure English, digits, and URL remain verbatim on Backspace.
        for (raw, afterOneBS) in [("threads", "thread"), ("2026", "202"), ("taipo.dev", "taipo.de")] {
            let s = try makeSession()
            let b = KeyboardBridge(session: s, target: Field())
            type(b, raw)
            b.press(.backspace)
            #expect(s.markedText == afterOneBS, "verbatim \(raw): got \(s.markedText)")
        }
    }

    @Test("KX56: left untouched characters never jump during Backspace or after late model replies, until a new key is typed")
    func leftPrefixStaysFixedUntilNewKey() throws {
        let session = try makeSession()
        let bridge = KeyboardBridge(session: session, target: Field())
        type(bridge, Self.longKeys)
        #expect(bridge.insertGenerated([Self.longText], ifBuffer: session.key2TextInput))

        // Delete 5 keys to …d02ls ("我昨天去看電影又看到ㄋ").
        for _ in 0..<5 { bridge.press(.backspace) }
        #expect(session.markedText == "我昨天去看電影又看到ㄋ")
        #expect(session.backspaceForcedDecodeRequest == nil)
        #expect(session.suppressesUnconstrainedPauseDecode)

        // Model replies with jumped left ("砍到") and ASCII bare consonant ("s"): neither may take effect.
        _ = bridge.insertGenerated(["我昨天去看電影又砍到s"], ifBuffer: session.key2TextInput)
        #expect(session.markedText == "我昨天去看電影又看到ㄋ")

        // Delete 1 more key to clean boundary …d02l ("我昨天去看電影又看到").
        bridge.press(.backspace)
        #expect(session.markedText == "我昨天去看電影又看到")
        #expect(session.backspaceForcedDecodeRequest == nil)
        #expect(session.suppressesUnconstrainedPauseDecode)
        _ = bridge.insertGenerated(["我昨天去看電影又砍到"], ifBuffer: session.key2TextInput)
        #expect(session.markedText == "我昨天去看電影又看到")

        // Mixed sentence: deleting tone of 不 (1j6 -> 1j) allows forced-prefix decode for only the deleted syllable,
        // without altering the untouched left prefix; ASCII / empty / stale replies are rejected.
        let s2 = try makeSession()
        let b2 = KeyboardBridge(session: s2, target: Field())
        type(b2, Self.mixedKeys)
        _ = b2.insertGenerated([Self.mixedText], ifBuffer: s2.key2TextInput)
        b2.press(.backspace)
        #expect(s2.markedText == "你說他們 netflix 是ㄅㄨ")
        let req = try #require(s2.backspaceForcedDecodeRequest)
        #expect(req.prefix == "你說他們 netflix 是")
        #expect(!b2.applyBackspaceForcedDecode(["1j"], for: req))
        #expect(s2.markedText == "你說他們 netflix 是ㄅㄨ")
        #expect(!b2.applyBackspaceForcedDecode([""], for: req))
        #expect(s2.markedText == "你說他們 netflix 是ㄅㄨ")
        #expect(b2.applyBackspaceForcedDecode(["不"], for: req))
        #expect(s2.markedText == "你說他們 netflix 是不")
        // Continuing Backspace after forced-decode reply still steps cleanly into ㄅ.
        b2.press(.backspace)
        #expect(s2.markedText == "你說他們 netflix 是ㄅ")
        // Stale forced-decode reply for the earlier revision is ignored.
        #expect(!b2.applyBackspaceForcedDecode(["不"], for: req))
        #expect(s2.markedText == "你說他們 netflix 是ㄅ")

        // Unconstrained reply for 1j also keeps left untouched and resolves only the deleted syllable.
        let s3 = try makeSession()
        let b3 = KeyboardBridge(session: s3, target: Field())
        type(b3, Self.mixedKeys)
        _ = b3.insertGenerated([Self.mixedText], ifBuffer: s3.key2TextInput)
        b3.press(.backspace)
        _ = b3.insertGenerated(["你說她們 netflix 事不"], ifBuffer: s3.key2TextInput)
        #expect(s3.markedText == "你說他們 netflix 是不")

        // Typing a new key after Backspace keeps the prefix without flashing raw keys AND re-enables whole-sentence model updates.
        bridge.press(.char("s"))
        bridge.press(.char("8"))
        #expect(session.markedText.hasPrefix("我昨天去看電影又看到"))
        #expect(!session.suppressesUnconstrainedPauseDecode)
        #expect(bridge.insertGenerated(["我昨天去看電影又砍到哪"], ifBuffer: session.key2TextInput))
        #expect(session.markedText == "我昨天去看電影又砍到哪")
    }

    @Test("KX57: model disabled or silent keeps Chinese and Zhuyin; forward typing, password fields, picks, and segment locks keep existing rules")
    func modelDisabledAndExistingInvariants() throws {
        // Model disabled mid-draft: Backspace still keeps Chinese + Zhuyin, never raw ASCII.
        let enabled = Toggle(true)
        let field = Field()
        let session = try makeSession(wholeSentence: { enabled.value })
        let bridge = KeyboardBridge(session: session, target: field)
        type(bridge, Self.longKeys)
        _ = bridge.insertGenerated([Self.longText], ifBuffer: session.key2TextInput)
        enabled.value = false
        for _ in 0..<5 { bridge.press(.backspace) }
        #expect(session.markedText == "我昨天去看電影又看到ㄋ")
        bridge.press(.enter)
        #expect(field.sent == "我昨天去看電影又看到ㄋ")

        // Forward typing tail ("ru", "w") keeps existing behavior unchanged.
        let fwd = try makeSession()
        for ch in "ru" { _ = fwd.handle(.char(ch)) }
        #expect(fwd.markedText == "ru")
        let fwdW = try makeSession()
        _ = fwdW.handle(.char("w"))
        #expect(fwdW.markedText == "w")

        // Password field: Backspace passes through when empty and never uses kept Chinese anchor.
        let secure = try makeSession(wholeSentence: { false }, secure: { true })
        #expect(!secure.handle(.backspace).consumed)

        // Segment lock: Backspace immediately after locking still takes the lock back.
        let locked = try makeSession()
        for ch in "ji3q/6u.3cj;654jo3" { _ = locked.handle(.char(ch)) }
        _ = locked.insertGenerated(["我朋友黃志偉"], ifBuffer: locked.key2TextInput)
        let prefix = try #require(locked.segmentPrefixCandidates().first)
        #expect(locked.lockSegment(prefix))
        #expect(locked.segmentLockCount == 1)
        _ = locked.handle(.backspace)
        #expect(locked.segmentLockCount == 0)
        #expect(locked.markedText == "我朋友黃志偉")
    }

    @Test("KX58: delete, retype a key, then delete again restores Zhuyin or verbatim text on screen and on confirm, never raw keys")
    func deleteRetypeDeleteAgain() throws {
        // 1. su3cl3 ("你好") -> BS -> type 3 -> BS -> must be "你ㄏㄠ", not "你cl".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "su3cl3")
            _ = bridge.insertGenerated(["你好"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "你ㄏㄠ")
            let staleReq = session.backspaceForcedDecodeRequest
            bridge.press(.char("3"))
            #expect(session.markedText == "你好")
            bridge.press(.backspace)
            #expect(session.markedText == "你ㄏㄠ")
            if let staleReq {
                #expect(!bridge.applyBackspaceForcedDecode(["好"], for: staleReq))
            }
            #expect(session.markedText == "你ㄏㄠ")
            bridge.press(.enter)
            #expect(field.sent == "你ㄏㄠ")
        }

        // 2. 37-key sentence -> 5xBS ("…看到ㄋ") -> type 8 -> BS -> confirm must send "…看到ㄋ", not "…看到s".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, Self.longKeys)
            _ = bridge.insertGenerated([Self.longText], ifBuffer: session.key2TextInput)
            for _ in 0..<5 { bridge.press(.backspace) }
            #expect(session.markedText == "我昨天去看電影又看到ㄋ")
            bridge.press(.char("8"))
            bridge.press(.backspace)
            #expect(session.markedText == "我昨天去看電影又看到ㄋ")
            bridge.press(.enter)
            #expect(field.sent == "我昨天去看電影又看到ㄋ")
        }

        // 3. Mixed sentence: BS -> type 6 -> BS -> confirm must send "…是ㄅㄨ", not "…是1j".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, Self.mixedKeys)
            _ = bridge.insertGenerated([Self.mixedText], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "你說他們 netflix 是ㄅㄨ")
            bridge.press(.char("6"))
            bridge.press(.backspace)
            #expect(session.markedText == "你說他們 netflix 是ㄅㄨ")
            bridge.press(.enter)
            #expect(field.sent == "你說他們 netflix 是ㄅㄨ")
        }

        // 4. su32026 ("你2026") -> BS -> type 6 -> BS -> confirm must send "你202", not "你膽" or "你 202".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "su32026")
            _ = bridge.insertGenerated(["你2026"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "你202")
            bridge.press(.char("6"))
            bridge.press(.backspace)
            #expect(session.markedText == "你202")
            bridge.press(.enter)
            #expect(field.sent == "你202")
        }
    }

    @Test("KX57: with the model off, Space sends the kept character after its tone is typed again; another one only when picked", arguments: [false, true])
    func spaceSendsTheKeptText(modelStopsMidDraft: Bool) throws {
        /// `ji3`, one Backspace, `3` again. The model is off from the start, or stops before the next key.
        func retyped() throws -> (field: Field, session: CompositionSession, bridge: KeyboardBridge) {
            let model = Toggle(modelStopsMidDraft)
            let field = Field()
            let session = try makeSession(wholeSentence: { model.value })
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "ji3")
            #expect(session.markedText == "我")
            bridge.press(.backspace)
            #expect(session.markedText == "ㄨㄛ")
            type(bridge, "3")
            #expect(session.markedText == "我")
            #expect(session.currentDisplayCandidates.first == "我")
            #expect(session.currentDisplayCandidates.contains("婐") == modelStopsMidDraft)
            model.value = false
            return (field, session, bridge)
        }

        let kept = try retyped()
        kept.bridge.press(.space)
        #expect(kept.field.sent == "我")

        // Picked for the character itself. `捰` is no reading that Space could choose by its place in the list.
        for pick in ["婐", "捰"] {
            let picked = try retyped()
            _ = picked.session.handle(.left)
            #expect(picked.session.segmentCursor == 0)
            picked.session.highlight(try #require(picked.session.currentDisplayCandidates.firstIndex(of: pick)))
            #expect(picked.session.markedText == pick)
            _ = picked.session.handle(.right)
            #expect(picked.session.segmentCursor == nil)
            picked.bridge.press(.space)
            #expect(picked.field.sent == pick)
        }

        // Picked in the list of the whole draft, where the list has it.
        if modelStopsMidDraft {
            let picked = try retyped()
            picked.session.highlight(try #require(picked.session.currentDisplayCandidates.firstIndex(of: "婐")))
            picked.bridge.press(.space)
            #expect(picked.field.sent == "婐")
        }
    }

    @Test("KX58: the list after a key is typed again shows the typed keys once")
    func retypedListHasTheKeysOnce() throws {
        let session = try makeSession()
        let bridge = KeyboardBridge(session: session, target: Field())
        type(bridge, Self.mixedKeys)
        _ = bridge.insertGenerated([Self.mixedText], ifBuffer: session.key2TextInput)
        while session.buffer.count > 4 { bridge.press(.backspace) }
        type(bridge, "i")
        #expect(session.buffer == "sugji")
        #expect(session.currentDisplayCandidates.filter { $0 == "sugji" }.count == 1, "\(session.currentDisplayCandidates)")
        type(bridge, String(Self.mixedKeys.dropFirst(5)))
        #expect(session.markedText == Self.mixedText)
    }

    @Test("KX58: an extra key that turns an English word into Chinese, deleted again, brings the word back; a Chinese syllable still opens", arguments: [true, false])
    func extraKeyAfterAWordIsTakenBack(wholeSentence: Bool) throws {
        // No model reply. `oauth8` reads `迷`, `docker8` reads `價`.
        for keys in ["su3cl3oauth", "su3cl3docker"] + (wholeSentence ? ["hello su3cl3oauth"] : []) {
            let field = Field()
            let session = try makeSession(wholeSentence: { wholeSentence })
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, keys)
            let before = session.markedText
            #expect(before.contains("你好 "), "\(keys): \(before)")
            type(bridge, "8")
            #expect(session.markedText != before)
            bridge.press(.backspace)
            #expect(session.markedText == before)
            #expect(session.currentDisplayCandidates.first == before)
            bridge.press(.enter)
            #expect(field.sent == before)
        }
        // `ap` alone is the word AP, but these keys were 們.
        let session = try makeSession(wholeSentence: { wholeSentence })
        let bridge = KeyboardBridge(session: session, target: Field())
        type(bridge, "ji3ap7")
        #expect(session.markedText == "我們")
        bridge.press(.backspace)
        #expect(session.markedText == "我ㄇㄣ")
    }

    @Test("KX59: pure-digit Chinese (184184 爸爸) keeps Chinese and Zhuyin on Backspace while true numbers stay verbatim digits")
    func pureDigitChineseVsTrueNumbers() throws {
        // 184184 ("爸爸") -> BS -> "爸ㄅㄚ" -> BS -> "爸ㄅ" -> BS -> "爸".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "184184")
            _ = bridge.insertGenerated(["爸爸"], ifBuffer: session.key2TextInput)
            #expect(session.markedText == "爸爸")

            bridge.press(.backspace)
            #expect(session.buffer == "18418")
            #expect(session.markedText == "爸ㄅㄚ")
            #expect(session.backspaceForcedDecodeRequest == nil, "protected digit buffer must not route to model")

            // Confirm at 18418 sends "爸ㄅㄚ", not "18418".
            let fieldConfirm = Field()
            let sConfirm = try makeSession()
            let bConfirm = KeyboardBridge(session: sConfirm, target: fieldConfirm)
            type(bConfirm, "184184")
            _ = bConfirm.insertGenerated(["爸爸"], ifBuffer: sConfirm.key2TextInput)
            bConfirm.press(.backspace)
            bConfirm.press(.enter)
            #expect(fieldConfirm.sent == "爸ㄅㄚ")

            bridge.press(.backspace)
            #expect(session.buffer == "1841")
            #expect(session.markedText == "爸ㄅ")
            bridge.press(.backspace)
            #expect(session.buffer == "184")
            #expect(session.markedText == "爸")
        }

        // True phone numbers, OTPs, and years never turn into Zhuyin on Backspace.
        for (digits, afterOne) in [("0912345678", "091234567"), ("123456", "12345"), ("2026", "202")] {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, digits)
            bridge.press(.backspace)
            #expect(session.markedText == afterOne, "digits \(digits): got \(session.markedText)")
            bridge.press(.enter)
            #expect(field.sent == afterOne, "digits confirm \(digits): got \(field.sent)")
        }
    }

    @Test("KX60: forced-prefix and unconstrained replies both verify pronunciation against remaining keys and keep Zhuyin on mismatch")
    func readingValidationOnBothReplyPaths() throws {
        // 1. ji3ul4 2026 ("我要2026") -> 7xBS -> ji3u ("我ㄧ"): "啊" (reading 8) must be rejected; "一" (reading u) accepted.
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "ji3ul4 2026")
            _ = bridge.insertGenerated(["我要2026"], ifBuffer: session.key2TextInput)
            for _ in 0..<7 { bridge.press(.backspace) }
            #expect(session.buffer == "ji3u")
            #expect(session.markedText == "我ㄧ")
            let req = try #require(session.backspaceForcedDecodeRequest)
            #expect(!bridge.applyBackspaceForcedDecode(["啊"], for: req))
            #expect(session.markedText == "我ㄧ")
            #expect(!bridge.insertGenerated(["我啊"], ifBuffer: session.key2TextInput))
            #expect(session.markedText == "我ㄧ")
            bridge.press(.enter)
            #expect(field.sent == "我ㄧ")
        }

        do {
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: Field())
            type(bridge, "ji3ul4 2026")
            _ = bridge.insertGenerated(["我要2026"], ifBuffer: session.key2TextInput)
            for _ in 0..<7 { bridge.press(.backspace) }
            let req = try #require(session.backspaceForcedDecodeRequest)
            #expect(bridge.applyBackspaceForcedDecode(["啊", "一"], for: req))
            #expect(session.markedText == "我一")
        }

        // 2. su3cl3 ("你好") -> BS -> su3cl ("你ㄏㄠ"): ["天", "好"] skips "天" and takes "好"; ["天"] alone stays "你ㄏㄠ".
        for useForced in [true, false] {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "su3cl3")
            _ = bridge.insertGenerated(["你好"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "你ㄏㄠ")
            if useForced {
                let req = try #require(session.backspaceForcedDecodeRequest)
                #expect(!bridge.applyBackspaceForcedDecode(["天"], for: req))
                #expect(session.markedText == "你ㄏㄠ")
                #expect(bridge.applyBackspaceForcedDecode(["天", "好"], for: req))
            } else {
                #expect(!bridge.insertGenerated(["你天"], ifBuffer: session.key2TextInput))
                #expect(session.markedText == "你ㄏㄠ")
                #expect(bridge.insertGenerated(["你天", "你好"], ifBuffer: session.key2TextInput))
            }
            #expect(session.markedText == "你好")
            bridge.press(.enter)
            #expect(field.sent == "你好")
        }
    }

    @Test("KX61: deleting a spare separator space keeps whole Chinese characters intact, preserves original spacing, and keeps mid-draft key boundaries aligned")
    func spareSpaceOriginalSpacingAndCaretDeletion() throws {
        // 1. su3cl3 + spare space -> BS deletes space only -> stays "你好", not "你ㄏㄠˇ".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "su3cl3 ")
            _ = bridge.insertGenerated(["你好"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.buffer == "su3cl3")
            #expect(session.markedText == "你好")
            bridge.press(.enter)
            #expect(field.sent == "你好")
        }

        // 2. ji3ul4 2026 ("我要2026") -> delete 2026 and spare space -> stays "我要", not "我ㄧㄠˋ".
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "ji3ul4 2026")
            _ = bridge.insertGenerated(["我要2026"], ifBuffer: session.key2TextInput)
            for _ in 0..<4 { bridge.press(.backspace) }
            #expect(session.buffer == "ji3ul4 ")
            #expect(session.markedText == "我要")
            bridge.press(.backspace)
            #expect(session.buffer == "ji3ul4")
            #expect(session.markedText == "我要")
            bridge.press(.enter)
            #expect(field.sent == "我要")
        }

        // 3. Tone-1 space contrast: gji + space ("說") -> BS deletes tone-1 space -> opens into "ㄕㄨㄛ".
        do {
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: Field())
            type(bridge, "ji3gji ")
            _ = bridge.insertGenerated(["我說"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.buffer == "ji3gji")
            #expect(session.markedText == "我ㄕㄨㄛ")
        }

        // 4. Original spacing preserved without inventing spaces (我要2026, 你202).
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "ji3ul4 2026 cl3")
            _ = bridge.insertGenerated(["我要2026好"], ifBuffer: session.key2TextInput)
            for _ in 0..<3 { bridge.press(.backspace) }
            #expect(session.markedText == "我要2026")
            bridge.press(.backspace)
            #expect(session.buffer == "ji3ul4 2026")
            #expect(session.markedText == "我要2026")
            bridge.press(.backspace)
            #expect(session.markedText == "我要202")
            bridge.press(.enter)
            #expect(field.sent == "我要202")
        }

        // 5. A grain deletion after Backspace removes matching keys, never leaving orphaned keys or touches.
        do {
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: Field())
            type(bridge, "su3cl3")
            _ = bridge.insertGenerated(["你好"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "你ㄏㄠ")
            let target = try #require(session.inlineDraft()?.target(at: 0))
            switch session.applyInlineEdit(target, .delete, staysWhole: false) {
            case .applied:
                #expect(session.buffer == "cl", "keys of deleted grain must be removed")
                #expect(session.draftTouches == nil, "touches of keys that are gone")
                #expect(!session.markedText.contains("你"))
            case .invalid, .stale:
                #expect(session.buffer == "su3cl")
                #expect(session.markedText == "你ㄏㄠ")
            }
        }

        // 6. Hand-picked character ("妳") stays intact when typing after it and backspacing back into the new tail.
        do {
            let field = Field()
            let session = try makeSession()
            let bridge = KeyboardBridge(session: session, target: field)
            type(bridge, "su3cl3")
            _ = bridge.insertGenerated(["你好"], ifBuffer: session.key2TextInput)
            let draft = try #require(session.inlineDraft())
            let target = try #require(draft.target(at: 0))
            guard case .applied = session.applyInlineEdit(target, .replace("妳"), staysWhole: true) else {
                Issue.record("expected inline replace to succeed")
                return
            }
            type(bridge, "ji3")
            _ = bridge.insertGenerated(["我"], ifBuffer: session.key2TextInput)
            bridge.press(.backspace)
            #expect(session.markedText == "妳好ㄨㄛ")
            bridge.press(.enter)
            #expect(field.sent == "妳好ㄨㄛ")
        }
    }

    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    @Test("KX62: fixed-seed random typing, Backspace, retyping, and late replies never expose raw keys for previously converted Chinese")
    func randomOperationsNeverExposeRawChineseKeys() throws {
        let fixtures: [(keys: String, text: String, allowedASCII: Set<String>)] = [
            (Self.longKeys, Self.longText, []),
            (Self.mixedKeys, Self.mixedText, ["netflix"]),
            ("su3cl3", "你好", []),
            ("su3cl3 ", "你好", []),
            ("184184", "爸爸", []),
            ("ji3ul4 2026", "我要2026", ["2026"]),
            ("su32026", "你2026", ["2026"]),
            ("ru0 wu0 wu0 fu4cp3cl3", "今天天氣很好", []),
            ("ji3gji su3cl3", "我說你好", []),
            ("rupwu9 5pk2tl chill vu810", "今天真惡超 chill 下班", ["chill"]),
        ]

        func hasForbiddenASCII(_ text: String, allowedASCII: Set<String>) -> Bool {
            let tokens = InlineDraftToken.tokens(of: text)
            for token in tokens where token.text.allSatisfy(\.isASCII) && token.text.contains(where: { $0.isLetter || $0.isNumber }) {
                let lower = token.text.lowercased()
                let isAllowedPrefix = allowedASCII.contains { $0.lowercased().hasPrefix(lower) }
                if !isAllowedPrefix { return true }
            }
            return false
        }

        var rng = SplitMix64(state: 0x20261222)
        for (idx, fixture) in fixtures.enumerated() {
            let session = try makeSession()
            let field = Field()
            let bridge = KeyboardBridge(session: session, target: field)
            let keyChars = Array(fixture.keys)

            // Type full sentence and seed model conversion.
            type(bridge, fixture.keys)
            _ = bridge.insertGenerated([fixture.text], ifBuffer: session.key2TextInput)
            #expect(session.markedText == fixture.text, "fixture \(idx) init")

            var pendingForced: [(req: SegmentForcedDecodeRequest, reply: [String])] = []
            var pendingStaleUnconstrained: [(keys: String, rev: Int, text: String)] = []

            for step in 0..<25 {
                let action = rng.int(in: 0..<10)
                if action < 5, session.buffer.count > 1 {
                    // Backspace (staying inside the previously-converted draft; empty-draft clear is tested separately)
                    let prevKeys = session.key2TextInput
                    let prevRev = session.draftRevision
                    pendingStaleUnconstrained.append((prevKeys, prevRev, "錯" + String(repeating: "誤", count: max(0, session.markedText.count - 1))))
                    bridge.press(.backspace)
                    if let req = session.backspaceForcedDecodeRequest {
                        let bogus = (step % 2 == 0) ? ["啊", "天"] : ["s", ""]
                        pendingForced.append((req, bogus))
                    }
                } else if action < 8, session.buffer.count < keyChars.count,
                          fixture.keys.hasPrefix(session.buffer) {
                    // Retype next original key
                    let nextChar = keyChars[session.buffer.count]
                    bridge.press(nextChar == " " ? .space : .char(nextChar))
                } else if !pendingForced.isEmpty {
                    // Deliver a late/stale or mismatched-reading forced reply
                    let item = pendingForced.removeFirst()
                    _ = bridge.applyBackspaceForcedDecode(item.reply, for: item.req)
                } else if !pendingStaleUnconstrained.isEmpty {
                    // Deliver a late stale unconstrained reply (old revision / old keys)
                    let stale = pendingStaleUnconstrained.removeFirst()
                    _ = bridge.insertGenerated([stale.text], ifBuffer: stale.keys, ifRevision: stale.rev)
                } else if !session.buffer.isEmpty, session.suppressesUnconstrainedPauseDecode {
                    // Deliver a wrong-reading / jumped-left unconstrained reply while backspace-locked
                    _ = bridge.insertGenerated(["錯" + String(repeating: "誤", count: max(0, session.markedText.count - 1))],
                                               ifBuffer: session.key2TextInput)
                }

                if !session.buffer.isEmpty {
                    #expect(!hasForbiddenASCII(session.markedText, allowedASCII: fixture.allowedASCII),
                            "fixture \(idx) step \(step) buf='\(session.buffer)' marked='\(session.markedText)'")
                    if let railFirst = session.currentDisplayCandidates.first {
                        #expect(!hasForbiddenASCII(railFirst, allowedASCII: fixture.allowedASCII),
                                "fixture \(idx) step \(step) rail='\(railFirst)'")
                    }
                }
            }

            // Confirm at the end of the random walk: sent text must equal markedText and contain no forbidden ASCII.
            if !session.buffer.isEmpty {
                let shown = session.markedText
                bridge.press(.enter)
                #expect(field.sent == shown, "fixture \(idx) confirm mismatch")
                #expect(!hasForbiddenASCII(field.sent, allowedASCII: fixture.allowedASCII),
                        "fixture \(idx) confirm raw keys='\(field.sent)'")
            }
        }
    }

    // MARK: - Third round: diverged retyping, caret deletion hand-over, refused deletions

    private struct Draft {
        let session: CompositionSession
        let bridge: KeyboardBridge
        let field: Field
        func back(_ count: Int = 1) { for _ in 0..<count { bridge.press(.backspace) } }
    }

    private func draft(_ keys: String, _ text: String, deleting count: Int = 0) throws -> Draft {
        let field = Field()
        let session = try makeSession()
        let made = Draft(session: session, bridge: KeyboardBridge(session: session, target: field), field: field)
        type(made.bridge, keys)
        _ = made.bridge.insertGenerated([text], ifBuffer: session.key2TextInput)
        try #require(session.markedText == text)
        made.back(count)
        return made
    }

    @Test("KX56: past 32 keys, different or extra keys after Backspace keep the converted left text, also after deleting them again")
    func longDivergedRetypeKeepsLeftText() throws {
        let kept = "我昨天去看電影又看到"
        for typed in ["93", "4s", "su3cl3"] {
            let d = try draft(Self.longKeys, Self.longText, deleting: 5)
            #expect(d.session.markedText == kept + "ㄋ")
            for key in typed {
                type(d.bridge, String(key))
                #expect(d.session.markedText.hasPrefix(kept), "\(typed): \(d.session.markedText)")
            }
            for _ in typed {
                d.back()
                #expect(d.session.markedText.hasPrefix(kept), "\(typed): \(d.session.markedText)")
            }
            #expect(d.session.markedText == kept + "ㄋ", "\(typed)")
            #expect(d.session.currentDisplayCandidates.first == kept + "ㄋ", "\(typed)")
            d.bridge.press(.enter)
            #expect(d.field.sent == kept + "ㄋ", "\(typed)")
        }
        // All five keys come back, then one key more than the original.
        let d = try draft(Self.longKeys, Self.longText, deleting: 5)
        type(d.bridge, String(Self.longKeys.suffix(5)) + "s")
        #expect(d.session.markedText.hasPrefix(Self.longText), "\(d.session.markedText)")
        #expect(d.session.currentDisplayCandidates.first?.hasPrefix(Self.longText) == true)
        d.back()
        #expect(d.session.markedText == Self.longText)
        d.back()
        #expect(d.session.markedText == "我昨天去看電影又看到那個ㄧ")
    }

    @Test("KX58: deleting keys that were typed differently, or past the original length, brings back what was shown before them")
    func divergedRetypeRestoresEarlierReading() throws {
        let cases: [(keys: String, text: String, deletes: Int, shown: String)] = [
            ("su32026", "你2026", 1, "你202"),
            ("su3cl3", "你好", 1, "你ㄏㄠ"),
            ("184184", "爸爸", 1, "爸ㄅㄚ"),
            (Self.mixedKeys, Self.mixedText, 1, "你說他們 netflix 是ㄅㄨ"),
            (Self.longKeys, Self.longText, 5, "我昨天去看電影又看到ㄋ"),
        ]
        for c in cases {
            for typed in ["93", "4s", "su3", "cl3", "2026", String(c.keys.suffix(c.deletes)) + "s"] {
                let d = try draft(c.keys, c.text, deleting: c.deletes)
                #expect(d.session.markedText == c.shown)
                type(d.bridge, typed)
                d.back(typed.count)
                #expect(d.session.buffer == String(c.keys.dropLast(c.deletes)))
                #expect(d.session.markedText == c.shown, "\(c.keys) + \(typed): \(d.session.markedText)")
                #expect(d.session.currentDisplayCandidates.first == c.shown, "\(c.keys) + \(typed)")
                d.bridge.press(.enter)
                #expect(d.field.sent == c.shown, "\(c.keys) + \(typed): \(d.field.sent)")
            }
        }
    }

    @Test("KX61: after a deletion in the middle, Backspace at the end opens the last character into Zhuyin and keeps keys and touches in step")
    func backspaceAfterMiddleDeletion() throws {
        for confirmAfter in [1, 2] {
            let d = try draft("su3cl3 ", "你好", deleting: 1)
            let target = try #require(d.session.inlineDraft()?.target(at: 0))
            guard case .applied = d.session.applyInlineEdit(target, .delete, staysWhole: false) else {
                Issue.record("a certain boundary must allow the deletion"); return
            }
            #expect(d.session.markedText == "好" && d.session.buffer == "cl3")
            #expect(d.session.draftTouches == nil, "touches of keys that are gone")
            for want in ["ㄏㄠ", "ㄏ"].prefix(confirmAfter) {
                d.back()
                #expect(d.session.markedText == want, "\(d.session.markedText)")
                #expect(d.session.currentDisplayCandidates.first == want)
                #expect(d.session.draftTouches == nil, "touches of keys that are gone")
            }
            #expect(d.session.buffer == String("cl".prefix(3 - confirmAfter)))
            d.bridge.press(.enter)
            #expect(d.field.sent == ["ㄏㄠ", "ㄏ"][confirmAfter - 1])
        }
        // The character left behind was already open: it stays Zhuyin.
        let open = try draft("su3cl3", "你好", deleting: 1)
        let target = try #require(open.session.inlineDraft()?.target(at: 0))
        guard case .applied = open.session.applyInlineEdit(target, .delete, staysWhole: false) else {
            Issue.record("expected the deletion to succeed"); return
        }
        open.back()
        #expect(open.session.markedText == "ㄏ", "\(open.session.markedText)")
    }

    @Test("KX61: a deletion inside a piece whose characters share keys is refused and changes nothing")
    func sharedPieceDeletionIsRefused() throws {
        let cases: [(keys: String, text: String, index: Int, shown: String, next: String)] = [
            ("ji3ul4 2026 cl3", "我要2026好", 0, "我要2026ㄏㄠ", "我要2026ㄏ"),
            ("su3cl3", "你好", 1, "你ㄏㄠ", "你ㄏ"),
            ("184184", "爸爸", 1, "爸ㄅㄚ", "爸ㄅ"),
            ("su3ccl3 ", "你好", 0, "你好", "你ㄏㄏㄠ"),
        ]
        for c in cases {
            let d = try draft(c.keys, c.text, deleting: 1), s = d.session
            #expect(s.markedText == c.shown, "\(s.markedText)")
            let keys = s.buffer, revision = s.draftRevision, list = s.candidates.map(\.text)
            let locked = s.suppressesUnconstrainedPauseDecode, request = s.backspaceForcedDecodeRequest
            try #require(locked)
            let target = try #require(s.inlineDraft()?.target(at: c.index))
            let result = s.applyInlineEdit(target, .delete, staysWhole: false)
            #expect(result == .invalid, "\(c.keys)")
            #expect(s.markedText == c.shown && s.buffer == keys, "\(c.keys): \(s.markedText) \(s.buffer)")
            #expect(s.draftRevision == revision && s.candidates.map(\.text) == list, "\(c.keys)")
            #expect(s.draftTouches == nil && !s.canUndoInlineEdit, "\(c.keys)")
            #expect(s.suppressesUnconstrainedPauseDecode, "\(c.keys): the left text stays protected")
            #expect(s.backspaceForcedDecodeRequest == request, "\(c.keys)")
            #expect(!d.bridge.insertGenerated(["天啊"], ifBuffer: keys, ifRevision: revision), "\(c.keys)")
            #expect(s.markedText == c.shown, "\(c.keys)")
            d.back()
            #expect(s.markedText == c.next && s.buffer == String(keys.dropLast()), "\(c.keys): \(s.markedText)")
        }
    }

    @Test("KX56: a whole-sentence reply that shows converted Chinese as raw keys again is refused; a converted one is taken")
    func rawReplyAfterDivergedRetypeIsRefused() throws {
        let kept = "我昨天去看電影又看到"
        let d = try draft(Self.longKeys, Self.longText, deleting: 5)
        type(d.bridge, "93")
        let shown = d.session.markedText
        #expect(!d.bridge.insertGenerated(["ji3yji6wu0 fm4d042u04u/3u.4 砍乃"], ifBuffer: d.session.buffer))
        #expect(d.session.markedText == shown)
        #expect(d.bridge.insertGenerated([kept + "乃"], ifBuffer: d.session.buffer))
        #expect(d.session.markedText == kept + "乃")
        // The new text owns the keys now.
        d.back()
        #expect(d.session.markedText.hasPrefix(kept) && d.session.markedText != kept + "乃", "\(d.session.markedText)")
    }

    @Test("KX61: a deletion removes exactly the keys of a grain with certain boundaries, and an undo keeps the open syllable", arguments: [true, false])
    func certainGrainDeletionRemovesItsKeys(undo: Bool) throws {
        let d = try draft("ji3su3cl3", "我你好", deleting: 1), s = d.session
        #expect(s.markedText == "我你ㄏㄠ")
        let target = try #require(s.inlineDraft()?.target(at: 1))
        guard case .applied = s.applyInlineEdit(target, .delete, staysWhole: false) else {
            Issue.record("a certain boundary must allow the deletion"); return
        }
        #expect(s.markedText == "我ㄏㄠ" && s.buffer == "ji3cl", "\(s.markedText) \(s.buffer)")
        #expect(s.draftTouches == nil, "touches of keys that are gone")
        if undo {
            _ = s.undoInlineEdit()
            #expect(s.markedText == "我你ㄏㄠ" && s.buffer == "ji3su3cl")
            d.back()
            #expect(s.markedText == "我你ㄏ", "\(s.markedText)")
            return
        }
        d.back()
        #expect(s.markedText == "我ㄏ", "\(s.markedText)")
    }

    @Test("KX62: fixed-seed walks with different keys and past the original length return to the same text for the same original keys")
    func randomDivergedWalksReturnToTheSameText() throws {
        let fixtures: [(keys: String, text: String)] = [
            (Self.longKeys, Self.longText), (Self.mixedKeys, Self.mixedText),
            ("su3cl3", "你好"), ("su3cl3 ", "你好"), ("184184", "爸爸"),
            ("ji3ul4 2026", "我要2026"), ("su32026", "你2026"),
            ("ru0 wu0 wu0 fu4cp3cl3", "今天天氣很好"), ("ji3gji su3cl3", "我說你好"),
            ("rupwu9 5pk2tl chill vu810", "今天真惡超 chill 下班"),
        ]
        let pool = Array("su3cl394 86x2")
        var rng = SplitMix64(state: 0x20261223)
        for (index, fixture) in fixtures.enumerated() {
            // What plain deletion shows for every start of the original keys.
            let plain = try draft(fixture.keys, fixture.text)
            var shown = [fixture.keys: fixture.text]
            while plain.session.buffer.count > 1 {
                plain.back()
                shown[plain.session.buffer] = plain.session.markedText
            }
            let d = try draft(fixture.keys, fixture.text), s = d.session
            var deleted = false
            for step in 0..<80 {
                if rng.int(in: 0..<10) < 5, s.buffer.count > 1 {
                    d.back()
                    deleted = true
                    if let want = shown[s.buffer] {
                        #expect(s.markedText == want, "fixture \(index) step \(step) '\(s.buffer)'")
                        #expect(s.currentDisplayCandidates.first == want, "fixture \(index) step \(step) rail")
                    }
                } else if s.buffer.count < fixture.keys.count + 6 {
                    let original = fixture.keys.hasPrefix(s.buffer) && s.buffer.count < fixture.keys.count && rng.int(in: 0..<2) == 0
                    let next = original ? Array(fixture.keys)[s.buffer.count] : pool[rng.int(in: 0..<pool.count)]
                    type(d.bridge, String(next))
                }
                if !deleted, PureDigitVerbatimGuard.isProtected(s.buffer) {
                    // Only typed forward, the keys became a number (`1841843`): KX59 shows it as typed.
                    #expect(s.markedText == s.buffer, "fixture \(index) step \(step)")
                } else if fixture.keys.hasPrefix(String(s.buffer.prefix(4))), s.buffer.count >= 4 {
                    #expect(!s.markedText.hasPrefix(String(fixture.keys.prefix(3))),
                            "fixture \(index) step \(step) '\(s.buffer)' shows \(s.markedText)")
                }
            }
            let last = s.markedText
            d.bridge.press(.enter)
            #expect(d.field.sent == last, "fixture \(index) confirm")
        }
    }

    @Test("KX57: a model text equal to an unfinished reading of the rule engine is a finished candidate (off: KX63)")
    func modelTextIsAFinishedCandidate() throws {
        let session = try makeSession()
        for key in "su3cl" { _ = session.handle(.char(key)) }
        let top = try #require(session.candidates.first)
        try #require(top.source == .partial)
        _ = session.insertGenerated([top.text], ifBuffer: session.key2TextInput)
        #expect(session.candidates.first?.text == top.text)
        #expect(session.candidates.first?.source == .generated)
    }
}
