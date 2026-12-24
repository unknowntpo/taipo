import CryptoKit
import Foundation
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 057 on iOS: the draft rail coordinator against the bundled lexicon, the 270 pt layout,
/// and the five EXP-TRIAL-1P1 switches.
@MainActor
// Named so XCTest (alphabetical) runs it after the Key2Text engine memory tests, whose absolute
// phys_footprint caps would otherwise include this class's SwiftUI window residue.
final class IOSTrialDraftRailTests: XCTestCase {
    private final class RecordingTarget: TextTarget {
        var text = ""
        var marked = ""
        func insert(_ string: String) { marked = ""; text += string }
        func setMarked(_ string: String) { marked = string }
        func unmark() { text += marked; marked = "" }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    private static let lexicon = Result { try Lexicon.bundled() }

    private func makeRail(_ keys: String, generated: String?) throws
        -> (InlineDraftCoordinator, KeyboardBridge, RecordingTarget, Decoder) {
        let decoder = try Decoder(lexicon: Self.lexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-057-ios-\(UUID().uuidString)/user.json"))
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true })
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        for ch in keys { bridge.press(ch == " " ? .space : .char(ch)) }
        if let generated { _ = bridge.insertGenerated([generated], ifBuffer: session.key2TextInput) }
        let rail = InlineDraftCoordinator()
        rail.attach(bridge: bridge, lexicon: decoder)
        rail.afterWrite = { [weak bridge, weak rail] in
            bridge?.syncMarkedText()
            rail?.sync()
        }
        rail.sync()
        return (rail, bridge, target, decoder)
    }

    /// DR8: the single top rail and the key area add up to one height in every state.
    func testDR8FixedHeightInEveryState() {
        // iOS 27.3 Spotlight on device gives the keyboard only ~270–280 pt at priority 1000.
        XCTAssertLessThanOrEqual(GboardKeyboardMetrics.totalHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.totalHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight, 40)
        XCTAssertEqual(GboardKeyboardMetrics.keyAreaHeight, 230)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight + GboardKeyboardMetrics.keyAreaHeight, 270)
        let gridArea = GboardKeyboardMetrics.keyAreaHeight - InlineHomophoneGridView.barHeight
        XCTAssertEqual(gridArea, 182)
        XCTAssertGreaterThanOrEqual(gridArea, 3 * InlineHomophoneGridView.cellHeight + 2 * 6 + 10,
                                    "3 full rows of the grid stay visible above the icon bar")
    }

    /// DR12: a real keyboard controller in a host container that allows only 270 pt (a required
    /// constraint, like Spotlight's priority-1000 cap): the view is 270 pt and the SwiftUI
    /// content fits inside it, so nothing is clipped or squeezed.
    func testDR12FitsA270PointHostContainer() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        parent.view.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: parent.view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: parent.view.bottomAnchor),
            container.heightAnchor.constraint(equalToConstant: 270),
        ])
        let vc = KeyboardViewController()
        parent.addChild(vc)
        vc.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(vc.view)
        NSLayoutConstraint.activate([
            vc.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            vc.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            vc.view.topAnchor.constraint(equalTo: container.topAnchor),
            vc.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        vc.didMove(toParent: parent)
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertEqual(vc.view.bounds.height, 270, "the keyboard view is exactly the 270 pt container")
        let hosting = try XCTUnwrap(vc.children.compactMap { $0 as? UIHostingController<KeyboardView> }.first,
                                    "the SwiftUI hosting controller")
        let host: UIView = hosting.view
        let model = try XCTUnwrap(vc.modelForLeakTest)
        func fittingHeight() -> CGFloat {
            host.layoutIfNeeded()
            return hosting.sizeThatFits(in: CGSize(width: 390, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let idle = fittingHeight()
        print("[DR12] idle fitting height \(idle) pt, view \(vc.view.bounds.height) pt")
        XCTAssertLessThanOrEqual(idle, 270, "idle content needs \(idle) pt: the rail would be clipped")
        XCTAssertEqual(idle, GboardKeyboardMetrics.totalHeight, accuracy: 0.5)
        XCTAssertEqual(host.frame.height, 270)

        model.toggleEmojiPanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let emoji = fittingHeight()
        print("[DR12] emoji fitting height \(emoji) pt")
        XCTAssertLessThanOrEqual(emoji, 270, "emoji panel content needs \(emoji) pt")
        model.toggleEmojiPanel()
    }

    /// DR9: tap a grain → the full grid (no 24 cap; `u4` lists 100+ homophones) → pick → the
    /// session and the host show the edit, the grid collapses, more keys keep it.
    func testDR9PickAppliesCollapsesAndSurvivesMoreKeys() throws {
        let (rail, bridge, target, _) = try makeRail("rup wu0 u4", generated: "今天意")
        XCTAssertEqual(rail.tokens.map(\.text), ["今", "天", "意"])
        rail.tapGrain(2)
        XCTAssertEqual(rail.mode, .picking)
        XCTAssertGreaterThan(rail.grid.count, 100, "u4 lists every homophone: \(rail.grid.count)")
        XCTAssertTrue(rail.grid.contains { $0.text == "一" } || rail.grid.contains { $0.text == "義" })
        let pick = try XCTUnwrap(rail.grid.first { $0.text == "義" } ?? rail.grid.first).text
        rail.pick(pick)
        XCTAssertEqual(rail.mode, .idle, "a pick collapses back to the keyboard")
        XCTAssertEqual(rail.justSavedIndex, 2)
        XCTAssertEqual(bridge.session.markedText, "今天" + pick)
        XCTAssertEqual(target.marked, "今天" + pick, "the host shows the session's text")
        for ch in "ji3" { bridge.press(.char(ch)) }
        rail.sync()
        XCTAssertTrue(bridge.session.markedText.hasPrefix("今天" + pick), bridge.session.markedText)
        bridge.press(.enter)
        XCTAssertTrue(target.text.hasPrefix("今天" + pick), target.text)
    }

    /// DR10: an English word offers its case variants; a second tap on the grain closes the grid.
    func testDR10EnglishCaseVariantsAndToggle() throws {
        // The rail holds the bridge weakly (the keyboard model owns it); keep it alive here.
        let (rail, bridge, _, _) = try makeRail("rup wu0 u.3meeting", generated: "今天有 meeting")
        defer { withExtendedLifetime(bridge) {} }
        let index = try XCTUnwrap(rail.tokens.firstIndex { $0.text == "meeting" })
        rail.tapGrain(index)
        XCTAssertEqual(Array(rail.grid.map(\.text).prefix(2)), ["Meeting", "MEETING"])
        rail.tapGrain(index)
        XCTAssertEqual(rail.mode, .idle)
    }

    /// DR13: a composition opens on the sentence candidates; 「改字」 shows the grains, 「整句」
    /// goes back with the edit kept, and the next composition starts on the candidates again.
    func testDR13RailOpensOnSentenceCandidatesAndToggles() throws {
        let (rail, bridge, target, _) = try makeRail("rup wu0 u4", generated: "今天意")
        XCTAssertEqual(IOSKey2TextSettings.defaultBeamSize, 2, "the pause decode fills #1 and #2")
        XCTAssertEqual(rail.railView, .sentenceCandidates)
        XCTAssertFalse(rail.canUndo, "no edit yet: the rail hides ↶")
        rail.enterGrainEditing()
        XCTAssertEqual(rail.railView, .grainEditing)
        rail.tapGrain(2)
        let pick = try XCTUnwrap(rail.grid.first { $0.text == "義" } ?? rail.grid.first).text
        rail.pick(pick)
        XCTAssertEqual(rail.railView, .grainEditing, "a pick collapses back to the grains")
        XCTAssertTrue(rail.canUndo)
        rail.showSentenceCandidates()
        XCTAssertEqual(rail.railView, .sentenceCandidates)
        XCTAssertEqual(bridge.session.markedText, "今天" + pick, "switching views keeps the edit")
        // The edit pins the whole draft: no sentence list, so the rail keeps showing the grains
        // (with ✓) instead of an empty candidate row.
        XCTAssertTrue(bridge.session.currentDisplayCandidates.isEmpty)
        XCTAssertTrue(rail.showsGrains(sentenceCandidateCount: bridge.session.currentDisplayCandidates.count))
        // More keys bring a sentence list for the new tail; the sentence row is back.
        for ch in "ji3" { bridge.press(.char(ch)) }
        rail.sync()
        XCTAssertFalse(bridge.session.currentDisplayCandidates.isEmpty)
        XCTAssertFalse(rail.showsGrains(sentenceCandidateCount: bridge.session.currentDisplayCandidates.count))
        bridge.tapCandidate(0)
        rail.sync()
        XCTAssertTrue(target.text.hasPrefix("今天" + pick), "tapping #1 keeps the edit: \(target.text)")
        XCTAssertEqual(rail.railView, .sentenceCandidates, "the next composition starts on the candidates")
        rail.enterGrainEditing()
        XCTAssertEqual(rail.railView, .sentenceCandidates, "no grains: 「改字」 does nothing")
    }

    /// DR15: the pause-time Beam=2 reply puts the model's top 2 first on the sentence row, and a
    /// tap on `#2` commits that whole sentence.
    func testDR15ModelTopTwoLeadTheSentenceRow() throws {
        let (rail, bridge, target, _) = try makeRail("rup wu0 u4", generated: nil)
        XCTAssertTrue(bridge.insertGenerated(["今天意", "今天亦"], ifBuffer: bridge.session.key2TextInput,
                                             ifRevision: bridge.session.draftRevision))
        rail.sync()
        XCTAssertEqual(Array(bridge.session.currentDisplayCandidates.prefix(2)), ["今天意", "今天亦"])
        bridge.tapCandidate(1)
        XCTAssertEqual(target.text, "今天亦")
    }

    /// DR14: a misspelled English grain lists offline `UITextChecker` guesses first, then its case
    /// variants; a Chinese grain never calls the spell checker.
    func testDR14EnglishSpellingGuessesFirstChineseNeverChecks() throws {
        let (rail, bridge, _, decoder) = try makeRail("rup wu0 u.3exmaple", generated: "今天有 exmaple")
        defer { withExtendedLifetime(bridge) {} }
        for word in ["sa", "goid", "exampen", "Exampen", "Exmaple"] {
            let result = EnglishSpellingSuggester.shared.suggestions(for: word)
            print("[DR14] \(word) misspelled=\(result.misspelled) guesses=\(result.guesses)")
            XCTAssertFalse(result.guesses.contains(word))
        }
        let direct = EnglishSpellingSuggester.shared.suggestions(for: "exmaple")
        XCTAssertTrue(direct.misspelled)
        XCTAssertTrue(direct.guesses.contains("example"), "\(direct.guesses)")
        XCTAssertFalse(direct.guesses.contains("exmaple"))
        XCTAssertEqual(EnglishSpellingSuggester.shared.suggestions(for: "有"), .none)
        XCTAssertEqual(EnglishSpellingSuggester.shared.suggestions(for: "API"), .none, "all caps is an acronym")
        XCTAssertTrue(EnglishSpellingSuggester.shared.suggestions(for: "Exampen").guesses.contains("example"))
        XCTAssertEqual(EnglishSpellingSuggester.distance(Array("exampen"), Array("example")), 2)

        let index = try XCTUnwrap(rail.tokens.firstIndex { $0.text == "exmaple" }, "\(rail.tokens.map(\.text))")
        rail.tapGrain(index)
        let grid = rail.grid.map(\.text)
        let example = try XCTUnwrap(grid.firstIndex(of: "example"), "\(grid)")
        let capitalized = try XCTUnwrap(grid.firstIndex(of: "Exmaple"), "\(grid)")
        XCTAssertTrue(grid.contains("EXMAPLE"), "\(grid)")
        XCTAssertLessThan(example, capitalized, "spelling guesses come before the case variants")
        XCTAssertFalse(grid.contains("exmaple"), "the original word is not offered again")
        rail.collapse()

        rail.tapGrain(2)
        let chinese = try XCTUnwrap(rail.selectedGrain)
        XCTAssertFalse(chinese.isEnglish)
        var checked = false
        let homophones = InlineDraftCoordinator.candidates(for: chinese, lexicon: decoder,
                                                           spellingGuesses: { _ in checked = true; return .none })
        XCTAssertFalse(checked, "a Chinese grain never calls UITextChecker")
        XCTAssertFalse(homophones.isEmpty)
    }

    /// DR17: the 202612160744 device case — a Key2Text clause with several English words in one
    /// piece: `Exampen` opens its grid with `example`; picking it keeps every other grain (Spec 061:
    /// no retype slot).
    func testDR17MixedClauseEnglishWordPicks() throws {
        let (rail, bridge, target, _) = try makeRail("rup wu0 u.3i this is a good exampen",
                                                     generated: "今天有 i this is a good Exampen")
        rail.enterGrainEditing()
        let index = try XCTUnwrap(rail.tokens.firstIndex { $0.text == "Exampen" }, "\(rail.tokens.map(\.text))")
        rail.tapGrain(index)
        XCTAssertTrue(rail.grid.contains { $0.text == "example" }, "\(rail.grid.map(\.text))")
        rail.pick("example")
        XCTAssertEqual(rail.mode, .idle)
        XCTAssertEqual(bridge.session.markedText, "今天有 i this is a good example")
        XCTAssertEqual(target.marked, "今天有 i this is a good example")
    }

    /// RL1 / Spec 061 PK1 through the rail: a pick on 眼 changes only 眼 (有人研界了嗎); delete then
    /// `[↩ 復原]` brings the grain back; the coordinator has no retype mode.
    func testRL1PickChangesOnlyThatGrainAndUndoAfterDelete() throws {
        let (rail, bridge, target, _) = try makeRail("u.3bp6u03ru,4xk7a87", generated: nil)
        XCTAssertEqual(bridge.session.markedText, "有人眼界了嗎")
        rail.enterGrainEditing()
        rail.tapGrain(2)
        XCTAssertTrue(rail.grid.contains { $0.text == "研" }, "\(rail.grid.map(\.text))")
        rail.pick("研")
        XCTAssertEqual(bridge.session.markedText, "有人研界了嗎", "only the picked grain changed")
        XCTAssertEqual(target.marked, "有人研界了嗎")
        XCTAssertTrue(rail.canUndo, "`[↩ 復原]` shows after an edit")

        rail.tapGrain(3)
        rail.deleteSelected()
        XCTAssertEqual(bridge.session.markedText, "有人研了嗎")
        XCTAssertTrue(rail.canUndo, "`[↩ 復原]` shows after a delete")
        rail.undo()
        XCTAssertEqual(bridge.session.markedText, "有人研界了嗎")
        XCTAssertEqual(target.marked, "有人研界了嗎")
        XCTAssertFalse(rail.canUndo, "one step only")
        XCTAssertEqual(Set([InlineDraftCoordinator.Mode.idle, .focusing, .picking]).count, 3)
    }

    /// DR18: a spacebar glide steps the selected grain over editable grains only (punctuation is
    /// skipped), stops at both ends, starts on the last grain (left) or the first (right) when
    /// none is open, and mixes with direct taps; every step opens that grain's grid.
    func testDR18SpacebarGlideStepsDraftGrains() throws {
        let (rail, bridge, _, _) = try makeRail("rup wu0 u4", generated: "今天，意")
        defer { withExtendedLifetime(bridge) {} }
        let texts = rail.tokens.map(\.text)
        XCTAssertEqual(texts.count, 4, "\(texts)")
        XCTAssertEqual(rail.tokens.map(\.isEditable), [true, true, false, true], "\(texts)")
        rail.enterGrainEditing()

        rail.stepSelection(by: -1)
        XCTAssertEqual(rail.mode, .picking, "a left glide opens the last editable grain")
        XCTAssertEqual(rail.selectedIndex, 3)
        XCTAssertFalse(rail.grid.isEmpty)
        rail.stepSelection(by: -1)
        XCTAssertEqual(rail.selectedIndex, 1, "the punctuation at 2 is skipped")
        rail.stepSelection(by: -5)
        XCTAssertEqual(rail.selectedIndex, 0, "the glide stops at the first grain")
        XCTAssertEqual(rail.mode, .picking, "stepping never toggles the grid closed")
        rail.stepSelection(by: 1)
        XCTAssertEqual(rail.selectedIndex, 1)

        rail.tapGrain(3)
        XCTAssertEqual(rail.selectedIndex, 3, "a direct tap moves the selection")
        rail.stepSelection(by: 1)
        XCTAssertEqual(rail.selectedIndex, 3, "the glide stops at the last grain")
        rail.stepSelection(by: -2)
        XCTAssertEqual(rail.selectedIndex, 0, "two steps left from 3: 1, then 0")
        rail.tapGrain(0)
        XCTAssertEqual(rail.mode, .idle, "a tap on the open grain still closes the grid")

        rail.stepSelection(by: 1)
        XCTAssertEqual(rail.selectedIndex, 0, "a right glide with nothing open starts on the first grain")
        XCTAssertEqual(rail.mode, .picking)
        rail.collapse()

        // An undecoded tail after the draft: the left glide still opens the last real grain.
        for ch in "j" { bridge.press(.char(ch)) }
        rail.sync()
        rail.stepSelection(by: -1)
        XCTAssertEqual(rail.mode, .picking, "tokens \(rail.tokens.map(\.text))")
        let selected = try XCTUnwrap(rail.selectedIndex)
        XCTAssertNotNil(rail.selectedGrain)
        XCTAssertTrue(rail.selectedGrain?.isEditable ?? false)
        XCTAssertTrue(rail.tokens[(selected + 1)...].allSatisfy { !$0.isEditable },
                      "the last editable grain of the full draft: \(rail.tokens.map { ($0.text, $0.isEditable) })")
    }

    /// DR18: on the real keyboard model, the glide picks grains in the per-grain draft or the
    /// picker (the hint is 「選要改的字」); on the sentence candidates it first enters the per-grain
    /// draft (Spec 060 SG3).
    func testDR18KeyboardModelGlideSelectsGrainsOnlyInGrainEditing() throws {
        try withHostedKeyboard { model, host in
            @MainActor func settle(until done: () -> Bool) {
                for _ in 0 ..< 10 where !done() {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    host.setNeedsLayout()
                    host.layoutIfNeeded()
                }
            }
            @MainActor func boardMounted() -> Bool { Self.find(MultiTouchCaptureUIView.self, in: host) != nil }
            for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(model.isComposing)
            XCTAssertFalse(model.inlineDraft.tokens.isEmpty)
            if !model.candidates.isEmpty {
                // Spec 060 SG3: on the sentence candidates the glide enters the per-grain draft.
                XCTAssertFalse(model.glideSelectsDraftGrain)
                XCTAssertTrue(model.glideEntersDraftGrains)
                XCTAssertEqual(model.spacebarGlideHint, "選要改的字")
                XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .sentence)
            }
            model.inlineDraft.enterGrainEditing()
            XCTAssertTrue(model.glideSelectsDraftGrain)
            XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .picking)
            let last = try XCTUnwrap(model.inlineDraft.tokens.indices.last { model.inlineDraft.tokens[$0].isEditable })
            model.glideCursor(by: -1)
            XCTAssertEqual(model.inlineDraft.mode, .picking)
            XCTAssertEqual(model.inlineDraft.selectedIndex, last)
            XCTAssertTrue(model.isGlidingDraftGrains, "the board stays mounted under the grid while the finger is down")
            XCTAssertTrue(model.glideSelectsDraftGrain, "the picker keeps the glide on the grains")
            settle { false }
            XCTAssertTrue(boardMounted(), "the spacebar (its board) stays mounted under the grid during the glide")
            model.glideCursor(by: -1)
            XCTAssertEqual(model.inlineDraft.selectedIndex, last - 1)
            XCTAssertTrue(model.isComposing, "the glide did not move the cursor or commit")
            model.endSpacebarGlide()
            XCTAssertFalse(model.isGlidingDraftGrains)
            settle { !boardMounted() }
            XCTAssertFalse(boardMounted(), "after the finger lifts only the grid fills the key area")
            model.inlineDraft.collapse()
            model.switchPage(.english)
            XCTAssertFalse(model.glideSelectsDraftGrain, "only the zhuyin page picks grains")
        }
    }

    /// DR19: the per-grain draft hides `EN` (like picking and retyping); grains are at least 30 pt
    /// (Chinese) or 38 pt (English, multi-character) wide and fill the 40 pt rail; the keyboard
    /// stays 270 pt. Spec 060 CK1: the rail has no confirm button of its own.
    func testDR19GrainEditingRailHitAreas() throws {
        XCTAssertFalse(InlineDraftAnchorBar.Row.picking.showsLanguageSwitch)
        XCTAssertTrue(InlineDraftAnchorBar.Row.sentence.showsLanguageSwitch)
        XCTAssertTrue(InlineDraftAnchorBar.Row.idle.showsLanguageSwitch)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.grainActionSpacing, 6)

        func token(_ text: String, english: Bool = false, editable: Bool = true) -> InlineDraftToken {
            InlineDraftToken(text: text, separatorAfter: "", isEnglish: english, isEditable: editable, isEdited: false)
        }
        XCTAssertGreaterThanOrEqual(ReliableDraftGrainStrip.hitWidth(for: token("今")), 30)
        XCTAssertGreaterThanOrEqual(ReliableDraftGrainStrip.hitWidth(for: token("v5", english: true)), 38)
        XCTAssertGreaterThanOrEqual(ReliableDraftGrainStrip.hitWidth(for: token("0912345678")), 38)
        let meeting = ReliableDraftGrainStrip.hitWidth(for: token("meeting", english: true))
        let meetingText = ("meeting" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 17, weight: .semibold)]).width
        XCTAssertGreaterThan(meeting, meetingText, "a long word grows with its text")
        XCTAssertLessThan(ReliableDraftGrainStrip.hitWidth(for: token("，", editable: false)), 30)
        XCTAssertLessThanOrEqual(ChipTapTolerance.maxTapTravel, 12)
        XCTAssertTrue(ChipTapTolerance.isTap(travel: 4), "a 2–4 pt wobble is a tap")

        XCTAssertLessThanOrEqual(GboardKeyboardMetrics.totalHeight, 270)

        // The real rail: the UIKit strip's grains fill the 40 pt rail, at least 30 pt wide each.
        try withHostedKeyboard { model, host in
            for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
            model.inlineDraft.enterGrainEditing()
            for _ in 0 ..< 10 where Self.find(DraftGrainScrollView.self, in: host) == nil {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.setNeedsLayout()
                host.layoutIfNeeded()
            }
            let strip = try XCTUnwrap(Self.find(DraftGrainScrollView.self, in: host), "the UIKit grain strip")
            strip.layoutIfNeeded()
            XCTAssertEqual(strip.bounds.height, GboardKeyboardMetrics.candidateBarHeight, accuracy: 0.5)
            XCTAssertFalse(strip.grains.isEmpty)
            for grain in strip.grains {
                XCTAssertEqual(grain.bounds.height, GboardKeyboardMetrics.candidateBarHeight, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(grain.bounds.width, 30, grain.token.text)
                XCTAssertEqual(grain.accessibilityIdentifier, "draftGrain-\(grain.index)")
            }
            XCTAssertFalse(strip.delaysContentTouches)
            XCTAssertEqual(host.frame.height, 270)
        }
    }

    /// SG3: composing on the sentence candidates, the first glide step enters the per-grain draft
    /// and opens a grain (visible picker), never an invisible ← / → in the composition. SG1–SG2:
    /// one `.medium` bump when the glide starts, one `.rigid` tick per later step, nothing from the
    /// rail's own haptics during the glide, and nothing at all with haptics off.
    func testSG1_SG2_SG3SpacebarGlideEntersGrainsWithOneImpactPerEvent() throws {
        let settings = IOSKey2TextSettings()
        let savedHaptics = settings.hapticsEnabled
        defer { settings.hapticsEnabled = savedHaptics }
        for haptics in [true, false] {
            settings.hapticsEnabled = haptics
            try withHostedKeyboard { model, _ in
                var impacts: [String] = []
                model.glideHapticObserverForTesting = { event, _ in impacts.append(event) }
                for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
                XCTAssertTrue(model.isComposing)
                XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)
                let marked = model.inlineDraft.tokens.map { $0.text + $0.separatorAfter }.joined()
                model.spacebarTouchDown()
                model.beginSpacebarGlide()
                XCTAssertTrue(model.isSpacebarGliding)
                model.glideCursor(by: -1)
                XCTAssertEqual(model.inlineDraft.railView, .grainEditing, "the glide entered the per-grain draft")
                XCTAssertEqual(model.inlineDraft.mode, .picking, "a grain is open with its picker")
                let last = try XCTUnwrap(model.inlineDraft.tokens.indices.last { model.inlineDraft.tokens[$0].isEditable })
                XCTAssertEqual(model.inlineDraft.selectedIndex, last)
                model.glideCursor(by: -1)
                XCTAssertEqual(model.inlineDraft.selectedIndex, last - 1)
                XCTAssertTrue(model.isComposing, "nothing moved the caret or committed")
                XCTAssertEqual(model.inlineDraft.tokens.map { $0.text + $0.separatorAfter }.joined(), marked)
                model.endSpacebarGlide()
                XCTAssertFalse(model.isSpacebarGliding)
                XCTAssertEqual(impacts, haptics ? ["start", "tick"] : [], "haptics \(haptics)")
                model.inlineDraft.collapse()
                model.press(.enter)
            }
        }
        XCTAssertEqual(SpacebarGlideHapticStyle.defaultStyle, .mediumFirm, "Spec 061 GL2 default")
    }

    func testSC14DraftCaretUsesTheGlideHapticStyleAndRespectsAccess() throws {
        let settings = IOSKey2TextSettings()
        let savedStyle = settings.glideHapticStyle
        let savedEnabled = settings.hapticsEnabled
        defer {
            settings.glideHapticStyle = savedStyle
            settings.hapticsEnabled = savedEnabled
        }
        settings.hapticsEnabled = true
        for style in SpacebarGlideHapticStyle.allCases {
            settings.glideHapticStyle = style
            try withHostedKeyboard(spacebarCorrection: true) { model, _ in
                var ticks: [SpacebarGlideHapticStyle] = []
                model.glideHapticObserverForTesting = { event, style in
                    if event == "tick", let style { ticks.append(style) }
                }
                model.draftCaretFullAccessForTesting = false
                model.tickDraftCaret(count: 2)
                XCTAssertTrue(ticks.isEmpty)
                model.draftCaretFullAccessForTesting = true
                model.tickDraftCaret(count: 0)
                XCTAssertTrue(ticks.isEmpty)
                model.tickDraftCaret(count: 2)
                XCTAssertEqual(ticks, [style, style])
                settings.hapticsEnabled = false
                model.tickDraftCaret(count: 1)
                XCTAssertEqual(ticks, [style, style])
                settings.hapticsEnabled = true
            }
        }
        XCTAssertEqual(SpacebarGlideHapticStyle.defaultStyle, .mediumFirm)
        XCTAssertEqual(SpacebarGlideHapticStyle.defaultStyle.intensity, 0.65)
        XCTAssertEqual(KeyboardModel.impactStyle(for: .mediumFirm), .medium)
    }

    /// SG4: Row 5 gives the spacebar 17 pt (no globe) / 14 pt (globe) more than Spec 057, keeps
    /// `，` and `。` at least 30 pt and fits the longest Return title.
    func testSG4Row5WiderSpacebar() {
        for width: CGFloat in [375, 393, 402, 440] {
            let usable = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: width)
            let noGlobe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: false)
            XCTAssertEqual(noGlobe.spacebarWidth, usable - (46 + 34 + 34 + 58 + 16) + 17, accuracy: 1e-6)
            let globe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: true)
            XCTAssertEqual(globe.spacebarWidth, usable - (42 + 32 + 32 + 32 + 52 + 20) + 14, accuracy: 1e-6)
            print("[SG4] \(width) pt: spacebar \(noGlobe.spacebarWidth - 17) → \(noGlobe.spacebarWidth) (no globe), "
                  + "\(globe.spacebarWidth - 14) → \(globe.spacebarWidth) (globe)")
            for layout in [noGlobe, globe] {
                XCTAssertGreaterThanOrEqual(layout.commaWidth, 30)
                XCTAssertGreaterThanOrEqual(layout.periodWidth, 30)
                XCTAssertGreaterThanOrEqual(layout.symbolsWidth, 38)
                let longest = ("下一欄" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 13.5, weight: .semibold)]).width
                XCTAssertLessThanOrEqual(longest * 0.8, layout.returnWidth, "the Return title fits (scale ≥ 0.8)")
                XCTAssertLessThanOrEqual(longest + 4, layout.returnWidth, "the longest Return title fits unscaled")
            }
        }
    }

    /// CK1: the per-grain rail has no 「送出 ✓」; Return (the keyboard's 「確認」) commits the exact
    /// edited draft from the per-grain draft and with the picker open (the picker closes first).
    func testCK1ReturnCommitsTheEditedDraftFromGrainEditingAndPicking() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Keyboard/InlineDraftAnchorBar.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("送出 ✓"), "no second blue confirm on the rail")
        XCTAssertFalse(source.contains("draftCommit"))

        // Picker open after an edit: Return closes it and sends the edited text.
        let (rail, bridge, target, _) = try makeRail("rup wu0 u4", generated: "今天意")
        rail.enterGrainEditing()
        rail.tapGrain(2)
        let pick = try XCTUnwrap(rail.grid.first { $0.text == "義" } ?? rail.grid.first).text
        rail.pick(pick)
        rail.tapGrain(0)
        XCTAssertEqual(rail.mode, .picking)
        rail.collapse()   // what `KeyboardModel.press(.enter)` does first
        bridge.press(.enter)
        rail.sync()
        XCTAssertEqual(target.text, "今天" + pick, "the exact edited draft")
        XCTAssertEqual(rail.mode, .idle)

        // The real keyboard model: Return in the per-grain draft and in the picker.
        try withHostedKeyboard { model, _ in
            for state in ["grainEditing", "picking"] {
                for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
                XCTAssertTrue(model.isComposing)
                model.inlineDraft.enterGrainEditing()
                XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .picking)
                if state == "picking" {
                    model.inlineDraft.tapGrain(0)
                    XCTAssertEqual(model.inlineDraft.mode, .picking)
                }
                model.press(.enter)
                XCTAssertFalse(model.isComposing, "\(state): Return sends the draft")
                XCTAssertEqual(model.inlineDraft.mode, .idle, "\(state): the picker is closed")
            }
        }
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    /// A real keyboard controller in a 390 × 270 pt host container.
    private func withHostedKeyboard(spacebarCorrection: Bool = false,
                                    _ body: @MainActor (KeyboardModel, UIView) throws -> Void) throws {
        let trials = GboardTrialSettings()
        let enabled = trials.isEnabled(.spacebarCorrection)
        trials.setEnabled(.spacebarCorrection, spacebarCorrection)
        defer { trials.setEnabled(.spacebarCorrection, enabled) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let parent = UIViewController()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        let vc = KeyboardViewController()
        parent.addChild(vc)
        vc.view.frame = CGRect(x: 0, y: 330, width: 390, height: 270)
        parent.view.addSubview(vc.view)
        vc.didMove(toParent: parent)
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            vc.willMove(toParent: nil)
            vc.view.removeFromSuperview()
            vc.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let model = try XCTUnwrap(vc.modelForLeakTest)
        let hosting = try XCTUnwrap(vc.children.compactMap { $0 as? UIHostingController<KeyboardView> }.first)
        try body(model, hosting.view)
    }

    /// GL4: `previewFocusOnly` — a glide in the per-grain draft only moves the rail focus (no grid);
    /// a tap on the focused grain or a spacebar tap opens it; a tap on a picked grain still closes it.
    func testGL4PreviewFocusOnlyMovesFocusWithoutGrid() throws {
        let settings = IOSKey2TextSettings()
        let saved = settings.composingGlideBehavior
        defer { settings.composingGlideBehavior = saved }
        let (rail, bridge, _, _) = try makeRail("rup wu0 u4", generated: "今天意")
        defer { withExtendedLifetime(bridge) {} }
        rail.enterGrainEditing()
        rail.stepSelection(by: -1, openGrid: false)
        XCTAssertEqual(rail.mode, .focusing)
        XCTAssertEqual(rail.selectedIndex, 2)
        XCTAssertTrue(rail.grid.isEmpty, "the grid stays closed")
        rail.stepSelection(by: -1, openGrid: false)
        XCTAssertEqual(rail.selectedIndex, 1)
        rail.tapGrain(1)
        XCTAssertEqual(rail.mode, .picking, "a tap on the focused grain opens the grid")
        XCTAssertFalse(rail.grid.isEmpty)
        rail.tapGrain(1)
        XCTAssertEqual(rail.mode, .idle, "a tap on the open grain closes it")
        rail.stepSelection(by: 1, openGrid: false)
        XCTAssertTrue(rail.openFocusedGrain())
        XCTAssertEqual(rail.mode, .picking, "a spacebar tap opens the focused grain")

        settings.composingGlideBehavior = .previewFocusOnly
        try withHostedKeyboard { model, _ in
            for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
            model.beginSpacebarGlide()
            model.glideCursor(by: -1)
            XCTAssertEqual(model.inlineDraft.mode, .focusing)
            XCTAssertFalse(model.isGlidingDraftGrains, "the board stays: no grid covers it")
            model.endSpacebarGlide()
            model.press(.space)
            XCTAssertEqual(model.inlineDraft.mode, .picking, "the spacebar tap opened the focused grain")
            XCTAssertTrue(model.isComposing)
            model.inlineDraft.collapse()
            model.press(.enter)
        }
    }

    /// GT1 / SC1: switches persist independently, including a previous slide correction opt-out.
    func testGT1_SC1TrialSwitchesDefaultOnAndPersist() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "gt-\(UUID().uuidString)"))
        let settings = GboardTrialSettings(defaults: defaults)
        XCTAssertEqual(GboardTrialFeature.allCases.count, 8)
        XCTAssertEqual(settings.snapshot, Set(GboardTrialFeature.allCases).subtracting([.segmentPrefixCommit, .punctuationStays]))
        XCTAssertTrue(settings.isEnabled(.spacebarCorrection))
        settings.setEnabled(.spacebarCorrection, false)
        settings.setEnabled(.emojiPanel, false)
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.spacebarCorrection))
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.emojiPanel))
        XCTAssertEqual(GboardTrialSettings(defaults: defaults).snapshot.count, 4)
        XCTAssertTrue(GboardTrialFeature.allCases.allSatisfy { $0.defaultsKey.hasPrefix("ios.trial1p1.") })
    }

    /// Types `keys` as one whole-sentence draft, like `makeRail`, also when no model is bundled: there the keyboard's own
    /// session runs the ordinary rules, which send the first words at a Space. The draft starts after a character that is
    /// deleted with `staysWhole` (Spec 062 LK6: this draft is never sent in parts); that ends with the draft itself, so
    /// there is nothing to restore. `press` types the rest; the caller checks `key2TextInput` before it adds a sentence.
    private func typeWholeSentence(_ keys: String, in model: KeyboardModel, press: (Key) -> Void) throws {
        var rest = Substring(keys)
        if !model.isKey2TextActive {
            let bridge = try XCTUnwrap(model.bridge)
            let first = String(rest.removeFirst())
            for key in "su3" + first { model.press(.char(key)) }
            guard case .applied = bridge.session.deleteCaretGrain(at: 0, touches: nil, staysWhole: true) else {
                return XCTFail("the draft was not made whole")
            }
            XCTAssertEqual(bridge.session.buffer, first)
            bridge.syncMarkedText()
            model.update()
        }
        for key in rest { press(key == " " ? .space : .char(key)) }
    }

    /// `wholeSentence`: for the tests that retype inside the draft, which needs the keys of every character.
    private func caretDraft(_ model: KeyboardModel, wholeSentence: Bool = false) throws -> KeyboardBridge {
        let bridge = try XCTUnwrap(model.bridge)
        let keys = "e; y94 xj4 g;4"
        if wholeSentence {
            try typeWholeSentence(keys, in: model) { model.press($0) }
            XCTAssertEqual(bridge.session.key2TextInput, keys, "no key was sent early")
        } else {
            for key in keys { model.press(key == " " ? .space : .char(key)) }
        }
        _ = bridge.insertGenerated(["剛在陸上", "剛在路上", "剛在錄上"], ifBuffer: bridge.session.key2TextInput)
        model.update()
        let draft = try XCTUnwrap(bridge.session.inlineDraft())
        model.keepSpacebarScores(SpacebarConfidence.rankedGrains(in: draft, tailMargins: [4, 2, 0.1, 3]), in: bridge.session)
        return bridge
    }

    func testSC3UpAndDownUseTheSameCandidateRailAndCaret() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .sentence)
            model.flickSpacebar(.up)
            XCTAssertEqual(model.draftCaret?.position, 3)
            XCTAssertEqual(bridge.draftCaretUTF16Offset, 3)
            XCTAssertEqual(bridge.session.markedText, "剛在路上")
            XCTAssertEqual(model.draftCaretChoices.map(\.text).prefix(3), ["陸", "路", "錄"][...])
            model.flickSpacebar(.down)
            XCTAssertEqual(model.draftCaret?.position, 3)
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
        }
    }

    func testSC6DownAtHomeFramesTheDoubtfulGrainWithoutPicking() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            model.flickSpacebar(.down)
            XCTAssertEqual(model.draftCaret?.leftIndex, 2)
            XCTAssertEqual(model.draftCaret?.isFramed, true)
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
            model.flickSpacebar(.up)
            XCTAssertEqual(bridge.session.markedText, "剛在路上")
        }
    }

    func testSC22AllFlickDirectionsBehaveAsSpaceWithinTheTypingGrace() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            let last = try XCTUnwrap(model.lastDraftCharacterKeyAt)
            for direction in SpacebarFlickDirection.allCases {
                XCTAssertFalse(model.handleSpacebarShortFlick(direction, now: last + 0.399))
                XCTAssertNil(model.draftCaret)
                XCTAssertEqual(bridge.session.markedText, "剛在陸上")
            }
        }
    }

    /// SC27: the correction rail keeps the existing expand control and opens at the caret.
    func testSC27CorrectionRailKeepsTheExpandKeyAndOpensTheCurrentGrain() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, host in
            let bridge = try caretDraft(model)
            var expandFrame: CGRect?
            InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { expanded, frame in
                if !expanded { expandFrame = frame }
            }
            defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
            @MainActor func checkExpand() throws {
                XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .correction)
                XCTAssertTrue(InlineDraftAnchorBar.showsCorrectionExpandKey(model: model))
                host.setNeedsLayout()
                host.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let frame = try XCTUnwrap(expandFrame)
                XCTAssertGreaterThanOrEqual(frame.width, 24)
                XCTAssertEqual(frame.height, 36, accuracy: 0.5)
                XCTAssertEqual(frame.maxX, host.bounds.maxX - 6, accuracy: 1)
            }
            model.slideDraftCaret(by: -2)
            try checkExpand()
            model.slideDraftCaret(by: 2)
            try checkExpand()
            model.flickSpacebar(.left)
            try checkExpand()
            model.flickSpacebar(.right)
            try checkExpand()
            model.slideDraftCaret(by: -1)
            let index = try XCTUnwrap(model.draftCaret?.leftIndex)
            XCTAssertNotEqual(index, 0)
            model.expandSpacebarPicker(epoch: model.railEpoch - 1)
            XCTAssertFalse(model.inlineDraft.isPicking)
            model.expandSpacebarPicker(epoch: model.railEpoch)
            XCTAssertNil(model.draftCaret)
            XCTAssertEqual(model.inlineDraft.selectedIndex, index)
            XCTAssertEqual(model.inlineDraft.railView, .grainEditing)
            XCTAssertTrue(model.inlineDraft.isPicking)
            XCTAssertTrue(InlineDraftAnchorBar.showsCollapseKey(model: model, coordinator: model.inlineDraft))
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
            model.inlineDraft.showSentenceCandidates()
            XCTAssertFalse(model.inlineDraft.isPicking)
        }
    }

    func testSC27AtTheBoundaryAndDuringReplacement() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model, wholeSentence: true)
            model.slideDraftCaret(by: -4)
            XCTAssertNil(model.draftCaret?.leftIndex)
            XCTAssertTrue(model.draftCaretChoices.isEmpty)
            XCTAssertTrue(InlineDraftAnchorBar.showsCorrectionExpandKey(model: model))
            model.expandSpacebarPicker(epoch: model.railEpoch)
            XCTAssertNil(model.draftCaret)
            XCTAssertEqual(model.inlineDraft.railView, .grainEditing)
            model.inlineDraft.showSentenceCandidates()
            model.slideDraftCaret(by: -1)
            model.press(.char("m"))
            XCTAssertNotNil(model.draftReplacementText)
            XCTAssertEqual(bridge.draftSelection?.length, 0)
            XCTAssertFalse(InlineDraftAnchorBar.showsCorrectionExpandKey(model: model))
            model.expandSpacebarPicker(epoch: model.railEpoch)
            XCTAssertTrue(bridge.session.isDraftRetyping)
            model.press(.char("3"))
            XCTAssertNotNil(model.draftReplacementChoiceIndex)
            XCTAssertTrue(InlineDraftAnchorBar.showsCorrectionExpandKey(model: model))
            model.expandSpacebarPicker(epoch: model.railEpoch)
            XCTAssertNil(model.draftReplacementChoiceIndex)
            XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
            XCTAssertTrue(model.inlineDraft.isPicking)
        }
    }

    func testSC7LightSpaceReturnsHomeAndTheNextLetterTypesAtTheEnd() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            let keys = bridge.session.buffer
            model.flickSpacebar(.left)
            model.press(.space)
            XCTAssertNil(model.draftCaret)
            XCTAssertNil(bridge.draftCaretUTF16Offset)
            XCTAssertEqual(bridge.session.buffer, keys)
            model.press(.char("2"))
            XCTAssertNil(model.draftCaret)
            XCTAssertEqual(bridge.session.buffer, keys + "2")
            XCTAssertNil(model.draftCaretPhonetics)
            XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .sentence)
            XCTAssertEqual(model.railCandidates.first?.text, bridge.session.markedText)
            model.flickSpacebar(.left)
            XCTAssertNil(model.draftCaret)
            model.press(.space)
            XCTAssertEqual(bridge.session.buffer, keys + "2 ")
        }
    }

    func testSC8DeleteOnlyTheGrainLeftOfTheCaret() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            model.flickSpacebar(.left)
            model.press(.backspace)
            XCTAssertEqual(model.draftCaret?.position, 2)
            XCTAssertEqual(bridge.session.markedText, "剛在上")
            XCTAssertFalse(bridge.session.canUndoInlineEdit)
        }
    }

    func testSC8AtUnframedSentenceEndBackspaceDeletesTheLastKey() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            let expectedKeys = String(bridge.session.buffer.dropLast())
            XCTAssertNil(model.draftCaret)
            model.press(.backspace)
            XCTAssertEqual(bridge.session.buffer, expectedKeys)
            XCTAssertNil(model.draftCaret)
            XCTAssertNil(bridge.draftCaretUTF16Offset)
        }
    }

    func testSC7UIKitProxyReplacesMarkedTextAndLeavesTheCaretAtTheEnd() throws {
        let (_, originalBridge, _, _) = try makeRail("e; y94 xj4", generated: "剛在陸")
        let field = FakeHostField("前文", after: "後文")
        let target = ProxyTarget(proxy: { field })
        let bridge = KeyboardBridge(session: originalBridge.session, target: target)
        bridge.draftCaretUTF16Offset = 1
        bridge.syncMarkedText()
        XCTAssertEqual(field.lastMarkedSelection, NSRange(location: 1, length: 0))
        bridge.press(.enter)
        XCTAssertEqual(field.before, "前文剛在陸")
        XCTAssertEqual(field.text, "前文剛在陸後文")
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(field.sends, 1)
    }

    func testSC11ProxyMarksOnlyTheFramedUTF16Range() throws {
        let (_, originalBridge, _, _) = try makeRail("taipo u vu84", generated: "taipo 一下")
        let field = FakeHostField()
        let target = ProxyTarget(proxy: { field })
        let bridge = KeyboardBridge(session: originalBridge.session, target: HostOutlet(host: target, ordinaryField: { 1 }))
        bridge.draftSelection = NSRange(location: 0, length: 5)
        bridge.syncMarkedText()
        XCTAssertEqual(field.lastMarkedSelection, NSRange(location: 0, length: 5))
        XCTAssertEqual(field.marked, "taipo 一下")
        bridge.draftCaretUTF16Offset = 5
        bridge.syncMarkedText()
        XCTAssertEqual(field.lastMarkedSelection, NSRange(location: 5, length: 0))
        bridge.press(.enter)
        XCTAssertEqual(field.before, "taipo 一下")
        XCTAssertEqual(field.sends, 1)
    }

    func testSC10OnlyTheUnifiedFlickDistanceIsReset() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sc10-\(UUID())"))
        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(settings.spacebarFlickDistance, .defaultDistance)
        settings.spacebarFlickDistance = try XCTUnwrap(SpacebarFlickDistance(rawValue: 24))
        settings.glideSpeedMode = .fixed9
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).spacebarFlickDistance.rawValue, 24)
        settings.resetSpacebarFlickDistance()
        XCTAssertEqual(settings.spacebarFlickDistance.rawValue, 14)
        XCTAssertEqual(settings.glideSpeedMode, .fixed9)
    }

    func testSC14HoldAndSlidingToEndKeepTheLastGrainSelected() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model)
            model.flickSpacebar(.left)
            XCTAssertEqual(model.draftCaret?.position, 3)
            model.slideDraftCaret(by: -2)
            XCTAssertEqual(model.draftCaret?.position, 1)
            model.flickSpacebar(.right)
            XCTAssertEqual(model.draftCaret?.position, 2)
            model.slideDraftCaret(by: 2)
            XCTAssertEqual(model.draftCaret?.position, 4)
            XCTAssertEqual(bridge.draftCaretUTF16Offset, 4)
            XCTAssertEqual(model.draftCaretChoices.first?.text, "上")
            model.flickSpacebar(.left)
            XCTAssertEqual(model.draftCaret?.position, 3)
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
        }
    }

    func testSC14HoldWithoutMovingMakesTheNextFlickChangeTheLastGrain() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try XCTUnwrap(model.bridge)
            let keys = "e; y94 ru4"
            try typeWholeSentence(keys, in: model) { model.press($0) }
            XCTAssertEqual(bridge.session.key2TextInput, keys, "no key was sent early")
            _ = bridge.insertGenerated(["剛在記", "剛在寄"], ifBuffer: bridge.session.key2TextInput)
            model.update()
            model.slideDraftCaret(by: 0)
            XCTAssertEqual(model.draftCaret?.position, 3)
            XCTAssertEqual(model.draftCaretChoices.first?.text, "記")
            model.flickSpacebar(.up)
            XCTAssertEqual(bridge.session.markedText, "剛在寄")
            XCTAssertEqual(model.draftCaret?.position, 3)
            model.press(.char("u"))
            XCTAssertNil(model.draftCaret)
            XCTAssertTrue(bridge.session.isDraftRetyping)
            XCTAssertTrue(bridge.session.markedText.hasPrefix("剛在"))
            XCTAssertFalse(bridge.session.markedText.contains("寄"))
        }
    }

    func testSC18OrdinaryTypingKeepsTheSentenceRailOnEveryKey() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let session = try XCTUnwrap(model.bridge?.session)
            var typed = ""
            for (keyIndex, key) in "rup wu0 wu0 fu4c;3".enumerated() {
                typed.append(key)
                model.press(key == " " ? .space : .char(key))
                XCTAssertNil(model.draftCaret, "key \(keyIndex)")
                XCTAssertNil(model.draftCaretPhonetics, "key \(keyIndex)")
                XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft),
                               .sentence, "key \(keyIndex)")
                XCTAssertEqual(session.buffer, typed, "key \(keyIndex)")
                let first = try XCTUnwrap(model.railCandidates.first, "key \(keyIndex)")
                XCTAssertEqual(first.action, .currentDraft, "key \(keyIndex)")
                XCTAssertEqual(first.text, session.markedText, "key \(keyIndex)")
                XCTAssertEqual(model.railCandidates.filter { $0.text == first.text }.count, 1, "key \(keyIndex)")
            }
        }
    }

    func testSC19LongDraftChipKeepsAllTextAndRevealsTheEndAfterDrag() {
        let strip = ChipStripScrollView(layout: .row)
        strip.frame = CGRect(x: 0, y: 0, width: 250, height: 40)
        let text = "今天天氣很好我們下午要不要一起去公園走走"
        let result = ChipItem(text: text, style: .accent, accessibilityID: "currentDraftResult")
        let prefix = ChipItem(text: "今天天氣很好", style: .normal, accessibilityID: "segmentPrefix-0")
        strip.offer([result, prefix])
        strip.scrollViewWillBeginDragging(strip)
        strip.revealDraft(when: 1)
        strip.layoutSubviews()
        XCTAssertEqual(strip.contentOffset.x, 0)
        strip.scrollViewDidEndDragging(strip, willDecelerate: false)
        strip.layoutSubviews()
        let chip = strip.chips[0]
        XCTAssertGreaterThan(chip.frame.width, strip.bounds.width)
        XCTAssertEqual(chip.drawnText, text)
        XCTAssertEqual(chip.frame.maxX - strip.contentOffset.x, 150, accuracy: 3)
        XCTAssertLessThan(strip.chips[1].frame.minX - strip.contentOffset.x, strip.bounds.width)
    }

    func testSC18CandidateStripDoesNotUpdateWhileDraggingFromItsMargin() {
        let strip = ChipStripScrollView(layout: .row)
        let current = ChipItem(text: "今天", style: .accent, accessibilityID: "currentDraftResult")
        let alternate = ChipItem(text: "今天天氣", style: .normal, accessibilityID: "candidate-1")
        strip.offer([current])
        strip.scrollViewWillBeginDragging(strip)
        strip.offer([current, alternate])
        XCTAssertEqual(strip.chips.map(\.item.text), ["今天"])
        strip.scrollViewDidEndDragging(strip, willDecelerate: false)
        XCTAssertEqual(strip.chips.map(\.item.text), ["今天", "今天天氣"])
    }

    func testSC18ReplacementUpdatesTheExistingCandidateControls() {
        let strip = ChipStripScrollView(layout: .row)
        strip.updatesInPlace = true
        let result = ChipItem(text: "多", style: .normal, accessibilityID: "draftReplacement-2")
        strip.offer([ChipItem(text: "ㄉ", style: .accent, accessibilityID: "draftReplacement-1"), result])
        let first = strip.chips[0]
        let second = strip.chips[1]
        strip.offer([ChipItem(text: "ㄉㄨ", style: .accent, accessibilityID: "draftReplacement-1"), result])
        XCTAssertTrue(strip.chips[0] === first)
        XCTAssertTrue(strip.chips[1] === second)
        XCTAssertEqual(first.item.text, "ㄉㄨ")
    }

    func testSC13TypingReplacesInsideTheMarkedDraftAndLosesTheFrame() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model, wholeSentence: true)
            model.flickSpacebar(.left)
            XCTAssertEqual(model.draftCaret?.isFramed, true)
            model.press(.char("2"))
            XCTAssertTrue(bridge.session.isDraftRetyping)
            XCTAssertEqual(model.draftReplacementText, "ㄉ")
            XCTAssertNil(model.draftCaret)
            XCTAssertFalse(bridge.session.markedText.contains("陸"))
            XCTAssertEqual(bridge.draftCaretUTF16Offset, bridge.session.markedCaretLocation)
            model.press(.char("j"))
            model.press(.char("i"))
            model.press(.space)
            XCTAssertEqual(bridge.session.markedText, "剛在多上")
            XCTAssertEqual(model.draftCaret?.isFramed, false)
            XCTAssertEqual(model.draftReplacementChoiceIndex, 1)
            XCTAssertEqual(Array(model.draftReplacementChoices.prefix(3)), ["陸", "多", "陸多"])
        }
    }

    func testSC13RetypesLaterChineseAfterReplacingEnglishInTheSameDraft() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try XCTUnwrap(model.bridge)
            let session = bridge.session
            let keys = "fu/3el4nj4ji3ep rm4uix 2k7qup3jo4ji3u djp4xk7n dl35k45j/3gk42u/4u,3g. s842k7jp4wu6"
            let original = "請告訴我根據 uix 的品味我一困了思考這種設定也收納的問題"
            try typeWholeSentence(keys, in: model) { _ = session.handle($0) }
            XCTAssertEqual(session.key2TextInput, keys, "no key was sent early")
            XCTAssertTrue(bridge.insertGenerated([original], ifBuffer: session.key2TextInput))
            model.update()
            let english = try XCTUnwrap(model.inlineDraft.tokens.firstIndex { $0.text == "uix" })
            model.slideDraftCaret(by: english + 1 - model.inlineDraft.tokens.count)
            XCTAssertEqual(model.draftCaret?.leftIndex, english)
            for key in "uiux" { model.press(.char(key)) }
            let position = try XCTUnwrap(model.draftSlidePosition).position
            let chinese = try XCTUnwrap(model.inlineDraft.tokens.firstIndex { $0.text == "一" })
            model.slideDraftCaret(by: chinese + 1 - position)

            XCTAssertEqual(model.draftCaret?.leftIndex, chinese)
            XCTAssertEqual(model.draftCaret?.isFramed, true)
            XCTAssertEqual(bridge.draftSelection?.length, 1)
            let afterEnglish = original.replacingOccurrences(of: "uix", with: "uiux")
            XCTAssertEqual(session.markedText, afterEnglish)
            model.press(.char("u"))
            XCTAssertTrue(session.isDraftRetyping)
            XCTAssertEqual(model.draftReplacementText, "ㄧ")
            model.press(.char("l"))
            model.press(.char("4"))
            XCTAssertEqual(session.markedText, afterEnglish.replacingOccurrences(of: "我一困", with: "我要困"))
        }
    }

    func testSC13AmbiguousFramedReplacementKeepsTheDraftAndSelection() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try XCTUnwrap(model.bridge)
            let session = bridge.session
            let typed = "uix ji3uz7xk7"
            try typeWholeSentence(typed, in: model) { _ = session.handle($0) }
            XCTAssertEqual(session.key2TextInput, typed, "no key was sent early")
            XCTAssertTrue(bridge.insertGenerated(["uix 我一困了"], ifBuffer: session.key2TextInput))
            XCTAssertTrue(session.beginDraftRetype(at: 0, replacing: true))
            for key in "uiux" { session.typeDraftRetype(key) }
            XCTAssertEqual(session.finishDraftRetype(), 1)
            session.closeDraftRetypeReview()
            model.update()
            XCTAssertEqual(session.markedText, "uiux 我一困了")

            model.slideDraftCaret(by: -2)
            let caret = try XCTUnwrap(model.draftCaret)
            XCTAssertEqual(caret.leftIndex, 2)
            XCTAssertTrue(caret.isFramed)
            let draft = try XCTUnwrap(session.inlineDraft())
            let target = try XCTUnwrap(draft.target(at: 2))
            XCTAssertNil(session.spacebarReading(for: target))
            XCTAssertFalse(session.beginDraftRetype(at: 2, replacing: true))
            let keys = session.buffer
            let selection = bridge.draftSelection

            for key in "ul4" { model.press(.char(key)) }
            XCTAssertEqual(session.buffer, keys)
            XCTAssertEqual(session.markedText, "uiux 我一困了")
            XCTAssertEqual(model.draftCaret, caret)
            XCTAssertEqual(bridge.draftSelection, selection)
            XCTAssertTrue(model.draftRetypeNeedsPicker)
            XCTAssertTrue(InlineDraftAnchorBar.showsCorrectionExpandKey(model: model))
            model.expandSpacebarPicker(epoch: model.railEpoch)
            XCTAssertFalse(model.draftRetypeNeedsPicker)
            XCTAssertEqual(model.inlineDraft.selectedIndex, 2)
        }
    }

    func testSC15ButtonAndDownUpUndoTheSameDraftReplacement() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model, wholeSentence: true)
            let keys = bridge.session.buffer
            model.flickSpacebar(.left)
            model.press(.char("2"))
            model.cancelDraftReplacement()
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
            XCTAssertEqual(bridge.session.buffer, keys)
            model.press(.char("2"))
            model.press(.char("j"))
            model.press(.char("i"))
            model.press(.space)
            model.flickSpacebar(.down)
            XCTAssertEqual(bridge.session.markedText, "剛在陸上")
            XCTAssertEqual(bridge.session.buffer, keys)
            model.flickSpacebar(.up)
            XCTAssertEqual(bridge.session.markedText, "剛在多上")
            model.flickSpacebar(.up)
            XCTAssertEqual(bridge.session.markedText, "剛在陸多上")
        }
    }

    func testSC17AfterDeleteTheNextKeysInsertAtTheSamePlace() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            let bridge = try caretDraft(model, wholeSentence: true)
            model.flickSpacebar(.left)
            model.press(.backspace)
            XCTAssertEqual(model.draftCaret?.position, 2)
            XCTAssertEqual(model.draftCaret?.isFramed, false)
            model.press(.char("2"))
            model.press(.char("j"))
            model.press(.char("i"))
            model.press(.space)
            XCTAssertEqual(bridge.session.markedText, "剛在多上")
        }
    }

    func testSC1SecureAndOtherPagesDoNotShowTheCaret() throws {
        try withHostedKeyboard(spacebarCorrection: true) { model, _ in
            _ = try caretDraft(model)
            model.secureInputOverrideForTesting = true
            model.flickSpacebar(.down)
            XCTAssertNil(model.draftCaret)
            XCTAssertNil(model.draftCaretPhonetics)
            model.secureInputOverrideForTesting = false
            for page in [KeyboardPage.english, .symbols1] {
                model.switchPage(page)
                XCTAssertFalse(model.canCorrectWithSpacebar)
            }
        }
    }

    func testGT2EmojiCatalogAndMemory() throws {
        XCTAssertEqual(EmojiCatalog.categories.map(\.title), ["表情", "手勢", "愛心", "物件", "動物", "符號"])
        XCTAssertTrue(EmojiCatalog.categories.allSatisfy { $0.emoji.count >= 20 })
        // The whole list, in order: writing an emoji in another way in the source must not change it.
        let list = EmojiCatalog.categories.map { $0.emoji.joined() }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(list.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "3b218e0c8322fdfc4a75e10b444c6b23b40ae3c8c4665b86886b232906092293")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "emoji-\(UUID().uuidString)"))
        let recents = EmojiRecents(defaults: defaults)
        recents.record("😀")
        recents.record("👍")
        recents.record("😀")
        XCTAssertEqual(recents.items, ["😀", "👍"])
        for emoji in EmojiCatalog.categories.flatMap(\.emoji) { recents.record(emoji) }
        XCTAssertEqual(recents.items.count, EmojiCatalog.recentsLimit)

        // Baseline: the keyboard already hosts SwiftUI, so the window and an empty hosting view come
        // first; only swapping the panel in is measured.
        let host = UIHostingController(rootView: AnyView(Color.clear.frame(width: 390)))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: GboardKeyboardMetrics.height))
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let before = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
        // Recents first, then every category in turn (the largest included); each is a new panel.
        let largest = try XCTUnwrap(EmojiCatalog.categories.max { $0.emoji.count < $1.emoji.count })
        var peak = 0.0
        for categoryID in ["recent"] + EmojiCatalog.categories.map(\.id) + [largest.id] {
            host.rootView = AnyView(LightweightEmojiPanel(recents: recents, colorScheme: .dark,
                                                          initialCategoryID: categoryID, onEmoji: { _ in },
                                                          onBackspace: {}, onClose: {})
                .frame(width: 390).id(categoryID))
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let now = try XCTUnwrap(IOSMemorySnapshot.current()).physFootprintMB
            print("[GT2] \(categoryID) phys_footprint delta \(String(format: "%.2f", now - before)) MB")
            peak = max(peak, now - before)
        }
        window.isHidden = true
        window.rootViewController = nil
        print("[GT2] emoji panel peak phys_footprint delta \(String(format: "%.2f", peak)) MB (largest \(largest.id), \(largest.emoji.count) emoji)")
        XCTAssertLessThanOrEqual(peak, 5.0, "emoji panel grew phys_footprint by \(peak) MB")
    }

    /// GT3: `?123` returns after common Chinese punctuation only; digits and ASCII stay.
    func testGT3SymbolsAutoReturnSet() {
        for symbol in ["，", "。", "？", "！", "「", "」", "（", "）", "…", "～"] {
            XCTAssertTrue(SymbolsAutoReturn.returns(after: symbol), symbol)
        }
        for symbol in ["1", "0", "-", "/", "@", "$", "."] {
            XCTAssertFalse(SymbolsAutoReturn.returns(after: symbol), symbol)
        }
        XCTAssertEqual(IdlePunctuation.symbols, ["，", "。", "？", "！", "…", "～", "「", "」", "（", "）"])
    }

    /// GT4: the non-composing Return title follows `returnKeyType`; composing stays 「確認」.
    func testGT4DynamicReturnKeyTitles() {
        XCTAssertEqual(TrialReturnKeyTitle.title(for: .search), "搜尋")
        XCTAssertEqual(TrialReturnKeyTitle.title(for: .go), "前往")
        XCTAssertEqual(TrialReturnKeyTitle.title(for: .send), "傳送")
        XCTAssertEqual(TrialReturnKeyTitle.title(for: .done), "完成")
        XCTAssertEqual(TrialReturnKeyTitle.title(for: .next), "下一欄")
        XCTAssertNil(TrialReturnKeyTitle.title(for: .default))
        XCTAssertNil(TrialReturnKeyTitle.title(for: nil))
        for type in [UIReturnKeyType.search, .google, .yahoo] {
            let search = KeyboardModel.returnKeyPresentation(composing: false, fieldType: type, showsFieldAction: true)
            XCTAssertEqual(search.content, .symbol("magnifyingglass", points: 17))
            XCTAssertTrue(search.usesAccent)
            XCTAssertEqual(search.accessibilityLabel, "搜尋")
            let hidden = KeyboardModel.returnKeyPresentation(composing: false, fieldType: type, showsFieldAction: false)
            XCTAssertEqual(hidden.content, .symbol("return", points: 16))
            XCTAssertEqual(hidden.accessibilityLabel, "搜尋")
        }
        for (type, title) in [(UIReturnKeyType.go, "前往"), (.next, "下一欄"), (.done, "完成"), (.send, "傳送"),
                              (.join, "加入"), (.route, "前往"), (.continue, "繼續")] {
            let action = KeyboardModel.returnKeyPresentation(composing: false, fieldType: type, showsFieldAction: true)
            XCTAssertEqual(action.content, .text(title))
            XCTAssertTrue(action.usesAccent)
            XCTAssertEqual(action.accessibilityLabel, title)
        }
    }

    /// GT5: left travel selects words in steps; release deletes whole words; a short drag none.
    func testGT5BackspaceSwipeWords() {
        XCTAssertEqual(BackspaceSwipeDelete.words(forTranslation: -5), 0)
        XCTAssertEqual(BackspaceSwipeDelete.words(forTranslation: 20), 0)
        XCTAssertEqual(BackspaceSwipeDelete.words(forTranslation: -20), 1)
        XCTAssertEqual(BackspaceSwipeDelete.words(forTranslation: -14 - 28 - 1), 2)
        XCTAssertEqual(BackspaceSwipeDelete.characterCount(toDelete: 1, before: "send the meeting notes "), 6)
        XCTAssertEqual(BackspaceSwipeDelete.characterCount(toDelete: 2, before: "send the meeting notes"), 13)
        XCTAssertEqual(BackspaceSwipeDelete.characterCount(toDelete: 2, before: "今天有，"), 3)
        XCTAssertEqual(BackspaceSwipeDelete.characterCount(toDelete: 9, before: "ab"), 2)
        XCTAssertEqual(BackspaceSwipeDelete.characterCount(toDelete: 0, before: "ab"), 0)
    }
}
