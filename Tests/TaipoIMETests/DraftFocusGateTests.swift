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
        /// The app empties its field, as after 傳送 (Behavior 13).
        case clear
        /// The host tells for a moment that a full field is empty, and meanwhile something happens.
        case blank(Meanwhile)
        enum Meanwhile: CaseIterable { case nothing, timer, answer, key, longTimer }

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
            case .clear: "clear"
            case let .blank(what): "blank(\(what))"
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
    /// What the app took out of a field: it must not come back.
    private var cleared: Set<Character> = [], isBlank = false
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
        gate = DraftFocusGate(owner: self, now: { [unowned self] in clock }) { [unowned self] delay, act in timers.append((clock + delay, act)) }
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
        HostFieldSnapshot(document: hostDocument, before: isAway || isBlank ? nil : String(field.past[field.seen].suffix(host.window)),
                          hasText: isAway ? nil : !isBlank && !field.now.isEmpty)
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
        for c in text where cleared.contains(c) { fail("a character that the app had taken away came back in field \(focus)") }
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
    func resumeDraft(rewrite: Bool) {
        if rewrite { shown = "" }
        show()
    }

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
        if gate.keepsDraftFromSending() { return }
        if isDraftOpen { send(draft) }
    }
    private func direct(_ c: Character) {
        if gate.waits({ [unowned self] in finger { direct(c) } }) { return }
        gate.match()
        if gate.keepsDraftFromSending() {  // Behavior 11: the key does nothing, so the draft is not lost
            gone.insert(c)
            return
        }
        if isDraftOpen, gate.maySendNow() { send(draft) }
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
        guard railEpoch == tap.epoch, gate.mayTapToSend(), isDraftOpen else { return }
        send(tap.text)  // the list offers it, or it is taken as it was shown
    }
    private func answer() {
        guard isDraftOpen, gate.mayWriteLate(), !gate.isEmptied else { return }
        let text = draft
        write(text) { $0.marked = text }
    }
    private func report() {
        if !isAway { field.seen = min(field.past.count - 1, field.seen + 1) }  // it reports because it changed
        tell {}
    }
    private func tell(_ change: () -> Void) {
        change()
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
        case let .report(told):
            told ? report() : { _ = gate.match() }()
            if told, !isAway, field.now.isEmpty { run(.time(0.35)) }  // a key within 0.3 s of a report is a limit of Behavior 13
        case .press: if isDraftOpen { held = (draft, railEpoch) }
        case .lift: finger(lift)
        case let .leave(to, told):
            guard !isAway, host.hasIdentifier else { return }
            cleared = []  // Behavior 13: when the identifier goes before the next key, the draft goes on as before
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
        case .clear:
            _ = gate.match()  // the timer 0.12 s after the last key looks at the field, before a finger is at 傳送
            guard !isAway, host.hasIdentifier, !field.now.isEmpty else { return }
            let taken = Set(field.now).filter { home[$0] != nil }
            cleared.formUnion(taken)
            gone.formUnion(taken.union(draft))
            tell {
                (field.text, field.marked) = ("", "")
                changed(field)
                field.seen = field.past.count - 1  // the host tells it with the change, as measured
            }
            run(.time(0.35))  // the finger goes back to the keys; within 0.3 s is a limit of Behavior 13
        case let .blank(what):
            guard !isAway, isDraftOpen, !field.now.isEmpty else { return }
            // Told twice, as hosts do.
            tell { isBlank = true; field.seen = min(field.past.count - 1, field.seen + 1) }
            tell { field.seen = min(field.past.count - 1, field.seen + 1) }
            run(.time(what == .longTimer ? 0.9 : 0.25))
            switch what {
            case .nothing: break
            case .timer, .longTimer: run(.report(told: false))
            case .answer: run(.answer)
            case .key: run(.key)
            }
            isBlank = false
        case .reopen:
            cleared = []  // Behavior 13: a keyboard that closes before the next key still writes its draft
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
            gate = DraftFocusGate(owner: self, now: { [unowned self] in clock }) { [unowned self] delay, act in timers.append((clock + delay, act)) }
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
    private var id: UUID?
    /// Runs when the host has told its identifier: the next answer can be another one.
    var didTell: (() -> Void)?
    var hostDocument: UUID? {
        get { defer { didTell?() }; return id }
        set { id = newValue }
    }
    var before: String?
    /// Nil: a host that does not tell.
    var hasText: Bool?
    /// How often the field became a password field, and an ordinary one again.
    private(set) var secured = 0, ordinary = 0
    /// Like the keyboard: of a secure field only the identifier is told.
    var hostField: HostFieldSnapshot { HostFieldSnapshot(document: hostDocument, before: isFieldSecure ? nil : before, hasText: isFieldSecure ? nil : hasText) }
    var isFieldSecure = false
    var mayReachHost = true
    private(set) var buffer = ""
    private(set) var writes: [String] = []
    var isDraftOpen: Bool { !buffer.isEmpty }
    var shownDrafts: [String] { [buffer] }
    var railEpoch = 0
    private(set) var gate: DraftFocusGate!
    private var timers: [@MainActor () -> Void] = []
    private var clock = 0.0

    init(_ document: UUID?, before: String? = nil) {
        (hostDocument, self.before) = (document, before)
        gate = DraftFocusGate(owner: self, now: { [unowned self] in clock }) { [unowned self] _, act in timers.append(act) }
        gate.match()
    }
    func dropDraft() { buffer = ""; gate.wrote("") }
    func fieldBecameSecure() { secured += 1; dropDraft() }
    func fieldBecameOrdinary() { ordinary += 1 }
    func resumeDraft(rewrite: Bool) { show() }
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
    func tell(_ change: () -> Void) {
        change()
        gate.hostReported()
        gate.match()
        gate.hostChanged()
    }
    /// The wait of the gate is over: its timers run once.
    func timeIsUp() { let due = takeTimers(); wait(0.3); due.forEach { $0() } }
    func takeTimers() -> [@MainActor () -> Void] { defer { timers = [] }; return timers }
    func wait(_ seconds: Double) { clock += seconds }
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
        switch d.roll(27) {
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
        case 23: .clear
        case 24, 25: .blank(World.Event.Meanwhile.allCases[d.roll(5)])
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

    @Test("MF22: a key waits until its field is known and the keyboard may write, whatever comes first", arguments: [true, false])
    func waitsForTheScreen(isKnownFirst: Bool) {
        let id = UUID(), t = Typist(id)
        t.focus(nil, told: true)
        t.type("u")
        #expect(t.gate.hasWaitingKeys, "positive control")
        t.mayReachHost = false
        if isKnownFirst { t.focus(id, told: true) }
        t.timeIsUp()
        t.type("3")
        t.timeIsUp()
        #expect(t.writes == [] && t.buffer == "")
        t.mayReachHost = true
        t.gate.cameOnScreen()
        if !isKnownFirst {
            #expect(t.writes == [])
            t.focus(id, told: true)
        }
        #expect(t.buffer == "u3" && t.writes == ["u", "u3"] && !t.gate.hasWaitingKeys)
    }

    @Test("MF22: a key that waited off screen goes into no other field, and back on screen the wait has an end again")
    func waitsForItsOwnField() {
        let id = UUID(), t = Typist(id)
        t.mayReachHost = false
        t.type("u")
        t.focus(UUID(), told: true)
        t.mayReachHost = true
        t.gate.cameOnScreen()
        #expect(t.buffer == "" && t.writes == [] && !t.gate.isMoving)

        let lost = Typist(id)
        lost.focus(nil, told: true)
        lost.type("u")
        lost.mayReachHost = false
        lost.timeIsUp()
        #expect(lost.gate.hasWaitingKeys)
        lost.mayReachHost = true
        lost.gate.cameOnScreen()
        lost.timeIsUp()
        #expect(lost.buffer == "u")
    }

    @Test("MF22: a key pressed in a field the keyboard sees but may not write to goes nowhere else, not even when no field is known")
    func aKeyBehindACutLinkStaysInItsField() {
        for hasDraft in [false, true] {
            let t = Typist(UUID())
            if hasDraft { t.type("j") }
            t.mayReachHost = false
            t.type("u")
            t.timeIsUp()
            t.focus(nil, told: false)
            t.mayReachHost = true
            t.gate.hostReported()
            #expect(t.buffer == (hasDraft ? "j" : "") && t.gate.isMoving, "the time starts now")
            t.timeIsUp()
            #expect(t.buffer == (hasDraft ? "ju" : ""), "only the draft of its own field may take it")
            #expect(!t.gate.isMoving)
        }
    }

    @Test("MF22: the identifier goes away while the key is put aside: the key still belongs to the field it was seen in", arguments: 1 ... 4)
    func theIdentifierGoesAwayMeanwhile(afterAnswers: Int) {
        let t = Typist(UUID())
        t.mayReachHost = false
        var answers = 0
        t.didTell = { [unowned t] in
            answers += 1
            if answers == afterAnswers { t.hostDocument = nil }
        }
        t.type("u")
        #expect(answers > 0 && t.gate.hasWaitingKeys, "positive control")
        t.didTell = nil
        t.focus(nil, told: false)
        t.mayReachHost = true
        t.gate.hostReported()
        t.timeIsUp()
        t.focus(UUID(), told: true)
        #expect(t.buffer == "" && t.writes == [])
    }

    @Test("MF22: a time that began before the keyboard left the screen ends nothing after it came back")
    func theOldTimeIsVoid() {
        let t = Typist(UUID())
        t.focus(nil, told: true)
        t.type("u")
        t.mayReachHost = false
        t.mayReachHost = true
        let old = t.takeTimers()
        t.gate.cameOnScreen()
        old.forEach { $0() }
        #expect(t.gate.isMoving && t.buffer == "")
        t.timeIsUp()
        #expect(!t.gate.isMoving && t.buffer == "u")
    }

    @Test("MF22: the same for a host that never tells an identifier")
    func waitsWithoutIdentifiers() {
        let t = Typist(nil)
        t.type("j")
        t.mayReachHost = false
        t.type("i")
        t.timeIsUp()
        #expect(t.buffer == "j" && !t.gate.mayWriteNow() && !t.gate.mayWriteLate())
        t.mayReachHost = true
        t.gate.cameOnScreen()
        #expect(t.buffer == "ji" && t.gate.mayWriteNow())
    }

    /// 「ji3」 is marked in a field that has nothing else, and a timer looked at it.
    private func typed(hasText: Bool? = true, before: String? = nil) -> Typist {
        let t = Typist(UUID(), before: before)
        t.type("ji3")
        t.hasText = hasText
        t.gate.match()
        return t
    }

    @Test("MF22: behind a cut link or off screen the host may tell an empty field: the draft stays, and the key joins it later")
    func emptyWhileNothingMayBeWritten() {
        let t = typed()
        t.mayReachHost = false
        t.hasText = false
        t.wait(1)
        t.type("s")
        #expect(t.buffer == "ji3" && t.gate.hasWaitingKeys)
        #expect(!t.gate.mayTap() && t.buffer == "ji3")
        t.hasText = true
        t.mayReachHost = true
        t.gate.cameOnScreen()
        #expect(t.buffer == "ji3s" && !t.gate.hasWaitingKeys)
    }

    @Test("DF19: the app emptied the field: the next key begins a new draft, and nothing of the old one is written", arguments: [0.31, 0.5, 5])
    func emptied(seconds: Double) {
        let t = typed()
        t.tell { t.hasText = false }
        t.wait(seconds)
        let writes = t.writes.count
        t.type("s")
        #expect(t.buffer == "s")
        #expect(Array(t.writes.dropFirst(writes)) == ["s"])
        t.wait(0.35)
        t.type("u3")  // the host shows the new draft late: it does not cost it its first key
        #expect(t.buffer == "su3")
    }

    @Test("DF19: a tap on a candidate of the old draft, or in its editor, does nothing in the emptied field but end the draft", arguments: ["tap", "tapToSend", "edit"])
    func emptiedThenATap(kind: String) {
        let t = typed()
        t.tell { t.hasText = false }
        t.wait(0.35)
        let writes = t.writes.count
        #expect(!(kind == "tap" ? t.gate.mayTap() : kind == "edit" ? t.gate.mayEdit() : t.gate.mayTapToSend()))
        #expect(t.buffer == "" && t.writes.count == writes)
    }

    @Test("DF19: an answer and a timer neither write the old draft into the emptied field nor end it: only the user does", arguments: [0.05, 0.2, 0.35, 5])
    func emptiedThenNoKey(seconds: Double) {
        let t = typed()
        t.tell { t.hasText = false }
        t.wait(seconds)
        let writes = t.writes.count
        #expect(t.gate.isEmptied, "KeyboardBridge asks this before an answer is written")
        #expect(!t.gate.mayWriteLate(startedIn: t.hostDocument))
        t.gate.match()
        #expect(t.buffer == "ji3" && t.writes.count == writes)
        // The text comes back: the draft goes on.
        t.hasText = true
        #expect(!t.gate.isEmptied && t.gate.mayWriteLate())
        t.type("s")
        #expect(t.buffer == "ji3s")
    }

    @Test("DF20: an app that empties its field and puts the text back while the user types: every key stays", arguments: [0.15, 0.2, 0.25, 0.3], [0.02, 0.1, 0.15, 0.2, 0.25, 0.29])
    func rewritesWhileTyping(after: Double, blank: Double) {
        for told in [true, false] {
            for isKeyInside in [true, false] {
                let t = typed()
                var expected = "ji3"
                for key in ["s", "u", "3"] {
                    t.wait(after)
                    t.tell { t.hasText = false }
                    t.tell {}  // told twice, as hosts do
                    t.wait(blank)
                    if isKeyInside { t.type(key) }
                    if told { t.tell { t.hasText = true } } else { t.hasText = true }
                    if !isKeyInside { t.type(key) }
                    expected += key
                    #expect(t.buffer == expected && t.writes.last == expected, "told \(told), key inside \(isKeyInside)")
                }
            }
        }
    }

    @Test("DF20: an empty moment that the host does not tell, or tells only as a move of the selection: a key within 0.3 s stays with the draft", arguments: [true, false], [0.03, 0.15, 0.29])
    func emptyMomentWithoutAReport(selection: Bool, blank: Double) {
        let t = typed()
        t.wait(1)
        if !selection { t.gate.match() }  // the timer of every second, or the finger that goes down
        t.hasText = false
        if selection { t.gate.selectionChanged() }
        t.wait(blank)
        t.type("s")
        #expect(t.buffer == "ji3s")
        t.hasText = true
        t.type("u")
        #expect(t.buffer == "ji3su")
    }

    @Test("DF20: the draft began without an identifier: the first look that finds the field, with its text, counts as well")
    func emptyMomentAfterTheFirstIdentifier() {
        let t = Typist(nil)
        t.type("ji3")
        t.wait(1)
        (t.hostDocument, t.hasText) = (UUID(), true)  // not told
        t.gate.match()
        t.hasText = false
        t.wait(0.29)
        t.type("s")
        #expect(t.buffer == "ji3s")
    }

    @Test("DF20: an empty field right after our own write is no emptied field")
    func emptyRightAfterAWrite() {
        let t = typed()
        t.wait(1)
        t.type("s")
        t.hasText = false  // not told
        t.wait(0.29)
        t.type("u")
        #expect(t.buffer == "ji3su")
    }

    @Test("DF20: a host that never tells of the marked text, or tells nothing, keeps the draft", arguments: [false, nil] as [Bool?])
    func neverHadText(hasText: Bool?) {
        let t = typed(hasText: hasText)
        for key in ["s", "u", "3"] {
            t.tell {}
            t.wait(0.35)
            t.type(key)
        }
        #expect(t.buffer == "ji3su3")
    }

    @Test("DF20: the text before the draft is still there: that is no empty field")
    func notEmpty() {
        let t = typed(before: "前文")
        t.tell { t.hasText = false }
        t.wait(0.35)
        t.type("s")
        #expect(t.buffer == "ji3s")
    }

    @Test("DF20: a keyboard that closes writes its draft as before: iOS may have taken the marked text away itself")
    func closing() {
        let t = typed()
        t.tell { t.hasText = false }
        t.wait(1)
        #expect(t.gate.mayWriteOnClose())
        #expect(t.buffer == "ji3")
    }

    @Test("DF20: the identifier is gone after the app emptied the field: the keys wait 0.3 s and go in, as in any move", arguments: [true, false])
    func emptiedThenNoIdentifier(told: Bool) {
        let t = typed()
        t.tell { t.hasText = false }
        t.wait(0.35)
        t.hostDocument = nil
        if told { t.tell {} }
        t.type("s")
        #expect(t.buffer == "ji3" && t.gate.hasWaitingKeys)
        t.timeIsUp()
        #expect(t.buffer == "ji3s" && !t.gate.hasWaitingKeys)
        t.wait(0.35)
        t.type("u")
        #expect(t.buffer == "ji3su", "no key waits after that")
    }

    @Test("DF20: a key typed while no field was known is not lost when the field comes back empty")
    func typedWithoutIdentifier() {
        let t = typed(), field = t.hostDocument
        t.hostDocument = nil
        t.type("s")
        t.timeIsUp()
        t.wait(0.35)
        (t.hostDocument, t.hasText) = (field, false)  // not told
        t.type("u")
        #expect(t.buffer == "ji3su" && t.writes.last == "ji3su")
    }

    @Test("DF20: the timer of the wait for the identifier does not end the draft, also right after a tap that was refused")
    func timerAfterARefusedTap() {
        let t = typed(), field = t.hostDocument
        t.tell { t.hasText = false }
        t.wait(0.05)
        t.hostDocument = nil
        #expect(!t.gate.mayTapToSend())
        t.hostDocument = field
        t.timeIsUp()
        #expect(t.buffer == "ji3")
        t.hasText = true
        t.type("s")
        #expect(t.buffer == "ji3s")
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

    @Test("MF20: keys that waited and go nowhere are told as a number, but not those of a password field")
    func waitingKeysThatGoNowhere() {
        for isSecure in [false, true] {
            let t = Typist(UUID())
            var dropped: [Int] = []
            t.gate.onWaitingKeysDrop = { dropped.append($0) }
            t.focus(nil, told: false)
            // The first key moves the focus on, so the two after it have no field.
            #expect(t.gate.waits { t.hostDocument = UUID(); t.isFieldSecure = isSecure })
            t.type("ab")
            t.focus(UUID(), told: true)
            #expect(t.writes == [])
            #expect(dropped == (isSecure ? [] : [2]))
        }
    }

    @Test("MF20: of the keys that waited and go nowhere, each one is asked about its own finger, a letter and a spacebar alike")
    func waitingKeysOfSeveralFields() {
        final class Told { var counts: [Int] = [], mayCount: [Bool] = [], wentIn = 0 }
        /// Of an ordinary field before a password field, of that password field, of the ordinary field after it; or not known.
        enum Finger: CaseIterable { case before, secret, after, unknown }
        typealias Key = (finger: Finger, isLetter: Bool)
        let past: [Key] = [(.before, true), (.secret, true), (.before, false), (.secret, false)]
        let here: [Key] = [(.after, true), (.after, false), (.unknown, true)]
        let mixed: [Key] = [past[0], here[0], past[1], past[2], here[1], past[3], here[2]]
        let queues: [(keys: [Key], told: [Int])] = [(past, []), (here, [3]), (mixed, [3]), ([past[2]], []), ([here[1]], [1])]
        for queue in queues {
            // The finger that is handled when the wait ends has nothing to do with the keys that waited.
            for handled in Finger.allCases {
                let t = Typist(UUID()), told = Told()
                t.gate.onWaitingKeysDrop = { [unowned t] count in
                    told.counts.append(count)
                    told.mayCount.append(t.gate.mayCount(nil))
                }
                let before = t.gate.touchOrigin()
                t.isFieldSecure = true
                t.gate.enter()
                let secret = t.gate.touchOrigin()
                t.isFieldSecure = false
                t.gate.enter()
                let after = t.gate.touchOrigin()
                let origins: [Finger: KeyTouchOrigin] = [.before: before, .secret: secret, .after: after]

                t.focus(nil, told: false)
                // The first key moves the focus on, so the ones after it have no field.
                #expect(t.gate.waits { t.hostDocument = UUID() })
                for key in queue.keys {
                    let press: () -> Void = { #expect(t.gate.waits { told.wentIn += 1 }) }
                    if key.isLetter { t.gate.during(origins[key.finger], press) } else { t.gate.counting(origins[key.finger], press) }
                }
                t.gate.counting(origins[handled]) { t.focus(UUID(), told: true) }
                #expect(told.wentIn == 0, "control: none of them has a field")
                #expect(told.counts == queue.told, "\(queue.keys), handled: \(handled)")
                #expect(told.mayCount == queue.told.map { _ in true }, "the keyboard asks once more when it is told")
            }
        }
    }

    @Test("MF20: a finger may be counted until a password field comes, and one of a password field never")
    func whichFingerMayBeCounted() {
        let t = Typist(UUID())
        #expect(t.gate.enter() && t.gate.mayCount(nil))
        let ordinary = t.gate.touchOrigin()
        #expect(t.gate.mayCount(ordinary))
        t.focus(UUID(), told: true)
        #expect(t.gate.mayCount(ordinary), "another ordinary field")
        t.isFieldSecure = true
        #expect(t.gate.mayCount(ordinary), "control: it is asked from memory")
        t.gate.enter()
        let secret = t.gate.touchOrigin()
        #expect(secret.isOfPasswordField)
        for origin in [nil, ordinary, secret] { #expect(!t.gate.mayCount(origin), "in the password field") }
        t.isFieldSecure = false
        t.gate.enter()
        #expect(!t.gate.mayCount(secret) && !t.gate.mayCount(ordinary), "past the password field")
        #expect(t.gate.mayCount(t.gate.touchOrigin()) && t.gate.mayCount(nil), "control: the next finger")

        // What its key does says nothing about the finger: the gate knows which one is handled, also when the key waited.
        let ways: [(DraftFocusGate, KeyTouchOrigin, () -> Void) -> Void] = [{ $0.during($1, $2) }, { $0.counting($1, $2) }]
        for (origin, may) in [(ordinary, false), (secret, false), (t.gate.touchOrigin(), true)] {
            for run in ways { run(t.gate, origin) { #expect(t.gate.mayCount(nil) == may) } }
            #expect(t.gate.mayCount(nil), "it is over")
        }
        for (origin, may) in [(secret, false), (t.gate.touchOrigin(), true)] {
            final class Seen { var may: [Bool] = [] }
            let seen = Seen()
            t.focus(nil, told: false)
            t.gate.counting(origin) { #expect(t.gate.waits { seen.may.append(t.gate.mayCount(nil)) }) }
            t.focus(UUID(), told: true)
            #expect(seen.may == [may], "a key that waited")
        }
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
            if found[key] == nil { found[key] = "\(what) [seed \(seed), \(host)]" }
            if found.count >= 60 { break }
        }
        for (events, what) in found.sorted(by: { $0.key.count < $1.key.count }).prefix(25) { Issue.record("\(events): \(what)") }
    }
}
