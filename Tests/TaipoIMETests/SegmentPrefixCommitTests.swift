import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 062: segment lock. The Key2Text sentences are the shipped v4.2 model's answers
// (`taipo trace … --model iOS/Vendor/key2text-v4 --domain ios --profile ios`, 2026-12-17), fed with
// `insertGenerated`, so no CoreML is needed here.

private final class Box { var isOn = true }

private func makeSession(wholeSentence: @escaping () -> Bool = { true }) throws -> (CompositionSession, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-062-\(UUID().uuidString)")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: wholeSentence, isSecureInput: { false }, keepsShownTextWhileEditing: true)
    return (session, dir)
}

private struct Missing: Error {}

private func type(_ s: CompositionSession, _ keys: String) {
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
}

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

/// A session on the bundled lexicon's rows for the characters of the SP13 sentences: hundreds of drafts, or
/// one of hundreds of keys, decode quickly.
private func makeSmallSession() throws -> (CompositionSession, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-062-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let en = dir.appendingPathComponent("en.tsv")
    try "the\t100\n".write(to: en, atomically: true, encoding: .utf8)
    let lexicon = try Lexicon(zhURL: fixtures.appendingPathComponent("segment-prefix-slips-zh.tsv"), enURL: en)
    let decoder = try Decoder(lexicon: lexicon, userDictionaryURL: dir.appendingPathComponent("user.json"))
    return (CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                               wholeSentenceKey2Text: { true }, isSecureInput: { false }, keepsShownTextWhileEditing: true), dir)
}

/// Types `keys`, then shows the Key2Text sentences `texts` for them.
private func generated(_ keys: String, _ texts: [String]) throws -> (CompositionSession, URL) {
    let (s, dir) = try makeSession()
    type(s, keys)
    _ = s.insertGenerated(texts, ifBuffer: keys)  // false when the draft already shows it
    guard s.markedText == texts[0] else { throw Missing() }
    return (s, dir)
}

/// The prefix and the rest are exactly the shown part after `locked`, with one space between them where
/// English touches Chinese or English, and nothing where Chinese touches Chinese.
private func joins(_ p: SegmentPrefixCandidate, to shown: String, after locked: String = "") -> Bool {
    let spaced = p.text.last?.isASCII == true || p.tailText.first?.isASCII == true
    return !p.text.isEmpty && !p.tailText.isEmpty && locked + p.text + (spaced ? " " : "") + p.tailText == shown
}

private extension CompositionSession {
    func prefix(_ text: String) throws -> SegmentPrefixCandidate {
        try #require(allSegmentPrefixes.first { $0.text == text }, "\(text) not in \(allSegmentPrefixes.map(\.text))")
    }
}

private let weiKeys = "ji3q/6u.3cj;654jo3"
private let weiSentences = ["我朋友黃志偉", "我朋友黃智偉"]
private let thingsKeys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04"
private let things = "之前的東西在那沒有上線", otherThings = "之前的東西在那沒有上限"
/// The model's second sentence: another text in the part the tests lock.
private let thingsSentences = [things, "之前的東西在哪沒有上線"]

@Suite struct SegmentPrefixCommitTests {
    /// The owner's two sentences and a few shapes: the ends of the first 3 words, longest first, then the first
    /// character. Every one of them can be locked, and the rest follows the same rule.
    @Test("SP1: the owner's sentence offers 今天下班之後, 今天下班, 今天; fewer words give fewer; nothing longer, nothing across punctuation, never the whole sentence")
    func prefixWordsLongestFirst() throws {
        let cases: [(keys: String, text: String, offered: [String])] = [
            ("rup wu0 vu8410 5 c.4dk3u3u fu3fm4bar", "今天下班之後可以一起去 bar", ["今天下班之後", "今天下班", "今天", "今"]),
            ("rup wu0 vu8420 dk3u3u fu3fm4bar", "今天下單可以一起去 bar", ["今天下單可以", "今天下單", "今天", "今"]),
            ("rup wu0 ", "今天", ["今"]),
            ("rup wu0 vu8410 ", "今天下班", ["今天", "今"]),
            ("rup wu0 vu8410 5 c.4", "今天下班之後", ["今天下班", "今天", "今"]),
            ("e; e; cji6tj reass d042l4", "剛剛活出 reass 看到", ["剛剛活出 reass", "剛剛活出", "剛剛", "剛"]),
            ("taipo test u vu84", "taipo test 一下", ["taipo test", "taipo"]),
        ]
        for c in cases {
            let (s, dir) = try generated(c.keys, [c.text])
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(s.segmentPrefixCandidates().map(\.text) == c.offered, "\(c.text)")
            for text in c.offered {
                let p = try #require(s.segmentPrefixCandidates().first { $0.text == text })
                #expect(joins(p, to: c.text) && s.lockSegment(p), "\(text)")
                #expect(s.markedText == c.text && s.buffer == c.keys && s.candidates.first?.text == p.tailText, "\(text)")
                _ = s.handle(.backspace)
                #expect(s.segmentLockCount == 0 && s.markedText == c.text)
            }
        }
        // After a lock the rest has the same rule: what was too long before is now offered.
        let (s, dir) = try generated(cases[0].keys, [cases[0].text])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try #require(s.segmentPrefixCandidates().first { $0.text == "今天" })))
        #expect(s.segmentPrefixCandidates().map(\.text) == ["下班之後可以", "下班之後", "下班", "下"])
        // Typed punctuation ends the part that can be cut.
        let (t, dirT) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dirT) }
        type(t, "rup wu0 vu8410 ")
        for ch in "？" { _ = t.handle(.punctuation(ch)) }
        #expect(t.segmentPrefixCandidates().allSatisfy { !$0.text.contains("？") }, "\(t.segmentPrefixCandidates())")
    }

    @Test("SP1: prefix words come from the shown sentence at word boundaries with exact keys: the first 3, longest first, and the first character last; 「checku下」 gives none; a space between English and Chinese is a boundary")
    func prefixWordsAtWordBoundaries() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.segmentPrefixCandidates().map(\.text) == ["我朋友黃", "我朋友", "我"])
        let list = s.allSegmentPrefixes
        #expect(list.map(\.text) == ["我", "我朋友", "我朋友黃", "我朋友黃志"])
        #expect(list.map(\.tailText) == ["朋友黃志偉", "黃志偉", "志偉", "偉"])
        #expect(list.map(\.keyCount) == [3, 9, 13, 15])
        #expect(s.allSegmentPrefixes == list, "cached per revision")

        // 朋友 is one word: its first character comes last.
        #expect(s.lockSegment(try s.prefix("我")))
        #expect(s.segmentPrefixCandidates().map(\.text) == ["朋友黃志", "朋友黃", "朋友", "朋"])

        let (c, dirC) = try generated("checku vu84", ["checku下", "check一下"])
        defer { try? FileManager.default.removeItem(at: dirC) }
        #expect(c.segmentPrefixCandidates().isEmpty, "English glued to Chinese is ambiguous")

        let (t, dirT) = try generated("taipo u vu84", ["taipo 一下", "taipo一下"])
        defer { try? FileManager.default.removeItem(at: dirT) }
        #expect(t.segmentPrefixCandidates().map(\.text) == ["taipo"], "一下 is one word")

        let (one, dirOne) = try generated("jo3", ["偉"])
        defer { try? FileManager.default.removeItem(at: dirOne) }
        #expect(one.segmentPrefixCandidates().isEmpty, "one grain: nothing to split")
    }

    @Test("LK1: a lock changes neither the keys nor the text on screen, sends nothing, and leaves the rest as candidate #1; two locks add up; a stale prefix is refused")
    func lockKeepsEverythingOnScreen() throws {
        for (keys, texts) in [(weiKeys, weiSentences), ("ji3tlunch", ["我 tlunch"]), ("taipo u vu84", ["taipo 一下"]),
                              ("ji3q/6u.3", ["我朋友"])] {
            let count = try { () -> Int in
                let (s, dir) = try generated(keys, texts)
                defer { try? FileManager.default.removeItem(at: dir) }
                return s.allSegmentPrefixes.count
            }()
            #expect(count > 0, "\(keys)")
            for n in 0 ..< count {
                let (s, dir) = try generated(keys, texts)
                defer { try? FileManager.default.removeItem(at: dir) }
                let p = s.allSegmentPrefixes[n]
                #expect(joins(p, to: texts[0]), "\(p)")
                #expect(s.lockSegment(p), "\(p.text)")
                #expect(s.buffer == keys)
                #expect(s.markedText == texts[0], "\(p.text)")
                #expect(s.candidates.first?.text == p.tailText, "\(p.text)")
                #expect(s.segmentLockCount == 1)
                #expect(!s.canUndoInlineEdit, "a lock is not an edit")
                #expect(!s.lockSegment(p), "a stale prefix is refused")
                #expect(s.handle(.enter).commit == texts[0], "\(p.text)")
            }
        }

        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友")))
        #expect(s.lockSegment(try s.prefix("黃")))
        #expect(s.segmentLockCount == 2)
        #expect(s.markedText == weiSentences[0])
        #expect(s.candidates.first?.text == "志偉")
        #expect(s.segmentForcedDecodeRequest?.prefix == "我朋友黃")
        let grains = try #require(s.inlineDraft()).grains
        #expect(grains.map(\.text) == ["我", "朋", "友", "黃", "志", "偉"], "every character can still be changed")
        #expect(grains.map(\.keys) == ["ji3", "q/6", "u.3", "cj;6", "54", "jo3"])
    }

    @Test("LK1: through the bridge a lock writes no text to the host and the marked text stays the whole sentence")
    func lockSendsNothingToTheHost() throws {
        final class Host: TextTarget {
            var text = "", marked = "", shown: [String] = []
            func insert(_ string: String) { text += string; marked = "" }
            func setMarked(_ string: String) { marked = string; shown.append(text + marked) }
            func unmark() { text += marked; marked = "" }
            func deleteBackward() { if !text.isEmpty { text.removeLast() } }
            func moveCursor(by offset: Int) {}
        }
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = Host(), bridge = KeyboardBridge(session: s, target: host)
        for ch in thingsKeys { bridge.press(ch == " " ? .space : .char(ch)) }
        _ = bridge.insertGenerated(thingsSentences, ifBuffer: thingsKeys)  // false when the draft already shows it
        try #require(host.marked == things)
        host.shown = []
        #expect(bridge.lockSegment(try s.prefix("之前的東西在那沒有")))
        #expect(host.text.isEmpty && host.marked == things)
        _ = bridge.insertForcedContinuations(["上限"], for: try #require(s.segmentForcedDecodeRequest))
        #expect(bridge.session.candidates.map(\.text).prefix(2) == ["上限", "上線"])
        #expect(host.shown.allSatisfy { $0 == things || $0 == otherThings } && host.marked == otherThings, "\(host.shown)")
        bridge.tapCandidate(1)
        #expect(host.text == things && host.marked.isEmpty)
    }

    @Test("LK2: a pause, an ordinary result and more keys never change the locked text")
    func lockedTextNeverChanges() throws {
        let (s, dir) = try generated(weiKeys, ["我朋友黃智偉"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友黃智")))
        _ = s.deepen()
        #expect(s.markedText == "我朋友黃智偉")
        for ch in "u4su3cl3ji3" {
            type(s, String(ch))
            #expect(s.markedText.hasPrefix("我朋友黃智"), "\(s.markedText)")
            _ = s.deepen()
            #expect(s.markedText.hasPrefix("我朋友黃智"), "\(s.markedText)")
        }
        s.stopForcingLockedPrefix()
        #expect(s.segmentForcedDecodeRequest == nil)
        #expect(s.insertGenerated(["偉義你好我"], ifBuffer: s.key2TextInput))
        #expect(s.markedText == "我朋友黃智偉義你好我")
    }

    @Test("LK3: Backspace right after a lock unlocks it and keeps text and keys, the latest lock first; after 4 new keys it deletes those 4 first, then unlocks, then deletes a key")
    func backspaceUnlocks() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = s.segmentPrefixCandidates().map(\.text), sentences = s.candidates.map(\.text)
        #expect(s.lockSegment(try s.prefix("我朋友")))
        let once = s.candidates.map(\.text)
        #expect(s.lockSegment(try s.prefix("黃")))
        _ = s.insertForcedContinuations(["智偉"], for: try #require(s.segmentForcedDecodeRequest))
        _ = s.handle(.backspace)
        #expect(s.segmentLockCount == 1)
        #expect(s.markedText == weiSentences[0] && s.buffer == weiKeys)
        #expect(s.candidates.map(\.text) == once)
        #expect(s.segmentForcedDecodeRequest?.prefix == "我朋友")
        _ = s.handle(.backspace)
        #expect(s.segmentLockCount == 0)
        #expect(s.markedText == weiSentences[0] && s.buffer == weiKeys)
        #expect(s.candidates.map(\.text) == sentences)
        #expect(s.segmentPrefixCandidates().map(\.text) == before)
        #expect(s.segmentForcedDecodeRequest == nil)

        #expect(s.lockSegment(try s.prefix("我朋友")))
        type(s, "su3c")
        for left in [3, 2, 1, 0] {
            _ = s.handle(.backspace)
            #expect(s.buffer.count == weiKeys.count + left)
            #expect(s.segmentLockCount == 1, "\(left) new keys left")
            #expect(s.markedText.hasPrefix("我朋友"))
        }
        #expect(s.markedText == weiSentences[0], "back at the lock: what was shown then")
        #expect(s.candidates.map(\.text) == once)
        _ = s.handle(.backspace)
        #expect(s.segmentLockCount == 0 && s.buffer == weiKeys && s.markedText == weiSentences[0])
        _ = s.handle(.backspace)
        #expect(s.buffer == String(weiKeys.dropLast()))
    }

    @Test("LK4: a locked character can still be changed on the draft rail; the change survives more keys and decodes, undo brings the lock back, and Backspace after the change deletes keys")
    func lockedCharactersCanBeChanged() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友黃志")))
        func change(_ text: String, to new: String) throws {
            let draft = try #require(s.inlineDraft())
            let index = try #require(draft.grains.firstIndex { $0.text == text })
            guard case .applied = s.applyInlineEdit(InlineEditTarget(revision: draft.revision, grainIndex: index, grain: draft.grains[index]),
                                                    .replace(new)) else { throw Missing() }
        }
        try change("志", to: "智")
        #expect(s.markedText == "我朋友黃智偉" && s.buffer == weiKeys)
        #expect(s.undoInlineEdit() != nil)
        #expect(s.markedText == weiSentences[0])
        #expect(s.segmentLockCount == 1, "undo brings the lock back")
        _ = s.handle(.backspace)
        #expect(s.segmentLockCount == 0 && s.buffer == weiKeys)

        #expect(s.lockSegment(try s.prefix("我朋友黃志")))
        try change("志", to: "智")
        type(s, "u4")
        let request = try #require(s.segmentForcedDecodeRequest)
        #expect(request.prefix == "我朋友黃智偉")
        _ = s.insertForcedContinuations(["義"], for: request)
        #expect(s.markedText == "我朋友黃智偉義")
        _ = s.handle(.backspace)
        #expect(s.buffer == weiKeys + "u", "Backspace deletes a key, it never takes the change back")
        #expect(s.markedText.hasPrefix("我朋友黃智"))
    }

    @Test("LK4: after a lock and a change the whole sentence is fixed: Backspace decodes only the last character again")
    func backspaceAfterAChangeKeepsTheRest() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友黃")))
        let draft = try #require(s.inlineDraft())
        let index = try #require(draft.grains.firstIndex { $0.text == "友" })
        let target = try #require(draft.target(at: index))
        guard case .applied = s.applyInlineEdit(target, .replace("有")) else { throw Missing() }
        _ = s.handle(.backspace)
        #expect(s.buffer == String(weiKeys.dropLast()) && s.markedText.hasPrefix("我朋有黃志"), "\(s.markedText)")
        #expect(s.segmentForcedDecodeRequest?.prefix == "我朋有黃志")
    }

    @Test("LK5: after a lock a candidate, Enter, punctuation and leaving the field each send the whole sentence once")
    func everythingIsSentOnce() throws {
        for finish in ["candidate", "enter", "punct", "leave"] {
            let (s, dir) = try generated(weiKeys, weiSentences)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(s.lockSegment(try s.prefix("我朋友黃")))
            var sent: String?
            switch finish {
            case "candidate": sent = s.select(0)
            case "enter": sent = s.handle(.enter).commit
            case "punct": sent = s.handle(.punctuation(",")).commit
            default: sent = s.commitComposition()
            }
            #expect(sent == weiSentences[0] + (finish == "punct" ? "," : ""), "\(finish)")
            #expect(s.buffer.isEmpty && s.markedText.isEmpty, "\(finish)")
            #expect(s.commitComposition() == nil, "\(finish): nothing is left to send")
        }
    }

    @Test("SP3: the same forced result changes nothing; a different one replaces the shown tail, which is offered next (Spec 069 SH18); one with more characters is only offered; ji3tlunch keeps tlunch (known limit)")
    func forcedResultReplacesTheShownTail() throws {
        let (s, dir) = try generated(thingsKeys, thingsSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        let locked = "之前的東西在那沒有"
        #expect(s.lockSegment(try s.prefix(locked)))
        let request = try #require(s.segmentForcedDecodeRequest)
        let before = s.candidates.map(\.text)
        let revision = s.draftRevision
        #expect(!s.insertForcedContinuations(["上線"], for: request))
        #expect(s.candidates.map(\.text) == before)
        #expect(s.draftRevision == revision)
        #expect(s.insertForcedContinuations(["上限", "上線"], for: request))
        #expect(s.markedText == otherThings && s.lockedText == locked && s.buffer == thingsKeys)
        #expect(Array(s.candidates.map(\.text).prefix(2)) == ["上限", "上線"])
        _ = s.handle(.backspace)
        #expect(s.markedText == things && s.segmentLockCount == 0)
        #expect(s.lockSegment(try s.prefix(locked)))
        #expect(s.insertForcedContinuations(["上一線"], for: try #require(s.segmentForcedDecodeRequest)))
        #expect(s.markedText == things && Array(s.candidates.map(\.text).prefix(2)) == ["上線", "上一線"])

        let (l, dirL) = try generated("ji3tlunch", ["我 tlunch", "我 flunch"])
        defer { try? FileManager.default.removeItem(at: dirL) }
        #expect(l.lockSegment(try l.prefix("我")))
        let r = try #require(l.segmentForcedDecodeRequest)
        #expect(r.tailKeys == "tlunch")
        _ = l.insertForcedContinuations([" tlunch", "超unch"], for: r)
        #expect(l.markedText == "我 tlunch")
        #expect(l.candidates.map(\.text).contains("超unch"))
    }

    @Test("SP4: the forced decode sees all keys and is forced to the locked text; after one more key its result becomes #1; a stale request writes nothing")
    func forcedRequestUsesTheWholeKeys() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.segmentForcedDecodeRequest == nil, "nothing is locked")
        #expect(s.lockSegment(try s.prefix("我")))
        let request = try #require(s.segmentForcedDecodeRequest)
        #expect(request == SegmentForcedDecodeRequest(keys: weiKeys, prefix: "我", tailKeys: "q/6u.3cj;654jo3",
                                                      revision: s.draftRevision))
        #expect(s.hasGeneratedForCurrentBuffer, "the shown tail counts as this clause's result")

        type(s, "u4")
        #expect(!s.hasGeneratedForCurrentBuffer)
        let next = try #require(s.segmentForcedDecodeRequest)
        #expect(next.keys == weiKeys + "u4")
        #expect(!s.insertForcedContinuations(["朋友黃志偉"], for: request), "stale: the draft has more keys")
        #expect(s.insertForcedContinuations(["朋友黃志偉義", "朋友黃智偉義"], for: next))
        #expect(s.markedText == "我朋友黃志偉義")

        let (t, dirT) = try generated("taipo u vu84", ["taipo 一下"])
        defer { try? FileManager.default.removeItem(at: dirT) }
        #expect(t.lockSegment(try t.prefix("taipo")))
        let tr = try #require(t.segmentForcedDecodeRequest)
        #expect(tr.prefix == "taipo", "the forced prefix drops the trailing space")
        #expect(tr.keys == "taipo u vu84")
        #expect(!t.insertForcedContinuations([" 一下"], for: tr), "a leading space is the one after the locked word")
        #expect(t.markedText == "taipo 一下")
    }

    @Test("SP5: Enter, punctuation, Esc and an emptied draft leave no lock behind")
    func lockLifetime() throws {
        for finish in ["enter", "punct", "escape", "backspace"] {
            let (s, dir) = try generated(weiKeys, weiSentences)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(s.lockSegment(try s.prefix("我朋友黃志")))
            #expect(s.hasSegmentLock)
            switch finish {
            case "enter": _ = s.handle(.enter)
            case "punct": _ = s.handle(.punctuation(","))
            case "escape": while !s.buffer.isEmpty { _ = s.handle(.escape) }
            default: while !s.buffer.isEmpty { _ = s.handle(.backspace) }
            }
            #expect(!s.hasSegmentLock, "\(finish)")
            type(s, "ji3")
            #expect(s.segmentForcedDecodeRequest == nil, "\(finish)")
        }
    }

    private static let longKeys = weiKeys + "ji3ji3"
    private static let longSentence = "我朋友黃志偉我我"

    /// A 24-key draft with 我朋友黃志 locked, and the switch that the keyboard turns off when the model stops.
    private func lockedLongDraft() throws -> (s: CompositionSession, model: Box, dir: URL) {
        let model = Box()
        let (s, dir) = try makeSession(wholeSentence: { model.isOn })
        type(s, Self.longKeys)
        _ = s.insertGenerated([Self.longSentence], ifBuffer: Self.longKeys)
        #expect(s.markedText == Self.longSentence)
        #expect(s.lockSegment(try s.prefix("我朋友黃志")))
        return (s, model, dir)
    }

    @Test("LK6: the model stops while a part is locked: no key sends anything early, Backspace still goes back to the lock and takes it back, and the whole sentence is sent once")
    func nothingIsSentEarlyWhileTheModelIsStopped() throws {
        let (s, model, dir) = try lockedLongDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.isOn = false
        let more = "ji3 su3cl3 a87 "
        for ch in more {
            let r = s.handle(ch == " " ? .space : .char(ch))
            #expect(r.consumed && r.commit == nil, "\(ch) sent \(r.commit ?? "nil")")
            #expect(s.markedText.hasPrefix("我朋友黃志"))
        }
        #expect(s.buffer == Self.longKeys + more)
        #expect(s.segmentLockCount == 1)
        for _ in more { #expect(s.handle(.backspace).commit == nil) }
        #expect(s.buffer == Self.longKeys && s.markedText == Self.longSentence)
        #expect(s.segmentLockCount == 1)
        _ = s.handle(.backspace)
        #expect(s.segmentLockCount == 0 && s.buffer == Self.longKeys && s.markedText == Self.longSentence)
        // The lock is taken back; the same draft still does not go out in two parts.
        #expect(s.handle(.char("j")).commit == nil)
        _ = s.handle(.backspace)
        #expect(s.handle(.enter).commit == Self.longSentence)
        #expect(s.buffer.isEmpty)
        // The next draft follows the ordinary rule again.
        #expect((Self.longKeys + "j").compactMap { s.handle(.char($0)).commit }.count == 1)
    }

    @Test("LK6: the same after a changed character, and after a failed forced decode and a changed character")
    func nothingIsSentEarlyAfterAnEdit() throws {
        for decodeFails in [false, true] {
            let (s, model, dir) = try lockedLongDraft()
            defer { try? FileManager.default.removeItem(at: dir) }
            if decodeFails { s.stopForcingLockedPrefix() }
            try change("志", to: "智", in: s)
            model.isOn = false
            for ch in "ji3ji3" { #expect(s.handle(.char(ch)).commit == nil, "decodeFails \(decodeFails)") }
            #expect(s.buffer == Self.longKeys + "ji3ji3")
            #expect(s.handle(.enter).commit?.hasPrefix("我朋友黃智偉我我") == true)
        }
    }

    @Test("LK6: when the model is back, the rest is decoded with the locked text forced again")
    func theModelComesBack() throws {
        let (s, model, dir) = try lockedLongDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.isOn = false
        type(s, "ji")
        model.isOn = true
        type(s, "3")
        let request = try #require(s.segmentForcedDecodeRequest)
        #expect(request.keys == Self.longKeys + "ji3" && request.prefix == "我朋友黃志")
        #expect(s.insertForcedContinuations(["偉我我我"], for: request))
        #expect(s.hasGeneratedForCurrentBuffer)
        #expect(s.handle(.enter).commit == "我朋友黃志偉我我我")
    }

    /// Changes one character on the draft rail.
    private func change(_ old: String, to new: String, in s: CompositionSession) throws {
        let draft = try #require(s.inlineDraft())
        let i = try #require(draft.grains.firstIndex { $0.text == old })
        guard case .applied = s.applyInlineEdit(InlineEditTarget(revision: draft.revision, grainIndex: i, grain: draft.grains[i]),
                                                .replace(new)) else { throw Missing() }
    }

    // MARK: LK7

    private static let meiKeys = "ao6204z83"

    /// Picks `new` for grain `index` the way the keyboard does with the trial on.
    private func pick(_ index: Int, _ new: String, in s: CompositionSession, trial: Bool = true) throws {
        let draft = try #require(s.inlineDraft())
        let target = try #require(draft.target(at: index))
        guard case .applied = s.applyInlineEdit(target, .replace(new), staysWhole: trial) else { throw Missing() }
    }

    private func grainKeys(_ s: CompositionSession) -> [String] { s.inlineDraft()?.grains.map(\.keys) ?? [] }

    @Test("LK7: the first character is picked: 每但法 → 沒但法 → 沒辦法; every grain keeps its keys, nothing is sent, and one undo brings 每但法 back")
    func aPickRecomputesTheRight() throws {
        let (s, dir) = try generated(Self.meiKeys, ["每但法"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = grainKeys(s)
        #expect(s.inlineRecomputeRequest == nil, "nothing was picked")
        try pick(0, "沒", in: s)
        #expect(s.markedText == "沒但法", "first only the picked character")
        let request = try #require(s.inlineRecomputeRequest)
        #expect(request.keys == Self.meiKeys && request.prefix == "沒")
        #expect(s.applyInlineRecompute("辦法", for: request))
        #expect(s.markedText == "沒辦法" && s.buffer == Self.meiKeys && grainKeys(s) == keys)
        #expect(!s.applyInlineRecompute("但法", for: request), "a second reply is stale")
        #expect(s.inlineRecomputeRequest == nil)
        #expect(s.canUndoInlineEdit && s.undoInlineEdit() != nil)
        #expect(s.markedText == "每但法" && s.buffer == Self.meiKeys && grainKeys(s) == keys)
        #expect(!s.canUndoInlineEdit)
        try pick(0, "沒", in: s)
        #expect(s.applyInlineRecompute("辦法", for: try #require(s.inlineRecomputeRequest)))
        #expect(s.handle(.enter).commit == "沒辦法")
    }

    @Test("LK7: a picked character to the right stays: the result that keeps it is written, the one that does not changes nothing at all")
    func pickedCharactersToTheRightStay() throws {
        for (reply, shown) in [("辦法", "沒辦法"), ("辦髮", "沒但法"), ("但髮", "沒但法")] {
            let (s, dir) = try generated(Self.meiKeys, ["每但髮"])
            defer { try? FileManager.default.removeItem(at: dir) }
            try pick(2, "法", in: s)
            #expect(s.inlineRecomputeRequest == nil, "nothing to the right of the last one")
            try pick(0, "沒", in: s)
            #expect(s.applyInlineRecompute(reply, for: try #require(s.inlineRecomputeRequest)) == (shown == "沒辦法"))
            #expect(s.markedText == shown, "\(reply)")
        }
        // Everything to the right was picked: there is nothing to decode.
        let (s, dir) = try generated(Self.meiKeys, ["每但髮"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try pick(2, "法", in: s)
        try pick(1, "辦", in: s)
        try pick(0, "沒", in: s)
        #expect(s.markedText == "沒辦法" && s.inlineRecomputeRequest == nil)
    }

    @Test("LK7: only the right changes: a pick in the middle forces everything up to it")
    func theLeftNeverChanges() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = grainKeys(s)
        try pick(3, "皇", in: s)
        let request = try #require(s.inlineRecomputeRequest)
        #expect(request.prefix == "我朋友皇")
        #expect(s.applyInlineRecompute("智偉", for: request))
        #expect(s.markedText == "我朋友皇智偉" && grainKeys(s) == keys)
        // A second pick further right: the first one is now part of the forced text.
        try pick(4, "志", in: s)
        #expect(try #require(s.inlineRecomputeRequest).prefix == "我朋友皇志")
        // Back at the start: 皇 and 志 were picked and must stay.
        try pick(0, "窩", in: s)
        #expect(!s.applyInlineRecompute("朋友黃志偉", for: try #require(s.inlineRecomputeRequest)))
        #expect(s.markedText == "窩朋友皇志偉")
        #expect(s.applyInlineRecompute("朋友皇志尾", for: try #require(s.inlineRecomputeRequest)))
        #expect(s.markedText == "窩朋友皇志尾")
    }

    @Test("LK7: an answer of another length, a partial one, or one that drops or turns punctuation or English into something else changes nothing")
    func aMisfitChangesNothing() throws {
        let (s, dir) = try generated(Self.meiKeys, ["每但法"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try pick(0, "沒", in: s)
        let request = try #require(s.inlineRecomputeRequest)
        for reply in ["", "辦", "辦法了", "辦，", "辦a", " ", "但法"] {
            #expect(!s.applyInlineRecompute(reply, for: request), "\(reply)")
            #expect(s.markedText == "沒但法")
        }
        let (t, dirT) = try generated("taipo u vu84", ["taipo 一下", "taipo一下"])
        defer { try? FileManager.default.removeItem(at: dirT) }
        try pick(1, "依", in: t)
        let more = try #require(t.inlineRecomputeRequest)
        #expect(more.prefix == "taipo 依")
        #expect(t.applyInlineRecompute("夏", for: more))
        #expect(t.markedText == "taipo 依夏", "the typed space stays")
    }

    @Test("LK7: half-width punctuation in an English part stays, at its place: an answer that adds, drops, replaces or moves one changes nothing; the same punctuation may come with other letters")
    func punctuationInsideEnglishStays() throws {
        let cases: [(keys: String, shown: String, reply: String, after: String)] = [
            ("ao6test,", "每 test,", "test", "沒 test,"),
            ("ao6test", "每 test", "test.", "沒 test"),
            ("ao6test,", "每 test,", "test.", "沒 test,"),
            ("ao6te-st", "每 te-st", "t-est-", "沒 te-st"),
            ("ao6test/", "每 test/", "/test", "沒 test/"),
            ("ao6a.bc", "每 a.bc", "ab.c", "沒 a.bc"),
            ("ao6abc.def", "每 abc.def", "ab.cdef", "沒 abc.def"),
            ("ao6abc,def", "每 abc,def", "ab,cdef", "沒 abc,def"),
            ("ao6test,", "每 test,", "text,", "沒 text,"),
        ]
        for c in cases {
            let (s, dir) = try makeSession()
            defer { try? FileManager.default.removeItem(at: dir) }
            type(s, c.keys)
            _ = s.insertGenerated([c.shown], ifBuffer: c.keys)
            #expect(s.markedText == c.shown)
            try pick(0, "沒", in: s)
            let request = try #require(s.inlineRecomputeRequest, "\(c)")
            #expect(s.applyInlineRecompute(c.reply, for: request) == (c.reply == "text,"), "\(c)")
            #expect(s.markedText == c.after && s.buffer == c.keys, "\(c): \(s.markedText)")
        }
    }

    @Test("LK7: a late result is dropped after a key, Backspace, an undo, another pick, a deletion, Enter or a dropped draft")
    func aLateResultIsDropped() throws {
        let moves: [(String, (CompositionSession) throws -> Void)] = [
            ("key", { _ = $0.handle(.char("j")) }),
            ("key and back", { _ = $0.handle(.char("j")); _ = $0.handle(.backspace) }),
            ("backspace", { _ = $0.handle(.backspace) }),
            ("undo", { _ = $0.undoInlineEdit() }),
            ("pick", { try self.pick(1, "蛋", in: $0) }),
            ("delete", { s in
                let draft = try #require(s.inlineDraft())
                _ = s.applyInlineEdit(try #require(draft.target(at: 2)), .delete)
            }),
            ("enter", { _ = $0.handle(.enter) }),
            ("dropped", { $0.discardComposition() }),
        ]
        for (name, move) in moves {
            let (s, dir) = try generated(Self.meiKeys, ["每但法"])
            defer { try? FileManager.default.removeItem(at: dir) }
            try pick(0, "沒", in: s)
            let request = try #require(s.inlineRecomputeRequest)
            try move(s)
            let shown = s.markedText, keys = s.buffer
            #expect(!s.applyInlineRecompute("辦法", for: request), "\(name)")
            #expect(s.markedText == shown && s.buffer == keys, "\(name)")
        }
    }

    @Test("LK7: a locked character is picked: the right is decoded again, one undo brings back the text and the lock")
    func undoBringsTheLockBack() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友")))
        try pick(0, "窩", in: s)
        let request = try #require(s.inlineRecomputeRequest)
        #expect(!s.applyInlineRecompute("蓬友黃智偉", for: request), "朋友 was locked by the user")
        #expect(s.applyInlineRecompute("朋友黃智偉", for: request))
        #expect(s.markedText == "窩朋友黃智偉")
        #expect(s.undoInlineEdit() != nil)
        #expect(s.markedText == "我朋友黃志偉" && s.segmentLockCount == 1)
    }

    @Test("LK7: the model stops after a pick without any lock: with the trial on no later key sends a part; with it off the keys follow the ordinary rule")
    func nothingIsSentEarlyAfterAPickWithoutALock() throws {
        for trial in [true, false] {
            let model = Box()
            let (s, dir) = try makeSession(wholeSentence: { model.isOn })
            defer { try? FileManager.default.removeItem(at: dir) }
            type(s, Self.longKeys)
            _ = s.insertGenerated([Self.longSentence], ifBuffer: Self.longKeys)
            try pick(4, "智", in: s, trial: trial)
            model.isOn = false
            let sent = "ji3ji3ji3ji3".compactMap { s.handle(.char($0)).commit }
            print("LK7 trial \(trial): sent \(sent)")
            if trial {
                #expect(sent.isEmpty)
                #expect(s.handle(.enter).commit?.hasPrefix("我朋友黃智偉") == true)
            }
        }
    }

    @Test("LK7: the keys after the pick are followed: text typed later is not part of the decode, and a draft with punctuation or too many keys is left alone")
    func whatIsNotDecodedAgain() throws {
        let (s, dir) = try generated(Self.meiKeys, ["每但法"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try pick(2, "髮", in: s)
        type(s, "ji3")
        let shown = s.markedText
        #expect(shown.hasPrefix("每但髮"))
        try pick(0, "沒", in: s)
        if let request = s.inlineRecomputeRequest {
            #expect(request.prefix == "沒")
            #expect(!s.applyInlineRecompute("辦法", for: request))
            #expect(s.markedText == "沒" + shown.dropFirst())
        }
    }

    /// The names of the private stored values that still hold something of an old draft.
    private func leftovers(_ s: CompositionSession) -> [String] {
        let names = ["inlineUndo", "inlineSplitCache", "segmentPrefixCache", "lastGenerated", "chunkCache", "deepenedBuffer", "lastPick"]
        let held = Mirror(reflecting: s).children.filter { child in
            names.contains(child.label ?? "") && !Mirror(reflecting: child.value).children.isEmpty
        }.compactMap(\.label)
        return held + (s.hasSegmentLock ? ["segmentLocks"] : []) + (s.buffer.isEmpty ? [] : ["buffer"])
    }

    @Test("SP5: deleting to an empty draft drops the locks, the undo and the caches, also after a changed character")
    func anEmptiedDraftHoldsNothing() throws {
        for edits in [false, true] {
            let (s, dir) = try makeSession()
            defer { try? FileManager.default.removeItem(at: dir) }
            type(s, weiKeys)
            _ = s.deepen()
            #expect(leftovers(s).contains("deepenedBuffer"), "the check sees the searched keys")
            _ = s.insertGenerated(weiSentences, ifBuffer: weiKeys)
            #expect(s.markedText == weiSentences[0])
            #expect(s.lockSegment(try s.prefix("我朋友黃志")))
            if edits {
                try change("志", to: "智", in: s)
                #expect(leftovers(s).contains("inlineUndo"), "the check sees the undo")
            }
            while !s.buffer.isEmpty { _ = s.handle(.backspace) }
            #expect(leftovers(s) == [], "edits \(edits)")
            s.discardComposition()
            #expect(leftovers(s) == [])
        }
    }

    @Test("SP5: dropping the draft drops everything also while the candidate list is open")
    func aDroppedDraftHoldsNothing() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友")))
        _ = s.handle(.down)
        #expect(s.isSelecting)
        s.discardComposition()
        #expect(leftovers(s) == [] && s.markedText.isEmpty && !s.isSelecting)
    }

    @Test("SP16: the longest draft locked one character at a time: after 64 locks it still offers prefix words and homophones, Backspace takes back the last 64, and what they keep stays small")
    func locksHaveALimit() throws {
        let (s, dir) = try makeSmallSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        func grow(_ count: Int, tail: Int) {
            type(s, String(repeating: "u4", count: count))
            _ = s.insertGenerated([String(repeating: "義", count: tail)], ifBuffer: s.key2TextInput)
        }
        // A finished word is sent by the next key from 142 keys after the lock, or 616 in the draft (Spec 043
        // Behavior 10): four long locks, then one character at a time, stay just below both.
        let before = memoryInUse()
        grow(71, tail: 71)
        for count in [70, 70, 32] {
            #expect(s.lockSegment(try #require(s.allSegmentPrefixes.last)))
            grow(count, tail: count + 1)
        }
        #expect(s.lockSegment(try #require(s.allSegmentPrefixes.last)))
        var locks = 4
        for _ in 0 ..< 64 {
            grow(1, tail: 2)
            // From the 65th on the oldest step is dropped; what can be locked stays the same.
            #expect(s.segmentHomophoneCandidates(["易"]).map(\.text) == ["易"], "after \(locks) locks")
            guard let p = s.allSegmentPrefixes.first, s.lockSegment(p) else { break }
            locks += 1
        }
        let kept = memoryInUse() - before
        print("[SP16] \(locks) locks, \(s.buffer.utf8.count) keys, keep \(kept / 1024) KB")
        #expect(locks == 68 && s.segmentLockCount == CompositionSession.maxSegmentLocks && s.segmentLockCount == 64)
        #expect(kept < 8 * 1024 * 1024)
        let keys = s.buffer.utf8.count
        #expect(keys == 614 && s.markedText == String(repeating: "義", count: 307))
        // Each of the 64 newest: the lock, then its 2 keys.
        for left in (0 ..< 64).reversed() {
            for _ in 0 ..< 3 { _ = s.handle(.backspace) }
            #expect(s.segmentLockCount == left)
        }
        #expect(s.buffer.utf8.count == keys - 128 && s.markedText == String(repeating: "義", count: 243))
        // The 4 oldest locks cannot be taken back any more; one more character can be locked again.
        grow(1, tail: 2)
        #expect(!s.allSegmentPrefixes.isEmpty)
        #expect(s.lockSegment(try #require(s.segmentHomophoneCandidates(["易"]).first)))
        #expect(s.segmentLockCount == 1)
        #expect(s.handle(.enter).commit == String(repeating: "義", count: 242) + "易義")
    }

    /// Bytes of heap memory in use.
    private func memoryInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    @Test("TG5: the trial goes off after a changed character: ↩ brings the character back but no lock, whether or not the forced decode failed before")
    func switchingOffDropsTheLocksInTheUndo() throws {
        for decodeFails in [false, true] {
            let (s, dir) = try generated(weiKeys, weiSentences)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(s.lockSegment(try s.prefix("我朋友黃志")))
            if decodeFails { s.stopForcingLockedPrefix() }
            try change("志", to: "智", in: s)
            s.endSegmentLocks()
            #expect(s.markedText == "我朋友黃智偉")
            #expect(s.canUndoInlineEdit, "decodeFails \(decodeFails)")
            #expect(s.undoInlineEdit() != nil)
            #expect(s.markedText == weiSentences[0])
            #expect(s.segmentLockCount == 0 && !s.hasSegmentLock)
            #expect(s.segmentForcedDecodeRequest == nil)
            #expect(s.candidates.first?.text == weiSentences[0], "an ordinary sentence again")
            _ = s.handle(.backspace)
            #expect(s.buffer == String(weiKeys.dropLast()), "Backspace deletes a key")
        }
    }

    @Test("SP14: a homophone replaces the first character and locks it; one Backspace brings the old one back; an English word has none")
    func homophoneLocksTheFirstCharacter() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友")))
        #expect(s.firstSegmentCharacter?.text == "黃")
        #expect(s.firstSegmentCharacter?.keys == "cj;6")
        let list = s.segmentHomophoneCandidates(["皇", "黃", "王", ""])
        #expect(list.map(\.text) == ["皇", "王"])
        #expect(s.lockSegment(list[0]))
        #expect(s.markedText == "我朋友皇志偉" && s.buffer == weiKeys)
        #expect(s.candidates.first?.text == "志偉")
        #expect(s.segmentForcedDecodeRequest?.prefix == "我朋友皇")
        _ = s.handle(.backspace)
        #expect(s.markedText == weiSentences[0] && s.segmentLockCount == 1)
        #expect(s.lockSegment(try #require(s.segmentHomophoneCandidates(["皇"]).first)))
        #expect(s.handle(.enter).commit == "我朋友皇志偉")

        let (t, dirT) = try generated("taipo u vu84", ["taipo 一下"])
        defer { try? FileManager.default.removeItem(at: dirT) }
        #expect(t.firstSegmentCharacter == nil)
        #expect(t.segmentHomophoneCandidates(["抬"]).isEmpty)
    }

    @Test("SP15: ending the locks while composing keeps the text and the keys, and the whole sentence is an ordinary draft again")
    func endingTheLocksKeepsTheDraft() throws {
        for (keys, texts, locks) in [(weiKeys, weiSentences, ["我朋友", "黃"]), ("taipo u vu84", ["taipo 一下"], ["taipo"]),
                                     ("ji3tlunch", ["我 tlunch"], ["我"])] {
            let (s, dir) = try generated(keys, texts)
            defer { try? FileManager.default.removeItem(at: dir) }
            for text in locks { #expect(s.lockSegment(try s.prefix(text))) }
            s.endSegmentLocks()
            #expect(!s.hasSegmentLock && s.segmentForcedDecodeRequest == nil)
            #expect(s.markedText == texts[0] && s.buffer == keys, "\(s.markedText)")
            type(s, "u4")
            #expect(s.insertGenerated(["整句重猜"], ifBuffer: s.key2TextInput), "the whole sentence is decoded again")
            #expect(s.markedText == "整句重猜")
        }
        let (s, dir) = try pickedDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        type(s, "jo3")
        _ = s.insertGenerated(["亦偉"], ifBuffer: s.key2TextInput)
        #expect(s.lockSegment(try s.prefix("亦")))
        s.endSegmentLocks()
        #expect(s.markedText == "我朋友黃智偉亦偉")
        type(s, "u4")
        #expect(s.markedText.hasPrefix("我朋友黃智偉"), "a character the user changed stays: \(s.markedText)")
    }

    /// 我朋友黃志偉 with 志 changed to 智 on the draft rail, then `u4` typed: the draft is
    /// 我朋友黃智偉 (fixed) + the new tail 亦.
    private func pickedDraft() throws -> (CompositionSession, URL) {
        let (s, dir) = try generated(weiKeys, weiSentences)
        let draft = try #require(s.inlineDraft())
        let index = try #require(draft.grains.firstIndex { $0.text == "志" })
        let target = InlineEditTarget(revision: draft.revision, grainIndex: index, grain: draft.grains[index])
        guard case .applied = s.applyInlineEdit(target, .replace("智")) else { throw Missing() }
        type(s, "u4")
        guard s.insertGenerated(["亦", "意"], ifBuffer: s.key2TextInput) || s.hasGeneratedForCurrentBuffer,
              s.markedText == "我朋友黃智偉亦" else { throw Missing() }
        return (s, dir)
    }

    @Test("SP9: a character picked on the draft rail stays after a lock: prefix words come only from the part after it, every grain keeps its keys, later keys and forced results change only the tail")
    func pickedCharactersSurviveALock() throws {
        let (s, dir) = try pickedDraft()
        defer { try? FileManager.default.removeItem(at: dir) }
        type(s, "jo3")
        _ = s.insertGenerated(["亦偉"], ifBuffer: s.key2TextInput)
        #expect(s.markedText == "我朋友黃智偉亦偉")
        #expect(s.allSegmentPrefixes.map(\.text) == ["亦"], "only the part after the changed draft")
        #expect(s.lockSegment(try s.prefix("亦")))
        #expect(s.markedText == "我朋友黃智偉亦偉")
        let kept = try #require(s.inlineDraft()).grains
        #expect(kept.map(\.text) == ["我", "朋", "友", "黃", "智", "偉", "亦", "偉"])
        #expect(kept.map(\.keys) == ["ji3", "q/6", "u.3", "cj;6", "54", "jo3", "u4", "jo3"], "every grain still owns its keys")

        type(s, "u4")
        #expect(s.markedText.hasPrefix("我朋友黃智偉亦"), "\(s.markedText)")
        let request = try #require(s.segmentForcedDecodeRequest)
        #expect(request.prefix == "我朋友黃智偉亦", "the picked characters are part of the forced prefix")
        #expect(request.keys == weiKeys + "u4jo3u4")
        #expect(request.tailKeys == "jo3u4")
        #expect(s.insertForcedContinuations(["偉義", "偉意"], for: request))
        #expect(s.markedText == "我朋友黃智偉亦偉義")
        #expect(s.handle(.enter).commit == "我朋友黃智偉亦偉義")
    }

    @Test("SP10: a forced result for an older revision is refused even when the keys are the same again")
    func staleRevisionIsRefused() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友黃志")))
        let request = try #require(s.segmentForcedDecodeRequest)
        type(s, "u")
        _ = s.handle(.backspace)
        #expect(s.buffer == weiKeys)
        let before = s.candidates.map(\.text)
        #expect(!s.insertForcedContinuations(["偉", "瑋"], for: request))
        #expect(s.candidates.map(\.text) == before)
    }

    @Test("SP11: when the keys exceed the model's limit there is no forced decode: the locked text stays, the rest converts like an ordinary sentence, and nothing typed is lost")
    func overTheModelLimitFallsBackToTheOrdinaryDecode() throws {
        let (s, dir) = try generated(weiKeys, weiSentences)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(s.lockSegment(try s.prefix("我朋友黃志")))
        type(s, String(repeating: "ji3", count: 12))
        _ = s.insertGenerated(["偉" + String(repeating: "我", count: 12)], ifBuffer: s.key2TextInput)
        type(s, String(repeating: "ji3", count: 34))
        #expect(s.buffer.utf8.count == 156)
        #expect(s.segmentForcedDecodeRequest != nil, "156 keys still fit")
        type(s, "ji3")
        #expect(s.segmentForcedDecodeRequest == nil, "159 keys: the model takes 157")
        #expect(s.markedText.hasPrefix("我朋友黃志"))
        #expect(Key2TextPolicy.shouldConvert(s), "the ordinary decode takes over")
        let tail = "偉" + String(repeating: "我", count: 47)
        _ = s.insertGenerated([tail], ifBuffer: s.key2TextInput)
        #expect(s.markedText == "我朋友黃志" + tail)
        #expect(s.handle(.enter).commit == "我朋友黃志" + tail)
    }

    @Test("SP12: with the right keys the prefix words are cut where the draft rail cuts, and reading them leaves the rail's grains alone")
    func prefixWordsAreCutWhereTheRailCuts() throws {
        for (keys, texts) in [(weiKeys, weiSentences),
                              ("rup wu0 wu0 fu4cl3cl3", ["今天天氣好好"]),
                              ("ji3tlunch", ["我 tlunch"]), ("taipo u vu84", ["taipo 一下"]),
                              ("ji3q6u.3", ["我朋友"])] {
            let (s, dir) = try makeSession()
            defer { try? FileManager.default.removeItem(at: dir) }
            type(s, keys)
            _ = s.insertGenerated(texts, ifBuffer: keys)
            let grains = try #require(s.inlineDraft()).grains
            let list = s.allSegmentPrefixes
            let ends = Set(grains.map(\.keyRange.upperBound))
            #expect(list.allSatisfy { ends.contains($0.keyCount) }, "\(keys): \(list)")
            for p in list { #expect(joins(p, to: s.markedText)) }
            #expect(s.inlineDraft()?.grains == grains, "reading the prefix words leaves the rail's grains alone")
        }
    }

    @Test("SP13: with slipped, missing or wrong-tone keys every sentence still has prefix words, no whole word offered before is lost, and locking any one of them moves nothing")
    func slippedKeysKeepThePrefixWords() throws {
        let rows = try String(contentsOf: fixtures.appendingPathComponent("segment-prefix-slips.tsv"), encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        #expect(rows.count == 227)
        let (s, dir) = try makeSmallSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Words the slipped keys used to offer and no longer do, by shown sentence.
        var dropped: [String: Set<String>] = [:]
        for row in rows {
            let keys = row[0], texts = row[1].split(separator: "|").map(String.init)
            let before = Set(row[2].split(separator: "|").map(String.init))
            _ = s.handle(.escape)
            type(s, keys)
            _ = s.insertGenerated(texts, ifBuffer: keys)
            let shown = s.markedText, list = s.allSegmentPrefixes
            #expect(!list.isEmpty, "\(keys) \(shown)")
            let lost = before.subtracting(list.map(\.text))
            if !lost.isEmpty { dropped[shown, default: []].formUnion(lost) }
            #expect(list.allSatisfy { joins($0, to: shown) }, "\(keys) \(shown)")
            // Every one of them, each from the same draft: lock it, take it back.
            for text in list.map(\.text) {
                let p = try s.prefix(text)
                #expect(s.lockSegment(p), "\(keys) \(text)")
                #expect(s.buffer == keys && s.markedText == shown, "\(keys) \(text): nothing on screen moves")
                #expect(s.candidates.first?.text == p.tailText, "\(keys) \(text)")
                _ = s.handle(.backspace)
                #expect(s.segmentLockCount == 0 && s.buffer == keys && s.markedText == shown, "\(keys) \(text): taken back")
            }
        }
        // Each of them cut one of these words in two; with the right keys it is not offered either.
        let words = ["上次", "上至", "上市", "甚至", "多上"]
        for (shown, prefixes) in dropped {
            for prefix in prefixes {
                #expect(words.contains { shown.hasPrefix(prefix.dropLast() + $0) }, "\(shown): \(prefix) is lost")
            }
        }
    }

    @Test("SP13: a missing or wrong tone does not cut a word in two: 銀行 stays one word, whichever reading of 行 the bundled word has")
    func aWordWithASlippedToneStaysWhole() throws {
        for keys in ["ji3up6c;6ji3", "ji3up6c;ji3", "ji3upc;6ji3", "ji3upc;ji3"] {
            let (s, dir) = try makeSession()
            defer { try? FileManager.default.removeItem(at: dir) }
            type(s, keys)
            _ = s.insertGenerated(["我銀行我"], ifBuffer: keys)
            #expect(s.markedText == "我銀行我", "\(keys)")
            #expect(s.allSegmentPrefixes.map(\.text) == ["我", "我銀行"], "\(keys)")
        }
    }

    @Test("SP13: an end that two places fit equally well is not certain; a missing tone, a wrong letter and a typo in an English word are")
    func ambiguousEndsAreNotCut() throws {
        func token(_ spellings: String...) -> SegmentKeyAligner.Token {
            .init(spellings: spellings.map { Array($0.utf8) }, isEnglish: false)
        }
        func ends(_ tokens: [SegmentKeyAligner.Token], _ keys: String) -> [String]? {
            SegmentKeyAligner.align(tokens, keys: Array(keys.utf8)).map { spans in
                spans.map { String(decoding: Array(keys.utf8)[$0.range], as: UTF8.self) + ($0.endIsCertain ? "" : "?") }
            }
        }
        let fen = token("zp "), duan = token("2j04"), shang = token("g;3", "g;4")
        #expect(ends([fen, duan, shang], "zp 2j04g;4") == ["zp ", "2j04", "g;4"])
        #expect(ends([fen, duan, shang], "zp2j94g;") == ["zp", "2j94", "g;"])
        for keys in ["2j044g;4", "2j04dg;4"] {
            #expect(ends([duan, shang], keys)?.first?.hasSuffix("?") == true, "\(keys): the extra key fits both sides")
        }
        let check = SegmentKeyAligner.Token(spellings: [Array("check".utf8)], isEnglish: true)
        #expect(ends([check, shang], "chrck g;4") == ["chrck ", "g;4"], "the space goes with the word")
        #expect(SegmentKeyAligner.align([fen, duan], keys: []) == nil)
    }
}
