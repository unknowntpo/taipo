import Foundation
import Testing
@testable import TaipoKey2Text

struct QwenRerankCase: Decodable, Sendable, CustomTestStringConvertible {
    struct CandidateRow: Decodable, Sendable {
        let text: String
        let score: Float
    }

    let id: String
    let name: String
    let candidates: [CandidateRow]
    let qwenScores: [Float]
    let expectEligible: Bool
    let expectSwapped: Bool
    let expectOrder: [String]

    var testDescription: String { "\(id) \(name)" }
}

private func loadQwenRerankCases() throws -> [QwenRerankCase] {
    let url = try #require(Bundle.module.url(
        forResource: "qwen-rerank-cases",
        withExtension: "json",
        subdirectory: "Cases"
    ))
    return try JSONDecoder().decode([QwenRerankCase].self, from: Data(contentsOf: url))
}

@Suite("Spec 050 Key2TextRerankScorer")
struct Key2TextRerankScorerTests {
    @Test("RR1: pure-Swift fusion scoring, swap margin boundary, minChars, and cjkSpaceGuard (case file)",
          arguments: try loadQwenRerankCases())
    func rr1CaseFile(_ row: QwenRerankCase) {
        let candidates = row.candidates.map { Key2TextCandidate(text: $0.text, score: $0.score) }
        #expect(Key2TextRerankScorer.shouldRerank(candidates) == row.expectEligible)
        let result = Key2TextRerankScorer.rerank(candidates, qwenSumLogProbs: row.qwenScores)
        #expect(result.swapped == row.expectSwapped)
        #expect(result.candidates.map(\.text) == row.expectOrder)
    }

    @Test("RR1: default options match OD-1=A (Balanced Fusion)")
    func rr1DefaultOptionsMatchOD1A() {
        let opts = Key2TextRerankOptions.default
        #expect(opts.qwenWeight == 0.10)
        #expect(opts.swapMargin == 0.10)
        #expect(opts.minCharacters == 4)
        #expect(opts.guardCJKWhitespaceOnly == true)
    }

    @Test("RR18: non-finite k2t_score or qwen_sum_logp (NaN, +Inf, -Inf) safely degrade and never promote invalid candidates")
    func rr18NonFiniteScoresFailSafe() {
        let validCandidates = [
            Key2TextCandidate(text: "我已經祭出信件了", score: -0.3),
            Key2TextCandidate(text: "我已經寄出信件了", score: -0.4),
            Key2TextCandidate(text: "我已經記出信件了", score: -0.5),
        ]

        // NaN / +Inf / -Inf on challenger #1 must never promote #1; valid challenger #2 can still win if > margin.
        for bad in [Float.nan, Float.infinity, -Float.infinity] {
            let res = Key2TextRerankScorer.rerank(validCandidates, qwenSumLogProbs: [-80.0, bad, -60.0])
            #expect(res.swapped == true)
            #expect(res.candidates[0].text == "我已經記出信件了")

            // When only the invalid challenger would have beaten #0, stay on #0.
            let stay = Key2TextRerankScorer.rerank(
                Array(validCandidates.prefix(2)),
                qwenSumLogProbs: [-80.0, bad]
            )
            #expect(stay.swapped == false)
            #expect(stay.candidates[0].text == "我已經祭出信件了")
        }

        // Non-finite on #0 qwen score or k2t score must fail-safe to original order.
        for bad in [Float.nan, Float.infinity, -Float.infinity] {
            let badQwenTop0 = Key2TextRerankScorer.rerank(validCandidates, qwenSumLogProbs: [bad, -50.0, -60.0])
            #expect(badQwenTop0.swapped == false)
            #expect(badQwenTop0.candidates.map(\.text) == validCandidates.map(\.text))

            let badK2TCandidates = [
                Key2TextCandidate(text: "我已經祭出信件了", score: bad),
                Key2TextCandidate(text: "我已經寄出信件了", score: -0.4),
            ]
            #expect(Key2TextRerankScorer.shouldRerank(badK2TCandidates) == false)
            let badK2TTop0 = Key2TextRerankScorer.rerank(badK2TCandidates, qwenSumLogProbs: [-80.0, -50.0])
            #expect(badK2TTop0.swapped == false)
            #expect(badK2TTop0.candidates.map(\.text) == badK2TCandidates.map(\.text))
        }

        // Mismatched score array count fails safe to original order.
        let mismatch = Key2TextRerankScorer.rerank(validCandidates, qwenSumLogProbs: [-80.0, -50.0])
        #expect(mismatch.swapped == false)
        #expect(mismatch.candidates.map(\.text) == validCandidates.map(\.text))

        // Positive control: finite scores on the exact same candidates promote #1.
        let positive = Key2TextRerankScorer.rerank(validCandidates, qwenSumLogProbs: [-80.0, -60.0, -85.0])
        #expect(positive.swapped == true)
        #expect(positive.candidates[0].text == "我已經寄出信件了")
    }
}
