import Foundation
import TaipoIME
import Testing

@Suite("Spec 065 DF3: the field a draft belongs to")
struct HostDraftFieldTests {
    private static let a = UUID(), b = UUID()

    /// 「沒但法」 (每但法 before the pick) typed after `before`, in a host that shows the draft or not.
    private func field(_ document: UUID?, before: String?, after: String? = nil, shows: Bool) -> HostDraftField {
        var field = HostDraftField(HostFieldSnapshot(document: document, before: before, after: after))
        for draft in ["每", "每但", "每但法", "沒但法"] {
            field.wrote(draft)
            field.observe(HostFieldSnapshot(document: document, before: shows ? (before ?? "") + draft : before, after: after))
        }
        return field
    }

    private func match(_ field: HostDraftField, _ document: UUID?, _ before: String?, _ after: String? = nil,
                       selected: String? = nil) -> HostDraftField.Match {
        field.match(HostFieldSnapshot(document: document, before: before, after: after, selected: selected), drafts: ["沒但法", "每但法"])
    }

    @Test("DF3: another document is another field, whatever text it shows")
    func anotherDocument() {
        for shows in [true, false] {
            let f = field(Self.a, before: "前文", shows: shows)
            for before in [nil, "", "前文", "前文沒但法", "沒但法", "別的"] { #expect(match(f, Self.b, before) == .moved, "\(before ?? "nil")") }
        }
    }

    @Test("DF3: without a usable identifier, unrelated text is another field")
    func unrelatedText() {
        for id in [nil, Self.a] {
            for shows in [true, false] {
                let f = field(id, before: "前文", shows: shows)
                #expect(match(f, id, "乙欄的文字") == .moved)
                #expect(match(f, id, "乙欄說沒但法") == .moved, "the same end, another text before it")
            }
        }
    }

    @Test("DF3: typing on in one field is never another field: late, cut, empty or missing text, no identifier")
    func theDraftStays() {
        for id in [nil, Self.a] {
            for anchor in [nil, "", "前文", "第一行。\n前文 "] as [String?] {
                for shows in [true, false] {
                    let f = field(id, before: anchor, shows: shows)
                    let full = (anchor ?? "") + "沒但法"
                    let shown: [String?] = [nil, "", "\n", full, "更早的" + full, (anchor ?? "") + "每但", (anchor ?? "") + "每", "但法", "法", anchor]
                    for now in shown {
                        for document in [id, nil] { #expect(match(f, document, now) != .moved, "\(anchor ?? "nil") → \(now ?? "nil")") }
                    }
                }
            }
        }
    }

    @Test("DF3: the first key saw the text late: the field is learned again, never lost")
    func aLateFirstText() {
        for id in [nil, Self.a] {
            var f = HostDraftField(HostFieldSnapshot(document: id, before: "文章"))
            f.wrote("我")
            #expect(match(f, id, "文章你好") != .moved)
            f.observe(HostFieldSnapshot(document: id, before: "文章你好"))
            f.wrote("我朋")
            f.observe(HostFieldSnapshot(document: id, before: "文章你好我朋"))
            f.wrote("我朋友")
            #expect(f.match(HostFieldSnapshot(document: id, before: "文章你好我朋友"), drafts: ["我朋友"]) == .same)
            // A part was sent, the rest goes on.
            f.sent()
            f.wrote("友")
            #expect(f.match(HostFieldSnapshot(document: id, before: "別的說法我朋友"), drafts: ["友"]) != .moved)
        }
    }

    @Test("DF3: a late result is written only with evidence: full, cut or old text of the same place")
    func evidence() {
        for shows in [true, false] {
            let f = field(Self.a, before: "前文", shows: shows)
            let here = shows ? ["前文沒但法", "前文每但法", "但法", "法", "更早的前文沒但法"] : ["前文", "文", "更早的前文"]
            for now in here { #expect(match(f, Self.a, now) == .same, "\(shows) \(now)") }
            #expect(match(f, Self.a, "") == .unknown)
            #expect(match(f, Self.a, here[0], "後文") == .unknown, "text after the caret")
            #expect(match(f, Self.a, here[0], selected: "選取") == .unknown)
            #expect(match(f, Self.a, "前文沒") == .unknown, "the caret inside the draft")
        }
        // A host that never tells any text: the identifier is the evidence.
        #expect(match(field(Self.a, before: nil, shows: false), Self.a, nil) == .same)
        // No identifier: only with text before the draft.
        #expect(match(field(nil, before: nil, shows: false), nil, nil) == .unknown)
        #expect(match(field(nil, before: "", shows: true), nil, "沒但法") == .unknown)
        #expect(match(field(nil, before: "前文", shows: true), nil, "前文沒但法") == .same)
    }

    @Test("DF3: the same words earlier in the document are another place")
    func theSameWordsEarlier() {
        let f = field(Self.a, before: "首段沒但法後段", shows: true)
        #expect(match(f, Self.a, "首段沒但法後段沒但法") == .same)
        #expect(match(f, Self.a, "首段沒但法", "後段沒但法") == .unknown)
        #expect(match(f, Self.a, "首段沒但法") == .unknown, "also when the host does not tell the text after the caret")
    }

    @Test("DF3: one identifier for two fields: another end of the text is another field, the same end is not written")
    func aSharedIdentifier() {
        #expect(match(field(Self.a, before: "甲說", shows: true), Self.a, "乙說沒但法") == .moved)
        #expect(match(field(Self.a, before: "", shows: true), Self.a, "乙說沒但法") != .same)
        #expect(match(field(Self.a, before: "", shows: true), Self.a, "沒但法", "乙的後文") != .same)
    }

    /// Measured in `testHX1b`: SwiftUI's `TextEditor` made plain text of the marked text while it was typed. The rest of
    /// the draft went on, and the text that stayed before the caret was an ever older draft.
    @Test("DF3: the host keeps an early draft as text: a long draft typed after it is still in its field")
    func anEarlyDraftBecameText() {
        for id in [nil, Self.a] {
            var f = HostDraftField(HostFieldSnapshot(document: id))
            f.wrote("好喔這個分段")
            f.wrote("好喔這個分段g")
            f.observe(HostFieldSnapshot(document: id, before: "好喔這個分段"))
            var draft = "好喔這個分段"
            for key in "上次的文章比較長所以我打了很多字還沒有送出去呢" {
                draft.append(key)
                let host = HostFieldSnapshot(document: id, before: "好喔這個分段g")
                #expect(f.match(host, drafts: [draft]) != .moved, "\(draft)")
                f.wrote(draft)
                f.observe(host)
            }
        }
    }

    /// Typing and deleting one key shows the same two versions again and again.
    @Test("DF3: a version that comes back is kept once, and the first versions stay")
    func versionsAreKeptOnce() {
        func typed(_ times: Int) -> HostDraftField {
            var f = HostDraftField(HostFieldSnapshot(document: Self.a, before: "前文"))
            f.observe(HostFieldSnapshot(document: Self.a, before: "前文"))
            for _ in 0 ..< times { for draft in ["好喔", "好喔這", "好喔"] { f.wrote(draft) } }
            f.observe(HostFieldSnapshot(document: Self.a, before: "前文"))
            return f
        }
        #expect(typed(1000) == typed(1))
        var f = typed(1)
        for i in 0 ..< 1000 { f.wrote("另一句\(i)") }
        #expect(f.match(HostFieldSnapshot(document: Self.a, before: "前文好喔"), drafts: ["另一句999"]) != .moved)
    }

    /// A host that counts the marked text and tells only 3 characters: they are the end of the draft, not the text before it.
    @Test("DF3: the end of the draft is not learned as the text before it")
    func theTailOfTheDraftIsNoAnchor() {
        var f = HostDraftField(HostFieldSnapshot(document: Self.a, before: "丁"))
        f.wrote("天地玄黃")
        for _ in 0 ..< 2 {
            f.observe(HostFieldSnapshot(document: Self.a, before: "地玄黃"))
            f.newMoment()
        }
        f.wrote("天地")
        #expect(f.match(HostFieldSnapshot(document: Self.a, before: "丁天地"), drafts: ["天地"]) != .moved)
    }

    @Test("DF3: spaces, line ends and quotes that the host changes are no other text")
    func hostSpacing() {
        var f = HostDraftField(HostFieldSnapshot(document: Self.a, before: "前文 "))
        f.wrote("上次的 feature")
        f.observe(HostFieldSnapshot(document: Self.a, before: "前文\u{A0}上次的\u{A0}feature"))
        #expect(f.match(HostFieldSnapshot(document: Self.a, before: "前文\u{A0}上次的\u{A0}feature\n"), drafts: ["上次的 feature"]) == .same)
    }
}
