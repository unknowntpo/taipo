import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Spec 043 KX63 and Spec 084 ZS22: a session made as `TaipoIMEApp/main.swift` makes it, so without
/// `keepsShownTextWhileEditing`. Backspace has the keys read again and a changed word is spaced as in v0.1.4.
/// This file does not name the parameter: it also builds on main 42de71e2, where every test here has to pass.
private final class MacDraft {
    let session: CompositionSession
    private let dir: URL
    var committed = ""

    init(_ keys: String = "", model: [String] = []) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-reread-\(UUID().uuidString)")
        session = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json")),
                                     isLearningEnabled: { false }, punctuationStyle: { .defaults }, wholeSentenceKey2Text: { true },
                                     isSecureInput: { false }, keepPunctuationInComposition: { true },
                                     preferMacPhysicalKeyboardPriors: { true }, spacesMixedText: true)
        type(keys)
        if !model.isEmpty { answer(model) }
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func press(_ key: Key) { committed += session.handle(key).commit ?? "" }
    func type(_ keys: String) { for ch in keys { press(ch == " " ? .space : Key.typed(String(ch))) } }
    @discardableResult func answer(_ texts: [String]) -> Bool { session.insertGenerated(texts, ifBuffer: session.key2TextInput) }

    /// What the user sees and can pick.
    var state: [String] { [session.buffer, session.markedText] + session.candidates.map { "\($0.text) \($0.source.rawValue)" } }
}

private let weather = (keys: "rup wu0 wu0 fu4cp3cl3", text: "今天天氣很好")

@Test("KX63: Backspace shows what the keys that are left give when they are typed: no text of the model stays", arguments: [
    ("su3cl3", "你好", 1), ("su3cl3", "你好", 2), ("su3cl3", "你好", 3), (weather.keys, weather.text, 1), (weather.keys, weather.text, 4),
    ("184184", "爸爸", 1),
])
func kx63BackspaceRereadsTheKeys(_ c: (keys: String, model: String, count: Int)) throws {
    let draft = try MacDraft(c.keys, model: [c.model])
    try #require(draft.session.markedText == c.model)
    for _ in 0 ..< c.count { draft.press(.backspace) }
    let typed = try MacDraft(String(c.keys.dropLast(c.count)))
    #expect(draft.state == typed.state)
}

@Test("KX63: 你好 without its last key is 你cl, as the rule engine reads it")
func kx63TheExampleOfTheReview() throws {
    let draft = try MacDraft("su3cl3", model: ["你好"])
    draft.press(.backspace)
    #expect(draft.session.markedText == "你cl")
}

@Test("KX63: a key deleted and typed again gives the rule engine's text, not the model's")
func kx63RetypedKey() throws {
    let draft = try MacDraft("su3cl3", model: ["妳好"])
    try #require(draft.session.markedText == "妳好")
    draft.press(.backspace)
    draft.type("3")
    #expect(draft.session.markedText == "你好")
    let typed = try MacDraft("su3cl3")
    #expect(draft.state == typed.state)
}

@Test("KX63: after Backspace the model's answer is the whole text, also before the deleted key")
func kx63LateAnswerRewritesTheTextBefore() throws {
    let draft = try MacDraft(weather.keys, model: [weather.text])
    draft.press(.backspace)
    #expect(draft.answer(["金天天氣很號"]))
    #expect(draft.session.markedText == "金天天氣很號")
}

@Test("KX63: a model text equal to an unfinished reading of the rule engine stays that candidate")
func kx63UnfinishedReadingStaysUnfinished() throws {
    let draft = try MacDraft("su3cl")
    let top = try #require(draft.session.candidates.first)
    try #require(top.source == .partial)
    draft.answer([top.text])
    #expect(draft.session.hasGeneratedForCurrentBuffer, "the answer was taken")
    #expect(draft.session.candidates.first?.text == top.text)
    #expect(draft.session.candidates.first?.source == .partial)
}

@Test("ZS22: LINE → line → LINE in the segment list: the space behind the word stays")
func zs22ThereAndBack() throws {
    let draft = try MacDraft("ru8 linei ", model: ["加LINE喔", "加line喔"])
    let session = draft.session
    for _ in 0 ..< 16 {
        draft.press(.left)
        if let cursor = session.segmentCursor, session.segmentKeys[..<cursor].joined().utf8.count == 4 { break }
    }
    try #require(session.segmentCursor != nil && session.markedText == "加LINE喔")
    for (text, expected) in [("line", "加 line 喔"), ("LINE", "加LINE 喔"), ("line", "加 line 喔")] {
        draft.press(.down)
        let row = try #require(session.currentCandidates.firstIndex { $0.text == text })
        #expect(session.select(row) == nil)
        #expect(session.markedText == expected)
    }
}

@Test("ZS22: results for the keys after a locked part are offered as the model wrote them")
func zs22ForcedResultsStayAsWritten() throws {
    let draft = try MacDraft("5k4ek7bug cp3s06vu. ", model: ["這個bug很難修"]), session = draft.session
    let prefix = try #require(session.allSegmentPrefixes.first { $0.text == "這個" })
    try #require(session.lockSegment(prefix))
    _ = session.insertForcedContinuations(["bug很貓狗"], for: try #require(session.segmentForcedDecodeRequest))
    #expect(session.candidates.contains { $0.text == "bug很貓狗" })
    #expect(!session.candidates.contains { $0.text == "bug 很貓狗" })
}

@Test("ZS22: the segment panel spaces 喝 and go by their languages, not by what the draft shows")
func zs22PanelSpacesByLanguage() throws {
    let draft = try MacDraft("ck ", model: ["喝"]), session = draft.session
    for key in [Key.left, .down, .char("1")] { draft.press(key) }
    for _ in 0 ..< 4 where session.segmentCursor != nil { draft.press(.right) }
    draft.type("go")
    draft.answer(["go"])
    try #require(session.markedText == "喝go" && session.buffer == "ck go" && draft.committed.isEmpty)
    let panel = SegmentCorrectionModel(snapshot: try #require(session.segmentEditSnapshot()), lexicon: nil)
    #expect(panel.originalText == "喝 go")
}
