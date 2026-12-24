import Darwin
import Foundation
import Testing
import TaipoCore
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

    @Test("KB19: Beam=1 greedy decoding polls shouldCancel per step and throws .cancelled mid-decode")
    func greedyCooperativeCancel() throws {
        // No <eos>: without cancellation this would run all 96 steps.
        let script = Script([], cacheLen: 96)
        let converter = Key2TextConverter(network: script, tokenizer: tokenizer, decoder: ByteLevelDecoder(tokens: byteTokens))

        // Flips to true once 3 decoder steps have run: exactly 3 steps are fed, then .cancelled.
        #expect(throws: Key2TextError.cancelled) {
            try converter.decodeIDs("su3", shouldCancel: { script.fed.count >= 3 })
        }
        #expect(script.fed.map(\.position) == [0, 1, 2])

        // Already cancelled: aborts before the encoder pass, so zero decoder steps run.
        script.fed.removeAll()
        #expect(throws: Key2TextError.cancelled) {
            try converter.decodeIDs("su3", shouldCancel: { true })
        }
        #expect(script.fed.isEmpty)

        // convertTopK(beamSize: 1) and decodeBeamIDs(beamSize: 1) forward shouldCancel.
        script.fed.removeAll()
        #expect(throws: Key2TextError.cancelled) {
            try converter.convertTopK("su3", options: Key2TextBeamOptions(beamSize: 1), shouldCancel: { script.fed.count >= 5 })
        }
        #expect(script.fed.count == 5)
        script.fed.removeAll()
        #expect(throws: Key2TextError.cancelled) {
            try converter.decodeBeamIDs("su3", options: Key2TextBeamOptions(beamSize: 1), shouldCancel: { script.fed.count >= 2 })
        }
        #expect(script.fed.count == 2)

        // Default shouldCancel keeps the old behavior: the full cache_len decode runs.
        script.fed.removeAll()
        #expect(try converter.decodeIDs("su3").count == 96)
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

    @Test("KX7: convert, candidates and error frames round-trip")
    func frames() throws {
        let request = try Key2TextFrame.encodeConvert(id: 7, keys: "u b06d83y94")
        let header = try Key2TextFrame.decodeHeader(Array(request.prefix(16)))
        #expect(header == .init(type: .convert, requestID: 7, length: 12))
        #expect(try Key2TextFrame.decodeConvert(Array(request.dropFirst(16))) == .init(keys: "u b06d83y94", maxCandidates: 1))
        for response: Key2TextFrame.Response in [
            .candidates([.init(text: "依然卡在", score: -0.25)], inferenceMs: 12.5),
            .candidates([], inferenceMs: 0),
            .error(.missingModelFiles),
            .error(.inferenceFailed),
        ] {
            let bytes = try Key2TextFrame.encodeResponse(id: 9, response)
            let h = try Key2TextFrame.decodeHeader(Array(bytes.prefix(16)))
            #expect(h.requestID == 9)
            #expect(try Key2TextFrame.decodeResponse(h, Array(bytes.dropFirst(16))) == response)
        }
    }

    @Test("KX16: bad magic, version, type or length throw; an oversized convert throws before writing")
    func frameErrors() throws {
        let good = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 4))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(good) }
        var magic = good; magic[0] = 0
        #expect(throws: Key2TextFrame.ProtocolError.badMagic) { try Key2TextFrame.decodeHeader(magic) }
        var version = good; version[4] = 1
        #expect(throws: Key2TextFrame.ProtocolError.badVersion(1)) { try Key2TextFrame.decodeHeader(version) }
        var type = good; type[5] = 0x7F
        #expect(throws: Key2TextFrame.ProtocolError.unknownType(0x7F)) { try Key2TextFrame.decodeHeader(type) }
        let long = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 1_026))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(1_026)) { try Key2TextFrame.decodeHeader(long) }
        let edge = Key2TextFrame.encodeHeader(.init(type: .convert, requestID: 1, length: 1_025))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(edge) }
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(1_025)) {
            try Key2TextFrame.encodeConvert(id: 1, keys: String(repeating: "a", count: 1_025))
        }
        #expect(throws: Key2TextFrame.ProtocolError.invalidUTF8) { try Key2TextFrame.decodeConvert([1, 0xFF, 0xFE]) }
    }

    @Test("KX33: response frame limits reject oversized candidates payloads and non-1-byte error payloads; 4096-byte payload and 1-byte error pass")
    func responseFrameLimits() throws {
        let candEdge = Key2TextFrame.encodeHeader(.init(type: .candidates, requestID: 1, length: 4_096))
        #expect(throws: Never.self) { try Key2TextFrame.decodeHeader(candEdge) }
        let candOver = Key2TextFrame.encodeHeader(.init(type: .candidates, requestID: 1, length: 4_097))
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(4_097)) { try Key2TextFrame.decodeHeader(candOver) }
        // Exact 4,096 B payload = 10 B prefix + 6 B entry overhead + 4,080 B text.
        #expect(throws: Never.self) {
            try Key2TextFrame.encodeResponse(id: 1, .candidates([.init(text: String(repeating: "a", count: 4_080), score: 0)], inferenceMs: 1))
        }
        #expect(throws: Key2TextFrame.ProtocolError.payloadTooLarge(4_097)) {
            try Key2TextFrame.encodeResponse(id: 1, .candidates([.init(text: String(repeating: "a", count: 4_081), score: 0)], inferenceMs: 1))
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
    @Test("KX47: the macOS client starts the helper with --domain mac after the model folder; a bad --domain answers loadFailed")
    func domainArgument() async throws {
        let dir = URL(fileURLWithPath: "/tmp/k2t-model", isDirectory: true)
        let configuration = Key2TextHelperClient.Configuration(executableURL: helperURL, modelDirectory: dir)
        #expect(configuration.domainPrefix == .mac)
        #expect(configuration.helperArguments == [dir.path, "--domain", "mac"])
        var none = configuration
        none.domainPrefix = .none
        #expect(none.helperArguments == [dir.path, "--domain", "none"])

        // The script helper records its argv, so this checks what the client really spawns.
        let argvFile = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-argv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: argvFile) }
        let script = try scriptHelper("printf '%s\\n' \"$@\" > '\(argvFile.path)'; exec sleep 600")
        var recording = Key2TextHelperClient.Configuration(executableURL: script, modelDirectory: dir)
        recording.firstTimeout = 120
        let recorder = Key2TextHelperClient(configuration: recording)
        defer { recorder.shutdown() }
        recorder.convert("su3") { _ in }
        // A loaded runner can take seconds to start the script; wait for its complete argv line set.
        let expected = "\(dir.path)\n--domain\nmac\n"
        var recorded = ""
        let deadline = Date().addingTimeInterval(120)
        while recorded != expected && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            recorded = (try? String(contentsOf: argvFile, encoding: .utf8)) ?? ""
        }
        #expect(recorded == expected)

        // The real helper rejects an unknown domain on every request and keeps running.
        var bad = Key2TextHelperClient.Configuration(executableURL: helperURL, modelDirectory: dir)
        bad.firstTimeout = 120
        bad.domainPrefix = .none
        let badArgs = try scriptHelper("exec '\(helperURL.path)' \"$1\" --domain bogus")
        bad.executableURL = badArgs
        let client = Key2TextHelperClient(configuration: bad)
        defer { client.shutdown() }
        #expect(await call(client, "su3") == .failure(.model(.loadFailed)))
        #expect(await call(client, "cl3") == .failure(.model(.loadFailed)))
    }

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

    #if os(macOS)
    @Test func modelSwitchStartsHelperBeforeFirstRequest() async throws {
        let client = missingModelClient()
        defer { client.shutdown() }
        #expect(await call(client, "su3") == .failure(.model(.missingModelFiles)))
        let oldPID = try #require(client.helperPID)
        client.shutdown()

        let replacement = missingModelClient()
        defer { replacement.shutdown() }
        replacement.start()
        for _ in 0 ..< 100 {
            if replacement.helperPID != nil, kill(oldPID, 0) != 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let newPID = try #require(replacement.helperPID)
        #expect(newPID != oldPID)
        #expect(kill(oldPID, 0) != 0)
        #expect(await call(replacement, "su3") == .failure(.model(.missingModelFiles)))
        #expect(replacement.helperPID == newPID)
    }
    #endif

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

@Test("KX27: the IME registers the Key2Text switch observer and its first refresh at top level, wires whole-sentence mode and 200 ms commit-wait on Enter/punctuation, and links no Decision model")
func imeWiring() throws {
    let main = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    // Brace depth 0: not nested inside another observer's closure.
    #expect(try topLevel(main, "DistributedNotificationCenter.default().addObserver(forName: Key2TextSettings.changed"))
    #expect(try topLevel(main, "\nMainActor.assumeIsolated { Key2TextState.refresh() }\n"))
    // Positive controls: VoiceState.refresh exists both nested (in its observer) and at top level.
    #expect(try topLevel(main, "\nMainActor.assumeIsolated { VoiceState.refresh() }\n"))
    #expect(try !topLevel(main, "    MainActor.assumeIsolated { VoiceState.refresh() }\n}"))
    // OD11: Decision model is completely removed from IME and Settings App.
    #expect(!main.contains("import TaipoDecision"))
    #expect(!main.contains("DecisionState"))
    let settings = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
    #expect(!settings.contains("import TaipoDecision"))
    #expect(!settings.contains("ClefMini"))
    // Whole-sentence session wiring and 200 ms commit-wait delegated to Key2TextPolicy.finishBeforeCommit.
    #expect(main.contains("wholeSentenceKey2Text: { MainActor.assumeIsolated { Key2TextState.client != nil } }"))
    let commitWaitCall = try #require(main.range(of: "finishKey2TextBeforeCommitIfNeeded(for: key)"))
    let routerHandle = try #require(main.range(of: "let response = router.handle(key)"))
    #expect(commitWaitCall.lowerBound < routerHandle.lowerBound)
    let commitWaitFn = try #require(main.range(of: "private func finishKey2TextBeforeCommitIfNeeded(for key: Key)"))
    let commitWaitBody = main[commitWaitFn.lowerBound ..< main.index(commitWaitFn.lowerBound, offsetBy: min(1200, main.distance(from: commitWaitFn.lowerBound, to: main.endIndex)))]
    #expect(commitWaitBody.contains("Key2TextPolicy.finishBeforeCommit("))
    #expect(commitWaitBody.contains("cancelPause: { pauseWork?.cancel() }"))
    #expect(commitWaitBody.contains("helper.convertSync($0, timeout: $1)"))
    #expect(Key2TextPolicy.commitWaitTimeout == 0.2)
    let noResend = try #require(main.range(of: "guard !session.hasGeneratedForCurrentBuffer else { return }"))
    let policy = try #require(main.range(of: "guard Key2TextPolicy.shouldConvert(session) else { return }"))
    let insert = try #require(main.range(of: "session.insertGenerated(answer.candidateTexts, ifBuffer: buffer)",
                                         range: policy.upperBound ..< main.endIndex))
    #expect(noResend.lowerBound < policy.lowerBound && policy.lowerBound < insert.lowerBound)
    // Behavior 8: turning the switch off ends the helper.
    let state = try #require(main.range(of: "enum Key2TextState {"))
    let stateEnd = try #require(main.range(of: "/// Spec 012: the microphone", range: state.upperBound ..< main.endIndex))
    #expect(main[state.upperBound ..< stateEnd.lowerBound].contains("current.shutdown()"))

    // Behavioral tests of Key2TextPolicy.finishBeforeCommit (FK3 exception):
    let lexicon = try Lexicon.bundled()
    func makeWholeSession(_ keys: [Key]) throws -> CompositionSession {
        let decoder = try TaipoCore.Decoder(lexicon: lexicon, userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-kx27-\(UUID().uuidString)/user.json"))
        let s = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                   wholeSentenceKey2Text: { true })
        for k in keys { _ = s.handle(k) }
        return s
    }
    var called = 0
    var cancelled = 0
    // 1. Regular typing keys never wait (FK3).
    let typing = try makeWholeSession([.char("s"), .char("u"), .char("3")])
    for key in [Key.char("a"), .space, .backspace, .left, .right, .up, .down, .escape, .other] {
        let out = Key2TextPolicy.finishBeforeCommit(for: key, session: typing, cancelPause: { cancelled += 1 }) { _, _ in
            called += 1
            return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
        }
        #expect(out == .skipped)
    }
    #expect(called == 0 && cancelled == 0)

    // 2. Empty buffer, English mode, already-generated buffer, or selecting never wait.
    let empty = try makeWholeSession([])
    #expect(Key2TextPolicy.finishBeforeCommit(for: .enter, session: empty, cancelPause: { cancelled += 1 }) { _, _ in
        called += 1; return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
    } == .skipped)
    #expect(Key2TextPolicy.finishBeforeCommit(for: .punctuation(","), session: empty, cancelPause: { cancelled += 1 }) { _, _ in
        called += 1; return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
    } == .skipped)
    let engMode = try makeWholeSession([.char("s"), .char("u"), .char("3")])
    _ = engMode.toggleEnglishMode()
    #expect(Key2TextPolicy.finishBeforeCommit(for: .enter, session: engMode, cancelPause: { cancelled += 1 }) { _, _ in
        called += 1; return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
    } == .skipped)
    let already = try makeWholeSession([.char("s"), .char("u"), .char("3")])
    #expect(already.insertGenerated("模型既有", ifBuffer: already.buffer))
    #expect(Key2TextPolicy.finishBeforeCommit(for: .enter, session: already, cancelPause: { cancelled += 1 }) { _, _ in
        called += 1; return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
    } == .skipped)
    let selecting = try makeWholeSession([.char("s"), .char("u"), .char("3"), .down])
    #expect(Key2TextPolicy.finishBeforeCommit(for: .enter, session: selecting, cancelPause: { cancelled += 1 }) { _, _ in
        called += 1; return .success(.init(text: "X", helperMs: 1, roundTripMs: 1))
    } == .skipped)
    #expect(called == 0 && cancelled == 0)

    // 3. Enter waits up to 200 ms, cancels pause, inserts model text, and commit sends model text.
    let enterSession = try makeWholeSession([.char("u"), .space, .char("b"), .char("0"), .char("6")])
    var seenTimeout: TimeInterval = 0
    let answer = Key2TextResult(text: "模型整句", helperMs: 12, roundTripMs: 15)
    let enterOut = Key2TextPolicy.finishBeforeCommit(for: .enter, session: enterSession, cancelPause: { cancelled += 1 }) { buf, timeout in
        called += 1
        seenTimeout = timeout
        #expect(buf == "u b06")
        return .success(answer)
    }
    #expect(enterOut == .inserted(answer))
    #expect(called == 1 && cancelled == 1 && seenTimeout == 0.2)
    #expect(enterSession.handle(.enter).commit == "模型整句")

    // 4. Punctuation inserts model text and commits model text + full-width punctuation (Shift+, is "<").
    let punctSession = try makeWholeSession([.char("s"), .char("u"), .char("3")])
    let punctOut = Key2TextPolicy.finishBeforeCommit(for: .punctuation("<"), session: punctSession, cancelPause: { cancelled += 1 }) { _, _ in
        .success(.init(text: "模型子句", helperMs: 10, roundTripMs: 12))
    }
    #expect(punctOut == .inserted(.init(text: "模型子句", helperMs: 10, roundTripMs: 12)))
    #expect(punctSession.handle(.punctuation("<")).commit == "模型子句，")

    // 5. Display timeout returns .failed(.displayTimeout) and fails open with existing preview text.
    let timeoutSession = try makeWholeSession([.char("s"), .char("u"), .char("3")])
    let preview = timeoutSession.markedText
    let timeoutOut = Key2TextPolicy.finishBeforeCommit(for: .enter, session: timeoutSession, cancelPause: {}) { _, _ in
        .failure(.displayTimeout)
    }
    #expect(timeoutOut == .failed(.displayTimeout))
    #expect(timeoutSession.handle(.enter).commit == preview)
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
        // A valid v2 candidates frame (magic TK2T, version 2, type 0x81, 10-byte empty-list payload) for request 99.
        let frame = #"printf 'TK2T\002\201\000\000c\000\000\000\012\000\000\000\000\000\000\000\000\000\000\000\000\000'"#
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

    /// Writes a complete (empty-file) model folder at `dir`.
    private func fillModel(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in Key2TextModelFiles.all { try Data().write(to: dir.appendingPathComponent(name)) }
    }

    @Test("MB1: resolveDirectory prefers a complete user folder, then the bundled copy, else the user folder")
    func resolveDirectoryOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-resolve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let app = root.appendingPathComponent("Taipo.app")
        let user = Key2TextModelFiles.defaultDirectory(home: home)
        let bundled = Key2TextModelFiles.bundledDirectory(appBundle: app)
        #expect(bundled.path == app.path + "/Contents/Resources/models/key2text-int4")
        // (c) neither complete: the user folder, so the missing-file message names it.
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundle: app) == user)
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundle: nil) == user)
        // (b) only the bundled copy is complete.
        try fillModel(bundled)
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundle: app) == bundled)
        // (b) an incomplete user folder does not hide the bundled copy.
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try Data().write(to: user.appendingPathComponent(Key2TextModelFiles.config))
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundle: app) == bundled)
        // (a) a complete user folder wins over the bundled copy.
        try fillModel(user)
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundle: app) == user)
    }

    @Test("MB1: resolveDirectory tries app bundles in order and skips incomplete ones")
    func resolveDirectoryBundleOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-resolve2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let installed = root.appendingPathComponent("Input Methods/Taipo.app")
        let embedded = root.appendingPathComponent("Taipo.app/Contents/Resources/TaipoIME.app")
        try fillModel(Key2TextModelFiles.bundledDirectory(appBundle: embedded))
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundles: [installed, embedded])
            == Key2TextModelFiles.bundledDirectory(appBundle: embedded))
        try fillModel(Key2TextModelFiles.bundledDirectory(appBundle: installed))
        #expect(Key2TextModelFiles.resolveDirectory(home: home, appBundles: [installed, embedded])
            == Key2TextModelFiles.bundledDirectory(appBundle: installed))
    }

    @Test("KX42: convertSync returns the helper's response within timeout and coalesces with an identical in-flight request", .timeLimit(.minutes(1)))
    func convertSyncAndCoalesce() throws {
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
            body = f"reply-{count}:{keys}".encode("utf-8")
            entry = struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1)
            resp_payload = struct.pack("<dH", 1.0, 1) + entry
            out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try scriptClient(script, firstTimeout: 10)
        defer { client.shutdown() }
        // 1. Coalesce onto an identical in-flight request; extra waiter must fire exactly once.
        let asyncGroup = DispatchGroup()
        let results = Results()
        let extraCalls = Counter()
        asyncGroup.enter()
        client.convert("same-keys") {
            results.set("async", $0)
            asyncGroup.leave()
        }
        let extraGroup = DispatchGroup()
        extraGroup.enter()
        client.convert("same-keys") {
            let n = extraCalls.increment()
            results.set("extra-\(n)", $0)
            if n == 1 { extraGroup.leave() }
        }
        let syncResult = client.convertSync("same-keys", timeout: 5)
        #expect(asyncGroup.wait(timeout: .now() + 10) == .success)
        #expect(extraGroup.wait(timeout: .now() + 10) == .success)
        guard case let .success(syncAnswer) = syncResult,
              case let .success(asyncAnswer) = results.get("async") else {
            Issue.record("sync=\(syncResult) async=\(String(describing: results.get("async")))")
            return
        }
        #expect(syncAnswer.text == "reply-1:same-keys")
        #expect(asyncAnswer.text == "reply-1:same-keys")

        // 2. Subsequent request does NOT re-invoke cleared inFlightExtras (extraCalls stays 1).
        guard case let .success(nextAnswer) = client.convertSync("next-keys", timeout: 5) else {
            Issue.record("next-keys failed")
            return
        }
        #expect(nextAnswer.text == "reply-2:next-keys")
        #expect(extraCalls.value == 1)

        // 3. When pending != nil ("a" in flight, "b" queued), another "a" supersedes "b" and runs
        //    as a fresh request rather than coalescing onto the older in-flight "a".
        let orderGroup = DispatchGroup()
        let orderResults = Results()
        for label in ["a1", "b", "a2"] { orderGroup.enter(); _ = label }
        client.convert("a") { orderResults.set("a1", $0); orderGroup.leave() }
        client.convert("b") { orderResults.set("b", $0); orderGroup.leave() }
        client.convert("a") { orderResults.set("a2", $0); orderGroup.leave() }
        #expect(orderGroup.wait(timeout: .now() + 10) == .success)
        #expect(orderResults.get("b") == .failure(.superseded))
        guard case let .success(a1) = orderResults.get("a1"),
              case let .success(a2) = orderResults.get("a2") else {
            Issue.record("a1=\(String(describing: orderResults.get("a1"))) a2=\(String(describing: orderResults.get("a2")))")
            return
        }
        #expect(a1.text == "reply-3:a")
        #expect(a2.text == "reply-4:a")

        // 4. Queued `next` becomes `inFlightKeys` when promoted, so a waiter arriving while `next`
        //    runs coalesces onto it without starting an extra helper call.
        let promotedGroup = DispatchGroup()
        let promotedResults = Results()
        promotedGroup.enter()
        client.convert("lead") { promotedResults.set("lead", $0); promotedGroup.leave() }
        let queuedDone = DispatchGroup()
        queuedDone.enter()
        client.convert("follow") { promotedResults.set("follow", $0); queuedDone.leave() }
        #expect(promotedGroup.wait(timeout: .now() + 10) == .success)
        // "lead" just finished and "follow" is now in flight; convertSync("follow") coalesces.
        let followSync = client.convertSync("follow", timeout: 5)
        #expect(queuedDone.wait(timeout: .now() + 10) == .success)
        guard case let .success(f1) = promotedResults.get("follow"),
              case let .success(f2) = followSync else {
            Issue.record("follow failed")
            return
        }
        #expect(f1.text == "reply-6:follow")
        #expect(f2.text == "reply-6:follow")
    }

    @Test("KX45: convertSync display timeout fails open without killing the helper or closing the restart gate", .timeLimit(.minutes(1)))
    func convertSyncDisplayTimeoutKeepsHelperAlive() throws {
        let script = """
        exec /usr/bin/python3 -u -c '
        import sys, struct, time
        while True:
            hdr = sys.stdin.buffer.read(16)
            if len(hdr) < 16:
                break
            magic, ver, ftype, res, req_id, length = struct.unpack("<4sBBHII", hdr)
            payload = sys.stdin.buffer.read(length)
            keys = payload[1:].decode("utf-8")
            if keys == "slow":
                time.sleep(0.45)
            body = f"ok:{keys}".encode("utf-8")
            entry = struct.pack("<H", len(body)) + body + struct.pack("<f", -0.1)
            resp_payload = struct.pack("<dH", 1.0, 1) + entry
            out = struct.pack("<4sBBHII", b"TK2T", 2, 0x81, 0, req_id, len(resp_payload)) + resp_payload
            sys.stdout.buffer.write(out)
            sys.stdout.buffer.flush()
        '
        """
        let client = try scriptClient(script, firstTimeout: 10)
        defer { client.shutdown() }
        // Warm start so helper PID is established and subsequent timeout uses helper's normal timeout.
        guard case let .success(warm) = client.convertSync("warm", timeout: 5) else {
            Issue.record("warm failed")
            return
        }
        #expect(warm.text == "ok:warm")
        let pid = try #require(client.helperPID)

        let started = Date()
        let timedOut = client.convertSync("slow", timeout: 0.12)
        let elapsed = Date().timeIntervalSince(started)
        #expect(timedOut == .failure(.displayTimeout))
        #expect(elapsed < 0.4)
        // Helper must remain alive and healthy after display timeout; next request succeeds on same PID.
        guard case let .success(after) = client.convertSync("fast", timeout: 5) else {
            Issue.record("request after displayTimeout failed")
            return
        }
        #expect(after.text == "ok:fast")
        #expect(client.helperPID == pid)

        // shutdown() with a coalesced inFlightExtra completes BOTH primary and extra with .closed.
        let shutdownGroup = DispatchGroup()
        let shutdownResults = Results()
        shutdownGroup.enter()
        client.convert("slow") { shutdownResults.set("p", $0); shutdownGroup.leave() }
        shutdownGroup.enter()
        client.convert("slow") { shutdownResults.set("e", $0); shutdownGroup.leave() }
        client.shutdown()
        #expect(shutdownGroup.wait(timeout: .now() + 10) == .success)
        #expect(shutdownResults.get("p") == .failure(.closed))
        #expect(shutdownResults.get("e") == .failure(.closed))
        #expect(client.convertSync("after", timeout: 5) == .failure(.closed))
    }

    @Test("KX32: with the real model, an unsupported key and too many keys (158 with <mac>, 159 without) are answered with error codes and the helper keeps running (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()).isEmpty))
    func modelErrors() async throws {
        // 158 repeated "a" keys run max decode steps on a cold helper in debug builds; under heavy
        // parallel test load the default 2 s timeout can fire before decoding completes.
        var config = Key2TextHelperClient.Configuration(executableURL: helperURL,
                                                        modelDirectory: Key2TextModelFiles.defaultDirectory())
        config.timeout = 15
        let client = Key2TextHelperClient(configuration: config)
        defer { client.shutdown() }
        #expect(await call(client, "su\u{7F}3") == .failure(.model(.unsupportedKey)))
        let pid = try #require(client.helperPID)
        #expect(await call(client, String(repeating: "a", count: 159)) == .failure(.model(.tooManyKeys)))
        // The default --domain mac token takes one encoder slot on a v4.2 model (a tokenizer with a
        // `mac` id), so the limit is 157 keys there and 158 on older models.
        let tokenizer = try KeyTokenizer.load(Key2TextModelFiles.defaultDirectory().appendingPathComponent("key_tokenizer.json"))
        let limit = tokenizer.domainID(for: config.domainPrefix) == nil ? 158 : 157
        if limit == 157 {
            #expect(await call(client, String(repeating: "a", count: 158)) == .failure(.model(.tooManyKeys)))
        }
        let boundary = await call(client, String(repeating: "a", count: limit))
        guard case .success = boundary else { Issue.record("\(limit) keys failed: \(boundary)"); return }
        #expect(client.helperPID == pid)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult func increment() -> Int { lock.withLock { count += 1; return count } }
}

private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Result<Key2TextResult, Key2TextClientError>] = [:]
    func set(_ key: String, _ value: Result<Key2TextResult, Key2TextClientError>) { lock.withLock { values[key] = value } }
    func get(_ key: String) -> Result<Key2TextResult, Key2TextClientError>? { lock.withLock { values[key] } }
}
