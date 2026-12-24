import Foundation
@testable import Taipo
@testable import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 071 on the real keyboard controller and model. 「整句辨識」 is off, so every sentence is the rule engine's and no
/// model is needed: once the draft holds a mark it stays whole, as it does when the model stops (Behavior 7).
@MainActor
final class IOSPunctuationStaysTests: XCTestCase {
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let settings = IOSKey2TextSettings()
    private let trials = GboardTrialSettings()
    private static let features: [GboardTrialFeature] = [.punctuationStays, .segmentPrefixCommit]
    private var saved: (key2Text: Bool, trials: [Any?])!

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.key2textEnabled, Self.features.map { IOSAppGroup.defaults.object(forKey: $0.defaultsKey) })
        settings.key2textEnabled = false
    }

    override func tearDown() async throws {
        close()
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.key2textEnabled = saved.key2Text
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

    private func open(_ field: FakeHostField, stays: Bool = true, segment: Bool = false) throws -> KeyboardModel {
        close()
        trials.setEnabled(.punctuationStays, stays)
        trials.setEnabled(.segmentPrefixCommit, segment)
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
        model.switchPage(.zhuyin)
        return model
    }

    /// 「你好，我」 in the draft, nothing sent.
    private func draft(_ field: FakeHostField, segment: Bool = false) throws -> KeyboardModel {
        let model = try open(field, segment: segment)
        type("su3cl3", model)
        model.pressPunctuation("，")
        XCTAssertEqual(field.marked, "你好，")
        type("ji3", model)
        XCTAssertEqual(field.marked, "你好，我")
        XCTAssertEqual(field.sends, 0)
        return model
    }

    private func type(_ keys: String, _ model: KeyboardModel) {
        for key in keys { model.press(key == " " ? .space : .char(key)) }
    }

    /// ST1, ST6: the mark stays, a character before it can be tapped and changed, and Enter sends it all once.
    func testST1TheSentenceIsSentOnce() throws {
        let field = FakeHostField("前文")
        let model = try draft(field)
        XCTAssertEqual(model.inlineDraft.tokens.map(\.text), ["你", "好", "，", "我"])
        model.inlineDraft.openGridForTesting(0)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.pick("妳")
        XCTAssertEqual(field.marked, "妳好，我")
        XCTAssertEqual(field.sends, 0)
        model.press(.enter)
        XCTAssertEqual(field.before, "前文妳好，我")
        XCTAssertEqual(field.sends, 1)
        XCTAssertFalse(model.isComposing)
    }

    /// ST6: 要 next to 2026, through the picker of the keyboard: change, undo, change again, confirm, send. No space.
    func testST6ChangeNextToDigits() throws {
        let field = FakeHostField()
        let model = try open(field)
        type("ji3ul42026", model)
        let keys = try XCTUnwrap(model.bridge?.session.key2TextInput)
        _ = model.bridge?.insertGenerated(["我要2026"], ifBuffer: keys)
        model.update()
        XCTAssertEqual(field.marked, "我要2026")
        model.pressPunctuation("，")
        XCTAssertEqual(field.marked, "我要2026，")

        func pick(_ old: String, _ new: String) throws {
            let index = try XCTUnwrap(model.inlineDraft.tokens.firstIndex { $0.text == old }, "\(model.inlineDraft.tokens.map(\.text))")
            model.inlineDraft.openGridForTesting(index)
            XCTAssertTrue(model.inlineDraft.isPicking)
            model.inlineDraft.pick(new)
        }
        try pick("要", "耀")
        XCTAssertEqual(field.marked, "我耀2026，")
        XCTAssertEqual(model.inlineDraft.tokens.map(\.text), ["我", "耀", "2026", "，"])
        model.inlineDraft.undo()
        XCTAssertEqual(field.marked, "我要2026，")
        try pick("要", "耀")
        XCTAssertEqual(field.marked, "我耀2026，")
        try pick("耀", "耀")
        XCTAssertEqual(field.marked, "我耀2026，")
        XCTAssertEqual(field.sends, 0)
        model.press(.enter)
        XCTAssertEqual(field.before, "我耀2026，")
        XCTAssertEqual(field.sends, 1)
    }

    /// ST14: a change before the mark, more typing, a second change before the mark, more typing: both changes stay.
    func testST14ChangesBeforeTheMark() throws {
        let field = FakeHostField()
        let model = try open(field)
        type("su3cl3", model)
        model.inlineDraft.openGridForTesting(0)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.pick("妳")
        model.pressPunctuation("，")
        type("ji3", model)
        XCTAssertEqual(field.marked, "妳好，我")
        model.inlineDraft.openGridForTesting(1)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.pick("郝")
        XCTAssertEqual(field.marked, "妳郝，我")
        type("su3", model)
        XCTAssertEqual(field.marked, "妳郝，我你")
        XCTAssertEqual(field.sends, 0)
        model.press(.enter)
        XCTAssertEqual(field.before, "妳郝，我你")
        XCTAssertEqual(field.sends, 1)
    }

    /// ST2, ST5: marks in a row, then Backspace; the touches of the keys stay one for each key.
    func testST2MarksInARowAndBackspace() throws {
        let field = FakeHostField()
        let model = try open(field)
        type("su3cl3", model)
        let candidates = model.candidates
        XCTAssertGreaterThan(candidates.count, 1)
        for mark: Character in ["，", "…", "。"] { model.pressPunctuation(mark) }
        XCTAssertEqual(field.marked, "你好，…。")
        XCTAssertEqual(model.touchBufferForTesting.softKeys.count, 9)
        for left in ["你好，…", "你好，", "你好"] {
            model.pressDirectBackspace()
            XCTAssertEqual(field.marked, left)
        }
        XCTAssertEqual(model.candidates, candidates, "as before the first mark")
        XCTAssertEqual(model.touchBufferForTesting.softKeys.count, 6)
        XCTAssertEqual(field.sends, 0)
    }

    /// ST3: no draft: the mark goes into the field at once.
    func testST3NoDraft() throws {
        let field = FakeHostField()
        let model = try open(field)
        model.pressPunctuation("，")
        XCTAssertEqual(field.before, "，")
        XCTAssertFalse(model.isComposing)
    }

    /// ST7: off, as by default: the mark sends the draft. Switched off while composing: the next mark sends all of it once.
    func testST7SwitchedOff() throws {
        let field = FakeHostField()
        var model = try open(field, stays: false)
        type("su3cl3", model)
        model.pressPunctuation("，")
        XCTAssertEqual(field.before, "你好，")
        XCTAssertEqual(field.sends, 1)
        XCTAssertFalse(model.isComposing)

        let other = FakeHostField()
        model = try draft(other)
        trials.setEnabled(.punctuationStays, false)
        model.refreshStatus()
        XCTAssertEqual(other.marked, "你好，我")
        model.pressPunctuation("。")
        XCTAssertEqual(other.before, "你好，我。")
        XCTAssertEqual(other.sends, 1)
    }

    /// ST8: a memory warning in the middle: more keys and spaces send nothing; Enter sends all of it once.
    func testST8MemoryWarning() throws {
        let field = FakeHostField()
        let model = try draft(field)
        model.handleMemoryWarning()
        type("su3cl3 ji3su3cl3ji3su3cl3ji3 ", model)
        XCTAssertEqual(field.sends, 0)
        XCTAssertTrue(field.marked.hasPrefix("你好，我"), field.marked)
        let shown = field.marked
        model.press(.enter)
        XCTAssertEqual(field.before, shown)
        XCTAssertEqual(field.sends, 1)
    }

    /// Behavior 9: the symbol page and closing the keyboard send the whole draft once.
    func testST1LeavingSendsTheDraftOnce() throws {
        let field = FakeHostField()
        var model = try draft(field)
        model.switchPage(.symbols1)
        XCTAssertEqual(field.before, "你好，我")
        XCTAssertEqual(field.sends, 1)
        model.insertDirect("1")
        XCTAssertEqual(field.before, "你好，我1")

        let other = FakeHostField()
        model = try draft(other)
        model.disappeared(commitToHost: true)
        XCTAssertEqual(other.before, "你好，我")
        XCTAssertEqual(other.sends, 1)
    }

    /// Behavior 10 (Spec 065): the focus goes to another field: it gets only its own key.
    func testST9AnotherField() throws {
        let a = FakeHostField(), b = FakeHostField()
        let model = try draft(a)
        a.loseFocus()
        vc.hostProxyForTesting = b
        model.hostChanged()
        model.press(.char("u"))
        // There is no model here, and the rule engine shows `u` as it is.
        XCTAssertEqual(b.text, "u")
        XCTAssertEqual(a.text, "你好，我")
        XCTAssertEqual(a.writes, [])
    }

    /// ST9: the field becomes a password field and nobody tells the keyboard: only the keys just pressed go in.
    func testST9PasswordField() throws {
        let field = FakeHostField()
        let model = try draft(field)
        let writes = field.writes.count
        field.isSecureTextEntry = true
        model.press(.char("x"))
        model.pressPunctuation("，")
        XCTAssertEqual(Array(field.writes.dropFirst(writes)), ["x", "，"])
        XCTAssertFalse(model.isDraftOpen)
    }

    /// ST11: with 「分段上字」: a mark at the end is the end of the draft: the last character before it is changed, not sent.
    func testST11PickBeforeTheLastMark() throws {
        let field = FakeHostField()
        let model = try open(field, segment: true)
        type("su3cl3", model)
        model.pressPunctuation("，")
        model.inlineDraft.openGridForTesting(1)
        XCTAssertTrue(model.inlineDraft.isPicking)
        model.inlineDraft.pick("郝")
        XCTAssertEqual(field.marked, "你郝，")
        XCTAssertEqual(field.sends, 0)
        model.press(.enter)
        XCTAssertEqual(field.before, "你郝，")
        XCTAssertEqual(field.sends, 1)
    }

    /// Behavior 1: off by default, stored like the other trial switches, second on the page, in plain words.
    func testST7SettingAndCopy() throws {
        let suite = "st-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.punctuationStays))
        GboardTrialSettings(defaults: defaults).setEnabled(.punctuationStays, true)
        XCTAssertTrue(GboardTrialSettings(defaults: defaults).isEnabled(.punctuationStays))
        XCTAssertEqual(GboardTrialFeature.punctuationStays.defaultsKey, "ios.trial1p1.punctuationStays")
        XCTAssertEqual(Array(TrialFeaturesPage.order.prefix(2)), [.segmentPrefixCommit, .punctuationStays])
        XCTAssertEqual(TrialFeaturesPage.title(.punctuationStays), "打標點先不送出")
    }
}
