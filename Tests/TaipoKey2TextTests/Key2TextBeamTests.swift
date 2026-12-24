import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoKey2Text

// Spec 046: Beam=4 Top-K decoding, log-softmax top-K, deterministic keystroke-guided ASCII space
// restoration, .cpuOnly default, IPC v2, asymmetric policy wiring, coalescing, and real-model smoke.

private let beamTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1, eos: 2
)

private let beamRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private var beamHelperURL: URL {
    var info = Dl_info()
    var url = URL(fileURLWithPath: CommandLine.arguments[0])
    if dladdr(#dsohandle, &info) != 0, let path = info.dli_fname {
        url = URL(fileURLWithPath: String(cString: path))
    }
    while url.pathComponents.count > 1, url.pathExtension != "xctest" { url.deleteLastPathComponent() }
    return url.deletingLastPathComponent().appendingPathComponent("taipo-key2text-helper")
}

private func makeScriptHelper(_ body: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-046-script-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("helper.sh")
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

private func makeScriptClient(_ body: String, firstTimeout: TimeInterval = 15) throws -> Key2TextHelperClient {
    var cfg = Key2TextHelperClient.Configuration(
        executableURL: try makeScriptHelper(body),
        modelDirectory: URL(fileURLWithPath: "/nonexistent")
    )
    cfg.firstTimeout = firstTimeout
    return Key2TextHelperClient(configuration: cfg)
}

/// Tree-structured mock decoder with value-type `Pass` state so branching tests verify zero cross-beam
/// aliasing, length penalty ranking, early `<eos>` termination, and greedy vs beam dispatch counts.
private final class BeamTreeNetwork: Key2TextNetwork, @unchecked Sendable {
    let config: Key2TextConfig
    let transitions: [[Int]: [Key2TextTokenScore]]
    let defaultStep: [Key2TextTokenScore]
    var greedyCalls = 0
    var topKCalls = 0
    var visitedHistories: [[Int]] = []

    init(
        transitions: [[Int]: [Key2TextTokenScore]],
        defaultStep: [Key2TextTokenScore] = [.init(id: Key2TextTokens.eos, logProb: -0.1)],
        cacheLen: Int = 16,
        vocabSize: Int = 64
    ) {
        self.transitions = transitions
        self.defaultStep = defaultStep
        self.config = Key2TextConfig(
            encLen: 160, cacheLen: cacheLen, decLayers: 1, nHeads: 1, dModel: 4,
            outVocabSize: vocabSize, variant: "test"
        )
    }

    struct Pass: Key2TextDecoding {
        let network: BeamTreeNetwork
        var history: [Int] = []

        mutating func next(token: Int, position: Int) throws -> Int {
            network.greedyCalls += 1
            let choices = network.transitions[history] ?? network.defaultStep
            let best = choices.first?.id ?? Key2TextTokens.eos
            history.append(best)
            return best
        }

        mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            network.topKCalls += 1
            // Value-copy check: `history` tracks the tokens already committed before `position`.
            if position > 0 {
                history.append(token)
            }
            network.visitedHistories.append(history)
            let choices = network.transitions[history] ?? network.defaultStep
            return Array(choices.prefix(topK))
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { Pass(network: self) }
}

private final class BatchedTreeNetwork: Key2TextNetwork, @unchecked Sendable {
    let base: BeamTreeNetwork
    var batchCalls = 0
    var config: Key2TextConfig { base.config }
    init(_ base: BeamTreeNetwork) { self.base = base }
    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { try base.start(keyIDs: keyIDs) }
    func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)? {
        BatchedPass(network: self)
    }
    struct BatchedPass: Key2TextBatchedDecoding {
        let network: BatchedTreeNetwork
        let batchSize = 4
        var laneHistories: [[Int]] = Array(repeating: [], count: 4)
        mutating func stepBatch(tokens: [Int], parentIndices: [Int], position: Int, topK: Int) throws -> [[Key2TextTokenScore]] {
            network.batchCalls += 1
            var nextHistories = laneHistories
            var out: [[Key2TextTokenScore]] = []
            for i in 0 ..< tokens.count {
                var h = position == 0 ? [] : laneHistories[parentIndices[i]]
                if position > 0 { h.append(tokens[i]) }
                nextHistories[i] = h
                let choices = network.base.transitions[h] ?? network.base.defaultStep
                out.append(Array(choices.prefix(topK)))
            }
            laneHistories = nextHistories
            return out
        }
    }
}

private func makePipeFDs() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    guard Darwin.pipe(&fds) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return (fds[0], fds[1])
}

private func writeAllFD(_ fd: Int32, _ bytes: [UInt8]) throws {
    var sent = 0
    while sent < bytes.count {
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
        if n > 0 { sent += n; continue }
        if n < 0, errno == EINTR { continue }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private func readExactFD(_ fd: Int32, count: Int) -> [UInt8]? {
    var out = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
        let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, count - got) }
        if n > 0 { got += n; continue }
        if n < 0, errno == EINTR { continue }
        return nil
    }
    return out
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { value = initial }
    func set(_ next: T) { lock.withLock { value = next } }
    func get() -> T { lock.withLock { value } }
}

private struct SpaceRestorationCase: Decodable {
    let id: String
    let name: String
    let keystrokes: String
    let input: String
    let expected: String
}

private final class ResultMap: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: Result<Key2TextResult, Key2TextClientError>] = [:]
    func set(_ k: String, _ v: Result<Key2TextResult, Key2TextClientError>) { lock.withLock { store[k] = v } }
    func get(_ k: String) -> Result<Key2TextResult, Key2TextClientError>? { lock.withLock { store[k] } }
}

@Suite struct Key2TextBeamUnitTests {
    @Test("KB1: Key2TextArgmax.topK skips banned ids, computes exact log-softmax, sorts descending and keeps lowest id on ties")
    func topKLogSoftmax() {
        // Non-banned indices: 2 (logit 1), 5 (logit 3), 6 (logit 3), 7 (logit 2).
        let logits: [Float] = [99, 99, 1, 99, 99, 3, 3, 2]
        let top = logits.withUnsafeBufferPointer { Key2TextArgmax.topK($0, k: 3) }
        #expect(top.map(\.id) == [5, 6, 7])
        // Exact log-softmax over non-banned logits [1, 3, 3, 2]:
        let logZ = 3.0 + log(exp(1.0 - 3.0) + 1.0 + 1.0 + exp(2.0 - 3.0))
        #expect(abs(top[0].logProb - (3.0 - logZ)) < 1e-6)
        #expect(abs(top[1].logProb - (3.0 - logZ)) < 1e-6)
        #expect(abs(top[2].logProb - (2.0 - logZ)) < 1e-6)
        #expect(top[0].logProb == top[1].logProb)

        // Float16 support and lowest-id tie-break when k=1.
        let halfLogits: [Float16] = [50, 50, 2, 50, 50, 4, 4]
        let topHalf = halfLogits.withUnsafeBufferPointer { Key2TextArgmax.topK($0, k: 1) }
        #expect(topHalf.map(\.id) == [5])

        // Positive control: without banned set, id 0 (logit 99) wins.
        let unbanned = logits.withUnsafeBufferPointer { Key2TextArgmax.topK($0, k: 2, banned: []) }
        #expect(unbanned.map(\.id) == [0, 1])

        // Edge cases: k=0 or empty logits return empty.
        #expect(logits.withUnsafeBufferPointer { Key2TextArgmax.topK($0, k: 0) }.isEmpty)
        let empty: [Float] = []
        #expect(empty.withUnsafeBufferPointer { Key2TextArgmax.topK($0, k: 4) }.isEmpty)
    }

    @Test("KB2: Beam=4 ranks with lp_alpha=1.2 default, rejects <eos> at rank >= beamSize, stops early, caps at cache_len, and deduplicates post-filter identical texts")
    func beamSearchBehavior() throws {
        // Pin default beam options (kills defaultLengthPenaltyAlpha 1.2 -> 0.6 mutant).
        #expect(Key2TextBeamOptions.defaultLengthPenaltyAlpha == 1.2)
        #expect(Key2TextBeamOptions().lengthPenaltyAlpha == 1.2)
        #expect(Key2TextBeamOptions.defaultKeystrokeWordBonus == 0.8)
        #expect(Key2TextBeamOptions().keystrokeWordBonus == 0.8)

        // Token map: 5="a", 6="b", 7="c", 8="ab", 9=" ", 10="- "
        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b", "c", "ab", "Ġ", "- "]
        let decoder = ByteLevelDecoder(tokens: tokens)

        // Tree where:
        // - Short path [5] (<eos>) has sum = -0.7 (len 2 incl. eos -> lp(0) = 1.0 -> -0.7)
        // - Longer path [6, 5, 7] (<eos>) has sum = -0.85 (len 4 incl. eos -> lp(1.0) = (9/6) = 1.5 -> -0.567 > -0.7)
        // - Duplicate text paths: [5, 6] -> "ab" (sum -0.5) and [8] -> "ab" (sum -0.6): must dedup keeping -0.5!
        let tree = BeamTreeNetwork(transitions: [
            []: [
                .init(id: 5, logProb: -0.2),
                .init(id: 6, logProb: -0.3),
                .init(id: 8, logProb: -0.4),
            ],
            [5]: [
                .init(id: 6, logProb: -0.3),               // [5, 6] sum -0.5
                .init(id: Key2TextTokens.eos, logProb: -0.5), // [5] finishes sum -0.7
            ],
            [5, 6]: [
                .init(id: Key2TextTokens.eos, logProb: 0.0),  // [5, 6] finishes -> "ab", sum -0.5
            ],
            [8]: [
                .init(id: Key2TextTokens.eos, logProb: -0.2), // [8] finishes -> "ab", sum -0.6 (dup of [5,6])
            ],
            [6]: [
                .init(id: 5, logProb: -0.25),              // [6, 5] sum -0.55
            ],
            [6, 5]: [
                .init(id: 7, logProb: -0.30),              // [6, 5, 7] sum -0.85
            ],
            [6, 5, 7]: [
                .init(id: Key2TextTokens.eos, logProb: 0.0),  // finishes -> "bac", sum -0.85
            ],
        ], cacheLen: 12)
        let converter = Key2TextConverter(network: tree, tokenizer: beamTokenizer, decoder: decoder)

        let withAlpha0 = try converter.convertTopK("abc", options: .init(beamSize: 4, lengthPenaltyAlpha: 0.0, keystrokeWordBonus: 0.0))
        #expect(withAlpha0.map(\.text) == ["ab", "a", "bac"])
        #expect(withAlpha0[0].score > withAlpha0[1].score)
        #expect(withAlpha0[1].score > withAlpha0[2].score)

        // Length penalty alpha = 1.0 lifts 3-token "bac" above 1-token "a".
        let withAlpha1 = try converter.convertTopK("abc", options: .init(beamSize: 4, lengthPenaltyAlpha: 1.0, keystrokeWordBonus: 0.0))
        #expect(withAlpha1.map(\.text) == ["ab", "bac", "a"])

        // Rank-gated `<eos>` admission (kills `rank < beamSize -> true` mutant):
        // With beamSize=2, at position=1, expansions are [5,7] (-0.2, rank 0), [5,8] (-0.3, rank 1),
        // and [5]+<eos> (-0.5, rank 2 == beamSize). That rank-2 `<eos>` MUST NOT enter `completed`
        // even though its sum (-0.5) would otherwise beat [5,7]+<eos> (-1.2) and [5,8]+<eos> (-1.3)!
        let rankGateTree = BeamTreeNetwork(transitions: [
            []: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.9)],
            [5]: [
                .init(id: 7, logProb: -0.1),                   // rank 0: sum -0.2
                .init(id: 8, logProb: -0.2),                   // rank 1: sum -0.3
                .init(id: Key2TextTokens.eos, logProb: -0.4),  // rank 2 >= beamSize(2): sum -0.5 -> MUST BE REJECTED
            ],
            [6]: [.init(id: 7, logProb: -0.5)],                // rank 3: sum -1.4
            [5, 7]: [.init(id: Key2TextTokens.eos, logProb: -1.0)], // finishes at step 2: sum -1.2
            [5, 8]: [.init(id: Key2TextTokens.eos, logProb: -1.0)], // finishes at step 2: sum -1.3
        ], cacheLen: 6)
        let rankGateConverter = Key2TextConverter(network: rankGateTree, tokenizer: beamTokenizer, decoder: decoder)
        let rankGated = try rankGateConverter.decodeBeamIDs("abc", options: .init(beamSize: 2, lengthPenaltyAlpha: 0.0, keystrokeWordBonus: 0.0))
        #expect(rankGated.map(\.ids) == [[5, 7], [5, 8]])
        #expect(!rankGated.map(\.ids).contains([5]))

        // Without <eos>, Beam search terminates cleanly at `cache_len`.
        let endless = BeamTreeNetwork(
            transitions: [:],
            defaultStep: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.5)],
            cacheLen: 3
        )
        let endlessConverter = Key2TextConverter(network: endless, tokenizer: beamTokenizer, decoder: decoder)
        let capped = try endlessConverter.decodeBeamIDs("a", options: .init(beamSize: 4))
        #expect(!capped.isEmpty)
        #expect(capped.allSatisfy { $0.ids.count == 3 })
    }

    @Test("KB3: beamSize == 1 and convert() take the Greedy next() fast path with zero nextTopK calls")
    func greedyFastPath() throws {
        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b"]
        let decoder = ByteLevelDecoder(tokens: tokens)
        let net = BeamTreeNetwork(transitions: [
            []: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.2)],
            [5]: [.init(id: 6, logProb: -0.1)],
            [5, 6]: [.init(id: Key2TextTokens.eos, logProb: -0.1)],
        ])
        let converter = Key2TextConverter(network: net, tokenizer: beamTokenizer, decoder: decoder)
        let greedy = try converter.convert("ab")
        let top1 = try converter.convertTopK("ab", beamSize: 1)
        #expect(greedy == "ab")
        #expect(top1 == [.init(text: "ab", score: 0)])
        #expect(net.greedyCalls == 6)
        #expect(net.topKCalls == 0)
    }

    @Test("KB4: keystroke-guided ASCII space restoration passes every case in space-restoration-cases.json")
    func spaceRestorationCases() throws {
        let url = beamRepoRoot.appendingPathComponent("Tests/TaipoKey2TextTests/Cases/space-restoration-cases.json")
        let cases = try JSONDecoder().decode([SpaceRestorationCase].self, from: Data(contentsOf: url))
        #expect(cases.count >= 15)
        for c in cases {
            let got = Key2TextOutputFilter.restoreASCIISpaces(c.input, keys: c.keystrokes)
            #expect(got == c.expected, "\(c.name): keys=\(c.keystrokes) input=\(c.input) got=\(got) expected=\(c.expected)")
            // Also verify Key2TextOutputFilter.apply(..., restoreASCIISpaces: false) leaves glued input untouched
            // when a case actually transforms input (positive control for the opt-out flag).
            if c.input != c.expected {
                let raw = Key2TextOutputFilter.apply(c.input, keys: c.keystrokes, restoreASCIISpaces: false)
                #expect(raw == c.input, "\(c.name): restoreASCIISpaces=false should not alter input")
            }
        }
    }

    @Test("KB5: CoreMLKey2TextNetwork, Key2TextConverter.load, and TaipoKey2TextHelper default to .cpuOnly and preserve explicit overrides")
    func cpuOnlyDefault() throws {
        let coreMLSource = try String(
            contentsOf: beamRepoRoot.appendingPathComponent("Sources/TaipoKey2TextCoreML/CoreMLKey2TextNetwork.swift"),
            encoding: .utf8
        )
        #expect(coreMLSource.contains("public static let `default`: Key2TextComputeUnits = .cpuOnly"))
        #expect(coreMLSource.contains("computeUnits: Key2TextComputeUnits = .default"))
        #expect(coreMLSource.contains("static func load(directory: URL, computeUnits: Key2TextComputeUnits = .default)"))
        #expect(coreMLSource.contains("case cpuAndNeuralEngine"))
        #expect(!coreMLSource.contains("case all"))

        let helperSource = try String(
            contentsOf: beamRepoRoot.appendingPathComponent("Sources/taipo-key2text-helper/main.swift"),
            encoding: .utf8
        )
        #expect(helperSource.contains("var computeUnits: Key2TextComputeUnits = .default"))
        #expect(helperSource.contains("\"--compute-units\""))

        // Exercise invalid --compute-units override on the real helper binary: must fail cleanly with .loadFailed.
        let inPipe = Pipe()
        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = beamHelperURL
        proc.arguments = ["/nonexistent", "--compute-units", "invalidUnit"]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? inPipe.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }
        try inPipe.fileHandleForWriting.write(contentsOf: try Key2TextFrame.encodeConvert(id: 1, keys: "su3", maxCandidates: 1))
        var reply: [UInt8] = []
        while reply.count < Key2TextFrame.headerSize + 1 {
            guard let chunk = try outPipe.fileHandleForReading.read(upToCount: Key2TextFrame.headerSize + 1 - reply.count),
                  !chunk.isEmpty else { break }
            reply.append(contentsOf: chunk)
        }
        #expect(reply.count == Key2TextFrame.headerSize + 1)
        let header = try Key2TextFrame.decodeHeader(Array(reply.prefix(Key2TextFrame.headerSize)))
        #expect(try Key2TextFrame.decodeResponse(header, Array(reply.dropFirst(Key2TextFrame.headerSize))) == .error(.loadFailed))
    }

    @Test("KB6: IPC v2 convert, candidates (0...4 entries with scores), error frames, and payload-limit trimming round-trip")
    func ipcV2RoundTrip() throws {
        #expect(Key2TextFrame.version == 2)
        for maxC in UInt8(1) ... UInt8(4) {
            let bytes = try Key2TextFrame.encodeConvert(id: UInt32(maxC), keys: "consumer group", maxCandidates: maxC)
            let header = try Key2TextFrame.decodeHeader(Array(bytes.prefix(16)))
            #expect(header == .init(type: .convert, requestID: UInt32(maxC), length: 15))
            #expect(try Key2TextFrame.decodeConvert(Array(bytes.dropFirst(16))) == .init(keys: "consumer group", maxCandidates: maxC))
        }

        let four: [Key2TextCandidate] = [
            .init(text: "consumer group 依然卡在", score: -0.125),
            .init(text: "consumer group 依然卡住", score: -0.5),
            .init(text: "consumer group 依舊卡在", score: -1.25),
            .init(text: "consumer group 依然卡", score: -2.0),
        ]
        for list in [[], Array(four.prefix(1)), four] {
            let encoded = try Key2TextFrame.encodeResponse(id: 42, .candidates(list, inferenceMs: 63.5))
            let header = try Key2TextFrame.decodeHeader(Array(encoded.prefix(16)))
            #expect(header.type == .candidates)
            #expect(header.requestID == 42)
            #expect(try Key2TextFrame.decodeResponse(header, Array(encoded.dropFirst(16))) == .candidates(list, inferenceMs: 63.5))
        }

        // fitWithinPayloadLimit trims trailing oversized candidates so the helper never crashes.
        let huge = Key2TextCandidate(text: String(repeating: "a", count: 3_000), score: -0.1)
        let second = Key2TextCandidate(text: String(repeating: "b", count: 2_000), score: -0.2)
        let fitted = Key2TextFrame.fitWithinPayloadLimit([huge, second])
        #expect(fitted == [huge])
        #expect(throws: Never.self) { try Key2TextFrame.encodeResponse(id: 1, .candidates(fitted, inferenceMs: 1)) }
    }

    @Test("KB11: IPC v2 rejects v1 headers, invalid maxCandidates, >4 candidates, truncated/trailing bytes, oversized payloads, and invalid UTF-8")
    func ipcV2FailClosed() throws {
        // 1. v1 header rejected with badVersion(1).
        var v1Header = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 4))
        v1Header[4] = 1
        #expect(throws: Key2TextFrame.ProtocolError.badVersion(1)) { try Key2TextFrame.decodeHeader(v1Header) }

        // 2. maxCandidates == 0 or > 4 rejected on encode and decode.
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.encodeConvert(id: 1, keys: "a", maxCandidates: 0)
        }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.encodeConvert(id: 1, keys: "a", maxCandidates: 5)
        }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) { try Key2TextFrame.decodeConvert([]) }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) { try Key2TextFrame.decodeConvert([0, 0x61]) }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) { try Key2TextFrame.decodeConvert([5, 0x61]) }

        // 3. > 4 candidates rejected on encode AND on decode with a COMPLETE 5-entry payload
        //    (kills deleting `guard count <= Int(maxCandidates)` in decodeResponse; must fail on cap, not truncation).
        let five = (0 ..< 5).map { Key2TextCandidate(text: "c\($0)", score: Float(-$0)) }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.encodeResponse(id: 1, .candidates(five, inferenceMs: 1))
        }
        var fullFivePayload: [UInt8] = []
        Key2TextFrame.append(Double(1.0).bitPattern, to: &fullFivePayload)
        Key2TextFrame.append(UInt16(5), to: &fullFivePayload)
        for cand in five {
            let b = Array(cand.text.utf8)
            Key2TextFrame.append(UInt16(b.count), to: &fullFivePayload)
            fullFivePayload.append(contentsOf: b)
            Key2TextFrame.append(cand.score.bitPattern, to: &fullFivePayload)
        }
        #expect(fullFivePayload.count == 10 + 5 * (2 + 2 + 4))
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.decodeResponse(.init(type: .candidates, requestID: 1, length: UInt32(fullFivePayload.count)), fullFivePayload)
        }
        // Cancel frame round-trip and non-zero payload rejection.
        let cancelBytes = Key2TextFrame.encodeCancel(id: 17)
        #expect(cancelBytes.count == Key2TextFrame.headerSize)
        #expect(try Key2TextFrame.decodeHeader(cancelBytes) == .init(type: .cancel, requestID: 17, length: 0))
        let badCancelLen = Key2TextFrame.encodeHeader(.init(type: .cancel, requestID: 17, length: 1))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(1)) {
            try Key2TextFrame.decodeHeader(badCancelLen)
        }

        // 4. Truncated candidate payload or trailing garbage bytes rejected.
        let validBytes = try Key2TextFrame.encodeResponse(id: 1, .candidates([.init(text: "ok", score: -0.5)], inferenceMs: 2))
        let validPayload = Array(validBytes.dropFirst(16))
        let truncated = Array(validPayload.dropLast(1))
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.decodeResponse(.init(type: .candidates, requestID: 1, length: UInt32(truncated.count)), truncated)
        }
        let trailing = validPayload + [0x00]
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.decodeResponse(.init(type: .candidates, requestID: 1, length: UInt32(trailing.count)), trailing)
        }

        // 5. Invalid UTF-8 inside candidate text rejected.
        var badUTF8 = validPayload
        badUTF8[12] = 0xFF
        badUTF8[13] = 0xFE
        #expect(throws: Key2TextFrame.ProtocolError.invalidUTF8) {
            try Key2TextFrame.decodeResponse(.init(type: .candidates, requestID: 1, length: UInt32(badUTF8.count)), badUTF8)
        }
    }

    @Test("KB17: keystroke-faithful ASCII word reranking lifts English-preserving beams while leaving pure Chinese, Daqian Zhuyin syllables, and hallucinated words unaffected")
    func keystrokeWordCoverageReranking() {
        // Positive control 1: truncated beam dropping typed English words loses to faithful beam.
        let mixed: [Key2TextCandidate] = [
            .init(text: "依然卡在", score: -2.0),
            .init(text: "consumer group 依然卡在", score: -2.9),
        ]
        let reranked = Key2TextOutputFilter.rerankByKeystrokeCoverage(mixed, keys: "consumer group u b06d83y94", bonusPerWord: 0.8)
        #expect(reranked.map(\.text) == ["consumer group 依然卡在", "依然卡在"])

        // Positive control 2: multiset cap prevents a candidate repeating one typed word from beating
        // a candidate that preserves both distinct typed words.
        let repeatTrap: [Key2TextCandidate] = [
            .init(text: "kafka kafka", score: -1.0),
            .init(text: "kafka streams", score: -1.2),
        ]
        let capped = Key2TextOutputFilter.rerankByKeystrokeCoverage(repeatTrap, keys: "kafka streams", bonusPerWord: 0.8)
        #expect(capped.map(\.text) == ["kafka streams", "kafka kafka"])

        // Negative control 1: pure Chinese keys/outputs are completely untouched.
        let chinese: [Key2TextCandidate] = [
            .init(text: "依然卡在", score: -1.0),
            .init(text: "依然卡住", score: -1.2),
        ]
        #expect(Key2TextOutputFilter.rerankByKeystrokeCoverage(chinese, keys: "u b06d83y94", bonusPerWord: 0.8) == chinese)

        // Negative control 2: valid Daqian tone-1 Zhuyin syllables (`su`, `wo`, `ji`, `go`, `do`, `to`, `no`, `so`, `up`, `rul`)
        // must NEVER promote a literal-key failure over a Chinese decoding.
        for zhuyin in ["su", "wo", "ji", "go", "do", "to", "no", "so", "up", "rul"] {
            #expect(Key2TextOutputFilter.isValidDaqianTone1Syllable(zhuyin), "\(zhuyin) should be recognized as Daqian tone-1")
            let pair: [Key2TextCandidate] = [
                .init(text: "中文詞", score: -1.0),
                .init(text: zhuyin, score: -1.1),
            ]
            #expect(Key2TextOutputFilter.rerankByKeystrokeCoverage(pair, keys: "\(zhuyin) su3", bonusPerWord: 0.8).first?.text == "中文詞")
        }

        // Positive control for non-Zhuyin short tech words (`log`, `api`, `cpu`, `k8s`, `in`, `on`, `id`).
        for word in ["log", "api", "cpu", "k8s", "in", "on", "id", "consumer"] {
            #expect(!Key2TextOutputFilter.isValidDaqianTone1Syllable(word), "\(word) is not a valid Daqian tone-1 syllable")
        }

        // Negative control 3: hallucinated English word NOT in `keys` earns zero bonus.
        let hallucinated: [Key2TextCandidate] = [
            .init(text: "依然卡在", score: -1.0),
            .init(text: "consumer 依然卡在", score: -1.1),
        ]
        #expect(Key2TextOutputFilter.rerankByKeystrokeCoverage(hallucinated, keys: "u b06d83y94", bonusPerWord: 0.8).first?.text == "依然卡在")
    }

    @Test("KB18: Key2TextBatchedDecoding executes one batched step per position with identical candidates/scores to sequential decoding; ModelFiles keeps 5 required files")
    func batchedDecodingParityAndFallback() throws {
        // Verify Key2TextModelFiles.all stays at the exact 5 required files (b4 is optional).
        #expect(Key2TextModelFiles.all.count == 5)
        #expect(!Key2TextModelFiles.all.contains(Key2TextModelFiles.decoderB4))
        #expect(Key2TextModelFiles.decoderB4 == "SharedDecoderStepB4.mlmodelc")

        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b", "c", "ab"]
        let decoder = ByteLevelDecoder(tokens: tokens)
        let transitions: [[Int]: [Key2TextTokenScore]] = [
            []: [.init(id: 5, logProb: -0.2), .init(id: 6, logProb: -0.3), .init(id: 8, logProb: -0.4)],
            [5]: [.init(id: 6, logProb: -0.3), .init(id: Key2TextTokens.eos, logProb: -0.5)],
            [5, 6]: [.init(id: Key2TextTokens.eos, logProb: -0.05)],
            [8]: [.init(id: Key2TextTokens.eos, logProb: -0.2)],
            [6]: [.init(id: 5, logProb: -0.25)],
            [6, 5]: [.init(id: 7, logProb: -0.30)],
            [6, 5, 7]: [.init(id: Key2TextTokens.eos, logProb: -0.05)],
        ]

        let sequentialNet = BeamTreeNetwork(transitions: transitions, cacheLen: 12)
        let seqConverter = Key2TextConverter(network: sequentialNet, tokenizer: beamTokenizer, decoder: decoder)
        let options = Key2TextBeamOptions(beamSize: 4, lengthPenaltyAlpha: 1.2, restoreASCIISpaces: true, keystrokeWordBonus: 0.0)
        let seqResults = try seqConverter.convertTopK("abc", options: options)

        let batchedBase = BeamTreeNetwork(transitions: transitions, cacheLen: 12)
        let batchedNet = BatchedTreeNetwork(batchedBase)
        let batchedConverter = Key2TextConverter(network: batchedNet, tokenizer: beamTokenizer, decoder: decoder)
        let batchedResults = try batchedConverter.convertTopK("abc", options: options)

        #expect(batchedResults == seqResults)
        #expect(batchedBase.topKCalls == 0)
        #expect(batchedNet.batchCalls > 0)
        #expect(batchedNet.batchCalls < sequentialNet.topKCalls)

        // Greedy (`beamSize == 1`) never touches startBatched/stepBatch.
        let callsBeforeGreedy = batchedNet.batchCalls
        _ = try batchedConverter.convert("abc")
        #expect(batchedNet.batchCalls == callsBeforeGreedy)
        #expect(batchedBase.greedyCalls > 0)

        // Runtime fallback: if stepBatch throws a non-cancellation error mid-decode, convertTopK
        // falls back cleanly to sequential batch=1 decoding and still returns exact results.
        final class FailingBatchedNetwork: Key2TextNetwork, @unchecked Sendable {
            let base: BeamTreeNetwork
            var batchAttempts = 0
            var config: Key2TextConfig { base.config }
            init(_ base: BeamTreeNetwork) { self.base = base }
            func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { try base.start(keyIDs: keyIDs) }
            func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)? {
                FailingPass(network: self)
            }
            struct FailingPass: Key2TextBatchedDecoding {
                let network: FailingBatchedNetwork
                let batchSize = 4
                mutating func stepBatch(tokens: [Int], parentIndices: [Int], position: Int, topK: Int) throws -> [[Key2TextTokenScore]] {
                    network.batchAttempts += 1
                    throw Key2TextError.inferenceFailed
                }
            }
        }
        let fallbackBase = BeamTreeNetwork(transitions: transitions, cacheLen: 12)
        let fallbackNet = FailingBatchedNetwork(fallbackBase)
        let fallbackConverter = Key2TextConverter(network: fallbackNet, tokenizer: beamTokenizer, decoder: decoder)
        let fallbackResults = try fallbackConverter.convertTopK("abc", options: options)
        #expect(fallbackNet.batchAttempts == 1)
        #expect(fallbackBase.topKCalls > 0)
        #expect(fallbackResults == seqResults)

        // Positive control: cooperative cancellation (`Key2TextError.cancelled`) must NOT fall back to sequential.
        let cancelBase = BeamTreeNetwork(transitions: transitions, cacheLen: 12)
        let cancelNet = BatchedTreeNetwork(cancelBase)
        let cancelConverter = Key2TextConverter(network: cancelNet, tokenizer: beamTokenizer, decoder: decoder)
        #expect(throws: Key2TextError.cancelled) {
            try cancelConverter.decodeBeamIDs("abc", options: options, shouldCancel: { true })
        }
        #expect(cancelBase.topKCalls == 0)
    }

    @Test("KB19: cooperative cancellation aborts stale Beam=4 decoding within 1 step so a newer convertSync completes well under 200 ms")
    func cooperativeBeamCancellation() throws {
        // 1. Pure Swift per-step cancellation stops Beam=4 immediately without running remaining steps.
        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b"]
        let decoder = ByteLevelDecoder(tokens: tokens)
        let endless = BeamTreeNetwork(
            transitions: [:],
            defaultStep: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.2)],
            cacheLen: 32
        )
        let converter = Key2TextConverter(network: endless, tokenizer: beamTokenizer, decoder: decoder)
        #expect(throws: Key2TextError.cancelled) {
            try converter.convertTopK("a", beamSize: 4, shouldCancel: { endless.topKCalls >= 2 })
        }
        #expect(endless.topKCalls == 2)

        // 2. End-to-end IPC v2 cooperative cancel with scripted helper:
        //    bufA (Beam=4) would take 800 ms without cancellation; helper polls stdin for cancel(id)
        //    every 10 ms and immediately replies .error(.cancelled) (code 6), keeping helper alive so
        //    bufB (Greedy convertSync, 200 ms timeout) finishes well under 150 ms on the same PID!
        let script = """
        exec /usr/bin/python3 -u -c '
        import os, sys, struct, select
        fd = sys.stdin.fileno()
        def read_exact(n):
            buf = b""
            while len(buf) < n:
                chunk = os.read(fd, n - len(buf))
                if not chunk:
                    return b""
                buf += chunk
            return buf
        while True:
            hdr = read_exact(16)
            if len(hdr) < 16:
                break
            magic, ver, ftype, res, req_id, length = struct.unpack("<4sBBHII", hdr)
            if ftype == 0x02:
                continue
            payload = read_exact(length)
            max_cands = payload[0]
            keys = payload[1:].decode("utf-8")
            cancelled = False
            if max_cands > 1:
                for _ in range(80):
                    r, _, _ = select.select([fd], [], [], 0.01)
                    if r:
                        chdr = read_exact(16)
                        if len(chdr) == 16:
                            _, _, ctype, _, cid, _ = struct.unpack("<4sBBHII", chdr)
                            if ctype == 0x02 and cid == req_id:
                                cancelled = True
                                break
            if cancelled:
                out = struct.pack("<4sBBHIIB", b"TK2T", 2, 0x82, 0, req_id, 1, 6)
            else:
                body = f"ok-m{max_cands}:{keys}".encode("utf-8")
                entry = struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1)
                resp_payload = struct.pack("<dH", 1.0, 1) + entry
                out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try makeScriptClient(script)
        defer { client.shutdown() }

        // Warm start so PID is established.
        guard case .success = client.convertSync("warm", maxCandidates: 1, timeout: 5) else {
            Issue.record("warm failed")
            return
        }
        let pid = try #require(client.helperPID)

        let staleGroup = DispatchGroup()
        let results = ResultMap()
        staleGroup.enter()
        client.convert("bufA", maxCandidates: 4) {
            results.set("bufA", $0)
            staleGroup.leave()
        }
        // Let bufA reach the helper before bufB arrives.
        Thread.sleep(forTimeInterval: 0.03)
        let started = Date()
        let syncResult = client.convertSync("bufB", maxCandidates: 1, timeout: 0.2)
        let elapsedMs = Date().timeIntervalSince(started) * 1000
        #expect(staleGroup.wait(timeout: .now() + 5) == .success)

        #expect(results.get("bufA") == .failure(.superseded))
        guard case let .success(answerB) = syncResult else {
            Issue.record("bufB failed: \(syncResult) after \(elapsedMs) ms")
            return
        }
        #expect(answerB.text == "ok-m1:bufB")
        #expect(elapsedMs < 150)
        #expect(client.helperPID == pid)
    }

    @Test("KB19: batched Beam=4 cancels mid-loop without falling back to sequential decoding")
    func batchedBeamMidLoopCancelDoesNotFallback() throws {
        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b"]
        let decoder = ByteLevelDecoder(tokens: tokens)
        let base = BeamTreeNetwork(
            transitions: [:],
            defaultStep: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.2)],
            cacheLen: 32
        )
        let batchedNet = BatchedTreeNetwork(base)
        let converter = Key2TextConverter(network: batchedNet, tokenizer: beamTokenizer, decoder: decoder)

        // Edge-triggered one-shot cancel (models real helper pipe polling consuming the cancel frame once):
        // if decodeBeamIDs swallowed `.cancelled` and fell back to sequential, sequential would see
        // `shouldCancel() == false` and decode to completion instead of throwing `.cancelled`.
        var cancelFired = false
        #expect(throws: Key2TextError.cancelled) {
            try converter.decodeBeamIDs(
                "a",
                options: Key2TextBeamOptions(beamSize: 4),
                shouldCancel: {
                    if !cancelFired, batchedNet.batchCalls >= 2 {
                        cancelFired = true
                        return true
                    }
                    return false
                }
            )
        }
        #expect(cancelFired)
        #expect(batchedNet.batchCalls == 2)
        #expect(base.topKCalls == 0)
    }

    @Test("KB19: Key2TextHelperDispatch.pollCancel drains stale cancel frames for other request IDs and matches only the active request ID")
    func helperPollCancelMatchesOnlyActiveRequestID() throws {
        let (readFD, writeFD) = try makePipeFDs()
        defer {
            Darwin.close(readFD)
            Darwin.close(writeFD)
        }

        // Empty pipe -> not cancelled.
        #expect(
            Key2TextHelperDispatch.pollCancel(
                inputFD: readFD,
                requestID: 42,
                readExactly: { readExactFD(readFD, count: $0) }
            ) == .notCancelled
        )

        // Stale cancel for earlier request 41 must NOT cancel active request 42, and must be drained.
        try writeAllFD(writeFD, Key2TextFrame.encodeCancel(id: 41))
        #expect(
            Key2TextHelperDispatch.pollCancel(
                inputFD: readFD,
                requestID: 42,
                readExactly: { readExactFD(readFD, count: $0) }
            ) == .notCancelled
        )
        var emptyCheck = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        #expect(poll(&emptyCheck, 1, 0) == 0)

        // Stale cancel(41) followed by matching cancel(42) drains 41 and returns .cancelled on 42.
        try writeAllFD(writeFD, Key2TextFrame.encodeCancel(id: 41))
        try writeAllFD(writeFD, Key2TextFrame.encodeCancel(id: 42))
        #expect(
            Key2TextHelperDispatch.pollCancel(
                inputFD: readFD,
                requestID: 42,
                readExactly: { readExactFD(readFD, count: $0) }
            ) == .cancelled
        )
        #expect(poll(&emptyCheck, 1, 0) == 0)

        // Unexpected non-cancel frame mid-request fails closed with .protocolError.
        try writeAllFD(writeFD, try Key2TextFrame.encodeConvert(id: 42, keys: "a", maxCandidates: 1))
        #expect(
            Key2TextHelperDispatch.pollCancel(
                inputFD: readFD,
                requestID: 42,
                readExactly: { readExactFD(readFD, count: $0) }
            ) == .protocolError
        )
    }

    @Test("KB19: Key2TextHelperDispatch.handleConvert polls real pipe cancel frames for Beam=4 without CoreML models")
    func helperDispatchHandleConvertPollsPipeCancelWithoutModels() throws {
        let (readFD, writeFD) = try makePipeFDs()
        defer {
            Darwin.close(readFD)
            Darwin.close(writeFD)
        }

        final class PipeCancellingNetwork: Key2TextNetwork, @unchecked Sendable {
            let base: BeamTreeNetwork
            let writeFD: Int32
            var config: Key2TextConfig { base.config }
            init(base: BeamTreeNetwork, writeFD: Int32) {
                self.base = base
                self.writeFD = writeFD
            }
            struct Pass: Key2TextDecoding {
                let network: PipeCancellingNetwork
                var inner: any Key2TextDecoding
                mutating func next(token: Int, position: Int) throws -> Int {
                    try inner.next(token: token, position: position)
                }
                mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
                    let result = try inner.nextTopK(token: token, position: position, topK: topK)
                    if network.base.topKCalls == 1 {
                        // Stale cancel for previous request 6: must be drained without stopping request 7.
                        try writeAllFD(network.writeFD, Key2TextFrame.encodeCancel(id: 6))
                    } else if network.base.topKCalls == 2 {
                        // Matching cancel for active request 7: must abort before next step.
                        try writeAllFD(network.writeFD, Key2TextFrame.encodeCancel(id: 7))
                    }
                    return result
                }
            }
            func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
                Pass(network: self, inner: try base.start(keyIDs: keyIDs))
            }
        }

        let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "b"]
        let decoder = ByteLevelDecoder(tokens: tokens)
        let endlessBase = BeamTreeNetwork(
            transitions: [:],
            defaultStep: [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.2)],
            cacheLen: 32
        )
        let pipeNet = PipeCancellingNetwork(base: endlessBase, writeFD: writeFD)
        let converter = Key2TextConverter(network: pipeNet, tokenizer: beamTokenizer, decoder: decoder)

        var protocolErrorCalled = false
        let beamResponse = Key2TextHelperDispatch.handleConvert(
            request: .init(keys: "a", maxCandidates: 4),
            requestID: 7,
            converter: converter,
            inputFD: readFD,
            readExactly: { readExactFD(readFD, count: $0) },
            nowMs: { 10.0 },
            onProtocolError: { protocolErrorCalled = true }
        )
        #expect(beamResponse == .error(.cancelled))
        #expect(!protocolErrorCalled)
        #expect(endlessBase.topKCalls == 2)

        // Greedy (`maxCandidates == 1`) does not poll for cancel frames and completes normally.
        let greedyBase = BeamTreeNetwork(
            transitions: [
                []: [.init(id: 5, logProb: -0.1)],
                [5]: [.init(id: Key2TextTokens.eos, logProb: -0.1)],
            ],
            cacheLen: 8
        )
        let greedyConverter = Key2TextConverter(network: greedyBase, tokenizer: beamTokenizer, decoder: decoder)
        try writeAllFD(writeFD, Key2TextFrame.encodeCancel(id: 8))
        let greedyResponse = Key2TextHelperDispatch.handleConvert(
            request: .init(keys: "a", maxCandidates: 1),
            requestID: 8,
            converter: greedyConverter,
            inputFD: readFD,
            readExactly: { readExactFD(readFD, count: $0) },
            nowMs: { 10.0 },
            onProtocolError: { protocolErrorCalled = true }
        )
        guard case let .candidates(cands, _) = greedyResponse else {
            Issue.record("expected greedy candidates, got \(greedyResponse)")
            return
        }
        #expect(cands.map(\.text) == ["a"])
        #expect(!protocolErrorCalled)
    }

    @Test("KB19: Key2TextHelperClient post-write cancelImmediately cancels bufA when bufB arrives after pipe write and before inFlightRequestID registration")
    func postWriteCancelImmediatelyRaceWindow() throws {
        let script = """
        exec /usr/bin/python3 -u -c '
        import os, sys, struct, select
        fd = sys.stdin.fileno()
        def read_exact(n):
            buf = b""
            while len(buf) < n:
                chunk = os.read(fd, n - len(buf))
                if not chunk:
                    return b""
                buf += chunk
            return buf
        while True:
            hdr = read_exact(16)
            if len(hdr) < 16:
                break
            magic, ver, ftype, res, req_id, length = struct.unpack("<4sBBHII", hdr)
            if ftype == 0x02:
                continue
            payload = read_exact(length)
            max_cands = payload[0]
            keys = payload[1:].decode("utf-8")
            cancelled = False
            if max_cands > 1:
                for _ in range(80):
                    r, _, _ = select.select([fd], [], [], 0.01)
                    if r:
                        chdr = read_exact(16)
                        if len(chdr) == 16:
                            _, _, ctype, _, cid, _ = struct.unpack("<4sBBHII", chdr)
                            if ctype == 0x02 and cid == req_id:
                                cancelled = True
                                break
            if cancelled:
                out = struct.pack("<4sBBHIIB", b"TK2T", 2, 0x82, 0, req_id, 1, 6)
            else:
                body = f"ok-m{max_cands}:{keys}".encode("utf-8")
                entry = struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1)
                resp_payload = struct.pack("<dH", 1.0, 1) + entry
                out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try makeScriptClient(script)
        defer { client.shutdown() }

        guard case .success = client.convertSync("warm", maxCandidates: 1, timeout: 5) else {
            Issue.record("warm failed")
            return
        }
        let pid = try #require(client.helperPID)

        let results = ResultMap()
        let bufAGroup = DispatchGroup()
        let bufBGroup = DispatchGroup()
        let hookFired = LockedBox(false)
        let bufBStartedAt = LockedBox<Date?>(nil)
        let bufBFinishedAt = LockedBox<Date?>(nil)

        bufAGroup.enter()
        bufBGroup.enter()

        // Inject bufB strictly AFTER skipBeforeSend passed and process.write(bufA) succeeded,
        // and strictly BEFORE inFlightRequestID is registered under lock: convert("bufB") sees
        // inFlightRequestID == nil (sends no cancel), so ONLY perform's cancelImmediately can cancel bufA.
        client.onAfterWriteBeforeRegister = { [weak client] _, keys, _ in
            guard keys == "bufA" else { return }
            hookFired.set(true)
            bufBStartedAt.set(Date())
            client?.convert("bufB", maxCandidates: 1) { res in
                bufBFinishedAt.set(Date())
                results.set("bufB", res)
                bufBGroup.leave()
            }
        }

        client.convert("bufA", maxCandidates: 4) { res in
            results.set("bufA", res)
            bufAGroup.leave()
        }

        #expect(bufBGroup.wait(timeout: .now() + 2) == .success)
        #expect(bufAGroup.wait(timeout: .now() + 2) == .success)
        #expect(hookFired.get())
        #expect(results.get("bufA") == .failure(.superseded))

        guard case let .success(answerB) = results.get("bufB") else {
            Issue.record("bufB failed: \(String(describing: results.get("bufB")))")
            return
        }
        #expect(answerB.text == "ok-m1:bufB")
        let start = try #require(bufBStartedAt.get())
        let end = try #require(bufBFinishedAt.get())
        let elapsedMs = end.timeIntervalSince(start) * 1000
        #expect(elapsedMs < 150, "bufB waited \(elapsedMs) ms (cancelImmediately did not fire)")
        #expect(client.helperPID == pid)
    }

    @Test("KB19: with the real 5-file model, Key2TextHelperClient cancels stale running Beam=4 so bufB convertSync succeeds 20/20 on the same PID (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()).isEmpty))
    func realModelFB3CooperativeCancel() throws {
        var config = Key2TextHelperClient.Configuration(
            executableURL: beamHelperURL,
            modelDirectory: Key2TextModelFiles.defaultDirectory()
        )
        config.firstTimeout = 30
        config.timeout = 10
        let client = Key2TextHelperClient(configuration: config)
        defer { client.shutdown() }

        // Warm start so model is resident and PID is established.
        guard case .success = client.convertSync("consumer group u b06d83y94", maxCandidates: 1, timeout: 25) else {
            Issue.record("warm failed")
            return
        }
        let pid = try #require(client.helperPID)

        let bufA = "consumer group u b06d83y94"
        let bufB = "consumer group u b06d83y94 su3"
        // Unoptimized DEBUG runs under parallel `swift test` CI load on `macbook` starved at 506.9 ms;
        // `#else` release strictly enforces `0.2` s and `maxMs <= 200.0`.
        #if DEBUG
        let timeout: TimeInterval = 2.0
        #else
        let timeout: TimeInterval = 0.2
        #endif

        var waitsMs: [Double] = []
        waitsMs.reserveCapacity(20)
        for round in 0 ..< 20 {
            let staleGroup = DispatchGroup()
            staleGroup.enter()
            client.convert(bufA, maxCandidates: 4) { _ in staleGroup.leave() }
            // Alternate immediate (0 ms) and mid-decode (15 ms) arrivals to exercise both races.
            if round % 2 == 1 { Thread.sleep(forTimeInterval: 0.015) }
            let t0 = Date()
            let res = client.convertSync(bufB, maxCandidates: 1, timeout: timeout)
            let dt = Date().timeIntervalSince(t0) * 1000
            #expect(staleGroup.wait(timeout: .now() + 5) == .success)
            guard case let .success(ans) = res else {
                Issue.record("round \(round) failed: \(res) after \(String(format: "%.1f", dt)) ms")
                return
            }
            #expect(!ans.text.isEmpty)
            waitsMs.append(dt)
        }
        #expect(client.helperPID == pid)
        waitsMs.sort()
        let p50 = waitsMs[waitsMs.count / 2]
        let maxMs = waitsMs.last ?? 0
        #if !DEBUG
        #expect(maxMs <= 200.0, "release FB3 p50=\(p50) ms max=\(maxMs) ms")
        #endif
    }
}

@Suite(.serialized) struct Key2TextBeamIntegrationTests {
    @Test("KB7: OD1=A asymmetric policy uses pauseMaxCandidates=4 on pause and commitWaitMaxCandidates=1 on Enter/punctuation")
    func asymmetricPolicyAndWire() throws {
        #expect(Key2TextPolicy.pauseMaxCandidates == 4)
        #expect(Key2TextPolicy.commitWaitMaxCandidates == 1)

        let main = try String(
            contentsOf: beamRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"),
            encoding: .utf8
        )
        #expect(main.contains("helper.convert(buffer, maxCandidates: Key2TextPolicy.pauseMaxCandidates)"))
        #expect(main.contains("session.insertGenerated(answer.candidateTexts, ifBuffer: buffer)"))
        #expect(main.contains("helper.convertSync($0, timeout: $1)"))

        // Verify on the wire: pause sends maxCandidates=4, commit-wait convertSync sends maxCandidates=1.
        let script = """
        exec /usr/bin/python3 -u -c '
        import sys, struct
        while True:
            hdr = sys.stdin.buffer.read(16)
            if len(hdr) < 16:
                break
            magic, ver, ftype, res, req_id, length = struct.unpack("<4sBBHII", hdr)
            payload = sys.stdin.buffer.read(length)
            max_cands = payload[0]
            keys = payload[1:].decode("utf-8")
            entries = b""
            for i in range(max_cands):
                body = f"m{max_cands}-c{i+1}:{keys}".encode("utf-8")
                entries += struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1 * (i + 1))
            resp_payload = struct.pack("<dH", 2.0, max_cands) + entries
            out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try makeScriptClient(script)
        defer { client.shutdown() }

        let syncRes = client.convertSync("su3", timeout: 5)
        guard case let .success(syncAnswer) = syncRes else { Issue.record("sync failed: \(syncRes)"); return }
        #expect(syncAnswer.candidates.count == 1)
        #expect(syncAnswer.text == "m1-c1:su3")

        let pauseGroup = DispatchGroup()
        let results = ResultMap()
        pauseGroup.enter()
        client.convert("su3", maxCandidates: Key2TextPolicy.pauseMaxCandidates) {
            results.set("pause", $0)
            pauseGroup.leave()
        }
        #expect(pauseGroup.wait(timeout: .now() + 10) == .success)
        guard case let .success(pauseAnswer) = results.get("pause") else { Issue.record("pause failed"); return }
        #expect(pauseAnswer.candidates.count == 4)
        #expect(pauseAnswer.candidateTexts == ["m4-c1:su3", "m4-c2:su3", "m4-c3:su3", "m4-c4:su3"])
    }

    @Test("KB12: coalescing allows maxCandidates=1 to join in-flight maxCandidates=4, but never merges maxCandidates=4 onto maxCandidates=1", .timeLimit(.minutes(1)))
    func coalescingWithMaxCandidates() throws {
        let script = """
        exec /usr/bin/python3 -u -c '
        import sys, struct, time
        count = 0
        while True:
            hdr = sys.stdin.buffer.read(16)
            if len(hdr) < 16:
                break
            magic, ver, ftype, res, req_id, length = struct.unpack("<4sBBHII", hdr)
            payload = sys.stdin.buffer.read(length)
            max_cands = payload[0]
            keys = payload[1:].decode("utf-8")
            count += 1
            time.sleep(0.12)
            entries = b""
            for i in range(max_cands):
                body = f"call{count}-m{max_cands}-c{i+1}:{keys}".encode("utf-8")
                entries += struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1 * (i + 1))
            resp_payload = struct.pack("<dH", 1.0, max_cands) + entries
            out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try makeScriptClient(script)
        defer { client.shutdown() }

        // 1. Pause (4) in flight + Enter commit-wait (1) -> coalesces into single helper call #1!
        let g1 = DispatchGroup()
        let r1 = ResultMap()
        g1.enter()
        client.convert("buf", maxCandidates: 4) { r1.set("pause", $0); g1.leave() }
        let enterRes = client.convertSync("buf", maxCandidates: 1, timeout: 5)
        #expect(g1.wait(timeout: .now() + 10) == .success)
        guard case let .success(p1) = r1.get("pause"), case let .success(e1) = enterRes else {
            Issue.record("case 1 failed")
            return
        }
        #expect(p1.text == "call1-m4-c1:buf")
        #expect(e1.text == "call1-m4-c1:buf")
        #expect(p1.candidates.count == 4)

        // 2. Greedy (1) in flight + Pause (4) -> must NOT coalesce; Pause runs as helper call #3 with 4 candidates!
        let g2 = DispatchGroup()
        let r2 = ResultMap()
        g2.enter()
        client.convert("buf2", maxCandidates: 1) { r2.set("greedy", $0); g2.leave() }
        g2.enter()
        client.convert("buf2", maxCandidates: 4) { r2.set("beam", $0); g2.leave() }
        #expect(g2.wait(timeout: .now() + 10) == .success)
        guard case let .success(gr) = r2.get("greedy"), case let .success(bm) = r2.get("beam") else {
            Issue.record("case 2 failed")
            return
        }
        #expect(gr.text == "call2-m1-c1:buf2")
        #expect(gr.candidates.count == 1)
        #expect(bm.text == "call3-m4-c1:buf2")
        #expect(bm.candidates.count == 4)
    }

    @Test("KB10: with the real model, helper on .cpuOnly returns 1...4 deduplicated Beam=4 candidates and 1 Greedy candidate (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()).isEmpty))
    func realModelBeam4Smoke() async throws {
        var config = Key2TextHelperClient.Configuration(
            executableURL: beamHelperURL,
            modelDirectory: Key2TextModelFiles.defaultDirectory()
        )
        config.firstTimeout = 30
        config.timeout = 10
        let client = Key2TextHelperClient(configuration: config)
        defer { client.shutdown() }

        let greedy = client.convertSync("u b06d83y94", maxCandidates: 1, timeout: 25)
        guard case let .success(gAnswer) = greedy else { Issue.record("greedy failed: \(greedy)"); return }
        #expect(gAnswer.candidates.count == 1)
        #expect(gAnswer.text == "依然卡在")

        let beam: Result<Key2TextResult, Key2TextClientError> = await withCheckedContinuation { cont in
            client.convert("consumer group u b06d83y94", maxCandidates: 4) { cont.resume(returning: $0) }
        }
        guard case let .success(bAnswer) = beam else { Issue.record("beam failed: \(beam)"); return }
        #expect((1 ... 4).contains(bAnswer.candidates.count))
        #expect(Set(bAnswer.candidateTexts).count == bAnswer.candidateTexts.count)
        #expect(bAnswer.candidates.allSatisfy { !$0.text.isEmpty && $0.score.isFinite })
    }
}

@Suite struct SpacebarModelMarginTests {
    @Test("SC9: existing greedy and beam steps retain the smaller gap across split UTF-8 tokens")
    func retainsMarginsWithoutExtraPredictions() throws {
        let byteScalars = Dictionary(uniqueKeysWithValues: ByteLevelDecoder.unicodeToByte.map { ($0.value, $0.key) })
        func token(_ bytes: some Sequence<UInt8>) -> String {
            String(String.UnicodeScalarView(bytes.compactMap { byteScalars[$0] }))
        }
        let dai = Array("戴".utf8)
        var tokens = [String?](repeating: nil, count: 64)
        tokens[10] = token(dai.prefix(1))
        tokens[11] = token(dai.dropFirst())
        tokens[12] = token(" 雨".utf8)
        tokens[14] = token("傘".utf8)
        let transitions: [[Int]: [Key2TextTokenScore]] = [
            []: [.init(id: 10, logProb: -0.125), .init(id: 14, logProb: -2.125)],
            [10]: [.init(id: 11, logProb: -0.125), .init(id: 14, logProb: -0.625)],
            [10, 11]: [.init(id: 12, logProb: -0.125), .init(id: 14, logProb: -2.125)],
        ]
        for beam in [1, 2] {
            let ordinaryNetwork = BeamTreeNetwork(transitions: transitions)
            let ordinary = Key2TextConverter(network: ordinaryNetwork, tokenizer: beamTokenizer, decoder: ByteLevelDecoder(tokens: tokens))
            let original = try ordinary.convertTopK("294m3", beamSize: beam)
            let scoredNetwork = BeamTreeNetwork(transitions: transitions)
            let scored = Key2TextConverter(network: scoredNetwork, tokenizer: beamTokenizer, decoder: ByteLevelDecoder(tokens: tokens))
            let result = try scored.convertTopK("294m3", options: .init(beamSize: beam, collectsCharacterMargins: true))
            #expect(result.map(\.text) == original.map(\.text))
            #expect(result.map(\.score) == original.map(\.score))
            #expect(result.first?.text == "戴雨")
            #expect(result.first?.characterMargins == [0.5, 2])
            #expect(scoredNetwork.greedyCalls + scoredNetwork.topKCalls == ordinaryNetwork.greedyCalls + ordinaryNetwork.topKCalls)
        }
    }
}
