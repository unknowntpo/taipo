import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
@testable import TaipoKey2Text
import TaipoVoiceIPC
import UIKit
import XCTest

/// Spec 065 Behavior 10 on the real keyboard controller and model: the host makes the field of the draft a password
/// field and tells the keyboard nothing. Whatever comes next finds out first, and writes only the key just pressed.
@MainActor
final class IOSSecureFieldTests: XCTestCase {
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let settings = IOSKey2TextSettings()
    private let trials = GboardTrialSettings()
    private static let features: [GboardTrialFeature] = [.segmentPrefixCommit, .backspaceSwipeDelete, .emojiPanel, .symbolsAutoReturn]
    private var saved: (key2Text: Bool, english: Bool, trials: [Any?])!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.key2textEnabled, settings.enKey2TextEnabled,
                 Self.features.map { IOSAppGroup.defaults.object(forKey: $0.defaultsKey) })
        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
    }

    override func tearDown() async throws {
        close()
        KeyboardModel.voiceStoreForTesting = nil
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.key2textEnabled = saved.key2Text
        settings.enKey2TextEnabled = saved.english
        for (feature, value) in zip(Self.features, saved.trials) { IOSAppGroup.defaults.set(value, forKey: feature.defaultsKey) }
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
    }

    private func close() {
        if vc != nil, window?.isHidden == false {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        vc = nil
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    // MARK: - The keyboard with a draft

    private enum Draft {
        /// 「我朋友」 on the Zhuyin page.
        case zhuyin
        /// The same, with the grid of the first character open.
        case picker
        /// The same, after a pick that can be undone.
        case picked
        /// `hello` on the English page.
        case english
        /// Nothing: the field shows its own text.
        case none
    }

    private func open(_ field: FakeHostField, _ draft: Draft, trial: Bool = true) throws -> KeyboardModel {
        let engine = KeyboardModel.key2TextEngine
        try XCTSkipUnless(engine.isModelBundled, "no bundled model")
        close()
        for feature in Self.features { trials.setEnabled(feature, trial) }
        engine.clearMemoryWarningHoldForNextComposition()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        vc = KeyboardViewController()
        // No override of the secure flag: the keyboard asks this field.
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(draft == .english ? .english : .zhuyin)
        switch draft {
        case .none: break
        case .english:
            for key in "hello" { model.typeEnglishCharacter(String(key)) }
            try XCTSkipUnless(model.isEnglishComposing, "no English model")
        case .zhuyin, .picker, .picked:
            for key in "ji3q/6u.3" { model.press(.char(key)) }
            // The answer is given by hand; the model's own one must not come in later.
            engine.cancelPending()
            // False when the rule engine shows this text already: the answer counts all the same.
            _ = model.bridge?.insertGenerated(["我朋友"], ifBuffer: "ji3q/6u.3")
            XCTAssertEqual(model.bridge?.session.hasGeneratedForCurrentBuffer, true)
            model.update()
            XCTAssertEqual(field.marked, "我朋友")
            if draft == .zhuyin { break }
            model.inlineDraft.openGridForTesting(0)
            XCTAssertTrue(model.inlineDraft.isPicking)
            if draft == .picker { break }
            model.inlineDraft.pick("窩")
            XCTAssertEqual(field.marked, "窩朋友")
            XCTAssertTrue(model.inlineDraft.canUndo)
        }
        return model
    }

    private func assertNothingIsKept(_ model: KeyboardModel, _ what: String) {
        XCTAssertTrue(model.isSecureInput, what)
        XCTAssertFalse(model.isDraftOpen, what)
        XCTAssertEqual(model.bridge?.session.buffer, "", what)
        XCTAssertFalse(model.inlineDraft.isPicking || model.inlineDraft.canUndo, what)
        XCTAssertNil(model.recomputeForTesting, what)
        XCTAssertEqual(model.touchBufferForTesting.softKeys.count, 0, what)
        XCTAssertEqual(model.englishWordChips, [], what)
        XCTAssertEqual(model.candidates, [], what)
    }

    // MARK: - DF13: every way in

    private struct Way {
        let name: String, draft: Draft, keys: [String], writesInOrdinaryField: Bool
        /// Runs in the ordinary field and returns what is done after it became a password field.
        let prepare: (KeyboardModel) throws -> () -> Void

        /// `keys`: what the user pressed, and all that may go into the password field.
        init(_ name: String, _ draft: Draft = .zhuyin, keys: [String] = [], writes: Bool = false,
             _ prepare: @escaping (KeyboardModel) throws -> () -> Void) {
            self.name = name
            self.draft = draft
            self.keys = keys
            self.prepare = prepare
            writesInOrdinaryField = writes || !keys.isEmpty
        }
    }

    private static let geometry = [KeyGeometry(char: "u", frame: PanelRect(x: 0, y: 0, width: 40, height: 40))]
    private static let resolution = TouchResolution(key: "u", geometricKey: "u", wasAdapted: false)

    /// `KeyboardSourceTests` (DF13) reads the names here: a new function of the keyboard without a row fails there.
    private static let keyWays: [Way] = [
        Way("resolveZhuyinTouch") { m in { _ = m.resolveZhuyinTouch(x: 20, y: 20, keys: geometry, keyboardWidth: 402) } },
        Way("fingersLand") { m in { _ = m.fingersLand() } },
        Way("beginKeyTouch") { m in { _ = m.beginKeyTouch(landed: m.fingersLand()) } },
        Way("commitResolvedZhuyinTouch", keys: ["u"]) { m in { m.commitResolvedZhuyinTouch(resolution) } },
        Way("resolveEnglishTouch", .english) { m in { _ = m.resolveEnglishTouch(x: 20, y: 20, keys: geometry, keyboardWidth: 402) } },
        Way("commitResolvedEnglishTouch", .english, keys: ["u"]) { m in { m.commitResolvedEnglishTouch(resolution) } },
        Way("typeEnglishCharacter", .english, keys: ["x"]) { m in { m.typeEnglishCharacter("x") } },
        Way("press", keys: ["u"]) { m in { m.press(.char("u")) } },
        Way("press", keys: ["\n"]) { m in { m.press(.enter) } },
        Way("press", keys: ["⌫"]) { m in { m.press(.backspace) } },
        // The finger went down in the ordinary field: nothing of it goes into the password field.
        Way("holdBackspace", .none, writes: true) { m in
            let origin = m.beginKeyTouch(landed: m.fingersLand())
            return { _ = m.holdBackspace(from: origin) }
        },
        Way("holdBackspace", writes: true) { m in
            let origin = m.beginKeyTouch(landed: m.fingersLand())
            return { _ = m.holdBackspace(from: origin) }
        },
        Way("holdBackspace", .english, writes: true) { m in
            let origin = m.beginKeyTouch(landed: m.fingersLand())
            return { _ = m.holdBackspace(from: origin) }
        },
        Way("pressPunctuation", keys: ["，"]) { m in { m.pressPunctuation("，") } },
        Way("insertDirect", keys: ["1"]) { m in { m.insertDirect("1") } },
        Way("insertDirect", .english, keys: ["1"]) { m in { m.insertDirect("1") } },
        Way("pressDirectBackspace", keys: ["⌫"]) { m in { m.pressDirectBackspace() } },
        Way("pressDirectBackspace", .english, keys: ["⌫"]) { m in { m.pressDirectBackspace() } },
        Way("pressDirectSpace", .english, keys: [" "]) { m in { m.pressDirectSpace() } },
        Way("pressDirectReturn", keys: ["\n"]) { m in { m.pressDirectReturn() } },
        Way("pressDirectReturn", .english, keys: ["\n"]) { m in { m.pressDirectReturn() } },
        Way("insertEmoji", keys: ["😀"]) { m in { m.insertEmoji("😀") } },
        Way("insertIdlePunctuation", keys: ["，"]) { m in { m.insertIdlePunctuation("，") } },
        Way("insertSymbol", keys: ["1"]) { m in { m.insertSymbol("1") } },
        Way("glideCursor", .none, keys: ["→1"]) { m in { m.glideCursor(by: 1) } },
        Way("spacebarTouchDown") { m in { m.spacebarTouchDown() } },
        Way("beginSpacebarGlide") { m in { m.beginSpacebarGlide() } },
        Way("endSpacebarGlide") { m in m.beginSpacebarGlide(); return { m.endSpacebarGlide() } },
        Way("backspaceSwipe", .none, writes: true) { m in { m.backspaceSwipe(words: 1, ended: true) } },
        Way("popupSelectionStepped") { m in { m.popupSelectionStepped() } },
    ]

    private static let draftWays: [Way] = [
        Way("tap", writes: true) { m in { m.tap(0) } },
        Way("tap", .english, writes: true) { m in { m.tap(0) } },
        Way("tapCandidate", writes: true) { m in
            let text = try XCTUnwrap(m.candidates.first)
            return { m.tapCandidate(snapshotIndex: 0, text: text) }
        },
        Way("tapCurrentDraft", writes: true) { m in
            let origin = try XCTUnwrap(m.currentDraftTapOrigin)
            return { m.tapCurrentDraft(from: origin) }
        },
        Way("tapSegmentPrefix") { m in
            let prefix = try XCTUnwrap(m.segmentPrefixes.first)
            return { m.tapSegmentPrefix(prefix) }
        },
        Way("applyForcedDecode") { m in
            m.tapSegmentPrefix(try XCTUnwrap(m.segmentPrefixes.first))
            KeyboardModel.key2TextEngine.cancelPending()
            let request = try XCTUnwrap(m.bridge?.session.segmentForcedDecodeRequest)
            return { m.applyForcedDecode(["碰有"], for: request) }
        },
        // Spec 043 KX56: the answer for the syllable that Backspace opened.
        Way("applyForcedDecode", writes: true) { m in
            m.press(.backspace)
            KeyboardModel.key2TextEngine.cancelPending()
            let request = try XCTUnwrap(m.bridge?.session.backspaceForcedDecodeRequest)
            return { m.applyForcedDecode(["有"], for: request) }
        },
        Way("applyPauseConversion", writes: true) { m in
            let origin = try XCTUnwrap(m.currentDraftTapOrigin)
            let keys = try XCTUnwrap(m.bridge?.session.key2TextInput)
            let result = IOSKey2TextConversion(keys: keys, candidates: [.init(text: "我彭友", score: 0)],
                                               latencyMs: 0, footprintMiB: 0, beamSize: 1)
            return { m.applyPauseConversion(result, from: origin) }
        },
        Way("finishInlineRecompute", .picked) { m in
            KeyboardModel.key2TextEngine.cancelPending()
            let request = try XCTUnwrap(m.recomputeForTesting)
            return { m.finishInlineRecompute(["碰有"], for: request) }
        },
        Way("tapEnglishWordChip", .english, writes: true) { m in { m.tapEnglishWordChip("hello") } },
        Way("enterGrainEditing") { m in { m.inlineDraft.enterGrainEditing() } },
        Way("expand") { m in { m.inlineDraft.expand() } },
        Way("showSentenceCandidates", .picker) { m in { m.inlineDraft.showSentenceCandidates() } },
        Way("tapGrain") { m in { m.inlineDraft.tapGrain(0) } },
        Way("pickReading", .picker) { m in
            m.inlineDraft.askNext = { $1(nil) }
            let reading = try XCTUnwrap(m.inlineDraft.readings.last)
            return { m.inlineDraft.pickReading(reading) }
        },
        Way("cellPressChanged", .picker) { m in
            m.inlineDraft.cellPressChanged(true)
            return { m.inlineDraft.cellPressChanged(false) }
        },
        Way("turnPage", .picker) { m in { m.inlineDraft.turnPage(by: 1) } },
        Way("showOnlyCharacters", .picker) { m in { m.inlineDraft.showOnlyCharacters(true) } },
        Way("pick", .picker, writes: true) { m in { m.inlineDraft.pick("窩") } },
        Way("confirm", .picker, writes: true) { m in { m.inlineDraft.confirm() } },
        Way("deleteSelected", .picker, writes: true) { m in { m.inlineDraft.deleteSelected() } },
        Way("undo", .picked, writes: true) { m in { m.inlineDraft.undo() } },
    ]

    private static let otherWays: [Way] = [
        Way("toggleEmojiPanel") { m in { m.toggleEmojiPanel() } },
        Way("switchPage") { m in { m.switchPage(.symbols1) } },
        Way("toggleZhuyinEnglish") { m in { m.toggleZhuyinEnglish() } },
        Way("toggleVisualLead") { m in { m.toggleVisualLead() } },
        Way("tapShift", .english) { m in { m.tapShift() } },
        Way("toggleUsage") { m in { m.toggleUsage(); m.toggleUsage() } },
        Way("voiceKey") { m in { m.voiceKey() } },
        Way("finishVoice") { m in { m.finishVoice() } },
        Way("cancelVoice") { m in { m.cancelVoice() } },
        Way("insertResult") { m in { m.insertResult() } },
        Way("previewUpdated") { m in { m.previewUpdated() } },
        Way("resultReady") { m in { m.resultReady() } },
        Way("dismissBanner") { m in { m.dismissBanner() } },
        Way("appeared") { m in { m.appeared() } },
        Way("refreshStatus") { m in { m.refreshStatus() } },
        Way("hostChanged") { m in { m.hostChanged() } },
        Way("hostSelectionChanged") { m in { m.hostSelectionChanged() } },
        Way("handleMemoryWarning") { m in { m.handleMemoryWarning() } },
        Way("disappeared", writes: true) { m in { m.disappeared(commitToHost: true) } },
        Way("disappeared", .english, writes: true) { m in { m.disappeared(commitToHost: true) } },
    ]

    private func check(_ ways: [Way]) throws {
        for way in ways {
            // Control: the same steps in a field that stays ordinary.
            if way.writesInOrdinaryField {
                let field = FakeHostField("前文 one two")
                let act = try way.prepare(open(field, way.draft))
                let before = field.writes.count + field.sends
                act()
                XCTAssertGreaterThan(field.writes.count + field.sends, before, "control: \(way.name) \(way.draft)")
            }
            // The host has an identifier, never had one, or lost it with the change: then a key waits for it.
            for identifier in ["own", "none", "lost"] {
                let what = "\(way.name), \(way.draft), identifier \(identifier)"
                let field = FakeHostField("前文 one two", id: identifier == "none" ? nil : UUID())
                let model = try open(field, way.draft)
                let act = try way.prepare(model)
                let before = (writes: field.writes.count, sends: field.sends, marked: field.marked)
                field.isSecureTextEntry = true
                if identifier == "lost" { field.id = nil }
                XCTAssertFalse(model.isSecureInput, "\(what): not told yet")
                act()
                run(0.45)
                XCTAssertEqual(Array(field.writes.dropFirst(before.writes)), way.keys, what)
                let sends = way.keys.filter { $0 != "⌫" && !$0.hasPrefix("→") }.count
                XCTAssertEqual(field.sends - before.sends, sends, what)
                if sends == 0 { XCTAssertEqual(field.marked, before.marked, "\(what): the host keeps what it shows") }
                assertNothingIsKept(model, what)
                model.hostChanged()
                run(0.15)
                XCTAssertEqual(field.writes.count, before.writes + way.keys.count, "\(what), told later")
            }
        }
    }

    func testDF13NoKeyPutsTheDraftIntoAPasswordField() throws {
        _ = try requireBundledKey2TextV4()
        try check(Self.keyWays)
    }
    func testDF13NoTapPutsTheDraftIntoAPasswordField() throws {
        _ = try requireBundledKey2TextV4()
        try check(Self.draftWays)
    }
    func testDF13NoOtherEventPutsTheDraftIntoAPasswordField() throws {
        _ = try requireBundledKey2TextV4()
        try check(Self.otherWays)
    }

    // MARK: - DF18: the same table, and no field to write to

    /// The host lost the field of the draft and the wait is over. Every way in of the tables above runs once. None sends, none
    /// ends the draft; back in the field one ✓ sends what is shown, once, and no line break.
    private func checkWithoutAField(_ ways: [Way]) throws {
        for way in ways where way.draft != .none {
            let what = "\(way.name), \(way.draft), \(way.keys)"
            let field = FakeHostField("前文"), nowhere = FakeHostField(id: nil)
            let model = try open(field, way.draft)
            let act = try way.prepare(model)
            func keys() -> String { (model.bridge?.session.buffer ?? "") + model.englishComposition.keys }
            let page = model.activePage
            vc.hostProxyForTesting = nowhere
            model.hostChanged()
            run(DraftFocusGate.limit + 0.1)
            let before = keys()
            XCTAssertFalse(before.isEmpty, "\(what): positive control")
            act()
            run(0.05)
            XCTAssertEqual(nowhere.sends, 0, what)
            XCTAssertEqual(field.sends, 0, what)
            // Closing is the one end: the draft goes with its keyboard (Spec 065, known limits).
            if way.name == "disappeared" { continue }
            let deletes = way.keys == ["⌫"] || way.name == "deleteSelected"
            XCTAssertGreaterThanOrEqual(keys().count, deletes ? 1 : before.count - 1, "\(what): the draft is kept: \(keys())")
            XCTAssertEqual(model.activePage, page, "\(what): the page of the draft stays")

            vc.hostProxyForTesting = field
            model.hostChanged()
            KeyboardModel.key2TextEngine.cancelPending()
            let shown = model.isEnglishComposing ? model.englishComposition.commitText : try XCTUnwrap(model.bridge?.session.markedText)
            let isWhole = !model.isEnglishComposing && model.bridge?.session.draftCompletionRequest == nil
            model.pressDirectReturn()
            XCTAssertEqual(field.sends, 1, what)
            XCTAssertFalse(field.text.contains("\n"), "\(what): \(field.text)")
            XCTAssertTrue(field.text.hasPrefix("前文") && field.text.count > 2, "\(what): \(field.text)")
            if isWhole { XCTAssertEqual(field.text, "前文" + shown, what) }
            XCTAssertEqual(keys(), "", what)
        }
    }

    func testDF18NoKeyEndsTheDraftWithoutAField() throws {
        _ = try requireBundledKey2TextV4()
        try checkWithoutAField(Self.keyWays)
    }
    func testDF18NoTapEndsTheDraftWithoutAField() throws {
        _ = try requireBundledKey2TextV4()
        try checkWithoutAField(Self.draftWays)
    }
    func testDF18NoOtherEventEndsTheDraftWithoutAField() throws {
        _ = try requireBundledKey2TextV4()
        try checkWithoutAField(Self.otherWays)
    }

    // MARK: - The cases of the review

    /// DF9: the only character is deleted in the grid: the empty draft is not shown, not even as an empty text.
    func testDF9SecureDeleteOnlyGrain() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(), model = try open(field, .none)
        for key in "ji3" { model.press(.char(key)) }
        KeyboardModel.key2TextEngine.cancelPending()
        _ = model.bridge?.insertGenerated(["我"], ifBuffer: "ji3")
        XCTAssertEqual(model.bridge?.session.hasGeneratedForCurrentBuffer, true)
        XCTAssertEqual(field.marked, "我")
        model.update()
        model.inlineDraft.openGridForTesting(0)
        XCTAssertTrue(model.inlineDraft.isPicking)
        let writes = field.writes
        field.isSecureTextEntry = true
        model.inlineDraft.deleteSelected()
        run(0.2)
        XCTAssertEqual(field.writes, writes)
        XCTAssertEqual(field.sends, 0)
        assertNothingIsKept(model, "deleted")
    }

    /// DF9: the English draft is dropped without a call to the host.
    func testDF9SecureEnglishCleanupDoesNotWrite() throws {
        _ = try requireBundledKey2TextV4()
        for told in [true, false] {
            let field = FakeHostField("A "), model = try open(field, .english)
            let writes = field.writes
            field.isSecureTextEntry = true
            if told { model.hostChanged() } else { model.refreshStatus() }
            run(0.3)
            XCTAssertEqual(field.writes, writes, "told \(told)")
            XCTAssertEqual(field.sends, 0, "told \(told)")
            assertNothingIsKept(model, "told \(told)")
        }
    }

    /// DF11: a reading is tapped in a password field without an identifier: the model is not asked at all.
    func testDF11SecureReadingWithoutIdentifier() throws {
        _ = try requireBundledKey2TextV4()
        for identifier in ["none", "lost"] {
            let field = FakeHostField(id: identifier == "none" ? nil : UUID()), model = try open(field, .picker)
            var asked = 0
            model.inlineDraft.askNext = { _, reply in asked += 1; reply(nil) }
            let reading = try XCTUnwrap(model.inlineDraft.readings.last), writes = field.writes
            field.isSecureTextEntry = true
            if identifier == "lost" { field.id = nil }
            model.inlineDraft.pickReading(reading, epoch: model.inlineDraft.gridEpoch)
            XCTAssertEqual(asked, 0, identifier)
            run(PickerGate.readingTimeout + 0.2)
            XCTAssertEqual(asked, 0, identifier)
            XCTAssertEqual(field.writes, writes, identifier)
            assertNothingIsKept(model, identifier)
        }
    }

    /// DF11: the pause before a decode, or the decode itself, is on its way when the field becomes a password field.
    func testDF11SecureBeforeDecodeFinishes() throws {
        _ = try requireBundledKey2TextV4()
        let cases: [(Draft, TimeInterval)] = [(.zhuyin, 0), (.zhuyin, 0.13), (.english, 0), (.english, 0.13)]
        for (draft, pause) in cases {
            let what = "\(draft), after \(pause) s"
            let field = FakeHostField(), model = try open(field, draft)
            if draft == .english { model.typeEnglishCharacter("w") } else { model.press(.char("j")) }
            run(pause)
            let writes = field.writes
            field.isSecureTextEntry = true
            run(1.2)
            XCTAssertEqual(field.writes, writes, what)
            XCTAssertEqual(field.sends, 0, what)
            assertNothingIsKept(model, what)
        }
    }

    /// DF12: a key pressed in a password field without an identifier waits. In an ordinary field it is not replayed,
    /// neither as a draft nor as it is; back in its own field it goes in once.
    func testDF12SecureWaitingKeyNeverReplaysInOrdinaryField() throws {
        _ = try requireBundledKey2TextV4()
        for goesBack in [false, true] {
            let a = FakeHostField(), b = FakeHostField(), own = a.id, model = try open(a, .none)
            a.isSecureTextEntry = true
            model.hostChanged()
            a.id = nil
            model.hostChanged()
            for key in "xu" { model.insertDirect(String(key)) }
            XCTAssertEqual(a.writes, [], "goes back \(goesBack): they wait")
            if goesBack { a.id = own } else { vc.hostProxyForTesting = b }
            model.hostChanged()
            run(0.4)
            XCTAssertEqual(a.writes, goesBack ? ["x", "u"] : [])
            XCTAssertEqual(b.writes, [])
            XCTAssertEqual(model.bridge?.session.buffer, "")
            XCTAssertEqual(model.isSecureInput, goesBack)
        }
    }

    /// DF12: keys pressed on the way from a draft to a password field go in there, in order, once and as they are.
    func testDF12KeysOnTheWayGoIntoThePasswordField() throws {
        _ = try requireBundledKey2TextV4()
        for draft in [Draft.zhuyin, .english] {
            for how in ["told", "not told", "no identifier"] {
                let what = "\(draft), \(how)"
                let a = FakeHostField(), b = FakeHostField(id: how == "no identifier" ? nil : UUID()), model = try open(a, draft)
                let before = (writes: a.writes, sends: a.sends)
                a.id = nil
                model.hostChanged()
                if draft == .english { model.commitResolvedEnglishTouch(Self.resolution) } else { model.commitResolvedZhuyinTouch(Self.resolution) }
                if draft == .english { model.typeEnglishCharacter("x") } else { model.press(.char("x")) }
                model.pressDirectSpace()
                model.pressDirectBackspace()
                XCTAssertEqual(a.writes, before.writes, "\(what): they wait")
                b.isSecureTextEntry = true
                vc.hostProxyForTesting = b
                if how != "not told" { model.hostChanged() }
                run(0.45)
                XCTAssertEqual(b.writes, ["u", "x", " ", "⌫"], what)
                XCTAssertEqual(a.writes, before.writes, what)
                XCTAssertEqual(a.sends, before.sends, what)
                assertNothingIsKept(model, what)
            }
        }
    }

    /// DF10: nothing of the draft is left in the keyboard: the field is ordinary again and a late report, the old answer
    /// and the same keys bring nothing back.
    func testDF10SecureDropsEngineAndEchoCaches() throws {
        _ = try requireBundledKey2TextV4()
        let field = FakeHostField(), model = try open(field, .picked)
        field.isSecureTextEntry = true
        model.refreshStatus()
        assertNothingIsKept(model, "secure")
        let writes = field.writes
        field.isSecureTextEntry = false
        model.hostChanged()
        run(0.4)
        XCTAssertFalse(model.isSecureInput)
        XCTAssertFalse(model.isDraftOpen)
        XCTAssertFalse(model.inlineDraft.canUndo)
        XCTAssertEqual(field.writes, writes)
        XCTAssertFalse(model.bridge?.insertGenerated(["我朋友"], ifBuffer: "ji3q/6u.3") == true)
        XCTAssertEqual(field.writes, writes)
    }

    /// DF9: the field becomes a password field inside a write of the draft, and the host calls the keyboard there: the
    /// rest of the write stops. The key that sent the draft goes in as it is when the draft took nothing of it.
    func testDF9SecureFlipDuringCommit() throws {
        _ = try requireBundledKey2TextV4()
        let acts: [(String, Draft, (KeyboardModel) -> Void)] = [
            ("candidate", .zhuyin, { $0.tap(0) }),
            ("punctuation", .zhuyin, { $0.press(.punctuation("，")) }),
            ("symbol", .zhuyin, { $0.insertDirect("1") }),
            ("English chip", .english, { $0.tapEnglishWordChip("hello") }),
            ("English return", .english, { $0.pressDirectReturn() }),
            ("closing", .english, { $0.disappeared(commitToHost: true) }),
        ]
        for (name, draft, act) in acts {
            for told in [true, false] {
                let what = "\(name), told \(told)"
                let field = FakeHostField("前文 "), model = try open(field, draft)
                let before = field.writes.count + field.sends
                var atFlip: (writes: Int, sends: Int)?
                field.didWrite = { [weak field, weak model] in
                    guard let field, atFlip == nil else { return }
                    field.isSecureTextEntry = true
                    atFlip = (field.writes.count, field.sends)
                    if told { model?.hostChanged() }
                }
                act(model)
                run(0.2)
                // A write of one step ends with the change; the next event finds it.
                model.refreshStatus()
                let flip = try XCTUnwrap(atFlip, what)
                XCTAssertGreaterThan(field.writes.count + field.sends, before, what)
                let after = Array(field.writes.dropFirst(flip.writes))
                XCTAssertEqual(after, name == "symbol" ? ["1"] : [], "\(what): only the key just pressed")
                XCTAssertEqual(field.sends - flip.sends, after.count, what)
                assertNothingIsKept(model, what)
            }
        }
    }

    // MARK: - DF14, DF15: the focus moves while the keyboard is at work

    /// DF14: the last character is deleted while the host has no identifier. Back in its field the marked text goes;
    /// another field gets nothing, not even an empty text.
    func testDF14LastCharacterDeletedWhileTheFocusMoves() throws {
        _ = try requireBundledKey2TextV4()
        for (goesBack, secure) in [(true, false), (false, false), (false, true)] {
            let what = "goes back \(goesBack), secure \(secure)"
            let a = FakeHostField(), b = FakeHostField(), own = a.id, model = try open(a, .none)
            // Spec 069 SH16: the expanded picker deletes one key when there is no step to reopen.
            model.press(.char("u"))
            KeyboardModel.key2TextEngine.cancelPending()
            XCTAssertTrue(model.bridge?.insertGenerated(["一"], ifBuffer: "u") == true || a.marked == "一", what)
            model.update()
            XCTAssertEqual(a.marked, "一", what)
            model.inlineDraft.openGridForTesting(0)
            XCTAssertTrue(model.inlineDraft.isPicking, what)
            let writes = a.writes
            a.id = nil
            model.inlineDraft.deleteSelected()
            model.hostChanged()
            XCTAssertEqual(model.bridge?.session.buffer, "", what)
            XCTAssertEqual(a.writes, writes, "\(what): not written yet")
            b.isSecureTextEntry = secure
            if goesBack { a.id = own } else { vc.hostProxyForTesting = b }
            for _ in 0 ..< 2 { model.hostChanged() }
            run(0.4)
            XCTAssertEqual(a.writes, writes + (goesBack ? [""] : []), what)
            XCTAssertEqual(b.writes, [], what)
            XCTAssertEqual(a.sends + b.sends, 0, what)
            XCTAssertFalse(model.isDraftOpen, what)
            XCTAssertEqual(model.candidates, [], what)
        }
    }

    /// DF15: the keyboard waited for the model. Before anything is written it looks at the field again.
    func testDF15TheFieldChangesDuringTheModelWait() throws {
        _ = try requireBundledKey2TextV4()
        /// `key`: what the field with the focus gets, the key just pressed.
        let acts: [(name: String, draft: Draft, act: (KeyboardModel) -> Void, key: [String], secureKey: [String])] = [
            ("enter", .zhuyin, { $0.press(.enter) }, ["\n"], ["\n"]),
            ("punctuation", .zhuyin, { $0.pressPunctuation("，") }, ["，"], ["，"]),
            ("symbol", .zhuyin, { $0.insertDirect("1") }, ["1"], ["1"]),
            ("English symbol", .english, { $0.insertDirect("1") }, ["1"], ["1"]),
            ("English return", .english, { $0.pressDirectReturn() }, [], ["\n"]),
        ]
        for (name, draft, act, key, secureKey) in acts {
            for change in ["another field", "password field", "no identifier"] {
                let what = "\(name), \(change)"
                let a = FakeHostField(), b = FakeHostField(), own = a.id, model = try open(a, draft == .english ? .english : .none)
                if draft == .zhuyin {
                    for key in "ji3q/6u.3q" { model.press(.char(key)) }
                    XCTAssertNotNil(model.bridge?.session.draftCompletionRequest, "Spec 072 waits only for the unconverted syllable")
                }
                KeyboardModel.key2TextEngine.cancelPending()
                let writes = a.writes
                var waits = 0
                model.modelWaitEndedForTesting = { [unowned self] in
                    waits += 1
                    guard waits == 1 else { return }
                    b.isSecureTextEntry = change == "password field"
                    if change == "no identifier" { a.id = nil } else { vc.hostProxyForTesting = b }
                }
                act(model)
                XCTAssertGreaterThan(waits, 0, "\(what): it did wait")
                XCTAssertEqual(a.writes, writes, "\(what): nothing of the draft")
                XCTAssertEqual(a.sends, 0, what)
                if change == "no identifier" {
                    XCTAssertTrue(model.isDraftOpen, what)
                    a.id = own
                    model.hostChanged()
                    if name == "English return" { act(model) }
                    XCTAssertFalse(model.isDraftOpen, "\(what): sent in its own field")
                    XCTAssertGreaterThan(a.before.count, key == ["1"] || key == ["，"] ? 1 : 0, what)
                    if key == ["1"] || key == ["，"] { XCTAssertTrue(a.before.hasSuffix(key[0]), what) }
                    XCTAssertEqual(b.writes, [], what)
                } else {
                    XCTAssertEqual(b.writes, change == "password field" ? secureKey : key, "\(what): only the key just pressed")
                    XCTAssertFalse(model.isDraftOpen, what)
                }
            }
        }
    }

    // MARK: - IV69 to IV71: voice

    private final class Files: VoiceContainer {
        var files: [String: Data] = [:]
        func read(_ name: String) -> Data? { files[name] }
        func write(_ name: String, _ data: Data) throws { files[name] = data }
        var didRemove: (() -> Void)?
        func remove(_ name: String) { files[name] = nil; didRemove?() }
        func names() -> [String] { Array(files.keys) }
    }

    /// IV69: a voice result is not used up in a password field, and goes into an ordinary field once.
    func testIV69SecureVoiceResultIsNotConsumed() throws {
        _ = try requireBundledKey2TextV4()
        let store = VoiceStore(container: Files())
        KeyboardModel.voiceStoreForTesting = store
        let field = FakeHostField("前文"), model = try open(field, .none)
        let result = VoiceResult(session: UUID().uuidString, text: "語音", createdAt: Date().timeIntervalSince1970)
        try store.write(result)
        field.isSecureTextEntry = true
        for act in [model.insertResult, model.resultReady, model.refreshStatus, model.insertResult] {
            act()
            XCTAssertEqual(field.writes, [])
            XCTAssertEqual(store.result, result, "still there")
        }
        field.isSecureTextEntry = false
        model.insertResult()
        XCTAssertEqual(field.writes, ["語音"])
        XCTAssertNil(store.result)
        model.insertResult()
        model.resultReady()
        XCTAssertEqual(field.writes, ["語音"], "once")
    }

    /// IV71: the field becomes a password field after the voice side asked and before the text is written.
    func testIV71RefusedVoiceResultComesBack() throws {
        _ = try requireBundledKey2TextV4()
        let files = Files(), store = VoiceStore(container: files)
        KeyboardModel.voiceStoreForTesting = store
        let field = FakeHostField("前文"), model = try open(field, .none)
        let result = VoiceResult(session: UUID().uuidString, text: "語音", createdAt: Date().timeIntervalSince1970)
        try store.write(result)
        files.didRemove = { field.isSecureTextEntry = true }
        model.insertResult()
        files.didRemove = nil
        XCTAssertEqual(field.writes, [])
        XCTAssertEqual(store.result, result)
        XCTAssertEqual(model.banner, .insertResult)
        field.isSecureTextEntry = false
        for _ in 0 ..< 2 { model.insertResult() }
        XCTAssertEqual(field.writes, ["語音"], "once")
        XCTAssertNil(store.result)
    }

    /// IV70: the preview on the keyboard is forgotten in a password field, and the same text does not come back.
    func testIV70PasswordFieldForgetsThePreview() throws {
        _ = try requireBundledKey2TextV4()
        let store = VoiceStore(container: Files()), session = UUID().uuidString
        KeyboardModel.voiceStoreForTesting = store
        let field = FakeHostField("前文"), model = try open(field, .none)
        func publish(_ text: String) throws {
            let now = Date().timeIntervalSince1970
            try store.write(VoiceState(code: .recording, session: session, heartbeat: now))
            try store.write(VoicePreview(session: session, text: text, level: 0.5, updatedAt: now))
            model.previewUpdated()
        }
        try publish("舊的")
        XCTAssertEqual(model.voicePreviewText, "舊的")
        field.isSecureTextEntry = true
        model.hostChanged()
        XCTAssertEqual(model.voicePreviewText, "")
        try publish("舊的")
        XCTAssertEqual(model.voicePreviewText, "")
        field.isSecureTextEntry = false
        model.hostChanged()
        try publish("舊的")
        XCTAssertEqual(model.voicePreviewText, "")
        try publish("舊的加新的")
        XCTAssertEqual(model.voicePreviewText, "舊的加新的")
        XCTAssertEqual(field.writes, [])
    }

    /// 1.1 (29) SB27: even with Developer Mode enabled, typing in a password field must read
    /// `documentContextBeforeInput` strictly 0 times and keep the flight recorder silent.
    func testSB27PasswordFieldNeverReadsDocumentContextBeforeInputOnInsert() throws {
        _ = try requireBundledKey2TextV4()
        final class CountingSecureField: FakeHostField {
            var beforeInputReads = 0
            override var documentContextBeforeInput: String? {
                beforeInputReads += 1
                return super.documentContextBeforeInput
            }
        }
        let savedDev = settings.developerModeEnabled
        settings.developerModeEnabled = true
        defer { settings.developerModeEnabled = savedDev }

        let field = CountingSecureField("secret")
        field.isSecureTextEntry = true
        let model = try open(field, .none)
        XCTAssertTrue(model.isSecureInput)
        XCTAssertTrue(IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting)

        field.beforeInputReads = 0
        model.insertDirect("p")
        model.insertDirect("w")
        model.pressDirectReturn()
        run(0.12)

        XCTAssertEqual(field.beforeInputReads, 0, "SB27: insertText probe must never read documentContextBeforeInput in a password field")
        XCTAssertTrue(IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting)
    }
}
