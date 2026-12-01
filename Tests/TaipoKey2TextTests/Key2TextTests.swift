import Darwin
import Foundation
import Testing
import TaipoIME
@testable import TaipoKey2Text

// Spec 043: tokenizer, decoding, output rule, frames, the IME boundary, and the IME client
// against the real TaipoKey2TextHelper process.

private let tokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1, eos: 2)

/// A decoder pass that returns scripted ids, recording what it was fed.
private final class Script: Key2TextNetwork, @unchecked Sendable {
    let config: Key2TextConfig
    let ids: [Int]
    var fed: [(token: Int, position: Int)] = []

    init(_ ids: [Int], cacheLen: Int = 96) {
        self.ids = ids
        config = Key2TextConfig(encLen: 160, cacheLen: cacheLen, decLayers: 1, nHeads: 1, dModel: 4,
                                outVocabSize: 300, variant: "test")
    }

    struct Pass: Key2TextDecoding {
        let script: Script
        var step = 0
        mutating func next(token: Int, position: Int) throws -> Int {
            script.fed.append((token, position))
            defer { step += 1 }
            return step < script.ids.count ? script.ids[step] : 200
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { Pass(script: self) }
}

/// ByteLevel tokens: id 0–4 special, 5 = "a", 6 = "Ġb" (" b"), 7–9 = the three bytes of 你 in ByteLevel form.
private let byteTokens: [String?] = [nil, nil, nil, nil, nil, "a", "Ġb", "ä", "½", "ł"]

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

@Suite struct Key2TextUnitTests {
    @Test("KX1: encode wraps the key ids in <bos> and <eos>")
    func encode() throws {
        #expect(try tokenizer.encode("su3", encLen: 160) == [1, 87, 89, 23, 2])
        #expect(try tokenizer.encode("u b", encLen: 160) == [1, 89, 4, 70, 2])
    }

    @Test("KX1: the tokenizer loads char_to_id and the special ids from key_tokenizer.json")
    func loadTokenizer() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"special_ids":{"pad":0,"bos":1,"eos":2,"unk":3},"char_to_id":{" ":4,"s":87,"u":89,"3":23}}"#.utf8).write(to: url)
        let loaded = try KeyTokenizer.load(url)
        #expect(try loaded.encode("su3 ", encLen: 160) == [1, 87, 89, 23, 4, 2])
    }

    @Test("KX2: 158 keys encode; 159 keys throw tooManyKeys(159)")
    func lengthBoundary() throws {
        #expect(try tokenizer.encode(String(repeating: "a", count: 158), encLen: 160).count == 160)
        #expect(throws: Key2TextError.tooManyKeys(159)) {
            try tokenizer.encode(String(repeating: "a", count: 159), encLen: 160)
        }
    }

    @Test("KX19: a key outside printable ASCII throws unsupportedKey")
    func unsupported() {
        #expect(throws: Key2TextError.unsupportedKey) { try tokenizer.encode("su\t3", encLen: 160) }
        #expect(throws: Key2TextError.unsupportedKey) { try tokenizer.encode("你", encLen: 160) }
    }

    @Test("KX3: ByteLevel decoding restores ASCII, the leading-space marker and multi-byte Chinese; special ids are skipped")
    func byteLevel() {
        let decoder = ByteLevelDecoder(tokens: byteTokens)
        #expect(decoder.decode([5, 6]) == "a b")
        #expect(decoder.decode([7, 8, 9]) == "你")
        #expect(decoder.decode([1, 7, 8, 9, 2, 3, 4, 0]) == "你")
        // A cut-off character becomes U+FFFD rather than vanishing.
        #expect(decoder.decode([7, 8]) == "\u{FFFD}")
    }

    @Test("KX3: the decoder loads model.vocab and drops special added tokens")
    func loadDecoder() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let json = #"{"added_tokens":[{"id":0,"special":true},{"id":1,"special":true},{"id":2,"special":true}],"model":{"vocab":{"<pad>":0,"<bos>":1,"<eos>":2,"a":3,"Ġb":4}}}"#
        try Data(json.utf8).write(to: url)
        let decoder = try ByteLevelDecoder.load(url, vocabSize: 5)
        #expect(decoder.decode([1, 3, 4, 2]) == "a b")
    }

    @Test("KX4: argmax skips 0, 1, 3 and 4 and keeps the lowest id on a tie")
    func argmax() {
        let logits: [Float] = [9, 9, 1, 9, 9, 5, 5, 2]
        #expect(logits.withUnsafeBufferPointer { Key2TextArgmax.best($0) } == 5)
        let eosBest: [Float16] = [9, 9, 8, 9, 9, 5]
        #expect(eosBest.withUnsafeBufferPointer { Key2TextArgmax.best($0) } == 2)
        // Positive control: without the ban, id 0 wins.
        #expect(logits.withUnsafeBufferPointer { Key2TextArgmax.best($0, banned: []) } == 0)
    }

    @Test("KX5: greedy decoding feeds <bos> at 0, stops at <eos> and leaves it out")
    func greedyStops() throws {
        let script = Script([7, 8, 9, 2, 5])
        let converter = Key2TextConverter(network: script, tokenizer: tokenizer, decoder: ByteLevelDecoder(tokens: byteTokens))
        #expect(try converter.decodeIDs("su3") == [7, 8, 9])
        #expect(script.fed.map(\.token) == [1, 7, 8, 9])
        #expect(script.fed.map(\.position) == [0, 1, 2, 3])
        #expect(try converter.convert("su3") == "你")
    }

    @Test("KX5: without <eos> decoding stops after cache_len steps")
    func greedyCap() throws {
        let script = Script([], cacheLen: 4)
        let converter = Key2TextConverter(network: script, tokenizer: tokenizer, decoder: ByteLevelDecoder(tokens: byteTokens))
        #expect(try converter.decodeIDs("a").count == 4)
        #expect(script.fed.map(\.position) == [0, 1, 2, 3])
    }

    @Test("KX6: the Phase 1 rule drops a leading '- ' unless the keys start with '-'; other text only loses outer spaces")
    func outputRule() {
        #expect(Key2TextOutputFilter.apply("- 依然卡在", keys: "u b06d83y94") == "依然卡在")
        #expect(Key2TextOutputFilter.apply("- 依然卡在", keys: "-u b06") == "- 依然卡在")
        #expect(Key2TextOutputFilter.apply("  依然卡在 ", keys: "u b06d83y94") == "依然卡在")
        #expect(Key2TextOutputFilter.apply("-consumer", keys: "consumer") == "-consumer")
    }

    @Test("KX7: convert, text and error frames round-trip")
    func frames() throws {
        let request = try Key2TextFrame.encodeConvert(id: 7, keys: "u b06d83y94")
        let header = try Key2TextFrame.decodeHeader(Array(request.prefix(16)))
        #expect(header == .init(type: .convert, requestID: 7, length: 11))
        #expect(try Key2TextFrame.decodeConvert(Array(request.dropFirst(16))) == "u b06d83y94")
        for response: Key2TextFrame.Response in [.text("依然卡在", inferenceMs: 12.5), .text("", inferenceMs: 0),
                                                  .error(.missingModelFiles), .error(.inferenceFailed)] {
            let bytes = try Key2TextFrame.encodeResponse(id: 9, response)
            let h = try Key2TextFrame.decodeHeader(Array(bytes.prefix(16)))
            #expect(h.requestID == 9)
            #expect(try Key2TextFrame.decodeResponse(h, Array(bytes.dropFirst(16))) == response)
        }
    }

    @Test("KX16: bad magic, version, type or length throw; an oversized convert throws before writing")
    func frameErrors() throws {
        let good = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 3))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(good) }
        var magic = good; magic[0] = 0
        #expect(throws: Key2TextFrame.ProtocolError.badMagic) { try Key2TextFrame.decodeHeader(magic) }
        var version = good; version[4] = 2
        #expect(throws: Key2TextFrame.ProtocolError.badVersion(2)) { try Key2TextFrame.decodeHeader(version) }
        var type = good; type[5] = 0x7F
        #expect(throws: Key2TextFrame.ProtocolError.unknownType(0x7F)) { try Key2TextFrame.decodeHeader(type) }
        let long = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 1_025))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(1_025)) { try Key2TextFrame.decodeHeader(long) }
        let edge = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 1_024))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(edge) }
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(1_025)) {
            try Key2TextFrame.encodeConvert(id: 1, keys: String(repeating: "a", count: 1_025))
        }
        #expect(throws: Key2TextFrame.ProtocolError.invalidUTF8) { try Key2TextFrame.decodeConvert([0xFF, 0xFE]) }
    }

    @Test("KX33: response frame limits reject oversized text and non-1-byte error payloads; 4096-byte text and 1-byte error pass")
    func responseFrameLimits() throws {
        let textEdge = Key2TextFrame.encodeHeader(.init(type: .text, requestID: 1, length: 4_104))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(textEdge) }
        let textOver = Key2TextFrame.encodeHeader(.init(type: .text, requestID: 1, length: 4_105))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(4_105)) { try Key2TextFrame.decodeHeader(textOver) }
        #expect(throws: Never.self) {
            try Key2TextFrame.encodeResponse(id: 1, .text(String(repeating: "a", count: 4_096), inferenceMs: 1))
        }
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(4_097)) {
            try Key2TextFrame.encodeResponse(id: 1, .text(String(repeating: "a", count: 4_097), inferenceMs: 1))
        }
        let errEdge = Key2TextFrame.encodeHeader(.init(type: .error, requestID: 1, length: 1))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(errEdge) }
        let errOver = Key2TextFrame.encodeHeader(.init(type: .error, requestID: 1, length: 2))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(2)) { try Key2TextFrame.decodeHeader(errOver) }
        #expect(throws: Key2TextFrame.ProtocolError.malformedPayload) {
            try Key2TextFrame.decodeResponse(.init(type: .error, requestID: 1, length: 0), [])
        }
        #expect(throws: Key2TextFrame.ProtocolError.unknownErrorCode(99)) {
            try Key2TextFrame.decodeResponse(.init(type: .error, requestID: 1, length: 1), [99])
        }
    }

    @Test("KX8: no IME source imports CoreML and TaipoIMEApp does not depend on TaipoKey2TextCoreML (positive control: the helper does)")
    func boundary() throws {
        for target in ["TaipoIME", "TaipoIMEApp", "TaipoCore", "TaipoKey2Text"] {
            let dir = repoRoot.appendingPathComponent("Sources/\(target)")
            let files = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                #expect(!text.contains("import CoreML"), "\(target)/\(file.lastPathComponent)")
            }
        }
        let helper = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoKey2TextCoreML/CoreMLKey2TextNetwork.swift"), encoding: .utf8)
        #expect(helper.contains("import CoreML"))
        let package = try String(contentsOf: repoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        let app = try #require(package.range(of: #"name: "TaipoIMEApp",\s*dependencies: \[[^\]]*\]"#, options: .regularExpression))
        #expect(!package[app].contains("TaipoKey2TextCoreML"))
        #expect(package[app].contains("TaipoKey2Text"))
        let ime = try #require(package.range(of: #"name: "TaipoIME", dependencies: \[[^\]]*\]"#, options: .regularExpression))
        #expect(!package[ime].contains("TaipoKey2TextCoreML"))
        #expect(package[ime].contains("TaipoKey2Text"))
        let helperTarget = try #require(package.range(of: #"name: "taipo-key2text-helper", dependencies: \[[^\]]*\]"#, options: .regularExpression))
        #expect(package[helperTarget].contains("TaipoKey2TextCoreML"))
    }
}

// MARK: - The IME client against the real helper process

private var helperURL: URL {
    // The helper is built next to the test bundle. This target has no resources (no Bundle.module),
    // so find the bundle from the loaded test binary: <dir>/TaipoPackageTests.xctest/Contents/MacOS/….
    var info = Dl_info()
    var url = URL(fileURLWithPath: CommandLine.arguments[0])
    if dladdr(#dsohandle, &info) != 0, let path = info.dli_fname {
        url = URL(fileURLWithPath: String(cString: path))
    }
    while url.pathComponents.count > 1, url.pathExtension != "xctest" { url.deleteLastPathComponent() }
    return url.deletingLastPathComponent().appendingPathComponent("taipo-key2text-helper")
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var offsetNs: UInt64 = 0
    func advance(seconds: Double) { lock.withLock { offsetNs += UInt64(seconds * 1e9) } }
    func now() -> UInt64 { lock.withLock { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + offsetNs } }
}

private func call(_ client: Key2TextHelperClient, _ keys: String) async -> Result<Key2TextResult, Key2TextClientError> {
    await withCheckedContinuation { continuation in client.convert(keys) { continuation.resume(returning: $0) } }
}

private func missingModelClient(clock: Clock = Clock()) -> Key2TextHelperClient {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-missing-\(UUID().uuidString)")
    var configuration = Key2TextHelperClient.Configuration(executableURL: helperURL, modelDirectory: dir)
    // The first launch of a freshly built binary can wait on the system's code scan (seen: > 15 s under load).
    configuration.firstTimeout = 120
    return Key2TextHelperClient(configuration: configuration, now: { clock.now() })
}

@Suite(.serialized) struct Key2TextHelperTests {
    @Test("KX17: with no model folder the helper answers missingModelFiles and keeps running")
    func missingModel() async throws {
        let client = missingModelClient()
        defer { client.shutdown() }
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let pid = try #require(client.helperPID)
        #expect(kill(pid, 0) == 0)
        #expect(await call(client, "cl3") == .failure(.model(.missingModelFiles)))
        #expect(client.helperPID == pid)
    }

    @Test("KX18: after kill -9 the request fails, no restart within 120 s, and a restart after the gate")
    func crashGate() async throws {
        let clock = Clock()
        let client = missingModelClient(clock: clock)
        defer { client.shutdown() }
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let first = try #require(client.helperPID)
        kill(first, SIGKILL)
        guard case .failure(.helperFailed) = await call(client, "su3") else {
            Issue.record("expected helperFailed")
            return
        }
        #expect(client.helperPID == nil)
        clock.advance(seconds: 119)
        #expect(await call(client, "su3") == .failure(.restartGate))
        #expect(client.helperPID == nil)
        clock.advance(seconds: 2)
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let second = try #require(client.helperPID)
        #expect(second != first)
    }

    @Test("KX20: after shutdown no request succeeds and the helper is gone")
    func shutdownEnds() async throws {
        let client = missingModelClient()
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let pid = try #require(client.helperPID)
        client.shutdown()
        #expect(await call(client, "su3") == .failure(.closed))
        // Reaped within a second.
        var gone = false
        for _ in 0 ..< 100 where !gone {
            gone = kill(pid, 0) != 0
            if !gone { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        #expect(gone)
    }

    @Test("KX13: with the model folder installed, the helper turns u b06d83y94 into 依然卡在 (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()).isEmpty))
    func realModel() async throws {
        let client = Key2TextHelperClient(configuration: .init(executableURL: helperURL,
                                                               modelDirectory: Key2TextModelFiles.defaultDirectory()))
        defer { client.shutdown() }
        guard case let .success(answer) = await call(client, "u b06d83y94") else {
            Issue.record("conversion failed")
            return
        }
        #expect(answer.text == "依然卡在")
    }

    @Test("KX34: the helper answers a valid frame and stays alive, then exits non-zero when it receives a bad frame", .timeLimit(.minutes(1)))
    func badFrameEndsHelper() async throws {
        let inPipe = Pipe()
        let outPipe = Pipe()
        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = ["/nonexistent"]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? inPipe.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }
        let valid = try Key2TextFrame.encodeConvert(id: 1, keys: "su3")
        try inPipe.fileHandleForWriting.write(contentsOf: valid)
        var reply: [UInt8] = []
        while reply.count < Key2TextFrame.headerSize + 1 {
            guard let chunk = try outPipe.fileHandleForReading.read(upToCount: Key2TextFrame.headerSize + 1 - reply.count),
                  !chunk.isEmpty else { break }
            reply.append(contentsOf: chunk)
        }
        #expect(reply.count == Key2TextFrame.headerSize + 1)
        let header = try Key2TextFrame.decodeHeader(Array(reply.prefix(Key2TextFrame.headerSize)))
        #expect(try Key2TextFrame.decodeResponse(header, Array(reply.dropFirst(Key2TextFrame.headerSize))) == .error(.missingModelFiles))
        #expect(proc.isRunning)
        try inPipe.fileHandleForWriting.write(contentsOf: [UInt8](repeating: 0, count: 16))
        for _ in 0 ..< 500 where proc.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!proc.isRunning)
        #expect(proc.terminationStatus == 5) // VoiceHelperRuntime.ExitCode.protocolError
    }
}

@Test("KX26: install-ime.sh builds taipo-key2text-helper, copies it to Contents/Helpers/TaipoKey2TextHelper, signs it before the bundle and checks its signature before installing")
func installScriptBundlesKey2TextHelper() throws {
    let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/install-ime.sh"), encoding: .utf8)
    func at(_ needle: String) throws -> String.Index { try #require(script.range(of: needle), "\(needle)").lowerBound }
    let build = try at("swift build -c release --product taipo-key2text-helper")
    let copy = try at(#"cp "$KEY2TEXT_HELPER_BIN" "$KEY2TEXT_HELPER""#)
    let sign = try at(#"codesign --force --sign - "$KEY2TEXT_HELPER""#)
    let signBundle = try at(#"codesign --force --deep --sign - "$app""#)
    let check = try at(#"scripts/check-helper-signature.sh "$KEY2TEXT_HELPER""#)
    let buildExit = try at(#"[[ "${1:-}" == "--build" ]] && exit 0"#)
    let installed = try at(#"cp -R "$APP" "$DEST""#)
    #expect(script.contains(#"KEY2TEXT_HELPER="$APP/Contents/Helpers/TaipoKey2TextHelper""#))
    #expect(build < copy && copy < sign && sign < signBundle && signBundle < check && check < buildExit && buildExit < installed)
    #expect(Key2TextSettings.bundledExecutableURL(appBundle: URL(fileURLWithPath: "/A.app")).path
        == "/A.app/Contents/Helpers/TaipoKey2TextHelper")
}

@Test("KX27: the IME registers the Key2Text switch observer and its first refresh at top level, and a pause asks shouldConvert before the decision rerank")
func imeWiring() throws {
    let main = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    // Brace depth 0: not nested inside another observer's closure (the Stage 1 wiring bug had the
    // lines at column 0 but inside the DecisionSettings closure).
    #expect(try topLevel(main, "DistributedNotificationCenter.default().addObserver(forName: Key2TextSettings.changed"))
    #expect(try topLevel(main, "\nMainActor.assumeIsolated { Key2TextState.refresh() }\n"))
    // Positive controls: the decision refresh exists both nested (in its observer) and at top level.
    #expect(try topLevel(main, "MainActor.assumeIsolated { DecisionState.refresh() }\n// Spec 043"))
    #expect(try !topLevel(main, "    MainActor.assumeIsolated { DecisionState.refresh() }\n}"))
    let policy = try #require(main.range(of: "guard Key2TextPolicy.shouldConvert(session) else { return }"))
    let insert = try #require(main.range(of: "session.insertGenerated(answer.text, ifBuffer: buffer)"))
    let rerank = try #require(main.range(of: "guard let coordinator = DecisionState.coordinator else { return }"))
    #expect(policy.lowerBound < insert.lowerBound && insert.lowerBound < rerank.lowerBound)
    // Behavior 11: the Key2Text branch returns before the decision rerank.
    let branch = main[insert.lowerBound ..< rerank.lowerBound]
    #expect(branch.contains("\n                    return\n                }\n                DecisionState.refresh()"))
    // Behavior 8: turning the switch off ends the helper.
    let state = try #require(main.range(of: "enum Key2TextState {"))
    let stateEnd = try #require(main.range(of: "/// Spec 012: the microphone", range: state.upperBound ..< main.endIndex))
    #expect(main[state.upperBound ..< stateEnd.lowerBound].contains("current.shutdown()"))
}

/// True when the first occurrence of `needle` in `source` sits at brace depth 0. Braces in `//`
/// comments and in string literals are ignored, including `"""` multi-line strings (no raw strings around the needles).
private func topLevel(_ source: String, _ needle: String) throws -> Bool {
    let range = try #require(source.range(of: needle), "\(needle)")
    var depth = 0
    var inMultiline = false
    for whole in source[..<range.lowerBound].split(separator: "\n", omittingEmptySubsequences: false) {
        // A `"""` line opens or closes a multi-line string; only the code before it counts.
        let marker = whole.range(of: "\"\"\"")
        if inMultiline {
            if marker != nil { inMultiline = false }
            continue
        }
        let line = marker.map { whole[..<$0.lowerBound] } ?? whole[...]
        if marker != nil { inMultiline = true }
        var inString = false
        var escaped = false
        var previous: Character = " "
        for c in line {
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            if c == "/", previous == "/" { break }
            switch c {
            case "\"": inString = true
            case "{": depth += 1
            case "}": depth -= 1
            default: break
            }
            previous = c
        }
    }
    return depth == 0
}

// MARK: - Failure modes with scripted helpers (no model)

/// An executable shell script in a fresh folder, used in place of the helper.
private func scriptHelper(_ body: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-script-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("helper.sh")
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

private func scriptClient(_ body: String, firstTimeout: TimeInterval) throws -> Key2TextHelperClient {
    var configuration = Key2TextHelperClient.Configuration(executableURL: try scriptHelper(body),
                                                           modelDirectory: URL(fileURLWithPath: "/nonexistent"))
    configuration.firstTimeout = firstTimeout
    return Key2TextHelperClient(configuration: configuration)
}

@Suite(.serialized) struct Key2TextFailureTests {
    @Test("KX28: a helper that never answers times out, is ended, and the restart gate then holds")
    func timeout() async throws {
        // The fake helper outlives the bound below by a wide margin: a loaded CI runner took 27 s to
        // report a 0.5 s timeout, so the bound only proves the client did not wait for the helper to exit.
        let client = try scriptClient("exec sleep 600", firstTimeout: 0.5)
        defer { client.shutdown() }
        let started = Date()
        guard case let .failure(.helperFailed(reason)) = await call(client, "su3") else {
            Issue.record("expected helperFailed")
            return
        }
        #expect(reason.contains("timeout"))
        #expect(Date().timeIntervalSince(started) < 120)
        #expect(client.helperPID == nil)
        #expect(await call(client, "su3") == .failure(.restartGate))
    }

    @Test("KX29: with one request in flight, a newer waiting request replaces the older one (superseded), and the newest still runs", .timeLimit(.minutes(1)))
    func superseded() throws {
        let client = try scriptClient("exec sleep 600", firstTimeout: 1)
        defer { client.shutdown() }
        let results = Results()
        let group = DispatchGroup()
        for keys in ["a", "b", "c"] {
            group.enter()
            client.convert(keys) { results.set(keys, $0); group.leave() }
        }
        // A bounded wait: a dropped completion must fail the test, not hang the run.
        let finished = group.wait(timeout: .now() + 120) == .success
        #expect(finished)
        #expect(results.get("b") == .failure(.superseded))
        guard case .failure(.helperFailed) = results.get("a") else { Issue.record("a: \(String(describing: results.get("a")))"); return }
        // c ran after a failed: the gate answers it without starting a helper.
        #expect(results.get("c") == .failure(.restartGate))
    }

    @Test("KX31: a response for another request id ends the helper as a protocol error")
    func wrongID() async throws {
        // A valid text frame (magic TK2T, version 1, type 0x81, 8-byte payload) for request 99.
        let frame = #"printf 'TK2T\001\201\000\000c\000\000\000\010\000\000\000\000\000\000\000\000\000\000\000'"#
        let client = try scriptClient(frame + "\nexec sleep 600", firstTimeout: 120)
        defer { client.shutdown() }
        guard case .failure(.helperFailed) = await call(client, "su3") else { Issue.record("expected helperFailed"); return }
        #expect(client.helperPID == nil)
    }

    @Test("KX36: shutdown while a request is in flight completes it with closed and ends the helper", .timeLimit(.minutes(1)))
    func shutdownInFlight() async throws {
        let client = try scriptClient("exec sleep 600", firstTimeout: 600)
        async let result = call(client, "su3")
        var pid: pid_t?
        for _ in 0 ..< 200 where pid == nil {
            pid = client.helperPID
            if pid == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        let running = try #require(pid)
        let started = Date()
        client.shutdown()
        #expect(await result == .failure(.closed))
        #expect(Date().timeIntervalSince(started) < 120)
        #expect(kill(running, 0) != 0)
    }

    @Test("KX37: keys over the 1,024-byte frame limit are refused before sending; the helper keeps running and no gate closes")
    func oversizedKeys() async throws {
        let client = missingModelClient()
        defer { client.shutdown() }
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let pid = try #require(client.helperPID)
        #expect(await call(client, String(repeating: "a", count: 1_025)) == .failure(.model(.tooManyKeys)))
        #expect(client.helperPID == pid)
        // Positive control at the limit: 1,024 bytes are sent and the helper answers.
        #expect(await call(client, String(repeating: "a", count: 1_024)) == .failure(.model(.missingModelFiles)))
        #expect(client.helperPID == pid)
    }

    @Test("KX35: missing lists the absent model files in order; a full folder lists none")
    func missingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(Key2TextModelFiles.missing(in: dir) == Key2TextModelFiles.all)
        try Data().write(to: dir.appendingPathComponent("coreml_config.json"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("KeyEncoder.mlmodelc"), withIntermediateDirectories: true)
        #expect(Key2TextModelFiles.missing(in: dir) == ["SharedDecoderStep.mlmodelc", "key_tokenizer.json", "output_tokenizer.json"])
        for name in Key2TextModelFiles.missing(in: dir) { try Data().write(to: dir.appendingPathComponent(name)) }
        #expect(Key2TextModelFiles.missing(in: dir).isEmpty)
        #expect(Key2TextModelFiles.defaultDirectory(home: URL(fileURLWithPath: "/tmp/home")).path
            == "/tmp/home/Library/Application Support/Taipo/models/key2text-int4")
    }

    @Test("KX32: with the real model, an unsupported key and 159 keys are answered with error codes and the helper keeps running (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()).isEmpty))
    func modelErrors() async throws {
        let client = Key2TextHelperClient(configuration: .init(executableURL: helperURL,
                                                               modelDirectory: Key2TextModelFiles.defaultDirectory()))
        defer { client.shutdown() }
        #expect(await call(client, "su\u{7F}3") == .failure(.model(.unsupportedKey)))
        let pid = try #require(client.helperPID)
        #expect(await call(client, String(repeating: "a", count: 159)) == .failure(.model(.tooManyKeys)))
        guard case .success = await call(client, String(repeating: "a", count: 158)) else { Issue.record("158 keys failed"); return }
        #expect(client.helperPID == pid)
    }
}

private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Result<Key2TextResult, Key2TextClientError>] = [:]
    func set(_ key: String, _ value: Result<Key2TextResult, Key2TextClientError>) { lock.withLock { values[key] = value } }
    func get(_ key: String) -> Result<Key2TextResult, Key2TextClientError>? { lock.withLock { values[key] } }
}
