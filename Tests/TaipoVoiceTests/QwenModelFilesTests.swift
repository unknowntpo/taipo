import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 034 Stage 2 verifier follow-up (B1 and the surviving mutants): the Qwen model directory
// rules (`QwenModelFiles`, shared with TaipoQwenHelper), the settings readiness, and static pins on
// the helper source, install-ime.sh, the IME wiring and the taipo-asr-preview units. All fixtures are
// synthetic; no real model, audio or text.

// `repoRoot` is VoiceHelperProtocolTests.swift's.

private func source(_ path: String) throws -> String {
    try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
}

/// Code only: `//` comments may name forbidden calls.
private func codeOnly(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
        line.range(of: "//").map { line[..<$0.lowerBound] } ?? line[...]
    }.joined(separator: "\n")
}

/// A temporary directory holding a fake Qwen model directory. Removed on deinit (permissions restored).
private final class ModelDir {
    let root: URL
    let model: URL

    init(files: [String] = ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "model.safetensors"]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-034-files-\(UUID().uuidString)")
        model = root.appendingPathComponent("mlx-community-Qwen3-ASR-0.6B-4bit")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        for name in files { try Data([1]).write(to: model.appendingPathComponent(name)) }
    }

    func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: model.appendingPathComponent(name))
    }

    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: model.appendingPathComponent(name).path) }

    deinit {
        chmod(model.path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }
}

/// The head of the `tokenizer.json` that `mlx-audio-swift` 0.2.1 writes without `tokenizer_config.json`.
private let staleTokenizer = """
{
  "version": "1.0",
  "truncation": null,
  "padding": null,
  "added_tokens": [],
  "normalizer": {"type": "NFC"},
  "model": {"type": "BPE", "vocab": {}}
}
"""

/// The same head with the added tokens `tokenizer_config.json` provides.
private let goodTokenizer = """
{
  "version": "1.0",
  "truncation": null,
  "padding": null,
  "added_tokens": [{"id":151643,"content":"<|endoftext|>","single_word":false,"lstrip":false,"rstrip":false,"normalized":false,"special":true}],
  "normalizer": {"type": "NFC"},
  "model": {"type": "BPE", "vocab": {}}
}
"""

@Suite("Spec 034 Stage 2 verifier follow-up: Qwen model files")
struct QwenModelFilesTests {
    // MARK: B1: the required list

    @Test("QW10, Behavior 15: the required Qwen model files are config.json, vocab.json, merges.txt, tokenizer_config.json and a .safetensors file, one list for the IME pre-check, the settings app and TaipoQwenHelper")
    func requiredListIncludesTokenizerConfig() throws {
        let literal = ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json"]
        #expect(QwenModelFiles.required == literal)
        #expect(VoiceSettings.qwenRequiredModelFiles == literal)
        #expect(Qwen3ASRRecognizer.requiredModelFiles == literal)
        let dir = try ModelDir(files: ["config.json", "vocab.json", "merges.txt", "model.safetensors"])
        #expect(VoiceSettings.missingQwenModelFiles(directory: dir.model) == ["tokenizer_config.json"])
        #expect(QwenModelFiles.missing(in: dir.model) == ["tokenizer_config.json"])
        #expect(throws: SenseVoiceFailure.missingModelFiles([dir.model.appendingPathComponent("tokenizer_config.json").path])) {
            try Qwen3ASRRecognizer.checkModel(dir.model)
        }
        // Positive control: the complete directory passes all three.
        try Data([1]).write(to: dir.model.appendingPathComponent("tokenizer_config.json"))
        #expect(VoiceSettings.missingQwenModelFiles(directory: dir.model).isEmpty)
        #expect(QwenModelFiles.missing(in: dir.model).isEmpty)
        try Qwen3ASRRecognizer.checkModel(dir.model)
        // The helper uses the shared list, not its own copy.
        let helper = codeOnly(try source("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"))
        #expect(!helper.contains("requiredModelFiles") && !helper.contains(#""merges.txt""#))
    }

    @Test("QW10: the IME pre-check names a missing tokenizer_config.json by file name only, without a path, before any helper launch")
    func missingTokenizerConfigIsReadable() async throws {
        let dir = try ModelDir(files: ["config.json", "vocab.json", "merges.txt", "model.safetensors"])
        let never = VoiceHelperConfiguration(executableURL: dir.root.appendingPathComponent("no-helper"))
        let rec = Qwen3ASRRecognizer(modelDirectory: dir.model, helper: never, outputScriptProvider: { .simplifiedCN },
                                     converterProvider: { .empty }, scheduleIdle: { _, _ in {} })
        do {
            // 90 speech-level frames, then 10 quiet ones, so the gate sends a chunk (QwenRecognizerTests' shortSpeech).
            var samples: [Float] = []
            for (frames, db) in [(90, -30.0), (10, -80.0)] {
                let a = Float(pow(10, db / 20))
                for i in 0 ..< frames * 320 { samples.append(i % 2 == 0 ? a : -a) }
            }
            _ = try await rec.transcribe(samples)
            Issue.record("expected a missing-model error")
        } catch {
            #expect(error as? Qwen3ASRFailure == .missingModel(["tokenizer_config.json"]))
            let text = error.localizedDescription
            #expect(text.contains("tokenizer_config.json") && !text.contains("/"), "\(text)")
        }
    }

    // MARK: B1: the stale tokenizer.json rule

    @Test("Behavior 15: a tokenizer.json with empty added_tokens (written without tokenizer_config.json) is stale and is removed before the library runs; a good one, an absent one and other files stay")
    func staleTokenizerIsDiscarded() throws {
        let dir = try ModelDir()
        #expect(!QwenModelFiles.isStaleTokenizer(in: dir.model), "absent")
        #expect(QwenModelFiles.discardStaleTokenizer(in: dir.model))
        try dir.write("tokenizer.json", goodTokenizer)
        #expect(!QwenModelFiles.isStaleTokenizer(in: dir.model))
        #expect(QwenModelFiles.discardStaleTokenizer(in: dir.model))
        #expect(dir.has("tokenizer.json"), "a good tokenizer.json stays")
        try dir.write("tokenizer.json", staleTokenizer)
        #expect(QwenModelFiles.isStaleTokenizer(in: dir.model))
        // Whitespace does not matter.
        try dir.write("tokenizer.json", staleTokenizer.replacingOccurrences(of: "\"added_tokens\": []", with: "\"added_tokens\":[ \n ]"))
        #expect(QwenModelFiles.isStaleTokenizer(in: dir.model))
        #expect(QwenModelFiles.discardStaleTokenizer(in: dir.model))
        #expect(!dir.has("tokenizer.json"))
        #expect(QwenModelFiles.missing(in: dir.model).isEmpty, "only tokenizer.json is removed")
    }

    @Test("Behavior 15: a stale tokenizer.json in a read-only model directory cannot be removed, and the helper then answers loadFailed instead of loading it")
    func staleTokenizerInReadOnlyDirectory() throws {
        let dir = try ModelDir()
        try dir.write("tokenizer.json", staleTokenizer)
        #expect(chmod(dir.model.path, 0o555) == 0)
        #expect(!QwenModelFiles.discardStaleTokenizer(in: dir.model))
        #expect(dir.has("tokenizer.json"))
        let helper = codeOnly(try source("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"))
        let guardLine = try #require(helper.range(of: "guard QwenModelFiles.discardStaleTokenizer(in: directory) else {"))
        #expect(helper[guardLine.upperBound...].prefix(120).contains(".error(.loadFailed)"))
    }

    // MARK: Settings readiness

    @Test("Behavior 15: the settings app shows 已就緒 only when every model file is there and the model directory is writable; a missing file or a read-only directory is named")
    func settingsReadiness() throws {
        let dir = try ModelDir()
        #expect(VoiceSettings.qwenModelReadiness(directory: dir.model) == .ready)
        #expect(VoiceSettings.qwenStatusText(.ready).hasPrefix("已就緒"))
        try FileManager.default.removeItem(at: dir.model.appendingPathComponent("tokenizer_config.json"))
        let missing = VoiceSettings.qwenModelReadiness(directory: dir.model)
        #expect(missing == .missing(["tokenizer_config.json"]))
        #expect(VoiceSettings.qwenStatusText(missing) == "缺少：tokenizer_config.json")
        try Data([1]).write(to: dir.model.appendingPathComponent("tokenizer_config.json"))
        #expect(chmod(dir.model.path, 0o555) == 0)
        let readOnly = VoiceSettings.qwenModelReadiness(directory: dir.model)
        #expect(readOnly == .notWritable)
        #expect(!VoiceSettings.qwenStatusText(readOnly).contains("已就緒"))
        #expect(!VoiceSettings.qwenStatusText(readOnly).contains("/"))
        // A directory that does not exist lists every file, not "not writable".
        let absent = dir.root.appendingPathComponent("absent")
        #expect(VoiceSettings.qwenModelReadiness(directory: absent)
            == .missing(["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "*.safetensors"]))
        // The settings app shows exactly this text (VoiceSection.swift is an executable target).
        let ui = codeOnly(try source("Sources/TaipoSettingsApp/VoiceSection.swift"))
        #expect(ui.components(separatedBy: "qwenReadiness = VoiceSettings.qwenModelReadiness()").count == 3, "initial value and refresh")
        #expect(ui.contains("var qwenStatus: String { VoiceSettings.qwenStatusText(qwenReadiness) }"))
        #expect(!ui.contains("qwenMissing"))
    }

    // MARK: Surviving helper mutants (static pins on TaipoQwenHelper/main.swift)

    @Test("QW27: the TaipoQwenHelper source writes nothing outside response frames: no fputs, fwrite, fprintf, stderr, stdout, FileHandle, Data or String write, createFile, fopen")
    func helperWritesNoFiles() throws {
        let dir = repoRoot.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        #expect(!files.isEmpty)
        for name in files {
            let code = codeOnly(try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
            for banned in ["fputs", "fwrite", "fprintf", "dprintf", "stderr", "stdout", "FileHandle", ".write(",
                           "write(toFile", "createFile", "fopen", "FileManager"] {
                #expect(!code.contains(banned), "\(banned) in \(name)")
            }
        }
        // Positive control: the same scan finds each call in a line that has it.
        #expect(codeOnly(#"try? text.write(toFile: p, atomically: true, encoding: .utf8)"#).contains(".write("))
        #expect(codeOnly(#"fputs("x", stderr)"#).contains("fputs"))
        #expect(!codeOnly("// fputs is banned").contains("fputs"))
    }

    @Test("Behavior 3, 9, 15, QW42: TaipoQwenHelper checks the model files, then removes a stale tokenizer.json, then reads the weight sizes, then sets the shader path GPU.metallib and the cache limit, then loads (memoryLimit is set by QwenWeights from the weight sizes); it recognises in the language from load, never a literal")
    func helperLoadOrderAndLanguage() throws {
        let code = codeOnly(try source("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"))
        func at(_ needle: String) throws -> String.Index { try #require(code.range(of: needle), "\(needle)").lowerBound }
        let shaders = try at("let shaders = QwenModelFiles.metallibURL(executablePath: CommandLine.arguments[0])")
        let shaderGuard = try at("guard exists(shaders.path) else {")
        let files = try at("guard QwenModelFiles.missing(in: directory).isEmpty else {")
        let stale = try at("guard QwenModelFiles.discardStaleTokenizer(in: directory) else {")
        let sizes = try at("guard let bytes = QwenModelFiles.weightBytes(files: files) else {")
        let metallib = try at("GPU.metallib = shaders")
        let load = try at("weights = try await QwenWeights.load(directory: directory, files: files, bytes: bytes,")
        #expect(shaders < shaderGuard && shaderGuard < files && files < stale && stale < sizes
            && sizes < metallib && metallib < load)
        #expect(code.contains("audioEncoder: request.audioEncoder"))
        #expect(code[sizes...].prefix(160).contains(".error(.loadFailed)"))
        #expect(code[files...].prefix(160).contains(".error(.missingModelFiles)"))
        #expect(code[shaderGuard...].prefix(160).contains(".error(.missingRuntime)"))
        // Stage 5 (D4): no fixed limit in main.swift; QwenWeights sets it before evaluating.
        #expect(!code.contains("memoryLimit") && !code.contains("800_000_000"))
        #expect(!code.contains("fromModelDirectory"))
        // A voice request first makes sure the encoder is loaded.
        let encoder = try at("guard (try? weights.loadAudioEncoder()) != nil else {")
        let generate = try at("model.generate(audio: MLXArray(samples), language: language)")
        #expect(encoder < generate)
        // Behavior 9: the language comes from `load` (the IME sends Chinese), never a literal.
        #expect(code.contains("language = request.language"))
        #expect(code.components(separatedBy: "language:").count == 2, "one generate call")
        #expect(!code.contains(#"language: ""#))
    }

    @Test("QW42 (static): QwenWeights sets memoryLimit from the weight sizes before it evaluates anything, evaluates only the loaded weights (never the whole model), keeps the encoder pending for a decision-only start, and raises the limit before it evaluates the encoder; the library fallback runs only without tokenizer.json")
    func qwenWeightsOrder() throws {
        let code = codeOnly(try source("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/QwenWeights.swift"))
        func at(_ needle: String, from: String.Index? = nil) throws -> String.Index {
            try #require(code.range(of: needle, range: (from ?? code.startIndex) ..< code.endIndex), "\(needle)").lowerBound
        }
        let load = try at("static func load(")
        let limit = try at("Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: resident)", from: load)
        let firstEval = try at("eval(", from: load)
        #expect(load < limit && limit < firstEval)
        #expect(!code.contains("eval(model)"))
        #expect(code.contains("verify: [.noUnusedKeys, .shapeMismatch]"))
        let encoder = try at("func loadAudioEncoder() throws {")
        let update = try at("try model.update(parameters: ModuleParameters.unflattened(pending)", from: encoder)
        let raise = try at("Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: residentBytes)", from: encoder)
        let evalEncoder = try at("eval(Array(pending.values))", from: encoder)
        let clear = try at("Memory.clearCache()", from: encoder)
        #expect(update < raise && raise < evalEncoder && evalEncoder < clear)
        #expect(code.components(separatedBy: "fromModelDirectory(").count == 2, "only the library fallback")
        let main = codeOnly(try source("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"))
        let cache = try #require(main.range(of: "if QwenModelFiles.hasTokenizerCache(in: directory) {")).lowerBound
        let fallback = try #require(main.range(of: "weights = try await QwenWeights.libraryLoad(directory: directory, bytes: bytes)")).lowerBound
        #expect(cache < fallback)
    }

    @Test("Behavior 15: the shader path is <Contents>/Resources/TaipoQwenHelper.metallib for <Contents>/Helpers/TaipoQwenHelper, and install-ime.sh copies the shaders to exactly that name")
    func metallibPath() throws {
        let url = QwenModelFiles.metallibURL(executablePath: "/A/Taipo.app/Contents/Helpers/TaipoQwenHelper")
        #expect(url.path == "/A/Taipo.app/Contents/Resources/TaipoQwenHelper.metallib")
        #expect(QwenModelFiles.metallibName == "TaipoQwenHelper.metallib")
        let script = try source("scripts/install-ime.sh")
        #expect(script.contains(#""$APP/Contents/Resources/\#(QwenModelFiles.metallibName)""#))
    }

    // MARK: install-ime.sh and the IME

    @Test("Behavior 15: install-ime.sh copies the Qwen shaders once, after rm -rf of the old app and mkdir of Contents/Resources, so the copy survives")
    func installScriptShaderCopyOrder() throws {
        let script = try source("scripts/install-ime.sh")
        let copyLine = #"cp "$QWEN_PRODUCTS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$APP/Contents/Resources/TaipoQwenHelper.metallib""#
        #expect(script.components(separatedBy: copyLine).count == 2, "exactly one shader copy")
        let remove = try #require(script.range(of: #"rm -rf "$APP" "$SETTINGS""#)).lowerBound
        let mkdir = try #require(script.range(of: #"mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources""#)).lowerBound
        let copy = try #require(script.range(of: copyLine)).lowerBound
        #expect(remove < mkdir && mkdir < copy)
    }

    @Test("Behavior 1: the IME router asks VoiceSettings.selectedEngine(), which honours the experimental flag, never experimentalEngine() alone")
    func imeSelectedEngineHonoursFlag() throws {
        let ime = codeOnly(try source("Sources/TaipoIMEApp/main.swift"))
        let router = try #require(ime.range(of: "static let recognizer = VoiceRecognizerRouter("))
        #expect(ime[router.upperBound...].prefix(300).contains("selectedEngine: { VoiceSettings.selectedEngine() },"))
        #expect(!ime.contains("experimentalEngine()"))
    }

    // MARK: Units

    @Test("Spec 033/034 thresholds use MB = 10^6 B: taipo-asr-preview divides by 1,000,000, never 1,048,576")
    func previewUnitsAreDecimalMegabytes() throws {
        let code = codeOnly(try source("Sources/taipo-asr-preview/main.swift"))
        #expect(code.contains("let megabyte = 1_000_000.0"))
        #expect(!code.contains("1_048_576") && !code.contains("1048576"))
        #expect(code.contains("Double(usage.ru_maxrss) / megabyte"))
    }

    // MARK: The built helper (runs only when Packages/TaipoQwenHelper was built with xcodebuild)

    static let products = repoRoot.appendingPathComponent(".build/xcode-qwen/Build/Products/Release")
    static var helperBuilt: Bool {
        FileManager.default.isExecutableFile(atPath: products.appendingPathComponent("TaipoQwenHelper").path)
    }

    /// An app layout around a copy of the built helper; `shaders` false leaves the metallib out.
    private func installCopy(_ dir: ModelDir, shaders: Bool = true) throws -> URL {
        let contents = dir.root.appendingPathComponent("Taipo.app/Contents")
        let helpers = contents.appendingPathComponent("Helpers"), resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let helper = helpers.appendingPathComponent("TaipoQwenHelper")
        try FileManager.default.copyItem(at: Self.products.appendingPathComponent("TaipoQwenHelper"), to: helper)
        if shaders {
            try FileManager.default.copyItem(
                at: Self.products.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
                to: resources.appendingPathComponent("TaipoQwenHelper.metallib"))
        }
        return helper
    }

    private func loadFailure(_ helper: URL, _ dir: ModelDir) -> SenseVoiceFailure? {
        let request = VoiceHelperFrame.QwenLoadRequest(modelDirectory: dir.model.path, language: "Chinese",
                                                       cacheLimitBytes: 1_000_000_000)
        do {
            _ = try VoiceHelperBackend.launch(VoiceHelperConfiguration(executableURL: helper), load: .qwen(request), onLog: nil)
            return nil
        } catch let termination as SenseVoiceHelperTermination {
            return termination.failure
        } catch {
            return .loadFailed("unexpected \(error)")
        }
    }

    @Test("Behavior 15, QW10 (built TaipoQwenHelper): without tokenizer_config.json the helper answers missingModelFiles and writes no tokenizer.json; a stale tokenizer.json is removed before the library runs; without its shaders it answers missingRuntime",
          .enabled(if: QwenModelFilesTests.helperBuilt, "build Packages/TaipoQwenHelper with xcodebuild (install-ime.sh lines 28-30) first"))
    func builtHelperChecksModelBeforeLibrary() throws {
        // 1. tokenizer_config.json missing.
        let incomplete = try ModelDir(files: ["config.json", "vocab.json", "merges.txt", "model.safetensors"])
        let helper = try installCopy(incomplete)
        #expect(loadFailure(helper, incomplete) == .missingModelFiles([incomplete.model.path]))
        #expect(!incomplete.has("tokenizer.json"))
        // 2. A stale tokenizer.json: removed before the library reads config.json (a fake one here, so
        // the load itself fails after that).
        let stale = try ModelDir()
        try stale.write("tokenizer.json", staleTokenizer)
        let helper2 = try installCopy(stale)
        #expect(loadFailure(helper2, stale) == .loadFailed("語音子程序無法載入模型"))
        #expect(!stale.has("tokenizer.json"), "the stale tokenizer.json is gone")
        // Positive control: a good tokenizer.json stays.
        try stale.write("tokenizer.json", goodTokenizer)
        #expect(loadFailure(helper2, stale) == .loadFailed("語音子程序無法載入模型"))
        #expect(stale.has("tokenizer.json"))
        // 3. No shaders at <Contents>/Resources: missingRuntime, checked first.
        let noShaders = try ModelDir()
        #expect(loadFailure(try installCopy(noShaders, shaders: false), noShaders) == .loadFailed("語音子程序找不到執行環境"))
    }
}
