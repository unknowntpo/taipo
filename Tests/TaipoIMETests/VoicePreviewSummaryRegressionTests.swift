import Foundation
import Testing
@testable import TaipoIME

// Spec 031 J21 regression tests from the 2026-11-24 final verification.

private final class SkippingPreviewer: VoicePreviewRecognizer, @unchecked Sendable {
    func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome { .skipped }
    func transcribe(_ samples: [Float]) async throws -> String { "final" }
}

private final class SummaryRecorder: VoiceRecorder {
    func start() throws {}
    func stop() -> [Float] { [0.1] }
    func cancel() {}
    func snapshot(maxSamples: Int) -> [Float] { [0.1] }
}

@MainActor private final class SummaryClock {
    var now = 0.0
    var items: [(due: Double, seq: Int, work: @MainActor () -> Void)] = []
    var seq = 0
    func schedule(_ d: Double, _ w: @escaping @MainActor () -> Void) { seq += 1; items.append((now + d, seq, w)) }
    func advance(_ s: Double) {
        let end = now + s
        while let next = items.filter({ $0.due <= end }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) {
            items.removeAll { $0.seq == next.seq }
            now = next.due
            next.work()
        }
        now = end
    }
}

// Kills V10 (a router skip is not counted) and V16 (Esc writes no preview_summary).
@Test("J21: router skips are counted, and Esc (0) or another key (1) writes exactly one preview_summary", arguments: [0, 1])
@MainActor func summaryOnEscAndRouterSkip(_ kind: Int) async {
    let clock = SummaryClock()
    let session = VoiceSession(recorder: SummaryRecorder(), recognizer: SkippingPreviewer(), isAvailable: { true },
                               schedule: { clock.schedule($0, $1) }, now: { clock.now })
    var summaries: [VoicePreviewSummary] = []
    session.onPreviewSummary = { summaries.append($0) }
    session.handle(.triggerDown)
    session.handle(.triggerUp)
    clock.advance(0.401)
    await session.settlePreview()
    clock.advance(0.4)
    await session.settlePreview()
    session.handle(kind == 0 ? .escape : .otherKey)
    #expect(summaries.count == 1)
    #expect(summaries.first?.skips == 2)
    #expect(summaries.first?.runs == 0)
}
