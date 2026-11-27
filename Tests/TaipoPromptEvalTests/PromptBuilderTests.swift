import Testing
@testable import TaipoPromptEval

/// Counts one token per word-ish chunk; enough to exercise the cap logic without a model.
private func fakeCount(_ text: String) -> Int { text.split(whereSeparator: { $0 == " " || $0 == "," }).count }

@Test func maxPromptTokensMatchesWhisperBudget() {
    #expect(PromptBuilder.maxPromptTokens(nTextCtx: 448) == 223)
    #expect(PromptBuilder.maxPromptTokens(nTextCtx: 448, nMaxTextCtx: 10) == 9)
    #expect(PromptBuilder.maxPromptTokens(nTextCtx: 448, nMaxTextCtx: 0) == 0)
}

@Test func englishTermsExtractsDedupesAndTrims() {
    #expect(PromptBuilder.englishTerms(in: "我用 Xcode 跟 xcode 寫 C++ code.") == ["Xcode", "C++", "code"])
    #expect(PromptBuilder.englishTerms(in: "沒有英文") == [])
    #expect(PromptBuilder.englishTerms(in: "don't stop-") == ["don't", "stop"])
}

@Test func hotwordTermsDropsScores() {
    #expect(PromptBuilder.hotwordTerms(fileContents: "ALPHA :2.0\nBETA GAMMA :1.5\n\n") == ["ALPHA", "BETA GAMMA"])
}

@Test func renderUsesOneFixedFormat() {
    #expect(PromptBuilder.render([]) == "")
    #expect(PromptBuilder.render(["a", "b"]) == " a, b")
}

@Test func buildKeepsGoldAndCapsDistractorCount() {
    var rng = SplitMix64(seed: 1)
    let built = PromptBuilder.build(
        gold: ["g1", "g2"], distractors: ["d1", "d2", "d3", "d4"], maxDistractors: 2,
        maxTokens: 100, tokenCount: fakeCount, rng: &rng
    )
    #expect(built.goldKept == 2)
    #expect(built.distractorsKept == 2)
    #expect(Set(built.words) == ["g1", "g2", "d1", "d2"])
    #expect(built.tokens == 4)
}

@Test func buildStopsAtTokenCap() {
    var rng = SplitMix64(seed: 1)
    let built = PromptBuilder.build(
        gold: ["g1"], distractors: (1...50).map { "d\($0)" }, maxTokens: 5, tokenCount: fakeCount, rng: &rng
    )
    #expect(built.tokens == 5)
    #expect(built.words.contains("g1"))
    #expect(built.distractorsKept == 4)
}

@Test func buildSkipsGoldThatCannotFit() {
    var rng = SplitMix64(seed: 1)
    let built = PromptBuilder.build(gold: ["a", "b", "c"], distractors: ["d"], maxTokens: 2, tokenCount: fakeCount, rng: &rng)
    #expect(built.goldKept == 2)
    #expect(built.distractorsKept == 0)
    #expect(built.tokens <= 2)
}

@Test func buildWithoutShuffleKeepsOrder() {
    var rng = SplitMix64(seed: 1)
    let built = PromptBuilder.build(gold: [], distractors: ["x", "y", "z"], maxTokens: 2, tokenCount: fakeCount, rng: &rng, shuffle: false)
    #expect(built.words == ["x", "y"])
}

@Test func distractorPoolExcludesGoldCaseInsensitively() {
    var rng = SplitMix64(seed: 7)
    let pool = PromptBuilder.distractorPool(allTerms: ["Foo", "bar", "BAR", "baz"], excluding: ["foo"], rng: &rng)
    #expect(Set(pool.map { $0.lowercased() }) == ["bar", "baz"])
    #expect(pool.count == 2)
}

@Test func stableSeedIsDeterministicAndIdDependent() {
    #expect(PromptBuilder.stableSeed(base: 2026, id: "a") == PromptBuilder.stableSeed(base: 2026, id: "a"))
    #expect(PromptBuilder.stableSeed(base: 2026, id: "a") != PromptBuilder.stableSeed(base: 2026, id: "b"))
    #expect(PromptBuilder.stableSeed(base: 2026, id: "a") != PromptBuilder.stableSeed(base: 1, id: "a"))
    var r1 = SplitMix64(seed: 42), r2 = SplitMix64(seed: 42)
    #expect(r1.next() == r2.next())
}
