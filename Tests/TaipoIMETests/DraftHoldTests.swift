import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Spec 065 DF18: while no field is known nothing leaves the draft, whichever key or tap asks for it.
@Suite("Spec 065 DF18: the draft stays while it may not be sent")
struct DraftHoldTests {
    private final class Typist {
        let session: CompositionSession
        var isAllowed = true
        private(set) var learned = 0

        init(whole: Bool, vim: Bool = false) throws {
            let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("taipo-065-\(UUID().uuidString)/user.json"))
            session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, wholeSentenceKey2Text: { whole },
                                         vimEditNavigation: { vim }, keepsShownTextWhileEditing: true)
            session.onLearn = { [unowned self] _, _ in learned += 1 }
            session.maySend = { [unowned self] in isAllowed }
        }
        func type(_ keys: String) { for key in keys { _ = session.handle(key == " " ? .space : .char(key)) } }
    }

    private static let sending: [Key] = [.space, .enter, .equals, .pageUp, .pageDown, .shiftTab, .keypadDigit(1), .punctuation("，"), .other]
    private static let others: [Key] = [.down, .char("1"), .char("2"), .char("-"), .tab, .left, .right, .up, .char("u"), .char("4")]

    @Test("DF18: control: these keys send a short draft of the rule engine")
    func theKeysSend() throws {
        for key in Self.sending {
            let typist = try Typist(whole: false)
            typist.type("ji3")
            #expect(typist.session.handle(key).commit != nil, "\(key)")
            #expect(typist.session.buffer == "", "\(key)")
        }
    }

    @Test("DF18: every key, in every state of the draft: nothing is sent, nothing is learned, no key of the draft is lost",
          arguments: [("rule", "ji3", 0), ("rule, English", "hello", 0), ("rule, two words", "ji3cl3", 0), ("rule, long", String(repeating: "ji3", count: 12), 0),
                      ("whole", "ji3cl3", 1), ("whole, full", String(repeating: "ji3", count: 54), 1), ("vim", "ji3cl3", 2)])
    func nothingLeaves(_ name: String, _ keys: String, _ kind: Int) throws {
        for first in [nil, .down, .tab, .left] as [Key?] {
            let typist = try Typist(whole: kind > 0, vim: kind == 2), session = typist.session
            typist.isAllowed = false
            typist.type(keys)
            let kept = session.buffer
            #expect(keys.hasPrefix(kept) && !kept.isEmpty, "\(name): at most the last keys are not taken")
            #expect(kept.count == min(keys.count, kind > 0 ? CompositionSession.wholeSentenceMaxKeys : CompositionSession.autoCommitAbove), "\(name)")
            if kind > 0, keys.count < 10 { session.insertGenerated(["我好", "我號"], ifBuffer: keys) }
            if let first { _ = session.handle(first) }
            for key in Self.sending + Self.others + Self.sending {
                let response = session.handle(key)
                #expect(response == Response(consumed: true, commit: nil), "\(name), \(String(describing: first)), \(key)")
                #expect(session.buffer.hasPrefix(kept), "\(name), \(String(describing: first)), \(key): \(session.buffer)")
            }
            for index in 0 ..< 2 { #expect(session.select(index) == nil, "\(name)") }
            #expect(session.commitComposition() == nil, "\(name)")
            #expect(session.buffer.hasPrefix(kept) && typist.learned == 0, "\(name)")

            typist.isAllowed = true
            let shown = session.markedText
            #expect(session.commitComposition() == shown && !shown.isEmpty, "\(name): then it goes as it is shown")
            #expect(session.buffer == "", "\(name)")
        }
    }

    @Test("DF18: the first tone still joins the syllable; a long draft goes on when it may be sent again")
    func composingGoesOn() throws {
        let tone = try Typist(whole: false)
        tone.isAllowed = false
        tone.type("up ")
        #expect(tone.session.buffer == "up ")
        let long = try Typist(whole: false)
        long.isAllowed = false
        long.type(String(repeating: "ji3", count: 12))
        long.isAllowed = true
        #expect(long.session.handle(.char("j")).commit?.isEmpty == false)
        #expect(long.session.buffer.hasSuffix("j"))
    }

    @Test("DF18: text edited in the panel is not taken from the draft either")
    func editedText() throws {
        final class Field: TextTarget {
            var calls = 0
            func insert(_ string: String) { calls += 1 }
            func setMarked(_ string: String) { calls += 1 }
            func unmark() { calls += 1 }
            func deleteBackward() { calls += 1 }
            func moveCursor(by offset: Int) { calls += 1 }
        }
        let typist = try Typist(whole: false), field = Field(), bridge = KeyboardBridge(session: typist.session, target: field)
        typist.type("ji3")
        typist.isAllowed = false
        bridge.commitEdited("我們")
        #expect(field.calls == 0 && typist.session.buffer == "ji3")
        typist.isAllowed = true
        bridge.commitEdited("我們")
        #expect(field.calls == 1 && typist.session.buffer == "")
    }

    @Test("DF20: an answer that comes while the field looks empty changes the draft and its candidates; the field gets it with the next key")
    func answerForAnEmptiedField() throws {
        final class Field: TextTarget {
            var marked: [String] = []
            func insert(_ string: String) {}
            func setMarked(_ string: String) { marked.append(string) }
            func unmark() {}
            func deleteBackward() {}
            func moveCursor(by offset: Int) {}
        }
        let typist = try Typist(whole: true), field = Field(), bridge = KeyboardBridge(session: typist.session, target: field)
        var isEmptied = false
        bridge.isFieldEmptied = { isEmptied }
        for key in "ji3cl3" { bridge.press(.char(key)) }
        let writes = field.marked.count
        #expect(!typist.session.hasGeneratedForCurrentBuffer)
        isEmptied = true
        #expect(bridge.insertGenerated(["我號", "我好"], ifBuffer: "ji3cl3"))
        #expect(field.marked.count == writes)
        #expect(typist.session.markedText == "我號" && typist.session.currentDisplayCandidates.first == "我號")
        #expect(typist.session.hasGeneratedForCurrentBuffer)
        isEmptied = false
        bridge.syncMarkedText()
        #expect(field.marked.count == writes + 1 && field.marked.last == "我號")
    }

    @Test("DF18: a new way to end a draft has to be listed here, and to ask first")
    func everyEndAsks() throws {
        let session = SourceFunction.all(in: try KeyboardSource.read("Sources/TaipoIME/CompositionSession.swift"))
        let ends = session.filter { $0.name != "clear" && $0.body.contains(#/(^|[^.\w])clear\(\)/#) }.map(\.name)
        // Not a send: a password field, Escape and Backspace of the user, the last character deleted in the picker, another field.
        #expect(Set(ends) == ["respond", "discardComposition", "edit", "commitShown", "commitRest", "finishWithEditedText"])
        for name in ["commitShown", "commitRest", "autoCommit"] {
            #expect(session.contains { $0.name == name && $0.body.contains("maySend()") }, "\(name)")
        }
        let model = SourceFunction.all(in: try KeyboardSource.read("iOS/Keyboard/KeyboardViewController.swift"))
        #expect(Set(model.filter { $0.body.contains("englishComposition.clear()") }.map(\.name)) == ["commitEnglishText", "sendEnglishDraft", "dropDraft", "hostChanged"])
        #expect(model.contains { $0.name == "commitEnglishText" && $0.first.hasPrefix("guard maySendDraft") })
        // Spec 080 Behavior 9: the same question as `commitEnglishText`, asked after the wait for the model. The draft ends
        // only inside `HostOutlet.sendDraft`, which refuses another field before it takes the text: a refusal keeps it.
        #expect(model.contains {
            $0.name == "sendEnglishDraft" && $0.first == "guard finishEnglishConversion(), isEnglishComposing, maySendDraft else { return false }"
                && $0.body.contains(#/target\.sendDraft\(from: start\) \{\s+let text = englishComposition\.commitText\s+englishComposition\.clear\(\)/#)
                && $0.body.ranges(of: "englishComposition.clear()").count == 1
        })
        // Its only caller asks before the wait too.
        #expect(model.filter { $0.name != "sendEnglishDraft" && $0.body.contains("sendEnglishDraft(") }.map(\.name) == ["sendDraftForPageChange"])
        #expect(model.contains { $0.name == "sendDraftForPageChange" && $0.first.hasPrefix("if controller != nil, focusGate.maySendNow(),") })
        #expect(model.contains { $0.name == "hostChanged" && $0.body.contains("!focusGate.knowsField { return }") })
    }
}
