import Foundation
import TaipoVoiceHelperProtocol

/// Available ASR backends (Spec 012 default Breeze, Spec 030 experimental SenseVoice, Spec 034
/// experimental Qwen3-ASR). The raw value is also the log label.
public enum VoiceEngine: String, Sendable, Equatable, CaseIterable {
    case breeze = "breeze-q5_0"
    case senseVoice = "sensevoice-int8"
    /// Spec 034 Behavior 1: only selectable under the Spec 030 experimental flag.
    case qwen3ASR = "qwen3-asr-0.6b-mlx4"
}

/// Output Chinese script profile when using SenseVoice-Small int8 (Spec 030 OD1).
public enum VoiceOutputScript: String, Sendable, Equatable, CaseIterable {
    case traditionalTW = "zh-TW"
    case simplifiedCN = "zh-CN"

    public var displayName: String {
        switch self {
        case .traditionalTW: "繁體中文（台灣，OpenCC）"
        case .simplifiedCN: "簡體中文（原生透傳）"
        }
    }
}

/// Lifecycle control for mutually exclusive voice recognizer backends (Spec 030 Z2, Z6).
public protocol ManagedSpeechRecognizer: SpeechRecognizer {
    func load() async throws
    func unload()
    func unloadAndWait() async
    /// Spec 031 Behavior 8, 11: one preview inference on 16 kHz mono samples. Same output as
    /// `transcribe`, but writes no per-call `recognitionEvent`. Engine-neutral: samples in, text out.
    func previewTranscribe(_ samples: [Float]) async throws -> String
    /// Spec 034 Behavior 5: one preview, or `.gated` when the engine's gate finds no speech and sends
    /// nothing. Engines without a gate run `previewTranscribe`.
    func previewOutcome(_ samples: [Float]) async throws -> VoicePreviewOutcome
    /// Spec 034 QW32: the helper is launched and `ready` has not come back yet. Never blocks. Only
    /// Qwen reports it; every other engine is false.
    var isStartingHelper: Bool { get }
    /// Spec 034 QW32: helper launches begun so far, counted when a launch starts. Never blocks. Only
    /// Qwen counts; every other engine is 0.
    var helperLaunches: Int { get }
    /// Spec 045 (OD2=A): reconcile live backend with updated configuration (e.g., unload warm Qwen
    /// helper only when its formatted hotwords context changed).
    func refreshConfiguration() async
}

public extension ManagedSpeechRecognizer {
    var isStartingHelper: Bool { false }
    var helperLaunches: Int { 0 }

    func refreshConfiguration() async {}

    func previewOutcome(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        .text(try await previewTranscribe(samples))
    }

    func unloadAndWait() async {
        unload()
    }

    func previewTranscribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples)
    }
}

/// Non-PII structured log formatting and home-path redaction for voice diagnostics (Spec 030 Z12).
public enum VoicePrivacyLog {
    private static let absUserRegex = try! NSRegularExpression(pattern: #"/Users/[A-Za-z0-9._-]+/"#)

    public static func redactHomePath(_ text: String) -> String {
        var result = text
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #else
        let home = NSHomeDirectory()
        #endif
        if !home.isEmpty && home != "/" {
            result = result.replacingOccurrences(of: home, with: "~")
        }
        let ns = result as NSString
        return absUserRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: "~/"
        )
    }

    /// The `error shown:` line the IME logs for an error bar; the message may carry a file path.
    public static func errorShownEvent(_ message: String) -> String {
        "error shown: \(redactHomePath(message))"
    }

    public static func switchEvent(from previous: VoiceEngine?, to next: VoiceEngine, enabled: Bool) -> String {
        let prevName = previous?.rawValue ?? "none"
        return "voice backend=\(next.rawValue) prev=\(prevName) enabled=\(enabled) event=switch"
    }

    public static func lifecycleEvent(backend: VoiceEngine, action: String, loadMs: Double? = nil) -> String {
        if let loadMs {
            return String(format: "voice backend=%@ event=%@ ms=%.1f", backend.rawValue, action, loadMs)
        }
        return "voice backend=\(backend.rawValue) event=\(action)"
    }

    /// Spec 033 Behavior 11: the helper's pid and cold-start time; nothing else.
    public static func helperLaunchEvent(pid: Int32, launchMs: Double, backend: VoiceEngine = .senseVoice) -> String {
        String(format: "voice backend=%@ event=helper_launch pid=%d ms=%.1f", backend.rawValue, pid, launchMs)
    }

    /// Spec 033 Behavior 11: why the helper ended and how (`exit:<code>`, `signal:<n>` or, when it
    /// never started, `errno:<n>`). No text, audio or path.
    public static func helperExitEvent(pid: Int32?, reason: String, status: String,
                                       backend: VoiceEngine = .senseVoice) -> String {
        let pidField = pid.map { " pid=\($0)" } ?? ""
        return "voice backend=\(backend.rawValue) event=helper_exit reason=\(reason)\(pidField) status=\(status)"
    }

    /// Spec 034 Behavior 13: one line per Qwen final: the Spec 030 fields plus the number of chunks
    /// sent and the gate result. Never text, audio or a path.
    public static func qwenRecognitionEvent(script: VoiceOutputScript?, elapsedMs: Double, chars: Int,
                                            chunks: Int, speech: Bool, error: Bool = false) -> String {
        recognitionEvent(backend: .qwen3ASR, script: script, elapsedMs: elapsedMs, chars: chars, error: error)
            + " chunks=\(chunks) vad=\(speech ? "speech" : "rejected")"
    }

    /// Spec 031 Behavior 11: counters and timings only; never preview or final text. Spec 034
    /// Behavior 13 adds the gate skips for Qwen only, so the other engines' line is unchanged.
    public static func previewSummary(backend: VoiceEngine, _ summary: VoicePreviewSummary) -> String {
        String(
            format: "voice backend=%@ event=preview_summary runs=%d skips=%d p50_ms=%.1f max_ms=%.1f max_window_s=%.2f errors=%d",
            backend.rawValue, summary.runs, summary.skips, summary.p50Ms, summary.maxMs,
            summary.maxWindowSeconds, summary.errors
        ) + (backend == .qwen3ASR ? " vad_skips=\(summary.gated)" : "")
    }

    public static func recognitionEvent(
        backend: VoiceEngine,
        script: VoiceOutputScript?,
        elapsedMs: Double,
        chars: Int,
        error: Bool = false
    ) -> String {
        let scriptTag = script?.rawValue ?? "none"
        return String(
            format: "voice backend=%@ script=%@ ms=%.1f chars=%d error=%@",
            backend.rawValue,
            scriptTag,
            elapsedMs,
            chars,
            error ? "true" : "false"
        )
    }
}

public extension VoiceSettings {
    static let experimentalSenseVoiceKey = "voiceExperimentalSenseVoice"
    static let outputScriptKey = "voiceOutputScript"

    static let senseVoiceModelDirName = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
    static let senseVoiceModelFileName = "model.int8.onnx"
    static let senseVoiceTokensFileName = "tokens.txt"
    static let sherpaRuntimeDirName = "sherpa-onnx-v2.0.3-osx-arm64"
    /// Spec 034 Behavior 1: which experimental engine the flag selects (`VoiceEngine` raw value).
    /// Absent or unknown means SenseVoice, so Spec 030 behaviour is unchanged.
    static let experimentalEngineKey = "voiceExperimentalEngine"
    /// Spec 034 Behavior 15: `models/<this>`; the weights measured in Stage 0.
    static let qwenModelDirName = "mlx-community-Qwen3-ASR-0.6B-4bit"

    static var qwenModelDirectory: URL {
        qwenModelDirectory(modelsRoot: modelDirectory)
    }

    static func qwenModelDirectory(modelsRoot: URL) -> URL {
        modelsRoot.appendingPathComponent(qwenModelDirName)
    }

    /// Spec 034 Stage 5 (D3): `models/<QwenModelFiles.audio8DirectoryName>` when it passes the file
    /// check, else the 4-bit directory. Resolved at each helper launch, so a new directory is used
    /// from the next launch on.
    static func qwenActiveModelDirectory(modelsRoot: URL = modelDirectory) -> URL {
        QwenModelFiles.preferredDirectory(fourBit: qwenModelDirectory(modelsRoot: modelsRoot),
                                          audio8: modelsRoot.appendingPathComponent(QwenModelFiles.audio8DirectoryName))
    }

    /// Read by `mlx-audio-swift` v0.2.1 `Qwen3ASRModel.fromModelDirectory`, plus at least one
    /// `.safetensors` file (Spec 034 Behavior 15). One list, shared with TaipoQwenHelper.
    static let qwenRequiredModelFiles = QwenModelFiles.required

    /// Spec 034 Behavior 15: file names missing from the Qwen model directory (`*.safetensors` when
    /// no weights file is there). Names only, never a path.
    static func missingQwenModelFiles(directory: URL = qwenActiveModelDirectory()) -> [String] {
        QwenModelFiles.missing(in: directory)
    }

    /// Spec 034 Behavior 15: what the settings app shows for Qwen3-ASR.
    enum QwenModelReadiness: Equatable {
        case ready
        case missing([String])
        /// The library writes `tokenizer.json` into the model directory on the first load, and the
        /// helper removes a stale one there.
        case notWritable
    }

    /// Stage 5 (D3): the settings app checks the directory the next launch uses (the 8-bit one when it
    /// passes the file check, else the 4-bit one).
    static func qwenModelReadiness(modelsRoot: URL = modelDirectory) -> QwenModelReadiness {
        qwenModelReadiness(directory: qwenActiveModelDirectory(modelsRoot: modelsRoot))
    }

    static func qwenModelReadiness(directory: URL) -> QwenModelReadiness {
        let missing = missingQwenModelFiles(directory: directory)
        guard missing.isEmpty else { return .missing(missing) }
        return access(directory.path, W_OK) == 0 ? .ready : .notWritable
    }

    static func qwenStatusText(_ readiness: QwenModelReadiness) -> String {
        switch readiness {
        case .ready: return "已就緒（按需載入、閒置 120 秒卸載）"
        case let .missing(names): return "缺少：\(names.joined(separator: "、"))"
        case .notWritable: return "模型目錄不可寫入（第一次載入要寫入 tokenizer.json）"
        }
    }

    static var supportDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Taipo")
        #else
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Taipo")
        #endif
    }

    static var senseVoiceModelDirectory: URL {
        modelDirectory.appendingPathComponent(senseVoiceModelDirName)
    }

    static var senseVoiceModelURL: URL {
        senseVoiceModelDirectory.appendingPathComponent(senseVoiceModelFileName)
    }

    static var senseVoiceTokensURL: URL {
        senseVoiceModelDirectory.appendingPathComponent(senseVoiceTokensFileName)
    }

    static var sherpaRuntimeDirectory: URL {
        supportDirectory.appendingPathComponent("runtimes/\(sherpaRuntimeDirName)")
    }

    static var sherpaLibraryURL: URL {
        sherpaRuntimeDirectory.appendingPathComponent("lib/libsherpa-onnx-c-api.dylib")
    }

    static func postVoiceSettingsChanged() {
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
        #endif
    }

    static func isExperimentalSenseVoiceEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.bool(forKey: experimentalSenseVoiceKey) ?? false
    }

    static func setExperimentalSenseVoiceEnabled(
        _ value: Bool,
        in defaults: UserDefaults? = DecisionSettings.sharedDefaults,
        notify: () -> Void = postVoiceSettingsChanged
    ) {
        defaults?.set(value, forKey: experimentalSenseVoiceKey)
        notify()
    }

    static func selectedEngine(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> VoiceEngine {
        guard isExperimentalSenseVoiceEnabled(in: defaults) else { return .breeze }
        return experimentalEngine(in: defaults)
    }

    /// Spec 034 Behavior 1: the engine the experimental flag uses (SenseVoice or Qwen3-ASR), whether
    /// or not the flag is on. Absent or unknown means SenseVoice.
    static func experimentalEngine(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> VoiceEngine {
        defaults?.string(forKey: experimentalEngineKey) == VoiceEngine.qwen3ASR.rawValue ? .qwen3ASR : .senseVoice
    }

    /// Settings app: pick the experimental engine. Breeze is not an experimental engine and is ignored.
    static func setExperimentalEngine(
        _ engine: VoiceEngine,
        in defaults: UserDefaults? = DecisionSettings.sharedDefaults,
        notify: () -> Void = postVoiceSettingsChanged
    ) {
        guard engine != .breeze else { return }
        defaults?.set(engine.rawValue, forKey: experimentalEngineKey)
        notify()
    }

    /// Unified Settings picker helper: selects `.breeze`, `.senseVoice`, or `.qwen3ASR`
    /// while preserving the underlying `experimentalSenseVoiceKey` + `experimentalEngineKey`
    /// defaults and posting one `VoiceSettings.changed` notification.
    static func selectEngine(
        _ engine: VoiceEngine,
        in defaults: UserDefaults? = DecisionSettings.sharedDefaults,
        notify: () -> Void = postVoiceSettingsChanged
    ) {
        switch engine {
        case .breeze:
            defaults?.set(false, forKey: experimentalSenseVoiceKey)
        case .senseVoice, .qwen3ASR:
            defaults?.set(engine.rawValue, forKey: experimentalEngineKey)
            defaults?.set(true, forKey: experimentalSenseVoiceKey)
        }
        notify()
    }

    /// Concise one-line summary for the Settings "目前生效引擎" overview.
    static func activeEngineSummary(
        enabled: Bool,
        engine: VoiceEngine,
        breezeInstalled: Bool,
        senseVoiceMissing: [String],
        qwenReadiness: QwenModelReadiness
    ) -> String {
        guard enabled else { return "已關閉" }
        switch engine {
        case .qwen3ASR:
            return qwenReadiness == .ready
                ? "Qwen3-ASR-0.6B（MLX 4-bit，按需啟動）"
                : "Qwen3-ASR-0.6B（\(qwenStatusText(qwenReadiness))）"
        case .senseVoice:
            return senseVoiceMissing.isEmpty
                ? "SenseVoice-Small int8（按需啟動）"
                : "SenseVoice-Small int8（缺少元件）"
        case .breeze:
            return breezeInstalled ? "Breeze-ASR-25 q5_0" : "Breeze-ASR-25（未安裝）"
        }
    }

    static func outputScript(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> VoiceOutputScript {
        guard let raw = defaults?.string(forKey: outputScriptKey),
              let parsed = VoiceOutputScript(rawValue: raw) else {
            return .traditionalTW
        }
        return parsed
    }

    static func setOutputScript(
        _ script: VoiceOutputScript,
        in defaults: UserDefaults? = DecisionSettings.sharedDefaults,
        notify: () -> Void = postVoiceSettingsChanged
    ) {
        defaults?.set(script.rawValue, forKey: outputScriptKey)
        notify()
    }

    static func isSenseVoiceInstalled(
        libraryURL: URL = sherpaLibraryURL,
        modelURL: URL = senseVoiceModelURL,
        tokensURL: URL = senseVoiceTokensURL
    ) -> Bool {
        missingSenseVoiceComponents(libraryURL: libraryURL, modelURL: modelURL, tokensURL: tokensURL).isEmpty
    }

    static func missingSenseVoiceComponents(
        libraryURL: URL = sherpaLibraryURL,
        modelURL: URL = senseVoiceModelURL,
        tokensURL: URL = senseVoiceTokensURL
    ) -> [String] {
        let fm = FileManager.default
        var missing: [String] = []
        if !fm.fileExists(atPath: libraryURL.path) { missing.append(libraryURL.lastPathComponent) }
        if !fm.fileExists(atPath: modelURL.path) { missing.append(modelURL.lastPathComponent) }
        if !fm.fileExists(atPath: tokensURL.path) { missing.append(tokensURL.lastPathComponent) }
        return missing
    }
}
