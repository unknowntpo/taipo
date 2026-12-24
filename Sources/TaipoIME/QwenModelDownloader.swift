// v0.1.1-beta: one-click download of the Qwen3-ASR 1.7B 4-bit voice model (about 1.2 GB) into
// `~/Library/Application Support/Taipo/models/moona3k-mlx-qwen3-asr-1.7b-4bit/`.
// Every file is pinned to one immutable Hugging Face commit and checked by size and SHA-256 before the
// folder is moved into place, so the live model folder never holds a partial or corrupted file.
import CryptoKit
import Foundation

/// One pinned file of the model folder.
public struct QwenModelManifestFile: Equatable, Sendable {
    public let name: String
    public let bytes: Int64
    public let sha256: String

    public init(name: String, bytes: Int64, sha256: String) {
        self.name = name
        self.bytes = bytes
        self.sha256 = sha256.lowercased()
    }
}

/// The pinned download: where the files come from and what each must be.
public struct QwenModelManifest: Equatable, Sendable {
    public let baseURL: URL
    public let files: [QwenModelManifestFile]

    public init(baseURL: URL, files: [QwenModelManifestFile]) {
        self.baseURL = baseURL
        self.files = files
    }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    public func url(for file: QwenModelManifestFile) -> URL {
        baseURL.appendingPathComponent(file.name)
    }

    /// `moona3k/mlx-qwen3-asr-1.7b-4bit` (Apache-2.0) at commit `b2315a25…` (2026-09-19). Sizes and
    /// SHA-256 values were checked against that commit and against a working local copy.
    public static let repo = "moona3k/mlx-qwen3-asr-1.7b-4bit"
    public static let revision = "b2315a2537123353af98e37fc93eae078f1b7cf3"

    public static let qwen1p7B = QwenModelManifest(
        baseURL: URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/")!,
        files: [
            .init(name: "config.json", bytes: 6_194,
                  sha256: "2e74a751548b8ad7d7526d29365ad8144c345d8b412b1152d25dc6698452712f"),
            .init(name: "merges.txt", bytes: 1_671_853,
                  sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
            .init(name: "quantization_config.json", bytes: 60,
                  sha256: "067339b858243ad9d5e22764b3b82c759a765c9f0aadfe4939d0c233f15b9e7d"),
            .init(name: "tokenizer_config.json", bytes: 12_487,
                  sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
            .init(name: "vocab.json", bytes: 2_776_833,
                  sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
            .init(name: "weights.safetensors", bytes: 1_309_676_755,
                  sha256: "5c9177b6fc67851d3c1af234ab8bd9d240faf07d08499bf3e751257d1ec88c5f"),
        ]
    )
}

/// Aggregate, byte-weighted download progress.
public struct QwenModelDownloadProgress: Equatable, Sendable {
    public let completedBytes: Int64
    public let totalBytes: Int64

    public init(completedBytes: Int64, totalBytes: Int64) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }

    /// 0.0 ... 1.0.
    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
    }

    /// For example `下載中 42%（510 / 1,249 MB）` (MB = 1,048,576 bytes).
    public var text: String {
        let mb = { (bytes: Int64) in (bytes / 1_048_576).formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US"))) }
        return "下載中 \(Int(fraction * 100))%（\(mb(completedBytes)) / \(mb(totalBytes)) MB）"
    }
}

public enum QwenModelDownloadError: LocalizedError, Equatable, Sendable {
    case httpStatus(file: String, statusCode: Int)
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    case checksumMismatch(file: String)

    public var errorDescription: String? {
        switch self {
        case let .httpStatus(file, code): "伺服器回應 HTTP \(code)（\(file)）"
        case let .sizeMismatch(file, _, _): "檔案大小不符（\(file)），已捨棄下載的檔案"
        case let .checksumMismatch(file): "檔案校驗失敗（SHA-256 不符：\(file)），已捨棄下載的檔案"
        }
    }
}

/// Downloads one URL to a local file. `progress` receives the bytes written so far for this file.
/// Throws `CancellationError` when the calling task is cancelled.
public protocol QwenModelFetching: Sendable {
    func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws
}

/// `URLSessionDownloadTask` behind `QwenModelFetching`. Follows redirects (Hugging Face answers 302/307
/// to its file servers); fails on any final HTTP status outside 200–299.
public struct URLSessionModelFetcher: QwenModelFetching {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = Self.defaultConfiguration) {
        self.configuration = configuration
    }

    public static var defaultConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60  // no bytes for 60 s: fail instead of hanging
        configuration.timeoutIntervalForResource = 6 * 3600
        configuration.waitsForConnectivity = false
        return configuration
    }

    /// nil when the response may be used; non-HTTP responses (`file://`) are accepted.
    public static func validate(response: URLResponse?, file: String) -> QwenModelDownloadError? {
        guard let http = response as? HTTPURLResponse else { return nil }
        return (200..<300).contains(http.statusCode) ? nil : .httpStatus(file: file, statusCode: http.statusCode)
    }

    public func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let bridge = DownloadBridge(destination: destination, fileName: url.lastPathComponent, progress: progress)
        let session = URLSession(configuration: configuration, delegate: bridge, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                bridge.start(session: session, url: url, continuation: continuation)
            }
        } onCancel: {
            bridge.cancel()
        }
    }
}

private final class DownloadBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let fileName: String
    private let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false
    private var finishError: Error?

    init(destination: URL, fileName: String, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.fileName = fileName
        self.progress = progress
    }

    func start(session: URLSession, url: URL, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        let task = session.downloadTask(with: url)
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this method returns, so move it now.
        var error: Error? = URLSessionModelFetcher.validate(response: downloadTask.response, file: fileName)
        if error == nil {
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch let moveError {
                error = moveError
            }
        }
        lock.lock()
        finishError = error
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let wasCancelled = cancelled
        let finishError = self.finishError
        lock.unlock()
        guard let continuation else { return }
        if wasCancelled || (error as? URLError)?.code == .cancelled {
            continuation.resume(throwing: CancellationError())
        } else if let error = error ?? finishError {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }
}

/// Stages, verifies and installs a model folder under `modelsRoot`.
public struct QwenModelInstaller: Sendable {
    public let manifest: QwenModelManifest
    public let modelsRoot: URL
    public let directoryName: String

    public init(manifest: QwenModelManifest = .qwen1p7B, modelsRoot: URL = VoiceSettings.modelDirectory,
                directoryName: String = VoiceSettings.qwen1p7BModelDirName) {
        self.manifest = manifest
        self.modelsRoot = modelsRoot
        self.directoryName = directoryName
    }

    /// The live model folder the input method reads.
    public var targetDirectory: URL { modelsRoot.appendingPathComponent(directoryName, isDirectory: true) }
    /// Same parent as the target, so the final move is a rename on one volume.
    public var stagingDirectory: URL {
        modelsRoot.appendingPathComponent(".\(directoryName).downloading", isDirectory: true)
    }

    /// Downloads every file into the staging folder, checks size and SHA-256, then replaces the live
    /// folder in one move. On any failure or cancellation the staging folder is removed and the live
    /// folder is left as it was.
    public func download(
        using fetcher: QwenModelFetching = URLSessionModelFetcher(),
        progress: @escaping @Sendable (QwenModelDownloadProgress) -> Void = { _ in }
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try? fm.removeItem(at: stagingDirectory)
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        do {
            let total = manifest.totalBytes
            var done: Int64 = 0
            progress(.init(completedBytes: 0, totalBytes: total))
            for file in manifest.files {
                try Task.checkCancellation()
                let part = stagingDirectory.appendingPathComponent(file.name + ".part")
                let base = done
                try await fetcher.fetch(manifest.url(for: file), to: part) { written in
                    progress(.init(completedBytes: base + min(written, file.bytes), totalBytes: total))
                }
                try Task.checkCancellation()
                try Self.verify(part, against: file)
                try fm.moveItem(at: part, to: stagingDirectory.appendingPathComponent(file.name))
                done += file.bytes
                progress(.init(completedBytes: done, totalBytes: total))
            }
            try Task.checkCancellation()
            try install()
        } catch {
            try? fm.removeItem(at: stagingDirectory)
            throw error
        }
    }

    /// Size first (cheap), then a streaming SHA-256.
    public static func verify(_ url: URL, against file: QwenModelManifestFile) throws {
        let size = ((try FileManager.default.attributesOfItem(atPath: url.path))[.size] as? NSNumber)?.int64Value ?? -1
        guard size == file.bytes else {
            throw QwenModelDownloadError.sizeMismatch(file: file.name, expected: file.bytes, actual: size)
        }
        guard try sha256(of: url) == file.sha256 else {
            throw QwenModelDownloadError.checksumMismatch(file: file.name)
        }
    }

    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func install() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetDirectory.path) {
            _ = try fm.replaceItemAt(targetDirectory, withItemAt: stagingDirectory)
        } else {
            try fm.moveItem(at: stagingDirectory, to: targetDirectory)
        }
    }

    /// Deletes the live model folder (and any leftover staging folder) to free the disk space.
    public func removeModel() throws {
        let fm = FileManager.default
        try? fm.removeItem(at: stagingDirectory)
        if fm.fileExists(atPath: targetDirectory.path) {
            try fm.removeItem(at: targetDirectory)
        }
    }
}

/// What the Settings app does when a Qwen3-ASR 1.7B download ends: the message to show and, on
/// success, the reload signal that makes the running input method pick up the new model without a
/// restart. Kept here (not in the SwiftUI view model) so both are unit-tested.
public enum QwenDownloadOutcome {
    public static func finish(
        _ result: Result<Void, Error>,
        enabled: Bool,
        reload: (Bool) -> Void = { VoiceSettings.setEnabled($0) }
    ) -> String {
        switch result {
        case .success:
            reload(enabled)
            return "下載完成，已通過檔案校驗。按住右 Shift 說話，或輕按一下開始、再按一下結束。"
        case let .failure(error) where error is CancellationError:
            return "已取消下載"
        case let .failure(error):
            return "下載失敗：\(VoicePrivacyLog.redactHomePath(error.localizedDescription))。請確認網路連線後再試一次。"
        }
    }
}

extension VoiceSettings {
    /// Spec 050 Behavior 9: outside Developer Mode the default view only offers Qwen3-ASR 1.7B. A user
    /// whose voice is on while the engine is still the never-downloaded Breeze default would see no
    /// download button, so the engine moves to 1.7B. Returns nil when nothing should change.
    public static func migratedDefaultViewEngine(
        enabled: Bool, engine: VoiceEngine, breezeInstalled: Bool, developerMode: Bool
    ) -> VoiceEngine? {
        guard !developerMode, enabled, engine == .breeze, !breezeInstalled else { return nil }
        return .qwen3ASR1p7B
    }
}
