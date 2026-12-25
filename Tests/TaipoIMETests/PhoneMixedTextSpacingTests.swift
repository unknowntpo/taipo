import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoKey2Text

// Spec 084 on iPhone: a session made as `KeyboardViewController` makes it. The model texts are given here, written as
// the new model writes them: without the spaces next to English.

private struct Missing: Error {}

private final class Phone {
    let session: CompositionSession
    let decoder: Decoder
    private let dir: URL

    /// `spaces: false`: as before Spec 084.
    init(_ keys: String = "", _ model: [String] = [], spaces: Bool = true) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-084-\(UUID().uuidString)")
        decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: { false },
                                     keepPunctuationInComposition: { false }, spacesMixedText: spaces, keepsShownTextWhileEditing: true)
        session.usesConfirmedDraftRail = true
        type(keys)
        if !model.isEmpty { _ = session.insertGenerated(model, ifBuffer: session.key2TextInput) }
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func type(_ keys: String) { for ch in keys { _ = session.handle(ch == " " ? .space : .char(ch)) } }

    var shown: String { session.markedText }
    var chips: [String] { session.currentDisplayCandidates }
    var cuts: [String] { session.allSegmentPrefixes.map(\.text) }

    /// A tap on the prefix word `text`.
    func lock(_ text: String) throws {
        let prefix = try #require(session.allSegmentPrefixes.first { $0.text == text }, "\(text) not in \(cuts)")
        try #require(session.lockSegment(prefix))
    }

    /// The keyboard's pick of `text` for the character or word `old`.
    func pick(_ old: String, _ text: String, run: Bool = true) throws {
        let draft = try #require(session.inlineDraft())
        let index = try #require(draft.grains.firstIndex { $0.text == old }, "\(old) not in \(draft.grains.map(\.text))")
        let target = try #require(draft.target(at: index))
        guard case .applied = session.applyInlineEdit(target, run ? .replaceRun([text]) : .replace(text), staysWhole: true) else { throw Missing() }
    }

    /// The characters and words the user picked, and the text up to the end of the last pick.
    var chosen: [String] { session.inlineDraft()?.grains.filter(\.isChosen).map(\.text) ?? [] }
    var upToPick: String? { session.inlineRecomputeRequest?.prefix }

    func recompute(_ texts: [String]) throws -> Bool {
        session.applyInlineRecompute(texts, for: try #require(session.inlineRecomputeRequest))
    }
}

/// The texts of `list` that are `text` when the spaces are ignored.
private func copies(_ text: String, in list: [String]) -> [String] {
    list.filter { $0.filter { $0 != " " } == text.filter { $0 != " " } }
}

private let bug = (keys: "5k4ek7bug cp3s06vu. ", model: "這個bug很難修", shown: "這個 bug 很難修")

@Test("ZS16: on iPhone the draft, the first candidate and the sent text are the same spaced text", arguments: [
    (bug.keys, bug.model, bug.shown),
    ("ji3vu;3d04 netflix", "我想看netflix", "我想看 netflix"), ("1; ji3rul4uber", "幫我叫uber", "幫我叫 uber"),
    ("ji3a93tvm4", "我買T恤", "我買T恤"), ("fm4t;4kek ", "去唱K歌", "去唱K歌"),
    ("ji3a933ct03qup3", "我買3C產品", "我買3C產品"), ("ji3a93simd83", "我買SIM卡", "我買SIM卡"),
    ("d04taipo.dev", "看taipo.dev", "看taipo.dev"), ("d04 taipo.dev", "看taipo.dev", "看 taipo.dev"),
])
func zs16OneText(_ c: (keys: String, model: String, expected: String)) throws {
    let t = try Phone(c.keys, [c.model])
    #expect(t.shown == c.expected)
    #expect(t.chips.first == c.expected)
    #expect(copies(c.expected, in: t.chips) == [c.expected])
    #expect(t.session.handle(.enter).commit == c.expected)
}

@Test("ZS17: the draft can be cut on both sides of an English word; a word without a space cannot be cut off")
func zs17Cuts() throws {
    for text in ["這個", "這個 bug"] {
        let t = try Phone(bug.keys, [bug.model])
        try t.lock(text)
        #expect(t.shown == bug.shown && t.session.buffer == bug.keys && t.session.lockedText == text)
        #expect(t.session.handle(.enter).commit == bug.shown)
    }
    let card = try Phone("ji3a93simd83", ["我買SIM卡"])
    #expect(!card.cuts.contains("我買") && !card.cuts.contains("我買SIM"), "\(card.cuts)")
}

@Test("ZS17: after a prefix word the forced results have their spaces, and one copy each")
func zs17ForcedResults() throws {
    let t = try Phone(bug.keys, [bug.model])
    try t.lock("這個")
    let request = try #require(t.session.segmentForcedDecodeRequest)
    #expect(request.tailKeys == "bug cp3s06vu. ")
    #expect(t.session.insertForcedContinuations(["bug很南修", "bug 很南修", "bug很難修"], for: request))
    #expect(t.shown == "這個 bug 很南修")
    #expect(Array(t.chips.prefix(2)) == ["bug 很南修", "bug 很難修"])
    #expect(copies("bug很南修", in: t.chips).count == 1 && copies("bug很難修", in: t.chips).count == 1, "\(t.chips)")

    // The English word itself is locked: the space behind it stays.
    let word = try Phone(bug.keys, [bug.model])
    try word.lock("這個 bug")
    #expect(word.session.insertForcedContinuations(["很南修"], for: try #require(word.session.segmentForcedDecodeRequest)))
    #expect(word.shown == "這個 bug 很南修")
}

@Test("ZS17: a space between two English words makes another result; one next to Chinese does not")
func zs17TwoWordsAreAnotherResult() throws {
    let keys = "5k4ek7bugfix cp3s06vu. "
    let locked = try Phone(keys, ["這個bugfix很難修"])
    try locked.lock("這個")
    #expect(locked.session.insertForcedContinuations(["bugfix很難修", "bug fix很難修", "bug fix 很難修"],
                                                     for: try #require(locked.session.segmentForcedDecodeRequest)))
    #expect(locked.shown == "這個 bugfix 很難修")
    #expect(locked.chips.filter { $0 == "bugfix 很難修" }.count == 1 && locked.chips.filter { $0 == "bug fix 很難修" }.count == 1, "\(locked.chips)")

    let picked = try Phone(keys, ["這個bugfix很難修"])
    try picked.pick("這", "這")
    #expect(try picked.recompute(["個bugfix很難修", "個bug fix很難修", "個 bug fix很難修"]))
    #expect(picked.shown == "這個 bugfix 很難修")
    #expect(picked.chips.filter { $0 == "個 bug fix 很難修" }.count == 1, "\(picked.chips)")
}

@Test("ZS17: keys typed after a prefix word: the forced result is the sentence, with its spaces")
func zs17MoreKeys() throws {
    let t = try Phone("ji3vu;3", ["我想"])
    try t.lock("我")
    t.type("d04netflix")
    let request = try #require(t.session.segmentForcedDecodeRequest)
    #expect(t.session.insertForcedContinuations(["想看netflix", "想看 netflix"], for: request))
    #expect(t.shown == "我想看 netflix")
    #expect(copies("想看netflix", in: t.chips) == ["想看 netflix"])
}

@Test("ZS17: after a pick the recomputed text and the other results have their spaces, and one copy each")
func zs17Recompute() throws {
    let t = try Phone(bug.keys, [bug.model])
    try t.pick("這", "這")
    #expect(t.shown == bug.shown)
    #expect(try t.recompute(["個bug很南修", "個 bug 很南修", "個bug很難修"]))
    #expect(t.shown == "這個 bug 很南修")
    #expect(copies("個bug很南修", in: t.chips) == ["個 bug 很南修"])
    #expect(copies("個bug很難修", in: t.chips) == ["個 bug 很難修"])
}

/// `m/4lin`: with a key missing, 用 and LINE stay one piece.
@Test("ZS17: after 用 is picked each other result is sent with the space of its own text", arguments: ["m/4line", "m/4lin"], [
    ("LINE", "用LINE"), ("line", "用 line"), ("賴", "用賴"),
])
func zs17RestIsSentSpaced(keys: String, _ c: (chip: String, sent: String)) throws {
    let t = try Phone(keys, ["用LINE"])
    try t.pick("用", "用")
    try #require(t.shown == "用LINE")
    _ = try t.recompute(["LINE", "line", "賴"])
    let index = try #require(t.chips.firstIndex(of: c.chip), "\(t.chips)")
    #expect(t.session.select(index) == c.sent)
}

@Test("ZS18: LINE → line → LINE → line: only the lowercase word has its spaces, each time", arguments: [true, false])
func zs18ThereAndBack(run: Bool) throws {
    let t = try Phone("ru8 linei ", ["加LINE喔"])
    try #require(t.shown == "加LINE喔")
    for (old, new, expected) in [("LINE", "line", "加 line 喔"), ("line", "line", "加 line 喔"), ("line", "LINE", "加LINE喔"), ("LINE", "line", "加 line 喔")] {
        try t.pick(old, new, run: run)
        #expect(t.shown == expected, "\(old) → \(new)")
        #expect(t.session.buffer == "ru8 linei ")
    }
    #expect(t.session.undoInlineEdit() != nil)
    #expect(t.shown == "加LINE喔")
}

@Test("ZS18: an English word that the recompute writes has its spaces")
func zs18RecomputedWord() throws {
    let t = try Phone("ru8 linei ", ["加LINE喔"])
    try t.pick("加", "加")
    #expect(try t.recompute(["line喔"]))
    #expect(t.shown == "加 line 喔")
}

@Test("ZS18: a word picked in a sentence that cannot be cut has its spaces", arguments: [true, false])
func zs18Unsplit(run: Bool) throws {
    let keys = "5k4ek7netflx cp3cl3d04"
    let t = try Phone(keys, ["這個NETFLIX很好看"])
    try #require(t.shown == "這個NETFLIX很好看")
    try t.pick("NETFLIX", "netflix", run: run)
    #expect(t.shown == "這個 netflix 很好看" && t.session.buffer == keys)
    #expect(t.chosen == ["netflix"] && t.upToPick == "這個 netflix")
    // The next pick lands on its own character.
    try t.pick("看", "刊", run: run)
    #expect(t.shown == "這個 netflix 很好刊")
    #expect(t.session.handle(.enter).commit == "這個 netflix 很好刊")
}

@Test("ZS18: the capital word again in a sentence that cannot be cut: only the spaces a pick put there go", arguments: [
    [true, true, true], [false, false, false], [true, false, true], [false, true, false], [false, true, true], [true, false, false],
])
func zs18UnsplitThereAndBack(runs: [Bool]) throws {
    let keys = "5k4ek7netflx cp3cl3d04"
    // `between`: a pick next to the word before the way back.
    for (model, between, spaced, back) in [
        ("這個NETFLIX很好看", nil, "這個 netflix 很好看", "這個NETFLIX很好看"),
        ("這個NETFLIX很好看", ("netflix", "netflix"), "這個 netflix 很好看", "這個NETFLIX很好看"),
        ("這個NETFLIX很好看", ("看", "刊"), "這個 netflix 很好刊", "這個NETFLIX很好刊"),
        ("這個NETFLIX很好看", ("這", "那"), "那個 netflix 很好看", "那個NETFLIX很好看"),
        ("這個NETFLIX很好看", ("個", "箇"), "這箇 netflix 很好看", "這箇NETFLIX很好看"),
        ("這個NETFLIX很好看", ("很", "恨"), "這個 netflix 恨好看", "這個NETFLIX恨好看"),
        ("這個 NETFLIX 很好看", nil, "這個 netflix 很好看", "這個 NETFLIX 很好看"),
    ] as [(String, (String, String)?, String, String)] {
        let t = try Phone(keys, [model])
        try #require(t.shown == model)
        try t.pick("NETFLIX", "netflix", run: runs[0])
        if let between { try t.pick(between.0, between.1, run: runs[1]) }
        #expect(t.shown == spaced, "\(model) \(runs)")
        try t.pick("netflix", "NETFLIX", run: runs[2])
        #expect(t.shown == back, "\(model) \(runs)")
        #expect(t.chosen.contains("NETFLIX") && t.upToPick == back.components(separatedBy: "NETFLIX")[0] + "NETFLIX")
        #expect(t.session.buffer == keys)
        // And once more: nothing piles up.
        try t.pick("NETFLIX", "netflix", run: runs[1])
        #expect(t.shown == spaced)
        #expect(t.session.handle(.enter).commit == spaced)
    }
}

@Test("ZS8: without the parameter a picked English word changes no space, in a sentence that can be cut and in one that cannot", arguments: [true, false])
func zs8OffPicksChangeNoSpace(run: Bool) throws {
    for (keys, model, word, shown) in [
        ("ru8 linei ", "加LINE喔", "line", "加line喔"), ("5k4ek7netflx cp3cl3d04", "這個NETFLIX很好看", "netflix", "這個netflix很好看"),
    ] {
        let t = try Phone(keys, [model], spaces: false)
        try #require(t.shown == model)
        try t.pick(word.uppercased(), word, run: run)
        #expect(t.shown == shown)
        try t.pick(word, word, run: run)
        #expect(t.shown == shown)
        try t.pick(word, word.uppercased(), run: run)
        #expect(t.shown == model)
        #expect(t.session.handle(.enter).commit == model)
    }
}

@Test("ZS19: Backspace shows the same at every key as for a model that writes the spaces itself", arguments: ["", "lock", "pick"])
func zs19Backspace(first: String) throws {
    func start(_ model: String) throws -> Phone {
        let t = try Phone(bug.keys, [model])
        if first == "lock" { try t.lock("這個") }
        if first == "pick" { try t.pick("難", "南") }
        return t
    }
    let glued = try start(bug.model), own = try start(bug.shown)
    if !first.isEmpty {
        // The first one takes the lock or the pick back and no key.
        for t in [glued, own] {
            _ = t.session.handle(.backspace)
            #expect(t.shown == bug.shown && t.session.buffer == bug.keys)
        }
    }
    var count = 0
    while glued.session.isComposing, count < 60 {
        let keys = glued.session.buffer
        #expect(glued.shown == own.shown && glued.session.buffer == own.session.buffer, "\(count)")
        #expect(!glued.shown.contains("  ") && !glued.shown.contains("個bug") && !glued.shown.contains("bug很"), "\(glued.shown)")
        _ = glued.session.handle(.backspace)
        _ = own.session.handle(.backspace)
        #expect(glued.session.buffer == String(keys.dropLast()), "one key each: \(keys)")
        count += 1
    }
    #expect(!glued.session.isComposing && !own.session.isComposing && glued.shown.isEmpty)
    #expect(count == bug.keys.count)
}

@Test("ZS20: the segment panel joins its segments with the spaces on screen, and keeps the others after a change")
func zs20Panel() throws {
    let t = try Phone(bug.keys, [bug.model])
    try t.lock("這個")
    var panel = SegmentCorrectionModel(snapshot: try #require(t.session.segmentEditSnapshot()), lexicon: t.decoder)
    #expect(panel.originalText == bug.shown)
    let last = try #require(panel.segments.indices.last)
    try #require(panel.segments[last].text.hasSuffix("修"))
    panel.replace(at: last, with: String(panel.segments[last].text.dropLast()) + "休")
    #expect(panel.text == "這個 bug 很難休")

    // One piece that starts with English after a picked word, and a word that has no space.
    func model(_ text: String, _ second: SegmentEditPiece) -> SegmentCorrectionModel {
        SegmentCorrectionModel(snapshot: SegmentEditSnapshot(text: text, pieces: [SegmentEditPiece(text: "喝", keys: "ck ", language: .zh), second],
                                                             sentenceAlternatives: []), lexicon: nil)
    }
    var whole = model("喝 latte 很好", SegmentEditPiece(text: "latte 很好", keys: "late cp3cl3", language: .zh, spaceBefore: true))
    #expect(whole.originalText == "喝 latte 很好")
    whole.replace(at: 0, with: "買")
    #expect(whole.text == "買 latte 很好")
    #expect(whole.characterRange(at: 1).lowerBound == 2)

    var glued = model("喝go", SegmentEditPiece(text: "go", keys: "go", language: .en, spaceBefore: false))
    #expect(glued.originalText == "喝go")
    for (index, text, expected) in [(0, "買", "買go"), (1, "good", "買 good"), (1, "狗", "買狗")] {
        glued.replace(at: index, with: text)
        #expect(glued.text == expected)
    }
}

@Test("ZS21: what leaving the page sends is the shown text, once, also after a prefix word", arguments: [false, true])
func zs21LeavingSendsTheShownText(locks: Bool) throws {
    let t = try Phone(bug.keys, [bug.model])
    if locks { try t.lock("這個") }
    #expect(t.session.commitComposition() == bug.shown)
    #expect(t.session.commitComposition() == nil && t.shown.isEmpty)
}
