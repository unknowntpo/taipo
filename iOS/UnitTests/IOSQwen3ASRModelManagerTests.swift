import CryptoKit
import Foundation
import TaipoIOSShared
import XCTest

final class IOSQwen3ASRModelManagerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-qwen3-mgr-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        MockQwen3URLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testManifestIntegrity() {
        let files = IOSQwen3ASRModelManifest.files
        XCTAssertEqual(files.count, 6)

        let expectedPaths = [
            "conv_frontend.onnx",
            "encoder.int8.onnx",
            "decoder.int8.onnx",
            "tokenizer/merges.txt",
            "tokenizer/tokenizer_config.json",
            "tokenizer/vocab.json",
        ]
        XCTAssertEqual(files.map(\.relativePath), expectedPaths)

        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        for file in files {
            XCTAssertEqual(file.expectedSHA256.count, 64, "Invalid SHA-256 length for \(file.relativePath)")
            XCTAssertTrue(
                file.expectedSHA256.unicodeScalars.allSatisfy { hexSet.contains($0) },
                "Non-lowercase-hex SHA-256 for \(file.relativePath)"
            )
            XCTAssertGreaterThan(file.approxBytes, 0)
            XCTAssertEqual(
                file.downloadURL.absoluteString,
                "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/resolve/main/\(file.relativePath)"
            )
        }
        XCTAssertGreaterThan(IOSQwen3ASRModelManifest.totalApproxBytes, 900_000_000)
    }

    func testReadyMissingAndExcludedFromBackup() throws {
        let data1 = Data("conv-frontend-bytes".utf8)
        let data2 = Data("vocab-json-bytes".utf8)
        let files = [
            Qwen3ASRModelFile(relativePath: "conv_frontend.onnx", expectedSHA256: sha256(data1), approxBytes: Int64(data1.count)),
            Qwen3ASRModelFile(relativePath: "tokenizer/vocab.json", expectedSHA256: sha256(data2), approxBytes: Int64(data2.count)),
        ]
        let modelDir = tempDir.appendingPathComponent("model", isDirectory: true)

        XCTAssertFalse(IOSQwen3ASRModelManifest.hasAllFilesPresent(in: modelDir, files: files))
        XCTAssertFalse(IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDir, files: files))

        let tmp1 = tempDir.appendingPathComponent("f1.tmp")
        let tmp2 = tempDir.appendingPathComponent("f2.tmp")
        try data1.write(to: tmp1)
        try data2.write(to: tmp2)

        try IOSQwen3ASRModelManifest.verifyAndInstallFile(from: tmp1, file: files[0], into: modelDir)
        XCTAssertFalse(IOSQwen3ASRModelManifest.hasAllFilesPresent(in: modelDir, files: files))

        try IOSQwen3ASRModelManifest.verifyAndInstallFile(from: tmp2, file: files[1], into: modelDir)
        XCTAssertTrue(IOSQwen3ASRModelManifest.hasAllFilesPresent(in: modelDir, files: files))
        // Still not ready until `.verified` marker is written after all files pass.
        XCTAssertFalse(IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDir, files: files))

        try IOSQwen3ASRModelManifest.writeVerifiedMarker(in: modelDir, files: files)
        XCTAssertTrue(IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDir, files: files))

        let values = try modelDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true, "Downloaded model directory must be excluded from iCloud backup")

        // Removing one file immediately flips readiness to false.
        try FileManager.default.removeItem(at: modelDir.appendingPathComponent("tokenizer/vocab.json"))
        XCTAssertFalse(IOSQwen3ASRModelManifest.isVerifiedReady(in: modelDir, files: files))
    }

    func testSHA256MismatchRejectedFailClosed() throws {
        let expectedData = Data("good-weights".utf8)
        let corruptData = Data("corrupt-weights".utf8)
        let file = Qwen3ASRModelFile(
            relativePath: "encoder.int8.onnx",
            expectedSHA256: sha256(expectedData),
            approxBytes: Int64(expectedData.count)
        )
        let modelDir = tempDir.appendingPathComponent("mismatch-model", isDirectory: true)
        let corruptTmp = tempDir.appendingPathComponent("encoder.tmp")
        try corruptData.write(to: corruptTmp)

        XCTAssertThrowsError(
            try IOSQwen3ASRModelManifest.verifyAndInstallFile(from: corruptTmp, file: file, into: modelDir)
        ) { error in
            guard case let Qwen3ASRModelError.checksumMismatch(name, expected, actual) = error else {
                return XCTFail("Expected checksumMismatch, got \(error)")
            }
            XCTAssertEqual(name, "encoder.int8.onnx")
            XCTAssertEqual(expected, self.sha256(expectedData))
            XCTAssertEqual(actual, self.sha256(corruptData))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptTmp.path), "Corrupt temp file must be deleted")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("encoder.int8.onnx").path),
            "Corrupt file must never be installed"
        )
    }

    @MainActor
    func testDownloadRetrySkipsVerifiedFilesAndCleanDelete() async throws {
        let data1 = Data(repeating: 0x41, count: 8192)
        let data2 = Data(repeating: 0x42, count: 4096)
        let url1 = URL(string: "https://taipo-test.invalid/conv_frontend.onnx")!
        let url2 = URL(string: "https://taipo-test.invalid/tokenizer/vocab.json")!

        let files = [
            Qwen3ASRModelFile(
                relativePath: "conv_frontend.onnx",
                expectedSHA256: sha256(data1),
                approxBytes: Int64(data1.count),
                customURL: url1
            ),
            Qwen3ASRModelFile(
                relativePath: "tokenizer/vocab.json",
                expectedSHA256: sha256(data2),
                approxBytes: Int64(data2.count),
                customURL: url2
            ),
        ]

        // First attempt: file 1 succeeds, file 2 returns corrupt bytes -> fail closed.
        MockQwen3URLProtocol.configure(responses: [
            url1: (200, data1),
            url2: (200, Data("corrupt-second-file".utf8)),
        ])

        let modelDir = tempDir.appendingPathComponent("pipeline-model", isDirectory: true)
        let manager = IOSQwen3ASRModelManager(
            modelDirectory: modelDir,
            files: files,
            sessionConfigurationFactory: {
                let cfg = URLSessionConfiguration.ephemeral
                cfg.protocolClasses = [MockQwen3URLProtocol.self]
                return cfg
            }
        )

        XCTAssertEqual(manager.state, .notInstalled)
        XCTAssertFalse(manager.isModelReady)

        manager.startDownload()
        try await waitUntil(timeout: 5.0) { !manager.isBusy }

        guard case .failed = manager.state else {
            return XCTFail("Expected .failed on corrupt file 2, got \(manager.state)")
        }
        XCTAssertFalse(manager.isModelReady)
        XCTAssertEqual(MockQwen3URLProtocol.requestCount(for: url1), 1)
        XCTAssertEqual(MockQwen3URLProtocol.requestCount(for: url2), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("conv_frontend.onnx").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("tokenizer/vocab.json").path))

        // Retry with fixed file 2: file 1 must NOT be re-downloaded because its SHA-256 already matches.
        MockQwen3URLProtocol.configure(responses: [
            url1: (200, data1),
            url2: (200, data2),
        ])

        manager.startDownload()
        try await waitUntil(timeout: 5.0) { !manager.isBusy }

        XCTAssertEqual(manager.state, .ready(totalBytes: Int64(data1.count + data2.count)))
        XCTAssertTrue(manager.isModelReady)
        XCTAssertEqual(MockQwen3URLProtocol.requestCount(for: url1), 0, "Verified file 1 should be skipped on retry")
        XCTAssertEqual(MockQwen3URLProtocol.requestCount(for: url2), 1)

        let values = try modelDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        // Delete invokes onBeforeDelete BEFORE removing files, then resets to .notInstalled.
        var unloadCalledBeforeRemoval = false
        manager.onBeforeDelete = {
            unloadCalledBeforeRemoval = FileManager.default.fileExists(
                atPath: modelDir.appendingPathComponent("conv_frontend.onnx").path
            )
        }
        manager.deleteModel()

        XCTAssertTrue(unloadCalledBeforeRemoval, "onBeforeDelete must run before model weights are deleted")
        XCTAssertEqual(manager.state, .notInstalled)
        XCTAssertFalse(manager.isModelReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.path))
    }

    // MARK: - Helpers

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for condition")
    }
}

private final class MockQwen3URLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [URL: (statusCode: Int, data: Data)] = [:]
    private static var counts: [URL: Int] = [:]

    static func configure(responses: [URL: (Int, Data)]) {
        lock.lock()
        self.responses = responses
        self.counts = [:]
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        responses = [:]
        counts = [:]
        lock.unlock()
    }

    static func requestCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[url, default: 0]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let item: (statusCode: Int, data: Data)?
        Self.lock.lock()
        Self.counts[url, default: 0] += 1
        item = Self.responses[url]
        Self.lock.unlock()

        guard let item else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: item.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(item.data.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: item.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
