import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Spec 043 Behavior 10: while the model works on the new keys, the Chinese it gave before stays on screen.
@Suite struct KeepShownTextTests {
    enum Platform: CaseIterable { case mac, iPhone }

    /// The text field of the iPhone: every text that was shown in it, and what was sent.
    private final class Field: TextTarget {
        var shown: [String] = [], sent = ""
        func insert(_ string: String) { sent += string }
        func setMarked(_ string: String) { shown.append(string) }
        func unmark() { sent += shown.last ?? "" }
        func deleteBackward() {}
        func moveCursor(by offset: Int) {}
    }

    /// Slips the rule engine cannot read: the model reads 今天真惡超.
    private static let slips = "rupwu9 5pk2tl "

    /// The keys of the owner's recording (2026-12-19), and what the model had answered for the first of them.
    private static let keys = "rupwu9 5pk2tl chill vu810 56ru, fm4ck d8 zo "
    private static let answers: [(keys: String, text: String)] = [
        ("rupwu9 ", "今天"), ("rupwu9 5p", "今天真"), ("rupwu9 5pk2", "今天真惡"), ("rupwu9 5pk2tl ", "今天真惡超"),
        ("rupwu9 5pk2tl ch", "今天真惡的超乎"), ("rupwu9 5pk2tl chi", "今天真惡的超火"), ("rupwu9 5pk2tl chill", "今天真惡的超 chill"),
        ("rupwu9 5pk2tl chill ", "今天真惡超 chill"), ("rupwu9 5pk2tl chill vu8", "今天真惡的超 chill 下"),
        ("rupwu9 5pk2tl chill vu810", "今天真惡得超 chill 下班"), ("rupwu9 5pk2tl chill vu810 ", "今天真額超 chill 下班"),
        ("rupwu9 5pk2tl chill vu810 56", "今天真額超 chill 下班值"), ("rupwu9 5pk2tl chill vu810 56ru,", "今天真惡的超 chill 下班直接"),
        ("rupwu9 5pk2tl chill vu810 56ru, ", "今天真額超 chill 下班直接"),
    ]

    private func session(_ platform: Platform) throws -> CompositionSession {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-keep-\(UUID().uuidString)/user.json")
        return CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: file),
                                  isLearningEnabled: { false }, punctuationStyle: { .defaults }, wholeSentenceKey2Text: { true },
                                  isSecureInput: { false }, keepPunctuationInComposition: { platform == .mac },
                                  preferMacPhysicalKeyboardPriors: { platform == .mac },
                                  keepsShownTextWhileEditing: platform == .iPhone)
    }

    private func type(_ s: CompositionSession, _ keys: String) {
        for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
    }

    /// `keys` typed, answered with `text`, then `more`.
    private func shown(_ keys: String, _ text: String, then more: String, _ platform: Platform) throws -> String {
        let s = try session(platform)
        type(s, keys)
        _ = s.insertGenerated([text], ifBuffer: s.key2TextInput)
        #expect(s.markedText == text)
        type(s, more)
        #expect(s.buffer == keys + more)
        return s.markedText
    }

    @Test("KX49: a sentence the rule engine cannot read never goes back to keys, at any key or pause: the model's text stays, and the sent text is the shown one",
          arguments: Platform.allCases)
    func neverBackToKeys(platform: Platform) throws {
        let s = try session(platform)
        var typed = "", answer = ""
        for ch in Self.keys {
            type(s, String(ch))
            typed.append(ch)
            #expect(s.markedText.hasPrefix(answer), "key \(typed.count): \(answer) → \(s.markedText)")
            _ = s.deepen()
            #expect(s.markedText.hasPrefix(answer), "pause after key \(typed.count): \(answer) → \(s.markedText)")
            #expect(s.buffer == typed && s.currentDisplayCandidates.first == s.markedText)
            if let known = Self.answers.first(where: { $0.keys == typed }) {
                _ = s.insertGenerated([known.text], ifBuffer: s.key2TextInput)
                answer = known.text
                #expect(s.markedText == answer)
            }
        }
        #expect(!answer.isEmpty)
        let shown = s.markedText
        #expect(s.commitComposition() == shown)
    }

    @Test("KX49: the text field of the iPhone never gets the keys of the sentence, and gets the shown text when it is sent before the next answer",
          arguments: [10, 15, 21, 24, 32, 34])
    func iPhoneField(count: Int) throws {
        let field = Field(), bridge = KeyboardBridge(session: try session(.iPhone), target: field)
        var typed = ""
        for ch in Self.keys.prefix(count) {
            if let known = Self.answers.first(where: { $0.keys == typed }) { bridge.insertGenerated([known.text], ifBuffer: typed) }
            if typed == Self.answers[0].keys { field.shown = [] }
            bridge.press(ch == " " ? .space : .char(ch))
            bridge.pause()
            typed.append(ch)
        }
        #expect(!field.shown.isEmpty && field.shown.allSatisfy { $0.hasPrefix("今天") }, "\(field.shown)")
        let last = bridge.session.markedText
        bridge.commitComposition()
        #expect(field.sent == last)
    }

    @Test("KX50: the tone of a character the model gave in the middle of its syllable is no text of its own: 你3 never shows, up to 32 keys and above",
          arguments: Platform.allCases, [slips, slips + "chill vu810 56ru, "])
    func toneOfAnAnsweredCharacter(platform: Platform, before: String) throws {
        let text = before == Self.slips ? "今天真惡超" : "今天真額超 chill 下班直接"
        #expect(try shown(before + "su", text + "你", then: "3", platform) == text + "你")
        #expect(try shown(before + "su", text + "你", then: "3cl3", platform) == text + "你好")
        #expect(try shown(before + "s", text + "你", then: "u3", platform) == text + "你")
        #expect(try shown(before + "vu8", text + "下", then: "4", platform) == text + "下")
        // 你 is not read su4: a character that is takes its place.
        let other = try shown(before + "su", text + "你", then: "4", platform)
        #expect(other.hasPrefix(text) && other.count == text.count + 1 && other.last != "你", "\(other)")
        let decoder = try session(platform).decoder
        #expect(decoder.containsExactChinese(String(try #require(other.last)), forKeys: "su4"), "\(other)")
        // A new character after a finished one.
        #expect(try shown(before + "su3", text + "你", then: "cl3", platform) == text + "你好")
    }

    @Test("KX50: what the rule engine can read is read again at every key, as before", arguments: Platform.allCases)
    func readableKeys(platform: Platform) throws {
        #expect(try shown("su", "你", then: "3", platform) == "你")
        #expect(!(try shown(String(repeating: "su3", count: 5), "錨點", then: "cl3", platform)).hasPrefix("錨點"))
        // One syllable that is not finished yet is readable, too.
        #expect(!(try shown(String(repeating: "su3", count: 5), "錨點", then: "cl", platform)).hasPrefix("錨點"))
    }

    @Test("KX50: an English answer is no Chinese to keep: the next key does not stand after it", arguments: Platform.allCases)
    func englishAnswer(platform: Platform) throws {
        #expect(!(try shown("kuber", "kubernetes", then: "n", platform)).hasPrefix("kubernetes"))
    }
}
