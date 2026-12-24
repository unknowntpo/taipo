import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 071 ST15: the split of a sentence into characters (Spec 036 Behavior 2) is shared by the Mac and the iPhone, so
// it also changed with the trial switch off. This file uses only calls that commit a9edc62f has too: the first test
// passes on both versions, the second one only on the new one.

/// A host field: every write, in order.
private final class Field: TextTarget {
    private(set) var marked = ""
    private(set) var sent = ""
    func insert(_ string: String) { marked = ""; sent += string }
    func setMarked(_ string: String) { marked = string }
    func unmark() {
        sent += marked
        marked = ""
    }
    func deleteBackward() { sent += "⌫" }
    func moveCursor(by offset: Int) { sent += "↔" }
}

/// The iPhone keyboard with 「打標點先不送出」 off.
private final class OffPhone {
    let field = Field()
    let bridge: KeyboardBridge
    private let dir: URL
    var session: CompositionSession { bridge.session }

    init(_ keys: String, _ shown: String) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-071off-\(UUID().uuidString)")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                         wholeSentenceKey2Text: { true }, isSecureInput: { false },
                                         keepPunctuationInComposition: { false })
        bridge = KeyboardBridge(session: session, target: HostOutlet(host: field) { 0 })
        for ch in keys { bridge.press(ch == " " ? .space : .char(ch)) }
        _ = bridge.insertGenerated([shown], ifBuffer: keys)
        try #require(field.marked == shown && session.buffer == keys, "\(field.marked)")
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// A tap on the first `old` of the draft and on `new` in its list, as in `InlineDraftCoordinator.pick`.
    func pick(_ old: String, _ new: String) throws {
        let draft = try #require(session.inlineDraft())
        let index = try #require(draft.grains.firstIndex { $0.text == old })
        let target = try #require(draft.target(at: index))
        let result = session.nearReadingRequest(for: target).map {
            session.applyNearReading(NearCharacter(text: new, keys: nil), for: $0)
        } ?? session.applyInlineEdit(target, .replace(new))
        guard case .applied = result else {
            Issue.record("not applied: \(old) \(new)")
            return
        }
        bridge.syncMarkedText()
    }

    /// The keys under the draft, from its first character to its last; a part that cannot be split counts once.
    var draftKeys: String {
        let bytes = Array(session.buffer.utf8)
        var ranges: [Range<Int>] = []
        for grain in session.inlineDraft()?.grains ?? [] where ranges.last != grain.keyRange { ranges.append(grain.keyRange) }
        return ranges.map { String(decoding: bytes[$0], as: UTF8.self) }.joined()
    }
}

/// `pick`: the character that is changed to 握. `own`: the keys of each character and word now, without Spaces.
private let rows: [(keys: String, shown: String, pick: String, own: [String])] = [
    ("ji3ul42026", "我要2026", "要", ["ji3", "ul4", "2026"]),
    ("ji3ul4 23", "我要23", "要", ["ji3", "ul4", "23"]),
    ("meeting 32u03", "meeting 3點", "點", ["meeting", "3", "2u03"]),
    ("283eo30912345678", "打給0912345678", "給", ["283", "eo3", "0912345678"]),
    ("iphone16cp3ejo4", "iPhone16很貴", "很", ["iphone16", "cp3", "ejo4"]),
    ("eo3ji320ek7", "給我20個", "我", ["eo3", "ji3", "20", "ek7"]),
    ("ji3ul4 2026", "我要 2026", "要", ["ji3", "ul4", "2026"]),
    ("nj/4tj npm c.4s/6m/4", "送出 npm 後能用", "後", ["nj/4", "tj", "npm", "c.4", "s/6", "m/4"]),
    ("ji3ao6204z83", "我沒辦法", "沒", ["ji3", "ao6", "204", "z83"]),
]

@Suite("Spec 071 ST15: the switch is off")
struct SwitchedOffDraftTests {
    @Test("ST15: what is shown, what is sent and all the keys together are the same as before the shared split fix", arguments: rows.indices)
    func sameTextAndKeys(index: Int) throws {
        let (keys, shown, old, _) = rows[index]
        let changed = shown.replacingOccurrences(of: old, with: "握")

        // Reading the draft changes nothing, and its parts hold every key once.
        let read = try OffPhone(keys, shown)
        let draft = try #require(read.session.inlineDraft())
        #expect(draft.text == shown && draft.grains.map { $0.text + $0.separatorAfter }.joined() == shown)
        #expect(read.draftKeys == keys)
        let panel = try #require(read.session.segmentEditSnapshot())
        #expect(panel.text == shown && panel.pieces.map(\.keys).joined() == keys)
        #expect(read.field.marked == shown && read.field.sent.isEmpty && read.session.buffer == keys)

        for key in [Key.enter, .punctuation("，")] {
            let end = key == .enter ? "" : "，"
            let plain = try OffPhone(keys, shown)
            _ = plain.session.inlineDraft()
            plain.bridge.press(key)
            #expect(plain.field.sent == shown + end && plain.field.marked.isEmpty && plain.session.buffer.isEmpty)

            let picked = try OffPhone(keys, shown)
            try picked.pick(old, "握")
            #expect(picked.field.marked == changed && picked.session.buffer == keys && picked.draftKeys == keys)
            picked.bridge.press(key)
            #expect(picked.field.sent == changed + end && picked.session.buffer.isEmpty)
        }

        let undone = try OffPhone(keys, shown)
        try undone.pick(old, "握")
        #expect(undone.session.undoInlineEdit() != nil)
        undone.bridge.syncMarkedText()
        #expect(undone.field.marked == shown && undone.session.buffer == keys && undone.draftKeys == keys)
        undone.bridge.press(.enter)
        #expect(undone.field.sent == shown)
    }

    @Test("ST15: what differs is the cut: every character and word has its own keys, so Backspace after a change keeps the change", arguments: rows.indices)
    func ownKeys(index: Int) throws {
        let (keys, shown, old, own) = rows[index]
        let phone = try OffPhone(keys, shown)
        let grains = try #require(phone.session.inlineDraft()).grains
        #expect(grains.map { $0.keys.trimmingCharacters(in: .whitespaces) } == own)
        try phone.pick(old, "握")
        phone.bridge.press(.backspace)
        // When the changed character is the last one, it is the one that loses a key.
        let place = try #require(shown.range(of: old))
        let kept = String(shown[..<place.lowerBound]) + (shown.hasSuffix(old) ? "" : "握")
        #expect(phone.field.marked.hasPrefix(kept), "\(phone.field.marked)")
    }
}
