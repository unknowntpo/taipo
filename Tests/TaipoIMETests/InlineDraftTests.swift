import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 057 Behavior 1–7: the iOS 1.1 draft rail. `CompositionSession` owns the only writable
// draft; every edit goes through `applyInlineEdit` and is pinned in place.

private func makeSession(secure: @escaping () -> Bool = { false }) throws -> (CompositionSession, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-057-\(UUID().uuidString)")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: secure)
    return (session, dir)
}

private func type(_ keys: String, into s: CompositionSession) {
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
}

/// `今天有 meeting` from Key2Text for `rup wu0 u.3meeting`.
private func meetingDraft() throws -> (CompositionSession, URL) {
    let (s, dir) = try makeSession()
    let keys = "rup wu0 u.3meeting"
    type(keys, into: s)
    _ = s.insertGenerated(["今天有 meeting"], ifBuffer: keys)
    #expect(s.markedText == "今天有 meeting")
    return (s, dir)
}

private struct Missing: Error {}
private func tgt(_ s: CompositionSession, _ i: Int) throws -> InlineEditTarget {
    guard let t = s.inlineDraft()?.target(at: i) else { throw Missing() }
    return t
}
private func tgt(_ d: InlineDraft, _ i: Int) throws -> InlineEditTarget {
    guard let t = d.target(at: i) else { throw Missing() }
    return t
}

private func applied(_ result: InlineEditResult) -> InlineDraft? {
    if case let .applied(draft) = result { return draft }
    return nil
}

@Suite struct InlineDraftTests {
    @Test("DR1: Chinese splits into one grain per character; an English word and digits stay whole; separators rebuild markedText")
    func grains() throws {
        let (s, dir) = try meetingDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = try #require(s.inlineDraft())
        #expect(draft.grains.map(\.text) == ["今", "天", "有", "meeting"])
        #expect(draft.grains.map(\.keys) == ["rup ", "wu0 ", "u.3", "meeting"])
        #expect(draft.grains.map { $0.text + $0.separatorAfter }.joined() == s.markedText)
        #expect(s.markedText == "今天有 meeting" && s.buffer == "rup wu0 u.3meeting", "reading the draft changes nothing")

        for keys in ["0912345678", "v5"] {
            let (d, dir2) = try makeSession()
            defer { try? FileManager.default.removeItem(at: dir2) }
            type(keys, into: d)
            let grains = try #require(d.inlineDraft()).grains
            #expect(grains.map(\.text) == [d.markedText], "\(keys) stays one grain: \(grains.map(\.text))")
        }
    }

    @Test("DR2: replace changes only the target grain, bumps the revision, and an old target is stale")
    func replaceOnlyTarget() throws {
        let (s, dir) = try meetingDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = try #require(s.inlineDraft())
        let t1 = try tgt(draft, 1)
        let target = t1
        let after = try #require(applied(s.applyInlineEdit(target, .replace("添"))))
        #expect(after.text == "今添有 meeting")
        #expect(after.grains.map(\.text) == ["今", "添", "有", "meeting"])
        #expect(after.grains[1].isEdited && !after.grains[0].isEdited && !after.grains[2].isEdited)
        #expect(after.revision > draft.revision)
        #expect(s.applyInlineEdit(target, .replace("田")) == .stale, "a tap from the earlier opening is stale")
        #expect(s.markedText == "今添有 meeting")
        let t2 = try tgt(after, 3)
        #expect(s.applyInlineEdit(t2, .replace("Meeting")) != .stale)
        #expect(s.markedText == "今添有 Meeting")
    }

    @Test("DR3: after an edit, typing more keys keeps every earlier grain and its keys; Enter sends the edited text")
    func continueTypingKeepsEdit() throws {
        let (s, dir) = try meetingDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        let draft = try #require(s.inlineDraft())
        let t3 = try tgt(draft, 1)
        _ = try #require(applied(s.applyInlineEdit(t3, .replace("添"))))
        let before = try #require(s.inlineDraft()).grains.map { "\($0.text)|\($0.keys)" }
        type("ji3", into: s)
        #expect(s.markedText.hasPrefix("今添有 meeting"), "\(s.markedText)")
        let now = try #require(s.inlineDraft()).grains.map { "\($0.text)|\($0.keys)" }
        #expect(Array(now.prefix(before.count)) == before, "\(now)")
        #expect(now.count > before.count)
        let commit = s.handle(.enter).commit
        #expect(commit?.hasPrefix("今添有 meeting") == true, "\(commit ?? "nil")")
    }

    @Test("DR3: an unfinished last syllable stays the tail after an edit, so the next key completes it")
    func unfinishedTailCompletes() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        type("rup wu0 u.", into: s)
        let draft = try #require(s.inlineDraft())
        let index = try #require(draft.grains.firstIndex { $0.text == "天" }, "\(draft.grains.map(\.text))")
        let t = try tgt(draft, index)
        _ = try #require(applied(s.applyInlineEdit(t, .replace("添"))))
        type("3", into: s)
        #expect(s.markedText.hasPrefix("今添"), "\(s.markedText)")
        #expect(s.markedText.hasSuffix("有"), "the tail `u.` + `3` decodes as 有: \(s.markedText)")
        #expect(s.buffer == "rup wu0 u.3")
    }

    @Test("DR4: a late model result never overwrites an edit (same keys included); undo is one step and expires on the next key")
    func lateModelAndUndo() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = "xuvu0mup"
        type(keys, into: s)
        let requestRevision = s.draftRevision
        #expect(s.insertGenerated(["立顯語音"], ifBuffer: keys, ifRevision: requestRevision))
        let draft = try #require(s.inlineDraft())
        let lateRevision = s.draftRevision
        let t4 = try tgt(draft, 1)
        _ = try #require(applied(s.applyInlineEdit(t4, .replace("現"))))
        #expect(s.markedText == "立現語音")
        #expect(!s.insertGenerated(["立顯語音"], ifBuffer: keys, ifRevision: lateRevision), "old revision")
        #expect(!s.insertGenerated(["立顯語音"], ifBuffer: keys), "keys alone also refused: the draft is pinned")
        #expect(s.markedText == "立現語音")
        #expect(s.canUndoInlineEdit)
        #expect(s.undoInlineEdit()?.text == "立顯語音")
        #expect(s.undoInlineEdit() == nil, "one step only")
        let t5 = try tgt(s, 1)
        _ = try #require(applied(s.applyInlineEdit(t5, .replace("現"))))
        type("u", into: s)
        #expect(!s.canUndoInlineEdit && s.undoInlineEdit() == nil, "a key after the edit ends undo")
    }

    @Test("DR7: delete removes the grain and exactly its keys; Secure Input and punctuation are invalid")
    func deleteAndGuards() throws {
        let (s, dir) = try meetingDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t13 = try tgt(s, 1)
        let after = try #require(applied(s.applyInlineEdit(t13, .delete)))
        #expect(after.text == "今有 meeting")
        #expect(after.grains.map(\.keys) == ["rup ", "u.3", "meeting"])
        #expect(s.buffer == "rup u.3meeting")
        let t14 = try tgt(after, 0)
        #expect(s.applyInlineEdit(t14, .replace(" ")) == .invalid)

        var secure = false
        let (g, dir2) = try makeSession(secure: { secure })
        defer { try? FileManager.default.removeItem(at: dir2) }
        type("rup wu0 ", into: g)
        let t15 = try tgt(g, 0)
        let target = t15
        secure = true
        #expect(g.applyInlineEdit(target, .replace("金")) == .invalid)
        #expect(g.inlineDraft() == nil)
    }

    @Test("DR16: a Key2Text piece with several English words and Chinese characters splits so every grain owns its keys; a pick on Exampen changes only that grain")
    func mixedPieceSplit() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = "rup wu0 u.3i this is a good exampen"
        type(keys, into: s)
        _ = s.insertGenerated(["今天有 i this is a good Exampen"], ifBuffer: keys)
        let shown = s.markedText
        #expect(shown == "今天有 i this is a good Exampen")
        let draft = try #require(s.inlineDraft())
        #expect(draft.grains.map(\.text) == ["今", "天", "有", "i", "this", "is", "a", "good", "Exampen"])
        #expect(draft.grains.map { $0.text + $0.separatorAfter }.joined() == shown)
        #expect(s.markedText == shown && s.buffer == keys, "reading the draft changes nothing")

        let index = try #require(draft.grains.firstIndex { $0.text == "Exampen" })
        #expect(draft.grains[index].keys.trimmingCharacters(in: .whitespaces) == "exampen")
        _ = try #require(applied(s.applyInlineEdit(try tgt(draft, index), .replace("example"))))
        #expect(s.markedText == "今天有 i this is a good example", "the context is kept: \(s.markedText)")
        #expect(s.buffer == keys, "the keys never change")
    }

}
