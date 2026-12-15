import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 043 Behavior 9, 10, 12: the session side of Key2Text. No model and no helper here.

private func makeSession(_ keys: String, wholeSentence: Bool = false) throws -> CompositionSession {
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-043-\(UUID().uuidString)/user.json"))
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { false },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence }
    )
    for key in parseKeys(keys) { _ = session.handle(key) }
    return session
}

private final class ToggleFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private func makeToggleableSession(wholeSentence: Bool) throws -> (CompositionSession, ToggleFlag) {
    let flag = ToggleFlag(wholeSentence)
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-043-\(UUID().uuidString)/user.json"))
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { false },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { flag.value }
    )
    return (session, flag)
}

@Suite struct Key2TextSessionTests {
    // Spec 050 MB2: v0.1.0-beta ships Key2Text inside the app, so the switch defaults to on (was off in Spec 043).
    @Test("MB2: the Key2Text switch defaults to on; an explicit false stays off")
    func switchDefaultsOn() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(Key2TextSettings.isEnabled(in: defaults) == true)
        defaults.set(false, forKey: Key2TextSettings.enabledKey)
        #expect(Key2TextSettings.isEnabled(in: defaults) == false)
    }

    @Test("KX9: the Key2Text switch defaults to on (Spec 050) and round-trips through a preferences domain")
    func switchRoundTrip() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(Key2TextSettings.isEnabled(in: defaults) == true)
        Key2TextSettings.setEnabled(true, in: defaults)
        #expect(Key2TextSettings.isEnabled(in: defaults) == true)
        #expect(defaults.object(forKey: "typingExperimentalKey2Text") as? Bool == true)
        Key2TextSettings.setEnabled(false, in: defaults)
        #expect(Key2TextSettings.isEnabled(in: defaults) == false)
        // A wrong type means the default (on since v0.1.0-beta).
        defaults.set("yes", forKey: Key2TextSettings.enabledKey)
        #expect(Key2TextSettings.isEnabled(in: defaults) == true)
    }

    @Test("KX10: insertGenerated puts the text first as one generated segment over the buffer, infers .en for pure ASCII alnum and .zh otherwise, and Enter commits it")
    func insertsFirst() throws {
        let session = try makeSession("u{Space}b06d83y94", wholeSentence: true)
        let buffer = session.buffer
        let before = session.candidates.map(\.text)
        #expect(!before.contains("模型文字"))
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(session.insertGenerated("模型文字", ifBuffer: buffer))
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.candidates.first?.text == "模型文字")
        #expect(session.candidates.first?.source == .generated)
        #expect(session.candidates.first?.language == .zh)
        #expect(session.candidates.dropFirst().map(\.text) == before)
        #expect(session.markedText == "模型文字")
        #expect(session.segmentTexts == ["模型文字"])
        #expect(session.handle(.enter).commit == "模型文字")
        #expect(!session.hasGeneratedForCurrentBuffer)

        // Whole-sentence mode: pure ASCII alnum generated text is tagged .en; mixed text is .zh.
        let english = try makeSession("consuemr{Space}group", wholeSentence: true)
        #expect(english.insertGenerated("consumer group", ifBuffer: english.buffer))
        #expect(english.candidates.first?.language == .en)
        #expect(english.handle(.enter).commit == "consumer group")

        let mixed = try makeSession("consumer{Space}u{Space}b06d83y94", wholeSentence: true)
        #expect(mixed.insertGenerated("consumer 模型文字", ifBuffer: mixed.buffer))
        #expect(mixed.candidates.first?.language == .zh)
    }

    @Test("KX11: a text equal to another candidate moves that candidate instead of adding one")
    func promotesExisting() throws {
        let session = try makeSession("su3")
        let texts = session.candidates.map(\.text)
        try #require(texts.count >= 2)
        let second = texts[1]
        #expect(session.insertGenerated(second, ifBuffer: session.buffer))
        #expect(session.candidates.map(\.text) == [second, texts[0]] + texts.dropFirst(2))
        #expect(!session.candidates.contains { $0.source == .generated })
    }

    @Test("KX12: shouldConvert is true for Chinese, English, and mixed non-empty buffers (whole-sentence mode removes English bypass), and false when empty")
    func policy() throws {
        let chinese = try makeSession("u{Space}b06d83y94")
        #expect(chinese.candidates.first?.language == .zh)
        #expect(Key2TextPolicy.shouldConvert(chinese))
        let english = try makeSession("consumer")
        #expect(english.candidates.first?.language == .en)
        #expect(Key2TextPolicy.shouldConvert(english))
        let mixed = try makeSession("consumer{Space}group{Space}u{Space}b06", wholeSentence: true)
        #expect(Key2TextPolicy.shouldConvert(mixed))
        #expect(!Key2TextPolicy.shouldConvert(try makeSession("")))
    }

    @Test("KX14: a changed buffer, selecting or a segment cursor leaves the candidates alone (positive control: same buffer inserts)")
    func guards() throws {
        let changed = try makeSession("u{Space}b06d83y94")
        let old = changed.buffer
        _ = changed.handle(.char("2"))
        let afterKey = changed.candidates
        #expect(!changed.insertGenerated("模型文字", ifBuffer: old))
        #expect(changed.candidates == afterKey)

        let selecting = try makeSession("u{Space}b06d83y94{Down}")
        #expect(selecting.isSelecting)
        #expect(!selecting.insertGenerated("模型文字", ifBuffer: selecting.buffer))
        #expect(!Key2TextPolicy.shouldConvert(selecting))

        let cursor = try makeSession("u{Space}b06d83y94{Left}")
        #expect(cursor.segmentCursor != nil)
        #expect(!cursor.insertGenerated("模型文字", ifBuffer: cursor.buffer))
        #expect(!Key2TextPolicy.shouldConvert(cursor))

        let control = try makeSession("u{Space}b06d83y94")
        #expect(control.insertGenerated("模型文字", ifBuffer: control.buffer))
    }

    @Test("KX15: an empty text or the current first text returns false and changes nothing")
    func noOps() throws {
        let session = try makeSession("su3", wholeSentence: true)
        let before = session.candidates
        #expect(!session.insertGenerated("", ifBuffer: session.buffer))
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(!session.insertGenerated(before[0].text, ifBuffer: session.buffer))
        #expect(session.candidates == before)
        #expect(session.hasGeneratedForCurrentBuffer)
    }

    @Test("KX39: whole-sentence Space appends to buffer without committing (unless selecting), passes through when empty, and preserves rule-engine commit when off")
    func wholeSentenceSpace() throws {
        let empty = try makeSession("", wholeSentence: true)
        #expect(empty.handle(.space) == Response(consumed: false, commit: nil))

        let session = try makeSession("", wholeSentence: true)
        for key in parseKeys("consumer{Space}group{Space}u{Space}") {
            let response = session.handle(key)
            #expect(response.consumed)
            #expect(response.commit == nil)
        }
        #expect(session.buffer == "consumer group u ")

        // Selecting + Space commits the selected candidate.
        let selecting = try makeSession("su3{Down}", wholeSentence: true)
        #expect(selecting.isSelecting)
        let chosen = selecting.markedText
        let selectCommit = selecting.handle(.space)
        #expect(selectCommit == Response(consumed: true, commit: chosen))
        #expect(selecting.buffer.isEmpty)

        // Positive control: switch off preserves rule-engine Space commit after English.
        let off = try makeSession("consumer", wholeSentence: false)
        #expect(off.handle(.space) == Response(consumed: true, commit: "consumer "))
    }

    @Test("KX40: whole-sentence mode disables 24-key auto-commit and commits before appending the 159th key (positive control: switch off auto-commits past 24)")
    func wholeSentenceLengthCap() throws {
        let session = try makeSession("", wholeSentence: true)
        let chunk = Array(repeating: "su3", count: 52).joined() + "su" // 158 keys
        try #require(chunk.utf8.count == CompositionSession.wholeSentenceMaxKeys)
        for c in chunk {
            let r = session.handle(.char(c))
            #expect(r.consumed)
            #expect(r.commit == nil)
        }
        #expect(session.buffer.utf8.count == 158)

        // Key 159 (.char): commits current composition first, then starts fresh buffer with key 159.
        let overflowChar = session.handle(.char("3"))
        #expect(overflowChar.consumed)
        let committed = try #require(overflowChar.commit)
        #expect(!committed.isEmpty)
        #expect(!committed.contains("su3su3"))
        #expect(session.buffer == "3")

        // Key 159 (.space): commits current composition + space and leaves buffer empty.
        let spaceCap = try makeSession("", wholeSentence: true)
        for c in chunk { #expect(spaceCap.handle(.char(c)).commit == nil) }
        let overflowSpace = spaceCap.handle(.space)
        #expect(overflowSpace.consumed)
        let spaceCommitted = try #require(overflowSpace.commit)
        #expect(spaceCommitted.hasSuffix(" "))
        #expect(!spaceCommitted.contains("su3su3"))
        #expect(spaceCap.buffer.isEmpty)

        // Positive control: switch off still auto-commits above 24 keys.
        let off = try makeSession("", wholeSentence: false)
        var autoCommitted = false
        for c in Array(repeating: "su3", count: 10).joined() {
            if off.handle(.char(c)).commit != nil { autoCommitted = true }
        }
        #expect(autoCommitted)
    }

    @Test("KX41: typing past 32 keys keeps lastGenerated.text as prefix plus decoded tail instead of raw Decoder literal keys")
    func wholeSentenceLongPreviewAnchor() throws {
        // 1. CJK anchor + >32 keys: tone-1 space between CJK does not inject ASCII space, while
        //    CJK anchor + Space + English word preserves the ASCII space ("模型前段 group").
        let session = try makeSession("", wholeSentence: true)
        let prefixKeys = Array(repeating: "su3", count: 10).joined() // 30 keys
        for c in prefixKeys { _ = session.handle(.char(c)) }
        #expect(session.insertGenerated("這是模型前段結果", ifBuffer: session.buffer))
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.markedText == "這是模型前段結果")
        for key in parseKeys("{Space}su3cl3") { _ = session.handle(key) } // 37 keys > 32
        #expect(session.buffer.utf8.count == 37)
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(session.markedText == "這是模型前段結果你好")

        let cjkThenEn = try makeSession("", wholeSentence: true)
        for c in prefixKeys { _ = cjkThenEn.handle(.char(c)) } // 30 keys
        #expect(cjkThenEn.insertGenerated("模型前段", ifBuffer: cjkThenEn.buffer))
        for key in parseKeys("{Space}group") { _ = cjkThenEn.handle(key) } // 36 keys > 32
        #expect(cjkThenEn.markedText == "模型前段 group")

        // CJK anchor > 32 keys followed by ONLY Space must NOT append a trailing ASCII space.
        let cjkSpaceOnly = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 11).joined() { _ = cjkSpaceOnly.handle(.char(c)) } // 33 keys
        #expect(cjkSpaceOnly.insertGenerated("中文前段", ifBuffer: cjkSpaceOnly.buffer))
        _ = cjkSpaceOnly.handle(.space) // 34 keys, restText empty
        #expect(cjkSpaceOnly.markedText == "中文前段")

        // 2. Trailing-space anchor ("...consumer " -> model trimmed to "...consumer"): typing "group"
        //    must keep the space -> "...consumer group", NOT "...consumergroup".
        let trailingSpace = try makeSession("", wholeSentence: true)
        for key in parseKeys(Array(repeating: "su3", count: 8).joined() + "consumer{Space}") { // 33 keys
            _ = trailingSpace.handle(key)
        }
        #expect(trailingSpace.buffer.utf8.count == 33)
        #expect(trailingSpace.insertGenerated("前段 consumer", ifBuffer: trailingSpace.buffer))
        for c in "group" { _ = trailingSpace.handle(.char(c)) } // 38 keys
        #expect(trailingSpace.markedText == "前段 consumer group")

        // 3. Anchor without trailing space ("...consumer"):
        //    - Space alone keeps trailing space ("...consumer ")
        //    - Space + "group" -> "...consumer group"
        //    - Space + Zhuyin ("su3") -> "...consumer 你" (tests anchorEndsASCII when restStartsASCII == false)
        //    - Direct Zhuyin ("su3", no Space) -> "...consumer你" (tests hadSpace guard)
        let spaceAfter = try makeSession("", wholeSentence: true)
        for key in parseKeys(Array(repeating: "su3", count: 8).joined() + "consumer") { // 32 keys
            _ = spaceAfter.handle(key)
        }
        #expect(spaceAfter.insertGenerated("前段 consumer", ifBuffer: spaceAfter.buffer))
        _ = spaceAfter.handle(.space) // 33 keys: only space after anchor
        #expect(spaceAfter.markedText == "前段 consumer ")
        for c in "group" { _ = spaceAfter.handle(.char(c)) } // 38 keys
        #expect(spaceAfter.markedText == "前段 consumer group")

        let asciiSpaceZh = try makeSession("", wholeSentence: true)
        for key in parseKeys(Array(repeating: "su3", count: 8).joined() + "consumer") { // 32 keys
            _ = asciiSpaceZh.handle(key)
        }
        #expect(asciiSpaceZh.insertGenerated("前段 consumer", ifBuffer: asciiSpaceZh.buffer))
        for key in parseKeys("{Space}su3") { _ = asciiSpaceZh.handle(key) } // 36 keys
        #expect(asciiSpaceZh.markedText == "前段 consumer 你")

        let asciiDirectZh = try makeSession("", wholeSentence: true)
        for key in parseKeys(Array(repeating: "su3", count: 8).joined() + "consumer") { // 32 keys
            _ = asciiDirectZh.handle(key)
        }
        #expect(asciiDirectZh.insertGenerated("前段 consumer", ifBuffer: asciiDirectZh.buffer))
        for c in "su3" { _ = asciiDirectZh.handle(.char(c)) } // 35 keys, no Space
        #expect(asciiDirectZh.markedText == "前段 consumer你")

        // 4. At <= 32 keys, growing past an anchor falls back to the rule engine so mid-syllable
        //    pauses ("su" -> "你", then "3") compose cleanly instead of producing "你3".
        let midSyllable = try makeSession("su", wholeSentence: true)
        #expect(midSyllable.insertGenerated("你", ifBuffer: "su"))
        _ = midSyllable.handle(.char("3"))
        #expect(midSyllable.markedText == "你")

        // 5. Boundary at 32 vs 33 keys: at 32 keys rule engine provides candidates (>1 for "su3"*10+"cl"),
        //    whereas at 33 keys anchor takes over cleanly.
        let exact32 = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 10).joined() { _ = exact32.handle(.char(c)) } // 30
        #expect(exact32.insertGenerated("錨點", ifBuffer: exact32.buffer))
        for c in "cl" { _ = exact32.handle(.char(c)) } // 32 keys (<= 32): rule engine decodes
        #expect(!exact32.markedText.hasPrefix("錨點"))
        _ = exact32.handle(.char("3")) // 33 keys (> 32): anchor activates
        #expect(exact32.markedText == "錨點好")

        // 6. deepen() positive control: a messy buffer that deepens without model result must NOT deepen
        //    once insertGenerated marks hasGeneratedForCurrentBuffer == true.
        let deepControl = try makeSession("ao6vu;3q2lr3", wholeSentence: true)
        #expect(deepControl.deepen(), "positive control: deepens without model result")
        let deepProtected = try makeSession("ao6vu;3q2lr3", wholeSentence: true)
        #expect(deepProtected.insertGenerated("模型保護結果", ifBuffer: deepProtected.buffer))
        #expect(!deepProtected.deepen())
        #expect(deepProtected.markedText == "模型保護結果")
    }

    @Test("KX43: fail-open above 32 keys without lastGenerated decodes in <=32-key chunks instead of dumping raw Zhuyin keys")
    func wholeSentenceFailOpenAbove32() throws {
        // 0. Exact 32-key boundary uses normal decoder (multiple candidates), while 33 keys enters
        //    the single-candidate chunked fallback (kills `>` -> `>=`).
        let exact32 = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 10).joined() + "su" { _ = exact32.handle(.char(c)) }
        #expect(exact32.buffer.utf8.count == 32)
        #expect(exact32.candidates.count > 1)
        _ = exact32.handle(.char("3"))
        #expect(exact32.buffer.utf8.count == 33)
        #expect(exact32.candidates.count == 1)
        #expect(exact32.markedText == String(repeating: "你", count: 11))

        // 1. Pure Zhuyin > 32 keys across ALL FIVE boundary splitters (Space tone 1, 3, 4, 6, 7),
        //    all using 3-key syllables so byte 32 lands mid-syllable and removing ANY boundary fails.
        let session = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 12).joined() { _ = session.handle(.char(c)) } // 36 keys (tone 3)
        #expect(session.buffer.utf8.count == 36)
        #expect(session.markedText == String(repeating: "你", count: 12))
        for c in "cl3" { _ = session.handle(.char(c)) } // 39 keys (tests chunkCache never caches final chunk)
        #expect(session.markedText == String(repeating: "你", count: 12) + "好")
        #expect(session.handle(.enter).commit == String(repeating: "你", count: 12) + "好")

        let tone1 = try makeSession("", wholeSentence: true)
        for key in parseKeys(Array(repeating: "ej{Space}", count: 12).joined()) { _ = tone1.handle(key) } // 36 keys (tone 1 space)
        #expect(tone1.markedText == String(repeating: "家", count: 12))

        let tone4 = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "ji4", count: 12).joined() { _ = tone4.handle(.char(c)) } // 36 keys (tone 4, 3 keys/syllable)
        #expect(tone4.markedText == String(repeating: "喔", count: 12))

        let tone6 = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "x96", count: 12).joined() { _ = tone6.handle(.char(c)) } // 36 keys (tone 6)
        #expect(tone6.markedText == String(repeating: "來", count: 12))

        let tone7 = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "2k7", count: 12).joined() { _ = tone7.handle(.char(c)) } // 36 keys (tone 7)
        #expect(tone7.markedText == String(repeating: "的", count: 12))

        // Backspace across cached chunk boundary and retype different syllables (kills stale chunkCache).
        let backspaced = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 24).joined() { _ = backspaced.handle(.char(c)) } // 72 keys
        for _ in 0..<51 { _ = backspaced.handle(.backspace) } // 21 keys ("su3" * 7)
        for c in Array(repeating: "cl3", count: 14).joined() { _ = backspaced.handle(.char(c)) } // 63 keys
        #expect(backspaced.markedText == String(repeating: "你", count: 7) + String(repeating: "好", count: 14))

        // 2. Mixed English + Zhuyin > 32 keys failing open on punctuation AND zh->en boundary
        //    without typed space (inserts single space only on language flip).
        let mixed = try makeSession("", wholeSentence: true)
        for key in parseKeys("consumer{Space}group{Space}" + Array(repeating: "su3", count: 8).joined()) {
            _ = mixed.handle(key)
        }
        #expect(mixed.buffer.utf8.count == 39)
        let punctCommit = try #require(mixed.handle(.punctuation(",")).commit)
        #expect(punctCommit == "consumer group " + String(repeating: "你", count: 8) + ",")

        let zhThenEn = try makeSession("", wholeSentence: true)
        for c in Array(repeating: "su3", count: 10).joined() + "consumer" { _ = zhThenEn.handle(.char(c)) } // 38 keys
        #expect(zhThenEn.markedText == String(repeating: "你", count: 10) + " consumer")

        // 3. Uninterrupted > 32-key literal runs (no space or Zhuyin tone key in first 32 keys)
        //    stay verbatim up to the next space or end, and ASCII with digit '3' stays unsplit
        //    because language does not flip (.en -> .en).
        for raw in [
            String(repeating: "a", count: 40),
            String(repeating: "a", count: 20) + "3" + String(repeating: "a", count: 19),
            "//github.com/unknowntpo/taipo-example",
            "abcdefghijklmnopqrstuvwxyzabcdefghsu3cl3",
            String(repeating: "a", count: 36) + "j3",
        ] {
            let s = try makeSession("", wholeSentence: true)
            for c in raw { _ = s.handle(.char(c)) }
            #expect(s.buffer == raw)
            #expect(s.handle(.enter).commit == raw)
        }
        // Long URL followed by Space + Zhuyin keeps URL verbatim and still decodes Zhuyin after Space.
        let urlThenZh = try makeSession("", wholeSentence: true)
        let url = "//github.com/unknowntpo/taipo-example"
        for c in url { _ = urlThenZh.handle(.char(c)) }
        _ = urlThenZh.handle(.space)
        for c in "su3cl3" { _ = urlThenZh.handle(.char(c)) }
        #expect(urlThenZh.handle(.enter).commit == url + " 你好")

        // 4. All-spaces chunk between English and Zhuyin does not drop spaces or crash.
        let spaced = try makeSession("", wholeSentence: true)
        for key in parseKeys("consumer" + String(repeating: "{Space}", count: 28) + "su3") {
            _ = spaced.handle(key)
        }
        #expect(spaced.buffer.utf8.count == 39)
        let spacedCommit = try #require(spaced.handle(.enter).commit)
        #expect(spacedCommit.contains("consumer "))
        #expect(spacedCommit.hasSuffix("你"))
    }

    @Test("KX44: Backspace past lastGenerated.buffer or turning the switch off clears lastGenerated")
    func clearAnchorOnBackspaceAndSwitchOff() throws {
        let (session, enabled) = try makeToggleableSession(wholeSentence: true)
        for c in "su3cl3" { _ = session.handle(.char(c)) }
        #expect(session.insertGenerated("模型結果", ifBuffer: "su3cl3"))
        #expect(session.hasGeneratedForCurrentBuffer)

        for c in "su3" { _ = session.handle(.char(c)) }
        #expect(!session.hasGeneratedForCurrentBuffer)

        // Backspace back to exact anchor buffer restores anchor.
        for _ in 0..<3 { _ = session.handle(.backspace) }
        #expect(session.buffer == "su3cl3")
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.markedText == "模型結果")

        // One more Backspace goes shorter than anchor -> clears lastGenerated.
        _ = session.handle(.backspace)
        #expect(session.buffer == "su3cl")
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(!session.markedText.contains("模型結果"))

        // Switch off (FK6): hasGeneratedForCurrentBuffer is false IMMEDIATELY (before next key),
        // and refresh clears lastGenerated so backspacing back & re-enabling never resurrects it.
        _ = session.handle(.char("3"))
        #expect(session.insertGenerated("模型結果", ifBuffer: "su3cl3"))
        #expect(session.hasGeneratedForCurrentBuffer)
        enabled.value = false
        #expect(!session.hasGeneratedForCurrentBuffer)
        _ = session.handle(.char("s"))
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(!session.markedText.contains("模型結果"))
        _ = session.handle(.backspace)
        #expect(session.buffer == "su3cl3")
        #expect(!session.hasGeneratedForCurrentBuffer)
        enabled.value = true
        #expect(!session.hasGeneratedForCurrentBuffer)
        #expect(!session.markedText.contains("模型結果"))

        // Locking a segment also clears lastGenerated.
        let locked = try makeSession("w8{Space}y94ej/{Space}m06n041j4", wholeSentence: true)
        let first = locked.candidates[0].text
        #expect(!locked.insertGenerated(first, ifBuffer: locked.buffer))
        #expect(locked.hasGeneratedForCurrentBuffer)
        for key in parseKeys("{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}") {
            _ = locked.handle(key)
        }
        try #require(!locked.lockedSegments.isEmpty)
        #expect(!locked.hasGeneratedForCurrentBuffer)

        // FK6 with > 32-key buffer: turning switch off mid-composition and typing another key must
        // NOT dump raw Zhuyin keys into the marked text or Space commit.
        let (longOff, longFlag) = try makeToggleableSession(wholeSentence: true)
        for key in parseKeys("consumer{Space}group{Space}" + Array(repeating: "su3", count: 8).joined()) {
            _ = longOff.handle(key)
        }
        #expect(longOff.buffer.utf8.count == 39)
        longFlag.value = false
        _ = longOff.handle(.char("s"))
        #expect(!longOff.markedText.contains("su3su3"))
        #expect(longOff.markedText.contains("你"))
        let spaceCommit = try #require(longOff.handle(.space).commit)
        #expect(!spaceCommit.contains("su3su3"))
        #expect(spaceCommit.contains("你"))

        // FK6/FK7 controls:
        // 1. When Key2Text was NEVER enabled, > 32-key rule-engine input stays 100% identical to
        //    origin/main (including when a tone key '3' sits inside the first 32 keys).
        let toneInsideLiteral = "internationalizationsu3andlocalizationabcdefg"
        for literalCase in [
            "//github.com/unknowntpo/taipo-example",
            "internationalizationandlocalizationsu3",
            toneInsideLiteral,
        ] {
            let neverOn = try makeSession("", wholeSentence: false)
            for c in literalCase { _ = neverOn.handle(.char(c)) }
            #expect(neverOn.markedText == literalCase)
            #expect(neverOn.handle(.enter).commit == literalCase)
        }

        // 2. Enabled -> commit OR Backspace to empty (clears wholeSentenceKeyFlags) ->
        //    disabled -> next composition must run 100% pure rule engine (not stale decodeChunked).
        let (reused, reusedFlag) = try makeToggleableSession(wholeSentence: true)
        for c in "su3" { _ = reused.handle(.char(c)) }
        _ = reused.handle(.enter)
        reusedFlag.value = false
        for c in toneInsideLiteral { _ = reused.handle(.char(c)) }
        #expect(reused.markedText == toneInsideLiteral)
        #expect(reused.handle(.enter).commit == toneInsideLiteral)

        let (bsEmpty, bsFlag) = try makeToggleableSession(wholeSentence: true)
        for c in "su3" { _ = bsEmpty.handle(.char(c)) }
        for _ in 0..<3 { _ = bsEmpty.handle(.backspace) }
        #expect(bsEmpty.buffer.isEmpty)
        bsFlag.value = false
        for c in toneInsideLiteral { _ = bsEmpty.handle(.char(c)) }
        #expect(bsEmpty.markedText == toneInsideLiteral)
        #expect(bsEmpty.handle(.enter).commit == toneInsideLiteral)

        // Partial Backspace pops the deleted keys' flags (6 -> 3), so later autoCommit of "你" (3)
        // removes all remaining true flags instead of leaving stale whole-sentence state.
        let (bsPartial, bsPartialFlag) = try makeToggleableSession(wholeSentence: true)
        for c in "su3cl3" { _ = bsPartial.handle(.char(c)) }
        for _ in 0..<3 { _ = bsPartial.handle(.backspace) }
        bsPartialFlag.value = false
        var bsPartialCommits = ""
        for c in toneInsideLiteral { bsPartialCommits += bsPartial.handle(.char(c)).commit ?? "" }
        #expect(bsPartialCommits == "你")
        #expect(bsPartial.markedText == toneInsideLiteral)
        #expect(bsPartial.handle(.enter).commit == toneInsideLiteral)

        // Never-enabled Backspace keeps wholeSentenceKeyFlags all false.
        let neverOnBs = try makeSession("", wholeSentence: false)
        _ = neverOnBs.handle(.char("i"))
        _ = neverOnBs.handle(.char("x"))
        _ = neverOnBs.handle(.backspace)
        for c in toneInsideLiteral.dropFirst() { _ = neverOnBs.handle(.char(c)) }
        #expect(neverOnBs.markedText == toneInsideLiteral)
        #expect(neverOnBs.handle(.enter).commit == toneInsideLiteral)

        // Off -> On -> Backspace -> Off: removing the sole whole-sentence key leaves only
        // keys typed while off, so the remaining > 32-key literal must stay verbatim.
        let (offOnBsOff, offOnBsOffFlag) = try makeToggleableSession(wholeSentence: false)
        _ = offOnBsOff.handle(.char("i"))
        offOnBsOffFlag.value = true
        _ = offOnBsOff.handle(.char("n"))
        _ = offOnBsOff.handle(.backspace)
        offOnBsOffFlag.value = false
        for c in toneInsideLiteral.dropFirst() { _ = offOnBsOff.handle(.char(c)) }
        #expect(offOnBsOff.markedText == toneInsideLiteral)
        #expect(offOnBsOff.handle(.enter).commit == toneInsideLiteral)

        // Off (> 32 keys, all flags false) -> On -> Backspace (no key typed while on):
        // refresh() still honors live `wholeSentence == true` (kills removing `wholeSentence ||`).
        let (offThenOnBs, offThenOnBsFlag) = try makeToggleableSession(wholeSentence: false)
        for c in toneInsideLiteral + "x" { _ = offThenOnBs.handle(.char(c)) }
        #expect(offThenOnBs.markedText == toneInsideLiteral + "x")
        offThenOnBsFlag.value = true
        _ = offThenOnBs.handle(.backspace)
        #expect(offThenOnBs.buffer == toneInsideLiteral)
        #expect(offThenOnBs.markedText != toneInsideLiteral)

        // On (36 keys) -> Off -> Backspace (35 keys left, still > 32): Backspace removes only the
        // deleted key's flag and does NOT wipe remaining whole-sentence protection.
        let (onOffBs, onOffBsFlag) = try makeToggleableSession(wholeSentence: true)
        for c in Array(repeating: "su3", count: 12).joined() { _ = onOffBs.handle(.char(c)) } // 36 keys
        onOffBsFlag.value = false
        _ = onOffBs.handle(.backspace) // 35 keys
        #expect(onOffBs.buffer.utf8.count == 35)
        #expect(onOffBs.markedText == String(repeating: "你", count: 11) + "su")
        #expect(onOffBs.handle(.enter).commit == String(repeating: "你", count: 11) + "su")

        // Enabled -> "su3" -> disabled -> long literal triggers 24-key autoCommit of "你", which
        // drops all 3 true flags so the remaining > 32-key literal stays verbatim.
        let (autoReset, autoFlag) = try makeToggleableSession(wholeSentence: true)
        for c in "su3" { _ = autoReset.handle(.char(c)) }
        autoFlag.value = false
        var autoCommits = ""
        for c in toneInsideLiteral { autoCommits += autoReset.handle(.char(c)).commit ?? "" }
        #expect(autoCommits == "你")
        #expect(autoReset.markedText == toneInsideLiteral)
        #expect(autoReset.handle(.enter).commit == toneInsideLiteral)

        // Partial autoCommit: locked segment + 42-key whole-sentence tail -> disabled -> next key
        // auto-commits ONLY the locked segment (6 keys), leaving 42 whole-sentence keys that must
        // STILL decode in chunks instead of dumping raw Zhuyin keys.
        let (partialAuto, partialFlag) = try makeToggleableSession(wholeSentence: true)
        for key in parseKeys("su3cl3{Left}{Down}2{Right}" + Array(repeating: "su3cl3", count: 7).joined()) {
            _ = partialAuto.handle(key)
        }
        try #require(!partialAuto.lockedSegments.isEmpty)
        try #require(partialAuto.buffer.utf8.count == 48)
        partialFlag.value = false
        let partialCommit = partialAuto.handle(.char("s")).commit
        #expect(partialCommit != nil)
        #expect(partialAuto.markedText == String(repeating: "你好", count: 7) + "s")
        #expect(partialAuto.handle(.enter).commit == String(repeating: "你好", count: 7) + "s")

        // 3. Only .char keys (NO Space) handled while whole-sentence mode was enabled ->
        //    wholeSentenceKeyFlags records true so turning switch off mid-buffer does not dump raw keys.
        let (charOnly, charFlag) = try makeToggleableSession(wholeSentence: true)
        for c in Array(repeating: "su3", count: 12).joined() { _ = charOnly.handle(.char(c)) } // 36 keys, no Space
        charFlag.value = false
        _ = charOnly.handle(.char("s"))
        #expect(charOnly.markedText == String(repeating: "你", count: 12) + "s")
        #expect(charOnly.handle(.enter).commit == String(repeating: "你", count: 12) + "s")

        // 4. Only Space was handled while whole-sentence mode was enabled -> wholeSentenceKeyFlags
        //    records true at index 6, so even after autoCommit of the 6-key locked segment
        //    the remaining whole-sentence space keeps contains(true) and decodes > 32 keys.
        let (spaceOnly, spaceFlag) = try makeToggleableSession(wholeSentence: false)
        for key in parseKeys("su3cl3{Left}{Down}2{Right}") { _ = spaceOnly.handle(key) }
        try #require(!spaceOnly.lockedSegments.isEmpty)
        spaceFlag.value = true
        _ = spaceOnly.handle(.space)
        spaceFlag.value = false
        var spaceCommits = ""
        for c in String(repeating: "a", count: 20) + Array(repeating: "su3", count: 5).joined() {
            spaceCommits += spaceOnly.handle(.char(c)).commit ?? ""
        }
        #expect(!spaceCommits.isEmpty)
        #expect(spaceOnly.buffer.utf8.count == 36)
        #expect(spaceOnly.markedText != spaceOnly.buffer)
        #expect(spaceOnly.markedText.hasSuffix("你你"))

        // 5. Never-enabled tone-1 Space records false (not true), so > 32-key rule-engine input
        //    starting with a tone-1 Space stays verbatim (kills line 228 wholeSentence -> true).
        let offTone1 = try makeSession("", wholeSentence: false)
        for key in parseKeys("w8{Space}" + String(repeating: "q", count: 30)) {
            _ = offTone1.handle(key)
        }
        #expect(offTone1.buffer.utf8.count == 33)
        #expect(offTone1.markedText == offTone1.buffer)

        // 6. First flag false, later flags true: off 'x' -> on "su3"*12 -> off 's' still uses
        //    chunked decode (kills `wholeSentenceKeyFlags.contains(true)` -> `.first == true`).
        let (laterTrue, laterTrueFlag) = try makeToggleableSession(wholeSentence: false)
        _ = laterTrue.handle(.char("x"))
        laterTrueFlag.value = true
        for c in Array(repeating: "su3", count: 12).joined() { _ = laterTrue.handle(.char(c)) }
        laterTrueFlag.value = false
        _ = laterTrue.handle(.char("s"))
        #expect(laterTrue.candidates.first?.source == .partial)
        #expect(!laterTrue.markedText.contains("su3su3"))
    }

    @Test("KX46: whole-sentence mode disables direct digit selection after English unless selecting (positive controls: selecting or switch off)")
    func wholeSentenceDigitGuard() throws {
        let on = try makeSession("consumer", wholeSentence: true)
        let digitResponse = on.handle(.char("1"))
        #expect(digitResponse == Response(consumed: true, commit: nil))
        #expect(on.buffer == "consumer1")

        // Positive control 1: with isSelecting == true, digit selects even in whole-sentence mode.
        let selecting = try makeSession("consumer{Down}", wholeSentence: true)
        #expect(selecting.isSelecting)
        #expect(selecting.handle(.char("1")).commit != nil)

        // Positive control 2: switch off preserves Spec 017 direct digit selection after English.
        let off = try makeSession("consumer", wholeSentence: false)
        #expect(off.handle(.char("1")).commit != nil)
    }
}

@Test("KX30: with a locked segment and the cursor back at the end, insertGenerated changes nothing")
func key2textLockedSegment() throws {
    // Spec 036 情境 A: lock 她在 as the first segment, then move the cursor back to the end.
    let session = try makeSession("w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}")
    try #require(!session.lockedSegments.isEmpty)
    try #require(session.segmentCursor == nil)
    let before = session.candidates
    #expect(!session.insertGenerated("模型文字", ifBuffer: session.buffer))
    #expect(session.candidates == before)
    #expect(!Key2TextPolicy.shouldConvert(session))
}

@Suite struct Key2TextBeamSessionTests {
    @Test("KB8: multi-candidate insertGenerated places up to 4 deduplicated rows at #1-#K, reuses matching rule-engine rows, and allows selecting #1-#4")
    func multiCandidateInsertAndSelect() throws {
        let session = try makeSession("su3", wholeSentence: true)
        let ruleBefore = session.candidates
        try #require(ruleBefore.count >= 2)
        let existingSecond = ruleBefore[1]

        // Incoming includes duplicate, empty string, existing rule candidate, and a 5th overflow entry.
        let inserted = session.insertGenerated(
            ["模型候選一", "", existingSecond.text, "模型候選一", "模型候選三", "模型候選四", "模型候選五"],
            ifBuffer: session.buffer
        )
        #expect(inserted)
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.markedText == "模型候選一")
        #expect(session.candidates.prefix(4).map(\.text) == ["模型候選一", existingSecond.text, "模型候選三", "模型候選四"])
        // #1, #3, #4 are .generated; #2 reused existing rule-engine candidate (preserving source & segments).
        #expect(session.candidates[0].source == .generated)
        #expect(session.candidates[1] == existingSecond)
        #expect(session.candidates[1].source != .generated)
        #expect(session.candidates[2].source == .generated)
        #expect(session.candidates[3].source == .generated)
        // 5th generated candidate is dropped; remaining rule-engine candidates follow deduplicated.
        #expect(!session.candidates.map(\.text).contains("模型候選五"))
        let texts = session.candidates.map(\.text)
        #expect(Set(texts).count == texts.count)
        let remainingRule = ruleBefore.filter { $0.text != existingSecond.text }.map(\.text)
        #expect(Array(texts.dropFirst(4)) == remainingRule)

        // Selection UX: Down + digit 3 commits #3 ("模型候選三").
        #expect(session.handle(.down).consumed)
        #expect(session.isSelecting)
        #expect(session.handle(.char("3")).commit == "模型候選三")

        // Selection UX: Down + Space commits #2; click select(3) commits #4.
        let s2 = try makeSession("su3", wholeSentence: true)
        #expect(s2.insertGenerated(["候選甲", "候選乙", "候選丙", "候選丁"], ifBuffer: s2.buffer))
        _ = s2.handle(.down); _ = s2.handle(.down)
        #expect(s2.handle(.space).commit == "候選乙")

        let s3 = try makeSession("su3", wholeSentence: true)
        #expect(s3.insertGenerated(["候選甲", "候選乙", "候選丙", "候選丁"], ifBuffer: s3.buffer))
        #expect(s3.select(3) == "候選丁")
    }

    @Test("KB9: (Item #179) selecting short .generated rows #2-#4 learns like a rule row; long .generated sentences never learn; Key2TextResult.text exposes Top-1")
    func generatedRowsLearnOnlyWhenShort() throws {
        func makeLearningSession() throws -> (CompositionSession, () -> [(String, String)]) {
            let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("taipo-046-learn-\(UUID().uuidString)/user.json"))
            let session = CompositionSession(
                decoder: decoder,
                isLearningEnabled: { true },
                punctuationStyle: { .defaults },
                wholeSentenceKey2Text: { true }
            )
            var learned: [(String, String)] = []
            session.onLearn = { learned.append(($0, $1)) }
            for key in parseKeys("su3") { _ = session.handle(key) }
            return (session, { learned })
        }

        // Item #179 Safeguard 1: short .generated #2 via Down+2, #3 via Down+Down+Enter, #4 via select(3) learn.
        // (Long whole-sentence .generated strings never learn: V0p1p2CoreFixSessionTests.safeguard1RedLinesPreserved.)
        let (s2, learned2) = try makeLearningSession()
        #expect(s2.insertGenerated(["生成一", "生成二", "生成三", "生成四"], ifBuffer: s2.buffer))
        _ = s2.handle(.down); _ = s2.handle(.down)
        #expect(s2.handle(.char("2")).commit == "生成二")
        #expect(learned2().map(\.1) == ["生成二"])

        let (s3, learned3) = try makeLearningSession()
        #expect(s3.insertGenerated(["生成一", "生成二", "生成三", "生成四"], ifBuffer: s3.buffer))
        _ = s3.handle(.down); _ = s3.handle(.down)
        _ = s3.handle(.down)
        #expect(s3.handle(.enter).commit == "生成三")
        #expect(learned3().map(\.1) == ["生成三"])

        let (s4, learned4) = try makeLearningSession()
        #expect(s4.insertGenerated(["生成一", "生成二", "生成三", "生成四"], ifBuffer: s4.buffer))
        #expect(s4.select(3) == "生成四")
        #expect(learned4().map(\.1) == ["生成四"])

        // Positive control: selecting a promoted rule-engine candidate at #2 (index 1) DOES learn per Spec 036.
        let (sRule, learnedRule) = try makeLearningSession()
        let ruleFirst = try #require(sRule.candidates.first)
        #expect(ruleFirst.source != .generated)
        #expect(sRule.insertGenerated(["生成一", ruleFirst.text], ifBuffer: sRule.buffer))
        #expect(sRule.candidates[1].source != .generated)
        _ = sRule.handle(.down)
        #expect(sRule.handle(.char("2")).commit == ruleFirst.text)
        #expect(learnedRule().count == 1)
        #expect(learnedRule()[0].1 == ruleFirst.text)

        // Spec 044 compatibility: Key2TextResult.text always returns Top-1 (or "" when empty).
        let multi = Key2TextResult(
            candidates: [.init(text: "首選", score: -0.1), .init(text: "次選", score: -0.5)],
            helperMs: 50, roundTripMs: 52
        )
        #expect(multi.text == "首選")
        #expect(multi.candidateTexts == ["首選", "次選"])
        #expect(Key2TextResult(candidates: [], helperMs: 1, roundTripMs: 1).text == "")
    }

    @Test("KB13: multi-candidate insertGenerated enforces Spec 036/043 guards, no-ops cleanly on identical #1-only, updates when #2-#4 add rows, and restores #1-#K on Backspace")
    func multiCandidateGuardsAndAnchorRestore() throws {
        // Guards: buffer changed, selecting, cursor, locked, all-empty.
        let changed = try makeSession("su3", wholeSentence: true)
        let old = changed.buffer
        _ = changed.handle(.char("a"))
        #expect(!changed.insertGenerated(["甲", "乙"], ifBuffer: old))

        let selecting = try makeSession("su3{Down}", wholeSentence: true)
        #expect(!selecting.insertGenerated(["甲", "乙"], ifBuffer: selecting.buffer))

        let cursor = try makeSession("u{Space}b06d83y94{Left}", wholeSentence: true)
        #expect(!cursor.insertGenerated(["甲", "乙"], ifBuffer: cursor.buffer))

        let locked = try makeSession("w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}{Down}2{Right}{Right}{Right}{Right}", wholeSentence: true)
        #expect(!locked.insertGenerated(["甲", "乙"], ifBuffer: locked.buffer))

        let emptyList = try makeSession("su3", wholeSentence: true)
        #expect(!emptyList.insertGenerated(["", ""], ifBuffer: emptyList.buffer))
        #expect(!emptyList.hasGeneratedForCurrentBuffer)

        // Single candidate equal to existing #1 returns false while marking hasGeneratedForCurrentBuffer.
        let sameFirst = try makeSession("su3", wholeSentence: true)
        let firstText = try #require(sameFirst.candidates.first?.text)
        #expect(!sameFirst.insertGenerated([firstText], ifBuffer: sameFirst.buffer))
        #expect(sameFirst.hasGeneratedForCurrentBuffer)

        // Existing #1 PLUS new #2-#3 returns true so the candidate bar updates!
        let addMore = try makeSession("su3", wholeSentence: true)
        #expect(addMore.insertGenerated([firstText, "新候選二", "新候選三"], ifBuffer: addMore.buffer))
        #expect(addMore.candidates.prefix(3).map(\.text) == [firstText, "新候選二", "新候選三"])

        // Backspacing back to anchored buffer restores all #1-#K candidates.
        for c in "cl3" { _ = addMore.handle(.char(c)) }
        #expect(!addMore.hasGeneratedForCurrentBuffer)
        for _ in 0 ..< 3 { _ = addMore.handle(.backspace) }
        #expect(addMore.hasGeneratedForCurrentBuffer)
        #expect(addMore.candidates.prefix(3).map(\.text) == [firstText, "新候選二", "新候選三"])
    }

    @Test("LP1: .learned candidate stays pinned at #1 ahead of Key2Text generated candidates with no duplicates and selectedIndex == 0")
    func learnedPinnedAheadOfGenerated() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-047-lp1-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("user.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true }
        )

        // Teach the session a non-first choice for "g4cl3": "示好" instead of default "是好" (Spec 048 OD-2 multi-syllable).
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { _ = session.handle(key) }
        for key in parseKeys("g4cl3") { _ = session.handle(key) }
        try #require(session.candidates.first?.text == "示好")
        try #require(session.candidates.first?.source == .learned)

        // Key2Text pause returns different candidates (including a duplicate of the .learned text).
        let inserted = session.insertGenerated(["模型一", "示好", "模型二"], ifBuffer: session.buffer)
        #expect(inserted)
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.selectedIndex == 0)
        #expect(session.candidates[0].text == "示好")
        #expect(session.candidates[0].source == .learned)
        #expect(session.markedText == "示好")
        #expect(session.candidates.prefix(3).map(\.text) == ["示好", "模型一", "模型二"])
        #expect(session.candidates[1].source == .generated)
        #expect(session.candidates[2].source == .generated)
        let allTexts = session.candidates.map(\.text)
        #expect(Set(allTexts).count == allTexts.count)

        // Typing past and backspacing back to the anchored buffer still keeps .learned at #1.
        for key in parseKeys("su3") { _ = session.handle(key) }
        for _ in 0 ..< 3 { _ = session.handle(.backspace) }
        #expect(session.buffer == "g4cl3")
        #expect(session.candidates[0].text == "示好")
        #expect(session.candidates[0].source == .learned)
        #expect(session.candidates.prefix(3).map(\.text) == ["示好", "模型一", "模型二"])

        // Pressing Enter commits the pinned .learned candidate, not Key2Text's top generated text.
        #expect(session.handle(.enter).commit == "示好")

        // When Key2Text returns ONLY the already-learned text, candidates stay unchanged and no duplicate is added.
        for key in parseKeys("g4cl3") { _ = session.handle(key) }
        try #require(session.candidates.first?.source == .learned)
        #expect(!session.insertGenerated(["示好"], ifBuffer: session.buffer))
        #expect(session.hasGeneratedForCurrentBuffer)
        #expect(session.candidates[0].text == "示好")
        #expect(session.candidates[0].source == .learned)
        #expect(Set(session.candidates.map(\.text)).count == session.candidates.count)
        _ = session.handle(.escape)

        // >32-key anchor prefix also honors the pinned .learned candidate instead of Key2Text's top text.
        let longPrefix = Array(repeating: "su3", count: 10).joined() // 30 keys
        try decoder.learn(input: longPrefix, chosen: "學過的長句前段")
        for c in longPrefix { _ = session.handle(.char(c)) }
        try #require(session.candidates.first?.text == "學過的長句前段")
        try #require(session.candidates.first?.source == .learned)
        #expect(session.insertGenerated(["模型長句不同"], ifBuffer: longPrefix))
        for c in "cl3" { _ = session.handle(.char(c)) } // 33 keys > 32
        #expect(session.markedText == "學過的長句前段好")
    }

    @Test("LP2: Enter and punctuation commit-wait never overwrite a .learned #1 candidate with Key2Text greedy output")
    func commitWaitPreservesLearned() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-047-lp2-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("user.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true }
        )

        // Teach "g4cl3" -> "示好" (Spec 048 OD-2 multi-syllable).
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { _ = session.handle(key) }
        for key in parseKeys("g4cl3") { _ = session.handle(key) }
        try #require(session.candidates.first?.text == "示好")
        try #require(session.candidates.first?.source == .learned)

        // Enter commit-wait skips Key2Text when #1 is already .learned and commits "示好".
        var called = 0
        let enterOutcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { _, _ in
            called += 1
            return .success(.init(text: "是好", helperMs: 5, roundTripMs: 6))
        }
        #expect(enterOutcome == .skipped)
        #expect(called == 0)
        #expect(session.handle(.enter).commit == "示好")

        // Punctuation commit-wait also preserves .learned.
        for key in parseKeys("g4cl3") { _ = session.handle(key) }
        try #require(session.candidates.first?.source == .learned)
        let punctOutcome = Key2TextPolicy.finishBeforeCommit(for: .punctuation("<"), session: session, cancelPause: {}) { _, _ in
            called += 1
            return .success(.init(text: "是好", helperMs: 5, roundTripMs: 6))
        }
        #expect(punctOutcome == .skipped)
        #expect(called == 0)
        #expect(session.handle(.punctuation("<")).commit == "示好，")

        // Positive control: a non-.learned buffer still runs commit-wait normally.
        for key in parseKeys("su3") { _ = session.handle(key) }
        try #require(session.candidates.first?.source != .learned)
        let controlOutcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { _, _ in
            called += 1
            return .success(.init(text: "模型控制組", helperMs: 5, roundTripMs: 6))
        }
        #expect(controlOutcome == .inserted(.init(text: "模型控制組", helperMs: 5, roundTripMs: 6)))
        #expect(called == 1)
        #expect(session.handle(.enter).commit == "模型控制組")
    }
}
