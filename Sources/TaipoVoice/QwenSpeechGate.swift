import Foundation

/// Spec 034 Behavior 5–7: the energy VAD gate, trimming, chunking and joining for the Qwen engine.
/// Pure functions of the samples (no OS API), so the logic can move to the Rust core (FQ13) and is
/// tested from case files without a model (FQ15).
///
/// Ported from the Stage 0 Round 2 reference (`QParent`, gate v2, 150 ms) so the Round 2 numbers
/// carry over: nearest-rank floor, the 1e-12 energy floor, the strict `<` tie-break (the earliest of
/// equally quiet frames wins) and the cut at the midpoint of the chosen frame.
public enum QwenSpeechGate {
    /// 20 ms at 16 kHz.
    public static let frameSamples = 320
    public static let absoluteDB = -50.0
    public static let relativeDB = 10.0
    public static let floorPercentile = 10.0
    /// 1.0 s. Below it the short-recording rule applies (Spec 045 HW17): when spread >=
    /// `minimumSpreadDB`, frames must exceed both `floor + minimumSpreadDB` and `absoluteDB`.
    public static let shortRecordingFrames = 50
    public static let minimumSpreadDB = 6.0
    /// 150 ms rounded up to whole frames: 8 frames (160 ms).
    public static let minimumSpeechFrames = 8
    /// 80 ms (4 frames): shortest contiguous speech island retained after click/impulse rejection
    /// (Spec 045 HW17). Rejects 20–60 ms mechanical key-press/release clicks (1–3 frames) before
    /// computing trim bounds and requires at least this many speech frames per emitted chunk.
    public static let minimumIslandFrames = 4
    /// 200 ms kept before the first and after the last speech frame.
    public static let padSamples = 3_200
    /// 10 s per `transcribe` request.
    public static let maxChunkSamples = 160_000

    public struct Decision: Equatable, Sendable {
        /// Per full frame; a tail shorter than a frame has no entry.
        public let speech: [Bool]
        public let frameDB: [Double]
        public let speechFrames: Int
        public let requiredFrames: Int
        /// The trimmed sample range; nil when the gate rejects the recording.
        public let range: Range<Int>?

        public var passes: Bool { range != nil }
    }

    /// 10·log10(mean square + 1e-12) per full frame.
    public static func frameDB(_ samples: [Float]) -> [Double] {
        let frames = samples.count / frameSamples
        return (0 ..< frames).map { f in
            var energy = 0.0
            for k in f * frameSamples ..< (f + 1) * frameSamples {
                energy += Double(samples[k]) * Double(samples[k])
            }
            return 10 * log10(energy / Double(frameSamples) + 1e-12)
        }
    }

    /// Nearest-rank percentile.
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }

    public static func decide(_ samples: [Float]) -> Decision {
        let db = frameDB(samples)
        guard !db.isEmpty else {
            return Decision(speech: [], frameDB: [], speechFrames: 0, requiredFrames: 1, range: nil)
        }
        let floor = percentile(db, floorPercentile)
        let rawSpeech: [Bool]
        if db.count >= shortRecordingFrames {
            rawSpeech = db.map { $0 > floor + relativeDB && $0 > absoluteDB }
        } else if (db.max() ?? floor) - floor >= minimumSpreadDB {
            rawSpeech = db.map { $0 > floor + minimumSpreadDB && $0 > absoluteDB }
        } else {
            rawSpeech = [Bool](repeating: false, count: db.count)
        }
        let required = min(minimumSpeechFrames, max(1, (db.count + 1) / 2))
        let speech = filterShortIslands(rawSpeech, minFrames: min(minimumIslandFrames, required))
        let count = speech.filter { $0 }.count
        var range: Range<Int>?
        if count >= required, let first = speech.firstIndex(of: true), let last = speech.lastIndex(of: true) {
            range = max(0, first * frameSamples - padSamples) ..< min(samples.count, (last + 1) * frameSamples + padSamples)
        }
        return Decision(speech: speech, frameDB: db, speechFrames: count, requiredFrames: required, range: range)
    }

    /// Zeros out contiguous `true` runs shorter than `minFrames` so isolated 20–60 ms mechanical
    /// key clicks cannot stretch trim bounds across silent pauses (Spec 045 HW17).
    static func filterShortIslands(_ raw: [Bool], minFrames: Int) -> [Bool] {
        guard minFrames > 1, !raw.isEmpty else { return raw }
        var out = [Bool](repeating: false, count: raw.count)
        var i = 0
        while i < raw.count {
            guard raw[i] else { i += 1; continue }
            var j = i
            while j < raw.count, raw[j] { j += 1 }
            if j - i >= minFrames {
                for k in i ..< j { out[k] = true }
            }
            i = j
        }
        return out
    }

    /// Behavior 6: the sample ranges to send, in order; empty when the gate rejects the recording.
    /// Each range is at most `maxChunkSamples`. Past the first 5 s of a chunk, it ends at the middle of
    /// the quietest non-speech frame that lies wholly within its first 10 s; with no such frame it ends
    /// at 10 s. A range with fewer than `min(minimumIslandFrames, decision.requiredFrames)` speech
    /// frames of the whole-recording mask is not sent (Spec 045 HW17).
    public static func chunks(_ samples: [Float]) -> [Range<Int>] {
        chunks(samples, decision: decide(samples))
    }

    static func chunks(_ samples: [Float], decision: Decision) -> [Range<Int>] {
        guard let range = decision.range else { return [] }
        var spans: [Range<Int>] = []
        var start = range.lowerBound
        let half = maxChunkSamples / 2
        while start < range.upperBound {
            if range.upperBound - start <= maxChunkSamples {
                spans.append(start ..< range.upperBound)
                break
            }
            var best: Int?
            var bestDB = Double.infinity
            var f = (start + half + frameSamples - 1) / frameSamples
            while (f + 1) * frameSamples <= start + maxChunkSamples, f < decision.speech.count {
                if !decision.speech[f], decision.frameDB[f] < bestDB {
                    bestDB = decision.frameDB[f]
                    best = f
                }
                f += 1
            }
            let cut = best.map { $0 * frameSamples + frameSamples / 2 } ?? (start + maxChunkSamples)
            spans.append(start ..< cut)
            start = cut
        }
        let minChunkSpeech = min(minimumIslandFrames, decision.requiredFrames)
        return spans.filter { span in
            let f0 = span.lowerBound / frameSamples
            let f1 = min(decision.speech.count, (span.upperBound + frameSamples - 1) / frameSamples)
            guard f0 < f1 else { return false }
            var speechCount = 0
            for f in f0 ..< f1 where decision.speech[f] {
                speechCount += 1
                if speechCount >= minChunkSpeech { return true }
            }
            return false
        }
    }

    /// Behavior 7: texts in order; one ASCII space only between an ASCII letter or digit and an ASCII
    /// letter or digit. Empty texts add nothing.
    public static func join(_ texts: [String]) -> String {
        var out = ""
        for text in texts where !text.isEmpty {
            if let left = out.unicodeScalars.last, let right = text.unicodeScalars.first,
               isASCIIAlphanumeric(left), isASCIIAlphanumeric(right) {
                out += " "
            }
            out += text
        }
        return out
    }

    static func isASCIIAlphanumeric(_ s: Unicode.Scalar) -> Bool {
        s.isASCII && (("a" ... "z").contains(s) || ("A" ... "Z").contains(s) || ("0" ... "9").contains(s))
    }
}
