import Foundation
import TaipoCore
@testable import TaipoIME
import TaipoIOSShared
import XCTest

extension InlineDraftCoordinator {
    /// `⌄` may have opened this character already; a second tap would close it.
    func openGridForTesting(_ index: Int) {
        if !(isPicking && selectedIndex == index) { tapGrain(index) }
    }
}

/// Spec 062 on iOS: the `⌄` expand key (CX1), the 「分段上字」 trial switch (TG1), the candidate
/// rail order with prefix words (TG2), picking on (CX2), and the draft strip reveal after a pick (RV1).
@MainActor
final class IOSSegmentPrefixRailTests: XCTestCase {
    private final class RecordingTarget: TextTarget {
        var text = ""
        var marked = ""
        func insert(_ string: String) { text += string }
        func setMarked(_ string: String) { marked = string }
        func unmark() { text += marked; marked = "" }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    private static let lexicon = Result { try Lexicon.bundled() }

    private func makeRail(_ keys: String, generated: [String], keepsPunctuation: Bool = false) throws
        -> (InlineDraftCoordinator, KeyboardBridge, RecordingTarget) {
        let decoder = try Decoder(lexicon: Self.lexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-062-ios-\(UUID().uuidString)/user.json"))
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                         keepPunctuationInComposition: { keepsPunctuation })
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        for ch in keys { bridge.press(ch == " " ? .space : .char(ch)) }
        if !generated.isEmpty { _ = bridge.insertGenerated(generated, ifBuffer: session.key2TextInput) }
        let rail = InlineDraftCoordinator()
        rail.attach(bridge: bridge, lexicon: decoder)
        rail.afterWrite = { [weak bridge, weak rail] in
            bridge?.syncMarkedText()
            rail?.sync()
        }
        rail.sync()
        return (rail, bridge, target)
    }

    /// CX1, trial on: `⌄` opens the first character that can be changed.
    func testCX1ExpandSkipsWhatCannotBeChanged() throws {
        let (rail, bridge, _) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉"])
        defer { withExtendedLifetime(bridge) {} }
        rail.keepsPickerOpen = { true }
        rail.expand()
        XCTAssertEqual(rail.selectedIndex, 0)
        XCTAssertTrue(rail.isPicking)
        rail.showSentenceCandidates()
        rail.expand()
        XCTAssertTrue(rail.isPicking, "again")
        rail.showSentenceCandidates()
        // The trial goes off while the answer is awaited: nothing opens on its own.
        var isOn = true, waiting = true
        rail.keepsPickerOpen = { isOn }
        rail.isAnswerPending = { waiting }
        rail.expand()
        isOn = false
        rail.sync()
        (isOn, waiting) = (true, false)
        rail.sync()
        XCTAssertFalse(rail.isPicking)
        rail.showSentenceCandidates()
        // Waiting for the answer, then the user opens another character: the first one does not take over.
        var isPending = true
        rail.isAnswerPending = { isPending }
        rail.expand()
        XCTAssertFalse(rail.isPicking)
        rail.tapGrain(3)
        rail.collapse()
        isPending = false
        rail.sync()
        XCTAssertFalse(rail.isPicking)
    }

    /// CX1, trial off: `⌄` shows the per-grain draft; with one grain left it opens that grain's grid at once.
    func testCX1ExpandShowsGrainsOrOpensTheOnlyGrain() throws {
        let (rail, bridge, _) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉", "我朋友黃智偉"])
        defer { withExtendedLifetime(bridge) {} }
        XCTAssertEqual(rail.railView, .sentenceCandidates)
        rail.expand()
        XCTAssertEqual(rail.railView, .grainEditing)
        XCTAssertEqual(rail.mode, .idle, "several grains: no grid yet")
        rail.showSentenceCandidates()
        XCTAssertEqual(rail.railView, .sentenceCandidates)

        let (one, oneBridge, _) = try makeRail("jo3", generated: ["偉", "尾"])
        defer { withExtendedLifetime(oneBridge) {} }
        one.expand()
        XCTAssertEqual(one.mode, .picking, "one grain: the homophone grid opens directly")
        XCTAssertEqual(one.selectedIndex, 0)
        XCTAssertTrue(one.grid.contains { $0.text == "煒" }, "\(one.grid.map(\.text).prefix(12))")
    }

    /// TG1: 「分段上字」 defaults off and persists; the other trial switches default on.
    func testTG1SegmentPrefixTrialDefaultsOff() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "tg-\(UUID().uuidString)"))
        let settings = GboardTrialSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled(.segmentPrefixCommit))
        XCTAssertFalse(GboardTrialFeature.segmentPrefixCommit.defaultEnabled)
        XCTAssertEqual(GboardTrialFeature.segmentPrefixCommit.displayTitle, "分段上字")
        XCTAssertTrue(GboardTrialFeature.allCases.filter { $0 != .segmentPrefixCommit }.allSatisfy(settings.isEnabled))
        settings.setEnabled(.segmentPrefixCommit, true)
        XCTAssertTrue(GboardTrialSettings(defaults: defaults).isEnabled(.segmentPrefixCommit))
        XCTAssertTrue(GboardTrialFeature.segmentPrefixCommit.defaultsKey.hasPrefix("ios.trial1p1."))
    }

    /// TG2: sentence #1, the prefix words longest first, the other sentences, the first character and its
    /// homophones, each text once; a lock sends nothing
    /// to the host, and Enter sends the whole sentence once.
    func testTG2RailOrderAndLock() throws {
        typealias Slot = InlineDraftAnchorBar.CandidateSlot
        func prefix(_ text: String, inside: Bool = false, replaces: Bool = false) -> SegmentPrefixCandidate {
            SegmentPrefixCandidate(text: text, tailText: "", keyCount: 1, replacesFirstCharacter: replaces, isInsideWord: inside, revision: 0)
        }
        XCTAssertEqual(InlineDraftAnchorBar.candidateSlots(
            sentences: ["a", "b", "c"], prefixes: [prefix("xyz"), prefix("xy"), prefix("x", inside: true), prefix("w", replaces: true)], fixCount: 0),
            [Slot.sentence(0), .prefix(0), .prefix(1), .sentence(1), .sentence(2), .prefix(2), .prefix(3)])
        XCTAssertEqual(InlineDraftAnchorBar.candidateSlots(sentences: ["a", "x", "c"], prefixes: [prefix("x")], fixCount: 0),
                       [Slot.sentence(0), .prefix(0), .sentence(2)], "a text is offered once")
        XCTAssertEqual(InlineDraftAnchorBar.candidateSlots(sentences: ["a", "b", "c"], prefixes: [], fixCount: 1),
                       [Slot.sentence(0), .sentence(1), .sentence(2), .fix(0)], "trial off: unchanged")

        // The owner's sentence: the whole sentence, then its first words, longest first.
        let sentence = "今天下班之後可以一起去 bar"
        let words = try makeRail("rup wu0 vu8410 5 c.4dk3u3u fu3fm4bar", generated: [sentence]).1.session.segmentPrefixCandidates()
        let shown = InlineDraftAnchorBar.candidateSlots(sentences: [sentence], prefixes: words, fixCount: 0).map { slot in
            if case let .prefix(index) = slot { words[index].text } else { sentence }
        }
        XCTAssertEqual(shown, [sentence, "今天下班之後", "今天下班", "今天", "今"])

        let (rail, bridge, target) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉", "我朋友黃智偉"])
        let prefixes = bridge.session.segmentPrefixCandidates()
        XCTAssertEqual(prefixes.map(\.text), ["我朋友黃", "我朋友", "我"])
        XCTAssertEqual(InlineDraftAnchorBar.prefixLabel(prefixes[0]), "鎖住「我朋友黃」")
        let homophones = rail.homophones(of: try XCTUnwrap(bridge.session.firstSegmentCharacter))
        let homophone = try XCTUnwrap(bridge.session.segmentHomophoneCandidates(homophones).first)
        XCTAssertEqual(InlineDraftAnchorBar.prefixLabel(homophone), "第一個字改成「\(homophone.text)」並鎖住")

        XCTAssertTrue(bridge.lockSegment(prefixes[0]))
        rail.sync()
        XCTAssertEqual(target.text, "")
        XCTAssertEqual(target.marked, "我朋友黃志偉")
        XCTAssertEqual(bridge.session.candidates.first?.text, "志偉")
        let request = try XCTUnwrap(bridge.session.segmentForcedDecodeRequest)
        XCTAssertTrue(bridge.insertForcedContinuations(["志瑋"], for: request))
        XCTAssertEqual(target.marked, "我朋友黃志偉", "a different result is only the next candidate")
        bridge.press(.enter)
        XCTAssertEqual(target.text, "我朋友黃志偉")
    }

    /// CX2: with the trial on a pick goes on to the next character, the last one stays open, and `⌃`
    /// closes; one editable character, or the trial off, collapses.
    func testCX2PickGoesOnToTheNextCharacter() throws {
        let (rail, bridge, target) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉"])
        rail.keepsPickerOpen = { true }
        XCTAssertTrue(bridge.lockSegment(try XCTUnwrap(bridge.session.allSegmentPrefixes.last)))
        rail.sync()
        var finished = 0
        rail.onPickedLast = { finished += 1 }
        rail.expand()
        rail.openGridForTesting(4)
        XCTAssertEqual(rail.selectedGrain?.text, "志")
        rail.pick("智")
        XCTAssertEqual(target.marked, "我朋友黃智偉", "a locked character can be changed")
        XCTAssertEqual(rail.mode, .picking)
        XCTAssertEqual(rail.selectedIndex, 5, "the next character")
        XCTAssertEqual(finished, 0)
        rail.pick("瑋")
        XCTAssertEqual(target.marked, "我朋友黃智瑋")
        XCTAssertEqual(finished, 1, "CX3: the last character ends the edit")
        XCTAssertEqual(rail.mode, .idle)
        XCTAssertEqual(rail.railView, .sentenceCandidates)
        XCTAssertEqual(target.text, "")
        bridge.press(.enter)
        XCTAssertEqual(target.text, "我朋友黃智瑋")

        let (one, oneBridge, _) = try makeRail("jo3", generated: ["偉"])
        defer { withExtendedLifetime(oneBridge) {} }
        one.keepsPickerOpen = { true }
        var oneFinished = 0
        one.onPickedLast = { oneFinished += 1 }
        one.expand()
        one.pick("瑋")
        XCTAssertEqual(one.mode, .idle)
        XCTAssertEqual(oneFinished, 1, "the only character is the last one")

        // 「？」 is the last one: the pick before it does not end the edit.
        let (mark, markBridge, markTarget) = try makeRail("jo3", generated: ["偉"], keepsPunctuation: true)
        markBridge.press(.punctuation("？"))
        mark.sync()
        XCTAssertEqual(markTarget.marked, "偉？")
        mark.keepsPickerOpen = { true }
        mark.onPickedLast = { XCTFail("not the end") }
        mark.expand()
        mark.pick("瑋")
        XCTAssertEqual(markTarget.marked, "瑋？")
        XCTAssertTrue(mark.isPicking, "nothing to the right can be changed: it stays")
        XCTAssertEqual(mark.selectedIndex, 0)

        let (off, offBridge, _) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉"])
        defer { withExtendedLifetime(offBridge) {} }
        off.onPickedLast = { XCTFail("trial off: nothing is sent") }
        off.expand()
        off.tapGrain(4)
        off.pick("智")
        XCTAssertEqual(off.mode, .idle, "trial off: collapses as before")
        off.tapGrain(5)
        off.pick("瑋")
    }

    // MARK: TG8

    /// The sentence, then `words` prefix words, then other chips.
    private func strip(_ texts: [String], width: CGFloat, trial: Bool = true, words: Int = 2) -> ChipStripScrollView {
        let strip = ChipStripScrollView(layout: .row)
        strip.frame = CGRect(x: 0, y: 0, width: width, height: 44)
        strip.offer(texts.enumerated().map { i, text in
            ChipItem(text: text, style: i == 0 ? .accent : trial ? .prefix : .normal, accessibilityID: nil, yieldsToNext: trial && i == 0 ? words : 0)
        })
        strip.layoutIfNeeded()
        return strip
    }

    /// The visible rail on a 375 pt and a 402 pt wide phone (`testTG8OwnersSentence` prints both).
    private static let railWidths: [CGFloat] = [259, 286]

    /// TG8: next to a long sentence the longest prefix word is whole on screen without scrolling and a part of the
    /// second one shows; the tap and VoiceOver still get the complete sentence.
    func testTG8LongSentenceLeavesThePrefixWordsOnScreen() {
        let rails = [["剛剛活出 reass 看到這個一項羽", "剛剛活出 reass", "剛剛活出", "剛剛"],
                     ["今天下班之後可以一起去 bar", "今天下班之後", "今天下班", "今天"],
                     ["今天下單可以一起去 bar", "今天下單可以", "今天下單", "今天"],
                     ["今天下午三點我們要在會議室討論下一季的產品計畫和預算", "今天下午三", "今天下午", "今天"]]
        for rail in rails {
            let sentence = rail[0]
            for width in Self.railWidths {
                let strip = strip(rail, width: width)
                let first = strip.chips[0], second = strip.chips[1]
                XCTAssertEqual(strip.contentOffset, .zero)
                XCTAssertTrue(strip.bounds.contains(second.frame), "\(second.frame) in \(strip.bounds)")
                XCTAssertGreaterThan(width - strip.chips[2].frame.minX, 12, "the second prefix word shows")
                XCTAssertLessThanOrEqual(first.frame.width, width / 2)
                XCTAssertGreaterThanOrEqual(first.frame.width, 44)
                XCTAssertTrue(first.isTagged, "「整句」")
                XCTAssertTrue(first.drawnText.isEmpty || (first.drawnText.first == "…" && first.drawnText.last == sentence.last), first.drawnText)
                let parts = first.partFrames
                XCTAssertGreaterThanOrEqual(parts.tag.minX, 6)
                XCTAssertLessThanOrEqual(parts.tag.maxX, first.frame.width - 6)
                XCTAssertLessThanOrEqual((first.drawnText as NSString).size(withAttributes: [.font: first.font]).width, first.drawnText.isEmpty ? 0 : parts.text.width + 0.5)
                if !first.drawnText.isEmpty { XCTAssertGreaterThan(parts.text.minX, parts.tag.maxX) }
                print("[IOS_062_TG8] \(width) \(first.drawnText) \(first.frame.width) | \(second.frame) | \(strip.chips[2].frame)")
                var tapped: [String] = []
                strip.onTap = { tapped.append($1) }
                strip.chipTouchBegan(first)
                strip.chipTouchEnded(first, travel: 0)
                XCTAssertEqual(tapped, [sentence])
                XCTAssertEqual(first.item.text, sentence)
                XCTAssertEqual(first.accessibilityLabel, sentence)
                XCTAssertEqual(Array(strip.chips.map(\.drawnText).dropFirst()), Array(rail.dropFirst()), "only the first one")
                XCTAssertFalse(strip.chips.dropFirst().contains(where: \.isTagged))
            }
        }
    }

    /// TG8: the longest prefix word always fits whole; a third of the rail is enough for the sentence when that
    /// shows more of the second one; the sentence keeps at least 44 pt and is never shortened without need.
    func testTG8WidthRules() {
        func width(_ full: CGFloat, _ next: CGFloat...) -> CGFloat { ChipStripScrollView.firstChipWidth(full: full, next: next, visible: 300) }
        XCTAssertEqual(width(144, 100, 94), 144, "44 pt of the second one show: full length")
        XCTAssertEqual(width(145, 100, 80), 108, "only as short as the second one needs")
        XCTAssertEqual(width(145, 100, 94), 100, "a third")
        XCTAssertEqual(width(90, 170, 94), 90, "already under a third")
        XCTAssertEqual(width(400, 200, 94), 94, "the longest one must fit")
        XCTAssertEqual(width(400, 290, 94), 44)
        XCTAssertEqual(width(138, 120, 30), 138, "138 + 6 + 120 + 6 + 30 = 300: a short second one fits whole")
        XCTAssertEqual(width(144, 120, 30), 138, "only as short as that needs")
        XCTAssertEqual(width(200, 94), 200, "both fit exactly")
        XCTAssertEqual(width(201, 94), 150, "half")
        XCTAssertEqual(width(120, 200), 94, "under half: only as much as needed")
        XCTAssertEqual(width(400, 200), 94)
        XCTAssertEqual(width(400, 290), 44)
        XCTAssertEqual(ChipStripScrollView.firstChipWidth(full: 400, next: [], visible: 300), 400)
    }

    /// TG8: a short sentence, a sentence alone, and every list with the trial off are laid out as before.
    func testTG8NothingElseMoves() {
        let long = "剛剛活出 reass 看到這個一項羽"
        for (texts, trial) in [(["我朋友黃", "我朋友", "我"], true), ([long], true), ([long, "剛剛活出", "剛剛"], false)] {
            let strip = strip(texts, width: 315, trial: trial)
            var x: CGFloat = 0
            for (chip, text) in zip(strip.chips, texts) {
                let w = max(44, ceil((text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 17.5)]).width) + 24)
                XCTAssertEqual(chip.frame, CGRect(x: x, y: 0, width: w, height: 44), text)
                XCTAssertEqual(chip.drawnText, text)
                XCTAssertFalse(chip.isTagged)
                x += w + 6
            }
            XCTAssertEqual(strip.contentSize.width, x - 6)
        }
    }

    /// TG8: the cut never falls inside an emoji or an English word that can stay whole.
    func testTG8CutsBetweenWholeCharacters() {
        let font = UIFont.systemFont(ofSize: 17.5, weight: .semibold)
        func tails(_ text: String) -> Set<String> {
            var cuts = [text.startIndex]
            for i in text.indices.dropFirst() {
                let a = text[text.index(before: i)], b = text[i]
                if !(a.isASCII && a.isLetter && b.isASCII && b.isLetter) { cuts.append(i) }
            }
            return Set(cuts.dropFirst().map { text[$0...].trimmingCharacters(in: .whitespaces) })
        }
        for text in ["剛剛活出 reass 看到這個一項羽", "我👨‍👩‍👧‍👦今天👍🏽去🇹🇼玩水👩🏽‍💻很開心喔", "請把 feature branch merge 回去再跑 test"] {
            let tails = tails(text)
            var last = 0
            for width in stride(from: CGFloat(60), through: 240, by: 7) {
                let end = ChipStripScrollView.ending(of: text, toWidth: width, font: font)
                XCTAssertLessThanOrEqual((end as NSString).size(withAttributes: [.font: font]).width, width)
                XCTAssertTrue(end.first == "…" && tails.contains(String(end.dropFirst())), "\(width): \(end)")
                XCTAssertGreaterThanOrEqual(end.count, last)
                last = end.count
            }
        }
        XCTAssertEqual(ChipStripScrollView.ending(of: "今天下班之後可以一起去 bar", toWidth: 50, font: font), "…bar")
        XCTAssertEqual(ChipStripScrollView.ending(of: "我們要做 internationalization", toWidth: 100, font: font), "", "no half word")
        XCTAssertEqual(ChipStripScrollView.ending(of: "今天", toWidth: 5, font: font), "", "only the tag")
    }

    /// TG8: a finger on the shortened sentence while the list changes: the shown list stays until it lifts.
    func testTG8HeldShortenedSentence() {
        let sentence = "剛剛活出 reass 看到這個一項羽"
        let strip = strip([sentence, "剛剛"], width: 315, words: 1)
        strip.bindsTapAtPress = true
        var fired: [String] = []
        strip.onTap = { fired.append($1) }
        let chip = strip.chips[0], frame = chip.frame, drawn = chip.drawnText
        strip.chipTouchBegan(chip)
        strip.offer([ChipItem(text: "別的", style: .accent, accessibilityID: nil)])
        strip.layoutIfNeeded()
        XCTAssertEqual(strip.chips.count, 2)
        XCTAssertEqual(chip.frame, frame)
        XCTAssertEqual(chip.drawnText, drawn)
        strip.chipTouchEnded(chip, travel: 0)
        XCTAssertEqual(fired, [sentence])
        strip.layoutIfNeeded()
        XCTAssertEqual(strip.chips.map(\.drawnText), ["別的"])
    }

    /// RV1: after a pick in the middle the strip reveals the changed grain, not the end; a new key
    /// ends that and the strip follows the end again.
    func testRV1RevealFollowsThePickedGrain() throws {
        XCTAssertEqual(DraftGrainScrollView.revealIndex(selected: nil, saved: 2, count: 6), 2)
        XCTAssertEqual(DraftGrainScrollView.revealIndex(selected: 4, saved: 2, count: 6), 4)
        XCTAssertEqual(DraftGrainScrollView.revealIndex(selected: nil, saved: nil, count: 6), 5)
        XCTAssertNil(DraftGrainScrollView.revealIndex(selected: nil, saved: nil, count: 0))

        let (rail, bridge, _) = try makeRail("ji3q/6u.3cj;654jo3", generated: ["我朋友黃志偉"])
        rail.expand()
        let index = try XCTUnwrap(rail.tokens.firstIndex { $0.text == "黃" })
        rail.tapGrain(index)
        rail.pick(try XCTUnwrap(rail.grid.first { $0.text == "皇" } ?? rail.grid.first).text)
        XCTAssertEqual(rail.justSavedIndex, index, "the strip reveals the changed grain")
        bridge.press(.char("u"))
        rail.sync()
        XCTAssertNil(rail.justSavedIndex, "a new key: back to following the end")
    }

    /// LT1 (simulator, engine level, not the keyboard extension): the footprint the first forced
    /// decode adds after a plain decode (output tokenizer + one encoder pass cache), and its latency.
    /// Prints `[IOS_062_MEM]`; the real keyboard number still needs a device run.
    func testLT1ForcedDecodeFootprintDelta() throws {
        _ = try requireBundledKey2TextV4()
        let engine = IOSKey2TextEngine(settings: nil)
        try XCTSkipUnless(engine.isModelBundled, "no bundled model")
        _ = engine.convertSync(keys: "ji3q/6u.3cj;654jo3", beamSize: 2, timeout: 15)
        let before = iosPhysFootprintMiB()
        let started = Date()
        let suffixes = engine.decodeWithForcedPrefixSync(keys: "ji3q/6u.3cj;654jo3", softKeys: nil,
                                                         forcedPrefix: "我朋友黃志", timeout: 15)
        let coldMs = Date().timeIntervalSince(started) * 1000
        let after = iosPhysFootprintMiB()
        let warmStart = Date()
        _ = engine.decodeWithForcedPrefixSync(keys: "ji3q/6u.3cj;654jo3", softKeys: nil, forcedPrefix: "我朋友", timeout: 15)
        let warmMs = Date().timeIntervalSince(warmStart) * 1000
        print(String(format: "[IOS_062_MEM] before_mb=%.2f after_first_forced_mb=%.2f delta_mb=%.2f cold_ms=%.1f warm_ms=%.1f suffixes=%@",
                     before, after, after - before, coldMs, warmMs, (suffixes ?? []).joined(separator: "|")))
        XCTAssertEqual(suffixes?.first, "偉")
        XCTAssertLessThan(after - before, 20, "the forced decode adds a tokenizer and one cache, not a second model")
        engine.unload()
    }
}
