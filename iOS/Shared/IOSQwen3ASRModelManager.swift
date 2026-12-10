import Combine
import CryptoKit
import Foundation

/// A single pinned artifact in the official Apache-2.0 Qwen3-ASR 0.6B int8 sherpa-onnx bundle.
public struct Qwen3ASRModelFile: Equatable, Hashable, Sendable, Identifiable {
    public let relativePath: String
    public let expectedSHA256: String
    public let approxBytes: Int64
    public let customURL: URL?

    public var id: String { relativePath }
    public var fileName: String { (relativePath as NSString).lastPathComponent }

    public var downloadURL: URL {
        customURL ?? IOSQwen3ASRModelManifest.baseURL.appendingPathComponent(relativePath)
    }

    public init(
        relativePath: String,
        expectedSHA256: String,
        approxBytes: Int64,
        customURL: URL? = nil
    ) {
        self.relativePath = relativePath
        self.expectedSHA256 = expectedSHA256.lowercased()
        self.approxBytes = approxBytes
        self.customURL = customURL
    }
}

/// Errors produced during Qwen3-ASR model download or verification.
public enum Qwen3ASRModelError: LocalizedError, Equatable, Sendable {
    case httpStatus(file: String, statusCode: Int)
    case checksumMismatch(file: String, expected: String, actual: String)
    case downloadIncomplete(file: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .httpStatus(file, statusCode):
            return "下載失敗（HTTP \(statusCode)）：\(file)"
        case let .checksumMismatch(file, _, _):
            return "檔案校驗失敗（SHA-256 不符）：\(file)"
        case let .downloadIncomplete(file):
            return "下載未完成：\(file)"
        case .cancelled:
            return "已取消下載"
        }
    }
}

/// Pinned Apache-2.0 manifest, storage location, iCloud backup exclusion, and streaming SHA-256 helpers
/// for `csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`.
public enum IOSQwen3ASRModelManifest {
    public static let modelID = "qwen3-asr-0.6b-int8"
    public static let upstreamRepo = "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
    public static let license = "Apache-2.0"
    public static let verifiedMarkerFileName = ".verified"
    public static let hashChunkSize = 1_048_576  // 1 MiB streaming buffer

    public static let baseURL = URL(
        string: "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/resolve/main/"
    )!

    public static let files: [Qwen3ASRModelFile] = [
        Qwen3ASRModelFile(
            relativePath: "conv_frontend.onnx",
            expectedSHA256: "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e",
            approxBytes: 44_148_281
        ),
        Qwen3ASRModelFile(
            relativePath: "encoder.int8.onnx",
            expectedSHA256: "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9",
            approxBytes: 182_491_662
        ),
        Qwen3ASRModelFile(
            relativePath: "decoder.int8.onnx",
            expectedSHA256: "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771",
            approxBytes: 755_914_231
        ),
        Qwen3ASRModelFile(
            relativePath: "tokenizer/merges.txt",
            expectedSHA256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
            approxBytes: 1_671_853
        ),
        Qwen3ASRModelFile(
            relativePath: "tokenizer/tokenizer_config.json",
            expectedSHA256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
            approxBytes: 12_487
        ),
        Qwen3ASRModelFile(
            relativePath: "tokenizer/vocab.json",
            expectedSHA256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
            approxBytes: 2_776_833
        ),
    ]

    public static var totalApproxBytes: Int64 {
        files.reduce(0) { $0 + $1.approxBytes }
    }

    /// `Application Support/Taipo/models/qwen3-asr-0.6b-int8/` inside the host app sandbox.
    public static func defaultModelDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport
            .appendingPathComponent("Taipo", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
    }

    /// Creates `directory` if needed and sets `URLResourceValues.isExcludedFromBackup = true`
    /// per Apple iOS Data Storage Guidelines so ~940 MB of re-downloadable weights never hit iCloud backup.
    public static func ensureDirectoryExcludedFromBackup(
        at directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var target = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    /// Deterministic fingerprint written to `.verified` only after every file passes SHA-256 verification.
    public static func manifestFingerprint(for files: [Qwen3ASRModelFile] = Self.files) -> String {
        files
            .map { "\($0.relativePath)=\($0.expectedSHA256.lowercased())" }
            .joined(separator: "\n")
    }

    /// True if every manifest file exists on disk and is non-empty.
    public static func hasAllFilesPresent(
        in directory: URL,
        files: [Qwen3ASRModelFile] = Self.files,
        fileManager: FileManager = .default
    ) -> Bool {
        for file in files {
            let url = directory.appendingPathComponent(file.relativePath)
            guard fileSize(at: url, fileManager: fileManager) > 0 else {
                return false
            }
        }
        return true
    }

    /// True if `.verified` matches the manifest fingerprint AND every manifest file is present and non-empty.
    public static func isVerifiedReady(
        in directory: URL,
        files: [Qwen3ASRModelFile] = Self.files,
        fileManager: FileManager = .default
    ) -> Bool {
        let markerURL = directory.appendingPathComponent(verifiedMarkerFileName)
        guard let marker = try? String(contentsOf: markerURL, encoding: .utf8),
              marker == manifestFingerprint(for: files) else {
            return false
        }
        return hasAllFilesPresent(in: directory, files: files, fileManager: fileManager)
    }

    /// Total byte size of all present manifest files in `directory`.
    public static func installedBytes(
        in directory: URL,
        files: [Qwen3ASRModelFile] = Self.files,
        fileManager: FileManager = .default
    ) -> Int64 {
        files.reduce(0) { sum, file in
            let url = directory.appendingPathComponent(file.relativePath)
            return sum + max(0, fileSize(at: url, fileManager: fileManager))
        }
    }

    /// Returns file size in bytes, or `0` if missing/unreadable.
    public static func fileSize(at url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    /// Computes lowercase hex SHA-256 of a file using fixed-size streaming reads (1 MiB default)
    /// so peak memory stays tiny even for the 721 MiB `decoder.int8.onnx`.
    public static func sha256Hex(ofFileAt url: URL, chunkSize: Int = hashChunkSize) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let effectiveChunk = max(4096, chunkSize)
        while true {
            var done = false
            try autoreleasepool {
                let chunk = try handle.read(upToCount: effectiveChunk) ?? Data()
                if chunk.isEmpty {
                    done = true
                } else {
                    hasher.update(data: chunk)
                }
            }
            if done { break }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies `tempURL` against `file.expectedSHA256` (fail-closed: deletes `tempURL` on mismatch),
    /// then atomically moves it into `directory/<relativePath>`.
    @discardableResult
    public static func verifyAndInstallFile(
        from tempURL: URL,
        file: Qwen3ASRModelFile,
        into directory: URL,
        fileManager: FileManager = .default
    ) throws -> Int64 {
        let actual = try sha256Hex(ofFileAt: tempURL)
        guard actual == file.expectedSHA256.lowercased() else {
            try? fileManager.removeItem(at: tempURL)
            throw Qwen3ASRModelError.checksumMismatch(
                file: file.relativePath,
                expected: file.expectedSHA256.lowercased(),
                actual: actual
            )
        }
        try ensureDirectoryExcludedFromBackup(at: directory, fileManager: fileManager)
        let destination = directory.appendingPathComponent(file.relativePath)
        let parent = destination.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: parent.path) {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: destination)
        }
        return fileSize(at: destination, fileManager: fileManager)
    }

    /// Writes `.verified` atomically after every manifest file is verified and installed.
    public static func writeVerifiedMarker(
        in directory: URL,
        files: [Qwen3ASRModelFile] = Self.files,
        fileManager: FileManager = .default
    ) throws {
        try ensureDirectoryExcludedFromBackup(at: directory, fileManager: fileManager)
        let markerURL = directory.appendingPathComponent(verifiedMarkerFileName)
        let data = Data(manifestFingerprint(for: files).utf8)
        try data.write(to: markerURL, options: .atomic)
    }

    /// Removes any `.tmp` partial downloads inside `directory` (including nested subdirectories such as `tokenizer/`).
    public static func removePartialTempFiles(
        in directory: URL,
        fileManager: FileManager = .default
    ) {
        guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for case let url as URL in enumerator where url.pathExtension == "tmp" {
            try? fileManager.removeItem(at: url)
        }
    }
}

/// Pure-Swift on-demand downloader & integrity manager for Qwen3-ASR 0.6B int8 on iOS.
/// Streams files straight to disk via `URLSessionDownloadDelegate`, verifies streaming `CryptoKit.SHA256`
/// fail-closed, skips already-verified files on retry, and excludes the directory from iCloud backup.
@MainActor
public final class IOSQwen3ASRModelManager: ObservableObject {
    public enum State: Equatable, Sendable {
        case notInstalled
        case downloading(progress: Double, currentFile: String, completedBytes: Int64, totalBytes: Int64)
        case verifying(currentFile: String)
        case ready(totalBytes: Int64)
        case failed(String)
    }

    @Published public private(set) var state: State

    public let modelDirectory: URL
    public let files: [Qwen3ASRModelFile]

    /// Called right before `deleteModel()` removes weights so an active recognizer can unload cleanly.
    public var onBeforeDelete: (() -> Void)?
    /// Status-code / byte-count-only log callback (never logs user or spoken text).
    public var onLog: ((String) -> Void)?

    private let fileManager: FileManager
    private let sessionConfigurationFactory: () -> URLSessionConfiguration
    private var downloadTask: Task<Void, Never>?
    private var activeDownloader: SingleFileDownloader?

    public init(
        modelDirectory: URL = IOSQwen3ASRModelManifest.defaultModelDirectory(),
        files: [Qwen3ASRModelFile] = IOSQwen3ASRModelManifest.files,
        fileManager: FileManager = .default,
        sessionConfigurationFactory: @escaping () -> URLSessionConfiguration = {
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            return config
        }
    ) {
        self.modelDirectory = modelDirectory
        self.files = files
        self.fileManager = fileManager
        self.sessionConfigurationFactory = sessionConfigurationFactory
        if IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDirectory, files: files, fileManager: fileManager) {
            let total = IOSQwen3ASRModelManifest.installedBytes(in: modelDirectory, files: files, fileManager: fileManager)
            self.state = .ready(totalBytes: total)
        } else {
            self.state = .notInstalled
        }
    }

    deinit {
        downloadTask?.cancel()
        activeDownloader?.cancel()
    }

    /// True if all manifest files are present, non-empty, and backed by a matching `.verified` marker.
    public var isModelReady: Bool {
        IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDirectory, files: files, fileManager: fileManager)
    }

    /// True while a download or SHA-256 verification pass is actively running.
    public var isBusy: Bool {
        switch state {
        case .downloading, .verifying: return true
        default: return false
        }
    }

    /// Refreshes `state` from disk when not actively downloading or verifying.
    public func refreshState() {
        guard !isBusy else { return }
        if isModelReady {
            let total = IOSQwen3ASRModelManifest.installedBytes(in: modelDirectory, files: files, fileManager: fileManager)
            state = .ready(totalBytes: total)
        } else if case .ready = state {
            state = .notInstalled
        }
    }

    /// Starts sequential streaming download + SHA-256 verification of all manifest files.
    /// Already-present files whose SHA-256 matches are skipped automatically on retry.
    public func startDownload() {
        guard !isBusy else { return }
        let directory = modelDirectory
        let manifestFiles = files
        let fm = fileManager
        let totalApprox = max(Int64(1), manifestFiles.reduce(0) { $0 + max(1, $1.approxBytes) })

        state = .downloading(
            progress: 0,
            currentFile: manifestFiles.first?.fileName ?? "",
            completedBytes: 0,
            totalBytes: totalApprox
        )
        onLog?("qwen3_model download_start files=\(manifestFiles.count) approx_bytes=\(totalApprox)")

        downloadTask = Task { [weak self] in
            guard let self else { return }
            await self.runDownloadPipeline(
                directory: directory,
                manifestFiles: manifestFiles,
                totalApprox: totalApprox,
                fileManager: fm
            )
        }
    }

    /// Cancels the active download task and removes partial `.tmp` files cleanly.
    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloader?.cancel()
        activeDownloader = nil
        IOSQwen3ASRModelManifest.removePartialTempFiles(in: modelDirectory, fileManager: fileManager)
        onLog?("qwen3_model download_cancelled")
        if isModelReady {
            let total = IOSQwen3ASRModelManifest.installedBytes(in: modelDirectory, files: files, fileManager: fileManager)
            state = .ready(totalBytes: total)
        } else {
            state = .notInstalled
        }
    }

    /// Unloads any active recognizer via `onBeforeDelete`, removes model files with `FileManager`,
    /// and transitions back to `.notInstalled`.
    public func deleteModel() {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloader?.cancel()
        activeDownloader = nil

        onBeforeDelete?()

        IOSQwen3ASRModelManifest.removePartialTempFiles(in: modelDirectory, fileManager: fileManager)
        let markerURL = modelDirectory.appendingPathComponent(IOSQwen3ASRModelManifest.verifiedMarkerFileName)
        if fileManager.fileExists(atPath: markerURL.path) {
            try? fileManager.removeItem(at: markerURL)
        }
        for file in files {
            let url = modelDirectory.appendingPathComponent(file.relativePath)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
        let tokenizerDir = modelDirectory.appendingPathComponent("tokenizer", isDirectory: true)
        if fileManager.fileExists(atPath: tokenizerDir.path) {
            try? fileManager.removeItem(at: tokenizerDir)
        }
        if fileManager.fileExists(atPath: modelDirectory.path) {
            try? fileManager.removeItem(at: modelDirectory)
        }

        state = .notInstalled
        onLog?("qwen3_model deleted")
    }

    // MARK: - Sequential Pipeline

    private func runDownloadPipeline(
        directory: URL,
        manifestFiles: [Qwen3ASRModelFile],
        totalApprox: Int64,
        fileManager fm: FileManager
    ) async {
        defer {
            activeDownloader = nil
            downloadTask = nil
        }

        do {
            try IOSQwen3ASRModelManifest.ensureDirectoryExcludedFromBackup(at: directory, fileManager: fm)
            // Remove stale .verified marker until every file passes verification.
            let markerURL = directory.appendingPathComponent(IOSQwen3ASRModelManifest.verifiedMarkerFileName)
            if fm.fileExists(atPath: markerURL.path) {
                try? fm.removeItem(at: markerURL)
            }
            IOSQwen3ASRModelManifest.removePartialTempFiles(in: directory, fileManager: fm)

            var completedPriorBytes: Int64 = 0

            for file in manifestFiles {
                try Task.checkCancellation()

                let destination = directory.appendingPathComponent(file.relativePath)
                if fm.fileExists(atPath: destination.path) {
                    state = .verifying(currentFile: file.fileName)
                    let existingMatches = await Task.detached(priority: .userInitiated) {
                        (try? IOSQwen3ASRModelManifest.sha256Hex(ofFileAt: destination)) == file.expectedSHA256
                    }.value
                    try Task.checkCancellation()
                    if existingMatches {
                        let existingSize = IOSQwen3ASRModelManifest.fileSize(at: destination, fileManager: fm)
                        completedPriorBytes += existingSize
                        let pct = min(max(Double(completedPriorBytes) / Double(totalApprox), 0), 1)
                        state = .downloading(
                            progress: pct,
                            currentFile: file.fileName,
                            completedBytes: min(completedPriorBytes, totalApprox),
                            totalBytes: totalApprox
                        )
                        onLog?("qwen3_model skip_verified file=\(file.fileName) bytes=\(existingSize)")
                        continue
                    } else {
                        try? fm.removeItem(at: destination)
                    }
                }

                // Stream straight to disk via URLSessionDownloadDelegate into `<dest>.tmp`.
                let tempURL = destination.appendingPathExtension("tmp")
                let baseBytes = completedPriorBytes
                let fileApprox = max(Int64(1), file.approxBytes)
                let initialProgress = min(max(Double(baseBytes) / Double(totalApprox), 0), 1)
                state = .downloading(
                    progress: initialProgress,
                    currentFile: file.fileName,
                    completedBytes: min(baseBytes, totalApprox),
                    totalBytes: totalApprox
                )

                let downloader = SingleFileDownloader(
                    configuration: sessionConfigurationFactory(),
                    fileName: file.fileName,
                    tempDestination: tempURL
                )
                activeDownloader = downloader

                let downloadedTmpURL = try await withTaskCancellationHandler {
                    try await downloader.download(from: file.downloadURL) { [weak self] written, expected in
                        Task { @MainActor [weak self] in
                            guard let self, !Task.isCancelled else { return }
                            let fileContribution: Int64
                            if expected > 0 {
                                let fraction = min(max(Double(written) / Double(expected), 0), 1)
                                fileContribution = Int64(fraction * Double(fileApprox))
                            } else {
                                fileContribution = min(written, fileApprox)
                            }
                            let aggregate = min(baseBytes + fileContribution, totalApprox)
                            let progress = min(max(Double(aggregate) / Double(totalApprox), 0), 1)
                            self.state = .downloading(
                                progress: progress,
                                currentFile: file.fileName,
                                completedBytes: aggregate,
                                totalBytes: totalApprox
                            )
                        }
                    }
                } onCancel: {
                    downloader.cancel()
                }

                activeDownloader = nil
                try Task.checkCancellation()

                state = .verifying(currentFile: file.fileName)
                let installedSize: Int64 = try await Task.detached(priority: .userInitiated) {
                    try IOSQwen3ASRModelManifest.verifyAndInstallFile(
                        from: downloadedTmpURL,
                        file: file,
                        into: directory
                    )
                }.value

                completedPriorBytes += installedSize
                onLog?("qwen3_model file_verified file=\(file.fileName) bytes=\(installedSize)")
            }

            try Task.checkCancellation()
            try IOSQwen3ASRModelManifest.writeVerifiedMarker(in: directory, files: manifestFiles, fileManager: fm)
            let actualTotal = IOSQwen3ASRModelManifest.installedBytes(in: directory, files: manifestFiles, fileManager: fm)
            state = .ready(totalBytes: actualTotal)
            onLog?("qwen3_model ready total_bytes=\(actualTotal)")
        } catch is CancellationError {
            IOSQwen3ASRModelManifest.removePartialTempFiles(in: directory, fileManager: fm)
            if isModelReady {
                let total = IOSQwen3ASRModelManifest.installedBytes(in: directory, files: manifestFiles, fileManager: fm)
                state = .ready(totalBytes: total)
            } else {
                state = .notInstalled
            }
        } catch let urlError as URLError where urlError.code == .cancelled {
            IOSQwen3ASRModelManifest.removePartialTempFiles(in: directory, fileManager: fm)
            if isModelReady {
                let total = IOSQwen3ASRModelManifest.installedBytes(in: directory, files: manifestFiles, fileManager: fm)
                state = .ready(totalBytes: total)
            } else {
                state = .notInstalled
            }
        } catch {
            IOSQwen3ASRModelManifest.removePartialTempFiles(in: directory, fileManager: fm)
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state = .failed(message)
            onLog?("qwen3_model failed")
        }
    }
}

// MARK: - Streaming Single-File URLSessionDownloadDelegate

private final class SingleFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    private let fileName: String
    private let tempDestination: URL
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var progressHandler: ((Int64, Int64) -> Void)?
    private var lastProgressReportTime: CFAbsoluteTime = 0
    private var isCancelled = false

    init(configuration: URLSessionConfiguration, fileName: String, tempDestination: URL) {
        self.configuration = configuration
        self.fileName = fileName
        self.tempDestination = tempDestination
        super.init()
    }

    func download(
        from url: URL,
        onProgress: @escaping (Int64, Int64) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if isCancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            self.progressHandler = onProgress
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            let task = session.downloadTask(with: url)
            self.session = session
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTask = task
        let activeSession = session
        let cont = continuation
        continuation = nil
        progressHandler = nil
        task = nil
        session = nil
        lock.unlock()

        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        let activeSession = session
        continuation = nil
        progressHandler = nil
        task = nil
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        switch result {
        case let .success(url):
            cont?.resume(returning: url)
        case let .failure(error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let handler = progressHandler
        let shouldReport = (now - lastProgressReportTime) >= 0.08
            || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite)
        if shouldReport {
            lastProgressReportTime = now
        }
        lock.unlock()
        if shouldReport {
            handler?(totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(with: .failure(Qwen3ASRModelError.httpStatus(file: fileName, statusCode: http.statusCode)))
            return
        }

        let fm = FileManager.default
        do {
            let parent = tempDestination.deletingLastPathComponent()
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: tempDestination.path) {
                try fm.removeItem(at: tempDestination)
            }
            try fm.moveItem(at: location, to: tempDestination)
            finish(with: .success(tempDestination))
        } catch {
            try? fm.removeItem(at: tempDestination)
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        } else {
            // Defensive: if didFinishDownloadingTo didn't fire before completion.
            finish(with: .failure(Qwen3ASRModelError.downloadIncomplete(file: fileName)))
        }
    }
}
