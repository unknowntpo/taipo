import Foundation

/// Spec 059 EW1–EW3: the word chips the 26-key English board shows while a word is being typed —
/// `[typed | fix | fix]`, at most 3. The fixes come from a short table of contractions typed without
/// the apostrophe (`dont` → `don't`) and from the system spell checker, passed in as two closures
/// (`completions` of the word as a prefix, `guesses` for a misspelled word), so this logic stays
/// pure and the iOS keyboard plugs in the offline `UITextChecker`. No model file, no network.
public enum EnglishWordChips {
    public static let maxChips = 3
    /// Longest word that gets chips; longer runs are not words a chip can fix.
    public static let maxWordLength = 24

    /// Common contractions typed without the apostrophe. A few are also real words (`were`, `its`,
    /// `wont`, `cant`); the typed word stays the first chip, so nothing changes unless it is tapped.
    public static let contractions: [String: String] = [
        "dont": "don't", "doesnt": "doesn't", "didnt": "didn't", "cant": "can't", "couldnt": "couldn't",
        "shouldnt": "shouldn't", "wouldnt": "wouldn't", "wont": "won't", "isnt": "isn't", "arent": "aren't",
        "wasnt": "wasn't", "werent": "weren't", "havent": "haven't", "hasnt": "hasn't", "hadnt": "hadn't",
        "mustnt": "mustn't", "neednt": "needn't", "aint": "ain't",
        "im": "I'm", "ive": "I've", "ill": "I'll", "id": "I'd",
        "youre": "you're", "youve": "you've", "youll": "you'll", "youd": "you'd",
        "theyre": "they're", "theyve": "they've", "theyll": "they'll", "theyd": "they'd",
        "were": "we're", "weve": "we've", "wed": "we'd",
        "hes": "he's", "shes": "she's", "its": "it's", "itll": "it'll",
        "thats": "that's", "theres": "there's", "whats": "what's", "wheres": "where's", "whos": "who's",
        "lets": "let's", "hows": "how's",
    ]

    /// The chips for `word`: empty in Secure Input (and then neither closure is called), for a word that is
    /// not 2–24 ASCII letters (an apostrophe is allowed), for an all-caps word (`API`), or when there is no fix.
    /// Order of fixes: the word's own contraction, the contraction of the word + `nt` (`should` →
    /// `shouldn't`), completions, then guesses (a word in the contraction table stops after the table and
    /// never calls the closures); each completion or guess is followed by its own `nt`
    /// contraction (`shoudl` → `should`, `shouldn't`). A capitalized word gets capitalized fixes.
    public static func chips(
        for word: String,
        isSecureInput: Bool,
        completions: (String) -> [String],
        guesses: (String) -> [String]
    ) -> [String] {
        guard !isSecureInput, (2...maxWordLength).contains(word.count),
              word.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.letters.contains($0) || $0 == "'") }),
              word.first?.isLetter == true, word != word.uppercased() else { return [] }
        let lower = word.lowercased()
        var fixes: [String] = []
        var seen: Set<String> = [lower]
        func add(_ candidate: String) {
            let c = candidate.lowercased()
            guard fixes.count < maxChips - 1, !c.isEmpty, !c.contains(" "), !c.contains("-"),
                  seen.insert(c).inserted else { return }
            fixes.append(candidate)
        }
        func addWithContraction(_ candidate: String) {
            add(candidate)
            if let n = contractions[candidate.lowercased() + "nt"] { add(n) }
        }
        if let own = contractions[lower] { add(own) }
        if let n = contractions[lower + "nt"] { add(n) }
        // A word from the table needs no spell checker (and costs no lookup).
        if contractions[lower] != nil { return finish(word, fixes) }
        for c in completions(lower).prefix(5) where fixes.count < maxChips - 1 { addWithContraction(c) }
        if fixes.count < maxChips - 1 {
            for g in guesses(lower).prefix(5) where fixes.count < maxChips - 1 { addWithContraction(g) }
        }
        return finish(word, fixes)
    }

    private static func finish(_ word: String, _ fixes: [String]) -> [String] {
        guard !fixes.isEmpty else { return [] }
        let capitalized = word.first?.isUppercase == true
        return [word] + fixes.map { capitalized ? capitalizeFirst($0) : $0 }
    }

    private static func capitalizeFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}
