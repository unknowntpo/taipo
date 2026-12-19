import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 061 PK1: a pick on the draft rail changes only the picked grain. Spec 057 Behavior 3's
// re-decode of the run after an edit and Spec 059 IR1–IR3 (near readings) are gone: no grain before
// or after the pick changes (no 「卡利→咖哩」 side effect).

private func makeSession() throws -> (CompositionSession, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-061-\(UUID().uuidString)")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: { false })
    return (session, dir)
}

private struct Missing: Error {}

/// Types `keys`, then shows the Key2Text sentence `text` for them.
private func generated(_ keys: String, _ text: String) throws -> (CompositionSession, URL) {
    let (s, dir) = try makeSession()
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
    guard s.insertGenerated([text], ifBuffer: keys), s.markedText == text else { throw Missing() }
    return (s, dir)
}

/// Replaces the first grain whose text is `old` with `new`.
private func replace(_ s: CompositionSession, _ old: String, with new: String) throws -> InlineDraft {
    let draft = try #require(s.inlineDraft())
    let index = try #require(draft.grains.firstIndex { $0.text == old }, "\(draft.grains.map(\.text))")
    let target = try #require(draft.target(at: index))
    guard case let .applied(after) = s.applyInlineEdit(target, .replace(new)) else { throw Missing() }
    return after
}

@Suite struct InlinePickOnlyTests {
    @Test("PK1: a pick changes only grain i: 有人眼界了嗎 眼→研 gives 有人研界了嗎 (no re-guess of 界), the keys never change, one undo restores")
    func pickChangesOnlyThatGrain() throws {
        let keys = "u.3bp6u03ru,4xk7a87"
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
        #expect(s.markedText == "有人眼界了嗎")
        let before = try #require(s.inlineDraft()).grains.map { "\($0.text)|\($0.keys)" }
        let after = try replace(s, "眼", with: "研")
        #expect(after.text == "有人研界了嗎", "\(after.text)")
        #expect(after.grains.map(\.text) == ["有", "人", "研", "界", "了", "嗎"])
        #expect(after.grains.map(\.keys) == ["u.3", "bp6", "u03", "ru,4", "xk7", "a87"], "every grain keeps its keys")
        #expect(s.buffer == keys)
        #expect(s.handle(.enter).commit == "有人研界了嗎")

        let (u, dirU) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dirU) }
        for ch in keys { _ = u.handle(ch == " " ? .space : .char(ch)) }
        _ = try replace(u, "眼", with: "研")
        let undone = try #require(u.undoInlineEdit())
        #expect(undone.grains.map { "\($0.text)|\($0.keys)" } == before, "one undo restores text and keys")
        #expect(u.undoInlineEdit() == nil, "one step only")
    }

    @Test("PK1: inside one Key2Text piece (abbreviated keys u.bpu0rxka) 言→研 gives 有人研戒了嗎: the other characters of the piece stay, the keys never change")
    func pickInsideOnePiece() throws {
        let keys = "u.bpu0rxka"
        let (s, dir) = try generated(keys, "有人言戒了嗎")
        defer { try? FileManager.default.removeItem(at: dir) }
        let after = try replace(s, "言", with: "研")
        #expect(after.text == "有人研戒了嗎", "\(after.text)")
        #expect(s.buffer == keys)
        #expect(s.undoInlineEdit()?.text == "有人言戒了嗎")
    }

    @Test("PK1: near readings (ru,4 / ru. / ru,) never pull the next character along: 言→研 keeps 戒; two picks in a row each change only their own grain")
    func nearReadingsStay() throws {
        for keys in ["u.3bp6u06ru,4xk7a87", "u.3bp6u06ru.xk7a87", "u.3bp6u06ru,xk7a87"] {
            let (s, dir) = try generated(keys, "有人言戒了嗎")
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(try replace(s, "言", with: "研").text == "有人研戒了嗎", "\(keys)")
            #expect(try replace(s, "戒", with: "究").text == "有人研究了嗎", "\(keys): the user picks 究 themselves")
            #expect(s.buffer == keys)
        }
    }
}
