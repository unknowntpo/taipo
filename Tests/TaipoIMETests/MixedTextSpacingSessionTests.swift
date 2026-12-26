import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 084: the Mac session shows, offers, sends and learns model texts with one space between Chinese and English
// words. `mac: false` leaves the parameter out. iPhone: `PhoneMixedTextSpacingTests`.

private final class Mixed {
    let session: CompositionSession
    let decoder: Decoder
    private let dir: URL
    var committed = ""

    init(mac: Bool = true, spaces: Bool = true, keepsText: Bool = false, learn: [(keys: String, text: String)] = []) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-084-\(UUID().uuidString)")
        decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        for entry in learn { _ = try decoder.learn(input: entry.keys, chosen: entry.text) }
        session = mac
            ? CompositionSession(decoder: decoder, isLearningEnabled: { true }, punctuationStyle: { .defaults },
                                 wholeSentenceKey2Text: { true }, keepPunctuationInComposition: { true },
                                 preferMacPhysicalKeyboardPriors: { true }, spacesMixedText: spaces,
                                 keepsShownTextWhileEditing: keepsText)
            : CompositionSession(decoder: decoder, isLearningEnabled: { true }, punctuationStyle: { .defaults },
                                 wholeSentenceKey2Text: { true })
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func press(_ key: Key) { committed += session.handle(key).commit ?? "" }

    func type(_ keys: String, model: [String] = []) {
        for ch in keys { press(ch == " " ? .space : Key.typed(String(ch))) }
        if !model.isEmpty { _ = session.insertGenerated(model, ifBuffer: session.key2TextInput) }
    }

    /// Types `keys` and picks the shown word itself: `←` `↓` `1` keeps composing, `→` leaves the word, so the next Space is
    /// typed and does not move the cursor. (`↓` Enter would send the word.)
    func fix(_ keys: String, _ text: String) throws {
        type(keys, model: [text])
        press(.left)
        press(.down)
        press(.char("1"))
        for _ in 0..<4 where session.segmentCursor != nil { press(.right) }
        try #require(session.markedText == text && committed.isEmpty && session.segmentCursor == nil && session.buffer == keys)
    }

    /// The segment that starts at key `offset`.
    func segment(at offset: Int) throws -> Int {
        var at = 0
        for (i, keys) in session.segmentKeys.enumerated() {
            if at == offset { return i }
            at += keys.utf8.count
        }
        throw Missing()
    }

    struct Missing: Error {}

    /// `←` until the segment that starts at key `offset` has the cursor.
    func focus(at offset: Int) throws {
        for _ in 0..<16 {
            press(.left)
            if try session.segmentCursor == segment(at: offset) { return }
        }
        throw Missing()
    }

    var texts: [String] { session.currentCandidates.map(\.text) }
    var memory: [String] { decoder.listPersonalEntries().map(\.text) }
}

/// The candidates that are `text` when the spaces are ignored.
private func copies(_ text: String, in list: [String]) -> [String] {
    list.filter { $0.filter { $0 != " " } == text.filter { $0 != " " } }
}

@Test("ZS4: marked text, first candidate, model texts and commit are the same spaced text", arguments: [
    ("5k4ek7bug cp3s06vu. ", "這個bug很難修", "這個 bug 很難修"),
    ("ji3vu;3d04 netflix", "我想看netflix", "我想看 netflix"),
    ("ji3vu;3d04netflix", "我想看 netflix", "我想看 netflix"),
    ("CPU cp3ejo4", "CPU很貴", "CPU 很貴"),
    ("ji3a93Tvm4", "我買T恤", "我買T恤"),
])
func zs4OneText(_ c: (keys: String, model: String, expected: String)) throws {
    let t = try Mixed()
    t.type(c.keys, model: [c.model])
    #expect(t.session.markedText == c.expected)
    #expect(t.texts.first == c.expected)
    #expect(t.session.generatedTextsForCurrentBuffer == [c.expected])
    t.press(.enter)
    #expect(t.committed == c.expected)
}

@Test("ZS5: model texts that differ only in the spaces are one candidate, and the rule engine's copy is not listed")
func zs5OneCandidate() throws {
    let t = try Mixed()
    t.type("m/4line", model: ["用line", "用 line", "用賴"])
    #expect(t.session.generatedTextsForCurrentBuffer == ["用 line", "用賴"])
    #expect(copies("用line", in: t.texts) == ["用 line"])

    // The rule engine writes 我買 3C 產品 or nothing; the model's 3C產品 is the one shown.
    let c = try Mixed()
    c.type("ji3a933Ct03qup3", model: ["我買3C產品"])
    #expect(copies("我買3C產品", in: c.texts) == ["我買3C產品"])
}

@Test("ZS6: the user's own word keeps its spelling, comes first, and is the only copy")
func zs6OwnWord() throws {
    for own in ["用line", "用 line"] {
        let t = try Mixed(learn: [("m/4line", own)])
        t.type("m/4line", model: ["用line", "用賴"])
        #expect(t.texts.first == own)
        #expect(copies(own, in: t.texts) == [own])
        #expect(t.session.generatedTextsForCurrentBuffer == [own, "用賴"])
        t.press(.enter)
        #expect(t.committed == own)
    }
}

@Test("ZS6: a picked model text is learned with its space, and typing it again shows one copy")
func zs6LearnedOnce() throws {
    let t = try Mixed()
    t.type("m/4line", model: ["用賴", "用line"])
    let row = try #require(t.texts.firstIndex(of: "用 line"))
    t.committed += t.session.select(row) ?? ""
    #expect(t.committed == "用 line")
    #expect(t.memory == ["用 line"])
    t.committed = ""
    t.type("m/4line", model: ["用line", "用賴"])
    #expect(t.texts.first == "用 line")
    #expect(copies("用line", in: t.texts) == ["用 line"])
    #expect(t.memory == ["用 line"])
}

@Test("ZS7: English typed after a pick gets its space, also after a typed Space", arguments: [
    ("bug cp3s06vu. ", "bug很難修", "這個 bug 很難修"), (" bug cp3s06vu. ", "bug很難修", "這個 bug 很難修"),
    (" CPUcp3ejo4", "CPU很貴", "這個 CPU 很貴"), ("CPU cp3ejo4", "CPU很貴", "這個 CPU 很貴"),
])
func zs7AfterPick(_ c: (keys: String, model: String, expected: String)) throws {
    let t = try Mixed()
    try t.fix("5k4ek7", "這個")
    t.type(c.keys, model: [c.model])
    #expect(t.session.buffer == "5k4ek7" + c.keys)
    #expect(t.session.markedText == c.expected)
    #expect(rangesMatch(t.session))
    t.press(.enter)
    #expect(t.committed == c.expected)
}

@Test("ZS7: after a pick no key makes a space come and go, with the model's answer or before it")
func zs7KeyByKey() throws {
    // `plain` is the same session without the spaces: what it shows is not this spec's work.
    let t = try Mixed(), plain = try Mixed(spaces: false)
    try t.fix("5k4ek7", "這個")
    try plain.fix("5k4ek7", "這個")
    func letters(_ text: String) -> String { text.filter { $0 != " " } }
    for (key, model) in [("b", "b"), ("u", "bu"), ("g", "bug"), (" ", "bug"), ("c", "bug c"), ("p", "bug cp"), ("3", "bug很"), ("s", "bug很s"),
                         ("0", "bug很s0"), ("6", "bug很難"), ("v", "bug很難v"), ("u", "bug很難vu"), (".", "bug很難vu."), (" ", "bug很難修")] {
        // Before the answer and after it: from the second letter on the space is there and stays.
        t.type(key)
        plain.type(key)
        let early = t.session.markedText
        #expect(letters(early) == letters(plain.session.markedText))
        t.type("", model: [model])
        plain.type("", model: [model])
        #expect(letters(t.session.markedText) == letters(plain.session.markedText))
        for shown in [early, t.session.markedText] {
            #expect(!shown.contains("  "))
            // Before the answer to `bug cp` the rule engine reads 一cp, with this spec and without it.
            if key == "p", shown == early, shown == "這個一cp" { continue }
            #expect(shown.hasPrefix(model == "b" ? "這個b" : "這個 b"), "\(t.session.buffer): \(early) → \(t.session.markedText)")
            // The space behind the word is there from the first Chinese character on.
            #expect(!zip(shown, shown.dropFirst()).contains { $0.isASCII && $0.isLetter && SegmentCorrectionModel.isCJK($1) },
                    "\(t.session.buffer): \(early) → \(t.session.markedText)")
        }
        #expect(rangesMatch(t.session))
        #expect(t.committed.isEmpty)
    }
    #expect(t.session.markedText == "這個 bug 很難修")
}

@Test("ZS7: walking the segments with Tab keeps the shown text")
func zs7TabReview() throws {
    let t = try Mixed()
    t.type("5k4ek7bug cp3s06vu. ", model: ["這個bug很難修"])
    t.press(.tab)
    for _ in 0..<3 { t.press(.left) }
    #expect(t.session.markedText == "這個 bug 很難修")
    #expect(t.session.segmentTexts.contains("bug"))
    t.press(.enter)
    if t.committed.isEmpty { t.press(.enter) }
    #expect(t.committed == "這個 bug 很難修")
}

@Test("ZS10: keys that may be Zhuyin without its tone get no space at the end, so none appears and goes again", arguments: [
    ("vu", "今天天氣vu", "今天天氣vu"), ("cp", "今天天氣cp", "今天天氣cp"), ("go", "今天天氣go", "今天天氣go"),
    ("go ", "今天天氣go", "今天天氣 go"), ("go2k7", "今天天氣go的", "今天天氣 go 的"),
    ("net", "今天天氣net", "今天天氣 net"), ("mp3", "今天天氣mp3", "今天天氣 mp3"),
])
func zs10UnfinishedZhuyin(_ c: (keys: String, model: String, expected: String)) throws {
    let t = try Mixed()
    t.type("rup wu0 wu0 fu4", model: ["今天天氣"])
    t.type(c.keys, model: [c.model])
    #expect(t.session.markedText == c.expected)
}

@Test("ZS14: a word under 'never learn' stays out of memory in both spellings, only with the parameter")
func zs14NeverLearn() throws {
    for (blocked, mac) in [("用line", true), ("用 line", true), ("用line", false)] {
        let t = try Mixed(mac: mac, learn: [("m/4line", blocked)])
        let entry = try #require(t.decoder.listPersonalEntries().first)
        try #require(try t.decoder.forget(entryID: entry.id, addTombstone: true))
        t.type("m/4line", model: ["用賴", "用 line"])
        let row = try #require(t.texts.firstIndex(of: "用 line"))
        #expect(t.session.select(row) == "用 line")
        #expect(t.memory == (mac ? [] : ["用 line"]), "\(blocked) \(mac)")
        // Another word of the same keys is still learned.
        t.type("m/4line", model: ["用 line", "用賴"])
        let other = try #require(t.texts.firstIndex(of: "用賴"))
        _ = t.session.select(other)
        #expect(t.memory.contains("用賴"))
    }
}

@Test("ZS14: a 'never learn' that Settings wrote to the file a moment ago counts")
func zs14NeverLearnOnDisk() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-084-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("user.json")
    let ime = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url, sharedUserDictionary: true)
    _ = try ime.learn(input: "m/4line", chosen: "用line")
    let settings = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
    let entry = try #require(settings.listPersonalEntries().first)
    try #require(try settings.forget(entryID: entry.id, addTombstone: true))
    let same: (String) -> Bool = { $0.filter { $0 != " " } == "用line" }
    #expect(try ime.learn(input: "m/4line", chosen: "用 line", isSameWord: same) == .blockedByTombstone)
    #expect(ime.listPersonalEntries().isEmpty)
}

@Test("ZS15: a full draft is sent as it is shown, with one space on each side of the English word")
func zs15LongDraft() throws {
    let t = try Mixed()
    var pending = ""
    for _ in 0..<9 {
        for (keys, text) in [("5k4", "這"), ("ek7", "個"), ("bug ", "bug"), ("cp3", "很"), ("s06", "難"), ("vu. ", "修")] {
            let shown = t.session.markedText, before = t.committed
            t.type(keys)
            if t.committed != before {
                #expect(String(t.committed.dropFirst(before.count)).trimmingCharacters(in: .whitespaces) == shown)
                pending = ""
            }
            pending += text
            t.type("", model: [pending])
        }
    }
    #expect(!t.committed.isEmpty)
    #expect(t.committed + t.session.markedText == String(repeating: "這個 bug 很難修", count: 9))
}

@Test("ZS10: no space shows at any key while a Chinese word is typed after Chinese")
func zs10NoFlicker() throws {
    let t = try Mixed()
    t.type("rup wu0 wu0 fu4", model: ["今天天氣"])
    for (key, model) in [("c", "今天天氣c"), ("p", "今天天氣cp"), ("3", "今天天氣很"), ("c", "今天天氣很c"), ("l", "今天天氣很cl"), ("3", "今天天氣很好")] {
        t.type(key)
        #expect(!t.session.markedText.contains(" "), "before the answer: \(t.session.markedText)")
        t.type("", model: [model])
        #expect(t.session.markedText == model)
    }
}

@Test("ZS10: after a picked word a single initial shows no space, before the answer and after it", arguments: [
    [("v", "v", "喝v"), ("u", "vu", "喝vu"), (".", "vu.", "喝vu."), (" ", "修", "喝修")],
    [("c", "c", "喝c"), ("p", "cp", "喝cp"), ("3", "很", "喝很")],
])
func zs10InitialAfterPick(_ steps: [(key: String, model: String, expected: String)]) throws {
    let t = try Mixed()
    try t.fix("ck ", "喝")
    for step in steps {
        t.type(step.key)
        #expect(!t.session.markedText.contains(" "), "before the answer: \(t.session.markedText)")
        t.type("", model: [step.model])
        #expect(t.session.markedText == step.expected)
        #expect(rangesMatch(t.session))
    }
}

@Test("ZS11: the first tone after 喝 is no typed gap; a second Space is", arguments: [
    ("ck CPU", "喝CPU"), ("ck  CPU", "喝 CPU"),
])
func zs11FirstTone(_ c: (keys: String, expected: String)) throws {
    let t = try Mixed()
    t.type(c.keys, model: ["喝CPU"])
    #expect(t.session.markedText == c.expected)
}

@Test("ZS11: after a picked word the same rule decides, and it can say no", arguments: [
    ("CPU", "CPU", "喝 CPU"), (" CPU", "CPU", "喝 CPU"), ("CPU cp3ejo4", "CPU很貴", "喝 CPU 很貴"), (" CPUcp3ejo4", "CPU很貴", "喝 CPU 很貴"),
    ("CPUcp3ejo4", "CPU很貴", "喝CPU很貴"), ("Tvm4", "T恤", "喝T恤"), ("vu", "vu", "喝vu"), ("go", "go", "喝go"), ("bug", "bug", "喝 bug"),
    ("5", "5", "喝 5"),
])
func zs11AfterPick(_ c: (keys: String, model: String, expected: String)) throws {
    let t = try Mixed()
    try t.fix("ck ", "喝")
    t.type(c.keys, model: [c.model])
    #expect(t.session.buffer == "ck " + c.keys)
    #expect(t.session.markedText == c.expected)
    #expect(rangesMatch(t.session))
    // Cutting it into segments moves no space.
    t.press(.left)
    #expect(t.session.markedText == c.expected)
    #expect(rangesMatch(t.session))
    t.press(.enter)
    if t.committed.isEmpty { t.press(.enter) }
    #expect(t.committed == c.expected)
}

/// The ranges cover the shown text without a hole. Each is its segment's text and at most one space after it, so the
/// next one starts behind the space. The segments' keys are the typed keys.
private func rangesMatch(_ session: CompositionSession) -> Bool {
    let shown = session.markedText as NSString, ranges = session.segmentRanges
    guard ranges.first?.lowerBound ?? 0 == 0, ranges.last?.upperBound ?? 0 == shown.length,
          zip(ranges, ranges.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound }),
          session.segmentKeys.joined() == session.buffer else { return false }
    return zip(ranges, session.segmentTexts).enumerated().allSatisfy { i, pair in
        let text = shown.substring(with: NSRange(location: pair.0.lowerBound, length: pair.0.count))
        return text == pair.1 || i + 1 < ranges.count && text == pair.1 + " "
    }
}

@Test("ZS12: Backspace takes one key each, as many as without the spaces, also after a pick")
func zs12Backspace() throws {
    let keys = "5k4ek7bug cp3s06vu. "
    for picks in [false, true] {
        var counts: [Int] = []
        for spaces in [true, false] {
            let t = try Mixed(spaces: spaces)
            if picks {
                try t.fix("5k4ek7", "這個")
                t.type("bug cp3s06vu. ", model: ["bug很難修"])
            } else {
                t.type(keys, model: ["這個bug很難修"])
            }
            var count = 0
            while t.session.isComposing, count < 60 {
                #expect(rangesMatch(t.session), "\(t.session.markedText)")
                let before = t.session.buffer
                t.press(.backspace)
                count += 1
                #expect(t.session.buffer == String(before.dropLast()), "\(before)")
                #expect(!t.session.markedText.contains("  "))
            }
            #expect(!t.session.isComposing && t.session.markedText.isEmpty && t.session.buffer.isEmpty)
            #expect(count == keys.count)
            counts.append(count)
            #expect(t.committed.isEmpty)
        }
        #expect(counts[0] == counts[1], "\(picks) \(counts)")
    }
}

@Test("ZS12: cursor stops, ranges and a pick are the ones for a model that writes the spaces itself", arguments: [false, true])
func zs12CursorAndPick(picksFirst: Bool) throws {
    func start(_ model: String, _ rest: String) throws -> Mixed {
        let t = try Mixed()
        if picksFirst {
            try t.fix("5k4ek7", "這個")
            t.type("bug cp3s06vu. ", model: [rest])
        } else {
            t.type("5k4ek7bug cp3s06vu. ", model: [model])
        }
        return t
    }
    let glued = try start("這個bug很難修", "bug很難修"), own = try start("這個 bug 很難修", "bug 很難修")
    for _ in 0..<8 {
        glued.press(.left)
        own.press(.left)
        #expect(glued.session.markedText == "這個 bug 很難修")
        #expect(glued.session.segmentTexts == own.session.segmentTexts)
        #expect(glued.session.segmentCursor == own.session.segmentCursor)
        #expect(glued.session.segmentRanges == own.session.segmentRanges)
        #expect(rangesMatch(glued.session))
        #expect(!glued.session.segmentTexts.contains { $0.trimmingCharacters(in: .whitespaces) != $0 })
    }

    // Change 很 behind the English word, with `←` `↓` and with `Tab`: nothing else moves.
    for opensWithTab in [false, true] {
        let t = try start("這個bug很難修", "bug很難修")
        if opensWithTab { t.press(.tab) }
        var found = false
        for _ in 0..<12 where !found {
            t.press(.left)
            found = t.session.segmentCursor.map { t.session.segmentTexts[$0].hasPrefix("很") } == true
        }
        try #require(found, "\(t.session.segmentTexts)")
        let at = t.session.segmentCursor!, old = t.session.segmentTexts[at]
        if !opensWithTab { t.press(.down) }
        let row = try #require(t.texts.firstIndex { $0 != old && $0.count == old.count && $0.allSatisfy(SegmentCorrectionModel.isCJK) })
        try #require(row < 9)
        let new = t.texts[row]
        t.press(.char(Character("\(row + 1)")))
        #expect(t.committed.isEmpty)
        #expect(t.session.markedText == "這個 bug 很難修".replacingOccurrences(of: old, with: new))
        #expect(t.session.segmentTexts[at] == new)
        #expect(rangesMatch(t.session))
    }
}

@Test("ZS11: another text in the first segment after a picked word gets its own answer")
func zs11NewTextNewAnswer() throws {
    let t = try Mixed()
    try t.fix("ck ", "喝")
    t.type("go", model: ["go", "good", "狗"])
    try #require(t.session.markedText == "喝go")
    try t.focus(at: 3)
    t.press(.down)
    for (text, expected) in [("good", "喝 good"), ("狗", "喝狗"), ("go", "喝go")] {
        let row = try #require(t.texts.firstIndex(of: text), "\(t.texts)")
        #expect(t.session.select(row) == nil)
        #expect(t.session.markedText == expected)
        #expect(rangesMatch(t.session))
        t.press(.down)
    }
    #expect(t.committed.isEmpty)
}

@Test("ZS11: an English word chosen for a segment gets its own spaces, not those of the text that stood there", arguments: [
    ("m/4line", ["用LINE", "用line"], 3, "用 line"), ("ru8 linei ", ["加LINE喔", "加line喔"], 4, "加 line 喔"),
])
func zs11ChangedCase(_ c: (keys: String, models: [String], offset: Int, expected: String)) throws {
    let t = try Mixed()
    t.type(c.keys, model: c.models)
    try #require(t.session.markedText == c.models[0])
    try t.focus(at: c.offset)
    #expect(t.session.markedText == c.models[0])
    t.press(.down)
    let row = try #require(t.texts.firstIndex(of: "line"), "\(t.texts)")
    #expect(t.session.select(row) == nil)
    #expect(t.session.markedText == c.expected)
    #expect(rangesMatch(t.session))
    t.press(.enter)
    if t.committed.isEmpty { t.press(.enter) }
    #expect(t.committed == c.expected)
}

@Test("ZS18: LINE → line → LINE in the segment list, with keepsShownTextWhileEditing: the capital word stands without spaces again")
func zs18ThereAndBackInTheSegmentList() throws {
    let t = try Mixed(keepsText: true)
    t.type("ru8 linei ", model: ["加LINE喔", "加line喔"])
    try t.focus(at: 4)
    for (text, expected) in [("line", "加 line 喔"), ("LINE", "加LINE喔"), ("line", "加 line 喔")] {
        t.press(.down)
        let row = try #require(t.texts.firstIndex(of: text), "\(t.texts)")
        #expect(t.session.select(row) == nil)
        #expect(t.session.markedText == expected)
        #expect(rangesMatch(t.session))
    }
}

@Test("ZS20: with keepsShownTextWhileEditing the segment panel shows 喝go as the draft does; without it the languages decide", arguments: [
    (true, "喝go"), (false, "喝 go"),
])
func zs20PanelAfterAPickedWord(_ c: (keepsText: Bool, expected: String)) throws {
    let t = try Mixed(keepsText: c.keepsText)
    try t.fix("ck ", "喝")
    t.type("go", model: ["go"])
    try #require(t.session.markedText == "喝go")
    let panel = SegmentCorrectionModel(snapshot: try #require(t.session.segmentEditSnapshot()), lexicon: nil)
    #expect(panel.originalText == c.expected)
}

@Test("ZS8: without the parameter an English word chosen in the segment list changes no space")
func zs8OffSegmentChoice() throws {
    let t = try Mixed(spaces: false)
    t.type("ru8 linei ", model: ["加LINE喔", "加line喔"])
    try t.focus(at: 4)
    for (text, expected) in [("line", "加line喔"), ("LINE", "加LINE喔")] {
        t.press(.down)
        let row = try #require(t.texts.firstIndex(of: text), "\(t.texts)")
        #expect(t.session.select(row) == nil)
        #expect(t.session.markedText == expected)
    }
}

@Test("ZS11: an English word typed over a segment gets its own space")
func zs11RetypedWord() throws {
    let t = try Mixed()
    t.type("m/4line", model: ["用LINE", "用line"])
    try t.focus(at: 3)
    t.press(.backspace)
    for key in ["b", "u", "g"] {
        t.type(key)
        #expect(!t.session.markedText.contains("  "))
    }
    #expect(t.session.markedText == "用 bug")
    t.press(.right)
    #expect(t.session.markedText == "用 bug")
    #expect(rangesMatch(t.session))
    t.press(.enter)
    if t.committed.isEmpty { t.press(.enter) }
    #expect(t.committed == "用 bug")
}

@Test("ZS11: a Space after a word the user changed is a gap", arguments: [" CPU cp3ejo4", " CPUcp3ejo4"])
func zs11GapAfterChangedWord(_ keys: String) throws {
    let t = try Mixed()
    t.type("su3", model: ["你", "妳"])
    t.press(.left)
    t.press(.down)
    let row = try #require(t.texts.firstIndex(of: "妳"))
    #expect(t.session.select(row) == nil)
    for _ in 0..<4 where t.session.segmentCursor != nil { t.press(.right) }
    t.type(keys, model: ["CPU很貴"])
    #expect(t.session.buffer == "su3" + keys)
    #expect(t.session.markedText == "妳 CPU 很貴")
    #expect(rangesMatch(t.session))
}

@Test("ZS10: a learned word on the keys of an English word does not take its space")
func zs10LearnedWordIsNoSyllable() throws {
    let t = try Mixed(learn: [("bug", "蟲")])
    try #require(t.decoder.startsChineseReading("bug"))
    #expect(["vu", "go", "cp", "v", "c"].allSatisfy(t.decoder.isTonelessSyllable))
    #expect(!["bug", "net", "bu", "CPU", "", "vu3", "V", "T"].contains(where: t.decoder.isTonelessSyllable))
    t.type("vu. bug", model: ["修bug"])
    #expect(t.texts.contains("修 bug") && !t.texts.contains("修bug"))
    #expect(t.session.markedText == "修 bug")
}

/// 這個 picked, then keys of a misspelled word the model corrects: the rest cannot be cut into words and stays one piece.
private func pickedThenWholePiece() throws -> Mixed {
    let t = try Mixed()
    try t.fix("5k4ek7", "這個")
    t.type("netflx cp3cl3d04", model: ["netflix很好看", "那超很好看"])
    try #require(t.session.markedText == "這個 netflix 很好看")
    return t
}

@Test("ZS13: the space after a picked word stays while that word is typed again, and after it")
func zs13RetypeKeepsSpace() throws {
    let t = try pickedThenWholePiece()
    // The last piece of the picked text: 個 when the word was cut into characters, else 這個.
    let next = try t.segment(at: 6)
    let start = t.session.segmentKeys[next - 1] == "ek7" ? 3 : 0
    try t.focus(at: start)
    try #require(t.session.markedText == "這個 netflix 很好看")
    #expect(rangesMatch(t.session))
    // Backspace opens the word; then its keys are typed again.
    t.press(.backspace)
    for key in ["", "s", "8", "4"] + ["→"] {
        if key == "→" { t.press(.right) } else { t.type(key) }
        #expect(t.session.markedText.hasSuffix(" netflix 很好看"), "\(key) \(t.session.markedText)")
        #expect(!t.session.markedText.contains("  "))
    }
    t.press(.enter)
    if t.committed.isEmpty { t.press(.enter) }
    #expect(t.committed.hasSuffix(" netflix 很好看"))
}

@Test("ZS13: a Chinese choice for the piece after a picked word gets no space")
func zs13ChineseChoice() throws {
    let t = try pickedThenWholePiece()
    t.press(.left)
    t.press(.down)
    let last = try t.segment(at: 6)
    try #require(t.session.segmentTexts[last] == "netflix 很好看" && t.session.segmentCursor == last)
    let rows = t.texts.indices.filter { t.texts[$0].first.map(SegmentCorrectionModel.isCJK) == true }
    try #require(!rows.isEmpty, "\(t.texts)")
    for row in rows {
        let one = try pickedThenWholePiece()
        one.press(.left)
        one.press(.down)
        let choice = one.texts[row]
        #expect(one.session.select(row) == nil)
        #expect(one.session.markedText == "這個" + choice)
        #expect(rangesMatch(one.session))
    }
}

@Test("ZS8: without the parameter the model's texts, their number and their order are unchanged")
func zs8OnlyWithTheParameter() throws {
    let t = try Mixed(mac: false)
    t.type("m/4line", model: ["用line", "用 line", "用賴"])
    #expect(t.session.generatedTextsForCurrentBuffer == ["用line", "用 line", "用賴"])
    #expect(t.session.markedText == "用line")
}

private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The first `CompositionSession(…)` after `marker` in a source file, without its comments.
private func sessionCall(_ path: String, after marker: String = "") throws -> String {
    let lines = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
    let start = marker.isEmpty ? 0 : try #require(lines.firstIndex { $0.contains(marker) }, "\(marker)")
    let text = lines[start...].filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    let open = try #require(text.range(of: "CompositionSession("))
    var depth = 1, end = open.upperBound
    while depth > 0 {
        try #require(end < text.endIndex)
        depth += text[end] == "(" ? 1 : text[end] == ")" ? -1 : 0
        end = text.index(after: end)
    }
    return String(text[open.lowerBound ..< end])
}

@Test("ZS8: the Mac input method, the iPhone keyboard and both simulator profiles put the spaces; only the iPhone keeps the shown text while editing", arguments: [
    ("Sources/TaipoIME/CompositionSession+Mac.swift", "", false),
    ("iOS/Keyboard/KeyboardViewController.swift", "", true),
    ("Sources/TaipoSim/SimRunner.swift", "// Mirrors `iOS/Keyboard/KeyboardViewController.swift`.", true),
])
func zs8WhoPassesTheParameters(_ c: (path: String, marker: String, keepsText: Bool)) throws {
    let call = try sessionCall(c.path, after: c.marker)
    #expect(call.contains("spacesMixedText: true"), "\(call)")
    #expect(call.contains("keepsShownTextWhileEditing: true") == c.keepsText, "\(call)")
    #expect(call.contains("keepsShownTextWhileEditing") == c.keepsText, "\(call)")
    let calls = try String(contentsOf: repository.appendingPathComponent(c.path), encoding: .utf8).components(separatedBy: "CompositionSession(").count - 1
    #expect(calls == 1, "a new session has to be listed here")
}

@Test("ZS8: the Mac app and the simulator build the Mac session only in the shared function, and the iPhone never does")
func zs8MacAppUsesTheSharedFunction() throws {
    let app = try String(contentsOf: repository.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    #expect(app.components(separatedBy: "CompositionSession.macOS(").count == 2)
    #expect(!app.contains("CompositionSession("))
    let simulator = try String(contentsOf: repository.appendingPathComponent("Sources/TaipoSim/SimRunner.swift"), encoding: .utf8)
    #expect(simulator.contains("session = .macOS("))
    let phone = try String(contentsOf: repository.appendingPathComponent("iOS/Keyboard/KeyboardViewController.swift"), encoding: .utf8)
    #expect(!phone.contains("CompositionSession.macOS("))
}
