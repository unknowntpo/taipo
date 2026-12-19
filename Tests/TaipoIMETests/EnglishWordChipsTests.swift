import Foundation
import TaipoIME
import Testing

// Spec 059 EW1–EW3: the English word chips with a fake spell checker (the iOS keyboard uses
// `UITextChecker`; `IOSTrialDraftRailTests` runs the real one).

private let fakeGuesses: [String: [String]] = ["shoudl": ["should", "shoddy"], "teh": ["the", "ten"]]
private let fakeCompletions: [String: [String]] = ["shou": ["should", "shoulder", "shout"], "were": ["werewolf"]]

private func chips(_ word: String, secure: Bool = false) -> [String] {
    EnglishWordChips.chips(for: word, isSecureInput: secure,
                           completions: { fakeCompletions[$0] ?? [] }, guesses: { fakeGuesses[$0] ?? [] })
}

@Suite struct EnglishWordChipsTests {
    @Test("EW1: shoudl gives [shoudl | should | shouldn't]; shouldnt, dont, cant, im give their contraction; at most 3 chips, the typed word first")
    func chipsForTypos() {
        #expect(chips("shoudl") == ["shoudl", "should", "shouldn't"])
        #expect(chips("shouldnt").prefix(2) == ["shouldnt", "shouldn't"])
        #expect(chips("dont").prefix(2) == ["dont", "don't"])
        #expect(chips("cant").prefix(2) == ["cant", "can't"])
        #expect(chips("im").prefix(2) == ["im", "I'm"])
        #expect(chips("Dont").prefix(2) == ["Dont", "Don't"], "a capitalized word gets a capitalized fix")
        #expect(chips("shou") == ["shou", "should", "shouldn't"], "a completion brings its own contraction")
        #expect(chips("were") == ["were", "we're", "weren't"])
        #expect(chips("teh") == ["teh", "the", "ten"])
        for word in ["dont", "shoudl", "shou", "wont", "theyre", "youre", "thats", "its", "isnt", "doesnt", "didnt",
                     "wouldnt", "couldnt", "havent", "hasnt", "ive"] {
            #expect(chips(word).count <= EnglishWordChips.maxChips && chips(word).count >= 2, "\(word)")
        }
    }

    @Test("EW3: Secure Input gives no chips and never asks the checker; a word with no fix, all caps, one letter or non-ASCII gives none")
    func noChips() {
        var asked = 0
        let secure = EnglishWordChips.chips(for: "shoudl", isSecureInput: true,
                                            completions: { _ in asked += 1; return ["should"] },
                                            guesses: { _ in asked += 1; return ["should"] })
        #expect(secure.isEmpty && asked == 0)
        #expect(chips("hello").isEmpty, "no fix, no chips")
        #expect(chips("API").isEmpty && chips("a").isEmpty && chips("café").isEmpty && chips("ab1").isEmpty)
        #expect(chips(String(repeating: "a", count: 25)).isEmpty)
    }
}
