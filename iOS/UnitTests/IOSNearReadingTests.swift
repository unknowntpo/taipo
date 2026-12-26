import Foundation
import TaipoCore
@testable import TaipoIME
@testable import TaipoIOSShared
@testable import TaipoKey2Text
import XCTest

/// Spec 068 on iOS without a screen: the rail state with near readings (NR13 to NR15) and the engine's question for
/// the next character (NR16). The model's answers are given by hand. Nothing here needs UIKit.
@MainActor
final class IOSNearReadingRailTests: XCTestCase {
    private final class RecordingTarget: TextTarget {
        var text = "", marked = "", sends = 0
        /// Every text written here, in order: marked or inserted.
        var writes: [String] = []
        func insert(_ string: String) { marked = ""; writes.append(string); text += string; sends += 1 }
        func setMarked(_ string: String) { writes.append(string); marked = string }
        func unmark() { text += marked; marked = ""; sends += 1 }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    /// Time that passes only when the test says so.
    @MainActor private final class Clock {
        private var now: TimeInterval = 0, due: [(at: TimeInterval, act: @MainActor () -> Void)] = []
        func after(_ delay: TimeInterval, _ act: @escaping @MainActor () -> Void) { due.append((now + delay, act)) }
        /// The main thread was busy: what is due by now has not run yet.
        func block(for seconds: TimeInterval) { now += seconds }
        func run(for seconds: TimeInterval) {
            let end = now + seconds
            while let i = due.indices.filter({ due[$0].at <= end }).min(by: { due[$0].at < due[$1].at }) {
                let next = due.remove(at: i)
                now = max(now, next.at)
                next.act()
            }
            now = end
        }
    }

    @MainActor private final class Rail {
        let clock: Clock
        let coordinator: InlineDraftCoordinator
        let bridge: KeyboardBridge
        let target = RecordingTarget()
        var asked: [(input: NearReadingModelInput, reply: @MainActor (Key2TextNextCharacters?) -> Void)] = []
        var cancels = 0, finished = 0, mayWriteLate = true, tables = 0, picked = 0, moved = 0, released = 0
        /// The touches as the keyboard keeps them: taken over after an edit, before anything else.
        var touches = SpatialTouchBuffer()
        var session: CompositionSession { bridge.session }
        /// The single characters of the grid: with the trial on the phrases of Spec 069 stand before and between them, and
        /// the order of the whole list is checked each time.
        var cells: [String] {
            guard coordinator.picker.target != nil else { return coordinator.grid.map(\.text) }
            coordinator.assertPageOrderForTesting()
            return coordinator.picker.cells.filter { !$0.isPhrase }.map(\.text)
        }
        /// Everything an undo has to bring back.
        var state: [String] {
            [session.markedText, session.buffer, touches.keys, "\(touches.softKeys)"]
                + session.fixed.map { "\($0.text) \($0.start)..<\($0.end) \($0.chosen.sorted())" }
        }
        init(session: CompositionSession) {
            let clock = Clock()
            self.clock = clock
            coordinator = InlineDraftCoordinator { clock.after($0, $1) }
            bridge = KeyboardBridge(session: session, target: target)
        }
    }

    /// The host field of a rail, asked through the real `DraftFocusGate` at the places where `KeyboardModel` asks it.
    @MainActor private final class Field: DraftFocusOwner {
        private let rail: Rail
        private var gate: DraftFocusGate!
        let hostDocument: UUID?
        var isFieldSecure = false, railEpoch = 0
        /// How often the draft ended because the field is secure.
        private(set) var ended = 0

        init(_ rail: Rail, id: UUID?) {
            self.rail = rail
            hostDocument = id
            gate = DraftFocusGate(owner: self) { _, _ in }
            gate.match()
            let coordinator = rail.coordinator, write = coordinator.afterWrite
            coordinator.enter = { [unowned self] _ in self.gate.enter() }
            coordinator.mayEdit = { [unowned self] in self.gate.mayEdit() }
            coordinator.mayWriteLate = { [unowned self] in self.gate.mayWriteLate(startedIn: self.hostDocument) }
            coordinator.maySendPick = { [unowned self] in self.maySend }
            coordinator.onPickedLast = { [unowned self] in
                guard self.maySend else { return }
                self.rail.finished += 1
                self.rail.bridge.press(.enter)
                self.rail.coordinator.sync()
            }
            coordinator.afterWrite = { [unowned self] in
                guard self.gate.mayTap() else { return }
                self.gate.willWrite()
                write()
                self.gate.wrote(self.rail.session.markedText)
            }
        }
        private var maySend: Bool { hostDocument != nil && gate.mayTap() }

        var hostField: HostFieldSnapshot { HostFieldSnapshot(document: hostDocument) }
        var isDraftOpen: Bool { !rail.session.buffer.isEmpty }
        var shownDrafts: [String] { [rail.session.markedText] }
        func resumeDraft(rewrite: Bool) {}
        func dropDraft() {
            rail.coordinator.dropWithoutWriting()
            rail.bridge.discardComposition()
            rail.touches.clear()
            rail.coordinator.sync()
            gate.wrote("")
        }
        func fieldBecameSecure() { ended += 1; dropDraft() }
        func fieldBecameOrdinary() {}
    }

    private static let lexicon = Result { try Lexicon.bundled() }
    private static let syllables = Result { try lexicon.get().singleCharacterSyllables() }
    nonisolated private static let keys = "vu8492 56ru, fm4ck4d8 zo "
    nonisolated private static let sentence = "下92直接去喝咖啡"

    private func next(_ likely: String) throws -> Key2TextNextCharacters {
        let all = Set(try Self.syllables.get().flatMap(\.characters))
        let ids = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0) })
        var row = [Float](repeating: -16, count: all.count)
        for (i, ch) in likely.enumerated() { row[try XCTUnwrap(ids[ch])] = -0.5 - Float(i) }
        return Key2TextNextCharacters(logProbabilities: row, ids: ids)
    }

    private func makeRail(_ keys: String = keys, _ sentence: String = sentence, trial: Bool = true, ranker: Bool = true) throws -> Rail {
        let decoder = try Decoder(lexicon: Self.lexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-068-ios-\(UUID().uuidString)/user.json"))
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                         keepPunctuationInComposition: { true }, keepsShownTextWhileEditing: true)
        let rail = Rail(session: session), coordinator = rail.coordinator, bridge = rail.bridge
        for (i, ch) in keys.enumerated() {
            bridge.press(ch == " " ? .space : .char(ch))
            let near: Character = ch == "-" ? "0" : "-", p = 0.9 - Float(i) / 100
            rail.touches.append(key: ch, softKey: ch == " " ? .oneHot(ch) : Key2TextSoftKey(keys: [ch, near], probabilities: [p, 1 - p], fallbackKey: ch))
        }
        XCTAssertEqual(rail.touches.keys, session.buffer)
        _ = bridge.insertGenerated([sentence], ifBuffer: session.key2TextInput)
        XCTAssertEqual(session.markedText, sentence)
        coordinator.attach(bridge: bridge, lexicon: decoder)
        coordinator.keepsPickerOpen = { trial }
        coordinator.onPickedLast = { [unowned rail] in rail.finished += 1 }
        coordinator.onPicked = { [unowned rail] in rail.picked += 1 }
        coordinator.onUserMoved = { [unowned rail] in rail.moved += 1 }
        coordinator.onGridReleased = { [unowned rail] in rail.released += 1 }
        coordinator.draftTouches = { [unowned rail] in rail.touches.softKeys(forKey2TextInput: rail.session.buffer) }
        coordinator.afterWrite = { [unowned rail] in
            if let touches = rail.session.draftTouches { rail.touches.adopt(touches) }
            rail.bridge.syncMarkedText()
            rail.coordinator.sync()
        }
        if ranker {
            let table = NearReadingRanker(syllables: try Self.syllables.get())
            coordinator.nearRanker = { [unowned rail] in rail.tables += 1; return table }
            coordinator.askNext = { [unowned rail] in rail.asked.append(($0, $1)) }
            coordinator.cancelNext = { [unowned rail] in rail.cancels += 1 }
            coordinator.mayWriteLate = { [unowned rail] in rail.mayWriteLate }
        }
        coordinator.sync()
        return rail
    }

    /// The grid on 「92」, and the model said 班.
    private func openedOn92(trial: Bool = true) throws -> Rail {
        let rail = try makeRail(trial: trial)
        rail.coordinator.tapGrain(1)
        XCTAssertEqual(rail.coordinator.selectedGrain?.text, "92")
        try XCTUnwrap(rail.asked.last).reply(try next("班愛"))
        return rail
    }

    /// NR13, NR9: the readings and the old grid show at once, the model's characters when it answered; 「92」 stays the
    /// first cell and nothing of the draft changes.
    func testNR13TheShownTextStaysFirstAndOpeningChangesNothing() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        let revision = rail.session.draftRevision, buffer = rail.session.buffer
        coordinator.tapGrain(1)
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(coordinator.readings.count, 5, "a number has no reading of its own")
        XCTAssertNil(coordinator.selectedReadingKeys)
        XCTAssertEqual(rail.cells.first, "92")
        XCTAssertEqual(rail.asked.count, 1)
        XCTAssertEqual(rail.asked[0].input.prefix, "下")
        let epoch = coordinator.gridEpoch
        rail.asked[0].reply(try next("班愛"))
        XCTAssertEqual(Array(rail.cells.prefix(2)), ["92", "班"])
        XCTAssertEqual(coordinator.readings.first?.zhuyin, "ㄅㄢ")
        XCTAssertGreaterThan(coordinator.gridEpoch, epoch, "a cell of the older list is dead")
        coordinator.pick("92", epoch: epoch)
        XCTAssertEqual(rail.session.markedText, Self.sentence)
        XCTAssertEqual(rail.session.draftRevision, revision)
        XCTAssertEqual(rail.session.buffer, buffer)

        coordinator.tapGrain(2)
        XCTAssertEqual(coordinator.readings.count, 6)
        XCTAssertEqual(coordinator.readings.first?.zhuyin, "ㄓˊ")
        XCTAssertEqual(coordinator.selectedReadingKeys, coordinator.readings.first?.keys)
        XCTAssertEqual(rail.cells.first, "直")
        coordinator.collapse()
        XCTAssertTrue(coordinator.readings.isEmpty && coordinator.selectedReadingKeys == nil)
        XCTAssertGreaterThan(rail.cancels, 0, "the question needs no answer any more")
    }

    /// NR13: a word of more than five keys, or a keyboard without the table, has the grid of 1.1 (5).
    func testNR13LongWordsAndNoTableKeepTheOldGrid() throws {
        let keys = "ji3 iphone ji3", sentence = "我 iphone 我"
        let near = try makeRail(keys, sentence), plain = try makeRail(keys, sentence, ranker: false)
        for rail in [near, plain] {
            let index = try XCTUnwrap(rail.coordinator.tokens.firstIndex { $0.text == "iphone" })
            rail.coordinator.tapGrain(index)
            XCTAssertTrue(rail.coordinator.readings.isEmpty)
        }
        XCTAssertEqual(near.cells, plain.cells)
        XCTAssertTrue(near.asked.isEmpty)
        XCTAssertEqual(near.tables, 0, "the table is not built for it")
        plain.coordinator.tapGrain(0)
        XCTAssertTrue(plain.coordinator.readings.isEmpty)
    }

    /// NR14: a reading changes the keys and the character and stays on it; a second reading, then a character, work.
    func testNR14AReadingChangesKeysAndStays() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator
        let revision = rail.session.draftRevision
        let ban = try XCTUnwrap(coordinator.readings.first)
        coordinator.pickReading(ban, epoch: coordinator.gridEpoch - 1)
        XCTAssertEqual(rail.asked.count, 1, "a tap on an older list")
        coordinator.pickReading(ban, epoch: coordinator.gridEpoch)
        XCTAssertEqual(coordinator.selectedReadingKeys, "10 ")
        XCTAssertEqual(rail.cells.first, "92")
        XCTAssertEqual(rail.session.draftRevision, revision, "nothing is written before the answer")
        XCTAssertEqual(rail.asked.last?.input.keys, "vu8410 56ru, fm4ck4d8 zo ")
        rail.asked.last?.reply(try next("班"))
        XCTAssertEqual(rail.target.marked, "下班直接去喝咖啡")
        XCTAssertEqual(rail.session.buffer, "vu8410 56ru, fm4ck4d8 zo ")
        XCTAssertTrue(coordinator.isPicking && coordinator.canUndo)
        XCTAssertEqual(coordinator.selectedIndex, 1)
        XCTAssertEqual(coordinator.selectedReadingKeys, "10 ")
        XCTAssertEqual(coordinator.readings.count, 5)
        XCTAssertEqual(rail.cells.first, "班")
        coordinator.pick("斑", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.target.marked, "下斑直接去喝咖啡")
        XCTAssertEqual(coordinator.selectedIndex, 2, "a character goes on to the next one")
        XCTAssertEqual(rail.target.sends, 0)
        coordinator.undo()
        XCTAssertEqual(rail.target.marked, "下班直接去喝咖啡")
    }

    /// NR14: the shown text picked again is an edit too: it can be undone and the grid goes on.
    func testNR14TheShownTextPickedAgainIsAnEdit() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator, revision = rail.session.draftRevision
        coordinator.pick("92", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.session.draftRevision, revision + 1)
        XCTAssertEqual(rail.target.marked, Self.sentence)
        XCTAssertEqual(rail.session.buffer, Self.keys)
        XCTAssertEqual(coordinator.selectedIndex, 2)
        XCTAssertTrue(coordinator.canUndo)
    }

    /// NR14: without an answer in time the most frequent character is written; an answer after that changes nothing.
    func testNR14WithoutAnAnswerTheMostFrequentCharacter() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator
        let ban = try XCTUnwrap(coordinator.readings.first)
        coordinator.pickReading(ban)
        XCTAssertEqual(rail.target.marked, Self.sentence)
        rail.clock.run(for: PickerGate.readingTimeout + 0.3)
        let expected = "下\(try XCTUnwrap(ban.characters.first))直接去喝咖啡"
        XCTAssertEqual(rail.target.marked, expected)
        rail.asked.last?.reply(try next("斑"))
        XCTAssertEqual(rail.target.marked, expected)
    }

    /// NR14, NR15: with a finger on the grid the first result counts, the model's or the end of the wait; one edit. Also
    /// when the second one comes after the finger left and before the next turn.
    func testNR14TheFirstResultUnderTheFingerCounts() throws {
        for modelFirst in [true, false] {
            for inTheGap in [true, false] {
                let what = "model first \(modelFirst), in the gap \(inTheGap)"
                let rail = try openedOn92(), coordinator = rail.coordinator, revision = rail.session.draftRevision
                let ban = try XCTUnwrap(coordinator.readings.first), frequent = String(try XCTUnwrap(ban.characters.first))
                XCTAssertNotEqual(frequent, "斑")
                coordinator.pickReading(ban)
                let epoch = coordinator.gridEpoch
                coordinator.cellPressChanged(true, on: .cell(1))
                let model = { rail.asked.last?.reply(try self.next("斑")) }
                if modelFirst {
                    try model()
                    if inTheGap { rail.clock.block(for: PickerGate.readingTimeout) } else { rail.clock.run(for: PickerGate.readingTimeout) }
                } else {
                    rail.clock.run(for: PickerGate.readingTimeout)
                    if !inTheGap { try model() }
                }
                coordinator.cellPressChanged(false, on: .cell(1))
                if !modelFirst, inTheGap { try model() }
                XCTAssertEqual(rail.session.draftRevision, revision, "\(what): it waits for the finger")
                XCTAssertEqual(coordinator.gridEpoch, epoch, what)
                rail.clock.run(for: 0)
                XCTAssertEqual(rail.target.marked, "下\(modelFirst ? "斑" : frequent)直接去喝咖啡", what)
                XCTAssertEqual(rail.session.draftRevision, revision + 1, what)
            }
        }
    }

    /// NR7, NR14: two readings were written: one undo brings back the first one, with its keys, touches and chosen
    /// characters. Undone while the second one waits for the model: back to 「92」, and the answer changes nothing.
    func testNR14UndoAfterTheSecondReading() throws {
        for waits in [false, true] {
            let rail = try openedOn92(), coordinator = rail.coordinator, start = rail.state
            coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
            rail.asked.last?.reply(try next("班"))
            let first = rail.state
            XCTAssertEqual(first[0], "下班直接去喝咖啡")
            XCTAssertNotEqual(first, start)
            coordinator.pickReading(try XCTUnwrap(coordinator.readings.last))
            let second = try XCTUnwrap(rail.asked.last)
            XCTAssertEqual(rail.state, first, "nothing is written yet")
            if !waits {
                second.reply(nil)
                XCTAssertNotEqual(rail.state, first)
            }
            coordinator.undo()
            let expected = waits ? start : first
            XCTAssertEqual(rail.state, expected, "waits \(waits)")
            second.reply(try next("斑"))
            rail.clock.run(for: PickerGate.readingTimeout + 0.2)
            XCTAssertEqual(rail.state, expected, "waits \(waits), late")
            XCTAssertEqual(rail.target.marked, expected[0])
        }
    }

    /// NR16: a wait that is over, or a lifted finger with nothing waiting, does not build the table again.
    func testNR16NothingWaitingNeedsNoTable() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator
        coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
        rail.asked.last?.reply(try next("班"))
        let tables = rail.tables
        coordinator.cellPressChanged(true)
        coordinator.cellPressChanged(false)
        rail.clock.run(for: PickerGate.readingTimeout + 0.2)
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(rail.tables, tables)
    }

    /// NR14: on the last character a reading does not end the edit; a character does.
    func testNR14AReadingOnTheLastCharacterSendsNothing() throws {
        let rail = try makeRail(), coordinator = rail.coordinator, last = coordinator.tokens.count - 1
        coordinator.tapGrain(last)
        XCTAssertEqual(coordinator.selectedGrain?.text, "啡")
        let other = try XCTUnwrap(coordinator.readings.last)
        coordinator.pickReading(other)
        rail.asked.last?.reply(nil)
        XCTAssertEqual(rail.target.marked, "下92直接去喝咖\(try XCTUnwrap(other.characters.first))")
        XCTAssertEqual(rail.finished, 0)
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(coordinator.selectedIndex, last)
        coordinator.pick(try XCTUnwrap(rail.cells.first))
        XCTAssertEqual(rail.finished, 1, "the shown character picked again ends the edit too")
        XCTAssertFalse(coordinator.isPicking)
    }

    /// NR14: the answer comes when the draft may not change: nothing is written, and its characters stay to be tapped.
    func testNR14NoLateWriteIntoAnotherField() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator
        coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
        rail.mayWriteLate = false
        rail.asked.last?.reply(try next("班"))
        XCTAssertEqual(rail.target.marked, Self.sentence)
        XCTAssertEqual(rail.session.buffer, Self.keys)
        XCTAssertEqual(coordinator.selectedReadingKeys, "10 ")
        XCTAssertEqual(Array(rail.cells.prefix(2)), ["92", "班"])
        coordinator.pick("班", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.target.marked, "下班直接去喝咖啡")
        XCTAssertEqual(rail.session.buffer, "vu8410 56ru, fm4ck4d8 zo ")
    }

    private enum Act: CaseIterable { case releaseThenTap, tapThenRelease, refusedThenTap, undo, delete }

    /// NR14: the host made the field of the draft a password field and has not told the keyboard: a character under the
    /// finger, told as released before or after the tap, one tapped after the reading was refused, the undo and the
    /// deletion write nothing and send nothing, in the middle and at the end, with the trial on or off. The draft ends.
    func testNR14NothingOfTheDraftGoesIntoAFieldThatBecameSecure() throws {
        for trial in [true, false] {
            for isLast in [true, false] {
                for act in Act.allCases {
                    let what = "trial \(trial), last \(isLast), \(act)"
                    let rail = try makeRail(trial: trial), coordinator = rail.coordinator, field = Field(rail, id: UUID())
                    coordinator.tapGrain(isLast ? coordinator.tokens.count - 1 : 1)
                    coordinator.pickReading(try XCTUnwrap(coordinator.readings.last))
                    rail.asked.last?.reply(nil)
                    XCTAssertTrue(coordinator.canUndo && coordinator.isPicking, "\(what): an ordinary field takes the reading")
                    if act != .undo, act != .delete {
                        coordinator.pickReading(try XCTUnwrap(coordinator.readings.last { $0.keys != coordinator.selectedReadingKeys }))
                    }
                    let cell = try XCTUnwrap(coordinator.grid.dropFirst().first), item = PickerGate.Item.cell(cell.index), epoch = coordinator.gridEpoch
                    let isHeld = act == .releaseThenTap || act == .tapThenRelease
                    if isHeld {
                        coordinator.cellPressChanged(true, on: item, epoch: epoch)
                        rail.asked.last?.reply(nil)
                    }
                    let writes = rail.target.writes
                    field.isFieldSecure = true
                    switch act {
                    case .releaseThenTap:
                        coordinator.cellPressChanged(false, on: item, epoch: epoch)
                        coordinator.pick(cell.text, on: item, epoch: epoch)
                    case .tapThenRelease:
                        coordinator.pick(cell.text, on: item, epoch: epoch)
                        coordinator.cellPressChanged(false, on: item, epoch: epoch)
                    case .refusedThenTap:
                        rail.asked.last?.reply(nil)
                        coordinator.pick(cell.text, on: item, epoch: epoch)
                        coordinator.pick(cell.text)
                    case .undo: coordinator.undo()
                    case .delete: coordinator.deleteSelected()
                    }
                    rail.clock.run(for: 2)
                    XCTAssertEqual(rail.target.writes, writes, what)
                    XCTAssertEqual(rail.target.sends, 0, what)
                    XCTAssertEqual(rail.finished, 0, what)
                    XCTAssertEqual(rail.session.buffer, "", what)
                    XCTAssertFalse(coordinator.isPicking || coordinator.canUndo, what)
                    XCTAssertTrue(coordinator.grid.isEmpty && coordinator.readings.isEmpty, what)
                    XCTAssertEqual(field.ended, 1, what)
                }
            }
        }
    }

    /// NR14, CX3: the same taps in an ordinary field: the character is written, and the last one sends the sentence once
    /// when the field has an identifier. Without one the last character waits for Enter.
    func testNR14AnOrdinaryFieldTakesTheTap() throws {
        for id in [UUID(), nil] {
            for isLast in [true, false] {
                for releaseFirst in [true, false] {
                    let what = "identifier \(id != nil), last \(isLast), release first \(releaseFirst)"
                    let rail = try makeRail(), coordinator = rail.coordinator, field = Field(rail, id: id)
                    coordinator.tapGrain(isLast ? coordinator.tokens.count - 1 : 1)
                    coordinator.pickReading(try XCTUnwrap(coordinator.readings.last))
                    let cell = try XCTUnwrap(coordinator.grid.dropFirst().first), item = PickerGate.Item.cell(cell.index), epoch = coordinator.gridEpoch
                    coordinator.cellPressChanged(true, on: item, epoch: epoch)
                    rail.asked.last?.reply(nil)
                    if releaseFirst { coordinator.cellPressChanged(false, on: item, epoch: epoch) }
                    coordinator.pick(cell.text, on: item, epoch: epoch)
                    if !releaseFirst { coordinator.cellPressChanged(false, on: item, epoch: epoch) }
                    rail.clock.run(for: 2)
                    let sent = isLast && id != nil, stays = isLast && id == nil
                    let expected = stays ? Self.sentence : isLast ? "下92直接去喝咖\(cell.text)" : "下\(cell.text)直接去喝咖啡"
                    XCTAssertEqual(sent ? rail.target.text : rail.target.marked, expected, what)
                    XCTAssertEqual(rail.target.sends, sent ? 1 : 0, what)
                    XCTAssertEqual(field.ended, 0, what)
                }
            }
        }
    }

    /// NR14: a field that never tells an identifier: the reading only lists its characters; one picked by hand, the undo,
    /// another one picked and Enter work, and the sentence is sent once.
    func testNR14AFieldWithoutAnIdentifierWorksByHand() throws {
        for trial in [true, false] {
            let rail = try makeRail(trial: trial), coordinator = rail.coordinator, field = Field(rail, id: nil), start = rail.state
            func pick(_ text: String) throws {
                coordinator.tapGrain(1)
                rail.asked.last?.reply(try next("班愛"))
                let before = rail.state
                coordinator.pickReading(try XCTUnwrap(coordinator.readings.first { $0.keys == "10 " }))
                rail.asked.last?.reply(try next("班"))
                rail.clock.run(for: 2)
                XCTAssertEqual(rail.state, before, "nothing is written by itself")
                let cell = try XCTUnwrap(coordinator.grid.first { $0.text == text })
                coordinator.pick(text, on: .cell(cell.index), epoch: coordinator.gridEpoch)
            }
            try pick("班")
            XCTAssertEqual(rail.target.marked, "下班直接去喝咖啡", "trial \(trial)")
            XCTAssertEqual(rail.session.buffer, "vu8410 56ru, fm4ck4d8 zo ")
            coordinator.undo()
            XCTAssertEqual(rail.state, start, "trial \(trial)")
            try pick("斑")
            XCTAssertEqual(rail.target.marked, "下斑直接去喝咖啡", "trial \(trial)")
            XCTAssertEqual(rail.target.sends, 0)
            rail.bridge.press(.enter)
            XCTAssertEqual(rail.target.text, "下斑直接去喝咖啡", "trial \(trial)")
            XCTAssertEqual(rail.target.sends, 1)
            XCTAssertEqual(field.ended, 0)
        }
    }

    /// NR15: an answer for another character, after a key, or after the grid closed changes nothing.
    func testNR15ALateAnswerDoesNotCoverTheGrid() throws {
        let moves: [(String, (Rail) -> Void)] = [
            ("another character", { $0.coordinator.tapGrain(3) }),
            ("closed", { $0.coordinator.collapse() }),
            ("a key", { $0.bridge.press(.char("j")); $0.coordinator.sync() }),
            ("gone", { $0.coordinator.dropWithoutWriting() }),
        ]
        for taps in [false, true] {
            for (name, move) in moves {
                let rail = try makeRail(), coordinator = rail.coordinator
                coordinator.tapGrain(1)
                if taps { coordinator.pickReading(try XCTUnwrap(coordinator.readings.first)) }
                let old = try XCTUnwrap(rail.asked.last)
                move(rail)
                let cells = rail.cells, marked = rail.session.markedText, epoch = coordinator.gridEpoch
                old.reply(try next("班"))
                if taps { rail.clock.run(for: PickerGate.readingTimeout + 0.2) }
                XCTAssertEqual(rail.cells, cells, "\(name), taps \(taps)")
                XCTAssertEqual(coordinator.gridEpoch, epoch, "\(name), taps \(taps)")
                XCTAssertEqual(rail.session.markedText, marked, "\(name), taps \(taps)")
                XCTAssertTrue(rail.session.buffer.hasPrefix(Self.keys), "\(name), taps \(taps): the keys of 92 stay")
            }
        }
    }

    /// NR15: the list does not change under a finger; it does once the finger is gone.
    func testNR15TheGridWaitsForTheFinger() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.tapGrain(1)
        let cells = rail.cells, epoch = coordinator.gridEpoch, readings = coordinator.readings
        coordinator.cellPressChanged(true)
        rail.asked[0].reply(try next("班"))
        rail.clock.run(for: 0.1)
        XCTAssertEqual(rail.cells, cells)
        XCTAssertEqual(coordinator.gridEpoch, epoch)
        XCTAssertEqual(coordinator.readings, readings)
        coordinator.cellPressChanged(false)
        rail.clock.run(for: 0.1)
        XCTAssertEqual(Array(rail.cells.prefix(2)), ["92", "班"])
        XCTAssertGreaterThan(coordinator.gridEpoch, epoch)
        // A tapped reading, then a finger on the grid: written when the finger is gone.
        coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
        coordinator.cellPressChanged(true)
        rail.asked.last?.reply(try next("班"))
        XCTAssertEqual(rail.target.marked, Self.sentence)
        coordinator.cellPressChanged(false)
        rail.clock.run(for: 0.1)
        XCTAssertEqual(rail.target.marked, "下班直接去喝咖啡")
    }

    /// NR15: two fingers: the list waits for the last one, whichever it is on and whichever goes first.
    func testNR15TheGridWaitsForBothFingers() throws {
        typealias Press = PickerGate.Item
        for (a, b) in [(Press.reading(keys: "10 "), Press.cell(0)), (.cell(0), .reading(keys: "10 ")), (.cell(0), .cell(1))] {
            let rail = try makeRail(), coordinator = rail.coordinator
            coordinator.tapGrain(1)
            var released = 0
            coordinator.onGridReleased = { released += 1 }
            coordinator.cellPressChanged(true, on: a)
            coordinator.cellPressChanged(true, on: b)
            rail.asked[0].reply(try next("班"))
            coordinator.cellPressChanged(false, on: a)
            rail.clock.run(for: 0.1)
            XCTAssertEqual(rail.cells.first, "92")
            XCTAssertNotEqual(rail.cells.dropFirst().first, "班", "\(b) is still pressed")
            XCTAssertTrue(coordinator.isGridPressed)
            XCTAssertEqual(released, 0)
            coordinator.cellPressChanged(false, on: b)
            rail.clock.run(for: 0.1)
            XCTAssertEqual(Array(rail.cells.prefix(2)), ["92", "班"])
            XCTAssertEqual(released, 1)
        }
    }

    /// NR15: a tap with one finger while another is still down on the other side of the picker: nothing changes, is sent
    /// or decoded again, whichever was tapped and whether its release is told before or after the tap. What waits for the
    /// fingers stays, and the tap works once the other one is gone.
    func testNR15ATapUnderAnotherFingerDoesNothing() throws {
        for (tapsReading, isLast, releaseFirst) in [(true, false), (false, false), (true, true), (false, true)].flatMap({ [($0.0, $0.1, true), ($0.0, $0.1, false)] }) {
            let what = "reading \(tapsReading), last \(isLast), release first \(releaseFirst)"
            let rail = try makeRail(), coordinator = rail.coordinator, index = isLast ? coordinator.tokens.count - 1 : 1
            var askedToSend = 0
            coordinator.maySendPick = { askedToSend += 1; return true }
            coordinator.tapGrain(index)
            let question = try XCTUnwrap(rail.asked.last)
            /// A tap on what the picker shows now: the last reading or the first character.
            func tap() throws {
                let reading = try XCTUnwrap(coordinator.readings.last), cell = try XCTUnwrap(coordinator.grid.first), epoch = coordinator.gridEpoch
                XCTAssertNotEqual(reading.keys, coordinator.selectedReadingKeys, what)
                let item = tapsReading ? PickerGate.Item.reading(keys: reading.keys) : .cell(cell.index)
                coordinator.cellPressChanged(true, on: item, epoch: epoch)
                if releaseFirst { coordinator.cellPressChanged(false, on: item, epoch: epoch) }
                if tapsReading { coordinator.pickReading(reading, epoch: epoch) } else { coordinator.pick(cell.text, on: item, epoch: epoch) }
                if !releaseFirst { coordinator.cellPressChanged(false, on: item, epoch: epoch) }
            }
            let other = tapsReading ? PickerGate.Item.cell(0) : .reading(keys: try XCTUnwrap(coordinator.readings.last).keys)
            func seen() -> [String] {
                // Built step by step: Swift 6.2 is slow on one chain of `+`.
                let counts: [Int] = [coordinator.gridEpoch, coordinator.selectedIndex ?? -1, rail.session.draftRevision, rail.asked.count, rail.cancels,
                                     rail.finished, rail.picked, rail.moved, rail.released, rail.target.sends, askedToSend]
                var all: [String] = rail.state
                all.append(contentsOf: rail.cells)
                for count in counts { all.append(String(count)) }
                all.append(coordinator.selectedReadingKeys ?? "")
                all.append(rail.target.marked)
                return all
            }
            let before = seen()
            coordinator.cellPressChanged(true, on: other)
            try tap()
            question.reply(try next("班"))
            rail.clock.run(for: 2)
            XCTAssertEqual(seen(), before, what)
            XCTAssertTrue(coordinator.isPicking && coordinator.isGridPressed, what)

            let epoch = coordinator.gridEpoch
            coordinator.cellPressChanged(false, on: other)
            rail.clock.run(for: 0)
            XCTAssertEqual(rail.released, 1, what)
            XCTAssertGreaterThan(coordinator.gridEpoch, epoch, "\(what): the answer that waited")
            let revision = rail.session.draftRevision
            try tap()
            rail.clock.run(for: 2)
            XCTAssertEqual(rail.session.draftRevision, revision + 1, what)
            XCTAssertEqual(rail.finished, !tapsReading && isLast ? 1 : 0, what)
        }
    }

    /// NR15: a tap and a release of a cell of the character before are told late, while a finger is on the same cell of the
    /// new one: they change nothing, and the answer still waits for that finger.
    func testNR15AnOlderListDoesNotLetGoOfTheNewFinger() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator, old = coordinator.gridEpoch
        coordinator.tapGrain(2)
        let cells = rail.cells, epoch = coordinator.gridEpoch, state = rail.state
        XCTAssertNotEqual(epoch, old)
        coordinator.cellPressChanged(true, on: .cell(0), epoch: epoch)
        coordinator.pick("92", on: .cell(0), epoch: old)
        coordinator.cellPressChanged(false, on: .cell(0), epoch: old)
        rail.asked.last?.reply(try next("值"))
        rail.clock.run(for: 2)
        XCTAssertTrue(coordinator.isGridPressed)
        XCTAssertEqual(rail.cells, cells)
        XCTAssertEqual(coordinator.gridEpoch, epoch)
        XCTAssertEqual(rail.state, state)
        coordinator.cellPressChanged(false, on: .cell(0), epoch: epoch)
        rail.clock.run(for: 0)
        XCTAssertEqual(Array(rail.cells.prefix(2)), ["直", "值"])
        XCTAssertGreaterThan(coordinator.gridEpoch, epoch)
    }

    /// NR15: the text to the right was decoded again: the characters of the open one stay, and its answer still counts.
    /// Spec 069 SH9: its phrases are of the new text, so a cell of the list before is dead.
    func testNR15TheRecomputeKeepsTheOpenCharacter() throws {
        let rail = try openedOn92(), coordinator = rail.coordinator
        coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
        rail.asked.last?.reply(try next("班"))
        let request = try XCTUnwrap(rail.session.inlineRecomputeRequest)
        let cells = rail.cells, readings = coordinator.readings, epoch = coordinator.gridEpoch, asked = rail.asked.count
        XCTAssertTrue(rail.bridge.applyInlineRecompute("職階去喝咖啡", for: request))
        coordinator.followRecompute()
        coordinator.sync()
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(rail.target.marked, "下班職階去喝咖啡")
        XCTAssertEqual(rail.cells, cells)
        XCTAssertEqual(coordinator.readings, readings)
        XCTAssertTrue(coordinator.picker.cells.contains { $0.text == "班職階" }, "\(coordinator.picker.cells.prefix(6).map(\.text))")
        XCTAssertGreaterThan(coordinator.gridEpoch, epoch)
        XCTAssertEqual(rail.asked.count, asked, "no new question")
        coordinator.pick("斑", epoch: epoch)
        XCTAssertEqual(rail.target.marked, "下班職階去喝咖啡")
        coordinator.pick("斑", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.target.marked, "下斑職階去喝咖啡")
    }

    /// NR14, trial off: a reading keeps the grid open, a character closes it as before, and the keys typed after it
    /// are sent once with the sentence.
    func testNR14TrialOffTypingOnSendsOnce() throws {
        let rail = try openedOn92(trial: false), coordinator = rail.coordinator
        coordinator.pickReading(try XCTUnwrap(coordinator.readings.first))
        rail.asked.last?.reply(try next("班"))
        XCTAssertTrue(coordinator.isPicking)
        coordinator.pick("斑")
        XCTAssertFalse(coordinator.isPicking)
        XCTAssertEqual(rail.target.marked, "下斑直接去喝咖啡")
        for ch in "ji3" { rail.bridge.press(.char(ch)) }
        coordinator.sync()
        XCTAssertEqual(rail.target.sends, 0)
        XCTAssertTrue(rail.target.marked.hasPrefix("下斑直接去喝咖啡"), rail.target.marked)
        let shown = rail.target.marked
        rail.bridge.press(.enter)
        XCTAssertEqual(rail.target.text, shown)
        XCTAssertEqual(rail.target.sends, 1)
        XCTAssertEqual(rail.finished, 0)
    }
}

/// Spec 068 NR16: `nextCharactersAsync` next to the forced decode, with a network that waits for the test.
final class IOSNearReadingEngineTests: XCTestCase {
    private final class Network: Key2TextNetwork, @unchecked Sendable {
        let config = Key2TextConfig(encLen: 160, cacheLen: 8, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 10, variant: "test")
        private let lock = NSLock()
        private var running = 0
        private(set) var mostRunning = 0
        private(set) var starts = 0
        /// Set: `start` waits for it.
        var gate: DispatchSemaphore?
        let entered = DispatchSemaphore(value: 0)

        private func enter() { lock.withLock { running += 1; mostRunning = max(mostRunning, running) } }
        private func leave() { lock.withLock { running -= 1 } }

        struct Pass: Key2TextDecoding {
            let network: Network
            mutating func next(token: Int, position: Int) throws -> Int {
                network.enter()
                defer { network.leave() }
                return 5
            }
            mutating func nextLogProbabilities(token: Int, position: Int) throws -> [Float] {
                network.enter()
                defer { network.leave() }
                let logits: [Float] = [9, 9, 0, 9, 9, 1, 0, 0, 0, 2]
                return logits.withUnsafeBufferPointer { Key2TextArgmax.logSoftmax($0) }
            }
        }

        func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
            enter()
            defer { leave() }
            lock.withLock { starts += 1 }
            entered.signal()
            gate?.wait()
            return Pass(network: self)
        }
        func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding { try start(keyIDs: keyIDs) }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    private static func converter(_ network: Network) -> Key2TextConverter {
        let keys = KeyTokenizer(charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
                                bos: 1, eos: 2)
        return Key2TextConverter(network: network, tokenizer: keys,
                                 decoder: ByteLevelDecoder(tokens: [nil, nil, nil, nil, nil, "a", "ä", "½", "ł", "ä½ł"]),
                                 outputEncoder: ByteLevelBPEEncoder(vocab: ["a": 5, "ä": 6, "½": 7, "ł": 8, "ä½ł": 9, "ä½": 10],
                                                                    merges: [("ä", "½"), ("ä½", "ł")]))
    }

    private func makeEngine(_ network: Network, settings: IOSKey2TextSettings? = nil) throws -> IOSKey2TextEngine {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-068-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Key2TextModelFiles.all { try Data().write(to: directory.appendingPathComponent(name)) }
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let engine = IOSKey2TextEngine(modelDirectories: [.v4: directory], initialVariant: .v4, settings: settings,
                                       converterLoader: { _, _ in Self.converter(network) })
        XCTAssertTrue(engine.isModelBundled)
        return engine
    }

    private func ask(_ engine: IOSKey2TextEngine, _ keys: String, secure: Bool = false, _ log: Log) {
        engine.nextCharactersAsync(keys: keys, softKeys: nil, prefix: "你", isSecureInput: secure) {
            XCTAssertTrue(Thread.isMainThread)
            log.add("next \(keys) \($0?.logProbability(of: "你") == nil ? "nil" : "answer")")
        }
    }

    private func recompute(_ engine: IOSKey2TextEngine, _ keys: String, _ log: Log) {
        engine.decodeWithForcedPrefixAsync(keys: keys, softKeys: nil, forcedPrefix: "你", beamSize: 1, isSecureInput: false) {
            log.add("decode \(keys) \($0 == nil ? "nil" : "answer")")
        }
    }

    private func finish(_ engine: IOSKey2TextEngine) {
        engine.drainWorkerForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// The newest question replaces the older one; the decode to the right of a pick is not touched by it, and the
    /// other way round. They run one after the other.
    func testNR16TheQuestionAndTheDecodeDoNotCancelEachOther() throws {
        for questionFirst in [true, false] {
            let network = Network(), gate = DispatchSemaphore(value: 0), log = Log()
            network.gate = gate
            let engine = try makeEngine(network)
            ask(engine, "su3", log)
            XCTAssertEqual(network.entered.wait(timeout: .now() + 10), .success)
            if questionFirst { ask(engine, "su4", log) }
            recompute(engine, "ji3", log)
            if !questionFirst { ask(engine, "su4", log) }
            for _ in 0 ..< 8 { gate.signal() }
            finish(engine)
            XCTAssertEqual(log.all.sorted(), ["decode ji3 answer", "next su4 answer"], "question first \(questionFirst)")
            XCTAssertEqual(network.mostRunning, 1, "one at a time")
        }
    }

    func testNR16ClosingThePickerEndsOnlyItsQuestion() throws {
        let network = Network(), gate = DispatchSemaphore(value: 0), log = Log()
        network.gate = gate
        let engine = try makeEngine(network)
        ask(engine, "su3", log)
        XCTAssertEqual(network.entered.wait(timeout: .now() + 10), .success)
        recompute(engine, "ji3", log)
        engine.cancelNextCharacters()
        for _ in 0 ..< 8 { gate.signal() }
        finish(engine)
        XCTAssertEqual(log.all, ["decode ji3 answer"])
        // A key, an edit or the closing keyboard ends all of it.
        ask(engine, "su3", log)
        recompute(engine, "ji3", log)
        engine.cancelPending()
        finish(engine)
        XCTAssertEqual(log.all, ["decode ji3 answer"])
    }

    func testNR16NothingRunsUnderSecureInputOrAfterAMemoryWarning() throws {
        let network = Network(), log = Log(), engine = try makeEngine(network)
        ask(engine, "su3", secure: true, log)
        finish(engine)
        XCTAssertEqual(log.all, ["next su3 nil"])
        engine.unload(dueToMemoryWarning: true)
        ask(engine, "su4", log)
        finish(engine)
        XCTAssertEqual(log.all, ["next su3 nil", "next su4 nil"])
        XCTAssertEqual(network.starts, 0)
        engine.clearMemoryWarningHoldForNextComposition()
        ask(engine, "su4", log)
        finish(engine)
        XCTAssertEqual(log.all.last, "next su4 answer")
        // The warning comes while the question is on its way: no reply.
        let gate = DispatchSemaphore(value: 0)
        network.gate = gate
        while network.entered.wait(timeout: .now()) == .success {}
        ask(engine, "ji3", log)
        XCTAssertEqual(network.entered.wait(timeout: .now() + 10), .success)
        engine.unload(dueToMemoryWarning: true)
        for _ in 0 ..< 4 { gate.signal() }
        finish(engine)
        XCTAssertEqual(log.all.count, 3, "\(log.all)")
    }
    /// Spec 065 DF10: the field became a password field. The keys of the last question are gone, so the same ones are
    /// read again, and a question on its way neither answers nor leaves its keys behind.
    func testDF10ForgetTextLeavesNothingOfTheLastKeys() throws {
        let network = Network(), log = Log(), engine = try makeEngine(network)
        for _ in 0 ..< 2 {
            ask(engine, "su3", log)
            finish(engine)
        }
        XCTAssertEqual(network.starts, 1, "control: the same keys are read once")
        engine.forgetText()
        ask(engine, "su3", log)
        finish(engine)
        XCTAssertEqual(network.starts, 2)
        XCTAssertEqual(log.all.count, 3)

        let gate = DispatchSemaphore(value: 0)
        network.gate = gate
        while network.entered.wait(timeout: .now()) == .success {}
        ask(engine, "ji3", log)
        XCTAssertEqual(network.entered.wait(timeout: .now() + 10), .success)
        recompute(engine, "ji3", log)
        engine.forgetText()
        for _ in 0 ..< 8 { gate.signal() }
        finish(engine)
        XCTAssertEqual(log.all.count, 3, "no reply: \(log.all)")
        XCTAssertEqual(network.starts, 3)
        ask(engine, "ji3", log)
        finish(engine)
        XCTAssertEqual(network.starts, 4, "the keys of the question on its way were not kept")
        XCTAssertEqual(log.all.last, "next ji3 answer")
    }

    /// Spec 065 DF11: the worker asks on the main thread right before it counts or writes anything.
    @MainActor
    func testDF11DiagnosticsAskFirst() throws {
        @MainActor final class Field { var isOrdinary = false, asked = 0, repliesWhenAsked = 0 }
        let field = Field(), network = Network(), log = Log(), engine = try makeEngine(network)
        engine.setSecureInputActive(false)
        engine.mayRecordDiagnostics = {
            XCTAssertTrue(Thread.isMainThread)
            field.asked += 1
            field.repliesWhenAsked = log.all.count
            return field.isOrdinary
        }
        let recorder = IOSMemoryFlightRecorder.shared
        for isOrdinary in [false, true] {
            field.isOrdinary = isOrdinary
            let before = (decodes: recorder.counters.totalDecodes, writes: engine.telemetryWriteCountForTesting, asked: field.asked)
            ask(engine, isOrdinary ? "su3" : "su4", log)
            finish(engine)
            XCTAssertGreaterThan(field.asked, before.asked)
            XCTAssertEqual(field.repliesWhenAsked, log.all.count, "the reply enters first: the host was asked there")
            XCTAssertEqual(recorder.counters.totalDecodes - before.decodes, isOrdinary ? 1 : 0)
            if !isOrdinary { XCTAssertEqual(engine.telemetryWriteCountForTesting, before.writes) }
        }
        XCTAssertEqual(log.all, ["next su4 answer", "next su3 answer"], "the answer itself is not held back here")
    }

    /// Settings of this test only, with Developer Mode on. Without settings the engine writes no telemetry at all.
    private func developerSettings() throws -> IOSKey2TextSettings {
        let name = "taipo-mf19-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = IOSKey2TextSettings(defaults: defaults)
        settings.developerModeEnabled = true
        return settings
    }

    /// Spec 053 MF19: the main thread answers the question of DF11 and writes nothing itself, also not when it reports a change.
    @MainActor
    func testMF19TheTelemetryIsNotWrittenOnTheMainThread() throws {
        final class Seen: @unchecked Sendable { let lock = NSLock(); var onMain: [Bool] = [] }
        let seen = Seen(), network = Network(), log = Log(), engine = try makeEngine(network, settings: developerSettings())
        func writes(_ act: () -> Void) -> [Bool] {
            seen.lock.withLock { seen.onMain = [] }
            act()
            finish(engine)
            engine.drainWorkerForTesting()
            return seen.lock.withLock { seen.onMain }
        }
        engine.mayRecordDiagnostics = { true }
        engine.beforeTelemetryWriteForTesting = { seen.lock.withLock { seen.onMain.append(Thread.isMainThread) } }
        let steps: [(String, () -> Void)] = [
            ("an ordinary field", { engine.setSecureInputActive(false) }),
            ("a decode with its load", { self.ask(engine, "su3", log) }),
            ("turned off", { engine.setDisabledState(true) }),
            ("turned on", { engine.setDisabledState(false) }),
        ]
        for (what, act) in steps {
            let onMain = writes(act)
            XCTAssertFalse(onMain.isEmpty, "MF19 control: no telemetry was written: \(what)")
            XCTAssertFalse(onMain.contains(true), "MF19-TELEMETRY-ON-MAIN: \(what)")
        }
    }

    /// Spec 053 MF19: Enter waits at most a moment for its decode (Spec 043 FK3). A write that takes longer must not use that up.
    @MainActor
    func testMF19ADecodeDoesNotWaitForATelemetryWrite() throws {
        let engine = try makeEngine(Network(), settings: developerSettings())
        engine.setSecureInputActive(false)
        XCTAssertNotNil(engine.convertSync(keys: "su3", timeout: 10), "MF19 control: the network answers")
        engine.drainWorkerForTesting()
        let writing = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        engine.duringTelemetryWriteForTesting = {
            writing.signal()
            _ = goOn.wait(timeout: .now() + 4)
        }
        // It is turned on again only once the write of turning it off is in progress. Two changes at once may both be looked at
        // after the second one: that is the state which was written last, so nothing would be written.
        engine.setDisabledState(true)
        XCTAssertEqual(writing.wait(timeout: .now() + 10), .success, "MF19 control: no write is in progress")
        engine.setDisabledState(false)
        XCTAssertEqual(engine.convertSync(keys: "ji3", timeout: 1)?.keys, "ji3", "MF19-DECODE-WAITED-FOR-DIAGNOSTICS")
        for _ in 0 ..< 20 { goOn.signal() }
        finish(engine)
        engine.duringTelemetryWriteForTesting = nil
    }

    /// Spec 053 MF19, Spec 058 SB27: while the engine writes the telemetry, only the change to a password field waits. The write
    /// lets go after two seconds, so that a key that waits fails here and does not hang.
    @MainActor
    func testMF19AKeyDoesNotWaitForATelemetryWrite() throws {
        let network = Network(), log = Log(), engine = try makeEngine(network, settings: developerSettings())
        engine.setSecureInputActive(false)
        engine.drainWorkerForTesting()
        let writing = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        engine.duringTelemetryWriteForTesting = {
            writing.signal()
            _ = goOn.wait(timeout: .now() + 2)
        }
        ask(engine, "su3", log)
        XCTAssertEqual(writing.wait(timeout: .now() + 10), .success, "MF19 control: no write is in progress")

        var start = ProcessInfo.processInfo.systemUptime
        engine.setSecureInputActive(false)  // every key says so
        engine.clearMemoryWarningHoldForNextComposition()
        engine.prewarmIfNeeded()
        engine.setDisabledState(true)
        engine.setDisabledState(false)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5, "MF19-KEY-WAITED-FOR-TELEMETRY")

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { goOn.signal() }
        start = ProcessInfo.processInfo.systemUptime
        engine.setSecureInputActive(true)
        XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - start, 0.2, "SB27: a password field waits for the write in progress")
        let writes = engine.telemetryWriteCountForTesting
        finish(engine)
        XCTAssertEqual(engine.telemetryWriteCountForTesting, writes, "SB27: nothing is written in a password field")
        engine.duringTelemetryWriteForTesting = nil
    }
}
