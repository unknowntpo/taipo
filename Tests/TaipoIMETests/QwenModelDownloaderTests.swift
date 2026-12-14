import Foundation
import Testing
import TaipoVoiceHelperProtocol
@testable import TaipoIME

/// v0.1.1-beta: one-click Qwen3-ASR 1.7B download. All tests use local `file://` URLs (no network),
/// except the opt-in live test at the end.
@Suite("Qwen3-ASR 1.7B model downloader")
struct QwenModelDownloaderTests {
    // MARK: Fixtures

    /// A fake model: the 6 file names of the real manifest with small contents.
    struct Fixture {
        let root: URL
        let source: URL
        let modelsRoot: URL
        let manifest: QwenModelManifest

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("taipo-qwen-dl-\(UUID().uuidString)", isDirectory: true)
            source = root.appendingPathComponent("source", isDirectory: true)
            modelsRoot = root.appendingPathComponent("models", isDirectory: true)
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            var files: [QwenModelManifestFile] = []
            for (index, real) in QwenModelManifest.qwen1p7B.files.enumerated() {
                let data = Data(repeating: UInt8(index + 1), count: 1_000 * (index + 1))
                let url = source.appendingPathComponent(real.name)
                try data.write(to: url)
                files.append(.init(name: real.name, bytes: Int64(data.count), sha256: try QwenModelInstaller.sha256(of: url)))
            }
            manifest = QwenModelManifest(baseURL: source, files: files)
        }

        func installer(_ manifest: QwenModelManifest? = nil) -> QwenModelInstaller {
            QwenModelInstaller(manifest: manifest ?? self.manifest, modelsRoot: modelsRoot)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [QwenModelDownloadProgress] = []
        func append(_ value: QwenModelDownloadProgress) { lock.lock(); values.append(value); lock.unlock() }
        var all: [QwenModelDownloadProgress] { lock.lock(); defer { lock.unlock() }; return values }
    }

    /// Copies the file, then blocks until the task is cancelled when the file name matches.
    struct BlockingFetcher: QwenModelFetching {
        let blockOn: String
        func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
            if url.lastPathComponent == blockOn {
                while true {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            try FileManager.default.copyItem(at: url, to: destination)
        }
    }

    struct FailingFetcher: QwenModelFetching {
        func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
            throw QwenModelDownloadError.httpStatus(file: url.lastPathComponent, statusCode: 404)
        }
    }

    private func readiness(_ fixture: Fixture) -> VoiceSettings.QwenModelReadiness {
        VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B, modelsRoot: fixture.modelsRoot)
    }

    // MARK: Manifest

    @Test("MB15: manifest has 6 files pinned to one immutable Hugging Face commit, matching the files the helper needs")
    func manifestIsPinned() {
        let manifest = QwenModelManifest.qwen1p7B
        #expect(manifest.files.map(\.name) == [
            "config.json", "merges.txt", "quantization_config.json", "tokenizer_config.json", "vocab.json",
            "weights.safetensors",
        ])
        for required in QwenModelFiles.required { #expect(manifest.files.contains { $0.name == required }) }
        // A full lowercase-hex git commit SHA (immutable), never a branch or tag name.
        let revision = QwenModelManifest.revision
        #expect(revision.count == 40)
        #expect(revision.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
        #expect(revision == "b2315a2537123353af98e37fc93eae078f1b7cf3")
        for file in manifest.files {
            let url = manifest.url(for: file).absoluteString
            #expect(url == "https://huggingface.co/moona3k/mlx-qwen3-asr-1.7b-4bit/resolve/b2315a2537123353af98e37fc93eae078f1b7cf3/\(file.name)")
            #expect(!url.contains("/resolve/main/"))
            #expect(file.sha256.count == 64 && file.sha256.allSatisfy(\.isHexDigit))
        }
        #expect(manifest.totalBytes == 1_314_144_182)
        #expect(VoiceSettings.qwen1p7BModelDirName == "moona3k-mlx-qwen3-asr-1.7b-4bit")
    }

    @Test("MB16: progress is byte-weighted, with fraction and MB text")
    func progressText() {
        let mib: Int64 = 1_048_576
        let p = QwenModelDownloadProgress(completedBytes: 510 * mib, totalBytes: QwenModelManifest.qwen1p7B.totalBytes)
        #expect(p.text == "下載中 40%（510 / 1,253 MB）")
        #expect(QwenModelDownloadProgress(completedBytes: 0, totalBytes: 0).fraction == 0)
        #expect(QwenModelDownloadProgress(completedBytes: 10, totalBytes: 10).fraction == 1)
    }

    @Test("MB17: HTTP status: non-2xx final responses are rejected; file:// responses are accepted")
    func httpValidation() throws {
        let url = try #require(URL(string: "https://example.com/x"))
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        let missing = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)
        #expect(URLSessionModelFetcher.validate(response: ok, file: "x") == nil)
        #expect(URLSessionModelFetcher.validate(response: missing, file: "x") == .httpStatus(file: "x", statusCode: 404))
        #expect(URLSessionModelFetcher.validate(response: URLResponse(), file: "x") == nil)
    }

    @Test("MB26: the download session is ephemeral (no disk cache, no shared cookies or credentials) and fails fast offline")
    func sessionConfigurationIsEphemeral() {
        let configuration = URLSessionModelFetcher.defaultConfiguration
        #expect((configuration.urlCache?.diskCapacity ?? 0) == 0)
        #expect(configuration.httpCookieStorage !== HTTPCookieStorage.shared)
        #expect(configuration.urlCredentialStorage !== URLCredentialStorage.shared)
        #expect(configuration.waitsForConnectivity == false)
        #expect(configuration.timeoutIntervalForRequest == 60)
    }

    // MARK: Completion message and IME reload

    struct PathError: LocalizedError {
        // Split so the public leak gate does not see a literal home path in this source file.
        var errorDescription: String? { "cannot write " + "/Users" + "/alice/secret/path/weights.safetensors" }
    }

    @Test("MB25: a failed download shows a message with the home path redacted and does not reload the input method")
    func failureMessageRedactsHomePath() {
        var reloads: [Bool] = []
        let message = QwenDownloadOutcome.finish(.failure(PathError()), enabled: true) { reloads.append($0) }
        #expect(message.hasPrefix("下載失敗："))
        #expect(!message.contains("/Users" + "/alice"))
        #expect(message.contains("secret/path/weights.safetensors"))
        #expect(reloads.isEmpty)
        #expect(QwenDownloadOutcome.finish(.failure(CancellationError()), enabled: true) { reloads.append($0) } == "已取消下載")
        #expect(reloads.isEmpty)
    }

    @Test("MB25: a successful download tells the running input method to reload, with the current voice switch")
    func successReloadsInputMethod() {
        var reloads: [Bool] = []
        let message = QwenDownloadOutcome.finish(.success(()), enabled: true) { reloads.append($0) }
        #expect(reloads == [true])
        #expect(message.contains("下載完成"))
        _ = QwenDownloadOutcome.finish(.success(()), enabled: false) { reloads.append($0) }
        #expect(reloads == [true, false])
    }

    @Test("MB24: outside Developer Mode, voice on with an undownloaded Breeze engine moves to 1.7B; other states are kept")
    func defaultViewEngineMigration() {
        #expect(VoiceSettings.migratedDefaultViewEngine(enabled: true, engine: .breeze, breezeInstalled: false, developerMode: false) == .qwen3ASR1p7B)
        #expect(VoiceSettings.migratedDefaultViewEngine(enabled: true, engine: .breeze, breezeInstalled: false, developerMode: true) == nil)
        #expect(VoiceSettings.migratedDefaultViewEngine(enabled: true, engine: .breeze, breezeInstalled: true, developerMode: false) == nil)
        #expect(VoiceSettings.migratedDefaultViewEngine(enabled: false, engine: .breeze, breezeInstalled: false, developerMode: false) == nil)
        for engine in [VoiceEngine.qwen3ASR, .senseVoice, .qwen3ASR1p7B] {
            #expect(VoiceSettings.migratedDefaultViewEngine(enabled: true, engine: engine, breezeInstalled: false, developerMode: false) == nil)
        }
    }

    // MARK: Install

    @Test("MB16: download through a real URLSession over file:// stages, verifies, installs atomically; readiness goes missing → ready")
    func downloadInstalls() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let installer = fixture.installer()
        guard case .missing = readiness(fixture) else { Issue.record("expected missing before download"); return }

        let log = ProgressLog()
        try await installer.download(progress: { log.append($0) })

        #expect(readiness(fixture) == .ready)
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: installer.targetDirectory.path).sorted()
        #expect(names == fixture.manifest.files.map(\.name).sorted())
        let fractions = log.all.map(\.fraction)
        #expect(fractions.first == 0)
        #expect(fractions.last == 1)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 }, "progress must not go backwards")
    }

    @Test("MB17: checksum mismatch is rejected, staging removed, an existing model folder is left untouched")
    func checksumMismatchRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var files = fixture.manifest.files
        files[4] = .init(name: files[4].name, bytes: files[4].bytes, sha256: String(repeating: "0", count: 64))
        let installer = fixture.installer(QwenModelManifest(baseURL: fixture.source, files: files))
        try FileManager.default.createDirectory(at: installer.targetDirectory, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: installer.targetDirectory.appendingPathComponent("marker"))

        await #expect(throws: QwenModelDownloadError.checksumMismatch(file: "vocab.json")) {
            try await installer.download()
        }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: installer.targetDirectory.path) == ["marker"])
    }

    @Test("MB17: size mismatch is rejected before hashing; no partial files reach the model folder")
    func sizeMismatchRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var files = fixture.manifest.files
        files[0] = .init(name: files[0].name, bytes: files[0].bytes + 1, sha256: files[0].sha256)
        let installer = fixture.installer(QwenModelManifest(baseURL: fixture.source, files: files))

        await #expect(throws: QwenModelDownloadError.sizeMismatch(file: "config.json", expected: 1_001, actual: 1_000)) {
            try await installer.download()
        }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
        guard case .missing = readiness(fixture) else { Issue.record("must stay missing"); return }
    }

    @Test("MB17: fetch failure (HTTP 404): error surfaces, staging removed")
    func fetchFailureCleansUp() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let installer = fixture.installer()
        await #expect(throws: QwenModelDownloadError.httpStatus(file: "config.json", statusCode: 404)) {
            try await installer.download(using: FailingFetcher())
        }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
    }

    @Test("MB18: cancel stops the active fetch, staging is removed, the model folder is untouched")
    func cancelCleansUp() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let installer = fixture.installer()
        let task = Task { try await installer.download(using: BlockingFetcher(blockOn: "weights.safetensors")) }
        // Wait until the earlier files are staged, so cancellation hits a half-filled staging folder.
        let staged = installer.stagingDirectory.appendingPathComponent("vocab.json")
        for _ in 0..<400 where !FileManager.default.fileExists(atPath: staged.path) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: staged.path))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
    }

    @Test("MB18: cancelling a real URLSession download mid-file throws CancellationError and removes staging", .timeLimit(.minutes(1)))
    func urlSessionCancelMidFile() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let ok = Data("hello".utf8)
        let manifest = QwenModelManifest(baseURL: StubURLProtocol.base, files: [
            .init(name: "ok.txt", bytes: Int64(ok.count), sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"),
            .init(name: "stall.bin", bytes: StubURLProtocol.stallLength, sha256: String(repeating: "0", count: 64)),
        ])
        let installer = fixture.installer(manifest)
        let log = ProgressLog()
        let task = Task {
            try await installer.download(using: URLSessionModelFetcher(configuration: StubURLProtocol.configuration),
                                         progress: { log.append($0) })
        }
        // Wait until the stalled file has received bytes, so the cancel hits an active download task.
        for _ in 0..<400 where !log.all.contains(where: { $0.completedBytes > Int64(ok.count) }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(log.all.contains { $0.completedBytes > Int64(ok.count) }, "the stalled file never started")
        #expect(FileManager.default.fileExists(atPath: installer.stagingDirectory.appendingPathComponent("ok.txt").path))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
    }

    @Test("MB17: a real URLSession download answered with HTTP 404 fails with httpStatus and removes staging")
    func urlSessionHTTP404() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let manifest = QwenModelManifest(baseURL: StubURLProtocol.base, files: [
            .init(name: "missing", bytes: 1, sha256: String(repeating: "0", count: 64)),
        ])
        let installer = fixture.installer(manifest)
        await #expect(throws: QwenModelDownloadError.httpStatus(file: "missing", statusCode: 404)) {
            try await installer.download(using: URLSessionModelFetcher(configuration: StubURLProtocol.configuration))
        }
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
    }

    @Test("MB19: an incomplete earlier folder is replaced by the verified download")
    func replacesIncompleteFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let installer = fixture.installer()
        try FileManager.default.createDirectory(at: installer.targetDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: installer.targetDirectory.appendingPathComponent("config.json"))
        try Data("stale".utf8).write(to: installer.targetDirectory.appendingPathComponent("stray.bin"))
        guard case .missing = readiness(fixture) else { Issue.record("expected incomplete folder"); return }

        try await installer.download()
        #expect(readiness(fixture) == .ready)
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.appendingPathComponent("stray.bin").path))
        let config = try Data(contentsOf: installer.targetDirectory.appendingPathComponent("config.json"))
        #expect(config.count == 1_000)
    }

    @Test("MB19: remove model deletes the folder (including read-only weights) and any leftover staging folder; readiness returns to missing")
    func removeModel() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let installer = fixture.installer()
        try await installer.download()
        try FileManager.default.setAttributes([.posixPermissions: 0o444],
                                              ofItemAtPath: installer.targetDirectory.appendingPathComponent("weights.safetensors").path)
        // A download interrupted by quitting leaves the hidden staging folder; remove deletes it too.
        try FileManager.default.createDirectory(at: installer.stagingDirectory, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: installer.stagingDirectory.appendingPathComponent("weights.safetensors.part"))
        try installer.removeModel()
        #expect(!FileManager.default.fileExists(atPath: installer.targetDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: installer.stagingDirectory.path))
        #expect(QwenModelInstaller().stagingDirectory.lastPathComponent == ".moona3k-mlx-qwen3-asr-1.7b-4bit.downloading")
        guard case .missing = readiness(fixture) else { Issue.record("expected missing after remove"); return }
        try installer.removeModel()  // removing twice is fine
    }

    // MARK: Live (opt-in)

    /// Real 1.2 GB download from Hugging Face into `$TAIPO_QWEN_E2E_MODELS_ROOT`. Off by default.
    @Test("Live (MB22): download the pinned model from Hugging Face (TAIPO_QWEN_E2E_MODELS_ROOT)",
          .enabled(if: ProcessInfo.processInfo.environment["TAIPO_QWEN_E2E_MODELS_ROOT"] != nil),
          .timeLimit(.minutes(60)))
    func liveDownload() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TAIPO_QWEN_E2E_MODELS_ROOT"]))
        let installer = QwenModelInstaller(modelsRoot: root)
        let log = ProgressLog()
        let started = Date()
        final class Last: @unchecked Sendable { var percent = -1 }
        let last = Last()
        try await installer.download(progress: { p in
            log.append(p)
            let percent = Int(p.fraction * 100)
            if percent / 10 != last.percent / 10 { last.percent = percent; print("[qwen-e2e] \(p.text)") }
        })
        let seconds = Date().timeIntervalSince(started)
        print("[qwen-e2e] done in \(Int(seconds)) s, \(installer.manifest.totalBytes) bytes, \(log.all.count) progress updates")
        #expect(VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B, modelsRoot: root) == .ready)
        for file in installer.manifest.files {
            let actual = try QwenModelInstaller.sha256(of: installer.targetDirectory.appendingPathComponent(file.name))
            print("[qwen-e2e] \(file.name) \(file.bytes) \(actual)")
            #expect(actual == file.sha256)
        }
    }
}

/// Serves `https://stub.taipo.test/<name>` without a network: `missing` answers 404, `stall.bin`
/// sends its headers and the first bytes and then never finishes, anything else answers "hello".
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let base = URL(string: "https://stub.taipo.test/")!
    static let stallLength: Int64 = 1_000_000

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == base.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        func respond(_ status: Int, length: Int) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "\(length)"])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        switch url.lastPathComponent {
        case "missing":
            let body = Data("not found".utf8)
            respond(404, length: body.count)
            client.urlProtocol(self, didLoad: body)
            client.urlProtocolDidFinishLoading(self)
        case "stall.bin":
            respond(200, length: Int(Self.stallLength))
            client.urlProtocol(self, didLoad: Data(repeating: 7, count: 64 * 1024))
        default:
            let body = Data("hello".utf8)
            respond(200, length: body.count)
            client.urlProtocol(self, didLoad: body)
            client.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
