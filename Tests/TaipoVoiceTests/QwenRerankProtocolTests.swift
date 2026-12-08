import Foundation
import Testing
@testable import TaipoVoiceHelperProtocol

@Suite("Spec 050 IPC v2 scoreCandidates & QwenScoringPlan")
struct QwenRerankProtocolTests {
    private func splitV2(_ frame: [UInt8]) throws -> (VoiceHelperFrame.Header, [UInt8]) {
        let header = try VoiceHelperFrame.decodeHeader(
            Array(frame[0 ..< VoiceHelperFrame.headerSize]),
            version: VoiceHelperFrame.qwenVersion
        )
        return (header, Array(frame[VoiceHelperFrame.headerSize...]))
    }

    private func rawHeader(version: UInt8, type: UInt8, id: UInt32 = 1, length: UInt32 = 0) -> [UInt8] {
        var out: [UInt8] = []
        func put<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out += $0 }
        }
        put(VoiceHelperFrame.magic)
        out += [version, type, 0, 0]
        put(id)
        put(length)
        return out
    }

    @Test("RR2: IPC v2 scoreCandidates (0x04) and candidateScores (0x85) round-trip cleanly for 2..4 UTF-8 candidates")
    func rr2RoundTrip() throws {
        let batches: [[String]] = [
            ["我已經祭出信件", "我已經寄出信件"],
            ["請確認 Gitchub Actions", "請確認 GitHub Actions", "請確認 GitHub Actions 有沒有通過"],
            ["候選一", "候選二", "候選三", "候選四"],
        ]
        for (idx, candidates) in batches.enumerated() {
            let id = UInt32(10 + idx)
            let req = try VoiceHelperFrame.encodeScoreCandidates(id: id, candidates: candidates)
            #expect(req[4] == VoiceHelperFrame.qwenVersion)
            #expect(req[5] == VoiceHelperFrameType.scoreCandidates.rawValue)
            let (header, payload) = try splitV2(req)
            #expect(header.type == .scoreCandidates)
            #expect(header.requestID == id)
            let decoded = try VoiceHelperFrame.decodeScoreCandidates(payload)
            #expect(decoded == candidates)

            let scores: [Float] = candidates.indices.map { -50.25 - Float($0) * 3.5 }
            let resp = try VoiceHelperFrame.encodeResponse(
                id: id,
                .candidateScores(scores, inferenceMs: 89.5),
                version: VoiceHelperFrame.qwenVersion
            )
            #expect(resp[4] == VoiceHelperFrame.qwenVersion)
            #expect(resp[5] == VoiceHelperFrameType.candidateScores.rawValue)
            let (respHeader, respPayload) = try splitV2(resp)
            #expect(respHeader.type == .candidateScores)
            #expect(respHeader.requestID == id)
            let decodedResp = try VoiceHelperFrame.decodeResponse(respHeader, respPayload)
            #expect(decodedResp == .candidateScores(scores, inferenceMs: 89.5))
        }

        // Error code `.scoringFailed` (6) round-trips in v2.
        let errFrame = try VoiceHelperFrame.encodeResponse(
            id: 99,
            .error(.scoringFailed),
            version: VoiceHelperFrame.qwenVersion
        )
        let (errHeader, errPayload) = try splitV2(errFrame)
        #expect(try VoiceHelperFrame.decodeResponse(errHeader, errPayload) == .error(.scoringFailed))
    }

    @Test("RR14: SenseVoice v1 rejects 0x04/0x85, v2 rejects removed 0x03/0x84 (QW41), and strict payload bounds are enforced")
    func rr14FailClosedValidation() throws {
        // v1 rejects 0x04 and 0x85 as unknownType (positive control: v2 accepts both headers).
        for rawType: UInt8 in [0x04, 0x85] {
            let v1Header = rawHeader(version: VoiceHelperFrame.version, type: rawType, length: 10)
            #expect(throws: VoiceHelperProtocolError.unknownType(rawType)) {
                _ = try VoiceHelperFrame.decodeHeader(v1Header, version: VoiceHelperFrame.version)
            }
            let v2Header = rawHeader(version: VoiceHelperFrame.qwenVersion, type: rawType, length: 10)
            let decoded = try VoiceHelperFrame.decodeHeader(v2Header, version: VoiceHelperFrame.qwenVersion)
            #expect(decoded.type.rawValue == rawType)
        }

        // v2 continues rejecting removed legacy 0x03 and 0x84 (QW41).
        for removed: UInt8 in [0x03, 0x84] {
            let hdr = rawHeader(version: VoiceHelperFrame.qwenVersion, type: removed, length: 0)
            #expect(throws: VoiceHelperProtocolError.unknownType(removed)) {
                _ = try VoiceHelperFrame.decodeHeader(hdr, version: VoiceHelperFrame.qwenVersion)
            }
        }

        // v1 cannot encode `.candidateScores`.
        #expect(throws: VoiceHelperProtocolError.badVersion(VoiceHelperFrame.version)) {
            _ = try VoiceHelperFrame.encodeResponse(id: 1, .candidateScores([-1.0, -2.0], inferenceMs: 1.0), version: VoiceHelperFrame.version)
        }

        // scoreCandidates count bounds: 0, 1, 5 rejected (positive control: 2 and 4 accepted).
        for badCount in [0, 1, 5] {
            let list = Array(repeating: "測試", count: badCount)
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.scoreCandidates)) {
                _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: list)
            }
        }
        #expect(throws: Never.self) {
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: ["測試一", "測試二"])
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: ["一", "二", "三", "四"])
        }

        // Empty candidate string rejected.
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.scoreCandidates)) {
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: ["有效", ""])
        }

        // Single candidate > 1,024 B rejected (positive control: exact 1,024 B accepted).
        let exact1024 = String(repeating: "a", count: 1_024)
        let over1024 = String(repeating: "a", count: 1_025)
        #expect(throws: Never.self) {
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: [exact1024, "ok"])
        }
        #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: 1_025)) {
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: [over1024, "ok"])
        }

        // Total payload > 4,096 B rejected (4 * (2 + 1024) + 2 = 4106 > 4096).
        #expect(throws: VoiceHelperProtocolError.self) {
            _ = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: Array(repeating: exact1024, count: 4))
        }
        // Header with length > 4096 rejected before payload allocation.
        let overHeader = rawHeader(version: VoiceHelperFrame.qwenVersion, type: 0x04, length: 4_097)
        #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .scoreCandidates, length: 4_097)) {
            _ = try VoiceHelperFrame.decodeHeader(overHeader, version: VoiceHelperFrame.qwenVersion)
        }

        // Invalid UTF-8 in scoreCandidates payload rejected.
        var badUTF8: [UInt8] = [2, 0] // count = 2
        badUTF8 += [2, 0, 0xFF, 0xFE] // invalid UTF-8
        badUTF8 += [2, 0, 0x61, 0x62] // "ab"
        #expect(throws: VoiceHelperProtocolError.invalidUTF8) {
            _ = try VoiceHelperFrame.decodeScoreCandidates(badUTF8)
        }

        // Trailing byte in scoreCandidates payload rejected.
        let validFrame = try VoiceHelperFrame.encodeScoreCandidates(id: 1, candidates: ["ab", "cd"])
        let validPayload = Array(validFrame[VoiceHelperFrame.headerSize...])
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.scoreCandidates)) {
            _ = try VoiceHelperFrame.decodeScoreCandidates(validPayload + [0x00])
        }

        // candidateScores decode: truncated, trailing bytes, bad count, and non-finite scores rejected.
        let validRespFrame = try VoiceHelperFrame.encodeResponse(
            id: 1,
            .candidateScores([-10.0, -20.0], inferenceMs: 5.0),
            version: VoiceHelperFrame.qwenVersion
        )
        let validRespPayload = Array(validRespFrame[VoiceHelperFrame.headerSize...])
        let truncated = Array(validRespPayload.dropLast(1))
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.candidateScores)) {
            _ = try VoiceHelperFrame.decodeResponse(
                .init(type: .candidateScores, requestID: 1, length: UInt32(truncated.count)),
                truncated
            )
        }
        let withTrailing = validRespPayload + [0x01]
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.candidateScores)) {
            _ = try VoiceHelperFrame.decodeResponse(
                .init(type: .candidateScores, requestID: 1, length: UInt32(withTrailing.count)),
                withTrailing
            )
        }

        for badScore in [Float.nan, Float.infinity, -Float.infinity] {
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.candidateScores)) {
                _ = try VoiceHelperFrame.encodeResponse(
                    id: 1,
                    .candidateScores([-10.0, badScore], inferenceMs: 5.0),
                    version: VoiceHelperFrame.qwenVersion
                )
            }
            var manualPayload: [UInt8] = []
            var ms = (5.0).bitPattern.littleEndian
            withUnsafeBytes(of: &ms) { manualPayload += $0 }
            manualPayload += [2, 0]
            var s0 = Float(-10.0).bitPattern.littleEndian
            var s1 = badScore.bitPattern.littleEndian
            withUnsafeBytes(of: &s0) { manualPayload += $0 }
            withUnsafeBytes(of: &s1) { manualPayload += $0 }
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.candidateScores)) {
                _ = try VoiceHelperFrame.decodeResponse(
                    .init(type: .candidateScores, requestID: 1, length: UInt32(manualPayload.count)),
                    manualPayload
                )
            }
        }
    }

    @Test("RR17: QwenScoringBatcher sanitizes literal special tokens, truncates at 128 tokens, prepends eosID for 1-token inputs, and micro-batches B<=2 when L_max > 48")
    func rr17ScoringBatcherSanitizationAndMicroBatch() {
        let eosID = 151_643
        // Fake tokenizer: 1 token per Unicode scalar value (deterministic).
        let encode: (String) -> [Int] = { text in
            text.unicodeScalars.map { Int($0.value) }
        }

        // 1. Literal special tokens are stripped; 1-token candidate gets [eosID] prepended -> length 1 input/target.
        let plan1 = QwenScoringBatcher.plan(
            candidates: ["好<|endoftext|><|audio_pad|>", "豪<asr_text>"],
            eosID: eosID,
            encode: encode
        )
        #expect(plan1.items.count == 2)
        #expect(plan1.items[0].inputIDs == [eosID])
        #expect(plan1.items[0].targetIDs == [Int("好".unicodeScalars.first!.value)])
        #expect(plan1.batches.count == 1)
        #expect(plan1.batches[0].indices == [0, 1])

        // 2. Candidate that becomes empty after special-token stripping is safely marked empty (no crash).
        let planEmpty = QwenScoringBatcher.plan(
            candidates: ["<|endoftext|><|audio_pad|>", "正常候選"],
            eosID: eosID,
            encode: encode
        )
        #expect(planEmpty.items[0].targetIDs.isEmpty)
        #expect(planEmpty.items[1].targetIDs.count == 4)
        #expect(planEmpty.batches.count == 1)
        #expect(planEmpty.batches[0].indices == [1])

        // 3. Overlong candidate (> 128 tokens) is truncated to 128 tokens, and L_max > 48 splits 4 items into B <= 2 micro-batches.
        let longText = String(repeating: "測", count: 200)
        let planLong = QwenScoringBatcher.plan(
            candidates: [longText, longText, longText, longText],
            eosID: eosID,
            encode: encode
        )
        #expect(planLong.items.allSatisfy { $0.targetIDs.count == QwenScoringBatcher.maxScoreTokens })
        #expect(planLong.items.allSatisfy { $0.inputIDs.count == QwenScoringBatcher.maxScoreTokens })
        #expect(planLong.batches.count == 2)
        #expect(planLong.batches.allSatisfy { $0.indices.count <= QwenScoringBatcher.longSequenceMicroBatchSize })

        // Positive control: 4 candidates with length <= 48 stay in a single B=4 batch.
        let shortText = String(repeating: "測", count: 48)
        let planShort = QwenScoringBatcher.plan(
            candidates: [shortText, shortText, shortText, shortText],
            eosID: eosID,
            encode: encode
        )
        #expect(planShort.batches.count == 1)
        #expect(planShort.batches[0].indices == [0, 1, 2, 3])
    }

    @Test("RR3: QwenScoringBatcher.execute always invokes clearCache on single-batch success, empty plan, failure, and between micro-batches")
    func rr3ScoringBatcherClearCacheContract() {
        let eosID = 151_643
        let encode: (String) -> [Int] = { $0.unicodeScalars.map { Int($0.value) } }

        // 1. Single-batch success calls clearCache exactly once (kills deleting `defer { clearCache() }`).
        let singlePlan = QwenScoringBatcher.plan(
            candidates: ["我已經祭出信件", "我已經寄出信件"],
            eosID: eosID,
            encode: encode
        )
        var singleClearCount = 0
        let singleScores = QwenScoringBatcher.execute(
            plan: singlePlan,
            candidateCount: 2,
            scoreBatch: { _ in [-79.5, -62.5] },
            clearCache: { singleClearCount += 1 }
        )
        #expect(singleScores == [-79.5, -62.5])
        #expect(singleClearCount == 1, "single-batch scoring must still invoke clearCache before returning (FC7)")

        // 2. Empty plan (all sanitized empty) returns nil and still invokes clearCache.
        let emptyPlan = QwenScoringBatcher.plan(
            candidates: ["<|endoftext|>", "<|audio_pad|>"],
            eosID: eosID,
            encode: encode
        )
        var emptyClearCount = 0
        let emptyScores = QwenScoringBatcher.execute(
            plan: emptyPlan,
            candidateCount: 2,
            scoreBatch: { _ in
                Issue.record("scoreBatch must not run for empty plan")
                return nil
            },
            clearCache: { emptyClearCount += 1 }
        )
        #expect(emptyScores == nil)
        #expect(emptyClearCount == 1)

        // 3. Failure paths (nil, mismatched length, NaN, +Inf) all return nil AND invoke clearCache.
        let badReturns: [[Float]?] = [nil, [-1.0], [-1.0, .nan], [-1.0, .infinity]]
        for bad in badReturns {
            var failClearCount = 0
            let result = QwenScoringBatcher.execute(
                plan: singlePlan,
                candidateCount: 2,
                scoreBatch: { _ in bad },
                clearCache: { failClearCount += 1 }
            )
            #expect(result == nil)
            #expect(failClearCount == 1, "clearCache must run even when batch scoring fails")
        }

        // 4. Multi-batch (L_max > 48 -> 2 micro-batches) calls clearCache between batches and at exit.
        let longText = String(repeating: "測", count: 60)
        let multiPlan = QwenScoringBatcher.plan(
            candidates: [longText, longText, longText, longText],
            eosID: eosID,
            encode: encode
        )
        #expect(multiPlan.batches.count == 2)
        var events: [String] = []
        let multiScores = QwenScoringBatcher.execute(
            plan: multiPlan,
            candidateCount: 4,
            scoreBatch: { batch in
                events.append("batch:\(batch.indices)")
                return batch.indices.map { -10.0 - Float($0) }
            },
            clearCache: {
                events.append("clearCache")
            }
        )
        #expect(multiScores == [-10.0, -11.0, -12.0, -13.0])
        #expect(events == ["batch:[0, 1]", "clearCache", "batch:[2, 3]", "clearCache"])
    }
}
