import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 045 (OD1=A, OD2=A, OD3=A): Qwen3-ASR personal hotwords formatting, sanitization,
// pure-Swift local persistence, v2 protocol context transport, warm-helper reload, privacy, and UI wiring.

struct VoiceHotwordsCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let name: String
    let raw: String
    let maxBytes: Int?
    let expectContext: String
    let expectTerms: [String]
    let expectTotalTerms: Int
    let expectTruncated: Bool
    var testDescription: String { "\(id) \(name)" }
}

private func hotwordCases() throws -> [VoiceHotwordsCase] {
    let url = try #require(Bundle.module.url(forResource: "voice-hotwords-cases", withExtension: "json",
                                             subdirectory: "Cases"))
    return try JSONDecoder().decode([VoiceHotwordsCase].self, from: Data(contentsOf: url))
}

private final class HWBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}

private final class HWLines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

private final class HWFakeFixture: @unchecked Sendable {
    let dir: URL
    let record: URL
    let plan: URL
    let model: URL
    let logs = HWLines()

    static var fakeURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper-fake")
    }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-045-\(UUID().uuidString)")
        record = dir.appendingPathComponent("record.txt")
        plan = dir.appendingPathComponent("plan.json")
        model = dir.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "model.safetensors"] {
            try Data([1]).write(to: model.appendingPathComponent(name))
        }
        try setPlan([])
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func setPlan(_ plan: [[[String: Any]]]) throws {
        try JSONSerialization.data(withJSONObject: plan).write(to: self.plan)
    }

    func recognizer(contextProvider: @escaping @Sendable () -> String) -> Qwen3ASRRecognizer {
        let logs = self.logs
        let config = VoiceHelperConfiguration(
            executableURL: Self.fakeURL,
            timeout: 10,
            extraEnvironment: [
                "TAIPO_FAKE_HELPER_RECORD": record.path,
                "TAIPO_FAKE_HELPER_PLAN": plan.path,
                "TAIPO_FAKE_HELPER_VERSION": "\(VoiceHelperFrame.qwenVersion)",
            ]
        )
        return Qwen3ASRRecognizer(
            modelDirectory: model,
            helper: config,
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: contextProvider,
            scheduleIdle: { _, _ in {} },
            onLog: { logs.append($0) }
        )
    }

    var recordText: String {
        (try? String(contentsOf: record, encoding: .utf8)) ?? ""
    }

    var recordLines: [String] {
        recordText.split(separator: "\n").map(String.init)
    }

    var launchedPids: [pid_t] {
        recordLines.compactMap { $0.hasPrefix("launch ") ? pid_t($0.dropFirst(7)) : nil }
    }

    var liveHelpers: [pid_t] {
        launchedPids.filter { kill($0, 0) == 0 }
    }
}

/// 2 s of synthetic speech frames that pass `QwenSpeechGate`.
private let hwSpeech: [Float] = {
    var out: [Float] = []
    for (frames, db) in [(90, -30.0), (10, -80.0)] {
        let a = Float(pow(10, db / 20))
        for i in 0 ..< frames * 320 { out.append(i % 2 == 0 ? a : -a) }
    }
    return out
}()

private final class HWNoopRecognizer: ManagedSpeechRecognizer, @unchecked Sendable {
    func load() async throws {}
    func unload() {}
    func transcribe(_ samples: [Float]) async throws -> String { "" }
}

/// Raw UTF-8 byte subsequence check (immune to Swift `Character` grapheme-cluster merging).
private func containsUTF8Subsequence(_ text: String, _ needle: String) -> Bool {
    let hay = Array(text.utf8)
    let sub = Array(needle.utf8)
    guard !sub.isEmpty, hay.count >= sub.count else { return false }
    for i in 0 ... (hay.count - sub.count) {
        if hay[i ..< (i + sub.count)].elementsEqual(sub) { return true }
    }
    return false
}

private func containsASCIICaseInsensitiveUTF8(_ text: String, _ needle: String) -> Bool {
    let lowerASCII: (UInt8) -> UInt8 = { b in (b >= 65 && b <= 90) ? (b + 32) : b }
    let hay = text.utf8.map(lowerASCII)
    let sub = needle.utf8.map(lowerASCII)
    guard !sub.isEmpty, hay.count >= sub.count else { return false }
    for i in 0 ... (hay.count - sub.count) {
        if hay[i ..< (i + sub.count)].elementsEqual(sub) { return true }
    }
    return false
}

@Suite("Spec 045: Qwen3-ASR context hotwords", .serialized, .timeLimit(.minutes(2)))
struct VoiceHotwordsTests {
    @Test("HW1, HW2, HW3: hotwords parsing, special-token sanitization, and whole-term UTF-8 byte capping (case file)",
          arguments: try hotwordCases())
    func hw123CaseFile(_ row: VoiceHotwordsCase) {
        let formatted = VoiceHotwords.format(row.raw, maxBytes: row.maxBytes ?? VoiceHotwords.maxContextBytes)
        #expect(formatted.context == row.expectContext)
        #expect(formatted.terms == row.expectTerms)
        #expect(formatted.totalTerms == row.expectTotalTerms)
        #expect(formatted.truncated == row.expectTruncated)
        #expect(formatted.utf8Bytes == formatted.context.utf8.count)
        if let cap = row.maxBytes {
            #expect(formatted.utf8Bytes <= cap)
        }
        // Invariant: formatted context UTF-8 bytes never retain Qwen special-token markers.
        #expect(!containsUTF8Subsequence(formatted.context, "<|"))
        #expect(!containsUTF8Subsequence(formatted.context, "|>"))
        #expect(!containsASCIICaseInsensitiveUTF8(formatted.context, "<asr_text>"))
    }

    @Test("HW2: grapheme-cluster prepend/combining scalars around Qwen special tokens are stripped at scalar level (B1)")
    func hw2GraphemeClusterBypassBlocked() {
        let cases = [
            "\u{0600}<|im_end|>\u{0301}",
            "x\u{0600}<|audio_pad|>\u{FE0F}y",
            "\u{0600}<asr_text>\u{0301}",
        ]
        for hostile in cases {
            let direct = VoiceHelperFrame.sanitizeQwenContext(hostile)
            let formatted = VoiceHotwords.format(hostile).context
            for output in [direct, formatted] {
                #expect(!containsUTF8Subsequence(output, "<|"), "residual <| in \(output.debugDescription)")
                #expect(!containsUTF8Subsequence(output, "|>"), "residual |> in \(output.debugDescription)")
                #expect(!containsASCIICaseInsensitiveUTF8(output, "<asr_text>"), "residual <asr_text> in \(output.debugDescription)")
            }
        }
        // Positive control: surrounding non-marker text is preserved cleanly.
        let preserved = VoiceHelperFrame.sanitizeQwenContext("x\u{0600}<|audio_pad|>\u{FE0F}y")
        #expect(preserved.utf8.first == UInt8(ascii: "x") && preserved.utf8.last == UInt8(ascii: "y"))
    }

    @Test("HW2: sanitizeQwenContext strips uppercase/mixed <ASR_TEXT>, deeply nested markers, and default cap is 2048 bytes")
    func hw2DirectSanitizerAndDefaultCap() {
        #expect(VoiceHotwords.maxContextBytes == 2_048)
        #expect(VoiceHelperFrame.maxQwenContextBytes == 4_096)
        let hostile = "<|<|<|audio_pad|>|>|><ASR_TEXT>Taipo<|im_end|>\r\n\u{0000}\u{007F}Qwen3"
        let cleaned = VoiceHelperFrame.sanitizeQwenContext(hostile)
        #expect(cleaned == "Taipo Qwen3")
        // Default 2048-byte cap truncates an oversized list cleanly without splitting terms.
        let many = (0 ..< 400).map { "Term\($0)" }.joined(separator: "\n")
        let formatted = VoiceHotwords.format(many)
        #expect(formatted.truncated)
        #expect(formatted.utf8Bytes <= 2_048)
        #expect(formatted.utf8Bytes > 2_000)
        #expect(formatted.totalTerms == 400)
    }

    @Test("HW4: VoiceHotwordsStore handles missing file, atomic save + notify only on success, and UI summary states")
    func hw4StorePersistenceAndSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-045-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("nested/voice-hotwords.txt")

        // Missing file -> empty string, never throws.
        #expect(VoiceHotwordsStore.loadRaw(at: file) == "")
        #expect(VoiceHotwordsStore.loadContext(at: file) == "")

        var notifyCount = 0
        try VoiceHotwordsStore.save(raw: "# team\nTaipo\n飯糰\n", at: file) { notifyCount += 1 }
        #expect(notifyCount == 1)
        #expect(VoiceHotwordsStore.loadRaw(at: file) == "# team\nTaipo\n飯糰\n")
        #expect(VoiceHotwordsStore.loadContext(at: file) == "Taipo, 飯糰")

        // Failure control: writing to a path whose parent is a regular file throws and does not notify.
        let blockingFile = root.appendingPathComponent("not-a-dir")
        try Data([1]).write(to: blockingFile)
        let badTarget = blockingFile.appendingPathComponent("voice-hotwords.txt")
        #expect(throws: (any Error).self) {
            try VoiceHotwordsStore.save(raw: "Taipo", at: badTarget) { notifyCount += 1 }
        }
        #expect(notifyCount == 1)

        // Summary text reflects empty, applied, truncated, and 0-of-N over-cap states.
        #expect(VoiceHotwordsStore.summaryText(for: VoiceHotwords.format("")).contains("尚未設定熱詞"))
        #expect(VoiceHotwordsStore.summaryText(for: VoiceHotwords.format("Taipo\n飯糰")) == "已套用 2 個詞（13 / 2048 bytes）")
        #expect(VoiceHotwordsStore.summaryText(for: VoiceHotwords.format("Taipo\nKubernetes", maxBytes: 8), maxBytes: 8)
            .contains("已套用 1／2 個詞"))
        #expect(VoiceHotwordsStore.summaryText(for: VoiceHotwords.format("Kubernetes", maxBytes: 4), maxBytes: 4)
            .contains("已套用 0／1 個詞"))
    }

    @Test("HW5: VoiceHotwords.swift stays pure Swift (Foundation + TaipoVoiceHelperProtocol only; no AppKit/InputMethodKit/SwiftUI)")
    func hw5PureSwiftBoundary() throws {
        let source = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIME/VoiceHotwords.swift"), encoding: .utf8)
        let code = source.split(separator: "\n").map { line -> Substring in
            line.range(of: "//").map { line[..<$0.lowerBound] } ?? line[...]
        }.joined(separator: "\n")
        let imports = code.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("import ") }
        #expect(imports == ["import Foundation", "import TaipoVoiceHelperProtocol"])
        for forbidden in ["AppKit", "InputMethodKit", "SwiftUI", "Cocoa", "UIKit"] {
            #expect(!code.contains(forbidden), "forbidden platform reference: \(forbidden)")
        }
    }

    @Test("HW6: protocol v2 QwenLoadRequest round-trips context (empty, mixed UTF-8, at-cap), rejects over-cap and invalid UTF-8, and preserves v1/v2 transcribe parity")
    func hw6ProtocolV2Context() throws {
        let v2 = VoiceHelperFrame.qwenVersion
        for ctx in ["", "Taipo, 飯糰, Qwen3-ASR 🚀", String(repeating: "a", count: VoiceHelperFrame.maxQwenContextBytes)] {
            let req = VoiceHelperFrame.QwenLoadRequest(modelDirectory: "/m", language: "Chinese",
                                                       cacheLimitBytes: 1_000_000_000, context: ctx)
            let frame = try VoiceHelperFrame.encodeQwenLoad(id: 1, req)
            let header = try VoiceHelperFrame.decodeHeader(Array(frame[0 ..< VoiceHelperFrame.headerSize]), version: v2)
            #expect(header.type == .load)
            let decoded = try VoiceHelperFrame.decodeQwenLoad(Array(frame[VoiceHelperFrame.headerSize...]))
            #expect(decoded == req)
        }

        // Over-cap context rejected before encoding.
        let over = VoiceHelperFrame.QwenLoadRequest(
            modelDirectory: "/m", language: "Chinese", cacheLimitBytes: 0,
            context: String(repeating: "a", count: VoiceHelperFrame.maxQwenContextBytes + 1)
        )
        #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(VoiceHelperFrame.maxQwenContextBytes + 1))) {
            _ = try VoiceHelperFrame.encodeQwenLoad(id: 1, over)
        }

        // Over-cap context rejected on decode.
        let basePayload = Array(try VoiceHelperFrame.encodeQwenLoad(
            id: 1, VoiceHelperFrame.QwenLoadRequest(modelDirectory: "/m", language: "Chinese", cacheLimitBytes: 0, context: "")
        )[VoiceHelperFrame.headerSize...])
        var badLen = Array(basePayload.dropLast(4))
        var overCount = UInt32(VoiceHelperFrame.maxQwenContextBytes + 1).littleEndian
        withUnsafeBytes(of: &overCount) { badLen += $0 }
        #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .load, length: UInt32(VoiceHelperFrame.maxQwenContextBytes + 1))) {
            _ = try VoiceHelperFrame.decodeQwenLoad(badLen)
        }

        // Invalid UTF-8 in context rejected on decode.
        var badUTF8 = Array(basePayload.dropLast(4))
        var two = UInt32(2).littleEndian
        withUnsafeBytes(of: &two) { badUTF8 += $0 }
        badUTF8 += [0xFF, 0xFE]
        #expect(throws: VoiceHelperProtocolError.invalidUTF8) {
            _ = try VoiceHelperFrame.decodeQwenLoad(badUTF8)
        }

        // Transcribe frame stays byte-identical to v1 except version byte.
        var t1 = try VoiceHelperFrame.encodeTranscribe(id: 9, samples: [0.25, -0.5], version: VoiceHelperFrame.version)
        var t2 = try VoiceHelperFrame.encodeTranscribe(id: 9, samples: [0.25, -0.5], version: v2)
        #expect(t1[4] == 1 && t2[4] == 2)
        t1[4] = 0; t2[4] = 0
        #expect(t1 == t2)
    }

    @Test("HW7: Qwen3ASRRecognizer delivers formatted and sanitized context to the helper process via v2 load")
    func hw7EndToEndContextDelivery() async throws {
        let f = try HWFakeFixture()
        try f.setPlan([[["op": "ready"], ["op": "echoContext"]]])
        let raw = "Taipo<|audio_pad|>Bar, 飯糰, Qwen3-ASR"
        let rec = f.recognizer { raw }
        defer { rec.unload() }
        let echoed = try await rec.transcribe(hwSpeech)
        #expect(echoed == "Taipo Bar, 飯糰, Qwen3-ASR")
        #expect(f.launchedPids.count == 1)
    }

    @Test("HW7: oversized >4096-byte contextProvider string is clamped cleanly before v2 load instead of failing with payloadTooLarge (N2)")
    func hw7OversizedContextProviderClamps() async throws {
        let f = try HWFakeFixture()
        try f.setPlan([
            [["op": "ready"], ["op": "echoContext"]],
            [["op": "ready"], ["op": "echoContext"]],
        ])
        let hugeMulti = (0 ..< 600).map { "Term\($0)" }.joined(separator: ", ")
        #expect(hugeMulti.utf8.count > VoiceHelperFrame.maxQwenContextBytes)
        let box = HWBox(hugeMulti)
        let rec = f.recognizer { box.get() }
        defer { rec.unload() }

        let echoed = try await rec.transcribe(hwSpeech)
        #expect(!echoed.isEmpty)
        #expect(echoed.utf8.count <= VoiceHotwords.maxContextBytes)
        #expect(echoed.utf8.count <= VoiceHelperFrame.maxQwenContextBytes)
        #expect(echoed.hasPrefix("Term0, Term1"))

        // Single unbroken token >4096 bytes also clamps cleanly without payloadTooLarge.
        box.set(String(repeating: "a", count: VoiceHelperFrame.maxQwenContextBytes + 500))
        let echoedSingle = try await rec.transcribe(hwSpeech)
        #expect(echoedSingle == "")
    }

    @Test("HW8: warm helper reloads on hotwords change (via refresh and before transcribe/preview) but stays alive when normalized context is unchanged")
    func hw8WarmHelperReloadSemantics() async throws {
        let f = try HWFakeFixture()
        try f.setPlan([
            [["op": "ready"], ["op": "echoContext"], ["op": "echoContext"]],
            [["op": "ready"], ["op": "echoContext"]],
            [["op": "ready"], ["op": "echoContext"]],
        ])
        let rawHotwords = HWBox("Taipo\n飯糰\n")
        let rec = f.recognizer { VoiceHotwords.format(rawHotwords.get()).context }
        let router = VoiceRecognizerRouter(
            breeze: HWNoopRecognizer(),
            senseVoice: HWNoopRecognizer(),
            qwen: rec,
            selectedEngine: { .qwen3ASR },
            isVoiceEnabled: { true },
            isBreezeInstalled: { false }
        )
        defer { rec.unload() }

        // 1. Initial launch with "Taipo, 飯糰".
        let first = try await router.transcribe(hwSpeech)
        #expect(first == "Taipo, 飯糰")
        #expect(f.launchedPids.count == 1)
        let pid1 = try #require(f.launchedPids.first)

        // 2. Comment/whitespace-only edit produces identical normalized context -> NO restart!
        rawHotwords.set("# comment\n  Taipo，飯糰 \n\n")
        await router.refresh()
        #expect(f.liveHelpers == [pid1], "unchanged normalized context must keep warm helper alive")
        let second = try await router.transcribe(hwSpeech)
        #expect(second == "Taipo, 飯糰")
        #expect(f.launchedPids.count == 1)

        // 3. Real edit + router.refresh() immediately unloads warm helper; next transcribe gets new context.
        rawHotwords.set("Taipo\n飯糰\nKubernetes\n")
        await router.refresh()
        #expect(f.liveHelpers.isEmpty, "changed context must unload warm helper on refresh")
        let third = try await router.transcribe(hwSpeech)
        #expect(third == "Taipo, 飯糰, Kubernetes")
        #expect(f.launchedPids.count == 2)

        // 4. Out-of-band edit without refresh() still reloads before previewTranscribe.
        rawHotwords.set("Antigravity")
        let preview = try await rec.previewTranscribe(hwSpeech)
        #expect(preview == "Antigravity")
        #expect(f.launchedPids.count == 3)
    }

    @Test("HW8: direct transcribe() without router.refresh() reloads warm helper when contextProvider changes (N1)")
    func hw8DirectTranscribeReloadsWithoutRefresh() async throws {
        let f = try HWFakeFixture()
        try f.setPlan([
            [["op": "ready"], ["op": "echoContext"]],
            [["op": "ready"], ["op": "echoContext"]],
        ])
        let ctx = HWBox("Alpha")
        let rec = f.recognizer { ctx.get() }
        defer { rec.unload() }

        let first = try await rec.transcribe(hwSpeech)
        #expect(first == "Alpha")
        #expect(f.launchedPids.count == 1)
        let pid1 = try #require(f.launchedPids.first)

        // Mutate contextProvider and call transcribe() directly (no refresh() call).
        ctx.set("Beta")
        let second = try await rec.transcribe(hwSpeech)
        #expect(second == "Beta")
        #expect(f.launchedPids.count == 2)
        #expect(f.launchedPids.last != pid1)
    }

    @Test("HW9: hotword text never leaks into logs or fake-helper records, and TaipoQwenHelper defensively sanitizes and forwards context to model.generate")
    func hw9PrivacyAndHelperDefensiveWiring() async throws {
        let f = try HWFakeFixture()
        try f.setPlan([[["op": "ready"], ["op": "text", "text": "ok"]]])
        let secretA = "SecretProperNounXYZ"
        let secretB = "私人專有名詞測試"
        let rec = f.recognizer { "\(secretA), \(secretB)" }
        defer { rec.unload() }
        _ = try await rec.transcribe(hwSpeech)
        await rec.unloadAndWait()

        // Fake-helper record logs byte count only, never raw hotwords.
        let expectedBytes = "\(secretA), \(secretB)".utf8.count
        #expect(f.recordLines.contains("qwencontext bytes=\(expectedBytes)"))
        #expect(!f.recordText.contains(secretA))
        #expect(!f.recordText.contains(secretB))

        // IME voice logs never contain hotwords.
        let allLogs = f.logs.all.joined(separator: "\n")
        #expect(!allLogs.contains(secretA))
        #expect(!allLogs.contains(secretB))

        // Static check on TaipoQwenHelper/main.swift.
        let helperMain = try String(
            contentsOf: repoRoot.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"),
            encoding: .utf8
        )
        #expect(helperMain.contains("context = VoiceHelperFrame.sanitizeQwenContext(request.context)"))
        #expect(helperMain.contains("model.generate(audio: MLXArray(samples), context: context, language: language)"))
    }

    @Test("HW10: Settings VoiceSection wires VoiceHotwordsStore editor, local-only privacy notice, and apply button under Qwen3-ASR")
    func hw10SettingsUIWiring() throws {
        let voice = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/VoiceSection.swift"),
            encoding: .utf8
        )
        for expected in [
            "VoiceHotwordsStore.loadRaw()",
            "VoiceHotwordsStore.save(raw: hotwordsRaw)",
            "VoiceHotwordsStore.summaryText(for: hotwordsFormatted)",
            "TextEditor(text: $model.hotwordsRaw)",
            #"Button("套用熱詞")"#,
            "VoiceHotwords.fileName",
            "不寫入紀錄、不上傳",
        ] {
            #expect(voice.contains(expected), "missing \(expected) in VoiceSection.swift")
        }
        // Ensure the hotwords UI lives under the Qwen3-ASR branch (not Breeze or SenseVoice).
        let qwenBranch = try #require(voice.range(of: "case .qwen3ASR:"))
        let senseBranch = try #require(voice.range(of: "case .senseVoice:"))
        let editorPos = try #require(voice.range(of: "TextEditor(text: $model.hotwordsRaw)"))
        #expect(editorPos.lowerBound > qwenBranch.upperBound && editorPos.upperBound < senseBranch.lowerBound)
    }
}
