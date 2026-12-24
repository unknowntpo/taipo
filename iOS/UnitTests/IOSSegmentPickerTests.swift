import Foundation
import TaipoCore
@testable import TaipoIME
import TaipoIOSShared
@testable import TaipoKey2Text
import UIKit
import XCTest

/// Spec 069 on iOS without a keyboard: the picker `⌄` opens with 「分段上字」 on, through the coordinator of the rail.
@MainActor
final class IOSSegmentPickerRailTests: XCTestCase {
    private final class RecordingTarget: TextTarget {
        var text = "", marked = "", sends = 0
        func insert(_ string: String) { marked = ""; text += string; sends += 1 }
        func setMarked(_ string: String) { marked = string }
        func unmark() { text += marked; marked = ""; sends += 1 }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    @MainActor private final class Rail {
        let coordinator = InlineDraftCoordinator { _, _ in }
        let bridge: KeyboardBridge
        let target = RecordingTarget()
        var finished = 0, isOn = true
        /// The buffer before each step back, as the keyboard is told.
        var steppedBack: [String] = []
        var session: CompositionSession { bridge.session }
        var cells: [String] { coordinator.grid.map(\.text) }
        var open: String? { coordinator.selectedGrain?.text }
        var chosen: String { coordinator.picker.header.filter(\.isChosen).map(\.text).joined() }
        init(session: CompositionSession) { bridge = KeyboardBridge(session: session, target: target) }
    }

    private static let lexicon = Result { try Lexicon.bundled() }
    /// 「之前的東西在那沒有上線」
    nonisolated private static let keys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04"
    nonisolated private static let sentence = "之前的東西在那沒有上線", other = "之前的東西在那沒有上限"

    private func makeRail(_ keys: String = keys, _ sentences: [String] = [sentence, other], trial: Bool = true) throws -> Rail {
        let decoder = try Decoder(lexicon: Self.lexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-069-ios-\(UUID().uuidString)/user.json"))
        let rail = Rail(session: CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                                    keepPunctuationInComposition: { true }))
        rail.isOn = trial
        for ch in keys { rail.bridge.press(ch == " " ? .space : .char(ch)) }
        _ = rail.bridge.insertGenerated(sentences, ifBuffer: rail.session.key2TextInput)
        XCTAssertEqual(rail.session.markedText, sentences[0])
        let coordinator = rail.coordinator
        coordinator.attach(bridge: rail.bridge, lexicon: decoder)
        coordinator.keepsPickerOpen = { [unowned rail] in rail.isOn }
        coordinator.onPickedLast = { [unowned rail] in
            rail.finished += 1
            rail.bridge.press(.enter)
            rail.coordinator.sync()
        }
        coordinator.onSteppedBack = { [unowned rail] in rail.steppedBack.append($0) }
        coordinator.afterWrite = { [unowned rail] in
            rail.bridge.syncMarkedText()
            rail.coordinator.sync()
        }
        coordinator.sync()
        return rail
    }

    /// SH1, SH2, SH3: `⌄` opens the first character with its phrases; a tap on the top goes anywhere, changes nothing
    /// and does not close the open character.
    func testSH1PhrasesAndJumps() throws {
        let rail = try makeRail(), coordinator = rail.coordinator, revision = rail.session.draftRevision
        coordinator.expand()
        XCTAssertEqual(rail.open, "之")
        XCTAssertEqual(Array(rail.cells.prefix(4)), ["之前的東西在", "之前的東西", "之前的", "之"])
        XCTAssertEqual(coordinator.picker.header.map(\.text).joined(), Self.sentence)
        coordinator.tapGrain(10)
        XCTAssertEqual(rail.open, "線")
        XCTAssertEqual(rail.cells.first, "線", "the character on screen is offered too")
        XCTAssertTrue(rail.cells.contains("限"))
        coordinator.tapGrain(10)
        XCTAssertTrue(coordinator.isPicking, "a second tap does not close it")
        coordinator.tapGrain(3)
        XCTAssertEqual(rail.open, "東")
        XCTAssertEqual(rail.session.draftRevision, revision)
        XCTAssertEqual(rail.chosen, "")
    }

    /// SH2: 「taipo」 becomes 台北 while a finger is on a character further right: lifting it opens nothing, because that
    /// place is another character now. A character that is still at its place opens.
    func testSH2AHeldCharacterNeverOpensAnother() throws {
        let rail = try makeRail("taipo u vu84", ["taipo 一下"]), coordinator = rail.coordinator
        coordinator.expand()
        let before = coordinator.tokens
        XCTAssertEqual(before.map(\.text), ["taipo", "一", "下"])
        let session = rail.session, target = try XCTUnwrap(session.inlineDraft()?.target(at: 0))
        guard case .applied = session.applyInlineEdit(target, .replace("台北"), staysWhole: true) else { return XCTFail("台北") }
        coordinator.afterWrite()
        coordinator.openGridForTesting(0)
        XCTAssertEqual(coordinator.tokens.map(\.text), ["台", "北", "一", "下"])
        for index in [1, 2] {
            coordinator.tapGrain(index, of: before)
            XCTAssertEqual(coordinator.selectedIndex, 0, "\(index)")
        }
        // 之 becomes 知 under a finger on 東: 東 is where it was.
        let same = try makeRail(), list = same.coordinator
        list.expand()
        let tokens = list.tokens
        list.pick("知")
        list.tapGrain(3, of: tokens)
        XCTAssertEqual(same.open, "東")
        list.tapGrain(0, of: tokens)
        XCTAssertEqual(same.open, "東", "之 is 知 now")
    }

    /// SH5, SH7: phrase by phrase to the end: the host sees the whole sentence all the time and gets it once.
    func testSH5PhraseByPhraseSendsOnce() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        for (phrase, next) in [("之前的東西", "在"), ("在那", "沒"), ("沒有", "上")] {
            coordinator.pick(phrase, epoch: coordinator.gridEpoch)
            XCTAssertEqual(rail.open, next, phrase)
            XCTAssertEqual(rail.target.marked, Self.sentence)
            XCTAssertEqual(rail.target.sends, 0)
        }
        XCTAssertEqual(rail.chosen, "之前的東西在那沒有")
        coordinator.pick("上限", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.finished, 1)
        XCTAssertEqual(rail.target.text, Self.other)
        XCTAssertEqual(rail.target.sends, 1)
        XCTAssertFalse(coordinator.isPicking)
        XCTAssertTrue(coordinator.picker.header.isEmpty && coordinator.grid.isEmpty, "nothing of the draft stays")
    }

    /// SH5: after a jump back the picker goes to the next place nobody picked, not to the next character.
    func testSH5AJumpBackGoesOnWhereItWas() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        for phrase in ["之前的", "東西", "在那"] { coordinator.pick(phrase) }
        XCTAssertEqual(rail.open, "沒")
        coordinator.tapGrain(0)
        coordinator.pick("知")
        XCTAssertEqual(rail.target.marked, "知前的東西在那沒有上線")
        XCTAssertEqual(rail.open, "沒")
        // The end of the sentence sends it, also with a part before it that nobody picked.
        coordinator.tapGrain(9)
        coordinator.pick("上線")
        XCTAssertEqual(rail.finished, 1)
    }

    /// SH5, CX3: the field may not take the sentence: the phrase that ends it changes nothing.
    func testSH5APhraseThatEndsTheSentenceAsksFirst() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        var asked = 0
        coordinator.maySendPick = { asked += 1; return false }
        coordinator.expand()
        coordinator.pick("之前的")
        XCTAssertEqual(asked, 0)
        coordinator.tapGrain(9)
        let revision = rail.session.draftRevision
        coordinator.pick("上限")
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(rail.session.draftRevision, revision)
        XCTAssertEqual(rail.target.marked, Self.sentence)
        XCTAssertTrue(coordinator.isPicking)
    }

    /// SH16: 「刪除」 takes the last step back and opens where it began; no key is lost until every step is back.
    func testSH16DeleteStepsBack() throws {
        let rail = try makeRail(), coordinator = rail.coordinator, buffer = rail.session.buffer
        coordinator.expand()
        coordinator.pick("之前的")
        coordinator.pick("東西")
        XCTAssertEqual(rail.open, "在")
        for place in ["東", "之"] {
            coordinator.deleteSelected()
            XCTAssertEqual(rail.open, place)
            XCTAssertEqual(rail.target.marked, Self.sentence)
            XCTAssertEqual(rail.session.buffer, buffer)
        }
        XCTAssertEqual(rail.chosen, "")
        XCTAssertEqual(rail.steppedBack, [buffer, buffer])
        coordinator.deleteSelected()
        XCTAssertEqual(rail.session.buffer, String(buffer.dropLast()), "now the last key")
        XCTAssertEqual(rail.target.sends, 0)
    }

    /// SH16: a jump, then 「刪除」: only the part picked last comes back.
    func testSH16DeleteAfterAJump() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.pick("之前的")
        coordinator.tapGrain(7)
        coordinator.pick("沒有")
        XCTAssertEqual(rail.session.lockedText, "沒有")
        coordinator.deleteSelected()
        XCTAssertEqual(rail.open, "沒")
        XCTAssertEqual(rail.chosen, "之前的")
        XCTAssertEqual(rail.session.lockedText, "之前的")
    }

    /// SH4: pages: every cell once, the ends stop, a tap on a cell of the page before does nothing, and another place
    /// starts on the first page.
    func testSH4Pages() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        XCTAssertGreaterThan(coordinator.picker.pageCount, 1)
        let epoch = coordinator.gridEpoch
        coordinator.turnPage(by: -1)
        XCTAssertEqual(coordinator.gridEpoch, epoch, "the first page: nothing changed")
        var seen: [InlineDraftCoordinator.GridCandidate] = coordinator.rows.flatMap { $0 }
        while coordinator.picker.pageIndex + 1 < coordinator.picker.pageCount {
            coordinator.turnPage(by: 1)
            seen += coordinator.rows.flatMap { $0 }
        }
        XCTAssertEqual(seen, coordinator.grid, "in order, each once, with its own index")
        let revision = rail.session.draftRevision
        coordinator.pick("之前的", epoch: epoch)
        XCTAssertEqual(rail.session.draftRevision, revision, "a cell of an older page")
        coordinator.tapGrain(1)
        XCTAssertEqual(coordinator.picker.pageIndex, 0)
    }

    /// SH4, NR15: a finger on a cell: the page under it stays.
    func testSH4APageDoesNotTurnUnderAFinger() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.cellPressChanged(true, on: .cell(0), epoch: coordinator.gridEpoch)
        coordinator.turnPage(by: 1)
        coordinator.showOnlyCharacters(true)
        XCTAssertEqual(coordinator.picker.pageIndex, 0)
        XCTAssertFalse(coordinator.picker.showsOnlyCharacters)
        coordinator.cellPressChanged(false, on: .cell(0), epoch: coordinator.gridEpoch)
        coordinator.turnPage(by: 1)
        XCTAssertEqual(coordinator.picker.pageIndex, 1)
    }

    /// SH8: 「只看單字」 stays on from place to place, and is off again after the picker closed.
    func testSH8OnlyCharacters() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.showOnlyCharacters(true)
        XCTAssertEqual(rail.cells.first, "之")
        XCTAssertTrue(rail.cells.allSatisfy { $0.count == 1 })
        coordinator.tapGrain(3)
        XCTAssertEqual(rail.cells.first, "東")
        XCTAssertFalse(coordinator.picker.cells.contains(where: \.isPhrase))
        let rawKeys = coordinator.picker.target?.grain.lookupKeys.trimmingCharacters(in: .whitespaces)
        XCTAssertTrue(rail.cells.allSatisfy { $0.count == 1 || $0 == rawKeys }, "\(rail.cells)")
        coordinator.pick("東")
        XCTAssertEqual(rail.open, "西")
        XCTAssertTrue(coordinator.picker.showsOnlyCharacters, "also after a pick")
        coordinator.showSentenceCandidates()
        coordinator.expand()
        XCTAssertFalse(coordinator.picker.showsOnlyCharacters)
    }

    /// SH18, LK7: the right side was decoded again: the open character and its page stay, the top shows the new text.
    func testSH4TheRecomputeKeepsThePage() throws {
        _ = try requireBundledKey2TextV4()
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.pick("之前的東西")
        XCTAssertEqual(rail.open, "在")
        coordinator.showOnlyCharacters(true)
        try XCTSkipUnless(coordinator.picker.pageCount > 1, "one page")
        coordinator.turnPage(by: 1)
        let request = try XCTUnwrap(rail.session.inlineRecomputeRequest)
        XCTAssertTrue(rail.bridge.applyInlineRecompute(["在那沒有上限"], for: request))
        coordinator.followRecompute()
        coordinator.sync()
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(rail.open, "在")
        XCTAssertEqual(coordinator.picker.pageIndex, 1)
        XCTAssertEqual(coordinator.picker.header.map(\.text).joined(), Self.other)
        XCTAssertEqual(rail.chosen, "之前的東西")
        coordinator.turnPage(by: -1)
        coordinator.pick("在", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.open, "那", "the cells are those of the new draft")
    }

    /// SH18: closed after a pick: the rail shows the sentences of the rest, no longer the characters.
    func testSH18TheRailAfterThePickerCloses() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.pick("之前的東西")
        coordinator.showSentenceCandidates()
        let sentences = rail.session.currentDisplayCandidates
        XCTAssertEqual(sentences.first, "在那沒有上線")
        XCTAssertFalse(coordinator.showsGrains(sentenceCandidateCount: sentences.count))
        rail.bridge.tapCandidate(0)
        XCTAssertEqual(rail.target.text, Self.sentence)
        XCTAssertEqual(rail.target.sends, 1)
    }

    /// SH19: the picker opens again where the rail starts: the first character nobody picked, also after a jump.
    func testSH19ItOpensWhereTheRailStarts() throws {
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.pick("之前的東西")
        coordinator.tapGrain(0)
        coordinator.showSentenceCandidates()
        coordinator.expand()
        XCTAssertEqual(rail.open, "在")
        XCTAssertTrue(rail.session.currentDisplayCandidates.first?.hasPrefix("在") == true)
        coordinator.tapGrain(7)
        coordinator.pick("沒有")
        coordinator.showSentenceCandidates()
        coordinator.expand()
        XCTAssertEqual(rail.open, "在", "沒有 further right is picked")
        coordinator.pick("在那")
        XCTAssertEqual(rail.open, "上")
        XCTAssertEqual(rail.target.sends, 0)
    }

    /// TG5, SH9: the trial goes off while the picker is open: a phrase is not written as one character.
    func testSH9TheTrialGoesOffWhileOpen() throws {
        let rail = try makeRail(), coordinator = rail.coordinator, revision = rail.session.draftRevision
        coordinator.expand()
        rail.isOn = false
        coordinator.pick("之前的東西")
        XCTAssertEqual(rail.session.draftRevision, revision)
        XCTAssertFalse(coordinator.isPicking)
        coordinator.expand()
        coordinator.tapGrain(0)
        XCTAssertNil(coordinator.picker.target)
        XCTAssertFalse(rail.cells.contains("之前的"))
    }

    /// SH15: the trial off: the grid of 1.1 (5): characters only, without the one on screen; a pick closes it, and
    /// 「刪除」 deletes the character.
    func testSH15TrialOffIsTheOldGrid() throws {
        let rail = try makeRail(trial: false), coordinator = rail.coordinator
        coordinator.expand()
        XCTAssertFalse(coordinator.isPicking, "the characters first")
        coordinator.tapGrain(10)
        XCTAssertTrue(coordinator.picker.header.isEmpty && coordinator.rows.allSatisfy(\.isEmpty))
        XCTAssertFalse(rail.cells.contains("線"))
        coordinator.pick("限")
        XCTAssertEqual(rail.target.marked, Self.other)
        XCTAssertFalse(coordinator.isPicking)
        XCTAssertEqual(rail.target.sends, 0)
        coordinator.tapGrain(10)
        coordinator.tapGrain(10)
        XCTAssertFalse(coordinator.isPicking, "a second tap closes it")
        coordinator.tapGrain(10)
        coordinator.deleteSelected()
        XCTAssertEqual(rail.target.marked, "之前的東西在那沒有上")
        XCTAssertEqual(rail.steppedBack, [])
    }
}

/// Spec 069 on the views alone: the label, the tag and the top of the picker.
@MainActor
final class IOSSegmentPickerViewTests: XCTestCase {
    private static let colors = DraftRailPalette(colorScheme: .light).grainColors

    private func header(_ texts: [String], width: CGFloat) -> DraftGrainScrollView {
        let view = DraftGrainScrollView()
        view.frame = CGRect(x: 0, y: 0, width: width, height: 40)
        show(texts, open: 0, chosen: [], in: view)
        return view
    }

    private func show(_ texts: [String], open: Int, chosen: Set<Int>, in view: DraftGrainScrollView) {
        let tokens = texts.map { InlineDraftToken(text: $0, separatorAfter: $0.allSatisfy(\.isASCII) ? " " : "",
                                                  isEnglish: $0.allSatisfy(\.isASCII), isEditable: true, isEdited: false) }
        view.update(tokens: tokens, style: .init(selectedIndex: open, savedIndex: nil, spotlight: true, colors: Self.colors, chosen: chosen))
        view.layoutIfNeeded()
    }

    /// SH6, SH14: at rest the open character is whole, the left edge is the start of one, and 「threads」 is whole or
    /// not drawn, on every width.
    func testSH6NoWordIsCut() {
        let texts = ["還", "有", "選", "字", "的", "時", "候", "threads", "視", "野", "一", "膽"]
        for width in [230, 262, 289, 327] as [CGFloat] {
            let view = header(texts, width: width)
            for open in texts.indices {
                show(texts, open: open, chosen: Set(0 ..< open), in: view)
                let what = "\(width), \(open)"
                let shown = CGRect(x: view.contentOffset.x, y: 0, width: width, height: 40)
                XCTAssertTrue(view.grains[open].isDrawn, what)
                XCTAssertTrue(view.grains.contains { abs($0.frame.minX - shown.minX) < 0.5 }, what)
                for grain in view.grains where grain.isDrawn {
                    XCTAssertTrue(shown.insetBy(dx: -0.5, dy: 0).contains(grain.frame), "\(what): \(grain.token.text)")
                }
                if open + 1 < texts.count, open > 0 { XCTAssertTrue(view.grains[open - 1].isDrawn || view.grains[open + 1].isDrawn, what) }
            }
        }
    }

    /// SH20: wider after a turn of the phone: the new room shows what stands before the open character again; back to the
    /// narrow width the open one is whole.
    func testSH20TheTopAfterATurn() {
        let texts = "之前的東西在那沒有上線".map(String.init), view = header(texts, width: 230)
        show(texts, open: 9, chosen: Set(0 ..< 9), in: view)
        XCTAssertFalse(view.grains[0].isDrawn)
        for width in [760, 230] as [CGFloat] {
            view.frame.size.width = width
            view.layoutIfNeeded()
            let shown = CGRect(x: view.contentOffset.x, y: 0, width: width, height: 40)
            XCTAssertTrue(view.grains[9].isDrawn && shown.contains(view.grains[9].frame), "\(width)")
            XCTAssertTrue(view.grains.contains { abs($0.frame.minX - shown.minX) < 0.5 }, "\(width)")
            if width > 700 { XCTAssertTrue(view.grains.allSatisfy(\.isDrawn), "all of it fits") }
        }
    }

    /// SH2: the list on top changes under the finger: the tap says which list it was on, and the new one shows after it.
    func testSH2AHeldCharacterTellsItsList() {
        let view = header(["taipo", "一", "下"], width: 300), old = view.shown
        var taps: [(Int, [InlineDraftToken])] = []
        view.onTap = { taps.append(($0, $1)) }
        let held = view.grains[1]
        view.grainTouchBegan(held)
        show(["台", "北", "一", "下"], open: 0, chosen: [], in: view)
        XCTAssertEqual(view.shown, old, "the list under the finger stays")
        view.grainTouchEnded(held, travel: 0)
        XCTAssertEqual(view.grains.map(\.token.text), ["台", "北", "一", "下"])
        XCTAssertEqual(taps.count, 1)
        XCTAssertEqual(taps.first?.0, 1)
        XCTAssertEqual(taps.first?.1, old)
    }

    /// SH3, SH13: picked, open and left differ by more than the color, and VoiceOver tells them apart.
    func testSH3TheThreeStates() {
        let view = header(["之", "前", "的"], width: 300)
        show(["之", "前", "的"], open: 1, chosen: [0], in: view)
        XCTAssertEqual(view.grains.map(\.accessibilityValue), ["選過", "目前的字", "待選"])
        XCTAssertEqual(view.grains.map(\.isChosenGrain), [true, false, false])
        XCTAssertTrue(view.grains[1].accessibilityTraits.contains(.selected))
        XCTAssertEqual(view.grains.map(\.showsChosenBar), [true, false, false], "a bar, not only a color")
    }

    /// SH15: without the states of the picker the strip is as before: no bar, no value, every character drawn.
    func testSH15TheOldStripIsUnchanged() {
        let view = DraftGrainScrollView()
        view.frame = CGRect(x: 0, y: 0, width: 60, height: 40)
        let tokens = ["之", "前", "的"].map { InlineDraftToken(text: $0, separatorAfter: "", isEnglish: false, isEditable: true, isEdited: false) }
        view.update(tokens: tokens, style: .init(selectedIndex: nil, savedIndex: nil, spotlight: false, colors: Self.colors))
        view.layoutIfNeeded()
        XCTAssertTrue(view.grains.allSatisfy { $0.isDrawn && !$0.showsChosenBar && $0.accessibilityValue == nil })
        XCTAssertEqual(view.contentOffset.x, view.contentSize.width - 60, "the end of the draft")
    }

    /// CR2: a distinct candidate is visible without a tag and VoiceOver reads its action.
    func testCR2AlternateSentenceHasNoTag() throws {
        let rail = RailCandidate.list(sentences: ["限", "線"], shown: "限", prefixes: [], isTrialOn: true)
        let strip = ChipStripScrollView(layout: .row)
        strip.frame = CGRect(x: 0, y: 0, width: 300, height: 40)
        strip.offer(rail.map { ChipItem(text: $0.text, style: .normal, accessibilityID: "candidate-1",
                                       accessibilityLabel: $0.accessibilityLabel) })
        strip.layoutIfNeeded()
        let chip = try XCTUnwrap(strip.chips.first)
        XCTAssertEqual(strip.chips.count, 1)
        XCTAssertFalse(chip.isTagged)
        XCTAssertEqual(chip.drawnText, "線")
        XCTAssertEqual(chip.accessibilityLabel, "送出「線」")
    }

    /// SC19: VoiceOver reports the lock without putting its text in a visible chip.
    func testCR5ConfirmedTextIsAnAccessibilityValue() throws {
        let strip = ChipStripScrollView(layout: .row)
        strip.frame = CGRect(x: 0, y: 0, width: 195, height: 40)
        strip.offer([ChipItem(text: "在那沒有上線", style: .accent, accessibilityID: "currentDraftResult",
                             accessibilityLabel: "確認「在那沒有上線」", accessibilityValue: "已確定到「之前的東西」")])
        strip.layoutSubviews()
        let current = try XCTUnwrap(strip.chips.first)
        XCTAssertEqual(strip.chips.count, 1)
        XCTAssertEqual(current.drawnText, "在那沒有上線")
        XCTAssertEqual(current.accessibilityValue, "已確定到「之前的東西」")
        XCTAssertFalse(current.isTagged)
    }

    /// SH12: the tools of the picker: the key area stays 230 pt, every hit area is large enough, every tool has a label.
    func testSH12TheTools() {
        typealias Tool = InlineHomophoneGridView.Tool
        XCTAssertEqual(InlineHomophoneGridView.toolSize.height * CGFloat(Tool.allCases.count), GboardKeyboardMetrics.keyAreaHeight, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.toolSize.width, 44)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.toolSize.height, 44)
        XCTAssertEqual(Tool.allCases.map(\.label), ["收合選字，保留已改的字", "上一頁", "下一頁", "刪除，退回上一步", "只看單字"])
        XCTAssertEqual(Set(Tool.allCases.map(\.id)).count, 5)
        // Four rows and their gaps fill the height; four columns are left beside the readings and the tools.
        let rows = 4 * InlineHomophoneGridView.pickRowHeight + 5 * InlineHomophoneGridView.cellSpacing
        XCTAssertLessThanOrEqual(rows, GboardKeyboardMetrics.keyAreaHeight)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.pickRowHeight, 44)
        let room = 375 - InlineHomophoneGridView.readingSize.width - InlineHomophoneGridView.toolSize.width
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.pickCellWidth(columns: 1, in: room), 44)
        XCTAssertEqual(InlineHomophoneGridView.pickCellWidth(columns: 4, in: room), room - 2 * InlineHomophoneGridView.cellSpacing, accuracy: 0.01)
    }
}
