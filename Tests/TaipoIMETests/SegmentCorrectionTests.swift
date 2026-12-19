import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 051: iOS segment-tap correction panel (Scheme B) and reliable candidate taps.

private final class FakeLexicon: SegmentCorrectionLexicon, @unchecked Sendable {
    let entries: [String: [String]]
    init(_ entries: [String: [String]]) { self.entries = entries }
    func exactChineseEntries(forKeys keys: String, limit: Int) -> [Candidate] {
        (entries[keys] ?? []).prefix(limit).map {
            Candidate(text: $0, language: .zh, edits: [], score: 0, source: .lexicon)
        }
    }
}

/// Spec 056: a cell is its text and source; `toneMatch` and `fullIndex` are checked in CorrectionCoreQueryTests.
private extension SegmentCorrectionModel.Replacement {
    var cell: String { "\(text)|\(source.rawValue)" }
}

private let fake = FakeLexicon([
    "ji3": ["我", "婐"],
    "u3": ["以", "已", "椅"],
    "ru/ ": ["經", "京"],
    "ru4": ["祭", "寄", "記"],
    "tj ": ["出", "初"],
    "vup4ru04": ["信件"],
    "u3ru/ ": ["已經"],
    "cl3": ["好", "郝"],
])

private func piece(_ text: String, _ keys: String, _ language: Language = .zh,
                   punct: Bool = false, beam: [String] = []) -> SegmentEditPiece {
    SegmentEditPiece(text: text, keys: keys, language: language, isPunctuation: punct, beamAlternatives: beam)
}

private func sentenceSnapshot(alternatives: [String] = []) -> SegmentEditSnapshot {
    let pieces = [piece("我", "ji3"), piece("以", "u3"), piece("經", "ru/ "), piece("祭", "ru4", beam: ["寄"]),
                  piece("出", "tj "), piece("信件", "vup4ru04")]
    return SegmentEditSnapshot(text: "我以經祭出信件", pieces: pieces, sentenceAlternatives: ["我以經祭出信件"] + alternatives)
}

private func session(_ keys: String, wholeSentence: Bool = true, secure: Bool = false) throws -> CompositionSession {
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-051-\(UUID().uuidString)/user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { wholeSentence }, isSecureInput: { secure })
    for key in parseKeys(keys) { _ = session.handle(key == .char(" ") ? .space : key) }
    return session
}

private let sentenceKeys = "ji3u3ru/ ru4tj vup4ru04"

@Suite struct SegmentSnapshotTests {
    @Test("SE1: the snapshot matches markedText, carries keys, leaves the session unchanged, and splits a Key2Text clause")
    func snapshotIsReadOnlyAndSplits() throws {
        let s = try session(sentenceKeys)
        #expect(s.insertGenerated(["我以經祭出信件", "我已經寄出信件"], ifBuffer: s.buffer))
        let marked = s.markedText, count = s.currentDisplayCandidates.count, segments = s.segmentTexts
        #expect(segments.count == 1, "Key2Text output is one monolithic segment before review")
        let snap = try #require(s.segmentEditSnapshot())
        #expect(snap.text == marked)
        #expect(snap.pieces.map(\.text).joined() == marked)
        #expect(snap.pieces.count > 1)
        #expect(snap.pieces.map(\.keys).joined() == s.buffer)
        #expect(snap.sentenceAlternatives.contains("我已經寄出信件"))
        #expect(s.markedText == marked)
        #expect(s.segmentCursor == nil)
        #expect(s.currentDisplayCandidates.count == count)
        #expect(s.segmentTexts == segments)
    }

    @Test("SE9: a split whose text differs from markedText falls back to the unsplit segments")
    func snapshotFallsBackWhenSplitChangesText() throws {
        let s = try session(sentenceKeys)
        // A generated sentence with a different character count cannot be aligned onto the rule pieces.
        #expect(s.insertGenerated(["我已經寄出了信件"], ifBuffer: s.buffer))
        let snap = try #require(s.segmentEditSnapshot())
        #expect(snap.text == s.markedText)
        #expect(snap.pieces.map(\.text).joined() == s.markedText)
        // A refinement that would respace the sentence falls back to the session's segments, and an
        // untouched model always returns exactly the shown text.
        let odd = SegmentEditSnapshot(text: "a  b", pieces: [piece("a  b", "", .en)], sentenceAlternatives: [])
        let model = SegmentCorrectionModel(snapshot: odd, lexicon: fake)
        #expect(model.segments.map(\.text) == ["a  b"])
        #expect(model.text == "a  b")
        #expect(!model.isEdited)
    }

    @Test("SE11: no snapshot while retyping, under Secure Input, or without a composition")
    func snapshotNilCases() throws {
        #expect(try session("").segmentEditSnapshot() == nil)
        #expect(try session(sentenceKeys, secure: true).segmentEditSnapshot() == nil)
        let s = try session("su3cl3", wholeSentence: false)
        #expect(s.segmentEditSnapshot() != nil, "positive control on the same path")
        let retyping = try session("5; ji45/454fm06x4")
        #expect(retyping.insertGenerated(["蟑握政治權利"], ifBuffer: retyping.buffer))
        _ = retyping.handle(.left)
        for _ in 0 ..< retyping.segmentTexts.count where retyping.segmentCursor != 0 { _ = retyping.handle(.left) }
        _ = retyping.handle(.backspace)
        try #require(retyping.isRetyping)
        #expect(retyping.segmentEditSnapshot() == nil)
    }
}

@Suite struct SegmentModelTests {
    @Test("SE2: a long Chinese segment with aligned syllables splits into 1–3 character words")
    func refineSplitsLongSegments() {
        let long = piece("我已經寄出", "ji3u3ru/ ru4tj ")
        let parts = SegmentCorrectionModel.refine(long, lexicon: fake)
        #expect(parts.map(\.text) == ["我", "已經", "寄", "出"])
        #expect(parts.map(\.keys) == ["ji3", "u3ru/ ", "ru4", "tj "])
        let mismatched = piece("我已經寄出", "ji3u3")
        #expect(SegmentCorrectionModel.refine(mismatched, lexicon: fake).map(\.text) == ["我", "已", "經", "寄", "出"])
        #expect(SegmentCorrectionModel.refine(piece("信件", "vup4ru04"), lexicon: fake).map(\.text) == ["信件"])
        // Keys that do not align: whole English words, single characters, separate punctuation.
        let mixed = SegmentEditPiece(text: "我要 merge 這個 PR，好", keys: "ji3", language: .zh)
        let tokens = SegmentCorrectionModel.refine(mixed, lexicon: fake)
        #expect(tokens.map(\.text) == ["我", "要", "merge", "這", "個", "PR", "，", "好"])
        #expect(tokens[2].language == .en)
        #expect(tokens[6].isPunctuation)
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(text: "我要 merge 這個 PR，好", pieces: [mixed],
                                                                         sentenceAlternatives: []), lexicon: fake)
        #expect(model.text == "我要 merge 這個 PR，好")
        #expect(model.segments.count == 8)
        // An English word stays one segment.
        #expect(SegmentCorrectionModel.refine(piece("conflict", "conflict", .en), lexicon: fake).map(\.text) == ["conflict"])
        // A redundant space after a tone key joins the syllable before it.
        #expect(SegmentCorrectionModel.zhuyinSyllables("ji3 u3") == ["ji3 ", "u3"])
    }

    @Test("SE3: replacements: beam, aligned sentence, same-length homophones, raw keys; no duplicates or current text")
    func replacementsInOrder() {
        let model = SegmentCorrectionModel(snapshot: sentenceSnapshot(alternatives: ["我已經寄出信件", "我以經記出信件"]), lexicon: fake)
        let list = model.replacements(at: 3)
        #expect(list.first?.cell == "寄|beam")
        #expect(list.map(\.cell).contains("記|sentence"))
        #expect(!list.contains { $0.text == "祭" })
        #expect(list.last?.cell == "ru4|rawKeys")
        #expect(Set(list.map(\.text)).count == list.count)
        // `我已經寄出信件` differs in two segments, so it is not a replacement for segment 1 alone.
        let first = model.replacements(at: 1)
        #expect(first.map(\.text).prefix(2) == ["已", "椅"])
        #expect(first.allSatisfy { $0.source == .homophone || $0.source == .rawKeys })
        // Multi-character homophones keep the segment's length.
        let words = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "已經", pieces: [piece("已經", "u3ru/ ")], sentenceAlternatives: []), lexicon: FakeLexicon(["u3ru/ ": ["已經", "以", "以經"]]))
        #expect(words.replacements(at: 0).map(\.text) == ["以經", "u3ru/"])
    }

    @Test("SE3: an English segment offers the Chinese words for its keys")
    func englishSegmentOffersChinese() {
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "cl3", pieces: [piece("cl3", "cl3", .en)], sentenceAlternatives: []), lexicon: fake)
        #expect(model.replacements(at: 0).map(\.text) == ["好", "郝"])
    }

    @Test("SE3: the real lexicon gives single-character homophones for ru4")
    func realLexiconHomophones() throws {
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-051-\(UUID().uuidString)/user.json"))
        let model = SegmentCorrectionModel(snapshot: sentenceSnapshot(), lexicon: decoder)
        let texts = model.replacements(at: 3).map(\.text)
        #expect(texts.contains("寄"))
        #expect(texts.contains("記"))
        #expect(texts.filter { $0 != "ru4" }.allSatisfy { $0.count == 1 })
        #expect(texts.count <= SegmentCorrectionModel.maxReplacements)
        // 以 (u3) has more homophones than the cap; the raw keys still come last.
        let crowded = model.replacements(at: 1)
        #expect(crowded.count == SegmentCorrectionModel.maxReplacements)
        #expect(crowded.last?.cell == "u3|rawKeys")
    }

    @Test("SE4: a replacement changes only its segment; edits stack; the original comes back first; delete removes one")
    func replaceOnlyOneSegment() {
        var model = SegmentCorrectionModel(snapshot: sentenceSnapshot(), lexicon: fake)
        do { let ok = model.replace(at: 3, with: "寄"); #expect(ok) }
        #expect(model.text == "我以經寄出信件")
        do { let ok = model.replace(at: 1, with: "已"); #expect(ok) }
        #expect(model.text == "我已經寄出信件")
        #expect(model.isEdited)
        #expect(model.replacements(at: 1).first?.cell == "以|original")
        do { let ok = model.delete(at: 4); #expect(ok) }
        #expect(model.text == "我已經寄信件")
    }

    @Test("SE4: a Chinese segment replaced by raw English keys is spaced like CompositionSession.join")
    func rawKeysAreSpaced() {
        var model = SegmentCorrectionModel(snapshot: sentenceSnapshot(), lexicon: fake)
        let raw = model.replacements(at: 3).first { $0.source == .rawKeys }
        do { let ok = model.replace(at: 3, with: raw?.text ?? ""); #expect(ok) }
        #expect(model.text == "我以經 ru4 出信件")
        #expect(model.segments[3].language == .en)
        let mixed = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "你好 hello，", pieces: [piece("你好", "su3cl3"), piece("hello", "hello", .en), piece("，", ",", punct: true)],
            sentenceAlternatives: []), lexicon: fake)
        #expect(mixed.text == "你好 hello，")
    }

    @Test("SE10: no keys or non-Zhuyin keys give no homophones; punctuation has no replacements")
    func degenerateSegments() {
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "好，", pieces: [piece("好", ""), piece("，", ",", punct: true)], sentenceAlternatives: []), lexicon: fake)
        #expect(model.replacements(at: 0).isEmpty)
        #expect(model.replacements(at: 1).isEmpty)
        #expect(model.replacements(at: 9).isEmpty)
        let noLexicon = SegmentCorrectionModel(snapshot: sentenceSnapshot(), lexicon: nil)
        #expect(noLexicon.replacements(at: 1).map(\.cell) == ["u3|rawKeys"])
    }

    @Test("SE12: out-of-range replace, delete, select, and apply change nothing")
    func outOfRange() {
        var model = SegmentCorrectionModel(snapshot: sentenceSnapshot(), lexicon: fake)
        do { let ok = model.replace(at: 99, with: "x"); #expect(!ok) }
        do { let ok = model.replace(at: 0, with: ""); #expect(!ok) }
        do { let ok = model.delete(at: -1); #expect(!ok) }
        #expect(model.text == "我以經祭出信件")
        let controller = SegmentEditController()
        #expect(controller.begin(snapshot: sentenceSnapshot(), isSecureInput: false, lexicon: fake))
        controller.select(42)
        #expect(controller.selectedIndex == 5)
        #expect(!controller.applyReplacement(99))
        #expect(controller.text == "我以經祭出信件")
    }
}

@Suite struct SegmentEditControllerTests {
    @Test("SE5: Secure Input or no composition blocks edit mode; begin selects the last non-punctuation segment; cancel and commit end it")
    func lifecycle() throws {
        let controller = SegmentEditController()
        #expect(!controller.begin(snapshot: sentenceSnapshot(), isSecureInput: true, lexicon: fake))
        #expect(!controller.isActive)
        #expect(!controller.begin(snapshot: nil, isSecureInput: false, lexicon: fake))
        #expect(!controller.begin(snapshot: SegmentEditSnapshot(text: "", pieces: [], sentenceAlternatives: []),
                                  isSecureInput: false, lexicon: fake))

        #expect(controller.begin(snapshot: sentenceSnapshot(), isSecureInput: false, lexicon: fake))
        #expect(controller.selectedIndex == 5, "信件 is the most recently typed segment")
        controller.select(3)
        #expect(controller.applyReplacement(0))
        #expect(controller.text == "我以經寄出信件")
        controller.cancel()
        #expect(!controller.isActive)
        #expect(controller.commit() == nil)

        let plain = SegmentEditSnapshot(text: "我以", pieces: [piece("我", "ji3"), piece("以", "u3")], sentenceAlternatives: [])
        #expect(controller.begin(snapshot: plain, isSecureInput: false, lexicon: fake))
        #expect(controller.selectedIndex == 1)
        controller.select(1)
        #expect(controller.applyReplacement(0))
        #expect(controller.deleteSelected())
        #expect(controller.selectedIndex == 0)
        #expect(controller.commit() == "我")
        #expect(!controller.isActive)

        // Trailing punctuation has no replacements, so the word before it is selected.
        let punctuated = SegmentEditSnapshot(text: "好，", pieces: [piece("好", "cl3"), piece("，", ",", punct: true)],
                                             sentenceAlternatives: [])
        #expect(controller.begin(snapshot: punctuated, isSecureInput: false, lexicon: fake))
        #expect(controller.selectedIndex == 0)
        let onlyPunctuation = SegmentEditSnapshot(text: "，。", pieces: [piece("，", ",", punct: true), piece("。", ".", punct: true)],
                                                  sentenceAlternatives: [])
        #expect(controller.begin(snapshot: onlyPunctuation, isSecureInput: false, lexicon: fake))
        #expect(controller.selectedIndex == 1)
    }

    @Test("SE6: commitEdited clears marked text, then inserts the edited sentence and empties the session")
    func commitEditedOrder() throws {
        let target = FakeTarget()
        let s = try session(sentenceKeys)
        let keyboard = KeyboardBridge(session: s, target: target)
        keyboard.syncMarkedText()
        #expect(!target.marked.isEmpty)
        target.log.removeAll()
        keyboard.commitEdited("我已經寄出信件")
        #expect(target.text == "我已經寄出信件")
        #expect(target.marked.isEmpty)
        #expect(target.log == ["mark ", "unmark", "insert 我已經寄出信件"])
        #expect(s.buffer.isEmpty)

        let empty = FakeTarget()
        let other = KeyboardBridge(session: try session("su3cl3"), target: empty)
        other.syncMarkedText()
        empty.log.removeAll()
        other.commitEdited("")
        #expect(empty.log == ["mark ", "unmark"])
        #expect(empty.visible.isEmpty)
    }

    @Test("SE7: returning to the keyboard restores the composition's marked text; typing after a preview does too")
    func previewAndRestore() throws {
        let target = FakeTarget()
        let s = try session("su3cl3", wholeSentence: false)
        let keyboard = KeyboardBridge(session: s, target: target)
        keyboard.syncMarkedText()
        let original = target.marked
        keyboard.previewMarked("泥好")
        #expect(target.marked == "泥好")
        keyboard.syncMarkedText()
        #expect(target.marked == original)
        keyboard.previewMarked("泥好")
        keyboard.press(.char("j"))
        #expect(target.marked == s.markedText)
        #expect(target.text.isEmpty)
    }

    @Test("SE16: opening the panel writes the composition again even when the host dropped its marked text")
    func reassertAfterHostDrop() throws {
        let target = FakeTarget()
        let s = try session("su3cl3", wholeSentence: false)
        let keyboard = KeyboardBridge(session: s, target: target)
        keyboard.syncMarkedText()
        let original = target.marked
        #expect(!original.isEmpty)
        target.marked = ""  // the host lost it; the bridge still believes it is shown
        keyboard.syncMarkedText()
        #expect(target.marked.isEmpty, "the dedupe skips the write")
        keyboard.reassertMarked()
        #expect(target.marked == original)
        #expect(target.text.isEmpty)
        keyboard.syncMarkedText()
        #expect(target.marked == original)

        let empty = FakeTarget()
        KeyboardBridge(session: try session("", wholeSentence: false), target: empty).reassertMarked()
        #expect(empty.log.isEmpty, "no composition, no write")
    }
}

@Suite struct CandidateTapGuardTests {
    @Test("CT1: a tap resolves by snapshot index and text, follows a reorder, and commits text that left the list")
    func resolver() {
        #expect(CandidateTapResolver.resolve(tappedText: "就能", snapshotIndex: 0, current: ["就能", "就"]) == .index(0))
        #expect(CandidateTapResolver.resolve(tappedText: "就", snapshotIndex: 1, current: ["究", "舊", "就"]) == .index(2))
        #expect(CandidateTapResolver.resolve(tappedText: "救", snapshotIndex: 5, current: ["就能"]) == .literal("救"))
        #expect(CandidateTapResolver.resolve(tappedText: "", snapshotIndex: 0, current: ["就能"]) == .ignore)
        // A literal tap keeps a fixed clause before the tail and never drops typed text.
        #expect(CandidateTapResolver.literalCommitText(shown: "先讓設定頁，就能", currentTail: "就能", tapped: "救") == "先讓設定頁，救")
        #expect(CandidateTapResolver.literalCommitText(shown: "就能", currentTail: "就能", tapped: "舊") == "舊")
        #expect(CandidateTapResolver.literalCommitText(shown: "就能", currentTail: "究", tapped: "舊") == nil)
    }

    @Test("CT2: lists offered while touching wait for the touch to end; otherwise they show at once")
    func freezeGate() {
        var gate = CandidateListFreezeGate<String>()
        #expect(gate.offer(["a"]) == ["a"])
        gate.beginTouch()
        #expect(gate.offer(["b"]) == nil)
        #expect(gate.offer(["c"]) == nil)
        #expect(gate.endTouch() == ["c"])
        #expect(!gate.isTouching)
        gate.beginTouch()
        #expect(gate.endTouch() == nil)
        #expect(gate.offer(["d"]) == ["d"])
    }

    @Test("SE17: scrubbing maps x to the chip under the finger, the nearer chip in a gap, the end chip outside; ticks only on a change")
    func scrub() {
        let spans: [ClosedRange<Double>] = [0...40, 46...100, 106...150]
        #expect(SegmentScrubResolver.index(atX: 20, spans: spans) == 0)
        #expect(SegmentScrubResolver.index(atX: 47, spans: spans) == 1)
        #expect(SegmentScrubResolver.index(atX: 42, spans: spans) == 0)
        #expect(SegmentScrubResolver.index(atX: 45, spans: spans) == 1)
        #expect(SegmentScrubResolver.index(atX: -30, spans: spans) == 0)
        #expect(SegmentScrubResolver.index(atX: 400, spans: spans) == 2)
        #expect(SegmentScrubResolver.index(atX: 10, spans: []) == nil)
        #expect(SegmentScrubResolver.index(atX: .nan, spans: spans) == nil)

        var tracker = SegmentScrubTracker(current: 2)
        #expect(tracker.move(toX: 120, spans: spans) == nil, "starting on the selected chip is not a transition")
        #expect(tracker.move(toX: 80, spans: spans) == 1)
        #expect(tracker.move(toX: 60, spans: spans) == nil)
        #expect(tracker.move(toX: 5, spans: spans) == 0)
        #expect(tracker.move(toX: 130, spans: spans) == 2)
        #expect(tracker.current == 2)
    }

    @Test("SE18: the action bar's three buttons are at least 70 pt wide at 375 and 420 pt and fit the width")
    func actionBarWidths() {
        for width in [320.0, 375.0, 390.0, 402.0, 420.0, 440.0] {
            let widths = SegmentEditActionBarGeometry.buttonWidths(forKeyboardWidth: width)
            #expect(widths.count == 3)
            let used = widths.reduce(0, +) + 2 * SegmentEditActionBarGeometry.spacing + 2 * SegmentEditActionBarGeometry.horizontalPadding
            #expect(used <= width, "@\(width)")
            if width >= 375 { #expect(widths.allSatisfy { $0 >= SegmentEditActionBarGeometry.minimumButtonWidth }, "@\(width)") }
            #expect(widths[2] >= widths[0] && widths[0] == widths[1], "確認送出 is the widest; the other two match")
        }
        #expect(SegmentEditActionBarGeometry.buttonWidths(forKeyboardWidth: 375) == [102.5, 102.5, 137])
    }

    @Test("CT3: up to 12 pt of travel is a tap; more is a scroll")
    func tolerance() {
        #expect(ChipTapTolerance.isTap(travel: 0))
        #expect(ChipTapTolerance.isTap(travel: 12))
        #expect(!ChipTapTolerance.isTap(travel: 12.5))
    }
}
