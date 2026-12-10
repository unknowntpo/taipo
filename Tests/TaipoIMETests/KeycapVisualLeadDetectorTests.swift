import Foundation
import TaipoCore
import TaipoIME
import Testing

@Test("KeycapVisualLeadDetector: valid Taiwan Daqian partial Zhuyin syllables stay Zhuyin-Lead")
func validDaqianPartialZhuyinStaysZhuyin() {
    let validSingleAndPartial = [
        "",
        "j", "s", "a", "d", "p", "g", "v", "h",
        "ji", "su", "ap", "ru", "wu", "ul", "gj", "vu", "tj", "zp", "gk", "xk", "qu",
        "rup", "sul", "wul", "ful", "vmp", "aup", "bji", "gjo", "tjp",
        "1ul", "1up", "2ji", "2jo", "2jp", "5ji", "5jo", "5jp",
        "ji3su", "ji3ap", "su3ru",
    ]
    for buffer in validSingleAndPartial {
        #expect(
            KeycapVisualLeadDetector.visualLead(buffer: buffer) == .zhuyin,
            "Expected Zhuyin-Lead for valid Daqian buffer '\(buffer)'"
        )
    }
}

@Test("KeycapVisualLeadDetector: impossible Daqian combinations trigger English-Lead")
func impossibleDaqianTriggersEnglish() {
    let impossibleZhuyin = [
        "de", "pr", "tr", "st", "fl", "md", "gh", "gi", "va", "ht", "wo", "en",
        "api", "que", "cod", "prod", "deploy", "rate", "limit", "file", "give", "me",
        "ji3 pr", "ji3 de", "su3 fl", "ji3ap7rup wu0 api",
    ]
    for buffer in impossibleZhuyin {
        #expect(
            KeycapVisualLeadDetector.visualLead(buffer: buffer) == .english,
            "Expected English-Lead for impossible Daqian buffer '\(buffer)'"
        )
    }
}

@Test("KeycapVisualLeadDetector: Space, tone keys (3 4 6 7), punctuation, Enter, and Backspace reset auto-English")
func resetsToZhuyinOnDelimitersAndBackspace() {
    // Space resets
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "deploy") == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "deploy ") == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "ji3 prod ") == .zhuyin)

    // Zhuyin tone keys (3, 4, 6, 7) reset
    for tone in ["3", "4", "6", "7"] {
        #expect(KeycapVisualLeadDetector.visualLead(buffer: "de\(tone)") == .zhuyin)
        #expect(KeycapVisualLeadDetector.visualLead(buffer: "pr\(tone)") == .zhuyin)
    }

    // Punctuation and empty buffer (Enter / clear) reset
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "api,") == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "") == .zhuyin)

    // Backspace down to < 2 trailing letters resets
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "prod") == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "pro") == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "pr") == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "p") == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "ji3 pr") == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "ji3 p") == .zhuyin)
}

@Test("KeycapVisualLeadDetector: tailIsEnglish flag activates English-Lead for >= 2 trailing letters only")
func tailIsEnglishFlagRespectsLengthThreshold() {
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "go", tailIsEnglish: true) == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "up", tailIsEnglish: true) == .english)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "g", tailIsEnglish: true) == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "go ", tailIsEnglish: true) == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "", tailIsEnglish: true) == .zhuyin)
}

@Test("KeycapVisualLeadDetector: manual English-Lead toggle overrides auto-reset until unlocked")
func manualToggleOverridesAutoReset() {
    for buffer in ["", "j", "ji", "su", "ap", "deploy ", "ji3", "p"] {
        #expect(
            KeycapVisualLeadDetector.visualLead(buffer: buffer, isManualEnglishLead: true) == .english,
            "Manual English-Lead must stay active for buffer '\(buffer)'"
        )
    }
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "ji", isManualEnglishLead: false) == .zhuyin)
    #expect(KeycapVisualLeadDetector.visualLead(buffer: "", isManualEnglishLead: false) == .zhuyin)
}

@Test("KeycapVisualLeadDetector: live CompositionSession mixed ZH+EN typing and >32-key literal guard")
func liveSessionMixedTypingAndLongSentenceGuard() throws {
    let tempDict = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-visual-lead-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tempDict) }
    let decoder = try Decoder(lexicon: Lexicon.bundled(), userDictionaryURL: tempDict)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { false },
        wholeSentenceKey2Text: { true }
    )

    func type(_ keys: String) {
        for ch in keys {
            _ = session.handle(ch == " " ? .space : .char(ch))
        }
    }

    // Valid Zhuyin stays Zhuyin-Lead
    type("ji")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)
    type("3ap")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)
    type("7rup wu0 ul41j4gj3 ")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)

    // Typing English 'api': 'ap' is valid Daqian (ㄇㄣ), 'api' flips to English-Lead
    type("ap")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)
    type("i")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .english)

    // Pressing Space resets cleanly to Zhuyin-Lead without interrupting composition
    type(" ")
    #expect(!session.buffer.isEmpty)
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)

    // Typing '2l4 ' + 'p' stays Zhuyin-Lead; 'r' ('pr') immediately flips to English-Lead
    type("2l4 p")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)
    type("r")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .english)

    // Backspace from 'pr' to 'p' reverts to Zhuyin-Lead
    _ = session.handle(.backspace)
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)

    // Finish 'prod' -> English-Lead; Enter commits and reverts to Zhuyin-Lead
    type("rod")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .english)
    _ = session.handle(.enter)
    #expect(session.buffer.isEmpty)
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)

    // >32-key whole-sentence buffer (.literal fallback) must NOT falsely trigger English on valid Zhuyin
    type("ji3ap7rup wu0 ul41j4gj3 5k4zp4gk4ru42;3 ji")
    #expect(session.buffer.count > 32)
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .zhuyin)
    type(" de")
    #expect(KeycapVisualLeadDetector.visualLead(for: session) == .english)
}
