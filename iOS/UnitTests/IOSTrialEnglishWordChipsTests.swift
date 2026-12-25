import Foundation
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 059 EW1–EW3 on iOS: the English board's word chips with the real offline `UITextChecker`,
/// and the keyboard model's chip tap.
@MainActor
final class IOSTrialEnglishWordChipsTests: XCTestCase {
    func testEW1_realCheckerChips_shoudlShouldntDontCantIm() {
        let checker = EnglishSpellingSuggester.shared
        let shoudl = checker.wordChips(for: "shoudl", isSecureInput: false)
        print("[EW1] shoudl → \(shoudl)")
        XCTAssertEqual(shoudl.first, "shoudl")
        XCTAssertTrue(shoudl.contains("should"), "\(shoudl)")
        XCTAssertTrue(shoudl.contains("shouldn't"), "\(shoudl)")
        XCTAssertLessThanOrEqual(shoudl.count, 3)
        XCTAssertEqual(Array(checker.wordChips(for: "shouldnt", isSecureInput: false).prefix(2)), ["shouldnt", "shouldn't"])
        XCTAssertEqual(Array(checker.wordChips(for: "dont", isSecureInput: false).prefix(2)), ["dont", "don't"])
        XCTAssertEqual(Array(checker.wordChips(for: "cant", isSecureInput: false).prefix(2)), ["cant", "can't"])
        XCTAssertEqual(Array(checker.wordChips(for: "im", isSecureInput: false).prefix(2)), ["im", "I'm"])
        XCTAssertEqual(checker.wordChips(for: "shoudl", isSecureInput: true), [], "Secure Input: no lookup, no chips")
        let start = Date()
        for _ in 0..<20 { _ = checker.wordChips(for: "shoudl", isSecureInput: false) }
        print("[EW1] wordChips mean \(String(format: "%.3f", Date().timeIntervalSince(start) / 20 * 1000)) ms")
    }

    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private let settings = IOSKey2TextSettings()
    private var savedEN: Any?

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        savedEN = IOSAppGroup.defaults.object(forKey: IOSKey2TextSettings.Keys.enKey2TextEnabled)
        settings.enKey2TextEnabled = false   // the direct-insert English board
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()   // perhaps left by an earlier test
    }

    override func tearDown() async throws {
        if vc != nil {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }
        window?.rootViewController = nil
        window?.isHidden = true
        KeyboardViewController.resetAttachedControllersForTesting()
        if let savedEN { IOSAppGroup.defaults.set(savedEN, forKey: IOSKey2TextSettings.Keys.enKey2TextEnabled) }
        else { IOSAppGroup.defaults.removeObject(forKey: IOSKey2TextSettings.Keys.enKey2TextEnabled) }
    }

    private func show(host: FakeHostField? = nil) throws -> KeyboardModel {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        vc = KeyboardViewController()
        vc.hostProxyForTesting = host
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        model.switchPage(.english)
        return model
    }

    func testEW2_EW3_directEnglishWordShowsChips_tapReplacesWordAndAddsSpace_secureShowsNone() throws {
        let model = try show()
        XCTAssertEqual(model.activePage, .english)
        var hostText = "I said "
        model.hostTextContextForTesting = { (hostText, nil) }
        for ch in "dont" { model.insertDirect(String(ch)); hostText.append(ch) }
        XCTAssertEqual(Array(model.englishWordChips.prefix(2)), ["dont", "don't"])
        var writes: [String] = []
        vc.hostWriteObserverForTesting = { writes.append($0) }
        model.tapEnglishWordChip("don't")
        XCTAssertEqual(writes, Array(repeating: "deleteBackward", count: 4) + ["insertText", "insertText"],
                       "4 letters out, the fix and a space in")
        XCTAssertEqual(model.englishWordChips, [], "the word is done")

        writes.removeAll()
        hostText = "I said don't "
        for ch in "im" { model.insertDirect(String(ch)); hostText.append(ch) }
        XCTAssertEqual(model.englishWordChips.first, "im")
        writes.removeAll()
        model.tapEnglishWordChip("im")
        XCTAssertEqual(writes, ["insertText"], "the typed word only adds a space")
        model.tapEnglishWordChip("I'm")
        XCTAssertEqual(writes, ["insertText"], "a chip from an older word is ignored")

        model.secureInputOverrideForTesting = true
        for ch in "dont" { model.insertDirect(String(ch)) }
        XCTAssertEqual(model.englishWordChips, [], "Secure Input: no chips")
        writes.removeAll()
        model.tapEnglishWordChip("don't")
        XCTAssertFalse(writes.contains("deleteBackward"))
    }

    /// WG1: before a direct word chip deletes anything, the host must show the caret right after the
    /// word with nothing selected. Missing context, another word, a selection or Secure Input: the
    /// chips clear and nothing is deleted or inserted.
    func testWG1_directWordChipWritesNothingUnlessTheHostEndsWithTheWord() throws {
        let model = try show()
        var writes: [String] = []
        vc.hostWriteObserverForTesting = { writes.append($0) }
        var context: (before: String?, selected: String?) = ("", nil)
        model.hostTextContextForTesting = { context }
        let cases: [(name: String, context: (before: String?, selected: String?), secure: Bool)] = [
            ("nil context", (nil, nil), false),
            ("mismatched prefix", ("ABCD", nil), false),
            ("inside a longer word", ("wedont", nil), false),
            ("selected text", ("dont", "ABCD"), false),
            ("Secure Input", ("dont", nil), true),
        ]
        for item in cases {
            model.secureInputOverrideForTesting = false
            context = ("", nil)
            for ch in "dont" { model.insertDirect(String(ch)) }
            XCTAssertEqual(model.englishWordChips.prefix(2), ["dont", "don't"], item.name)
            context = item.context
            model.secureInputOverrideForTesting = item.secure
            writes.removeAll()
            model.tapEnglishWordChip("don't")
            XCTAssertEqual(writes, [], "\(item.name): zero deletes, zero inserts")
            XCTAssertEqual(model.englishWordChips, [], "\(item.name): the chips clear")
        }
    }

    /// WG1: a caret move ends the word (its chips clear); our own writes, which leave the caret right
    /// after the word, keep it.
    func testWG1_selectionChangeClearsTheWordUnlessTheCaretStaysAfterIt() throws {
        let model = try show()
        var hostText = ""
        var selected: String?
        model.hostTextContextForTesting = { (hostText, selected) }
        for ch in "dont" {
            model.insertDirect(String(ch))
            hostText.append(ch)
            vc.selectionDidChange(nil)
        }
        XCTAssertEqual(model.englishWordChips.prefix(2), ["dont", "don't"], "our own writes keep the word")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        selected = "nt"
        vc.selectionDidChange(nil)
        XCTAssertEqual(model.englishWordChips, [], "a selection ends the word")

        selected = nil
        hostText = ""
        for ch in "dont" { model.insertDirect(String(ch)); hostText.append(ch) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        hostText = "ABCD"
        vc.selectionDidChange(nil)
        XCTAssertEqual(model.englishWordChips, [], "the caret moved off the word")
        var writes: [String] = []
        vc.hostWriteObserverForTesting = { writes.append($0) }
        model.tapEnglishWordChip("don't")
        XCTAssertEqual(writes, [], "an old chip writes nothing")
    }

    /// The default model: EN Key2Text composes the English board; the last word's fixes follow the sentences
    /// and a tap commits the sentence with that word replaced, then a space.
    func testEW2_v4CompositionOffersLastWordFixes_tapCommitsReplacedSentence() throws {
        _ = try requireBundledKey2TextV4()
        settings.enKey2TextEnabled = true
        let savedK2T = IOSAppGroup.defaults.object(forKey: IOSKey2TextSettings.Keys.key2textEnabled)
        settings.key2textEnabled = true
        defer {
            if let savedK2T { IOSAppGroup.defaults.set(savedK2T, forKey: IOSKey2TextSettings.Keys.key2textEnabled) }
            else { IOSAppGroup.defaults.removeObject(forKey: IOSKey2TextSettings.Keys.key2textEnabled) }
        }
        let host = FakeHostField()
        let model = try show(host: host)
        XCTAssertTrue(model.isKey2TextActiveForEnglish, "EN Key2Text is the default English path")
        for ch in "dont" { model.typeEnglishCharacter(String(ch)) }
        XCTAssertTrue(model.isEnglishComposing)
        XCTAssertEqual(Array(model.englishWordChips.prefix(2)), ["dont", "don't"])
        var writes: [String] = []
        vc.hostWriteObserverForTesting = { writes.append($0) }
        model.tapEnglishWordChip("don't")
        XCTAssertFalse(model.isEnglishComposing, "the composition is committed")
        XCTAssertEqual(writes, ["insertText"], "the replaced sentence and space are one write")
        XCTAssertEqual(host.text, "don't ")
        XCTAssertEqual(model.englishWordChips, [])

        for punctuate in [true, false] {
            let before = host.text
            for ch in "dont" { model.typeEnglishCharacter(String(ch)) }
            XCTAssertTrue(model.isEnglishComposing)
            writes.removeAll()
            if punctuate { model.pressPunctuation(".") } else { model.pressDirectReturn() }
            XCTAssertEqual(writes, ["insertText"])
            XCTAssertTrue(host.text.hasPrefix(before))
            XCTAssertEqual(host.text.hasSuffix("."), punctuate)
            XCTAssertFalse(host.text.hasSuffix("\n"))
            XCTAssertEqual(host.marked, "")
        }
    }

    /// iOS warned about memory before the English page opened: the model is held back only until the first letter, and that
    /// letter is composed already.
    func testEW2_afterAMemoryWarningTheFirstLetterIsComposed() throws {
        _ = try requireBundledKey2TextV4()
        settings.enKey2TextEnabled = true
        let savedK2T = IOSAppGroup.defaults.object(forKey: IOSKey2TextSettings.Keys.key2textEnabled)
        settings.key2textEnabled = true
        defer {
            if let savedK2T { IOSAppGroup.defaults.set(savedK2T, forKey: IOSKey2TextSettings.Keys.key2textEnabled) }
            else { IOSAppGroup.defaults.removeObject(forKey: IOSKey2TextSettings.Keys.key2textEnabled) }
        }
        let host = FakeHostField(), model = try show(host: host)
        model.handleMemoryWarning()
        XCTAssertFalse(model.isKey2TextActiveForEnglish, "positive control: the model is held back")
        model.typeEnglishCharacter("d")
        XCTAssertTrue(model.isKey2TextActiveForEnglish)
        XCTAssertTrue(model.isEnglishComposing)
        XCTAssertEqual(host.marked, "d")
        XCTAssertEqual(host.sends, 0, "the letter did not go in by itself")
    }
}
