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
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                         keepsShownTextWhileEditing: true)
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
        XCTAssertEqual(Set([InlineDraftCoordinator.Mode.idle, .picking]).count, 2)
    }

    /// Composing spacebar glide & flick no-op (2026-12-22): while composing, sliding or flicking
    /// the spacebar in any direction does not edit text, move caret/focus, open the picker, drop keys,
    /// or fire glide haptics; tapping space / first tone still works, and `⌄` / grain taps open the picker.
    func testComposingSpacebarGlideAndFlickDoNothingAndKeepSpaceAndFirstTone() throws {
        let field = FakeHostField("前文")
        try withHostedKeyboard(hostProxy: field) { model, _ in
            let bridge = try XCTUnwrap(model.bridge)
            var haptics: [String] = []
            model.glideHapticObserverForTesting = { event, _ in haptics.append(event) }
            for ch in "rup wu0 u4" { model.press(ch == " " ? .space : .char(ch)) }
            _ = bridge.insertGenerated(["今天意"], ifBuffer: bridge.session.key2TextInput)
            model.update()
            XCTAssertTrue(model.isComposing)
            let markedBefore = bridge.session.markedText
            let keysBefore = bridge.session.buffer
            let writesBefore = field.writes.count
            XCTAssertEqual(InlineDraftAnchorBar.row(model: model, coordinator: model.inlineDraft), .sentence)

            // Horizontal slide while composing: must be a complete no-op.
            model.spacebarTouchDown()
            model.beginSpacebarGlide()
            XCTAssertFalse(model.isSpacebarGliding)
            model.glideCursor(by: -1)
            model.glideCursor(by: 1)
            model.glideCursor(by: -3)
            model.endSpacebarGlide()
            XCTAssertEqual(bridge.session.markedText, markedBefore)
            XCTAssertEqual(bridge.session.buffer, keysBefore)
            XCTAssertEqual(field.writes.count, writesBefore, "no host cursor move or edit while composing")
            XCTAssertEqual(model.inlineDraft.mode, .idle)
            XCTAssertEqual(model.inlineDraft.railView, .sentenceCandidates)
            XCTAssertNil(model.inlineDraft.selectedIndex)
            XCTAssertTrue(haptics.isEmpty, "no glide haptic while composing")
            XCTAssertTrue(model.isComposing)

            // Four-way flicks and held slides via SpacebarComposingTouch suppress release tap.
            for (dx, dy) in [(0.0, -18.0), (0.0, 18.0), (-18.0, 0.0), (18.0, 0.0), (-24.0, 4.0)] {
                var touch = SpacebarComposingTouch()
                touch.update(dx: dx, dy: dy)
                if touch.shouldTapOnRelease { model.press(.space) }
            }
            XCTAssertEqual(bridge.session.markedText, markedBefore)
            XCTAssertEqual(bridge.session.buffer, keysBefore)

            // Ordinary first-tone space still works normally.
            model.press(.char("u"))
            var tap = SpacebarComposingTouch()
            tap.update(dx: 3, dy: -2)
            XCTAssertTrue(tap.shouldTapOnRelease)
            model.press(.space)
            XCTAssertEqual(bridge.session.buffer, keysBefore + "u ")

            // `⌄` and grain tap still open the picker normally.
            model.inlineDraft.enterGrainEditing()
            model.inlineDraft.tapGrain(0)
            XCTAssertEqual(model.inlineDraft.mode, .picking)
            model.inlineDraft.collapse()
            model.press(.enter)
            XCTAssertFalse(model.isComposing)

            // Idle (not composing): spacebar cursor glide still moves the document cursor.
            let idleWritesBefore = field.writes.count
            model.spacebarTouchDown()
            model.beginSpacebarGlide()
            XCTAssertTrue(model.isSpacebarGliding)
            model.glideCursor(by: -1)
            model.glideCursor(by: 1)
            model.endSpacebarGlide()
            XCTAssertFalse(model.isSpacebarGliding)
            XCTAssertEqual(Array(field.writes.dropFirst(idleWritesBefore)), ["→-1", "→1"])
        }
    }

    /// DR19: grains are at least 30 pt
    /// (Chinese) or 38 pt (English, multi-character) wide and fill the 40 pt rail; the keyboard
    /// stays 270 pt. Spec 060 CK1: the rail has no confirm button of its own.
    func testDR19GrainEditingRailHitAreas() throws {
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

    /// SG1–SG2: when idle (not composing), the spacebar glide moves the document cursor with one
    /// `.medium` bump on start and one tick per later step, and stays silent with haptics off.
    func testSG1_SG2IdleSpacebarGlideMovesCursorWithOneImpactPerEvent() throws {
        let settings = IOSKey2TextSettings()
        let savedHaptics = settings.hapticsEnabled
        defer { settings.hapticsEnabled = savedHaptics }
        for haptics in [true, false] {
            settings.hapticsEnabled = haptics
            try withHostedKeyboard { model, _ in
                var impacts: [String] = []
                model.glideHapticObserverForTesting = { event, _ in impacts.append(event) }
                XCTAssertFalse(model.isComposing)
                model.spacebarTouchDown()
                model.beginSpacebarGlide()
                XCTAssertTrue(model.isSpacebarGliding)
                model.glideCursor(by: -1)
                model.glideCursor(by: -1)
                model.endSpacebarGlide()
                XCTAssertFalse(model.isSpacebarGliding)
                XCTAssertEqual(impacts, haptics ? ["start", "tick"] : [], "haptics \(haptics)")
            }
        }
        XCTAssertEqual(SpacebarGlideHapticStyle.defaultStyle, .mediumFirm, "Spec 061 GL2 default")
    }

    /// SG4: the side keys keep their Spec 060 widths; Spec 080 `EN` takes 36 + 4 pt (34 + 4 pt with the globe). It keeps
    /// `，` and `。` at least 30 pt and fits the longest Return title.
    func testSG4Row5WiderSpacebar() {
        for width: CGFloat in [375, 393, 402, 440] {
            let usable = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: width)
            let noGlobe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: false)
            XCTAssertEqual(noGlobe.spacebarWidth, usable - (46 + 34 + 34 + 58 + 16) + 17 - 40, accuracy: 1e-6)
            let globe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: true)
            XCTAssertEqual(globe.spacebarWidth, usable - (42 + 32 + 32 + 32 + 52 + 20) + 14 - 38, accuracy: 1e-6)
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
    private func withHostedKeyboard(hostProxy: FakeHostField? = nil,
                                    _ body: @MainActor (KeyboardModel, UIView) throws -> Void) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let parent = UIViewController()
        window.rootViewController = parent
        window.makeKeyAndVisible()
        let vc = KeyboardViewController()
        if let hostProxy { vc.hostProxyForTesting = hostProxy }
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

    /// GT1: trial switches persist independently; 「分段上字」 defaults on, 「打標點先不送出」 defaults off,
    /// and a stale `ios.trial1p1.spacebarCorrection` key on disk is safely ignored.
    func testGT1TrialSwitchesDefaultAndPersist() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "gt-\(UUID().uuidString)"))
        defaults.set(true, forKey: "ios.trial1p1.spacebarCorrection")
        let settings = GboardTrialSettings(defaults: defaults)
        XCTAssertEqual(GboardTrialFeature.allCases.count, 7)
        XCTAssertEqual(settings.snapshot, Set(GboardTrialFeature.allCases).subtracting([.punctuationStays]))
        XCTAssertTrue(settings.isEnabled(.segmentPrefixCommit))
        XCTAssertFalse(settings.isEnabled(.punctuationStays))
        settings.setEnabled(.segmentPrefixCommit, false)
        settings.setEnabled(.emojiPanel, false)
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.segmentPrefixCommit))
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.emojiPanel))
        XCTAssertEqual(GboardTrialSettings(defaults: defaults).snapshot.count, 4)
        XCTAssertTrue(GboardTrialFeature.allCases.allSatisfy { $0.defaultsKey.hasPrefix("ios.trial1p1.") })
    }

    func testOrdinaryTypingKeepsTheSentenceRailOnEveryKey() throws {
        try withHostedKeyboard { model, _ in
            let session = try XCTUnwrap(model.bridge?.session)
            var typed = ""
            for (keyIndex, key) in "rup wu0 wu0 fu4c;3".enumerated() {
                typed.append(key)
                model.press(key == " " ? .space : .char(key))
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

    func testLongDraftChipKeepsAllTextAndRevealsTheEndAfterDrag() {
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

    func testCandidateStripDoesNotUpdateWhileDraggingFromItsMargin() {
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

    func testUIKitProxyReplacesMarkedTextAndLeavesTheCaretAtTheEnd() throws {
        let (_, originalBridge, _, _) = try makeRail("e; y94 xj4", generated: "剛在陸")
        let field = FakeHostField("前文", after: "後文")
        let target = ProxyTarget(proxy: { field })
        let bridge = KeyboardBridge(session: originalBridge.session, target: target)
        bridge.syncMarkedText()
        XCTAssertEqual(field.lastMarkedSelection, NSRange(location: 3, length: 0))
        bridge.press(.enter)
        XCTAssertEqual(field.before, "前文剛在陸")
        XCTAssertEqual(field.text, "前文剛在陸後文")
        XCTAssertEqual(field.marked, "")
        XCTAssertEqual(field.sends, 1)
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
