import Foundation
import Testing
import TaipoCore
@testable import TaipoIME

/// Spec 040 test plan rows (`Cases/punctuation-cases.json`).
struct PunctuationCase: Decodable, CustomTestStringConvertible, Sendable {
    let id: String
    let name: String
    let given: String
    let expect: String
    /// Keys typed before the punctuation key (`parseKeys` script).
    let typed: String
    /// Text already in the client before anything is typed.
    let before: String
    /// False: the client reports no text before the cursor (`precedingCharacter` returns nil).
    var clientReports: Bool?
    /// The character AppKit reports for the punctuation key.
    let punct: String
    var halfWidth: Bool?
    var afterASCII: Bool?
    /// Everything sent to the client (typed keys and the punctuation key).
    let expectCommitted: String

    var testDescription: String { "\(id): \(name)" }

    var style: PunctuationStyle {
        PunctuationStyle(halfWidth: halfWidth ?? false, halfWidthAfterASCII: afterASCII ?? true)
    }

    static func load() throws -> [PunctuationCase] {
        let url = try #require(Bundle.module.url(forResource: "punctuation-cases", withExtension: "json", subdirectory: "Cases"))
        return try JSONDecoder().decode([PunctuationCase].self, from: Data(contentsOf: url))
    }
}

/// A session whose client is a string: committed text is appended, and the character before the
/// cursor is the last character of that string (or nil when the client reports nothing).
final class FakeClient {
    var text: String
    var reports: Bool
    var asked = 0

    init(text: String, reports: Bool = true) {
        self.text = text
        self.reports = reports
    }

    func attach(to session: CompositionSession) {
        session.precedingCharacter = { [unowned self] in
            asked += 1
            return reports ? text.last : nil
        }
    }

    @discardableResult
    func press(_ key: Key, in session: CompositionSession) -> Response {
        let response = session.handle(key)
        text += response.commit ?? ""
        if !response.consumed, case let .char(c) = key { text.append(c) }
        if !response.consumed, key == .space { text.append(" ") }
        return response
    }
}

func makePunctuationSession(_ style: PunctuationStyle) throws -> CompositionSession {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-pt-\(UUID().uuidString)/user.json")
    return CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: path),
                              isLearningEnabled: { true }, punctuationStyle: { style })
}

@Suite struct PunctuationTests {
/// PT2, PT3, PT5, PT6, PT8–PT11, PT14: one row per case in the test plan.
@Test(arguments: try PunctuationCase.load())
func punctuationCase(_ c: PunctuationCase) throws {
    let session = try makePunctuationSession(c.style)
    let client = FakeClient(text: c.before, reports: c.clientReports ?? true)
    client.attach(to: session)
    for key in parseKeys(c.typed) { client.press(key, in: session) }
    let response = client.press(.punctuation(try #require(c.punct.first)), in: session)
    #expect(response.consumed, "the punctuation key never reaches the app in Chinese mode")
    #expect(client.text == c.before + c.expectCommitted)
    #expect(session.buffer.isEmpty)
}

@Test("PT1: AppKit characters map to layout keys, punctuation keys, or other keys")
func classification() {
    for c in Punctuation.rows.map(\.key) { #expect(Key.typed(String(c)) == .punctuation(c)) }
    #expect(Punctuation.rows.count == 13)
    // The other side of the boundary: Zhuyin keys stay layout keys (Spec 002 I1), Shift letters stay letters.
    for c in ",.;/-aZ09" { #expect(Key.typed(String(c)) == .char(c)) }
    #expect(Key.typed(nil) == .other)
    #expect(Key.typed("<<") == .other)
}

@Test("PT1: the table is the Spec 040 table")
func table() {
    let expected: [(Character, String, String)] = [
        ("<", "，", ","), (">", "。", "."), ("?", "？", "?"), (":", "：", ":"), ("\"", "；", ";"),
        ("!", "！", "!"), ("(", "（", "("), (")", "）", ")"), ("[", "「", "["), ("]", "」", "]"),
        ("{", "『", "{"), ("}", "』", "}"), ("'", "、", "'"),
    ]
    #expect(Punctuation.rows.map { "\($0.key)\($0.full)\($0.half)" } == expected.map { "\($0.0)\($0.1)\($0.2)" })
}

@Test("PT3: after ↓ the highlighted candidate is committed before the punctuation")
func highlightedThenPunctuation() throws {
    let session = try makePunctuationSession(.defaults)
    for key in parseKeys("cl3{Down}{Down}") { _ = session.handle(key) }
    let second = try #require(session.displayCandidates.dropFirst().first)
    #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: second + "，"))
    // Positive control on the same keys without ↓: the first candidate.
    let first = try makePunctuationSession(.defaults)
    for key in parseKeys("cl3") { _ = first.handle(key) }
    #expect(first.handle(.punctuation("<")) == Response(consumed: true, commit: "好，"))
}

@Test("PT4: English mode passes punctuation keys to the app unchanged")
func englishModePassesThrough() throws {
    let session = try makePunctuationSession(.defaults)
    _ = session.toggleEnglishMode()
    for c in Punctuation.rows.map(\.key) {
        #expect(session.handle(.punctuation(c)) == Response(consumed: false, commit: nil))
    }
    // Positive control: the same session back in Chinese mode sends full-width.
    _ = session.toggleEnglishMode()
    #expect(session.handle(.punctuation("<")) == Response(consumed: true, commit: "，"))
}

@Test("PT7: the switches are stored in the shared domain with their defaults")
func settingsStored() throws {
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    #expect(PunctuationSettings.current(in: defaults) == PunctuationStyle(halfWidth: false, halfWidthAfterASCII: true))
    PunctuationSettings.setHalfWidth(true, in: defaults)
    PunctuationSettings.setHalfWidthAfterASCII(false, in: defaults)
    #expect(defaults.object(forKey: "punctuationHalfWidth") as? Bool == true)
    #expect(defaults.object(forKey: "punctuationHalfWidthAfterASCII") as? Bool == false)
    #expect(PunctuationSettings.current(in: defaults) == PunctuationStyle(halfWidth: true, halfWidthAfterASCII: false))
}

@Test("PT7: a session reads the switches on every punctuation key")
func settingsApplyAtOnce() throws {
    var style = PunctuationStyle.defaults
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-pt-\(UUID().uuidString)/user.json")
    let session = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: path),
                                     isLearningEnabled: { true }, punctuationStyle: { style })
    #expect(session.handle(.punctuation("<")).commit == "，")
    style.halfWidth = true
    #expect(session.handle(.punctuation("<")).commit == ",")
}

@Test("PT12: keys outside the table keep today's path (commit, then the key goes to the app)")
func otherKeysUnchanged() throws {
    for c in "@#$%^&*_+=~|\\`" { #expect(Key.typed(String(c)) == .other) }
    let session = try makePunctuationSession(.defaults)
    for key in parseKeys("cl3") { _ = session.handle(key) }
    #expect(session.handle(.other) == Response(consumed: false, commit: "好"))
    // Positive control: a table key on the same composition is consumed and sends full-width.
    for key in parseKeys("cl3") { _ = session.handle(key) }
    #expect(session.handle(.punctuation("!")) == Response(consumed: true, commit: "好！"))
}

@Test("PT13: a missing domain or a value of the wrong type means the defaults")
func settingsFallback() throws {
    #expect(PunctuationSettings.current(in: nil) == .defaults)
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    defaults.set("yes", forKey: "punctuationHalfWidth")
    defaults.set("no", forKey: "punctuationHalfWidthAfterASCII")
    #expect(PunctuationSettings.current(in: defaults) == .defaults)
    // Positive control on the same domain: stored Booleans are read.
    defaults.set(true, forKey: "punctuationHalfWidth")
    #expect(PunctuationSettings.current(in: defaults).halfWidth)
}

@Test("PT15: the client is asked only when nothing is composing and the trial switch decides")
func clientAskedOnlyWhenNeeded() throws {
    let cases: [(PunctuationStyle, String, Int)] = [
        (.defaults, "", 1),
        (.defaults, "all", 0),
        (PunctuationStyle(halfWidth: false, halfWidthAfterASCII: false), "", 0),
        (PunctuationStyle(halfWidth: true, halfWidthAfterASCII: true), "", 0),
    ]
    for (style, typed, asked) in cases {
        let session = try makePunctuationSession(style)
        let client = FakeClient(text: "x")
        client.attach(to: session)
        for key in parseKeys(typed) { client.press(key, in: session) }
        client.press(.punctuation("<"), in: session)
        #expect(client.asked == asked, "style \(style), typed \(typed)")
    }
}
}
