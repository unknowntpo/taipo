import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 043 Behavior 9, 10, 12: the session side of Key2Text. No model and no helper here.

private func makeSession(_ keys: String) throws -> CompositionSession {
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-043-\(UUID().uuidString)/user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults })
    for key in parseKeys(keys) { _ = session.handle(key) }
    return session
}

@Suite struct Key2TextSessionTests {
    @Test("KX9: the Key2Text switch defaults to off and round-trips through a preferences domain")
    func switchRoundTrip() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(Key2TextSettings.isEnabled(in: defaults) == false)
        Key2TextSettings.setEnabled(true, in: defaults)
        #expect(Key2TextSettings.isEnabled(in: defaults) == true)
        #expect(defaults.object(forKey: "typingExperimentalKey2Text") as? Bool == true)
        Key2TextSettings.setEnabled(false, in: defaults)
        #expect(Key2TextSettings.isEnabled(in: defaults) == false)
        // A wrong type means the default.
        defaults.set("yes", forKey: Key2TextSettings.enabledKey)
        #expect(Key2TextSettings.isEnabled(in: defaults) == false)
    }

    @Test("KX10: insertGenerated puts the text first as one generated segment over the buffer; Enter commits it")
    func insertsFirst() throws {
        let session = try makeSession("u{Space}b06d83y94")
        let buffer = session.buffer
        let before = session.candidates.map(\.text)
        #expect(!before.contains("模型文字"))
        #expect(session.insertGenerated("模型文字", ifBuffer: buffer))
        #expect(session.candidates.first?.text == "模型文字")
        #expect(session.candidates.first?.source == .generated)
        #expect(session.candidates.first?.language == .zh)
        #expect(session.candidates.dropFirst().map(\.text) == before)
        #expect(session.markedText == "模型文字")
        #expect(session.segmentTexts == ["模型文字"])
        #expect(session.handle(.enter).commit == "模型文字")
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

    @Test("KX12: shouldConvert is true for a Chinese first candidate and false for an English one")
    func policy() throws {
        let chinese = try makeSession("u{Space}b06d83y94")
        #expect(chinese.candidates.first?.language == .zh)
        #expect(Key2TextPolicy.shouldConvert(chinese))
        let english = try makeSession("consumer")
        #expect(english.candidates.first?.language == .en)
        #expect(!Key2TextPolicy.shouldConvert(english))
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
        let session = try makeSession("su3")
        let before = session.candidates
        #expect(!session.insertGenerated("", ifBuffer: session.buffer))
        #expect(!session.insertGenerated(before[0].text, ifBuffer: session.buffer))
        #expect(session.candidates == before)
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
