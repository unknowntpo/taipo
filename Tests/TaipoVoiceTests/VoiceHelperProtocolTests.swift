import Darwin
import Foundation
import Testing
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 033: frame encoding and decoding (C6), deadline arithmetic (C12), and the static checks of
// C8 and C23. No process is started here; VoiceHelperProcessTests drives real processes.

struct VoiceHelperFrameCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let name: String
    let kind: String
    let count: Int?
    let text: String?
    let bytes: Int?
    /// QW8 `qwen-load` rows: the language; `text` is the model directory and `count` the cache limit.
    let language: String?
    let accepted: Bool
    var testDescription: String { "\(id) \(name)" }
}

private func frameCases() throws -> [VoiceHelperFrameCase] {
    let url = try #require(Bundle.module.url(forResource: "voice-helper-frame-cases", withExtension: "json",
                                             subdirectory: "Cases"))
    return try JSONDecoder().decode([VoiceHelperFrameCase].self, from: Data(contentsOf: url))
}

/// Deterministic, non-trivial sample values (every bit pattern position varies).
func syntheticSamples(_ count: Int) -> [Float] {
    (0 ..< count).map { Float(sin(Double($0) * 0.013)) * 0.5 + Float($0 % 7) * 1e-6 }
}

private func split(_ frame: [UInt8]) throws -> (VoiceHelperFrame.Header, [UInt8]) {
    let header = try VoiceHelperFrame.decodeHeader(Array(frame[0 ..< VoiceHelperFrame.headerSize]))
    return (header, Array(frame[VoiceHelperFrame.headerSize...]))
}

/// A text response frame built by hand, so a body over the limit can be expressed at all.
private func rawTextFrame(id: UInt32, body: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    func put<T: FixedWidthInteger>(_ v: T) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out += $0 } }
    put(VoiceHelperFrame.magic)
    out += [VoiceHelperFrame.version, VoiceHelperFrameType.text.rawValue, 0, 0]
    put(id)
    put(UInt32(8 + body.count))
    put((2.5).bitPattern)
    return out + body
}

@Test("C6: frame encode and decode round-trips samples and text at and across the caps (case file)",
      arguments: try frameCases().filter { $0.id == "C6" })
func c6FrameCases(_ row: VoiceHelperFrameCase) throws {
    switch row.kind {
    case "samples":
        let count = try #require(row.count)
        if row.accepted {
            let samples = syntheticSamples(count)
            let frame = try VoiceHelperFrame.encodeTranscribe(id: 42, samples: samples)
            #expect(frame.count == VoiceHelperFrame.headerSize + count * 4)
            let (header, payload) = try split(frame)
            #expect(header == .init(type: .transcribe, requestID: 42, length: UInt32(count * 4)))
            let decoded = try VoiceHelperFrame.decodeSamples(payload)
            #expect(decoded.count == count)
            #expect(VoiceHelperFrame.sampleBytes(decoded) == VoiceHelperFrame.sampleBytes(samples))
        } else {
            // Rejected from the count alone: nothing is built or written (C6 over-cap; the process
            // half is c6OverCapSamplesNeverReachHelper).
            #expect(throws: VoiceHelperProtocolError.tooManySamples(count)) {
                _ = try VoiceHelperFrame.encodeTranscribeHeader(id: 1, sampleCount: count)
            }
            // The helper side also rejects such a length in the header.
            var header = VoiceHelperFrame.encodeHeader(.init(type: .transcribe, requestID: 1, length: 0))
            let length = UInt32(count * 4).littleEndian
            withUnsafeBytes(of: length) { header.replaceSubrange(12 ..< 16, with: $0) }
            #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .transcribe, length: UInt32(count * 4))) {
                _ = try VoiceHelperFrame.decodeHeader(header)
            }
        }
    case "text":
        let text = try row.text ?? String(repeating: "a", count: #require(row.bytes))
        let frame = rawTextFrame(id: 7, body: Array(text.utf8))
        if row.accepted {
            let (header, payload) = try split(frame)
            #expect(try VoiceHelperFrame.decodeResponse(header, payload) == .text(text, inferenceMs: 2.5))
            #expect(try VoiceHelperFrame.encodeResponse(id: 7, .text(text, inferenceMs: 2.5)) == frame)
        } else {
            #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .text, length: UInt32(8 + text.utf8.count))) {
                _ = try VoiceHelperFrame.decodeHeader(Array(frame[0 ..< VoiceHelperFrame.headerSize]))
            }
            #expect(throws: VoiceHelperProtocolError.self) {
                _ = try VoiceHelperFrame.encodeResponse(id: 7, .text(text, inferenceMs: 0))
            }
        }
    default:
        Issue.record("unknown case kind \(row.kind)")
    }
}

/// Spec 034 Behavior 4: a v2 frame equals the v1 frame except for header byte 4 (the version).
private func differsOnlyInVersion(_ v1: [UInt8], _ v2: [UInt8]) -> Bool {
    guard v1.count == v2.count, v1.count >= VoiceHelperFrame.headerSize, v1[4] == 1, v2[4] == 2 else { return false }
    var a = v1, b = v2
    a[4] = 0; b[4] = 0
    return a == b
}

@Test("QW8: protocol version 2: load carries the model directory, Chinese and the cache limit and round-trips without a dylib path; transcribe, text and error equal version 1 except the version byte; the other version is a protocol error (case file)",
      arguments: try frameCases().filter { $0.id == "QW8" })
func qw8ProtocolVersion2(_ row: VoiceHelperFrameCase) throws {
    let v2 = VoiceHelperFrame.qwenVersion
    switch row.kind {
    case "qwen-load", "qwen-load-v1-reader":
        let directory = try #require(row.text), language = try #require(row.language), cache = try #require(row.count)
        let load = VoiceHelperFrame.QwenLoadRequest(modelDirectory: directory, language: language,
                                                    cacheLimitBytes: UInt64(cache))
        let frame = try VoiceHelperFrame.encodeQwenLoad(id: 1, load)
        #expect(frame[4] == v2)
        let headerBytes = Array(frame[0 ..< VoiceHelperFrame.headerSize])
        if row.accepted {
            let header = try VoiceHelperFrame.decodeHeader(headerBytes, version: v2)
            #expect(header.type == .load)
            let payload = Array(frame[VoiceHelperFrame.headerSize...])
            #expect(try VoiceHelperFrame.decodeQwenLoad(payload) == load)
            // No dylib path: the payload is exactly the cache limit, the directory, the language,
            // Stage 5 (QW41) audio-encoder byte, and Spec 045 (HW6) trailing context length + UTF-8.
            #expect(payload.count == 8 + 4 + load.modelDirectory.utf8.count + 4 + load.language.utf8.count + 1 + 4 + load.context.utf8.count)
            #expect(!String(decoding: payload, as: UTF8.self).contains(".dylib"))
        } else {
            #expect(throws: VoiceHelperProtocolError.badVersion(v2)) { _ = try VoiceHelperFrame.decodeHeader(headerBytes) }
        }
    case "v2-samples":
        let samples = syntheticSamples(try #require(row.count))
        let one = try VoiceHelperFrame.encodeTranscribe(id: 5, samples: samples)
        let two = try VoiceHelperFrame.encodeTranscribe(id: 5, samples: samples, version: v2)
        #expect(differsOnlyInVersion(one, two))
        let header = try VoiceHelperFrame.decodeHeader(Array(two[0 ..< VoiceHelperFrame.headerSize]), version: v2)
        #expect(header == .init(type: .transcribe, requestID: 5, length: UInt32(samples.count * 4)))
    case "v2-text":
        let text = try #require(row.text)
        let one = try VoiceHelperFrame.encodeResponse(id: 6, .text(text, inferenceMs: 3.5))
        let two = try VoiceHelperFrame.encodeResponse(id: 6, .text(text, inferenceMs: 3.5), version: v2)
        #expect(differsOnlyInVersion(one, two))
        let header = try VoiceHelperFrame.decodeHeader(Array(two[0 ..< VoiceHelperFrame.headerSize]), version: v2)
        #expect(try VoiceHelperFrame.decodeResponse(header, Array(two[VoiceHelperFrame.headerSize...])) == .text(text, inferenceMs: 3.5))
    case "v2-text-cross":
        let text = try #require(row.text)
        let one = try VoiceHelperFrame.encodeResponse(id: 6, .text(text, inferenceMs: 1))
        let two = try VoiceHelperFrame.encodeResponse(id: 6, .text(text, inferenceMs: 1), version: v2)
        #expect(throws: VoiceHelperProtocolError.badVersion(v2)) { _ = try VoiceHelperFrame.decodeHeader(Array(two[0 ..< 16])) }
        #expect(throws: VoiceHelperProtocolError.badVersion(1)) { _ = try VoiceHelperFrame.decodeHeader(Array(one[0 ..< 16]), version: v2) }
    case "v2-error":
        let raw = try #require(row.count)
        let code = try #require(VoiceHelperErrorCode(rawValue: UInt8(raw)))
        #expect(code == .gpuUnavailable)
        let one = try VoiceHelperFrame.encodeResponse(id: 8, .error(code))
        let two = try VoiceHelperFrame.encodeResponse(id: 8, .error(code), version: v2)
        #expect(differsOnlyInVersion(one, two))
        let header = try VoiceHelperFrame.decodeHeader(Array(two[0 ..< 16]), version: v2)
        #expect(try VoiceHelperFrame.decodeResponse(header, Array(two[16...])) == .error(.gpuUnavailable))
    default:
        Issue.record("unknown case kind \(row.kind)")
    }
}

@Test("C6: load, ready and error frames round-trip; magic, version, type, UTF-8 and error codes are validated")
func c6OtherFramesAndValidation() throws {
    let load = VoiceHelperFrame.LoadRequest(libraryPath: "/opt/lib/libsherpa.dylib", modelPath: "/m/模型.onnx",
                                            tokensPath: "/m/tokens.txt", language: "zh", numThreads: 4, useITN: true)
    let (lh, lp) = try split(try VoiceHelperFrame.encodeLoad(id: 1, load))
    #expect(lh.type == .load)
    #expect(try VoiceHelperFrame.decodeLoad(lp) == load)

    for response in [VoiceHelperFrame.Response.ready(loadMs: 512.25), .error(.missingRuntime), .error(.transcriptionFailed)] {
        let (h, p) = try split(try VoiceHelperFrame.encodeResponse(id: 9, response))
        #expect(h.requestID == 9)
        #expect(try VoiceHelperFrame.decodeResponse(h, p) == response)
    }

    let good = try VoiceHelperFrame.encodeResponse(id: 3, .text("ok", inferenceMs: 1))
    var badMagic = good; badMagic[0] ^= 0xFF
    #expect(throws: VoiceHelperProtocolError.badMagic) { _ = try VoiceHelperFrame.decodeHeader(Array(badMagic[0 ..< 16])) }
    var badVersion = good; badVersion[4] = 2
    #expect(throws: VoiceHelperProtocolError.badVersion(2)) { _ = try VoiceHelperFrame.decodeHeader(Array(badVersion[0 ..< 16])) }
    var badType = good; badType[5] = 0x55
    #expect(throws: VoiceHelperProtocolError.unknownType(0x55)) { _ = try VoiceHelperFrame.decodeHeader(Array(badType[0 ..< 16])) }

    let invalid = rawTextFrame(id: 3, body: Array("部分".utf8) + [0xFF])
    let (ih, ip) = try split(invalid)
    #expect(throws: VoiceHelperProtocolError.invalidUTF8) { _ = try VoiceHelperFrame.decodeResponse(ih, ip) }
    let unknownCode = VoiceHelperFrame.encodeHeader(.init(type: .error, requestID: 3, length: 1)) + [0x77]
    let (uh, up) = try split(unknownCode)
    #expect(throws: VoiceHelperProtocolError.unknownErrorCode(0x77)) { _ = try VoiceHelperFrame.decodeResponse(uh, up) }
    // A request type is never a valid response.
    let (rh, rp) = try split(try VoiceHelperFrame.encodeTranscribe(id: 3, samples: [1]))
    #expect(throws: VoiceHelperProtocolError.unexpectedType(.transcribe)) { _ = try VoiceHelperFrame.decodeResponse(rh, rp) }
}

@Test("C12: the request deadline has 1 ms left at T − 1 ms and is expired at T (injected clock)")
func c12DeadlineBoundary() {
    final class Clock: @unchecked Sendable { var ns: UInt64 = 5_000_000_000 }
    let clock = Clock()
    let deadline = VoiceHelperDeadline(seconds: 10, now: { clock.ns })
    #expect(deadline.remainingMs == 10_000)
    clock.ns += 10_000_000_000 - 1_000_000  // T − 1 ms
    #expect(!deadline.isExpired)
    #expect(deadline.remainingMs == 1)
    clock.ns += 1_000_000  // T
    #expect(deadline.isExpired)
    #expect(deadline.remainingMs == 0)
    #expect(VoiceHelperConfiguration.defaultTimeout == 10)
}

// MARK: - Static checks

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func swiftSources(_ relativeDir: String) throws -> [(String, String)] {
    let dir = repoRoot.appendingPathComponent(relativeDir)
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }.sorted()
    return try names.map { ("\(relativeDir)/\($0)", try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
}

/// The package manifest's dependency list for one target, as written.
private func manifestDependencies(of target: String) throws -> String? {
    let manifest = try String(contentsOf: repoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
    // Matches `.target(name:` and `.executableTarget(name:`, not the product list.
    guard let start = manifest.range(of: "arget(name: \"\(target)\"") else { return nil }
    let rest = manifest[start.upperBound...]
    let line = rest.prefix { $0 != "\n" }
    return String(line)
}

@Test("C8: the IME-side helper backend and the protocol target never import sherpa-onnx; the fake helper depends only on the protocol")
func c8BackendNeutralImports() throws {
    let client = try swiftSources("Sources/TaipoVoice").filter { $0.0.hasSuffix("VoiceHelperBackend.swift") }
    #expect(client.count == 1)
    let shared = try swiftSources("Sources/TaipoVoiceHelperProtocol")
    #expect(!shared.isEmpty)
    for (path, text) in client + shared {
        #expect(!text.contains("import TaipoSherpa"), "\(path) imports TaipoSherpa")
        #expect(!text.contains("Sherpa"), "\(path) names a sherpa-onnx type")
    }
    // Positive control: the same scan finds the import in the in-process backend's file.
    let inProcess = try swiftSources("Sources/TaipoVoice").first { $0.0.hasSuffix("SenseVoiceRecognizer.swift") }
    #expect(inProcess?.1.contains("import TaipoSherpa") == true)

    #expect(try manifestDependencies(of: "TaipoVoiceHelperProtocol") == "),")
    let fake = try #require(try manifestDependencies(of: "taipo-voice-helper-fake"))
    #expect(fake.contains("dependencies: [\"TaipoVoiceHelperProtocol\"]"))
    let helper = try #require(try manifestDependencies(of: "taipo-voice-helper"))
    #expect(helper.contains("\"TaipoSherpa\""))
    #expect(!helper.contains("AppKit"))
}

@Test("C23: helper and shared runtime sources call no Logger, print, NSLog or FileHandle.standardError (static check)")
func c23HelperSourcesDoNotLog() throws {
    let forbidden = ["Logger", "print(", "NSLog", "FileHandle.standardError", "os_log"]
    // TaipoSherpa is linked into the helper too.
    let sources = try swiftSources("Sources/taipo-voice-helper") + swiftSources("Sources/TaipoVoiceHelperProtocol")
        + swiftSources("Sources/TaipoSherpa")
    #expect(sources.count >= 5)
    for (path, text) in sources {
        let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for word in forbidden {
            #expect(!code.contains(word), "\(path) contains \(word)")
        }
    }
    // Positive control: the same scan finds `print(` in a source that does print.
    let dev = try swiftSources("Sources/taipo-dev")
    #expect(dev.contains { $0.1.contains("print(") })
}

@Test("C10: the IME process builds SenseVoice with helperBackendFactory at the bundled helper path, passes the voice log to it, and sets no timing hook")
func c10IMEUsesBundledHelper() throws {
    let source = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    let start = try #require(source.range(of: "static let senseVoice = SenseVoiceRecognizer("))
    let end = try #require(source.range(of: "static let recognizer = VoiceRecognizerRouter(", range: start.upperBound ..< source.endIndex))
    let declaration = String(source[start.lowerBound ..< end.lowerBound])
    #expect(declaration.contains("makeBackend: SenseVoiceRecognizer.helperBackendFactory("))
    #expect(declaration.contains("VoiceHelperConfiguration.bundledExecutableURL(appBundle: Bundle.main.bundleURL)"))
    // Behavior 11, C24: helper_launch and helper_exit reach the voice log.
    #expect(declaration.components(separatedBy: "voiceLog.notice(").count - 1 == 2)
    #expect(!source.contains("onRequestTiming"))
    // Positive control: the in-process factory is still the library default for tools and tests.
    let recognizer = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoVoice/SenseVoiceRecognizer.swift"), encoding: .utf8)
    #expect(recognizer.contains("makeBackend: @escaping BackendFactory = SenseVoiceRecognizer.defaultMakeBackend"))
}

@Test("C10: install-ime.sh builds taipo-voice-helper, copies it to Contents/Helpers/TaipoVoiceHelper, signs it ad-hoc without hardened runtime before the bundle, and verifies --strict --deep")
func c10InstallScriptBundlesHelper() throws {
    let script = try String(contentsOf: repoRoot.appendingPathComponent("scripts/install-ime.sh"), encoding: .utf8)
    func at(_ needle: String) throws -> String.Index { try #require(script.range(of: needle), "\(needle)").lowerBound }
    let build = try at("swift build -c release --product taipo-voice-helper")
    let copy = try at(#"cp "$HELPER_BIN" "$HELPER""#)
    let signHelper = try at(#"codesign --force --sign - "$HELPER""#)
    let signBundle = try at(#"codesign --force --deep --sign - "$app""#)
    let verify = try at(#"codesign --verify --strict --deep "$app""#)
    let installed = try at(#"cp -R "$APP" "$DEST""#)
    #expect(script.contains(#"HELPER="$APP/Contents/Helpers/TaipoVoiceHelper""#))
    #expect(build < copy && copy < signHelper && signHelper < signBundle && signBundle < verify && verify < installed)
    #expect(!script.contains("--options runtime") && !script.contains("-o runtime"))
    let check = try at(#"scripts/check-helper-signature.sh "$HELPER""#)
    let buildExit = try at(#"[[ "${1:-}" == "--build" ]] && exit 0"#)
    #expect(verify < check && check < buildExit && buildExit < installed)
    let checker = try String(contentsOf: repoRoot.appendingPathComponent("scripts/check-helper-signature.sh"), encoding: .utf8)
    #expect(checker.contains(#"info=$(codesign -d --verbose=2 "$helper" 2>&1)"#))
}

// Spec 033 C10: runs scripts/check-helper-signature.sh against real ad-hoc signed copies of
// /usr/bin/true. The hardened-runtime case repeats 20 times because a `codesign | grep -q`
// pipeline under `pipefail` lets the check pass about 1 time in 5 (verifier finding D2).
@Test("C10: check-helper-signature.sh always rejects a hardened-runtime or missing helper and accepts an ad-hoc helper")
func c10HelperSignatureCheckIsDeterministic() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("c10-sig-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let check = repoRoot.appendingPathComponent("scripts/check-helper-signature.sh").path
    func run(_ exe: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }
    func signedCopy(_ name: String, runtime: Bool) throws -> String {
        let path = dir.appendingPathComponent(name).path
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: path)
        let opts = runtime ? ["--options", "runtime"] : []
        #expect(try run("/usr/bin/codesign", ["--force", "--sign", "-"] + opts + [path]) == 0)
        return path
    }
    let hardened = try signedCopy("hardened", runtime: true)
    let adhoc = try signedCopy("adhoc", runtime: false)
    var accepted = 0
    for _ in 0..<20 where try run("/bin/bash", [check, hardened]) == 0 { accepted += 1 }
    #expect(accepted == 0, "hardened-runtime helper accepted \(accepted)/20 times")
    #expect(try run("/bin/bash", [check, adhoc]) == 0)
    #expect(try run("/bin/bash", [check, dir.appendingPathComponent("missing").path]) != 0)
}
