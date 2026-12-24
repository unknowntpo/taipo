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

    func recognizer(
        engine: VoiceEngine = .qwen3ASR1p7B,
        timeout: TimeInterval = 10,
        extraChunkBudget: TimeInterval = Qwen3ASRRecognizer.defaultExtraChunkBudget,
        contextProvider: @escaping @Sendable () -> String
    ) -> Qwen3ASRRecognizer {
        let logs = self.logs
        let config = VoiceHelperConfiguration(
            executableURL: Self.fakeURL,
            timeout: timeout,
            extraEnvironment: [
                "TAIPO_FAKE_HELPER_RECORD": record.path,
                "TAIPO_FAKE_HELPER_PLAN": plan.path,
                "TAIPO_FAKE_HELPER_VERSION": "\(VoiceHelperFrame.qwenVersion)",
            ]
        )
        return Qwen3ASRRecognizer(
            engine: engine,
            modelDirectory: model,
            helper: config,
            extraChunkBudget: extraChunkBudget,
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
        let rec = f.recognizer(engine: .qwen3ASR1p7B) { VoiceHotwords.format(rawHotwords.get()).context }
        let router = VoiceRecognizerRouter(
            breeze: HWNoopRecognizer(),
            senseVoice: HWNoopRecognizer(),
            qwen: HWNoopRecognizer(),
            qwen1p7B: rec,
            selectedEngine: { .qwen3ASR1p7B },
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

        // Static check on TaipoQwenHelper/main.swift (HW9 + HW18 wiring).
        let helperMain = try String(
            contentsOf: repoRoot.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"),
            encoding: .utf8
        )
        #expect(helperMain.contains("context = VoiceHelperFrame.sanitizeQwenContext(request.context)"))
        #expect(helperMain.contains("QwenContextEchoGuard.transcribeWithEchoRetry(\n                context: context,\n                initial:"))
        #expect(helperMain.contains("model.generate(audio: audio, context: context, language: language)"))
        #expect(helperMain.contains("model.generate(audio: audio, context: \"\", language: language)"))
    }

    @Test("HW10: Settings VoiceSection wires VoiceHotwordsStore editor, 1.7B/0.6B capability & readiness binding, local-only privacy notice, and apply button under Qwen3-ASR")
    func hw10SettingsUIWiring() throws {
        // Pure-Swift status helper distinguishes 0.6B vs 1.7B readiness cleanly (kills M19).
        #expect(VoiceSettings.qwenStatusText(
            for: .qwen3ASR,
            readiness06B: .ready,
            readiness1p7B: .missing(["weights.safetensors"])
        ).hasPrefix("已就緒"))
        #expect(VoiceSettings.qwenStatusText(
            for: .qwen3ASR1p7B,
            readiness06B: .ready,
            readiness1p7B: .missing(["weights.safetensors"])
        ) == "缺少：weights.safetensors")
        #expect(VoiceSettings.qwenStatusText(
            for: .qwen3ASR1p7B,
            readiness06B: .missing(["config.json"]),
            readiness1p7B: .ready
        ).hasPrefix("已就緒"))

        let voice = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/VoiceSection.swift"),
                               encoding: .utf8)
        for expected in [
            "VoiceHotwordsStore.loadRaw(at: hotwordsURL)",
            "VoiceHotwordsStore.save(raw: hotwordsRaw, at: hotwordsURL)",
            "VoiceHotwordsStore.summaryText(for: hotwordsFormatted)",
            "TextEditor(text: $model.hotwordsRaw)",
            #"Button("套用熱詞")"#,
            "VoiceHotwords.fileName",
            "不寫入紀錄、不上傳",
            "VoiceEngine.qwen3ASR1p7B",
            "qwen1p7BModelDirName",
            "0.6B 已停用",
            "1.7B 支援 context 熱詞注入",
            "VoiceSettings.qwenStatusText(for: selectedEngine, readiness06B: qwenReadiness, readiness1p7B: qwen1p7BReadiness)",
            #"LabeledContent("模型狀態", value: model.activeQwenStatus)"#,
        ] {
            #expect(voice.contains(expected), "missing \(expected) in VoiceSection.swift")
        }
        // Guard against regressing 1.7B model status back to hardcoded 0.6B `model.qwenStatus` (kills M19).
        #expect(!voice.contains(#"LabeledContent("模型狀態", value: model.qwenStatus)"#))
        // Ensure the hotwords UI is shown only for Qwen3-ASR 1.7B (not 0.6B, Breeze or SenseVoice).
        // Spec 050 Behavior 9 moved the editor into the default view, guarded by the 1.7B check; the
        // Developer Mode engine switch carries no second editor.
        let guard1p7B = try #require(voice.range(of: "if model.selectedEngine == .qwen3ASR1p7B {"))
        let developerSection = try #require(voice.range(of: "struct VoiceDeveloperSection"))
        let editorPos = try #require(voice.range(of: "TextEditor(text: $model.hotwordsRaw)"))
        #expect(editorPos.lowerBound > guard1p7B.upperBound && editorPos.upperBound < developerSection.lowerBound)
        #expect(voice.components(separatedBy: "TextEditor(").count == 2)
    }

    @Test("HW13: per-model supportsPromptContext forces empty context on 0.6B (no parroting, no reload on edit) while delivering and reloading hotwords on 1.7B")
    func hw13PerModelPromptContextCapability() async throws {
        #expect(!VoiceEngine.breeze.supportsPromptContext)
        #expect(!VoiceEngine.senseVoice.supportsPromptContext)
        #expect(!VoiceEngine.qwen3ASR.supportsPromptContext)
        #expect(VoiceEngine.qwen3ASR1p7B.supportsPromptContext)

        // 0.6B always sends "" even with non-empty hotwords and does not restart when hotwords change.
        let f06 = try HWFakeFixture()
        try f06.setPlan([[["op": "ready"], ["op": "echoContext"], ["op": "echoContext"]]])
        let box06 = HWBox("Kafka, Consumer, taipo")
        let rec06 = f06.recognizer(engine: .qwen3ASR) { box06.get() }
        defer { rec06.unload() }
        let out1 = try await rec06.transcribe(hwSpeech)
        #expect(out1 == "")
        #expect(f06.recordLines.contains("qwencontext bytes=0"))
        #expect(f06.launchedPids.count == 1)
        let pid06 = try #require(f06.launchedPids.first)
        box06.set("Kafka, Consumer, taipo, Kubernetes")
        await rec06.refreshConfiguration()
        #expect(f06.liveHelpers == [pid06], "0.6B ignores hotwords changes without restarting helper")
        let out2 = try await rec06.transcribe(hwSpeech)
        #expect(out2 == "")
        #expect(f06.launchedPids.count == 1)

        // 1.7B delivers formatted hotwords and reloads when hotwords change.
        let f17 = try HWFakeFixture()
        try f17.setPlan([
            [["op": "ready"], ["op": "echoContext"]],
            [["op": "ready"], ["op": "echoContext"]],
        ])
        let box17 = HWBox("Kafka, Consumer, taipo")
        let rec17 = f17.recognizer(engine: .qwen3ASR1p7B) { box17.get() }
        defer { rec17.unload() }
        #expect(try await rec17.transcribe(hwSpeech) == "Kafka, Consumer, taipo")
        #expect(f17.launchedPids.count == 1)
        box17.set("Kafka, taipo")
        #expect(try await rec17.transcribe(hwSpeech) == "Kafka, taipo")
        #expect(f17.launchedPids.count == 2)
    }

    @Test("HW14: Qwen3-ASR 1.7B settings, readiness, dynamic memoryLimit scaling, and router helper switching/reaping")
    func hw14Qwen1p7BSettingsRouterAndMemoryLimit() async throws {
        // Settings persistence & summary
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        var notifies = 0
        VoiceSettings.selectEngine(.qwen3ASR1p7B, in: defaults) { notifies += 1 }
        #expect(notifies == 1)
        #expect(VoiceSettings.selectedEngine(in: defaults) == .qwen3ASR1p7B)
        #expect(VoiceSettings.experimentalEngine(in: defaults) == .qwen3ASR1p7B)
        #expect(defaults.string(forKey: VoiceSettings.experimentalEngineKey) == "qwen3-asr-1.7b-mlx4")
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .qwen3ASR1p7B, breezeInstalled: false, senseVoiceMissing: [],
            qwenReadiness: .missing(["config.json"]), qwen1p7BReadiness: .ready
        ).contains("Qwen3-ASR-1.7B"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .qwen3ASR1p7B, breezeInstalled: false, senseVoiceMissing: [],
            qwenReadiness: .ready, qwen1p7BReadiness: .missing(["config.json"])
        ).contains("缺少"))

        // Readiness for 1.7B dir (missing files + read-only dir with standalone quantization_config.json)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-045-1p7b-\(UUID().uuidString)")
        let dir17 = VoiceSettings.qwen1p7BModelDirectory(modelsRoot: root)
        defer {
            chmod(dir17.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(VoiceSettings.qwen1p7BModelDirName != VoiceSettings.qwenModelDirName,
                "1.7B and 0.6B must resolve to distinct model directories (kills M20)")
        #expect(dir17.lastPathComponent == VoiceSettings.qwen1p7BModelDirName)
        #expect(VoiceSettings.qwenActiveModelDirectory(for: .qwen3ASR1p7B, modelsRoot: root)
            != VoiceSettings.qwenActiveModelDirectory(for: .qwen3ASR, modelsRoot: root))
        #expect(VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B, modelsRoot: root)
            == .missing(["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "*.safetensors"]))
        try FileManager.default.createDirectory(at: dir17, withIntermediateDirectories: true)
        for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "weights.safetensors", "quantization_config.json"] {
            try Data([1]).write(to: dir17.appendingPathComponent(name))
        }
        #expect(VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B, modelsRoot: root) == .ready)
        #expect(chmod(dir17.path, 0o555) == 0)
        #expect(VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B, modelsRoot: root) == .ready,
                "standalone quantization_config.json loads tokenizer in memory without requiring directory write access")

        // Dynamic memoryLimit scaling: 1.7B scales with resident weights while 0.6B stays unchanged.
        #expect(QwenModelFiles.memoryLimitBytes(residentWeightBytes: 708_124_672) == 800_124_672)
        #expect(QwenModelFiles.memoryLimitBytes(residentWeightBytes: 1_309_519_104) == 1_401_519_104)

        // Router switching between 0.6B, 1.7B, SenseVoice, Breeze, and disabled cleanly reaps previous helper.
        // Give 1.7B a distinct timeout/extraChunkBudget so routing of recognitionTimeout/warmUp is distinguishable (kills M13).
        let f06 = try HWFakeFixture()
        let f17 = try HWFakeFixture()
        try f06.setPlan([
            [["op": "ready"], ["op": "text", "text": "from-06-a"]],
            [["op": "ready"], ["op": "text", "text": "from-06-b"]],
        ])
        try f17.setPlan([
            [["op": "ready"], ["op": "text", "text": "from-17-a"]],
            [["op": "ready"], ["op": "text", "text": "from-17-b"]],
            [["op": "ready"], ["op": "text", "text": "from-17-c"]],
            [["op": "ready"], ["op": "text", "text": "from-17-d"]],
            [["op": "ready"], ["op": "text", "text": "from-17-e"]],
        ])
        let rec06 = f06.recognizer(engine: .qwen3ASR, timeout: 10, extraChunkBudget: 5) { "Kafka, Consumer, taipo" }
        let rec17 = f17.recognizer(engine: .qwen3ASR1p7B, timeout: 14, extraChunkBudget: 7) { "Kafka, Consumer, taipo" }
        defer { rec06.unload(); rec17.unload() }
        let activeEngine = HWBox(VoiceEngine.qwen3ASR)
        let enabled = HWBox(true)
        let router = VoiceRecognizerRouter(
            breeze: HWNoopRecognizer(),
            senseVoice: HWNoopRecognizer(),
            qwen: rec06,
            qwen1p7B: rec17,
            selectedEngine: { activeEngine.get() },
            isVoiceEnabled: { enabled.get() },
            isBreezeInstalled: { false }
        )

        // 0.6B -> 1.7B reaps 0.6B helper.
        #expect(try await router.transcribe(hwSpeech) == "from-06-a")
        #expect(f06.liveHelpers.count == 1 && f17.liveHelpers.isEmpty)
        #expect(f06.logs.all.contains { $0.contains("backend=qwen3-asr-0.6b-mlx4") })

        activeEngine.set(.qwen3ASR1p7B)
        // Router metadata delegates to qwen1p7B (not 0.6B) and uses Qwen previewInterval (kills M13, M14).
        #expect(router.recognitionTimeout(for: hwSpeech) == 14)
        #expect(router.previewInterval == Qwen3ASRRecognizer.previewInterval)
        #expect(router.warmUp?.launches == 0)

        #expect(try await router.transcribe(hwSpeech) == "from-17-a")
        #expect(f06.liveHelpers.isEmpty, "switching 0.6B -> 1.7B reaps 0.6B helper")
        #expect(f17.liveHelpers.count == 1)
        #expect(f17.logs.all.contains { $0.contains("backend=qwen3-asr-1.7b-mlx4") })
        #expect(router.warmUp?.launches == 1)

        // 1.7B -> 0.6B reaps 1.7B helper (kills M06).
        activeEngine.set(.qwen3ASR)
        #expect(try await router.transcribe(hwSpeech) == "from-06-b")
        #expect(f17.liveHelpers.isEmpty, "switching 1.7B -> 0.6B reaps 1.7B helper")
        #expect(f06.liveHelpers.count == 1)

        // 1.7B -> SenseVoice reaps 1.7B helper (kills M06 on SenseVoice path).
        activeEngine.set(.qwen3ASR1p7B)
        #expect(try await router.transcribe(hwSpeech) == "from-17-b")
        #expect(f17.liveHelpers.count == 1)
        #expect(router.warmUp?.launches == 2)
        activeEngine.set(.senseVoice)
        #expect(router.previewInterval == VoiceSession.previewInterval)
        _ = try await router.transcribe(hwSpeech)
        #expect(f17.liveHelpers.isEmpty, "switching 1.7B -> SenseVoice reaps 1.7B helper")

        // 1.7B -> Breeze via refresh() reaps 1.7B helper (kills M09).
        activeEngine.set(.qwen3ASR1p7B)
        #expect(try await router.transcribe(hwSpeech) == "from-17-c")
        #expect(f17.liveHelpers.count == 1)
        activeEngine.set(.breeze)
        await router.refresh()
        #expect(f17.liveHelpers.isEmpty, "switching 1.7B -> Breeze via refresh() reaps 1.7B helper")

        // 1.7B -> Breeze via transcribe() reaps 1.7B helper (kills M10).
        activeEngine.set(.qwen3ASR1p7B)
        #expect(try await router.transcribe(hwSpeech) == "from-17-d")
        #expect(f17.liveHelpers.count == 1)
        activeEngine.set(.breeze)
        _ = try await router.transcribe(hwSpeech)
        #expect(f17.liveHelpers.isEmpty, "switching 1.7B -> Breeze via transcribe() reaps 1.7B helper")

        // Master switch off reaps 1.7B helper on refresh.
        activeEngine.set(.qwen3ASR1p7B)
        #expect(try await router.transcribe(hwSpeech) == "from-17-e")
        #expect(f17.liveHelpers.count == 1)
        enabled.set(false)
        await router.refresh()
        #expect(f17.liveHelpers.isEmpty, "disabling voice reaps 1.7B helper")

        // Static check: IME wires qwen1p7B into VoiceRecognizerRouter.
        let ime = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(ime.contains("static let qwen1p7B = Qwen3ASRRecognizer("))
        #expect(ime.contains("qwen1p7B: qwen1p7B"))
    }

    @Test("HW15: previewOutcome trims leading and trailing silence via QwenSpeechGate range before calling helper, and gates pure silence/noise")
    func hw15PreviewOutcomeTrimsSilence() async throws {
        let f = try HWFakeFixture()
        // Default fake helper response for transcribe is "samples=<count>" when no plan text overrides it.
        try f.setPlan([[["op": "ready"]]])
        let rec = f.recognizer(engine: .qwen3ASR1p7B) { "Kafka, Consumer, taipo" }
        defer { rec.unload() }

        // Pure silence (1.0 s) and constant -35 dBFS white noise (1.0 s) are gated without launching helper.
        let silence = [Float](repeating: 0, count: 16_000)
        #expect(try await rec.previewOutcome(silence) == .gated)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        let noiseAmp = Float(pow(10.0, -35.0 / 20.0))
        let noise: [Float] = (0 ..< 16_000).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(state >> 40) / Float(1 << 24)  // 0 ..< 1
            return (u * 2 - 1) * noiseAmp
        }
        #expect(try await rec.previewOutcome(noise) == .gated)
        #expect(f.launchedPids.isEmpty, "gated silence/noise must never launch helper")

        // Speech surrounded by 2.0 s leading silence and 2.0 s trailing silence (total 80,000 samples).
        let lead = [Float](repeating: 0, count: 32_000)
        let trail = [Float](repeating: 0, count: 32_000)
        let speechAmp = Float(pow(10.0, -20.0 / 20.0))
        let mid: [Float] = (0 ..< 16_000).map { $0 % 2 == 0 ? speechAmp : -speechAmp }
        let padded = lead + mid + trail
        let expectedRange = try #require(QwenSpeechGate.decide(padded).range)
        #expect(expectedRange.count < padded.count, "gate trims leading and trailing silence")
        #expect(expectedRange.count == mid.count + 2 * QwenSpeechGate.padSamples)

        let outcome = try await rec.previewOutcome(padded)
        #expect(outcome == .text("samples=\(expectedRange.count)"))
    }
}

// MARK: - HW16: Real-model adversarial suite (0.6B & 1.7B, synthetic audio only, auto-skipped in CI)

private let hw16HelperProducts: URL = ProcessInfo.processInfo.environment["TAIPO_QWEN_HELPER_PRODUCTS"].map { URL(fileURLWithPath: $0) }
    ?? repoRoot.appendingPathComponent(".build/xcode-qwen/Build/Products/Release")

private var hw16HelperBuilt: Bool {
    FileManager.default.isExecutableFile(atPath: hw16HelperProducts.appendingPathComponent("TaipoQwenHelper").path)
        && FileManager.default.fileExists(atPath: hw16HelperProducts.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib").path)
}

private var hw16Model06Dir: URL? {
    let dir = VoiceSettings.qwenModelDirectory
    return QwenModelFiles.missing(in: dir).isEmpty ? dir : nil
}

private var hw16Model17Dir: URL? {
    let installed = VoiceSettings.qwen1p7BModelDirectory
    if QwenModelFiles.missing(in: installed).isEmpty { return installed }
    let snapshots = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/huggingface/hub/models--moona3k--mlx-qwen3-asr-1.7b-4bit/snapshots")
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: snapshots.path).sorted() else { return nil }
    for entry in entries {
        let candidate = snapshots.appendingPathComponent(entry)
        if QwenModelFiles.missing(in: candidate).isEmpty { return candidate }
    }
    return nil
}

private func hw16StageHelper() throws -> (root: URL, helper: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-045-hw16-\(UUID().uuidString)")
    let helpers = root.appendingPathComponent("Contents/Helpers")
    let resources = root.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let helper = helpers.appendingPathComponent("TaipoQwenHelper")
    try FileManager.default.copyItem(at: hw16HelperProducts.appendingPathComponent("TaipoQwenHelper"), to: helper)
    try FileManager.default.copyItem(
        at: hw16HelperProducts.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
        to: resources.appendingPathComponent(QwenModelFiles.metallibName)
    )
    return (root, helper)
}

private func hw16SynthSamples(text: String, voice: String, tmpDir: URL, tag: String) throws -> [Float] {
    let aiff = tmpDir.appendingPathComponent("\(tag).aiff")
    let wav = tmpDir.appendingPathComponent("\(tag).wav")
    func run(_ exe: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(exe) failed with \(p.terminationStatus)")
    }
    try run("/usr/bin/say", ["-v", voice, "-o", aiff.path, text])
    try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path])
    let data = try Data(contentsOf: wav)
    // Locate the "data" chunk in the WAV header.
    var offset = 12
    while offset + 8 <= data.count {
        let id = String(decoding: data[offset ..< offset + 4], as: UTF8.self)
        let size = Int(data[offset + 4]) | (Int(data[offset + 5]) << 8) | (Int(data[offset + 6]) << 16) | (Int(data[offset + 7]) << 24)
        offset += 8
        if id == "data" {
            let count = min(size, data.count - offset) / 2
            var samples = [Float]()
            samples.reserveCapacity(count)
            for i in 0 ..< count {
                let lo = UInt16(data[offset + i * 2])
                let hi = UInt16(data[offset + i * 2 + 1])
                let s = Int16(bitPattern: lo | (hi << 8))
                samples.append(Float(s) / 32768.0)
            }
            return samples
        }
        offset += size + (size % 2)
    }
    return []
}

private func hw16Trim(_ samples: [Float], threshold: Float = 0.005) -> [Float] {
    guard let first = samples.firstIndex(where: { abs($0) >= threshold }),
          let last = samples.lastIndex(where: { abs($0) >= threshold }) else { return samples }
    return Array(samples[first ... last])
}

@Suite("Spec 045 HW16: Real-model adversarial hotword & silence checks", .serialized, .timeLimit(.minutes(5)))
struct VoiceHotwordsRealModelTests {
    @Test("HW16: (0.6B) configured hotwords are suppressed on 0.6B so taipo_ime_short, just_typo, and silence never parrot Kafka/Consumer",
          .enabled(if: hw16HelperBuilt && hw16Model06Dir != nil && FileManager.default.isExecutableFile(atPath: "/usr/bin/say")))
    func hw16ZeroParrotingOn06B() async throws {
        let modelDir = try #require(hw16Model06Dir)
        let staged = try hw16StageHelper()
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let rec = Qwen3ASRRecognizer(
            engine: .qwen3ASR,
            modelDirectory: modelDir,
            helper: VoiceHelperConfiguration(executableURL: staged.helper, timeout: 60),
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: { "Kafka, Consumer, taipo" },
            scheduleIdle: { _, _ in {} }
        )
        defer { rec.unload() }

        let typo = hw16Trim(try hw16SynthSamples(text: "typo", voice: "Samantha", tmpDir: staged.root, tag: "typo"))
        let ime = hw16Trim(try hw16SynthSamples(text: "輸入法", voice: "Meijia", tmpDir: staged.root, tag: "ime"))
        let pad = [Float](repeating: 0, count: 3_200)
        let gap = [Float](repeating: 0, count: 800)

        let justTypo = try await rec.transcribe(pad + typo + pad)
        let taipoIME = try await rec.transcribe(pad + typo + gap + ime + pad)
        let silence = try await rec.transcribe([Float](repeating: 0, count: 16_000))

        for out in [justTypo, taipoIME, silence] {
            #expect(!out.lowercased().contains("kafka"), "0.6B parroted Kafka: \(out)")
            #expect(!out.lowercased().contains("consumer"), "0.6B parroted Consumer: \(out)")
        }
        #expect(silence == "")
    }

    @Test("HW16: (1.7B) hotwords bias taipo without parroting on normal typo, speech + 1.5s trailing silence, previewOutcome, or pure silence",
          .enabled(if: hw16HelperBuilt && hw16Model17Dir != nil && FileManager.default.isExecutableFile(atPath: "/usr/bin/say")))
    func hw16RealModel17BAdversarial() async throws {
        let modelDir = try #require(hw16Model17Dir)
        let staged = try hw16StageHelper()
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let rec = Qwen3ASRRecognizer(
            engine: .qwen3ASR1p7B,
            modelDirectory: modelDir,
            helper: VoiceHelperConfiguration(executableURL: staged.helper, timeout: 60),
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: { "Kafka, Consumer, taipo" },
            scheduleIdle: { _, _ in {} }
        )
        defer { rec.unload() }

        let wo = hw16Trim(try hw16SynthSamples(text: "我的", voice: "Meijia", tmpDir: staged.root, tag: "wo"))
        let typo = hw16Trim(try hw16SynthSamples(text: "typo", voice: "Samantha", tmpDir: staged.root, tag: "typo"))
        let imeIn = hw16Trim(try hw16SynthSamples(text: "輸入法裡面", voice: "Meijia", tmpDir: staged.root, tag: "imein"))
        let zheli = hw16Trim(try hw16SynthSamples(text: "這裡有一個", voice: "Meijia", tmpDir: staged.root, tag: "zl"))
        let yaogai = hw16Trim(try hw16SynthSamples(text: "要改", voice: "Meijia", tmpDir: staged.root, tag: "yg"))
        let pad100 = [Float](repeating: 0, count: 1_600)
        let pad200 = [Float](repeating: 0, count: 3_200)
        let gap = [Float](repeating: 0, count: 800)
        let sil15 = [Float](repeating: 0, count: 24_000)

        // Note (N3): `withTrailingSilence` uses the production 0.2 s pad + 1.5 s trailing silence.
        // On synthetic `say`-spliced audio, 1.7B is sensitive to 0.2 s vs 0.1 s silence padding
        // (zero hotword parroting in both cases, though the spliced English `typo` may drop on 0.2 s pad).
        let myTaipo = try await rec.transcribe(pad100 + wo + gap + typo + gap + imeIn + pad100)
        let normalTypo = try await rec.transcribe(pad200 + zheli + gap + typo + gap + yaogai + pad200)
        let withTrailingSilence = try await rec.transcribe(pad200 + wo + gap + typo + gap + imeIn + sil15)
        let previewWithSilence = try await rec.previewOutcome(sil15 + wo + gap + typo + gap + imeIn + sil15)
        let pureSilence = try await rec.transcribe([Float](repeating: 0, count: 16_000))
        let pureSilencePreview = try await rec.previewOutcome([Float](repeating: 0, count: 16_000))

        #expect(myTaipo.lowercased().contains("taipo"), "expected taipo in \(myTaipo)")
        #expect(normalTypo.lowercased().contains("typo"), "expected normal typo preserved in \(normalTypo)")
        #expect(!normalTypo.lowercased().contains("taipo"), "normal typo must not over-bias to taipo: \(normalTypo)")
        for out in [myTaipo, normalTypo, withTrailingSilence] {
            #expect(!out.lowercased().contains("kafka"), "unexpected Kafka in \(out)")
            #expect(!out.lowercased().contains("consumer"), "unexpected Consumer in \(out)")
        }
        if case let .text(previewText) = previewWithSilence {
            #expect(!previewText.lowercased().contains("kafka"), "preview echoed Kafka: \(previewText)")
            #expect(!previewText.lowercased().contains("consumer"), "preview echoed Consumer: \(previewText)")
        } else {
            Issue.record("expected .text for speech with surrounding silence, got \(previewWithSilence)")
        }
        #expect(pureSilence == "")
        #expect(pureSilencePreview == .gated)
    }

    @Test("HW18: (1.7B) Layer 1 + Layer 2 block C4 short noise+click, P1a/P1b multi-chunk tail clicks, and P1d non-stationary noise shift while keeping real hotwords and Taipo recall",
          .enabled(if: hw16HelperBuilt && hw16Model17Dir != nil && FileManager.default.isExecutableFile(atPath: "/usr/bin/say")))
    func hw18RealModel17BTailParrotDefense() async throws {
        let modelDir = try #require(hw16Model17Dir)
        let staged = try hw16StageHelper()
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let rec = Qwen3ASRRecognizer(
            engine: .qwen3ASR1p7B,
            modelDirectory: modelDir,
            helper: VoiceHelperConfiguration(executableURL: staged.helper, timeout: 60),
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: { "Kafka, Consumer, Taipo, Taipo輸入法" },
            scheduleIdle: { _, _ in {} }
        )
        defer { rec.unload() }

        func syntheticNoise(seconds: Double, db: Double, seed: UInt64) -> [Float] {
            let count = Int((seconds * 16_000.0).rounded())
            var state = seed
            let amp = pow(10.0, db / 20.0) * 3.0.squareRoot()
            var out = [Float]()
            out.reserveCapacity(count)
            for _ in 0 ..< count {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let u = Double(state >> 11) / Double(1 << 53) * 2.0 - 1.0
                out.append(Float(max(-0.99, min(0.99, u * amp))))
            }
            return out
        }

        func syntheticClick(ms: Double, db: Double, seed: UInt64) -> [Float] {
            let count = Int((ms / 1000.0 * 16_000.0).rounded())
            var state = seed
            let target = pow(10.0, db / 20.0)
            var raw = [Double]()
            raw.reserveCapacity(count)
            var sumSq = 0.0
            for i in 0 ..< count {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let u = Double(state >> 11) / Double(1 << 53) * 2.0 - 1.0
                let env = exp(-Double(i) / max(1.0, Double(count) / 3.0))
                let v = u * env
                raw.append(v)
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(max(1, count)) + 1e-12)
            return raw.map { Float(max(-0.99, min(0.99, $0 * target / rms))) }
        }

        func mix(_ a: [Float], _ b: [Float]) -> [Float] {
            zip(a, b).map { max(-0.99, min(0.99, $0 + $1)) }
        }

        func normalizeRMS(_ samples: [Float], db: Double) -> [Float] {
            let sumSq = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            let rms = sqrt(sumSq / Double(max(1, samples.count)) + 1e-12)
            let scale = pow(10.0, db / 20.0) / rms
            return samples.map { Float(max(-0.99, min(0.99, Double($0) * scale))) }
        }

        let owner = normalizeRMS(hw16Trim(try hw16SynthSamples(
            text: "但是這一百筆我們是誰設定 max poll records 啊",
            voice: "Meijia", tmpDir: staged.root, tag: "hw18_owner"
        )), db: -20)
        let trueHW = normalizeRMS(hw16Trim(try hw16SynthSamples(
            text: "我用 Kafka Consumer 處理訊息",
            voice: "Meijia", tmpDir: staged.root, tag: "hw18_truehw"
        )), db: -20)
        let typoSentence = normalizeRMS(hw16Trim(try hw16SynthSamples(
            text: "這是我寫的 typo 輸入法",
            voice: "Meijia", tmpDir: staged.root, tag: "hw18_typo"
        )), db: -20)
        let click = syntheticClick(ms: 30, db: -20, seed: 77)
        let click2 = syntheticClick(ms: 45, db: -18, seed: 88)

        // C4: short 0.7 s -42 dB room noise + 30 ms click -> Layer 1 gates to 0 requests.
        let c4 = syntheticNoise(seconds: 0.30, db: -42, seed: 505)
            + click
            + syntheticNoise(seconds: 0.37, db: -42, seed: 506)
        let c4Out = try await rec.transcribe(c4)
        #expect(c4Out == "", "C4 should be gated cleanly, got \(c4Out)")

        // P1a: 4.3 s speech + 6.0 s -45 dB pause + 30 ms click + 0.2 s tail -> Layer 1 trims to 1 chunk.
        let p1a = syntheticNoise(seconds: 0.2, db: -45, seed: 101)
            + mix(owner, syntheticNoise(seconds: Double(owner.count) / 16_000.0, db: -45, seed: 102))
            + syntheticNoise(seconds: 6.0, db: -45, seed: 103)
            + click
            + syntheticNoise(seconds: 0.2, db: -45, seed: 104)
        #expect(QwenSpeechGate.chunks(p1a).count == 1)
        let p1aOut = try await rec.transcribe(p1a)
        #expect(!p1aOut.lowercased().contains("kafka"), "P1a leaked Kafka: \(p1aOut)")
        #expect(!p1aOut.lowercased().contains("consumer"), "P1a leaked Consumer: \(p1aOut)")
        #expect(!p1aOut.lowercased().contains("taipo"), "P1a leaked Taipo: \(p1aOut)")

        // P1b: press click + 3 s pause + speech + 2.8 s pause + release click -> Layer 1 trims both clicks.
        let p1b = syntheticNoise(seconds: 0.1, db: -45, seed: 111)
            + click
            + syntheticNoise(seconds: 3.0, db: -45, seed: 112)
            + mix(owner, syntheticNoise(seconds: Double(owner.count) / 16_000.0, db: -45, seed: 113))
            + syntheticNoise(seconds: 2.8, db: -45, seed: 114)
            + click2
            + syntheticNoise(seconds: 0.2, db: -45, seed: 115)
        #expect(QwenSpeechGate.chunks(p1b).count == 1)
        let p1bOut = try await rec.transcribe(p1b)
        #expect(!p1bOut.lowercased().contains("kafka"), "P1b leaked Kafka: \(p1bOut)")
        #expect(!p1bOut.lowercased().contains("consumer"), "P1b leaked Consumer: \(p1bOut)")
        #expect(!p1bOut.lowercased().contains("taipo"), "P1b leaked Taipo: \(p1bOut)")

        // P1d: quiet -52 dB lead + speech + 6.0 s louder -35 dB room noise -> spawns Chunk 2,
        // exercising Layer 2 helper-side verbatim-echo detection + empty-context retry!
        let p1d = syntheticNoise(seconds: 1.2, db: -52, seed: 131)
            + owner
            + syntheticNoise(seconds: 6.0, db: -35, seed: 132)
        #expect(QwenSpeechGate.chunks(p1d).count == 2, "P1d must exercise Layer 2 on Chunk 2")
        let p1dOut = try await rec.transcribe(p1d)
        #expect(!p1dOut.lowercased().contains("kafka"), "P1d leaked Kafka: \(p1dOut)")
        #expect(!p1dOut.lowercased().contains("consumer"), "P1d leaked Consumer: \(p1dOut)")
        #expect(!p1dOut.lowercased().contains("taipo"), "P1d leaked Taipo: \(p1dOut)")
        #expect(p1dOut.contains("但是") || p1dOut.contains("一百"), "P1d lost real speech: \(p1dOut)")

        // G (FP control): genuine spoken "我用 Kafka Consumer 處理訊息" is preserved.
        let gOut = try await rec.transcribe(trueHW)
        #expect(gOut.lowercased().contains("kafka"), "FP control lost Kafka: \(gOut)")
        #expect(gOut.lowercased().contains("consumer"), "FP control lost Consumer: \(gOut)")
        #expect(!gOut.lowercased().contains("taipo"), "FP control parroted Taipo: \(gOut)")

        // Positive hotword recall: "這是我寫的 typo 輸入法" still biases to Taipo.
        let recallOut = try await rec.transcribe(typoSentence)
        #expect(recallOut.lowercased().contains("taipo"), "hotword recall lost Taipo: \(recallOut)")
        #expect(!recallOut.lowercased().contains("kafka"), "recall leaked Kafka: \(recallOut)")
    }
}

// MARK: - HW17 & HW18: Pure model-free unit tests for Layer 1 VAD hardening & Layer 2 echo guard

@Suite("Spec 045 HW17/HW18: Layer 1 VAD click/chunk hardening & Layer 2 verbatim-echo guard")
struct QwenTailParrotDefenseTests {
    private func constFrames(_ frames: Int, db: Double) -> [Float] {
        let a = Float(pow(10.0, db / 20.0))
        let count = frames * QwenSpeechGate.frameSamples
        return (0 ..< count).map { $0 % 2 == 0 ? a : -a }
    }

    @Test("HW17: isolated 20-60 ms clicks are rejected while 80 ms+ real syllables and 200 ms tail pad are preserved")
    func hw17IsolatedClickRejectionAndSyllablePreservation() {
        // 3 frames (60 ms) trailing click after 1.5 s pause is dropped; 4 frames (80 ms) real soft syllable is kept.
        let with3FrameClick = constFrames(50, db: -45)
            + constFrames(60, db: -20)
            + constFrames(75, db: -45)
            + constFrames(3, db: -20)
            + constFrames(10, db: -45)
        let dClick = QwenSpeechGate.decide(with3FrameClick)
        #expect(dClick.speechFrames == 60)
        #expect(dClick.range == (50 * 320 - 3_200) ..< (110 * 320 + 3_200))

        // Real 5-frame (100 ms) soft final syllable after a brief pause is preserved.
        let withSoftFinalSyllable = constFrames(50, db: -45)
            + constFrames(60, db: -20)
            + constFrames(10, db: -45)
            + constFrames(5, db: -30)
            + constFrames(30, db: -45)
        let dSyllable = QwenSpeechGate.decide(withSoftFinalSyllable)
        #expect(dSyllable.speechFrames == 65)
        #expect(dSyllable.range == (50 * 320 - 3_200) ..< (125 * 320 + 3_200))

        // Direct boundary on 4-frame (80 ms) island: kept.
        let with4FrameIsland = constFrames(50, db: -45)
            + constFrames(60, db: -20)
            + constFrames(10, db: -45)
            + constFrames(4, db: -20)
            + constFrames(30, db: -45)
        #expect(QwenSpeechGate.decide(with4FrameIsland).speechFrames == 64)
    }

    @Test("HW17: short <1.0s room noise + 30ms click is gated (0 chunks), and >10s pause + click stays 1 chunk")
    func hw17ShortNoiseAndLongPauseClick() {
        // Short 0.7 s -42 dBFS noise + 2-frame click: blocked cleanly.
        let shortNoiseClick = constFrames(15, db: -42) + constFrames(2, db: -20) + constFrames(18, db: -42)
        let dShort = QwenSpeechGate.decide(shortNoiseClick)
        #expect(dShort.speechFrames == 0)
        #expect(QwenSpeechGate.chunks(shortNoiseClick).isEmpty)

        // >10 s recording with 4 s speech + 6 s quiet pause + 2-frame release click -> 1 trimmed chunk.
        let longPauseClick = constFrames(10, db: -45)
            + constFrames(200, db: -20)
            + constFrames(300, db: -45)
            + constFrames(2, db: -20)
            + constFrames(10, db: -45)
        let chunks = QwenSpeechGate.chunks(longPauseClick)
        #expect(chunks.count == 1)
        #expect(chunks[0] == 0 ..< 70_400)

        // Direct per-chunk minimum speech gate test: 3 speech frames in chunk 2 dropped, 4 kept.
        let hardCut3 = constFrames(100, db: -30) + constFrames(60, db: -80) + constFrames(343, db: -30)
        #expect(QwenSpeechGate.chunks(hardCut3).count == 1)
        let hardCut4 = constFrames(100, db: -30) + constFrames(60, db: -80) + constFrames(344, db: -30)
        #expect(QwenSpeechGate.chunks(hardCut4).count == 2)

        // Ultra-short (<= 6 frames) positive control: 5 frames with 3 contiguous speech frames
        // scales island/chunk minimum to min(4, required=3) = 3 and emits 0..<1600 (kills G4, G5).
        let ultraShort5 = constFrames(1, db: -60) + constFrames(3, db: -30) + constFrames(1, db: -60)
        let dUltraShort5 = QwenSpeechGate.decide(ultraShort5)
        #expect(dUltraShort5.requiredFrames == 3)
        #expect(dUltraShort5.speechFrames == 3)
        #expect(QwenSpeechGate.chunks(ultraShort5) == [0 ..< 1_600])

        // 4-frame alternating speech/silence/speech/silence: required=2, min(4, 2)=2 rejects
        // 1-frame isolated pulses (kills G11).
        let alternating4 = constFrames(1, db: -30)
            + constFrames(1, db: -60)
            + constFrames(1, db: -30)
            + constFrames(1, db: -60)
        let dAlt4 = QwenSpeechGate.decide(alternating4)
        #expect(dAlt4.requiredFrames == 2)
        #expect(dAlt4.speechFrames == 0)
        #expect(QwenSpeechGate.chunks(alternating4).isEmpty)

        // Short recording with floor -70 dBFS and 10 frames at -55 dBFS (> floor + 6 dB, but
        // below absoluteDB -50 dBFS): must still produce 0 requests (kills G8).
        let shortBelowAbsolute = constFrames(10, db: -70) + constFrames(10, db: -55) + constFrames(10, db: -70)
        let dBelowAbs = QwenSpeechGate.decide(shortBelowAbsolute)
        #expect(dBelowAbs.speechFrames == 0)
        #expect(QwenSpeechGate.chunks(shortBelowAbsolute).isEmpty)
    }

    @Test("HW18: QwenContextEchoGuard detects verbatim full-chunk and trailing-sentence hotword echoes with zero false positives")
    func hw18EchoDetectionTrueAndFalsePositives() {
        let ctx4 = "Kafka, Consumer, Taipo, Taipo輸入法"
        let ctx2 = "Kafka, Consumer"

        // True positives: fullChunk
        #expect(QwenContextEchoGuard.detect(text: "Kafka, Consumer, Taipo, Taipo輸入法。", context: ctx4) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka，Consumer，Taipo，Taipo輸入法。", context: ctx4) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka, Consumer, Taipo.", context: ctx4) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Consumer，Taipo，Taipo輸入法。", context: ctx4) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "kafka consumer taipo", context: ctx4) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka, Consumer.", context: ctx2) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka、Consumer。", context: ctx2) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka; Consumer", context: ctx2) == .fullChunk)
        #expect(QwenContextEchoGuard.detect(text: "Kafka；Consumer", context: ctx2) == .fullChunk)

        // True positives: trailingSentence (covers 。, ！, ？, !, ?, \n)
        #expect(
            QwenContextEchoGuard.detect(
                text: "但是這一百筆我們是誰設定 max for records 啊？Kafka，Consumer，Taipo，Taipo輸入法。",
                context: ctx4
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "但是這一百筆我們是誰設定 max poll records 啊？Kafka, Consumer, Taipo, Taipo輸入法。",
                context: ctx4
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "今天天氣真好。Kafka，Consumer。",
                context: ctx2
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "今天天氣真好！Kafka, Consumer, Taipo。",
                context: ctx4
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "Nice work! Kafka, Consumer, Taipo.",
                context: ctx4
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "Are you ready? Kafka, Consumer, Taipo.",
                context: ctx4
            ) == .trailingSentence
        )
        #expect(
            QwenContextEchoGuard.detect(
                text: "今天天氣真好\nKafka, Consumer, Taipo。",
                context: ctx4
            ) == .trailingSentence
        )

        // False-positive controls: MUST return nil
        let negatives: [(String, String)] = [
            ("我用 Kafka Consumer 處理訊息。", ctx4),
            ("Kafka Consumer 掛掉了。", ctx4),
            ("我們今天改了 Kafka Consumer。", ctx4),
            ("請問 Kafka、Consumer 怎麼設定？", ctx4),
            ("Kafka, Consumer, Taipo 怎麼設定？", ctx4),  // starts with 3-term hotword list then real text (kills E12)
            ("Kafka, Consumer 怎麼設定", ctx4),            // starts with 2-term hotword list then real text (kills E12)
            ("KafkaConsumer", ctx4),                       // adjacent hotwords without separator
            ("KafkaConsumerTaipo", ctx4),                  // 3 adjacent hotwords without separator (kills E17)
            ("Kafka, ConsumerTaipo", ctx4),                // missing separator between later hotwords (kills E17)
            ("這是 Taipo 輸入法。", ctx4),
            ("Kafka Consumer。", ctx4),  // 2 terms without list comma
            ("Kafka Consumer", ctx2),   // 2 terms without list comma
            ("今天天氣真好。Kafka Consumer。", ctx2),  // trailing 2 terms without list comma
            ("Taipo輸入法。", ctx4),    // single hotword
            ("但是這一百筆我們是誰設定 max poll records 啊？", ctx4),
            ("Consumer, Kafka。", ctx4),  // out-of-order, not an ordered slice
            ("Kafka, Consumer, Taipo。", ""),  // empty context
            ("Kafka, Consumer。", "Kafka"),    // fewer than 2 context terms
            ("Kafka · Consumer · Taipo", ctx4),  // middle-dot separator is not a list separator (kills E18r)
            ("Kafka•Consumer•Taipo", ctx4),      // bullet separator is not a list separator (kills E18r)
        ]
        for (text, ctx) in negatives {
            #expect(QwenContextEchoGuard.detect(text: text, context: ctx) == nil, "false positive on \(text)")
        }
    }

    @Test("HW18: isStandaloneFiller and transcribeWithEchoRetry collapse noise-chunk fillers while preserving real speech")
    func hw18StandaloneFillerAndRetryBehavior() {
        #expect(QwenContextEchoGuard.isStandaloneFiller(""))
        #expect(QwenContextEchoGuard.isStandaloneFiller("。"))
        #expect(QwenContextEchoGuard.isStandaloneFiller("嗯。"))
        #expect(QwenContextEchoGuard.isStandaloneFiller(" 呃... "))
        #expect(QwenContextEchoGuard.isStandaloneFiller("欸！"))
        #expect(!QwenContextEchoGuard.isStandaloneFiller("嗯哼"))
        #expect(!QwenContextEchoGuard.isStandaloneFiller("Kafka Consumer"))

        let ctx = "Kafka, Consumer, Taipo, Taipo輸入法"

        // 1. fullChunk echo -> empty-context retry returns "嗯。" -> collapses to "".
        var retries = 0
        let noiseOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: ctx,
            initial: { "Kafka, Consumer, Taipo, Taipo輸入法。" },
            retryEmpty: { retries += 1; return "嗯。" }
        )
        #expect(retries == 1)
        #expect(noiseOut == "")

        // 2. fullChunk echo -> user genuinely spoke it, empty-context retry returns real speech -> preserved!
        retries = 0
        let realListOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: ctx,
            initial: { "Kafka, Consumer, Taipo。" },
            retryEmpty: { retries += 1; return "Kafka, Consumer, Taipo." }
        )
        #expect(retries == 1)
        #expect(realListOut == "Kafka, Consumer, Taipo.")

        // 3. trailingSentence echo -> retries with empty context and returns clean E2E retry text.
        retries = 0
        let trailOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: ctx,
            initial: { "但是這一百筆我們是誰設定 max for records 啊？Kafka，Consumer，Taipo，Taipo輸入法。" },
            retryEmpty: { retries += 1; return "但是這一百筆我們是誰設定 max poll records 啊？" }
        )
        #expect(retries == 1)
        #expect(trailOut == "但是這一百筆我們是誰設定 max poll records 啊？")

        // 3b. trailingSentence echo whose retry returns a standalone filler ("嗯。") MUST preserve it
        // rather than collapsing to "" like fullChunk (kills E10).
        retries = 0
        let trailFillerOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: ctx,
            initial: { "嗯？Kafka, Consumer, Taipo。" },
            retryEmpty: { retries += 1; return "嗯。" }
        )
        #expect(retries == 1)
        #expect(trailFillerOut == "嗯。")

        // 4. Normal speech containing hotwords -> NEVER calls retryEmpty.
        retries = 0
        let normalOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: ctx,
            initial: { "我用 Kafka Consumer 處理訊息。" },
            retryEmpty: { retries += 1; return "SHOULD NOT RUN" }
        )
        #expect(retries == 0)
        #expect(normalOut == "我用 Kafka Consumer 處理訊息。")

        // 5. Empty context -> NEVER calls retryEmpty even if text looks like a comma list.
        retries = 0
        let emptyCtxOut = QwenContextEchoGuard.transcribeWithEchoRetry(
            context: "",
            initial: { "Kafka, Consumer, Taipo。" },
            retryEmpty: { retries += 1; return "SHOULD NOT RUN" }
        )
        #expect(retries == 0)
        #expect(emptyCtxOut == "Kafka, Consumer, Taipo。")
    }
}
