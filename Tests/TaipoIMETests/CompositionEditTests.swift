import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 036 Stage 1: in-composition editing. Keys of 情境 A (Example): top-1 他在公園三不,
// segments 他在｜公園｜三｜不 (E1-1). `lock` makes 她在 the locked first segment.
private let sceneA = "w8{Space}y94ej/{Space}m06n041j4"
private let toFirst = "{Left}{Left}{Left}{Left}"
private let lock = sceneA + toFirst + "{Down}2"

/// A session that records every learn call (`learned`) and exposes its decoder.
private final class Recorded {
    let session: CompositionSession
    let decoder: Decoder
    var learned: [[String]] = []
    var committed = ""
    var last: Response?

    init(_ keys: String = "", learning: Bool = true, userDictionaryAt url: URL? = nil,
         style: PunctuationStyle = .defaults) throws {
        let path = url ?? FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ce-\(UUID().uuidString)/user.json")
        decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: path)
        session = CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { style })
        session.onLearn = { [unowned self] in learned.append([$0, $1]) }
        type(keys)
    }

    init(lexicon: Lexicon) throws {
        decoder = try Decoder(lexicon: lexicon, userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-ce-\(UUID().uuidString)/user.json"))
        session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, punctuationStyle: { .defaults })
        session.onLearn = { [unowned self] in learned.append([$0, $1]) }
    }

    func type(_ keys: String) {
        for key in parseKeys(keys) { press(key) }
    }

    func press(_ key: Key) {
        let r = session.handle(key)
        committed += r.commit ?? ""
        last = r
    }
}

private func readOnlyDictionary() throws -> (URL, () -> Void) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ce-ro-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    return (dir.appendingPathComponent("user.json"), {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    })
}

@Test("CE3: ↓ on a segment lists that segment's candidates and changes only that segment")
func segmentCandidates() throws {
    // Item #232 PD-08/PD-09: the first ↓ on a focused segment only opens its list; the second steps.
    let opened = try Recorded(sceneA + toFirst + "{Down}")
    #expect(opened.session.markedText == "他在公園三不")
    #expect(opened.session.isSelecting && opened.session.showsCandidateWindow)
    let r = try Recorded(sceneA + toFirst + "{Down}{Down}")
    let list = r.session.currentList
    #expect(list.first?.text == "他在")
    #expect(list.contains { $0.text == "她在" })
    #expect(!list.contains { $0.source == .literal || $0.source == .partial })
    #expect(!r.session.visibleCandidates.contains("w8 y94"))
    #expect(r.session.markedText == "她在公園三不")
    #expect(r.session.segmentTexts == ["她在", "公園", "三", "不"])
    #expect(r.session.isSelecting)

    // The highlight starts at the current text: on a segment already showing 她在 (2nd), ↓ goes to the 3rd.
    let locked = try Recorded(lock + "{Down}{Down}")
    #expect(locked.session.segmentTexts.first == list[2].text)
    #expect(locked.session.currentIndex == 2)
}

@Test("CE38: after a locked English segment, `up` + Space commits the English word up")
func spaceToneOnTail() throws {
    let r = try Recorded("5k4ek7bug{Left}{Down}2")
    #expect(r.session.lockedSegments == [1], "\(r.session.segmentTexts)")
    let locked = r.session.markedText
    r.type("up{Space}")
    #expect(r.committed == locked + " up ", "after a locked English word, `up` + Space is the English word up")
}

@Test("CE5: Enter learns the locked segment once, and the choice applies when typed alone")
func enterLearnsSegment() throws {
    let r = try Recorded(lock + "{Enter}")
    #expect(r.committed == "她在公園三不")
    #expect(r.learned == [["w8 y94", "她在"]])
    r.type("w8{Space}y94")
    #expect(r.session.markedText == "她在")
    #expect(r.session.candidates.first?.source == .learned)
}

@Test("CE9: typing after a lock changes only the tail")
func typingAfterLock() throws {
    let r = try Recorded(lock + "{Right}{Right}{Right}{Right}")
    #expect(r.session.segmentCursor == nil)
    r.type("ji3")
    #expect(r.session.segmentTexts.first == "她在")
    #expect(r.session.markedText == "她在公園三不我")
    #expect(r.session.lockedSegments == [0])
    #expect(r.session.segmentCursor == nil)
    #expect(r.committed.isEmpty)
}

@Test("CE10: picking the original text again releases the lock and learns nothing")
func pickBackReleases() throws {
    let r = try Recorded(lock + "{Down}1")
    #expect(r.session.lockedSegments.isEmpty)
    #expect(r.session.markedText == "他在公園三不")
    r.type("{Enter}")
    #expect(r.committed == "他在公園三不")
    #expect(r.learned.isEmpty)
    let control = try Recorded(lock + "{Enter}")
    #expect(control.learned.count == 1, "positive control")
}

@Test("CE11: Esc steps out of a segment (OD2 C) and clears only at the end")
func escapeLayers() throws {
    let r = try Recorded(sceneA + toFirst + "{Down}{Down}")
    #expect(r.session.markedText == "她在公園三不")
    r.type("{Esc}")
    #expect(r.session.markedText == "他在公園三不", "selection on a segment: back to the text before ↓")
    #expect(r.session.segmentCursor == 0)
    #expect(!r.session.isSelecting)
    #expect(r.last == Response(consumed: true, commit: nil))
    r.type("{Esc}")
    #expect(r.session.segmentCursor == nil, "on a segment, not selecting: back to the end")
    #expect(r.session.markedText == "他在公園三不")
    r.type("{Esc}")
    #expect(r.session.buffer.isEmpty, "at the end: clears")
    #expect(r.committed.isEmpty)

    let locked = try Recorded(lock + "{Esc}")
    #expect(locked.session.markedText == "她在公園三不", "a lock made by a digit stays")
    #expect(locked.session.segmentCursor == nil)

    let end = try Recorded("ji3{Down}{Esc}")
    #expect(end.session.buffer == "ji3" && !end.session.isSelecting, "Stage 2 review: 1st Esc exits review without clearing buffer")
    #expect(end.session.markedText == "我")
    end.type("{Esc}")
    #expect(end.session.buffer.isEmpty, "2nd Esc in Stage 1 clears buffer")
}

@Test("CE12: with Spec 008 off, nothing is learned; on, one choice")
func learningSwitchOff() throws {
    let off = try Recorded(lock + "{Enter}", learning: false)
    #expect(off.committed == "她在公園三不")
    #expect(off.learned.isEmpty)
    let on = try Recorded(lock + "{Enter}", learning: true)
    #expect(on.learned.count == 1, "positive control")
}

@Test("CE15: promote never replaces a locked segment (positive control: without a lock, promote applies)")
func decisionKeepsLock() throws {
    let control = try Recorded(sceneA)
    #expect(control.session.promote(1, ifBuffer: control.session.buffer), "positive control: without a lock, promote applies")
    #expect(control.session.markedText == "他在公園散步")

    let r = try Recorded(lock + "{Right}{Right}{Right}{Right}")
    #expect(!r.session.promote(1, ifBuffer: r.session.buffer))
    #expect(r.session.markedText == "她在公園三不")
}

@Test("CE18: deepen and promote do nothing while the cursor is on a segment")
func noAutomationOnSegment() throws {
    let r = try Recorded("ao6vu;3q2lr3{Left}")
    #expect(r.session.segmentCursor == 1)
    #expect(!r.session.deepen())
    #expect(!r.session.promote(1, ifBuffer: r.session.buffer))
    r.type("{Right}")
    #expect(r.session.segmentCursor == nil)
    #expect(r.session.deepen(), "positive control: at the end without a lock")
    #expect(r.session.promote(1, ifBuffer: r.session.buffer), "positive control")
}

@Test("CE21: a segment whose keys decode only to the raw keys offers only its current text")
func literalOnlySegment() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ce-lex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let zh = dir.appendingPathComponent("zh.tsv"), en = dir.appendingPathComponent("en.tsv")
    try Data("ji3\t我\t10\nji3\t婐\t5\nsu3\t你\t10\n".utf8).write(to: zh)
    try Data("the\t35\n".utf8).write(to: en)
    let r = try Recorded(lexicon: Lexicon(zhURL: zh, enURL: en))
    r.type("ji3s3")
    #expect(r.session.segmentTexts == ["我", "你"], "\(r.session.displayCandidates)")
    #expect(r.decoder.decode("s3", previousLanguage: .zh).candidates.allSatisfy { $0.source == .literal },
            "precondition: the segment's keys decode only to the raw keys")
    r.type("{Left}{Down}")
    #expect(r.session.currentList.map(\.text) == ["你"])
    #expect(r.session.markedText == "我你")
    // Item #179: Esc closes the open list so ← walks segments again.
    r.type("{Esc}{Left}{Down}{Down}")
    #expect(r.session.markedText != "我你", "positive control: the first segment has another candidate")
}

@Test("CE22: the cursor never stops on an unfinished tail (OD9 A)")
func skipsTail() throws {
    let r = try Recorded("5k4ek7j")
    #expect(r.session.segmentTexts == ["這個", "j"])
    r.type("{Left}")
    #expect(r.session.segmentCursor == 0)
    r.type("{Left}")
    #expect(r.session.segmentCursor == 0)
    r.type("{Right}")
    #expect(r.session.segmentCursor == nil)
}

@Test("CE23: focus loss and the English-mode switch send the lock without learning it")
func otherCommitsDoNotLearnLock() throws {
    let focus = try Recorded(lock)
    #expect(focus.session.commitComposition() == "她在公園三不")
    #expect(focus.learned.isEmpty)
    let toggle = try Recorded(lock)
    #expect(toggle.session.toggleEnglishMode() == "她在公園三不")
    #expect(toggle.learned.isEmpty)
    let enter = try Recorded(lock + "{Enter}")
    #expect(enter.learned.count == 1, "positive control")
}

@Test("CE25: a failed learn on Enter still sends the shown text, with one diagnostic and no segment text")
func learnFailureOnEnter() throws {
    let (url, restore) = try readOnlyDictionary()
    defer { restore() }
    let r = try Recorded(lock + "{Enter}", userDictionaryAt: url)
    #expect(r.committed == "她在公園三不")
    let lines = r.session.takeDiagnostics()
    #expect(lines.count == 1)
    #expect(!lines.joined().contains("她在"))
}

@Test("CE26: CompositionSession does not depend on AppKit or InputMethodKit")
func sessionIsPortable() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/TaipoIME/CompositionSession.swift")
    let source = try String(contentsOf: file, encoding: .utf8)
    #expect(source.contains("import TaipoCore"), "positive control: the right file")
    #expect(!source.contains("import AppKit"))
    #expect(!source.contains("import InputMethodKit"))
    #expect(!source.contains("import Cocoa"))
}

@Test("CE29: diagnostics after CE4 and CE25 carry no composed text")
func diagnosticsAreTextFree() throws {
    let plain = try Recorded(lock + "{Enter}")
    let (url, restore) = try readOnlyDictionary()
    defer { restore() }
    let failing = try Recorded(lock + "{Enter}", userDictionaryAt: url)
    let lines = plain.session.takeDiagnostics() + failing.session.takeDiagnostics()
    #expect(!lines.isEmpty, "positive control: the failing learn wrote a line")
    for word in ["她", "他", "在"] { #expect(!lines.joined().contains(word)) }
}

@Test("CE34: punctuation sends the whole shown composition, then the mark (OD4 A, OD13 A)")
func punctuationSendsShown() throws {
    let r = try Recorded(sceneA + toFirst + "{Down}{Down}")
    r.press(.punctuation("<"))
    #expect(r.last == Response(consumed: true, commit: "她在公園三不，"))
    #expect(r.learned == [["w8 y94", "她在"]])
    let plain = try Recorded(sceneA + "{Left}{Left}{Left}")
    #expect(plain.session.segmentCursor == 1)
    plain.press(.punctuation("<"))
    #expect(plain.last == Response(consumed: true, commit: "他在公園三不，"))
    #expect(plain.learned.isEmpty)
}

@Test("CE35: the character before the mark is the last character of the whole sent text")
func punctuationPreviousIsWholeText() throws {
    let style = PunctuationStyle(halfWidth: false, halfWidthAfterASCII: true)
    let r = try Recorded("5k4ek7bug{Left}{Left}", style: style)
    #expect(r.session.segmentTexts == ["這個", "bug"])
    #expect(r.session.segmentCursor == 0)
    r.press(.punctuation("<"))
    #expect(r.last?.commit == "這個 bug,")
    let zh = try Recorded(sceneA + toFirst, style: style)
    zh.press(.punctuation("<"))
    #expect(zh.last?.commit == "他在公園三不，")
}

@Test("CE36: the session reports each segment's UTF-16 range and the current segment")
func segmentRanges() throws {
    let r = try Recorded(sceneA + "{Left}{Left}{Left}")
    #expect(r.session.segmentRanges == [0..<2, 2..<4, 4..<5, 5..<6])
    #expect(r.session.segmentCursor == 1)
    r.type("{Right}{Right}{Right}")
    #expect(r.session.segmentRanges == [0..<2, 2..<4, 4..<5, 5..<6])
    #expect(r.session.segmentCursor == nil)
    let mixed = try Recorded("5k4ek7bug")
    #expect(mixed.session.markedText == "這個 bug")
    #expect(mixed.session.segmentRanges.last?.upperBound == 6)
}

@Test("CE36: after every key of every case, the segment ranges cover the composition exactly")
func segmentRangesCoverEveryCase() throws {
    let cases = try SessionCase.load() + SessionCase.load("composition-edit-cases")
    var checked = 0
    for c in cases {
        let session = try makeSession()
        for key in parseKeys(c.keys) {
            _ = session.handle(key)
            let ranges = session.segmentRanges
            let length = session.markedText.utf16.count
            if length == 0 { #expect(ranges.isEmpty, "\(c.id) \(c.name)"); continue }
            #expect(ranges.first?.lowerBound == 0, "\(c.id) \(c.name)")
            #expect(ranges.last?.upperBound == length, "\(c.id) \(c.name)")
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }, "\(c.id) \(c.name)")
            #expect(ranges.count == session.segmentTexts.count, "\(c.id) \(c.name)")
            if let cursor = session.segmentCursor { #expect(ranges.indices.contains(cursor), "\(c.id) \(c.name)") }
            checked += 1
        }
    }
    #expect(checked > 100)
}

@Test("CE37: after Spec 010 clearing, segment candidates come from the cleared decoder")
func clearingApplies() throws {
    let r = try Recorded(lock + "{Enter}")
    r.type("w8{Space}y94")
    #expect(r.session.markedText == "她在", "positive control: the lock was learned")
    r.type("{Esc}")
    r.decoder.clearUserDictionary()
    r.type("w8{Space}y94")
    #expect(r.session.markedText == "他在")
    r.type("{Left}{Down}")
    #expect(!r.session.currentList.contains { $0.source == .learned })
    #expect(r.session.currentList.first?.text == "他在")
}

@Test("CE39: deepen does nothing once a segment is locked")
func deepenKeepsLock() throws {
    let control = try Recorded("ao6vu;3q2lr3")
    #expect(control.session.deepen(), "positive control")
    let r = try Recorded("ao6vu;3q2lr3{Left}{Left}{Down}2{Right}{Right}")
    #expect(r.session.lockedSegments == [0])
    #expect(r.session.segmentCursor == nil)
    let marked = r.session.markedText
    #expect(!r.session.deepen())
    #expect(r.session.markedText == marked)
}

@Test("CE43: a highlight on a segment changes that segment, not the selection state, and learns nothing")
func highlightOnSegment() throws {
    let r = try Recorded(sceneA + toFirst)
    r.session.highlight(1)
    #expect(r.session.markedText == "她在公園三不")
    #expect(!r.session.isSelecting)
    #expect(r.learned.isEmpty)
    r.session.highlight(99)
    #expect(r.session.markedText == "她在公園三不")
}

@Test("CE44: a click on a segment candidate keeps the composition; at the end it commits (OD3 A)")
func clickOnSegment() throws {
    let r = try Recorded(sceneA + toFirst)
    #expect(r.session.select(1) == nil)
    #expect(r.session.segmentTexts.first == "她在")
    #expect(r.session.segmentCursor == 0)
    #expect(!r.session.buffer.isEmpty)
    let end = try Recorded(sceneA)
    #expect(end.session.select(1) == "他在公園散步")
    #expect(end.session.buffer.isEmpty)
}

@Test("CE45: releasing the last lock after typing keeps the shown text and learns nothing")
func releaseAfterTyping() throws {
    let r = try Recorded(lock + "ji3")
    #expect(r.session.markedText == "她在公園三不我")
    for _ in 0..<10 where r.session.segmentCursor != 0 { r.type("{Left}") }
    #expect(r.session.segmentCursor == 0)
    r.type("{Down}1")
    #expect(r.session.lockedSegments.isEmpty)
    #expect(r.session.markedText == "他在公園三不我")
    // Spec 036 Behavior 17: typing `ji3` pinned the first four segments, so releasing the lock no longer
    // turns the whole buffer back into the tail. The tail list still starts with the tail's shown text.
    #expect(r.session.key2TextInput == "ji3")
    #expect(r.session.displayCandidates.first == "我", "the tail list starts with the tail's shown text")
    r.type("{Enter}")
    #expect(r.committed == "他在公園三不我")
    #expect(r.learned.isEmpty)

    let kept = try Recorded(lock + "ji3{Enter}")
    #expect(kept.committed == "她在公園三不我")
    #expect(kept.learned == [["w8 y94", "她在"]])
}
