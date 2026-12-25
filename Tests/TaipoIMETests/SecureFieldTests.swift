import Foundation
import TaipoCore
@testable import TaipoIME
import Testing

/// A host field that can become a password field inside any write, before the write returns, and can tell the keyboard
/// at once. Spec 065 Behavior 10: what is written here after that is a leak.
@MainActor
private final class HostField: @preconcurrency TextTarget {
    var id: UUID?
    var isSecure = false
    private(set) var text = "", marked = ""
    /// Every write, in order; an empty text counts.
    private(set) var calls: [String] = []
    /// The field becomes a password field inside the write with this number, counted from now.
    var becomesSecureInWrite: Int?
    /// Runs once, inside the next write, before it returns.
    var duringNextWrite: (() -> Void)?
    var willWrite: () -> Void = {}, wasEdited: () -> Void = {}, tellsKeyboard: () -> Void = {}

    init(id: UUID? = UUID()) { self.id = id }

    private func call(_ name: String, _ act: () -> Void) {
        willWrite()
        calls.append(name)
        act()
        let during = duringNextWrite
        duringNextWrite = nil
        during?()
        guard let left = becomesSecureInWrite else { return }
        becomesSecureInWrite = left == 1 ? nil : left - 1
        if left == 1 { isSecure = true }
        tellsKeyboard()
    }
    func insert(_ string: String) { call("insert \(string)") { text += string; marked = "" }; wasEdited() }
    func setMarked(_ string: String) { call("mark \(string)") { marked = string } }
    func unmark() { call("unmark") { text += marked; marked = "" }; wasEdited() }
    func deleteBackward() { call("delete") { text = String(text.dropLast()) }; wasEdited() }
    func moveCursor(by offset: Int) { call("cursor \(offset)") {} }
}

/// The real gate, outlet, bridge and session in the order of `KeyboardModel`, and a focus that can go to another field.
@MainActor
private final class Keyboard: DraftFocusOwner {
    var host: HostField { didSet { connect() } }
    private(set) var gate: DraftFocusGate!
    private(set) var outlet: HostOutlet!
    private(set) var bridge: KeyboardBridge!
    var session: CompositionSession { bridge.session }
    private(set) var secured = 0, ordinary = 0
    var railEpoch = 0
    private var timers: [@MainActor () -> Void] = []
    /// Runs after all checks of a key and before its first write.
    var beforeWrite: (() -> Void)?

    /// `TextTarget` of whatever field has the focus.
    private final class Focus: @preconcurrency TextTarget {
        unowned let keyboard: Keyboard
        init(_ keyboard: Keyboard) { self.keyboard = keyboard }
        @MainActor func insert(_ string: String) { keyboard.host.insert(string) }
        @MainActor func setMarked(_ string: String) { keyboard.host.setMarked(string) }
        @MainActor func unmark() { keyboard.host.unmark() }
        @MainActor func deleteBackward() { keyboard.host.deleteBackward() }
        @MainActor func moveCursor(by offset: Int) { keyboard.host.moveCursor(by: offset) }
    }

    init(_ host: HostField, _ keys: String = "", answer: String? = nil) throws {
        self.host = host
        gate = DraftFocusGate(owner: self) { [unowned self] _, act in timers.append(act) }
        outlet = HostOutlet(host: Focus(self)) { [unowned self] in MainActor.assumeIsolated { gate.ordinaryField() } }
            document: { [unowned self] in MainActor.assumeIsolated { hostDocument } }
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-065-\(UUID().uuidString)/user.json"))
        bridge = KeyboardBridge(session: CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                                            isSecureInput: { [unowned self] in MainActor.assumeIsolated { gate?.isSecure ?? false } },
                                                            keepsShownTextWhileEditing: true),
                                target: outlet)
        connect()
        gate.match()
        for key in keys { press(.char(key)) }
        if let answer { bridge.insertGenerated([answer], ifBuffer: keys) }
    }
    private func connect() {
        host.willWrite = { [unowned self] in gate.willWrite() }
        host.wasEdited = { [unowned self] in gate.edited() }
        host.tellsKeyboard = { [unowned self] in report() }
    }

    var hostDocument: UUID? { host.id }
    var hostField: HostFieldSnapshot { HostFieldSnapshot(document: host.id, before: isFieldSecure ? nil : host.text) }
    var isFieldSecure: Bool { host.isSecure }
    var isDraftOpen: Bool { bridge != nil && (!session.buffer.isEmpty || bridge.showsDeletedDraft) }
    var shownDrafts: [String] { [session.markedText] }
    func dropDraft() { bridge.discardComposition(); gate.wrote("") }
    func fieldBecameSecure() { secured += 1; dropDraft() }
    func fieldBecameOrdinary() { ordinary += 1 }
    func resumeDraft(rewrite: Bool) {
        if rewrite { bridge.reassertMarked() }
        bridge.syncMarkedText()
        if !isDraftOpen { gate.wrote("") }
    }

    func report() { gate.enter(); gate.hostReported(); gate.match() }
    func timeIsUp() { let due = timers; timers = []; due.forEach { $0() } }
    func go(to field: HostField) { host = field; report() }

    func press(_ key: Key) {
        gate.enter()
        if gate.waits({ [unowned self] in press(key) }) { return }
        gate.match()
        if gate.isSecure { return asItIs(key) }
        if [.enter, .punctuation("，")].contains(key), gate.keepsDraftFromSending() { return }
        beforeWrite?()
        if outlet.losesKey({ bridge.press(key) }) { asItIs(key) }
        gate.wrote(session.markedText)
    }
    private func asItIs(_ key: Key) {
        switch key {
        case let .char(c), let .punctuation(c): outlet.insert(String(c))
        case .enter: outlet.insert("\n")
        case .space: outlet.insert(" ")
        default: outlet.deleteBackward()
        }
    }
    func deleteFirstGrain() throws {
        let target = try #require(session.inlineDraft()?.target(at: 0))
        guard gate.mayEdit() else { return }
        _ = session.applyInlineEdit(target, .delete)
        guard gate.mayTap() else { return }
        bridge.syncMarkedText()
        gate.wrote(session.markedText)
    }
}

@Suite("Spec 065 Behavior 10: one entrance, one change, one outlet")
@MainActor
struct SecureFieldTests {
    /// Every question the keyboard asks the gate.
    private static let questions: [(name: String, ask: @MainActor (Keyboard) -> Void)] = [
        ("enter", { $0.gate.enter() }),
        ("match", { $0.gate.match() }),
        ("hostReported", { $0.gate.hostReported() }),
        ("waits", { _ = $0.gate.waits {} }),
        ("mayWriteNow", { _ = $0.gate.mayWriteNow() }),
        ("mayTap", { _ = $0.gate.mayTap() }),
        ("maySendNow", { _ = $0.gate.maySendNow() }),
        ("mayTapToSend", { _ = $0.gate.mayTapToSend() }),
        ("mayInsertResult", { _ = $0.gate.mayInsertResult() }),
        ("keepsDraftFromSending", { _ = $0.gate.keepsDraftFromSending() }),
        ("mayEdit", { _ = $0.gate.mayEdit() }),
        ("mayWriteLate", { _ = $0.gate.mayWriteLate() }),
        ("mayWriteLate, no identifier at the first key", { _ = $0.gate.mayWriteLate(startedIn: nil) }),
        ("mayWriteLate, another identifier", { _ = $0.gate.mayWriteLate(startedIn: UUID()) }),
        ("mayWriteOnClose", { _ = $0.gate.mayWriteOnClose() }),
        ("ordinaryField", { _ = $0.gate.ordinaryField() }),
        ("takesKey", { keyboard in keyboard.gate.during(keyboard.gate.touchOrigin()) { _ = keyboard.gate.takesKey() } }),
    ]

    @Test("DF9, DF10: whatever is asked first finds the password field, also without an identifier; the change is made once and writes nothing")
    func everyQuestionIsAnEntrance() throws {
        for (name, ask) in Self.questions {
            for id in [UUID(), nil] {
                let what = "\(name), identifier \(id != nil)", host = HostField(id: id), keyboard = try Keyboard(host, "ji3")
                let calls = host.calls, epoch = keyboard.railEpoch
                #expect(host.marked == "我", "\(what)")
                host.isSecure = true
                for _ in 0 ..< 2 {
                    ask(keyboard)
                    #expect(keyboard.secured == 1 && keyboard.session.buffer == "" && keyboard.gate.isSecure, "\(what)")
                    #expect(host.calls == calls, "\(what)")
                    #expect(keyboard.railEpoch == epoch + 1, "\(what): a tap that began before is void")
                }
                keyboard.press(.char("a"))
                #expect(host.calls == calls + ["insert a"], "\(what)")
                host.isSecure = false
                for key in "ji3" { keyboard.press(.char(key)) }
                #expect(keyboard.ordinary == 1 && host.marked == "我", "\(what): an ordinary field again")
            }
        }
    }

    @Test("DF9: every function of the gate that is a question starts with the entrance")
    func theGateHasNoOtherQuestion() throws {
        let source = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIME/DraftFocusGate.swift"), encoding: .utf8)
        // What the keyboard tells the gate; nothing is decided there.
        let told = ["hostChanged", "selectionChanged", "closed", "willWrite", "edited", "wrote"]
        let names = source.matches(of: #/public func (\w+)\(/#).map { String($0.1) }
        // Asked after the entrance, of the field it found.
        let afterEntrance = ["touchOrigin": "every caller enters first", "userActs": "every caller enters first",
                             "hasLeft": "a key asks for the field first; a late record checks the secure state and the field itself",
                             "during": "whose key it is; nothing is asked", "isSameField": "compares two fingers",
                             "mayWriteKey": "HostOutlet asked ordinaryField for this write; the host is not asked again"]
        let asked = Set(Self.questions.map { String($0.name.prefix { $0 != "," }) })
        #expect(Set(names).subtracting(told).subtracting(afterEntrance.keys) == asked)
        #expect(Set(told).union(afterEntrance.keys).isSubset(of: names), "an old name in the list")
    }

    @Test("DF9: while the identifier of a password field is gone, or the keyboard closes, the field does not become an ordinary one")
    func aPasswordFieldIsLeftOnlyWithProof() throws {
        func inPasswordField() throws -> (Keyboard, HostField) {
            let host = HostField(), keyboard = try Keyboard(host)
            host.isSecure = true
            keyboard.report()
            (host.id, host.isSecure) = (nil, false)
            return (keyboard, host)
        }
        let (back, host) = try inPasswordField()
        #expect(!back.gate.enter())
        host.id = UUID()
        #expect(!back.gate.enter(closing: true), "the keyboard closes: the host may tell anything")
        #expect(back.gate.enter() && back.ordinary == 1)

        // The host gives no identifier any more: the end of the wait counts.
        let (lost, _) = try inPasswordField()
        lost.report()
        #expect(!lost.gate.enter())
        lost.timeIsUp()
        #expect(lost.gate.enter() && lost.ordinary == 1)
    }

    @Test("DF11: the field becomes a password field in step 1, 2 or 3 of a write: the steps after it are not taken, told or not")
    func theRestOfAWriteIsNotTaken() throws {
        let steps: [DraftWrite] = [.marked(""), .unmark, .insert("我們")]
        for step in 1 ... 3 {
            let host = HostField(), keyboard = try Keyboard(host, "ji3"), calls = host.calls
            host.becomesSecureInWrite = step
            keyboard.outlet.writeDraft(steps)
            #expect(host.calls == calls + ["mark ", "unmark", "insert 我們"].prefix(step), "step \(step)")
            #expect(keyboard.session.buffer == "" && keyboard.gate.ordinaryField() == nil)
        }
        for step in 1 ... 2 {
            let host = HostField(), keyboard = try Keyboard(host, "ji3"), calls = host.calls
            host.becomesSecureInWrite = step
            keyboard.press(.enter)
            #expect(host.calls == calls + ["insert 我"], "Enter, step \(step): the draft is replaced in a single guarded operation")
        }
        // Positive control: the whole write in an ordinary field.
        let host = HostField(), keyboard = try Keyboard(host, "ji3"), calls = host.calls
        keyboard.bridge.commitEdited("我們")
        #expect(host.calls == calls + ["insert 我們"] && host.text == "我們")
    }

    @Test("DF11: the same for what is not a composition: a voice result, and a deletion worked out from the text")
    func otherTextOfTheKeyboard() throws {
        let steps: [DraftWrite] = [.deleteBackward, .deleteBackward, .insert("示意")]
        for step in 1 ... 2 {
            let host = HostField(), keyboard = try Keyboard(host)
            host.becomesSecureInWrite = step
            #expect(!keyboard.outlet.writeDraft(steps))
            #expect(host.calls == Array(repeating: "delete", count: step))
            #expect(!keyboard.outlet.writeDraft([.insert("示意")]) && host.calls.count == step)
        }
        let host = HostField(), keyboard = try Keyboard(host)
        #expect(keyboard.outlet.writeDraft(steps))
        #expect(host.calls == ["delete", "delete", "insert 示意"])
    }

    @Test("DF11: the field left for a password field and came back during a write: the rest is still not written")
    func thereAndBack() throws {
        let host = HostField(), keyboard = try Keyboard(host, "ji3"), calls = host.calls
        host.becomesSecureInWrite = 1
        let tell = host.tellsKeyboard
        host.tellsKeyboard = { tell(); host.isSecure = false; tell() }
        keyboard.outlet.writeDraft([.marked(""), .unmark, .insert("我們")])
        #expect(keyboard.secured == 1 && keyboard.ordinary == 1)
        #expect(host.calls == calls + ["mark "])
    }

    @Test("DF11: re-entrant switch to a password field during document() blocks the write before it reaches the host")
    func documentReentrancyToSecureBlocksWrite() {
        let host = HostField()
        var isSecure = false
        var reasons: [HostOutlet.Refusal] = []
        let outlet = HostOutlet(
            host: host,
            ordinaryField: { isSecure ? nil : 1 },
            document: {
                isSecure = true
                return host.id
            }
        )
        outlet.onRefusal = { reasons.append($0) }
        #expect(!outlet.writeDraft([.insert("VOICE")]))
        #expect(host.calls.isEmpty)
        #expect(reasons == [.notOrdinary])
    }

    @Test("DF11: a password field with another identifier is refused as a password field, so nothing is recorded about it")
    func passwordFieldWinsOverAnotherDocument() {
        let host = HostField()
        var asked = 0
        var reasons: [HostOutlet.Refusal] = []
        let outlet = HostOutlet(host: host, ordinaryField: { asked > 1 ? nil : 1 }, document: { asked += 1; return UUID() })
        outlet.onRefusal = { reasons.append($0) }
        #expect(!outlet.writeDraft([.insert("A"), .insert("B")]))
        #expect(host.calls == ["insert A"])
        #expect(reasons == [.notOrdinary])
    }

    @Test("DF17: a tap sends the draft only into the field it was made in; a refusal leaves the draft, its field takes it once",
          arguments: [true, false])
    func aRefusedDraftIsKept(asEnter: Bool) throws {
        let cases: [(name: String, now: UUID?, reason: HostOutlet.Refusal)] = [
            ("another field", UUID(), .documentMismatch), ("no identifier", nil, .documentUnknown),
        ]
        for (name, now, reason) in cases {
            let host = HostField(), start = host.id, keyboard = try Keyboard(host, "ji3"), calls = host.calls
            let draft = (keys: keyboard.session.buffer, text: keyboard.session.markedText, revision: keyboard.session.draftRevision)
            var reasons: [HostOutlet.Refusal] = []
            keyboard.outlet.onRefusal = { reasons.append($0) }
            host.id = now
            #expect(!keyboard.bridge.sendDraft(from: start, asEnter: asEnter), "\(name)")
            #expect(reasons == [reason], "\(name)")
            #expect(host.calls == calls, "\(name): nothing was written")
            #expect(keyboard.session.buffer == draft.keys && keyboard.session.markedText == draft.text, "\(name)")
            #expect(keyboard.session.draftRevision == draft.revision, "\(name): the draft was not touched")
            host.id = start
            #expect(keyboard.bridge.sendDraft(from: start, asEnter: asEnter), "\(name)")
            #expect(host.calls == calls + ["insert \(draft.text)"], "\(name): once")
            #expect(keyboard.session.buffer == "" && reasons.count == 1, "\(name)")
        }
    }

    @Test("DF17: a host that never tells an identifier takes the draft; one that tells it only after the tap does not")
    func aHostWithoutIdentifiers() throws {
        let host = HostField(id: nil), keyboard = try Keyboard(host, "ji3"), text = keyboard.session.markedText
        host.id = UUID()
        #expect(!keyboard.bridge.sendDraft(from: nil, asEnter: true))
        #expect(host.text == "" && keyboard.session.markedText == text)
        host.id = nil
        #expect(keyboard.bridge.sendDraft(from: nil, asEnter: true))
        #expect(host.text == text && keyboard.session.buffer == "")
    }

    @Test("DF17: a password field takes nothing of the draft, whatever its identifier")
    func aPasswordFieldTakesNoDraft() throws {
        for changesDocument in [false, true] {
            let host = HostField(), start = host.id, keyboard = try Keyboard(host, "ji3"), calls = host.calls
            var reasons: [HostOutlet.Refusal] = []
            keyboard.outlet.onRefusal = { reasons.append($0) }
            host.isSecure = true
            if changesDocument { host.id = UUID() }
            #expect(!keyboard.bridge.sendDraft(from: start, asEnter: true))
            #expect(host.calls == calls && reasons == [.notOrdinary])
        }
    }

    @Test("DF11: the key of the user goes in once when the field changes after the checks, and is not typed twice when it is already there")
    func theKeyGoesInOnce() throws {
        let keys: [(Key, String)] = [(.char("u"), "insert u"), (.enter, "insert \n"), (.backspace, "delete")]
        for (key, raw) in keys {
            let host = HostField(), keyboard = try Keyboard(host, "ji3"), calls = host.calls
            keyboard.beforeWrite = { host.isSecure = true }
            keyboard.press(key)
            #expect(host.calls == calls + [raw], "\(key): nothing of the draft, and the key once")
            #expect(keyboard.secured == 1 && keyboard.session.buffer == "")
        }
        for key in [Key.char("u"), .backspace] {
            let host = HostField(), keyboard = try Keyboard(host, "ji3"), count = host.calls.count
            host.becomesSecureInWrite = 1
            keyboard.press(key)
            #expect(host.calls.count == count + 1 && host.calls.last?.hasPrefix("mark") == true, "\(key): it went in with the draft: \(host.calls)")
        }
    }

    @Test("DF11: after a refused write the next draft is shown from its first key")
    func nothingIsTakenForShown() throws {
        let host = HostField(), keyboard = try Keyboard(host)
        keyboard.beforeWrite = { host.isSecure = true }
        keyboard.press(.char("u"))
        keyboard.beforeWrite = nil
        host.isSecure = false
        let count = host.calls.count
        keyboard.press(.char("u"))
        let fresh = HostField(), control = try Keyboard(fresh, "u")
        #expect(fresh.calls == ["mark u"] && control.session.buffer == "u", "control: the first key on a new keyboard")
        #expect(Array(host.calls.dropFirst(count)) == fresh.calls)
    }

    @Test("DF11: the only character is deleted: nothing in a password field or another field; the marked text goes in its own field")
    func deletingTheOnlyCharacter() throws {
        for id in [UUID(), nil] {
            let host = HostField(id: id), keyboard = try Keyboard(host, "ji3", answer: "我"), calls = host.calls
            host.isSecure = true
            try keyboard.deleteFirstGrain()
            #expect(host.calls == calls && keyboard.secured == 1 && keyboard.session.buffer == "", "identifier \(id != nil)")

            let own = HostField(id: id), ordinary = try Keyboard(own, "ji3", answer: "我"), before = own.calls
            try ordinary.deleteFirstGrain()
            #expect(own.calls == before + ["mark "] && ordinary.session.buffer == "", "identifier \(id != nil)")
        }
        let a = HostField(), b = HostField(), keyboard = try Keyboard(a, "ji3", answer: "我"), calls = a.calls
        keyboard.host = b
        try keyboard.deleteFirstGrain()
        #expect(a.calls == calls && b.calls == [] && keyboard.session.buffer == "")
    }

    @Test("DF11: while the host has no identifier the keyboard still changes its own draft (Spec 065)")
    func editingDuringTheMove() throws {
        let host = HostField(), id = host.id, keyboard = try Keyboard(host, "ji3", answer: "我"), calls = host.calls
        host.id = nil
        keyboard.report()
        try keyboard.deleteFirstGrain()
        #expect(keyboard.session.buffer == "" && host.calls == calls, "changed here, not written")
        host.id = id
        keyboard.report()
        #expect(keyboard.session.buffer == "")
    }

    @Test("DF11: the focus goes to another ordinary field inside a write: the steps that are left go nowhere, told or not")
    func theFocusMovesDuringAWrite() throws {
        let writes: [(name: String, act: @MainActor (Keyboard) -> Void, first: String, steps: Int)] = [
            ("edited sentence", { $0.bridge.commitEdited("我") }, "insert 我", 1),
            ("enter", { $0.press(.enter) }, "insert 我", 1),
            ("deletion", { $0.outlet.writeDraft([.deleteBackward, .deleteBackward, .deleteBackward]) }, "delete", 3),
        ]
        for (name, act, first, steps) in writes {
            for told in [true, false] {
                let what = "\(name), told \(told)", a = HostField(), b = HostField(), keyboard = try Keyboard(a, "ji3"), calls = a.calls
                a.duringNextWrite = { if told { keyboard.go(to: b) } else { keyboard.host = b } }
                act(keyboard)
                keyboard.report()
                #expect(a.calls == calls + [first] && b.calls == [], "\(what)")
                for key in "ji3" { keyboard.press(.char(key)) }
                #expect(b.marked == "我" && a.calls == calls + [first], "\(what): the keyboard goes on there")
            }
            // Control: the same field, and one that tells no identifier for a moment: that proves nothing.
            for loses in [false, true] {
                let a = HostField(), keyboard = try Keyboard(a, "ji3"), calls = a.calls
                if loses { a.duringNextWrite = { a.id = nil } }
                act(keyboard)
                #expect(a.calls.count == calls.count + steps, "\(name), loses the identifier \(loses)")
            }
        }
    }

    @Test("DF14: the last character is deleted while the host has no identifier: back in its field the marked text goes, once; another field gets nothing")
    func deletingTheLastCharacterDuringTheMove() throws {
        for told in [true, false] {
            for waitIsOver in [true, false] {
                let what = "told \(told), the wait is over \(waitIsOver)"
                func deleted() throws -> (Keyboard, HostField, UUID?, [String]) {
                    let a = HostField(), id = a.id, keyboard = try Keyboard(a, "ji3", answer: "我"), calls = a.calls
                    #expect(a.marked == "我")
                    a.id = nil
                    if told { keyboard.report() }
                    try keyboard.deleteFirstGrain()
                    if waitIsOver { keyboard.timeIsUp() }
                    #expect(keyboard.session.buffer == "" && a.calls == calls, "\(what): changed here, not written")
                    return (keyboard, a, id, calls)
                }
                var (keyboard, a, id, calls) = try deleted()
                a.id = id
                for _ in 0 ..< 3 { keyboard.report() }
                #expect(a.calls == calls + ["mark "] && a.marked == "", "\(what): its own field")
                keyboard.press(.char("u"))
                #expect(a.calls == calls + ["mark ", "mark u"], "\(what)")

                for secure in [false, true] {
                    (keyboard, a, id, calls) = try deleted()
                    let b = HostField()
                    b.isSecure = secure
                    keyboard.go(to: b)
                    keyboard.timeIsUp()
                    keyboard.report()
                    #expect(a.calls == calls && b.calls == [], "\(what): another field, secure \(secure)")
                    for key in "ji3" { keyboard.press(.char(key)) }
                    // The same text as in the field before: it is written here all the same.
                    if secure { #expect(b.calls == ["insert j", "insert i", "insert 3"], "\(what)") } else { #expect(b.marked == "我", "\(what)") }
                    #expect(a.calls == calls, "\(what)")
                }
            }
        }
        // After the wait a key begins another draft, in a field without an identifier: its late answer may be written
        // there, and nothing goes into the old field.
        do {
            let a = HostField(), id = a.id, b = HostField(), keyboard = try Keyboard(a, "ji3", answer: "我"), calls = a.calls
            a.id = nil
            keyboard.report()
            try keyboard.deleteFirstGrain()
            b.id = nil
            keyboard.go(to: b)
            keyboard.timeIsUp()
            #expect(!keyboard.gate.mayWriteLate(), "nobody typed yet")
            keyboard.press(.char("u"))
            #expect(b.calls == ["mark u"] && keyboard.gate.mayWriteLate())
            a.id = id
            keyboard.go(to: a)
            keyboard.report()
            #expect(a.calls == calls)
        }
        // A key pressed after the deletion follows it.
        let a = HostField(), id = a.id, keyboard = try Keyboard(a, "ji3", answer: "我"), calls = a.calls
        a.id = nil
        keyboard.report()
        try keyboard.deleteFirstGrain()
        keyboard.press(.char("u"))
        a.id = id
        keyboard.report()
        #expect(a.calls == calls + ["mark ", "mark u"])
    }

    @Test("DF16: the wait is over and no field is known: the draft is not sent; back in its field it is written once more, and sent once")
    func noFieldToSendTo() throws {
        for told in [true, false] {
            func lost() throws -> (Keyboard, HostField, HostField, [String]) {
                let a = HostField(), nowhere = HostField(id: nil), keyboard = try Keyboard(a, "ji3"), calls = a.calls
                keyboard.go(to: nowhere)
                keyboard.timeIsUp()
                for key in "ji3" { keyboard.press(.char(key)) }
                #expect(keyboard.session.buffer == "ji3ji3" && nowhere.calls.count == 3, "positive control: the keys go on")
                let written = nowhere.calls
                for key in [Key.enter, .punctuation("，")] { keyboard.press(key) }
                #expect(!keyboard.gate.maySendNow() && !keyboard.gate.mayTapToSend() && keyboard.gate.mayTap(), "a tap may change the draft, not send it")
                #expect(keyboard.session.buffer == "ji3ji3" && nowhere.calls == written, "told \(told)")
                return (keyboard, a, nowhere, calls)
            }
            var (keyboard, a, _, calls) = try lost()
            let draft = keyboard.session.markedText
            keyboard.host = a
            for _ in 0 ..< 3 { if told { keyboard.report() } else { keyboard.gate.match() } }
            #expect(a.calls == calls + ["mark \(draft)"], "told \(told): once")
            #expect(keyboard.gate.mayTapToSend())
            keyboard.press(.enter)
            #expect(a.calls == calls + ["mark \(draft)", "insert \(draft)"] && a.text == draft, "told \(told)")

            (keyboard, a, _, calls) = try lost()
            let b = HostField()
            keyboard.host = b
            for _ in 0 ..< 3 { if told { keyboard.report() } else { keyboard.gate.match() } }
            #expect(a.calls == calls && b.calls == [] && keyboard.session.buffer == "", "told \(told): another field")
        }
        // No draft: Enter is a key like any other. A host that never told an identifier: every send goes out at once.
        let a = HostField(), nowhere = HostField(id: nil), empty = try Keyboard(a)
        empty.go(to: nowhere)
        empty.press(.enter)
        empty.timeIsUp()
        #expect(nowhere.calls == ["insert \n"])
        let without = HostField(id: nil), keyboard = try Keyboard(without, "ji3")
        #expect(keyboard.gate.mayTapToSend())
        keyboard.press(.enter)
        #expect(without.text == "我")
    }

    @Test("DF12: the focus goes on to another field while the keys go in: the rest goes nowhere")
    func theFocusMovesDuringTheReplay() throws {
        for told in [true, false] {
            for (from, to) in [(true, true), (true, false), (false, false), (false, true)] {
                let what = "told \(told), from secure \(from) to secure \(to)"
                let a = HostField(), id = a.id, keyboard = try Keyboard(a), b = HostField()
                a.isSecure = from
                keyboard.report()
                a.id = nil
                keyboard.report()
                for key in "xux" { keyboard.press(.char(key)) }
                #expect(a.calls == [], "\(what)")
                b.isSecure = to
                a.duringNextWrite = { if told { keyboard.go(to: b) } else { keyboard.host = b } }
                a.id = id
                keyboard.report()
                keyboard.timeIsUp()
                keyboard.report()
                #expect(a.calls == [from ? "insert x" : "mark x"] && b.calls == [], "\(what): \(a.calls) \(b.calls)")
                #expect(keyboard.session.buffer == "", "\(what)")
            }
        }
    }

    @Test("DF12: keys of a password field are replayed only there; keys pressed on the way go into the new field, a password field too; once and in order")
    func waitingKeysDoNotCross() throws {
        func waiting(_ secure: Bool) throws -> (Keyboard, HostField) {
            let a = HostField(), keyboard = try Keyboard(a)
            a.isSecure = secure
            keyboard.report()
            (a.id, a.isSecure) = (nil, false)
            keyboard.report()
            for key in "xu" { keyboard.press(.char(key)) }
            #expect(a.calls == [] && keyboard.session.buffer == "", "they wait")
            return (keyboard, a)
        }
        for (from, to) in [(true, false), (false, true), (true, true), (false, false)] {
            for told in [true, false] {
                let what = "from secure \(from) to secure \(to), told \(told)"
                let (keyboard, a) = try waiting(from), b = HostField()
                b.isSecure = to
                if told { keyboard.go(to: b) } else { keyboard.host = b; keyboard.gate.match() }
                keyboard.timeIsUp()
                keyboard.timeIsUp()
                #expect(a.calls == [], "\(what)")
                #expect(keyboard.session.buffer == (from || to ? "" : "xu"), "\(what)")
                if from { #expect(b.calls == [], "\(what)") }
                if !from, to { #expect(b.calls == ["insert x", "insert u"], "\(what): as they are, no draft") }
                #expect(!keyboard.gate.isMoving)
            }
        }
        // Back in the same password field.
        let a = HostField(), id = a.id, keyboard = try Keyboard(a)
        a.isSecure = true
        keyboard.report()
        a.id = nil
        for key in "xu" { keyboard.press(.char(key)) }
        a.id = id
        keyboard.report()
        keyboard.timeIsUp()
        keyboard.report()
        #expect(a.calls == ["insert x", "insert u"])
    }

    @Test("DF12: keys pressed on the way from a draft to a password field: they go in, the draft does not; with or without an identifier")
    func keysOnTheWayGoIntoThePasswordField() throws {
        for how in ["told", "not told", "no identifier"] {
            let a = HostField(), keyboard = try Keyboard(a, "ji3"), calls = a.calls, b = HostField()
            a.id = nil
            keyboard.report()
            for key in "xu" { keyboard.press(.char(key)) }
            keyboard.press(.backspace)
            b.isSecure = true
            if how == "no identifier" { b.id = nil }
            if how == "told" { keyboard.go(to: b) } else { keyboard.host = b }
            if how == "no identifier" {
                keyboard.report()
                #expect(b.calls == [] && keyboard.secured == 1, "the wait goes on")
            }
            keyboard.timeIsUp()
            keyboard.timeIsUp()
            keyboard.report()
            #expect(a.calls == calls, "\(how)")
            #expect(b.calls == ["insert x", "insert u", "delete"], "\(how)")
            #expect(keyboard.secured == 1 && keyboard.session.buffer == "" && !keyboard.gate.isMoving, "\(how)")
        }
    }

    @Test("DF12: the new field becomes a password field while the keys go in: the rest goes in as it is")
    func theFieldChangesDuringTheReplay() throws {
        let a = HostField(), keyboard = try Keyboard(a), b = HostField()
        a.id = nil
        keyboard.report()
        for key in "xu" { keyboard.press(.char(key)) }
        b.becomesSecureInWrite = 1
        keyboard.go(to: b)
        #expect(b.calls.count == 2 && b.calls.first?.hasPrefix("mark") == true && b.calls.last == "insert u", "\(b.calls)")
        #expect(keyboard.secured == 1 && keyboard.session.buffer == "")
    }

    @Test("DF12: the way led through a password field and ends in an ordinary one: no key that waited goes in")
    func throughAPasswordField() throws {
        let a = HostField(), keyboard = try Keyboard(a), way = HostField(id: nil), b = HostField()
        a.id = nil
        keyboard.report()
        keyboard.press(.char("x"))
        way.isSecure = true
        keyboard.go(to: way)
        keyboard.press(.char("u"))
        keyboard.go(to: b)
        keyboard.timeIsUp()
        #expect(a.calls + way.calls + b.calls == [] && keyboard.session.buffer == "")
    }

    @Test("DF12: a field that turned out to be a password field before it told its identifier keeps its own keys")
    func thePasswordFieldTellsItsIdentifierLate() throws {
        let host = HostField(), keyboard = try Keyboard(host)
        (host.id, host.isSecure) = (nil, true)
        keyboard.report()
        keyboard.press(.char("x"))
        #expect(host.calls == [])
        host.id = UUID()
        keyboard.report()
        #expect(host.calls == ["insert x"])
    }

    @Test("DF12: the keyboard closes while keys of a password field wait: none is written, then or later")
    func closingDropsTheKeys() throws {
        for commits in [true, false] {
            let a = HostField(), keyboard = try Keyboard(a), b = HostField()
            a.isSecure = true
            keyboard.report()
            a.id = nil
            keyboard.report()
            keyboard.press(.char("x"))
            keyboard.host = b  // an ordinary field, before anything else is asked
            if commits { #expect(!keyboard.gate.mayWriteOnClose()) }
            keyboard.gate.closed()
            keyboard.timeIsUp()
            keyboard.report()
            #expect(a.calls + b.calls == [] && keyboard.session.buffer == "", "commits \(commits)")
        }
    }

    @Test("DF12: the keyboard closes on the way to a password field: the keys that wait go nowhere")
    func closingOnTheWay() throws {
        for hasIdentifier in [true, false] {
            let a = HostField(), keyboard = try Keyboard(a, "ji3"), calls = a.calls, b = HostField(id: hasIdentifier ? UUID() : nil)
            a.id = nil
            keyboard.report()
            keyboard.press(.char("x"))
            b.isSecure = true
            keyboard.host = b
            #expect(!keyboard.gate.mayWriteOnClose())
            keyboard.gate.closed()
            keyboard.timeIsUp()
            keyboard.report()
            #expect(a.calls == calls && b.calls == [], "identifier \(hasIdentifier)")
        }
    }

    @Test("EK19: a letter goes only into the field where the finger went down; one pressed on the way goes into the next field")
    func aLetterHasOneField() throws {
        let a = HostField(), own = a.id, keyboard = try Keyboard(a), gate = keyboard.gate!
        func origin() -> KeyTouchOrigin { gate.enter(); gate.match(); return gate.touchOrigin() }
        func asks(_ letter: KeyTouchOrigin?) -> Bool { var answer = false; gate.during(letter) { answer = gate.takesKey() }; return answer }
        func takes(_ letter: KeyTouchOrigin) -> Bool { gate.enter(); gate.match(); return asks(letter) }
        let letter = origin()
        #expect(takes(letter) && asks(nil), "the same field")
        keyboard.host = HostField()
        #expect(!takes(letter) && asks(nil), "another field; a key without an origin is not asked")
        keyboard.host = a
        a.isSecure = true
        #expect(!takes(letter), "it became a password field")
        let secret = origin()
        #expect(takes(secret))
        a.isSecure = false
        #expect(!takes(secret) && !takes(letter), "an ordinary one again: neither")

        let second = origin()
        a.id = nil
        #expect(!takes(second), "no field is known, and there is no draft of its own")
        let onTheWay = origin(), b = HostField()
        keyboard.host = b
        #expect(takes(onTheWay))
        b.isSecure = true
        #expect(takes(onTheWay), "the next field is a password field")
        keyboard.host = HostField()
        #expect(!takes(onTheWay), "the password field was left")

        // The wait is over: the letter joins the draft of its own field only.
        let c = HostField(id: own), typing = try Keyboard(c, "ji"), ours = { typing.gate.enter(); typing.gate.match(); return typing.gate.touchOrigin() }()
        c.id = nil
        typing.report()
        typing.timeIsUp()
        typing.gate.during(ours) { #expect(!typing.gate.waits {} && typing.gate.takesKey()) }
    }

    /// Spec 080 Behavior 13: the answer of the last question before the write decides, for every kind of write.
    @Test("EK19: the outlet writes the key of a finger only into its field, by the identifier it read last")
    func theOutletAsksForTheFinger() throws {
        let a = HostField(), own = a.id, keyboard = try Keyboard(a), gate = keyboard.gate!
        var told: UUID? = own, reasons: [HostOutlet.Refusal] = []
        let host = HostField()
        let outlet = HostOutlet(host: host, ordinaryField: { gate.ordinaryField() }, document: { told }, mayTakeKey: { gate.mayWriteKey(into: $0) })
        outlet.onRefusal = { reasons.append($0) }
        gate.enter()
        gate.match()
        let letter = gate.touchOrigin()
        let writes: [() -> Void] = [{ outlet.insert("a") }, { outlet.deleteBackward() }, { outlet.moveCursor(by: 1) }, { outlet.setMarked("a") }]
        for write in writes {
            var before = host.calls.count
            told = own
            gate.during(letter, write)
            #expect(host.calls.count == before + 1, "its field")
            before = host.calls.count
            for (other, reason) in [(UUID(), HostOutlet.Refusal.documentMismatch), (nil, .documentUnknown)] as [(UUID?, HostOutlet.Refusal)] {
                (told, reasons) = (other, [])
                gate.during(letter) { #expect(outlet.losesKey(write), "the caller sends it again, and that is refused too") }
                #expect(host.calls.count == before && reasons == [reason])
            }
            told = UUID()
            write()
            #expect(host.calls.count == before + 1, "a key without a finger is not asked")
        }
    }

    @Test("EK21: a letter that may move on goes into the next ordinary field, also after a wait, and into no password field or unknown field")
    func aLetterMayMoveOn() throws {
        for mayMoveOn in [true, false] {
            let a = HostField(), keyboard = try Keyboard(a), gate = keyboard.gate!
            func takes(_ letter: KeyTouchOrigin) -> Bool { var answer = false; gate.during(letter) { answer = gate.takesKey() && gate.mayWriteKey(into: keyboard.hostDocument) }; return answer }
            gate.enter()
            gate.match()
            var letter = gate.touchOrigin()
            letter.mayMoveOn = mayMoveOn
            #expect(takes(letter), "its own field")
            let b = HostField()
            keyboard.go(to: b)
            #expect(takes(letter) == mayMoveOn && gate.hasLeft(letter), "a recording still knows that the field was left")
            b.id = nil
            var went = 0
            gate.during(letter) { #expect(gate.waits { if gate.takesKey() { went += 1 } }) }
            #expect(!takes(letter), "no field is known")
            keyboard.go(to: HostField())
            #expect(went == (mayMoveOn ? 1 : 0))
            let secret = HostField()
            secret.isSecure = true
            keyboard.go(to: secret)
            #expect(!takes(letter))
            keyboard.go(to: HostField())
            #expect(!takes(letter), "past a password field")
        }
    }

    @Test("EK22: a key that waited belongs to its finger, whichever finger or key lets it go")
    func aWaitingKeyKeepsItsFinger() throws {
        for comesBack in [true, false] {
            let a = HostField(), own = a.id, keyboard = try Keyboard(a), gate = keyboard.gate!
            gate.enter()
            gate.match()
            let finger = gate.touchOrigin()
            a.id = nil
            var went: [String] = []
            gate.during(finger) { #expect(gate.waits { if gate.takesKey() { went.append("finger") } }) }
            #expect(gate.waits { if gate.takesKey() { went.append("key") } })
            a.id = comesBack ? own : UUID()
            gate.match()
            #expect(went == (comesBack ? ["finger", "key"] : ["key"]))
        }
    }

    @Test("DF12: the wait ends without an identifier: the keys of a password field go into it, not into an ordinary one")
    func theEndOfTheWait() throws {
        for staysSecure in [true, false] {
            let a = HostField(), keyboard = try Keyboard(a)
            a.isSecure = true
            keyboard.report()
            (a.id, a.isSecure) = (nil, staysSecure)
            keyboard.press(.char("x"))
            keyboard.timeIsUp()
            #expect(a.calls == (staysSecure ? ["insert x"] : []) && keyboard.session.buffer == "", "stays secure \(staysSecure)")
        }
    }
}

// MARK: - DF13: the source of the keyboard

/// The functions of one Swift type, read from its source with the indentation of this repository.
struct SourceFunction {
    let name: String, isPrivate: Bool, body: String
    /// Its first statement, without comments.
    let first: String

    static func all(in source: String) -> [SourceFunction] {
        let lines = source.components(separatedBy: "\n")
        let starts = lines.indices.filter { lines[$0].wholeMatch(of: #/[ ]{4}(?![ /}]).*\b(func \w+|init\(|deinit\b).*/#) != nil }
        return starts.compactMap { start in
            let head = lines[start]
            guard !head.contains("static func") else { return nil }
            let end = head.hasSuffix("}") ? start : lines[start...].firstIndex { $0 == "    }" } ?? start
            let name = head.firstMatch(of: #/func (\w+)/#).map { String($0.1) } ?? "init"
            let body = lines[start ... end]
            // The first line of the body: after the `{` that ends the signature.
            var rest = ""
            if head.hasSuffix("}"), let open = head.range(of: "{ ") {
                rest = String(head[open.upperBound...])
            } else if let open = body.firstIndex(where: { $0.hasSuffix("{") }) {
                rest = body[(open + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("//") } ?? ""
            }
            return SourceFunction(name: name, isPrivate: head.contains("private "), body: body.joined(separator: "\n"), first: rest)
        }
    }
}

enum KeyboardSource {
    static func read(_ path: String) throws -> String { try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8) }
    static func code(_ source: String) -> [String] {
        source.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// Not an event: the reason is why it needs no check of its own.
    static let modelExempt = [
        "enter": "the entrance", "fieldBecameSecure": "the change itself", "fieldBecameOrdinary": "the change itself",
        "later": "runs its action only after the timer callback enters",
        "reply": "runs its action only after the engine callback enters",
        "dropDraft": "called by the gate, writes nothing", "resumeDraft": "called by the gate after its own check",
        "update": "draws what the session holds", "deleteBeforeCaret": "called by backspaceSwipe, written by the outlet",
        "isTrialEnabled": "a question", "dismissKeyboard": "closes; disappeared follows",
        "glideStepTick": "plays haptic feedback after the checked glide step",
        "keepSpacebarScores": "caches model confidence scores for segmented commit after checked replies",
        "returnKeyPresentation": "reads the cached title for drawing",
        "traceInput": "anonymous diagnostic counter gated by developerModeEnabled and canTraceInput, writes nothing to host",
    ]
    static let coordinatorExempt = [
        "attach": "set up", "sync": "draws what the session holds", "reset": "clears", "trialEnded": "clears",
        "showsGrains": "a question", "homophones": "a question", "collapse": "only closes", "leave": "only closes",
        "dropWithoutWriting": "only closes", "followRecompute": "called by finishInlineRecompute after its check",
    ]

    /// Functions others can call that do not start with the entrance.
    static func withoutEntrance(_ source: String, exempt: [String: String]) -> [String] {
        SourceFunction.all(in: source).filter { f in
            !f.isPrivate && f.name != "init" && exempt[f.name] == nil
                && !["enter(", "guard enter(", "guard mayEdit("].contains { f.first.hasPrefix($0) }
        }.map(\.name)
    }

    static func entrances(_ source: String, exempt: [String: String]) -> [String] {
        SourceFunction.all(in: source).filter { !$0.isPrivate && $0.name != "init" && exempt[$0.name] == nil }.map(\.name)
    }

    /// Functions with a timer of their own that is not listed here.
    static func ownTimers(_ source: String, allowed: Set<String>) -> [String] {
        SourceFunction.all(in: source).filter { $0.body.contains("DispatchQueue.main.async") && !allowed.contains($0.name) }.map(\.name)
    }

    /// Replies of the engine that do not go through `reply`.
    static func ownReplies(_ source: String) -> [String] {
        SourceFunction.all(in: source).filter { f in
            let calls = f.body.matches(of: #/\.(convertAsync|decodeWithForcedPrefix(?:Result)?Async|regenerateAfterPrefixAsync)\(/#).count
            return calls != f.body.matches(of: #/completion: (model\.)?reply \{/#).count
        }.map(\.name)
    }

    /// Writes to the host that do not go through `HostOutlet`.
    static func writesPastTheOutlet(_ source: String) -> [String] {
        let reads = ["isSecureTextEntry", "documentContextBeforeInput", "documentContextAfterInput", "returnKeyType", "selectedText", "hasText"]
        let bare = [
            "var hostProxyForTesting: UITextDocumentProxy?",
            "var hostProxy: UITextDocumentProxy { hostProxyForTesting ?? textDocumentProxy }",
            "let host = ProxyTarget(proxy: { [weak controller] in controller?.hostProxy },",
            "guard let proxy = controller?.hostProxy as? NSObject, proxy.responds(to: selector) else { return nil }",
            "let proxy = controller?.hostProxy",
            // This read only: the property can be set, so it is not in `reads`.
            "let contentType: UITextContentType?? = controller.hostProxy.textContentType",
        ]
        let keys: Set = ["typeEnglishCharacter", "pressPunctuation", "insertDirect", "pressDirectBackspace", "pressDirectSpace",
                         "pressDirectReturn", "glideCursor", "directPassThrough"]
        var rest = source, found: [String] = []
        if let start = rest.range(of: "\nfinal class ProxyTarget"), let end = rest.range(of: "\n}\n", range: start.upperBound ..< rest.endIndex) {
            rest.removeSubrange(start.lowerBound ..< end.upperBound)
        }
        for line in code(rest) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.contains(#/\.(insertText|setMarkedText|unmarkText|adjustTextPosition)\(/#) { found.append(text) }
            if text.contains(#/(\w+)\??\.deleteBackward\(/#), !text.contains(#/\b(target|englishComposition)\.deleteBackward\(/#) { found.append(text) }
            if text.contains(#/\b(target|host)\.(setMarked|unmark)\(/#) || text.contains(#/\bhost\.(insert|deleteBackward|moveCursor|writeDraft)\(/#) { found.append(text) }
            // The default boundary finds none in `hostProxy.text`: there a dot between letters is inside a word.
            if text.contains(#/\b(hostProxy\w*|textDocumentProxy)\b/#.wordBoundaryKind(.simple)), !bare.contains(text),
               !reads.contains(where: { text.contains("hostProxy.\($0)") }) { found.append(text) }
        }
        for f in SourceFunction.all(in: rest) where !keys.contains(f.name) {
            if f.body.contains(#/\btarget\.(insert|deleteBackward|moveCursor)\(/#) { found.append("\(f.name) uses the way of the keys") }
        }
        if source.contains("ProxyTarget("), source.components(separatedBy: " ProxyTarget(").count != 2 || !source.contains("HostOutlet(host: host)") {
            found.append("ProxyTarget goes somewhere else")
        }
        return found
    }
}

@Suite("Spec 065 DF13: every way in and every way out of the keyboard")
struct KeyboardSourceTests {
    private let controller: String, model: String, trial: String, coordinator: String, table: String

    init() throws {
        controller = try KeyboardSource.read("iOS/Keyboard/KeyboardViewController.swift")
        let start = try #require(controller.range(of: "final class KeyboardModel"))
        model = String(controller[start.lowerBound...])
        trial = try KeyboardSource.read("iOS/Keyboard/KeyboardModel+Trial.swift")
        coordinator = try KeyboardSource.read("iOS/Keyboard/InlineDraftCoordinator.swift")
        table = try KeyboardSource.read("iOS/UnitTests/IOSSecureFieldTests.swift")
    }

    @Test("DF13: every event of the keyboard and the picker starts with the entrance, and is in the table of IOSSecureFieldTests")
    func everyEventEnters() {
        #expect(KeyboardSource.withoutEntrance(model, exempt: KeyboardSource.modelExempt) == [])
        #expect(KeyboardSource.withoutEntrance(trial, exempt: KeyboardSource.modelExempt) == [])
        #expect(KeyboardSource.withoutEntrance(coordinator, exempt: KeyboardSource.coordinatorExempt) == [])
        let events = KeyboardSource.entrances(model, exempt: KeyboardSource.modelExempt)
            + KeyboardSource.entrances(trial, exempt: KeyboardSource.modelExempt)
        let picker = KeyboardSource.entrances(coordinator, exempt: KeyboardSource.coordinatorExempt)
        #expect(events.count > 40 && picker.count > 10, "positive control: they were found")
        #expect(events.contains("press") && events.contains("hostChanged") && events.contains("backspaceSwipe") && picker.contains("deleteSelected"))
        #expect((events + picker).filter { !table.contains("(\"\($0)\"") } == [], "not in the table")

        // An exemption for a function that is gone would let a new one of that name pass.
        let names = Set((SourceFunction.all(in: model) + SourceFunction.all(in: trial)).map(\.name))
        #expect(KeyboardSource.modelExempt.keys.filter { !names.contains($0) } == [])
        let pickerNames = Set(SourceFunction.all(in: coordinator).map(\.name))
        #expect(KeyboardSource.coordinatorExempt.keys.filter { !pickerNames.contains($0) } == [])
    }

    @Test("DF13: timers and replies of the engine enter too")
    func everyReplyEnters() throws {
        #expect(KeyboardSource.ownTimers(model, allowed: ["init", "later", "bannerDidChange"]) == [])
        #expect(KeyboardSource.ownTimers(coordinator, allowed: ["flash"]) == [])
        #expect(KeyboardSource.ownReplies(model) == [])
        #expect(model.components(separatedBy: "completion: reply {").count + model.components(separatedBy: "completion: model.reply {").count == 6,
                "positive control: every async reply enters via reply")
        let functions = SourceFunction.all(in: model)
        for name in ["later", "reply", "bannerDidChange"] {
            #expect(functions.contains { $0.name == name && $0.body.contains("enter(.later)") }, "\(name)")
        }
        #expect(model.contains("mayInsert: { [weak self] in (self?.enter(.later) ?? false) && (self?.focusGate.mayInsertResult() ?? false) }"),
                "IV69: a voice result")
        #expect(SourceFunction.all(in: coordinator).contains { $0.name == "finish" && $0.first.hasPrefix("guard enter(false)") }, "answers for the picker")

        // The worker of the engine writes diagnostics only after it asked.
        let engine = KeyboardSource.code(try KeyboardSource.read("iOS/Shared/IOSKey2TextEngine.swift"))
        let writes = engine.indices.filter { engine[$0].contains("IOSMemoryFlightRecorder.shared.") }
        #expect(writes.count >= 8, "positive control")
        for i in writes { #expect(engine[(i - 2) ... i].contains { $0.contains("diagnose {") }, "\(engine[i])") }
    }

    @Test("DF12, DF13: a touch is recorded only after its key no longer waits: it may land in a password field")
    func nothingIsRecordedWhileAKeyWaits() {
        let recording = SourceFunction.all(in: model).filter { f in
            ["recordProfilingTap(", "recordCalibrationTap("].contains { f.body.contains($0) && !f.body.contains("func \($0)") }
        }
        #expect(recording.map(\.name).sorted() == ["commitEnglishTouch", "commitResolvedZhuyinTouch"])
        for f in recording {
            let waits = f.body.range(of: "focusGate.waits("), record = f.body.range(of: "record", options: [], range: (waits?.upperBound ?? f.body.startIndex) ..< f.body.endIndex)
            #expect(waits != nil && record != nil, "\(f.name)")
            #expect(waits.map { !f.body[..<$0.lowerBound].contains("Tap(resolution") } == true, "\(f.name)")
        }
    }

    @Test("DF13: only HostOutlet reaches the host field, and only the key just pressed goes past the check for a draft")
    func everyWriteGoesThroughTheOutlet() throws {
        for file in iosSwiftFiles() where file.path.contains("/iOS/Keyboard/") {
            #expect(KeyboardSource.writesPastTheOutlet(try String(contentsOf: file, encoding: .utf8)) == [], "\(file.lastPathComponent)")
        }
        let bridge = try KeyboardSource.read("Sources/TaipoIME/KeyboardBridge.swift")
        let start = try #require(bridge.range(of: "public final class KeyboardBridge"))
        let functions = SourceFunction.all(in: String(bridge[start.lowerBound...]))
        #expect(functions.filter { $0.body.contains(#/\btarget\.(insert|deleteBackward|moveCursor)\(/#) }.map(\.name) == ["passThrough"])
        #expect(functions.filter { $0.body.contains(#/\btarget\.(setMarked|unmark)\(/#) }.map(\.name) == [])
    }

    @Test("DF13: positive controls: a new way in or out that is not checked is found")
    func theChecksFindWhatTheyLookFor() throws {
        func add(_ code: String) -> String { model + "\nextension KeyboardModel {\n\(code)\n}\n" }
        func unchecked(_ code: String) -> [String] { KeyboardSource.withoutEntrance(add(code), exempt: KeyboardSource.modelExempt) }
        #expect(unchecked("    func paste(_ text: String) {\n        target.writeDraft([.insert(text)])\n    }") == ["paste"])
        #expect(unchecked("    func paste() { update() }") == ["paste"])
        #expect(unchecked("    @discardableResult\n    func paste(\n        _ text: String\n    ) -> Bool {\n        // enter(.user)\n        true\n    }") == ["paste"])
        #expect(unchecked("    func paste() {\n        enter(.user)\n        update()\n    }") == [])
        let timer = add("    private func wait() {\n        DispatchQueue.main.asyncAfter(deadline: .now()) {}\n    }")
        #expect(KeyboardSource.ownTimers(timer, allowed: ["init", "later", "bannerDidChange"]) == ["wait"])
        let reply = add("    private func ask() {\n        Self.key2TextEngine.convertAsync(keys: \"\", beamSize: 1) { _ in }\n    }")
        #expect(KeyboardSource.ownReplies(reply) == ["ask"])

        let before = KeyboardSource.writesPastTheOutlet(controller).count
        for code in ["        controller?.hostProxy.deleteBackward()", "        controller?.hostProxy.insertText(\"\")",
                     "        let field = controller?.hostProxy", "        target.insert(text)", "        target.setMarked(\"\")",
                     "        controller?.hostProxy.textContentType = .name", "        host.insert(\"\")", "        proxy?.setMarkedText(\"\", selectedRange: NSRange())"] {
            let changed = controller + "\nextension KeyboardModel {\n    private func paste(_ text: String) {\n\(code)\n    }\n}\n"
            #expect(KeyboardSource.writesPastTheOutlet(changed).count > before, "\(code)")
        }
    }
}

@Suite struct RustKeyboardWiringTests {
    @Test("RZ4: the keyboard passes live settings and secure state to each Rust guard")
    func RZ4RustBackendGuards() throws {
        let keyboard = try KeyboardSource.read("iOS/Keyboard/KeyboardViewController.swift")
        for key in ["spatialPipeline", "zhuyinLexicon"] {
            #expect(keyboard.contains(compact: """
                RustInputSettings.backend(
                    forKey: RustInputSettings.\(key), in: IOSAppGroup.defaults,
                    developerMode: settings.developerModeEnabled, isSecureInput: isSecureInput
                )
                """))
        }
        #expect(keyboard.contains(compact: """
            guard let pipeline = RustInputSettings.ordinaryInput(
                isSecureInput: isSecureInput, backend: { rustSpatialPipeline }
            ), !keys.isEmpty else { return nil }
            """))
    }

    @Test("RZ1: touch resolution and divergence checks pass the selected calibration")
    func RZ1RustCalibrationRouting() throws {
        let keyboard = try KeyboardSource.read("iOS/Keyboard/KeyboardViewController.swift")
        #expect(keyboard.contains(compact: """
            let twoZone = variant == .twoZone ? rustTwoZoneSnapshot : nil
            guard let tap = pipeline.resolve(x: x, y: y, calibrated: variant == .hierarchical, twoZone: twoZone,
                                             softKeys: softKeys, secure: false) else { return nil }
            """))
        #expect(keyboard.contains(compact: """
            let legacy = rust.resolve(x: tap.rawX, y: tap.rawY, calibrated: false,
                                      twoZone: rustTwoZoneSnapshot,
                                      softKeys: false, secure: false).map { cache.keys[$0.index].char }
            """))
    }

    @Test("RZ1: both Swift boundaries preserve the left and right snapshot fields")
    func RZ1RustTwoZoneSnapshotMapping() throws {
        let keyboard = try KeyboardSource.read("iOS/Keyboard/KeyboardViewController.swift")
        #expect(keyboard.contains(compact: """
            private var rustTwoZoneSnapshot: RustSpatialPipeline.TwoZoneSnapshot {
                let snapshot = spatialCalibrator.twoZone.snapshot
                return ((snapshot.leftDx, snapshot.leftDy, UInt64(snapshot.leftCount)),
                        (snapshot.rightDx, snapshot.rightDy, UInt64(snapshot.rightCount)))
            }
            """))
        let bridge = try KeyboardSource.read("Packages/TaipoCoreFFI/Sources/TaipoRustCore/RustSpatialPipeline.swift")
        #expect(bridge.contains(compact: """
            let snapshot = twoZone.map {
                SpatialTwoZoneSnapshot(leftDx: $0.left.dx, leftDy: $0.left.dy, leftCount: $0.left.count,
                                       rightDx: $0.right.dx, rightDy: $0.right.dy, rightCount: $0.right.count)
            }
            """))
    }
}

private extension String {
    func contains(compact fragment: String) -> Bool {
        KeyboardSource.code(self).joined().filter { !$0.isWhitespace }
            .contains(fragment.filter { !$0.isWhitespace })
    }
}
