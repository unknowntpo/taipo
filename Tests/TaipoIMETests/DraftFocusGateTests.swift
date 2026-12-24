import Foundation
import TaipoIME
import Testing

/// Spec 065 DF7: the gate, a keyboard with the same call order as `KeyboardModel`, and host fields that tell their
/// text late and cut short, driven through random orders of events. Every key types a character of its own, so the
/// test knows for which field it was meant.
@MainActor
private final class World: DraftFocusOwner {
    enum Event: CustomStringConvertible {
        case key, enter, backspace, direct, answer, report(told: Bool)
        /// The finger lands on the first candidate; it lifts later.
        case press, lift
        /// The focus leaves for field `to` (0 ... 2; the same one: it comes back), and arrives there.
        case leave(to: Int, told: Bool), arrive(told: Bool)
        case echo(Int), time(Double), reopen

        var description: String {
            switch self {
            case .key: "key"
            case .enter: "enter"
            case .backspace: "backspace"
            case .direct: "direct"
            case .answer: "answer"
            case let .report(told): told ? "report" : "look"
            case .press: "press"
            case .lift: "lift"
            case let .leave(to, told): "leave(\(to)\(told ? "" : ", untold"))"
            case let .arrive(told): told ? "arrive" : "arrive(untold)"
            case let .echo(n): "echo(\(n))"
            case let .time(t): "time(\(t))"
            case .reopen: "reopen"
            }
        }
    }

    struct Host { var hasIdentifier = true, countsMarked = false, window = 200 }

    final class Field {
        /// The keyboard never saw the identifier of a field it passed through: it cannot know that it was there.
        var isKnown = false
        var id = UUID(), text = "", marked = "", past: [String] = [""], seen = 0
        var now: String { text + marked }
    }

    private let host: Host
    private let fields = [Field(), Field(), Field()]
    private var focus = 0, isAway = false
    private var clock = 0.0, timers: [(at: Double, act: @MainActor () -> Void)] = []
    private var gate: DraftFocusGate!

    private var draft = "", shown = ""
    private var held: (text: String, epoch: Int)?
    var railEpoch = 0

    private var next: UInt32 = 0x4E00
    private var home: [Character: Int] = [:], gone: Set<Character> = [], excused: Set<Character> = []
    /// Typed since the focus last left a field.
    private var visit: Set<Character> = []
    private var awaySince: Double?, isFinger = false
    private(set) var failure: String?
    private(set) var isOver = false

    init(_ host: Host) {
        self.host = host
        for (i, start) in ["", "乙欄", ""].enumerated() {
            fields[i].text = start
            fields[i].past = [start]
        }
        gate = DraftFocusGate(owner: self) { [unowned self] delay, act in timers.append((clock + delay, act)) }
        _ = gate.match()
    }

    // MARK: The host

    private var field: Field { fields[focus] }
    var hostDocument: UUID? {
        guard host.hasIdentifier, !isAway else {
            if isAway, awaySince == nil { awaySince = clock }  // the wait starts when the keyboard sees it
            return nil
        }
        field.isKnown = true
        return field.id
    }
    var hostField: HostFieldSnapshot {
        HostFieldSnapshot(document: hostDocument, before: isAway ? nil : String(field.past[field.seen].suffix(host.window)))
    }
    var isFieldSecure: Bool { false }
    func fieldBecameSecure() { fail("no field here is a password field") }
    func fieldBecameOrdinary() {}
    private func changed(_ field: Field) {
        field.past.append(host.countsMarked ? field.now : field.text)
        field.seen = max(field.seen, field.past.count - 1 - Self.mostLate)
        catchUp()
    }
    /// How many of our writes a host may be behind.
    private static let mostLate = 3
    /// Without an identifier only the text tells two fields apart, so there late text can still cost a draft (Spec 065).
    private func catchUp() { if !host.hasIdentifier { fields.forEach { $0.seen = $0.past.count - 1 } } }

    private func write(_ text: String, _ act: (Field) -> Void) {
        gate.willWrite()
        // Spec 065 limit: after the wait a key is written although the field is not known.
        if isAway, isFinger, let awaySince, clock - awaySince > DraftFocusGate.limit - 0.001 {
            excused.formUnion(text)
            // Such a host goes on to show that draft as its own text: what follows is part of the same limit.
            if host.countsMarked { isOver = true }
        }
        for c in text where home[c] != focus && !excused.contains(c) { fail("a character of field \(home[c] ?? -1) was written in field \(focus)") }
        act(field)
        changed(field)
    }
    private func fail(_ what: String) { if failure == nil { failure = what } }

    // MARK: The keyboard, in the order of `KeyboardModel`

    var isDraftOpen: Bool { !draft.isEmpty }
    var shownDrafts: [String] { [draft] }
    func dropDraft() {
        (draft, shown) = ("", "")
        gate.wrote("")
    }
    func resumeDraft() { show() }

    private func show() {
        if draft != shown {
            let text = draft
            write(text) { $0.marked = text }
            shown = draft
        }
        gate.wrote(draft)
    }
    private func send(_ text: String) {
        railEpoch += 1
        write(text) { $0.text += text; $0.marked = "" }
        gate.edited()
        (draft, shown) = ("", "")
        gate.wrote("")
    }
    private func press(_ c: Character) {
        if gate.waits({ [unowned self] in finger { press(c) } }) { return }
        gate.match()
        gate.match()  // the check for a secure field looks again
        draft.append(c)
        show()
    }
    private func enter() {
        if gate.waits({ [unowned self] in finger { enter() } }) { return }
        gate.match()
        if isDraftOpen { send(draft) }
    }
    private func direct(_ c: Character) {
        if gate.waits({ [unowned self] in finger { direct(c) } }) { return }
        gate.match()
        if isDraftOpen, gate.mayWriteNow() { send(draft) }
        send(String(c))
    }
    private func backspace() {
        if gate.waits({ [unowned self] in finger { backspace() } }) { return }
        gate.match()
        if let last = draft.popLast() {
            gone.insert(last)
            show()
        } else if !isAway, let last = field.text.last {  // without a field the keyboard cannot know what it deletes
            if home[last] != nil { gone.insert(last) }
            write("") { $0.text.removeLast() }
            gate.edited()
        }
    }
    private func lift() {
        guard let tap = held else { return }
        held = nil
        guard railEpoch == tap.epoch, gate.mayTap(), isDraftOpen else { return }
        send(tap.text)  // the list offers it, or it is taken as it was shown
    }
    private func answer() {
        guard isDraftOpen, gate.mayWriteLate() else { return }
        let text = draft
        write(text) { $0.marked = text }
    }
    private func report() {
        if !isAway { field.seen = min(field.past.count - 1, field.seen + 1) }  // it reports because it changed
        gate.hostReported()
        gate.match()
        gate.hostChanged()
    }

    // MARK: Events

    private func typed() -> Character {
        next += 1
        let c = Character(UnicodeScalar(next)!)
        home[c] = focus
        visit.insert(c)
        return c
    }
    private func finger(_ act: () -> Void) { let was = isFinger; isFinger = true; act(); isFinger = was }

    func run(_ event: Event) {
        switch event {
        case .key:
            let c = typed()
            finger { press(c) }
            // Typing while a finger holds a candidate is Spec 051 Behavior 10; here only keys that wait matter.
            if !gate.isMoving { held = nil }
        case .enter: finger(enter)
        case .backspace: finger(backspace)
        case .direct: let c = typed(); finger { direct(c) }
        case .answer: answer()
        case let .report(told): told ? report() : { _ = gate.match() }()
        case .press: if isDraftOpen { held = (draft, railEpoch) }
        case .lift: finger(lift)
        case let .leave(to, told):
            guard !isAway, host.hasIdentifier else { return }
            if !field.isKnown { excused.formUnion(visit) } else { awaySince = nil }
            (field.isKnown, visit) = (false, [])
            if to != focus {
                field.text += field.marked  // the host keeps the marked text as text
                field.marked = ""
                changed(field)
                focus = to
                field.id = UUID()
                field.seen = field.past.count - 1
            }
            isAway = true
            if told { report() }
        case let .arrive(told):
            guard isAway else { return }
            isAway = false
            if told { report() }
        case let .echo(n): field.seen = min(field.past.count - 1, field.seen + n)
        case let .time(t):
            clock += t
            while let i = timers.indices.filter({ timers[$0].at <= clock }).min(by: { timers[$0].at < timers[$1].at }) {
                timers.remove(at: i).act()
            }
        case .reopen:
            // Keys that still wait go with the keyboard (Spec 065 Behavior 8); the host ends the composition.
            if isAway { excused.formUnion(draft) }  // not reported: the draft is written as before, or it would be lost
            if gate.mayWriteOnClose(), isDraftOpen { send(draft) }
            if gate.isMoving { gone.formUnion(home.keys.filter { c in !fields.contains { $0.now.contains(c) } }) }
            gate.closed()
            field.text += field.marked
            field.marked = ""
            changed(field)
            field.seen = field.past.count - 1  // opening takes longer than any late answer
            (draft, shown, held) = ("", "", nil)
            timers = []
            gate = DraftFocusGate(owner: self) { [unowned self] delay, act in timers.append((clock + delay, act)) }
            _ = gate.match()
        }
    }

    /// Everything arrives, then one more key: what was typed in a field is there, once.
    func settle() {
        for e in [.time(1), .arrive(told: true), .echo(1000), .report(told: true), .key, .echo(1000), .key, .enter] as [Event] { run(e) }
        for (c, i) in home where !isOver && !gone.contains(c) && !excused.contains(c) {
            let count = fields[i].now.filter { $0 == c }.count
            if count != 1 { fail("a key of field \(i) is there \(count) times") }
        }
    }

    static func check(_ events: [Event], _ host: Host) -> String? {
        let world = World(host)
        for e in events where world.failure == nil && !world.isOver { world.run(e) }
        if world.failure == nil, !world.isOver { world.settle() }
        return world.failure
    }
}

/// The fewest parts of a keyboard for one named case: keys in, writes out, and a host that is set by hand.
@MainActor
private final class Typist: DraftFocusOwner {
    var hostDocument: UUID?
    var before: String?
    /// How often the field became a password field, and an ordinary one again.
    private(set) var secured = 0, ordinary = 0
    /// Like the keyboard: of a secure field only the identifier is told.
    var hostField: HostFieldSnapshot { HostFieldSnapshot(document: hostDocument, before: isFieldSecure ? nil : before) }
    var isFieldSecure = false
    private(set) var buffer = ""
    private(set) var writes: [String] = []
    var isDraftOpen: Bool { !buffer.isEmpty }
    var shownDrafts: [String] { [buffer] }
    var railEpoch = 0
    private(set) var gate: DraftFocusGate!
    private var timers: [@MainActor () -> Void] = []

    init(_ document: UUID?, before: String? = nil) {
        (hostDocument, self.before) = (document, before)
        gate = DraftFocusGate(owner: self) { [unowned self] _, act in timers.append(act) }
        gate.match()
    }
    func dropDraft() { buffer = ""; gate.wrote("") }
    func fieldBecameSecure() { secured += 1; dropDraft() }
    func fieldBecameOrdinary() { ordinary += 1 }
    func resumeDraft() { show() }
    private func show() {
        gate.willWrite()
        writes.append(buffer)
        gate.wrote(buffer)
    }
    func type(_ keys: String) {
        for key in keys {
            if gate.waits({ [unowned self] in type(String(key)) }) { continue }
            gate.match()
            gate.match()
            if isFieldSecure {  // directly, as it is
                gate.willWrite()
                writes.append(String(key))
                gate.edited()
                continue
            }
            buffer.append(key)
            show()
        }
    }
    func enter() {
        railEpoch += 1
        gate.willWrite()
        writes.append(buffer)
        gate.edited()
        buffer = ""
        gate.wrote("")
    }
    /// The focus is at `document` now; nil while it moves.
    func focus(_ document: UUID?, told: Bool) {
        (hostDocument, before) = (document, nil)
        writes = []
        if told { gate.hostReported(); gate.match(); gate.hostChanged() }
    }
    func timeIsUp() { let due = timers; timers = []; due.forEach { $0() } }
}

private struct Dice {
    var state: UInt64
    mutating func roll(_ n: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(n))
    }
}

@Suite("Spec 065 DF7: the draft's gate in any order of events")
@MainActor
struct DraftFocusGateTests {
    private static func event(_ d: inout Dice) -> World.Event {
        switch d.roll(24) {
        case 0 ..< 7: .key
        case 7: .enter
        case 8: .backspace
        case 9: .direct
        case 10, 11: .answer
        case 12: .report(told: d.roll(3) > 0)
        case 13: .press
        case 14, 15: .lift
        case 16, 17: .leave(to: d.roll(3), told: d.roll(4) > 0)
        case 18, 19: .arrive(told: d.roll(2) > 0)
        case 20, 21: .echo(d.roll(4))
        case 22: .time([0.05, 0.2, 0.35][d.roll(3)])
        default: d.roll(6) == 0 ? .reopen : .key
        }
    }

    /// The same failure with as few events as possible.
    private static func shortest(_ events: [World.Event], _ host: World.Host) -> [World.Event] {
        var events = events, i = 0
        while i < events.count {
            var fewer = events
            fewer.remove(at: i)
            if World.check(fewer, host) != nil { events = fewer; i = 0 } else { i += 1 }
        }
        return events
    }

    /// The check before a tap lets the waiting key go into B. The tapped candidate is of A's draft.
    @Test("DF8: a candidate held since the old field does not replace the key typed in the new one")
    func oldCandidate() {
        let t = Typist(UUID())
        t.type("ji3")
        t.focus(nil, told: true)
        t.type("u")
        t.focus(UUID(), told: false)
        #expect(!t.gate.mayTap())
        #expect(t.buffer == "u")
        #expect(t.writes == ["u"])
        #expect(t.gate.mayTap(), "the next tap is on B's own list")
    }

    /// The host sent 丁 but tells it late, and cut on the left: 「甲乙丙」 becomes 「乙丙丁」.
    @Test("DF8: late text that is cut short keeps the draft", arguments: ["甲乙丙", "甲" + String(repeating: "乙", count: 199)], 0 ... 3)
    func lateAndCut(old: String, after: Int) {
        let t = Typist(UUID(), before: old)
        t.type("x")
        t.enter()
        for (i, key) in "ji3".enumerated() {
            if i == after { t.before = old.dropFirst() + "丁" }
            t.type(String(key))
        }
        t.before = old.dropFirst() + "丁"
        t.gate.match()
        #expect(t.buffer == "ji3")
    }

    /// The wait for B ran out, a key then found B, and the focus goes on to C.
    @Test("DF8: a wait that ran out does not cost the next move its own wait")
    func nextMoveWaits() {
        let t = Typist(UUID())
        t.type("ji3")
        t.focus(nil, told: true)
        t.timeIsUp()
        t.focus(UUID(), told: false)
        t.type("u")
        #expect(t.writes == ["u"])
        t.focus(nil, told: true)
        t.type("u")
        #expect(t.writes == [], "not before C is known")
        t.focus(UUID(), told: true)
        #expect(t.buffer == "u")
        #expect(t.writes == ["u"])
    }

    /// Every field here shows the same text as the draft's own, so only the identifier can tell them apart.
    @Test("NR14: a late result that changes the draft by itself needs the identifier of the first key, before and now")
    func lateResultNeedsTheIdentifier() {
        let a = UUID()
        func typed(_ document: UUID?, _ before: String?) -> Typist {
            let t = Typist(document, before: before)
            t.type("ji3ji3")
            return t
        }
        for before in [nil, "前文"] {
            let t = typed(a, before)
            #expect(t.gate.mayWriteLate(startedIn: a))
            #expect(!t.gate.mayWriteLate(startedIn: nil))
            for other in [UUID(), nil] {
                let moved = typed(a, before)
                (moved.hostDocument, moved.before) = (other, before)
                #expect(!moved.gate.mayWriteLate(startedIn: a))
            }
            // No identifier at the first key. An empty field that has one, or another one without, looks the same.
            for now in [UUID(), nil] {
                let unknown = typed(nil, before)
                unknown.hostDocument = now
                #expect(!unknown.gate.mayWriteLate(startedIn: nil))
                #expect(unknown.buffer == "ji3ji3")
            }
        }
        let caret = typed(a, "前文")
        caret.before = "別的字"
        #expect(!caret.gate.mayWriteLate(startedIn: a), "the caret went elsewhere in the same field")
    }

    /// Every way to a write, and whether it needs the identifier of the first key.
    private static let ways: [(name: String, needsStart: Bool, mayWrite: @MainActor (DraftFocusGate, UUID?) -> Bool)] = [
        ("an edit", false, { gate, _ in gate.mayWriteNow() }),
        ("a tap", false, { gate, _ in gate.mayTap() }),
        ("a change of the draft itself", false, { gate, _ in gate.mayEdit() }),
        ("a late answer", false, { gate, _ in gate.mayWriteLate() }),
        ("a reading or the text to the right", true, { $0.mayWriteLate(startedIn: $1) }),
        ("closing", false, { gate, _ in gate.mayWriteOnClose() }),
    ]
    private static let fields: [(id: UUID?, before: String?)] = [(UUID(), nil), (UUID(), "前文"), (nil, nil), (nil, "前文")]

    @Test("NR14: the field became a password field and the keyboard was not told yet: nothing of the draft is written in any way; the draft ends, once")
    func noDraftGoesIntoASecureField() {
        for way in Self.ways {
            for (id, before) in Self.fields {
                let what = "\(way.name), identifier \(id != nil), text \(before ?? "none")"
                let t = Typist(id, before: before)
                t.type("ji3ji3")
                let writes = t.writes, epoch = t.railEpoch
                t.isFieldSecure = true
                #expect(!way.mayWrite(t.gate, id), "\(what)")
                #expect(t.buffer == "" && t.secured == 1, "\(what)")
                #expect(t.writes == writes, "\(what)")
                #expect(t.railEpoch > epoch, "\(what): a tap that began before is void")
                #expect(!t.gate.mayWriteNow(), "\(what): no draft is written there, a new one neither")
                t.type("a")
                #expect(t.writes == writes + ["a"] && t.secured == 1 && t.buffer == "", "\(what)")
                t.isFieldSecure = false
                t.type("u")
                #expect(t.buffer == "u", "\(what): an ordinary field again")
            }
        }
    }

    @Test("NR14: the first key after the field became a password field goes in alone, and the draft before it does not")
    func aKeyEndsTheDraftInASecureField() {
        for (id, before) in Self.fields {
            let t = Typist(id, before: before)
            t.type("ji3")
            let writes = t.writes
            t.isFieldSecure = true
            t.type("a")
            #expect(t.writes == writes + ["a"] && t.buffer == "" && t.secured == 1)
        }
    }

    @Test("NR14: an ordinary field keeps its draft, with an identifier or without one")
    func anOrdinaryFieldIsAsBefore() {
        for way in Self.ways {
            for (id, before) in Self.fields {
                let t = Typist(id, before: before)
                t.type("ji3ji3")
                #expect(way.mayWrite(t.gate, id) == (id != nil || !way.needsStart), "\(way.name), identifier \(id != nil), text \(before ?? "none")")
                #expect(t.buffer == "ji3ji3" && t.secured == 0)
            }
        }
    }

    @Test("NR14, DF9: the draft is in another field, which is a password field: it is dropped, and the keyboard knows what field it is in")
    func anotherFieldThatIsSecure() {
        let t = Typist(UUID(), before: "前文")
        t.type("ji3")
        let writes = t.writes
        (t.hostDocument, t.before, t.isFieldSecure) = (UUID(), nil, true)
        #expect(t.gate.match() == .moved)
        #expect(t.buffer == "" && t.secured == 1 && t.writes == writes)
    }

    @Test("DF8: a key waits as soon as the identifier is gone, also when the host did not report it")
    func goneButNotReported() {
        let t = Typist(UUID())
        t.type("ji3")
        t.focus(nil, told: false)
        t.type("u")
        #expect(t.writes == [])
        t.focus(UUID(), told: true)
        #expect(t.writes == ["u"])
    }

    /// Any look at the identifier ends the wait, so the key is B's and the next move waits anew.
    @Test("DF8: a look at the new identifier ends the wait")
    func aLookEndsTheWait() {
        let t = Typist(UUID())
        t.type("ji3")
        t.focus(nil, told: true)
        t.type("u")
        t.focus(UUID(), told: false)
        t.gate.match()
        #expect(t.writes == ["u"])
        #expect(!t.gate.isMoving)
    }

    @Test("DF7: no character of another field is written, and no key is lost, in any order of events")
    func anyOrder() {
        var found: [String: String] = [:]
        for seed in 0 ..< 20_000 {
            var d = Dice(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15)
            let host = World.Host(hasIdentifier: d.roll(5) > 0, countsMarked: d.roll(3) == 0, window: [3, 8, 200][d.roll(3)])
            let events = (0 ..< 6 + d.roll(30)).map { _ in Self.event(&d) }
            guard World.check(events, host) != nil else { continue }
            let few = Self.shortest(events, host), what = World.check(few, host) ?? ""
            let key = few.map(\.description).joined(separator: " ")
            if found[key] == nil { found[key] = "\(what) [\(host)]" }
            if found.count >= 60 { break }
        }
        for (events, what) in found.sorted(by: { $0.key.count < $1.key.count }).prefix(25) { Issue.record("\(events): \(what)") }
    }
}
