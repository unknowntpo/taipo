import Foundation
import SwiftUI
import TaipoCore
@testable import TaipoIME
import TaipoIOSShared
@testable import TaipoKey2Text
import TaipoVoiceIPC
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
                                                    keepPunctuationInComposition: { true }, keepsShownTextWhileEditing: true))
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
        let rail = try makeRail(), coordinator = rail.coordinator
        coordinator.expand()
        coordinator.pick("之")
        XCTAssertEqual(rail.open, "前", "a character with more than one page")
        coordinator.showOnlyCharacters(true)
        XCTAssertGreaterThan(coordinator.picker.pageCount, 1)
        coordinator.turnPage(by: 1)
        let epoch = coordinator.gridEpoch
        let request = try XCTUnwrap(rail.session.inlineRecomputeRequest)
        XCTAssertTrue(rail.bridge.applyInlineRecompute(["前的東西在那沒有上限"], for: request))
        coordinator.followRecompute()
        coordinator.sync()
        XCTAssertTrue(coordinator.isPicking)
        XCTAssertEqual(rail.open, "前")
        XCTAssertEqual(coordinator.picker.pageIndex, 1)
        XCTAssertEqual(coordinator.gridEpoch, epoch, "the same cells: a tap on its way still counts")
        XCTAssertEqual(coordinator.picker.header.map(\.text).joined(), Self.other)
        XCTAssertEqual(rail.chosen, "之")
        coordinator.turnPage(by: -1)
        coordinator.pick("前", epoch: coordinator.gridEpoch)
        XCTAssertEqual(rail.open, "的", "the cells are those of the new draft")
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

    /// SH12: the tools of the picker: the key area stays 230 pt, every hit area is 48 × 46 pt,
    /// the right column has 5 tools in order (previousPage, nextPage, stepBack, onlyCharacters, confirm)
    /// without a duplicate collapse key, and every tool has an action-first VoiceOver label.
    func testSH12TheTools() {
        typealias Tool = InlineHomophoneGridView.Tool
        XCTAssertEqual(Tool.allCases.count, 5)
        XCTAssertEqual(InlineHomophoneGridView.toolSize.width, 48, accuracy: 0.01)
        XCTAssertEqual(InlineHomophoneGridView.toolSize.height, 46, accuracy: 0.01)
        XCTAssertEqual(InlineHomophoneGridView.toolSize.height * CGFloat(Tool.allCases.count), GboardKeyboardMetrics.keyAreaHeight, accuracy: 0.01)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight + GboardKeyboardMetrics.keyAreaHeight, GboardKeyboardMetrics.totalHeight, accuracy: 0.01)
        XCTAssertEqual(GboardKeyboardMetrics.totalHeight, 270, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.toolSize.width, 44)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.toolSize.height, 44)
        XCTAssertEqual(Tool.allCases.map(\.id), ["gridPreviousPage", "gridNextPage", "gridDelete", "gridOnlyCharacters", "gridConfirm"])
        XCTAssertEqual(Tool.allCases.map(\.label), ["上一頁", "下一頁", "刪除，退回上一步", "只看單字", "確認，將整句輸入目前欄位"])
        XCTAssertFalse(Tool.allCases.map(\.id).contains("gridCollapse"), "duplicate collapse key removed from right column")
        XCTAssertEqual(Set(Tool.allCases.map(\.id)).count, 5)
        // Four rows and their gaps fill the height; four columns are left beside the readings and the tools.
        let rows = 4 * InlineHomophoneGridView.pickRowHeight + 5 * InlineHomophoneGridView.cellSpacing
        XCTAssertLessThanOrEqual(rows, GboardKeyboardMetrics.keyAreaHeight)
        XCTAssertEqual(InlineHomophoneGridView.pickRowHeight, 50, accuracy: 0.01)
        let room = 375 - InlineHomophoneGridView.readingSize.width - InlineHomophoneGridView.toolSize.width
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.pickCellWidth(columns: 1, in: room), 44)
        XCTAssertEqual(InlineHomophoneGridView.pickCellWidth(columns: 4, in: room), room - 2 * InlineHomophoneGridView.cellSpacing, accuracy: 0.01)
    }
}

/// Spec 069 SH21: end-to-end tests of the real SwiftUI picker 「確認」 button in `InlineHomophoneGridView`
/// hosted inside `KeyboardView` + `KeyboardModel` + `FakeHostField` (no duplicate test-only closure).
@MainActor
final class IOSPickerConfirmTests: XCTestCase {
    private var window: UIWindow?
    private var vc: KeyboardViewController?
    private var host: UIHostingController<KeyboardView>?
    private let settings = IOSKey2TextSettings()
    private let trials = GboardTrialSettings()
    private var savedK2T: Bool!
    private var savedSeg: Any?
    private var savedAutomation = false

    /// SwiftUI builds its accessibility tree only while an assistive or automation client is on. Without this the
    /// buttons cannot be found, and every test here that taps one fails. Returns what it was before.
    @discardableResult
    private static func setAccessibilityAutomation(_ isOn: Bool) -> Bool {
        let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? ""
        let library = dlopen(root + "/usr/lib/libAccessibility.dylib", RTLD_NOW)
        guard let get = dlsym(library, "_AXSAutomationEnabled"), let set = dlsym(library, "_AXSSetAutomationEnabled") else { return false }
        let before = unsafeBitCast(get, to: (@convention(c) () -> UInt8).self)() != 0
        unsafeBitCast(set, to: (@convention(c) (UInt8) -> Void).self)(isOn ? 1 : 0)
        return before
    }

    override func setUp() async throws {
        savedAutomation = Self.setAccessibilityAutomation(true)
        KeyboardViewController.resetAttachedControllersForTesting()
        savedK2T = settings.key2textEnabled
        savedSeg = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        settings.key2textEnabled = true
        trials.setEnabled(.segmentPrefixCommit, true)
    }

    override func tearDown() async throws {
        tearDownHost()
        Self.setAccessibilityAutomation(savedAutomation)
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.key2textEnabled = savedK2T
        IOSAppGroup.defaults.set(savedSeg, forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
    }

    private func tearDownHost() {
        host?.willMove(toParent: nil)
        host?.view.removeFromSuperview()
        host?.removeFromParent()
        host = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        vc = nil
    }

    /// A draft with the picker open on its first character, without a screen.
    private func openPicker(field: FakeHostField, keys: String, sentences: [String]) -> (KeyboardViewController, KeyboardModel) {
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
        model.switchPage(.zhuyin)
        for ch in keys { model.press(ch == " " ? .space : .char(ch)) }
        KeyboardModel.key2TextEngine.cancelPending()
        if !sentences.isEmpty {
            _ = model.bridge?.insertGenerated(sentences, ifBuffer: model.bridge?.session.key2TextInput ?? "")
        }
        model.update()
        model.inlineDraft.expand()
        if sentences.isEmpty {
            // The sentence is still on its way: `⌄` shows the characters, and a tap on one opens the picker (Spec 062 CX1).
            XCTAssertFalse(model.inlineDraft.isPicking)
            model.inlineDraft.tapGrain(0)
        }
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertNotNil(model.inlineDraft.picker.target)
        vc = controller
        return (controller, model)
    }

    private func makeOpenPicker(
        field: FakeHostField,
        keys: String = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04",
        sentences: [String] = ["之前的東西在那沒有上線", "之前的東西在那沒有上限"]
    ) -> (KeyboardViewController, KeyboardModel, UIHostingController<KeyboardView>) {
        tearDownHost()
        let (controller, model) = openPicker(field: field, keys: keys, sentences: sentences)

        let hosting = UIHostingController(rootView: KeyboardView(model: model, controller: controller,
                                                                 opaqueKeyboardCompatibility: true))
        hosting.safeAreaRegions = []
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 600))
        let root = UIViewController()
        win.rootViewController = root
        root.addChild(hosting)
        hosting.view.frame = CGRect(x: 0, y: 0, width: 402, height: GboardKeyboardMetrics.totalHeight)
        root.view.addSubview(hosting.view)
        hosting.didMove(toParent: root)
        win.isHidden = false
        win.layoutIfNeeded()
        hosting.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        win.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        self.host = hosting
        self.window = win
        return (controller, model, hosting)
    }

    private func accessibilityElement(withIdentifier id: String, in root: Any) -> NSObject? {
        let identifier = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        return accessibilityElement(in: root) { $0.responds(to: identifier) && $0.perform(identifier)?.takeUnretainedValue() as? String == id }
    }

    /// `⌃` of the rail, by what VoiceOver says: the identifier of the rail replaces those of its buttons.
    private func topCollapse(in hosting: UIHostingController<KeyboardView>) -> NSObject? {
        accessibilityElement(in: hosting.view as Any) { $0.accessibilityLabel == InlineDraftAnchorBar.expandKeyLabel(expanded: true) }
    }

    /// The first accessibility node or view of the hosted SwiftUI tree that matches.
    private func accessibilityElement(in root: Any, where matches: (NSObject) -> Bool) -> NSObject? {
        // Holds every node: SwiftUI makes them on demand, and a freed address could come back as another node.
        var visited: [ObjectIdentifier: NSObject] = [:]
        func walk(_ node: Any) -> NSObject? {
            guard let obj = node as? NSObject else { return nil }
            guard visited.updateValue(obj, forKey: ObjectIdentifier(obj)) == nil else { return nil }
            if matches(obj) { return obj }
            if let elements = obj.accessibilityElements {
                for child in elements {
                    if let found = walk(child) { return found }
                }
            }
            let count = obj.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for i in 0 ..< count {
                    if let child = obj.accessibilityElement(at: i), let found = walk(child) { return found }
                }
            }
            if let view = obj as? UIView {
                for sub in view.subviews {
                    if let found = walk(sub) { return found }
                }
            }
            return nil
        }
        return walk(root)
    }

    /// SH21: pressing the real rendered 「確認」 button in a mid-sentence picker commits the whole sentence once,
    /// collapses the picker, sends no newline, and double-tapping sends at most once. Top-right `⌃` still collapses
    /// while keeping edits.
    func testSH21RenderedConfirmButtonCommitsOnceAndTopCollapsePreservesEdits() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        let (_, model, hosting) = makeOpenPicker(field: field)

        // Positive control: top-right `⌃` exists, duplicate right-column `gridCollapse` is gone, `gridConfirm` exists.
        XCTAssertNotNil(topCollapse(in: hosting), "top-right ⌃ collapse button must stay present")
        XCTAssertNil(accessibilityElement(withIdentifier: "gridCollapse", in: hosting.view),
                     "duplicate right-column collapse button must be removed")
        let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view),
                                    "right-column bottom confirm button must exist")
        XCTAssertEqual(confirm.accessibilityLabel, "確認，將整句輸入目前欄位")

        // Edit a middle character, then collapse via top-right ⌃: edits stay and nothing is committed.
        model.inlineDraft.tapGrain(0)
        model.inlineDraft.pick("知")
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertEqual(field.marked, "知前的東西在那沒有上線")
        XCTAssertEqual(field.sends, 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(try XCTUnwrap(topCollapse(in: hosting)).accessibilityActivate(), "top-right ⌃ must activate cleanly")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)
        XCTAssertEqual(field.marked, "知前的東西在那沒有上線")
        XCTAssertEqual(field.sends, 0)

        // Re-open picker at a middle character and activate the real SwiftUI 「確認」 button.
        model.inlineDraft.expand()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(model.inlineDraft.isPicking)
        let confirmAgain = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view))
        XCTAssertTrue(confirmAgain.accessibilityActivate(), "real SwiftUI confirm button must activate")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(field.text, "前文知前的東西在那沒有上線")
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(field.sends, 1)
        XCTAssertFalse(field.writes.contains { $0.contains("\n") }, "must never insert a newline: \(field.writes)")
        XCTAssertEqual(model.bridge?.session.buffer, "")
        XCTAssertFalse(model.inlineDraft.isPicking)
        XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)

        // Second tap / re-activation must never write again or insert a newline.
        _ = confirmAgain.accessibilityActivate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(field.text, "前文知前的東西在那沒有上線")
        XCTAssertFalse(field.writes.contains { $0.contains("\n") })
    }

    /// SH21 and Spec 062 CX3: explicit 「確認」 must work in hosts that never provide a document identifier
    /// (`draftStartDocument == nil`), unlike CX3's automatic end-of-sentence commit.
    func testSH21ConfirmWorksWithoutFirstKeyDocumentIdentifier() throws {
        _ = try requireBundledKey2TextV4()
        let fields: [(String, () -> FakeHostField)] = [
            ("no method", { FakeHostField("前文", id: nil) }),
            ("nil identifier", { NilIdentifierHostField() }),
        ]
        for (name, makeField) in fields {
            let field = makeField()
            let (_, model, hosting) = makeOpenPicker(field: field)
            model.inlineDraft.tapGrain(0)
            model.inlineDraft.pick("知")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view), name)
            XCTAssertTrue(confirm.accessibilityActivate(), name)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(field.sends, 1, name)
            XCTAssertTrue(field.text.hasSuffix("知前的東西在那沒有上線"), "\(name): \(field.text)")
            XCTAssertEqual(field.marked, "", name)
            XCTAssertFalse(model.inlineDraft.isPicking, name)
            XCTAssertFalse(field.writes.contains { $0.contains("\n") }, name)
        }
    }

    /// SH21: password field (unreported) and field switch (reported, unreported, or mid-move)
    /// must reject 「確認」 without writing, sending a newline, or replaying across fields.
    func testSH21ConfirmRejectsPasswordFieldAndFieldSwitchWithoutReplay() throws {
        _ = try requireBundledKey2TextV4()
        // 1. Password field (unreported before tap)
        do {
            let field = FakeHostField("密碼前")
            let (_, model, hosting) = makeOpenPicker(field: field)
            let beforeWrites = field.writes.count
            let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view))
            field.isSecureTextEntry = true
            _ = confirm.accessibilityActivate()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(field.sends, 0)
            XCTAssertEqual(field.writes.count, beforeWrites)
            XCTAssertTrue(model.isSecureInput)
            XCTAssertEqual(model.bridge?.session.buffer, "")
            XCTAssertFalse(model.inlineDraft.isPicking)
        }

        // 2. Unreported field switch (A -> B)
        do {
            let a = FakeHostField("甲欄"), b = FakeHostField("乙欄")
            let (controller, model, hosting) = makeOpenPicker(field: a)
            let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view))
            controller.hostProxyForTesting = b
            _ = confirm.accessibilityActivate()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(a.sends, 0)
            XCTAssertEqual(b.sends, 0)
            XCTAssertEqual(b.writes, [])
            XCTAssertEqual(model.bridge?.session.buffer, "")
            XCTAssertFalse(model.inlineDraft.isPicking)
        }

        // 3. Mid-switch (A loses identifier -> tap confirm -> arrives at B): never queues or replays into B
        do {
            let a = FakeHostField("甲欄"), b = FakeHostField("乙欄")
            let (controller, model, hosting) = makeOpenPicker(field: a)
            let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view))
            a.id = nil
            _ = confirm.accessibilityActivate()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(a.sends, 0)
            controller.hostProxyForTesting = b
            model.hostChanged()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(a.sends, 0)
            XCTAssertEqual(b.sends, 0)
            XCTAssertEqual(b.writes, [])
            XCTAssertFalse(b.writes.contains { $0.contains("\n") })
        }
    }

    /// Spec 065 DF17: the focus leaves the field of the draft at every moment between a tap that sends the sentence and
    /// the write: after the 1st, the 2nd, … time the host told its identifier. Nothing goes into either field. When only
    /// the write itself could see it, the draft is kept too, and one more 「確認」 in its own field sends it once.
    func testDF17ASentenceIsSentOnlyIntoTheFieldOfTheTap() throws {
        _ = try requireBundledKey2TextV4()
        let sentence = "之前的東西在那沒有上線", picked = "之前的東西在那沒有上限"
        let ways: [(name: String, sent: String, open: (KeyboardModel) -> Void, act: (KeyboardModel) -> Void)] = [
            ("確認", sentence, { _ in }, { $0.inlineDraft.confirm() }),
            ("the last character", picked, { $0.inlineDraft.openGridForTesting(10) }, { $0.inlineDraft.pick("限") }),
            ("the draft in the rail", sentence, { $0.inlineDraft.showSentenceCandidates() },
             { $0.tapCurrentDraft(from: $0.currentDraftTapOrigin) }),
        ]
        var moments: [String: Int] = [:]
        for way in ways {
            for change in ["none", "another field", "no identifier"] {
                var last = 1
                var moment = 1
                while moment <= last {
                    let what = "\(way.name), \(change), moment \(moment)"
                    let a = FakeHostField("甲欄"), b = FakeHostField("乙欄"), id = a.id
                    let (controller, model) = openPicker(field: a, keys: "5 fu062k72j/ vu y94s84ao6u.3g;4vu04",
                                                         sentences: [sentence, picked])
                    way.open(model)
                    let keys = model.bridge?.session.buffer, writes = a.writes
                    var told = 0, toldBeforeWrite: Int?
                    // Counted where the field really takes the text: a question after the last check counts too.
                    a.didWrite = { if toldBeforeWrite == nil { toldBeforeWrite = told } }
                    a.didTellIdentifier = {
                        told += 1
                        guard told == moment else { return }
                        if change == "another field" { controller.hostProxyForTesting = b }
                        if change == "no identifier" { a.id = nil }
                    }
                    way.act(model)
                    a.didTellIdentifier = nil
                    if change == "none" {
                        XCTAssertEqual(a.text, "甲欄" + way.sent, what)
                        XCTAssertEqual(a.sends, 1, what)
                        XCTAssertEqual(a.writes.count, writes.count + 1, what)
                        moments[way.name] = try XCTUnwrap(toldBeforeWrite, what)
                        break
                    }
                    // After the last answer comes the write: nothing can see a change there.
                    last = try XCTUnwrap(moments[way.name]) - 1
                    XCTAssertGreaterThan(last, 1, what)
                    XCTAssertEqual(b.writes, [], what)
                    XCTAssertEqual(a.writes, writes, what)
                    XCTAssertEqual(a.sends, 0, what)
                    // Seen earlier, another field ends the draft (Behavior 6): its text stays in the first one.
                    if change == "no identifier" || moment == last {
                        XCTAssertEqual(model.bridge?.session.buffer, keys, "\(what): the draft is kept")
                        controller.hostProxyForTesting = a
                        a.id = id
                        model.hostChanged()
                        if !model.inlineDraft.isPicking { model.inlineDraft.expand() }
                        model.inlineDraft.confirm()
                        XCTAssertEqual(a.sends, 1, what)
                        XCTAssertTrue(["甲欄" + sentence, "甲欄" + way.sent].contains(a.text), "\(what): \(a.text)")
                        if moment == last { XCTAssertEqual(a.text, "甲欄" + way.sent, what) }
                        XCTAssertEqual(b.writes, [], what)
                    }
                    moment += 1
                }
            }
        }
    }

    /// Spec 065 DF16: the picker is open and the identifier of the field is away for longer than the keyboard waits. Neither
    /// 「確認」 nor the last character sends or deletes anything; when the identifier is back, one 「確認」 sends once.
    func testDF16ThePickerKeepsTheSentenceUntilTheIdentifierIsBack() throws {
        _ = try requireBundledKey2TextV4()
        let sentence = "之前的東西在那沒有上線"
        let acts: [(String, (KeyboardModel) -> Void)] = [
            ("確認", { $0.inlineDraft.confirm() }),
            ("the last character", { $0.inlineDraft.openGridForTesting(10); $0.inlineDraft.pick("限") }),
        ]
        for (name, act) in acts {
            let a = FakeHostField("甲欄"), id = a.id
            let (_, model) = openPicker(field: a, keys: "5 fu062k72j/ vu y94s84ao6u.3g;4vu04", sentences: [sentence, "之前的東西在那沒有上限"])
            let keys = model.bridge?.session.buffer
            a.id = nil
            model.hostChanged()
            RunLoop.main.run(until: Date().addingTimeInterval(DraftFocusGate.limit + 0.1))
            if !model.inlineDraft.isPicking { model.inlineDraft.expand() }
            for _ in 0 ..< 2 { act(model) }
            XCTAssertEqual(a.sends, 0, name)
            XCTAssertEqual(model.bridge?.session.buffer, keys, "\(name): the draft is kept")
            a.id = id
            model.hostChanged()
            if !model.inlineDraft.isPicking { model.inlineDraft.expand() }
            model.inlineDraft.confirm()
            XCTAssertEqual(a.sends, 1, name)
            XCTAssertEqual(a.text, "甲欄" + sentence, name)
            XCTAssertEqual(model.bridge?.session.buffer, "", name)
        }
    }

    private func tapConfirm(in hosting: UIHostingController<KeyboardView>, _ what: String = "") throws {
        let confirm = try XCTUnwrap(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view), what)
        XCTAssertTrue(confirm.accessibilityActivate(), what)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// SH21: the last syllable is still Zhuyin: 「確認」 waits for the model as ✓ does, then sends one text without a
    /// line break. When the field changes during that wait, nothing goes into either field.
    func testSH21ConfirmCompletesTheUnconvertedTail() throws {
        _ = try requireBundledKey2TextV4()
        for change in ["same field", "another field", "password field", "no identifier"] {
            let a = FakeHostField("前文"), b = FakeHostField("乙欄")
            let (controller, model, hosting) = makeOpenPicker(field: a, keys: "ji3q/6u.3q", sentences: [])
            let request = try XCTUnwrap(model.bridge?.session.draftCompletionRequest, change)
            XCTAssertFalse(request.prefix.isEmpty, change)
            let writes = a.writes
            var waits = 0
            model.modelWaitEndedForTesting = {
                waits += 1
                switch change {
                case "another field": controller.hostProxyForTesting = b
                case "password field": a.isSecureTextEntry = true
                case "no identifier": a.id = nil
                default: break
                }
            }
            try tapConfirm(in: hosting, change)
            XCTAssertEqual(waits, 1, change)
            if change == "same field" {
                XCTAssertEqual(a.sends, 1)
                XCTAssertEqual(a.writes.count, writes.count + 1)
                XCTAssertTrue(a.text.hasPrefix("前文" + request.prefix), a.text)
                XCTAssertEqual(a.marked, "")
                XCTAssertFalse(model.inlineDraft.isPicking)
            } else {
                XCTAssertEqual(a.sends, 0, change)
                XCTAssertEqual(a.writes, writes, change)
                if change == "no identifier" {
                    controller.hostProxyForTesting = b
                    model.hostChanged()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                }
                XCTAssertEqual(b.writes, [], change)
                XCTAssertFalse(model.isDraftOpen, change)
            }
            XCTAssertFalse((a.writes + b.writes).contains { $0.contains("\n") }, change)
        }
    }

    /// Without a model, and after a memory warning in the middle of a sentence, the keyboard may send the sentence in parts.
    /// Each part is sent once, and an answer for the keys of the whole sentence that comes later writes nothing.
    /// Most tests here put a sentence for the whole keys on the rest of them, so they need the model.
    func testSH21KeysTypedWithoutAModelAreSentOnce() throws {
        let keys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04", sentence = "之前的東西在那沒有上線"
        let trial = GboardTrialFeature.punctuationStays, saved = IOSAppGroup.defaults.object(forKey: trial.defaultsKey)
        defer { IOSAppGroup.defaults.set(saved, forKey: trial.defaultsKey) }
        for stays in [true, false] {
            for warned in [1, 8, 20] {
                let what = "\(trial) \(stays), warned after \(warned) keys"
                trials.setEnabled(trial, stays)
                let field = FakeHostField("前文"), controller = KeyboardViewController()
                controller.hostProxyForTesting = field
                let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
                model.switchPage(.zhuyin)
                for (i, ch) in keys.enumerated() {
                    if i == warned { model.handleMemoryWarning() }
                    model.press(ch == " " ? .space : .char(ch))
                }
                let left = try XCTUnwrap(model.bridge?.session.key2TextInput, what)
                if left != keys {
                    XCTAssertEqual(model.bridge?.insertGenerated([sentence], ifBuffer: keys), false, what)
                }
                model.press(.enter)
                print("[SENT_ONCE] \(what): last keys \(left), sent \(field.sent), text \(field.text)")
                XCTAssertTrue(field.text.hasPrefix("前文之前的東西在那沒有"), "\(what): \(field.text)")
                XCTAssertEqual(field.text.count, ("前文" + sentence).count, "\(what): \(field.text)")
                // The keyboard keeps a draft of its model together while the trial is on; otherwise two parts go before Enter.
                let isWhole = stays && KeyboardModel.key2TextEngine.isModelBundled
                XCTAssertEqual(left == keys, isWhole, what)
                XCTAssertEqual(field.sends, isWhole ? 1 : 3, "\(what): \(field.sent)")
                XCTAssertEqual(field.sent.count, field.sends, what)
                XCTAssertFalse(field.sent.contains(""), "\(what): \(field.sent)")
                XCTAssertEqual("前文" + field.sent.joined(), field.text, "\(what): each part once, in order, nothing else")
                if !isWhole { XCTAssertEqual(field.sent.dropLast().joined(), "之前的東西在那", "\(what): \(field.sent)") }
                // Nothing is left to be sent again, and the late answer still writes nothing.
                let sent = field.sent, writes = field.writes
                XCTAssertEqual(field.marked, "", what)
                XCTAssertEqual(model.bridge?.session.buffer, "", what)
                XCTAssertEqual(model.bridge?.session.markedText, "", what)
                XCTAssertEqual(model.bridge?.insertGenerated([sentence], ifBuffer: keys), false, what)
                XCTAssertEqual(field.sent, sent, what)
                XCTAssertEqual(field.writes, writes, what)
                KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
                KeyboardViewController.resetAttachedControllersForTesting()
            }
        }
    }

    /// SH21 and Spec 068 NR15: nothing is sent while another finger is on a cell.
    func testSH21ConfirmDoesNothingWhileAFingerIsOnACell() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField("前文")
        let (_, model, hosting) = makeOpenPicker(field: field)
        model.inlineDraft.cellPressChanged(true, on: .cell(1), epoch: model.inlineDraft.gridEpoch)
        try tapConfirm(in: hosting)
        XCTAssertEqual(field.sends, 0)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.cellPressChanged(false, on: .cell(1), epoch: model.inlineDraft.gridEpoch)
        try tapConfirm(in: hosting)
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(field.text, "前文之前的東西在那沒有上線")
    }

    /// SH21: what the real button draws, light and dark: ink on blue at least 4.5:1, both characters on one line.
    func testSH21ConfirmAsDrawn() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .dark ? "dark" : "light"
            let (_, _, hosting) = makeOpenPicker(field: FakeHostField("前文"))
            window?.overrideUserInterfaceStyle = style
            hosting.overrideUserInterfaceStyle = style
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window?.layoutIfNeeded()
            let tool = InlineHomophoneGridView.toolSize, scale = 3
            let format = UIGraphicsImageRendererFormat()
            format.scale = CGFloat(scale)
            format.preferredRange = .standard
            let origin = CGPoint(x: hosting.view.bounds.width - tool.width, y: GboardKeyboardMetrics.totalHeight - tool.height)
            let image = try XCTUnwrap(UIGraphicsImageRenderer(size: tool, format: format).image { _ in
                hosting.view.drawHierarchy(in: CGRect(origin: CGPoint(x: -origin.x, y: -origin.y), size: hosting.view.bounds.size),
                                           afterScreenUpdates: true)
            }.cgImage)
            let width = image.width, height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            func color(_ x: Int, _ y: Int) -> WCAGContrast.RGB {
                let i = (y * width + x) * 4
                return .init(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
            }
            let fill = color(6 * scale, height / 2)
            let blue = WCAGContrast.RGB(hex: KeyboardColorTokens.prominentAccent(dark: style == .dark, increasedContrast: false).background)
            for (drawn, wanted) in [(fill.r, blue.r), (fill.g, blue.g), (fill.b, blue.b)] {
                XCTAssertEqual(drawn, wanted, accuracy: 0.02, "\(name): the blue of ✓ in this appearance, not \(fill)")
            }
            var best = 1.0, columns: [Int] = [], lines: [Int] = []
            // Inside the rounded blue plate: only the ink differs from the fill there.
            for y in 10 * scale ..< height - 10 * scale {
                for x in 6 * scale ..< width - 6 * scale {
                    let ratio = WCAGContrast.ratio(color(x, y), fill)
                    best = max(best, ratio)
                    if ratio > 2 { columns.append(x); lines.append(y) }
                }
            }
            XCTAssertGreaterThanOrEqual(best, 4.5, name)
            let inkWidth = try CGFloat(XCTUnwrap(columns.max()) - XCTUnwrap(columns.min())) / CGFloat(scale)
            let inkHeight = try CGFloat(XCTUnwrap(lines.max()) - XCTUnwrap(lines.min())) / CGFloat(scale)
            XCTAssertTrue((23 ... 32).contains(inkWidth), "\(name): two whole characters, \(inkWidth) pt")
            XCTAssertTrue((10 ... 17).contains(inkHeight), "\(name): one line, \(inkHeight) pt")
        }
    }

    /// SH21, SH15: with the trial off the scrolling grid keeps its own bar: collapse and delete, no 「確認」.
    func testSH21NoConfirmWithTheTrialOff() throws {
        let (_, model, hosting) = makeOpenPicker(field: FakeHostField("前文"))
        model.inlineDraft.collapse()
        trials.setEnabled(.segmentPrefixCommit, false)
        model.refreshStatus()
        XCTAssertFalse(model.isTrialEnabled(.segmentPrefixCommit))
        model.inlineDraft.tapGrain(0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertNil(model.inlineDraft.picker.target)
        XCTAssertNotNil(accessibilityElement(withIdentifier: "gridCollapse", in: hosting.view))
        XCTAssertNil(accessibilityElement(withIdentifier: "gridConfirm", in: hosting.view))
    }
}
