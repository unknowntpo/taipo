import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
@testable import TaipoKey2Text
import UIKit
import XCTest

/// Spec 068 on the real keyboard view and model: which field a picked reading may be written in, when the sentence is
/// sent (Spec 062 CX3), the touches of the keys (NR7), and what a memory warning frees (NR16).
@MainActor
final class IOSNearReadingKeyboardTests: XCTestCase {
    private static let keys = "vu8492 56ru, fm4ck4d8 zo "
    /// What the model answers for `keys` (Key2Text v4.2, v2p7-30k and v2p9a-30k): no space.
    private static let modelText = "下92直接去喝咖啡"
    /// What the draft shows: the user typed a Space next to 92, so 92 stands apart (Spec 084 Behavior 4).
    private static let sentence = "下 92 直接去喝咖啡"
    /// With `slips` a near reading of 92. Its first character by the model is 班, the most frequent one is 般 (Key2Text
    /// v4.2 on a Mac with the same touches).
    private static let modelReading = "ㄅㄢ"
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let trials = GboardTrialSettings()
    private let settings = IOSKey2TextSettings()
    private var savedTrial: Any?
    private var savedKey2Text = true, savedSoftKeyMix = true

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        savedTrial = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        savedKey2Text = settings.key2textEnabled
        settings.key2textEnabled = true
        savedSoftKeyMix = settings.softKeyMixEnabled
        settings.softKeyMixEnabled = true
    }

    override func tearDown() async throws {
        if vc != nil {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        KeyboardViewController.resetAttachedControllersForTesting()
        let key = GboardTrialFeature.segmentPrefixCommit.defaultsKey
        if let savedTrial { IOSAppGroup.defaults.set(savedTrial, forKey: key) } else { IOSAppGroup.defaults.removeObject(forKey: key) }
        settings.key2textEnabled = savedKey2Text
        settings.softKeyMixEnabled = savedSoftKeyMix
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
    }

    private func run(for seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(_ what: String, _ condition: () -> Bool) throws {
        let end = Date().addingTimeInterval(30)
        while !condition(), Date() < end { run(for: 0.02) }
        guard condition() else {
            XCTFail("timed out: \(what)")
            throw CancellationError()
        }
    }

    private func marked(_ model: KeyboardModel) -> String { model.bridge?.session.markedText ?? "" }

    /// The single characters of the open place, with the trial on: phrases stand before and between them (Spec 069 SH1), and
    /// the order of the whole list is checked each time.
    private func characters(_ model: KeyboardModel) -> [String] {
        model.inlineDraft.assertPageOrderForTesting()
        return model.inlineDraft.picker.cells.filter { !$0.isPhrase }.map(\.text)
    }

    /// The keyboard in `field` with 「下 92 直接去喝咖啡」 as the draft. Every key has a touch that is a little unsure.
    /// `slips`: 9 and 2 were hit next to 1 and 0, the keys of ㄅㄢ; without it the touches speak against that reading.
    private func show(in field: FakeHostField, trial on: Bool = true, slips: Bool = false) throws -> KeyboardModel {
        try XCTSkipUnless(KeyboardModel.key2TextEngine.isModelBundled, "no bundled model")
        window?.isHidden = true
        trials.setEnabled(.segmentPrefixCommit, on)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        model.switchPage(.zhuyin)
        // Keys typed before the model is loaded have no touch: the checks of the touches would see nothing.
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        KeyboardModel.key2TextEngine.prewarmIfNeeded()
        try wait("a model that reads touches") { model.isSoftKeyMixActive }
        for (i, ch) in Self.keys.enumerated() {
            if ch == " " { model.press(.space); continue }
            let slip: Character? = slips ? ["9": "1", "2": "0"][ch] : nil
            let near = slip ?? (ch == "-" ? "0" : "-"), p = slip == nil ? 0.9 - Float(i) / 100 : 0.6
            model.press(.char(ch), softKey: Key2TextSoftKey(keys: [ch, near], probabilities: [p, 1 - p], fallbackKey: ch))
        }
        try wait("model answer") { model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        _ = model.bridge?.insertGenerated([Self.modelText], ifBuffer: Self.keys)
        model.update()
        XCTAssertEqual(marked(model), Self.sentence)
        XCTAssertEqual(field.sends, 0)
        XCTAssertEqual(model.touchBufferForTesting.softKeys.filter { $0.keys.count > 1 }.count, Self.keys.filter { $0 != " " }.count)
        return model
    }

    /// Opens the character at `index` and taps its last near reading. The engine is stopped, so the answer comes when
    /// the time is up.
    private func tapReading(_ model: KeyboardModel, at index: Int) throws -> NearReading {
        model.inlineDraft.openGridForTesting(index)
        XCTAssertTrue(model.inlineDraft.isPicking)
        let reading = try XCTUnwrap(model.inlineDraft.readings.last)
        model.inlineDraft.pickReading(reading, epoch: model.inlineDraft.gridEpoch)
        KeyboardModel.key2TextEngine.cancelPending()
        return reading
    }

    /// NR14, CX3: on the last character a reading is written and nothing is sent; then a character sends once.
    func testNR14AReadingNeverSendsAndACharacterSendsOnce() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文"), model = try show(in: field)
        let last = model.inlineDraft.tokens.count - 1
        let reading = try tapReading(model, at: last)
        let expected = String(Self.sentence.dropLast()) + String(try XCTUnwrap(reading.characters.first))
        try wait("the reading") { marked(model) == expected }
        run(for: 0.3)
        XCTAssertEqual(field.sends, 0)
        XCTAssertEqual(field.text, "前文" + expected)
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.selectedIndex, last)
        model.inlineDraft.pick(try XCTUnwrap(model.inlineDraft.grid.first).text, epoch: model.inlineDraft.gridEpoch)
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(field.text, "前文" + expected)
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertFalse(model.inlineDraft.isPicking)
    }

    /// NR14, CX3: after a reading was picked the focus goes to another field: a character sends nothing anywhere.
    func testNR14CX3NothingIsSentIntoAnotherFieldAfterAReading() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField("甲欄"), b = FakeHostField(), model = try show(in: a)
        let last = model.inlineDraft.tokens.count - 1
        _ = try tapReading(model, at: last)
        try wait("the reading") { marked(model) != Self.sentence }
        vc.hostProxyForTesting = b
        model.inlineDraft.pick(try XCTUnwrap(model.inlineDraft.grid.dropFirst().first).text)
        run(for: 0.1)
        XCTAssertEqual(a.sends + b.sends, 0)
        XCTAssertEqual(b.writes, [])
    }

    /// NR14: the focus goes to another field before the answer: the reading is written nowhere, whether or not the host
    /// reported the move, also while the new field has no identifier yet.
    func testNR14NoReadingIsWrittenAfterTheFieldChanged() throws {
        _ = try requireBundledKey2TextV4()
        for (name, reported, leaves) in [("not reported", false, false), ("reported", true, false), ("on its way", false, true)] {
            let a = FakeHostField("甲欄"), b = FakeHostField("乙欄"), model = try show(in: a)
            _ = try tapReading(model, at: 1)
            let writes = a.writes.count
            if leaves { a.id = nil } else { vc.hostProxyForTesting = b }
            if reported { model.hostChanged() }
            run(for: PickerGate.readingTimeout + 0.3)
            XCTAssertEqual(b.writes, [], name)
            XCTAssertEqual(a.writes.count, writes, name)
            XCTAssertEqual(a.sends + b.sends, 0, name)
        }
    }

    /// NR14: the draft began in a field without an identifier, and the host shows another field that looks the same: the
    /// model's answer or the end of the wait writes nothing, sends nothing and leaves the draft as it was. A tap on a
    /// listed character is still up to the user. In a field that kept its identifier the same steps write the reading.
    func testNR14AReadingNeedsTheIdentifierOfTheFirstKey() throws {
        _ = try requireBundledKey2TextV4()
        let cases: [(String, () -> FakeHostField, (() -> FakeHostField)?)] = [
            ("none, then an empty field with one", { FakeHostField(id: nil) }, { FakeHostField() }),
            ("none in both, the same text before", { FakeHostField("前文", id: nil) }, { FakeHostField("前文", id: nil) }),
            ("none, the same field", { FakeHostField("前文", id: nil) }, nil),
            ("the same field with one", { FakeHostField("前文") }, nil),
        ]
        for (name, first, next) in cases {
            for byModel in [true, false] {
                let what = "\(name), by the model \(byModel)"
                let a = first(), b = next?(), model = try show(in: a), knows = a.id != nil
                var reply: (@MainActor (Key2TextNextCharacters?) -> Void)?
                model.inlineDraft.askNext = { reply = $1 }
                let reading = try tapReading(model, at: 1)
                XCTAssertNotNil(reply, what)
                let aWrites = a.writes, revision = model.bridge?.session.draftRevision
                if let b { vc.hostProxyForTesting = b }
                let likely = try XCTUnwrap(reading.characters.last)
                if byModel { reply?(Key2TextNextCharacters(logProbabilities: [-0.1], ids: [likely: 0])) }
                run(for: PickerGate.readingTimeout + 0.3)
                XCTAssertEqual(a.sends + (b?.sends ?? 0), 0, what)
                XCTAssertEqual(b?.writes ?? [], [], what)
                if knows {
                    // The model may decode the text to the right again by now (LK7).
                    XCTAssertTrue(marked(model).hasPrefix("下\(byModel ? likely : reading.characters[0])"), "\(what): \(marked(model))")
                    XCTAssertEqual(model.bridge?.session.buffer, "vu84\(reading.keys)56ru, fm4ck4d8 zo ", what)
                } else {
                    XCTAssertEqual(a.writes, aWrites, what)
                    XCTAssertEqual(model.bridge?.session.draftRevision, revision, what)
                    XCTAssertEqual(marked(model), Self.sentence, what)
                    XCTAssertEqual(model.inlineDraft.selectedReadingKeys, reading.keys, what)
                    XCTAssertTrue(model.inlineDraft.grid.contains { $0.text == String(likely) }, what)
                }
            }
        }
    }

    /// NR14: the field of the draft becomes a password field and the host has not told the keyboard yet: the answer or the
    /// end of the wait writes nothing and ends the draft, also when it came under a finger and the field changed before the
    /// finger left.
    func testNR14NoReadingIsWrittenIntoASecureFieldNotYetReported() throws {
        _ = try requireBundledKey2TextV4()
        for byModel in [true, false] {
            for held in [true, false] {
                let what = "by the model \(byModel), held \(held)"
                let field = FakeHostField(), model = try show(in: field)
                var reply: (@MainActor (Key2TextNextCharacters?) -> Void)?
                model.inlineDraft.askNext = { reply = $1 }
                let reading = try tapReading(model, at: 1), likely = try XCTUnwrap(reading.characters.last)
                let writes = field.writes
                func result() {
                    if byModel { reply?(Key2TextNextCharacters(logProbabilities: [-0.1], ids: [likely: 0])) }
                    run(for: PickerGate.readingTimeout + 0.3)
                }
                if held {
                    model.inlineDraft.cellPressChanged(true)
                    result()
                }
                model.secureInputOverrideForTesting = true
                XCTAssertFalse(model.isSecureInput, "\(what): not told yet")
                if held {
                    model.inlineDraft.cellPressChanged(false)
                    run(for: 0.2)
                } else {
                    result()
                }
                for told in [false, true] {
                    if told { model.hostChanged() }
                    XCTAssertEqual(field.writes, writes, "\(what), told \(told)")
                    XCTAssertEqual(field.sends, 0, "\(what), told \(told)")
                    XCTAssertTrue(model.isSecureInput, "\(what), told \(told)")
                    XCTAssertEqual(model.bridge?.session.buffer, "", "\(what), told \(told)")
                    XCTAssertFalse(model.inlineDraft.isPicking, "\(what), told \(told)")
                }
            }
        }
    }

    private enum Act: CaseIterable { case releaseThenTap, tapThenRelease, refusedThenTap, undo, delete, enter, confirm }

    /// NR14, CX3: the host itself says that the field of the draft is a password field, and has not told the keyboard: no
    /// way to change or to send the draft writes any of it, in the middle and at the end, with the trial on or off. The
    /// keyboard goes into Secure Input at once, the report after it changes nothing, and a key typed there goes in as it is.
    func testNR14NothingOfTheDraftGoesIntoAFieldThatBecameSecure() throws {
        _ = try requireBundledKey2TextV4()
        for trial in [true, false] {
            for isLast in [true, false] {
                for act in Act.allCases {
                    let what = "trial \(trial), last \(isLast), \(act)"
                    let field = FakeHostField(), model = try show(in: field, trial: trial), draft = model.inlineDraft
                    var reply: (@MainActor (Key2TextNextCharacters?) -> Void)?
                    draft.askNext = { reply = $1 }
                    // A reading first: there is something to undo, and an ordinary field takes it.
                    draft.openGridForTesting(isLast ? draft.tokens.count - 1 : 1)
                    draft.pickReading(try XCTUnwrap(draft.readings.last), epoch: draft.gridEpoch)
                    reply?(nil)
                    KeyboardModel.key2TextEngine.cancelPending()
                    XCTAssertNotEqual(marked(model), Self.sentence, what)
                    XCTAssertTrue(draft.canUndo && draft.isPicking, what)
                    if [.releaseThenTap, .tapThenRelease, .refusedThenTap].contains(act) {
                        draft.pickReading(try XCTUnwrap(draft.readings.last { $0.keys != draft.selectedReadingKeys }), epoch: draft.gridEpoch)
                    }
                    let cell = try XCTUnwrap(draft.grid.dropFirst().first), item = PickerGate.Item.cell(cell.index), epoch = draft.gridEpoch
                    if act == .releaseThenTap || act == .tapThenRelease {
                        draft.cellPressChanged(true, on: item, epoch: epoch)
                        reply?(nil)
                    }
                    let offered = model.candidates.first ?? marked(model), writes = field.writes
                    model.secureInputOverrideForTesting = nil  // from here on the host field itself is asked
                    field.isSecureTextEntry = true
                    XCTAssertFalse(model.isSecureInput, "\(what): not told yet")
                    switch act {
                    case .releaseThenTap:
                        draft.cellPressChanged(false, on: item, epoch: epoch)
                        draft.pick(cell.text, on: item, epoch: epoch)
                    case .tapThenRelease:
                        draft.pick(cell.text, on: item, epoch: epoch)
                        draft.cellPressChanged(false, on: item, epoch: epoch)
                    case .refusedThenTap:
                        reply?(nil)
                        draft.pick(cell.text, on: item, epoch: epoch)
                    case .undo: draft.undo()
                    case .delete: draft.deleteSelected()
                    case .enter: model.press(.enter)
                    case .confirm: model.tapCandidate(snapshotIndex: 0, text: offered)
                    }
                    run(for: 0.2)
                    // Enter is a key of its own in that field; the sentence does not go with it.
                    let typed = act == .enter ? ["\n"] : []
                    for told in [false, true] {
                        if told { model.hostChanged() }
                        XCTAssertEqual(field.writes, writes + typed, "\(what), told \(told)")
                        XCTAssertEqual(field.sends, typed.count, "\(what), told \(told)")
                        XCTAssertTrue(model.isSecureInput, "\(what), told \(told)")
                        XCTAssertEqual(model.bridge?.session.buffer, "", "\(what), told \(told)")
                        XCTAssertTrue(model.touchBufferForTesting.isEmpty, "\(what), told \(told)")
                        XCTAssertFalse(draft.isPicking || draft.canUndo, "\(what), told \(told)")
                        XCTAssertEqual(model.activePage, .english, "\(what), told \(told)")
                    }
                    model.typeEnglishCharacter("a")
                    XCTAssertEqual(field.writes, writes + typed + ["a"], what)
                    XCTAssertEqual(field.sends, typed.count + 1, what)
                    field.isSecureTextEntry = false
                    model.hostChanged()
                    XCTAssertFalse(model.isSecureInput, what)
                    XCTAssertEqual(model.activePage, .zhuyin, what)
                }
            }
        }
    }

    /// NR14: a field that never tells an identifier: the reading only lists its characters; one picked by hand, the undo,
    /// another one picked and Enter work, and the sentence is sent once. The text to the right is not decoded again (LK7).
    func testNR14AFieldWithoutAnIdentifierWorksByHand() throws {
        _ = try requireBundledKey2TextV4()
        for trial in [true, false] {
            let what = "trial \(trial)", field = FakeHostField("前文", id: nil), model = try show(in: field, trial: trial)
            func pick(_ order: Int) throws -> String {
                let reading = try tapReading(model, at: 1)
                run(for: PickerGate.readingTimeout + 0.3)
                XCTAssertEqual(marked(model), Self.sentence, "\(what): nothing is written by itself")
                let text = String(try XCTUnwrap(reading.characters.dropFirst(order).first))
                let cell = try XCTUnwrap(model.inlineDraft.grid.first { $0.text == text }, what)
                model.inlineDraft.pick(text, on: .cell(cell.index), epoch: model.inlineDraft.gridEpoch)
                try wait("the end of the recompute") { model.recomputeForTesting == nil }
                XCTAssertEqual(marked(model), "下\(text)直接去喝咖啡", what)
                XCTAssertEqual(model.bridge?.session.buffer, "vu84\(reading.keys)56ru, fm4ck4d8 zo ", what)
                XCTAssertEqual(field.sends, 0, what)
                return text
            }
            let first = try pick(0)
            model.inlineDraft.undo()
            XCTAssertEqual(marked(model), Self.sentence, what)
            XCTAssertEqual(model.bridge?.session.buffer, Self.keys, what)
            let second = try pick(1)
            XCTAssertNotEqual(first, second)
            model.press(.enter)
            XCTAssertEqual(field.sends, 1, what)
            XCTAssertEqual(field.text, "前文下\(second)直接去喝咖啡", what)
            XCTAssertEqual(model.bridge?.session.buffer, "", what)
            XCTAssertFalse(model.isSecureInput, what)
        }
    }

    /// NR14: the hosts tell neither an identifier nor text, and the move was not reported: the reading is written nowhere.
    func testNR14NoReadingIsWrittenWhenTheHostTellsNothing() throws {
        _ = try requireBundledKey2TextV4()
        let a = FakeHostField(id: nil), b = FakeHostField(id: nil), model = try show(in: a)
        _ = try tapReading(model, at: 1)
        let writes = a.writes.count
        vc.hostProxyForTesting = b
        run(for: PickerGate.readingTimeout + 0.3)
        XCTAssertEqual(b.writes, [])
        XCTAssertEqual(a.writes.count, writes)
        XCTAssertEqual(a.sends + b.sends, 0)
    }

    /// NR14, trial off: a reading, a character, more keys, then Enter: sent once, with the picks.
    func testNR14TrialOffTypingOnSendsOnce() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(), model = try show(in: field, trial: false)
        let reading = try tapReading(model, at: 1)
        let expected = "下" + String(try XCTUnwrap(reading.characters.first)) + "直接去喝咖啡"
        try wait("the reading") { marked(model) == expected }
        model.inlineDraft.pick(try XCTUnwrap(model.inlineDraft.grid.first).text)
        XCTAssertFalse(model.inlineDraft.isPicking)
        for ch in "ji3" { model.press(.char(ch)) }
        XCTAssertEqual(field.sends, 0)
        try wait("the rest") { marked(model).count > expected.count && model.bridge?.session.hasGeneratedForCurrentBuffer == true }
        run(for: 0.5)
        XCTAssertTrue(marked(model).hasPrefix(expected), marked(model))
        let shown = marked(model)
        model.press(.enter)
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(field.text, shown)
    }

    /// NR7: the touches follow the keys of a picked reading; the undo brings every one back.
    func testNR7TheTouchesFollowTheReadingAndTheUndo() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(in: FakeHostField())
        let before = model.touchBufferForTesting
        XCTAssertEqual(before.keys, Self.keys)
        let reading = try tapReading(model, at: 1)
        try wait("the reading") { marked(model) != Self.sentence }
        let buffer = try XCTUnwrap(model.bridge?.session.buffer), after = model.touchBufferForTesting
        XCTAssertEqual(buffer, "vu84\(reading.keys)56ru, fm4ck4d8 zo ")
        XCTAssertEqual(after.keys, buffer)
        XCTAssertEqual(Array(after.softKeys.prefix(4)), Array(before.softKeys.prefix(4)))
        XCTAssertEqual(Array(after.softKeys.suffix(18)), Array(before.softKeys.suffix(18)))
        model.inlineDraft.undo()
        XCTAssertEqual(marked(model), Self.sentence)
        XCTAssertEqual(model.bridge?.session.buffer, Self.keys)
        XCTAssertEqual(model.touchBufferForTesting.softKeys, before.softKeys)
    }

    /// Spec 069 SH17: a reading taken back with 「刪除」 of the picker or with Backspace: the keys and every touch are those
    /// from before it, so the next decode reads them.
    func testSH17SteppingBackBringsTheTouchesBack() throws {
        _ = try requireBundledKey2TextV4()
        for byKeyboard in [false, true] {
            let what = "Backspace \(byKeyboard)", field = FakeHostField(), model = try show(in: field)
            let before = model.touchBufferForTesting
            _ = try tapReading(model, at: 1)
            try wait("the reading") { marked(model) != Self.sentence }
            XCTAssertNotEqual(model.touchBufferForTesting.softKeys, before.softKeys, what)
            if byKeyboard {
                model.inlineDraft.showSentenceCandidates()
                model.press(.backspace)
            } else {
                model.inlineDraft.deleteSelected()
                XCTAssertEqual(model.inlineDraft.selectedGrain?.text, "92")
            }
            XCTAssertEqual(marked(model), Self.sentence, what)
            XCTAssertEqual(model.bridge?.session.buffer, Self.keys, what)
            XCTAssertEqual(model.touchBufferForTesting.keys, Self.keys, what)
            XCTAssertEqual(model.touchBufferForTesting.softKeys, before.softKeys, what)
            XCTAssertEqual(field.sends, 0, what)
        }
    }

    /// NR7: the memory warning stops the model, not the touches: a reading picked after it keeps those of the other keys,
    /// and the undo brings every one back. Also when the warning comes between two readings.
    func testNR7TheTouchesOutliveAMemoryWarning() throws {
        _ = try requireBundledKey2TextV4()
        for picksBefore in [false, true] {
            let model = try show(in: FakeHostField())
            if picksBefore {
                let first = try tapReading(model, at: 1)
                try wait("the first reading") { model.bridge?.session.buffer == "vu84\(first.keys)56ru, fm4ck4d8 zo " }
                model.inlineDraft.collapse()
            }
            let text = marked(model), buffer = model.bridge?.session.buffer, before = model.touchBufferForTesting
            model.handleMemoryWarning()
            XCTAssertFalse(model.isSoftKeyMixActive)
            model.inlineDraft.openGridForTesting(1)
            let reading = try XCTUnwrap(model.inlineDraft.readings.last { $0.keys != model.inlineDraft.selectedReadingKeys })
            model.inlineDraft.pickReading(reading)
            try wait("the reading") { marked(model) != text }
            let after = model.touchBufferForTesting
            XCTAssertEqual(after.keys, "vu84\(reading.keys)56ru, fm4ck4d8 zo ")
            XCTAssertEqual(Array(after.softKeys.prefix(4)), Array(before.softKeys.prefix(4)))
            XCTAssertEqual(Array(after.softKeys.suffix(18)), Array(before.softKeys.suffix(18)))
            XCTAssertTrue(after.softKeys.suffix(18).contains { $0.keys.count > 1 })
            model.inlineDraft.undo()
            XCTAssertEqual(marked(model), text)
            XCTAssertEqual(model.bridge?.session.buffer, buffer)
            XCTAssertEqual(model.touchBufferForTesting.softKeys, before.softKeys)
        }
    }

    /// NR14: with the real model, which stays loaded: a reading whose likely character here is not its most frequent one.
    /// The model's character is written with the keys of the reading, and one undo brings all of it back. Skipped without
    /// a bundled model: then the model was not tested.
    func testNR14TheModelPicksTheCharacterOfAReading() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(), model = try show(in: field, slips: true), session = try XCTUnwrap(model.bridge?.session)
        let before = model.touchBufferForTesting
        model.inlineDraft.openGridForTesting(1)
        let epoch = model.inlineDraft.gridEpoch
        try wait("the model's readings") { model.inlineDraft.gridEpoch != epoch }
        let target = try XCTUnwrap(session.inlineDraft()?.target(at: 1))
        let request = try XCTUnwrap(session.nearReadingRequest(for: target, touches: before.softKeys))
        let reading = try XCTUnwrap(model.inlineDraft.readings.first { $0.zhuyin == Self.modelReading }, "\(model.inlineDraft.readings.map(\.zhuyin))")
        // Asked once before the tap: it is the expected answer, and the second one comes well within the wait.
        let input = try XCTUnwrap(request.model(with: reading)), answer = Answer()
        KeyboardModel.key2TextEngine.nextCharactersAsync(keys: input.keys, softKeys: input.softKeys, prefix: input.prefix, isSecureInput: false) { next in
            MainActor.assumeIsolated { answer.next = .some(next) }
        }
        try wait("the model's characters") { answer.next != nil }
        let next = try XCTUnwrap(answer.next ?? nil, "the model gave no answer")
        let likely = try XCTUnwrap(NearReadingRanker.characters(of: reading, next: next).first).text, frequent = String(reading.characters[0])
        XCTAssertNotEqual(likely, frequent, "this reading cannot tell the model from the end of the wait")

        model.inlineDraft.pickReading(reading, epoch: model.inlineDraft.gridEpoch)
        try wait("the reading") { session.buffer != Self.keys }
        // The text to the right may be decoded again by now (LK7).
        XCTAssertTrue(marked(model).hasPrefix("下\(likely)"), "\(marked(model)), not \(frequent)")
        XCTAssertEqual(session.buffer, "vu84\(reading.keys)56ru, fm4ck4d8 zo ")
        XCTAssertEqual(model.touchBufferForTesting.keys, session.buffer)
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.selectedReadingKeys, reading.keys)
        XCTAssertEqual(field.sends, 0)
        model.inlineDraft.undo()
        XCTAssertEqual(marked(model), Self.sentence)
        XCTAssertEqual(session.buffer, Self.keys)
        XCTAssertEqual(model.touchBufferForTesting.softKeys, before.softKeys)
        XCTAssertFalse(model.inlineDraft.canUndo, "one step")
    }

    @MainActor private final class Answer { var next: Key2TextNextCharacters?? }

    /// NR13: with the real model 班 is one of the first cells of 92, and 「92」 the first.
    func testNR13TheModelOffersTheCharacter() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(in: FakeHostField(), slips: true)
        model.inlineDraft.openGridForTesting(1)
        let epoch = model.inlineDraft.gridEpoch
        XCTAssertEqual(characters(model).first, "92")
        let phrases = model.inlineDraft.picker.cells.filter(\.isPhrase)
        XCTAssertTrue(phrases.contains(where: \.isShown), "a phrase stands before 「92」")
        try wait("the model") { model.inlineDraft.gridEpoch != epoch }
        XCTAssertEqual(characters(model).first, "92")
        XCTAssertTrue(characters(model).prefix(6).contains("班"), "\(characters(model).prefix(8))")
        XCTAssertEqual(model.inlineDraft.picker.cells.filter(\.isPhrase), phrases, "the model orders the characters only")
        XCTAssertTrue(model.inlineDraft.readings.contains { $0.zhuyin == "ㄅㄢ" })
    }

    /// NR16: the table of readings is built when a grid opens, a memory warning frees it, and the next grid works
    /// without the model.
    func testNR16AMemoryWarningFreesTheTable() throws {
        _ = try requireBundledKey2TextV4()
        KeyboardModel.releaseMemoryWarningCaches()
        XCTAssertFalse(KeyboardModel.hasNearRankerForTesting)
        let model = try show(in: FakeHostField())
        XCTAssertFalse(KeyboardModel.hasNearRankerForTesting, "typing does not need it")
        model.inlineDraft.openGridForTesting(1)
        XCTAssertTrue(KeyboardModel.hasNearRankerForTesting)
        model.inlineDraft.collapse()
        model.handleMemoryWarning()
        XCTAssertFalse(KeyboardModel.hasNearRankerForTesting)
        model.inlineDraft.openGridForTesting(1)
        XCTAssertEqual(characters(model).first, "92")
        XCTAssertEqual(model.inlineDraft.readings.count, 5, "by touch alone")
    }

    /// NR16: the warning comes while the grid is open and a reading was just written: the end of its wait does not
    /// build the table again.
    func testNR16AnOldWaitDoesNotBuildTheTable() throws {
        _ = try requireBundledKey2TextV4()
        let model = try show(in: FakeHostField())
        model.inlineDraft.askNext = { $1(nil) }
        model.inlineDraft.openGridForTesting(1)
        model.inlineDraft.pickReading(try XCTUnwrap(model.inlineDraft.readings.last))
        XCTAssertNotEqual(marked(model), Self.sentence, "written at once")
        KeyboardModel.releaseMemoryWarningCaches()
        XCTAssertTrue(model.inlineDraft.isPicking)
        run(for: PickerGate.readingTimeout + 0.3)
        XCTAssertFalse(KeyboardModel.hasNearRankerForTesting)
    }
}
