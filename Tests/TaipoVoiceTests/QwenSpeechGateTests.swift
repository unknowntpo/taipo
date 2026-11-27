import Foundation
import Testing
@testable import TaipoVoice

// Spec 034 Behavior 5–7: gate, trimming, chunking and joining as pure functions, from case files.
// Every signal is synthetic (no voice data): constant-level frames, seeded white noise or a 300 Hz tone.

/// One segment of a synthetic signal: `[kind, frames, dBFS]`.
struct SignalSegment: Decodable, Sendable {
    let kind: String
    let frames: Int
    let db: Double

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        kind = try c.decode(String.self)
        frames = try c.decode(Int.self)
        db = try c.decode(Double.self)
    }
}

struct QwenGateCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let name: String
    let signal: [SignalSegment]
    let `repeat`: Int?
    let tailSamples: Int?
    let tailDB: Double?
    let expectRequests: Int
    /// `[start, count]` of each request.
    let expectChunks: [[Int]]?
    let expectSpeechFrames: Int?
    let expectRequired: Int?
    var testDescription: String { "\(id) \(name)" }

    /// Synthetic samples. `const` alternates ±a (each frame's RMS is exactly a), `noise` is seeded
    /// uniform white noise, `tone` is a 300 Hz sine (6 whole cycles per frame), `silence` is zeros.
    var samples: [Float] {
        var out: [Float] = []
        var seed: UInt64 = 2026
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53) * 2 - 1
        }
        func append(_ kind: String, count: Int, db: Double) {
            let a = pow(10, db / 20)
            for _ in 0 ..< count {
                let n = out.count
                switch kind {
                case "silence": out.append(0)
                case "const": out.append(Float(n % 2 == 0 ? a : -a))
                case "noise": out.append(Float(noise() * a * 3.0.squareRoot()))
                case "tone": out.append(Float(sin(2 * Double.pi * 300 * Double(n) / 16_000) * a * 2.0.squareRoot()))
                default: fatalError("unknown signal kind \(kind)")
                }
            }
        }
        for _ in 0 ..< (`repeat` ?? 1) {
            for segment in signal { append(segment.kind, count: segment.frames * QwenSpeechGate.frameSamples, db: segment.db) }
        }
        if let tailSamples { append("const", count: tailSamples, db: tailDB ?? -20) }
        return out
    }
}

struct QwenJoinCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let name: String
    let texts: [String]
    let joined: String
    var testDescription: String { "\(id) \(name)" }
}

private func cases<T: Decodable>(_ name: String) throws -> [T] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Cases"))
    return try JSONDecoder().decode([T].self, from: Data(contentsOf: url))
}

func qwenGateCases(_ id: String? = nil) throws -> [QwenGateCase] {
    let all: [QwenGateCase] = try cases("qwen-vad-chunk-cases")
    return id.map { wanted in all.filter { $0.id == wanted } } ?? all
}

private func check(_ row: QwenGateCase) {
    let samples = row.samples
    let decision = QwenSpeechGate.decide(samples)
    let chunks = QwenSpeechGate.chunks(samples)
    #expect(chunks.count == row.expectRequests)
    if let expected = row.expectChunks {
        #expect(chunks.map { [$0.lowerBound, $0.count] } == expected)
    }
    if let n = row.expectSpeechFrames { #expect(decision.speechFrames == n) }
    if let n = row.expectRequired { #expect(decision.requiredFrames == n) }
    for chunk in chunks {
        #expect(chunk.count <= QwenSpeechGate.maxChunkSamples)
        #expect(chunk.lowerBound >= 0 && chunk.upperBound <= samples.count)
    }
    // A rejected recording sends nothing at all (Behavior 5).
    #expect(decision.passes == !chunks.isEmpty)
}

@Test("QW3: the gate sends 0 requests for 10 s digital silence and −60 / −40 dBFS white noise; a tone-burst control sends 1; ±1 dB around the absolute and relative thresholds (case file)",
      arguments: try qwenGateCases("QW3"))
func qw3GateThresholds(_ row: QwenGateCase) { check(row) }

@Test("QW18: 7 speech frames (140 ms) are blocked and 8 (160 ms) sent; both sides of 49/50 frames, the 6 dB spread and the half-of-frames rule; under one frame sends nothing (case file)",
      arguments: try qwenGateCases("QW18"))
func qw18MinimumSpeech(_ row: QwenGateCase) { check(row) }

@Test("QW9: trimming keeps 200 ms before the first and after the last speech frame and never crosses either end (case file)",
      arguments: try qwenGateCases("QW9"))
func qw9Trim(_ row: QwenGateCase) { check(row) }

@Test("QW4: chunks of 0 … 1,920,000 samples are ≤ 160,000; the cut is at the quietest non-speech frame within 5–10 s (4.98 s not used, 5.00 s used), else a hard cut at 10 s (case file)",
      arguments: try qwenGateCases("QW4"))
func qw4Chunking(_ row: QwenGateCase) { check(row) }

@Test("QW4: chunking is a pure function: the same input gives the same chunks twice")
func qw4Deterministic() throws {
    for row in try qwenGateCases("QW4") {
        let samples = row.samples
        #expect(QwenSpeechGate.chunks(samples) == QwenSpeechGate.chunks(samples))
    }
}

@Test("QW5: joining adds one space only between ASCII letters or digits; none for Chinese, punctuation or empty segments (case file)",
      arguments: try cases("qwen-join-cases") as [QwenJoinCase])
func qw5Join(_ row: QwenJoinCase) {
    #expect(QwenSpeechGate.join(row.texts) == row.joined)
}
