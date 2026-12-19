import AVFoundation
import SwiftUI
import TaipoIOSShared
import TaipoVoiceIPC

// Spec 037 Behavior 10: test-only code. Compiled into TaipoUITestApp only (TAIPO_UITEST); the
// shipping Taipo target never sees this directory. The simulator never opens the microphone.

/// Each recording "captures" the next bundled Tier 1 public clip (Common Voice zh-TW, ASCEND).
/// A looping silent player keeps the audio session alive so an S2 session survives in the background.
final class CorpusRecorder: VoiceAudioRecorder {
    private let engine = AVAudioEngine()
    private var player: AVAudioPlayerNode?
    private var index = 0
    private lazy var clips: [URL] = {
        let dir = Bundle.main.resourceURL!.appendingPathComponent("corpus")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".wav") }.sorted().map { dir.appendingPathComponent($0) }
    }()

    func start() throws {
        guard player == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        let node = AVAudioPlayerNode()
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        silence.frameLength = 44_100
        node.scheduleBuffer(silence, at: nil, options: .loops)
        engine.prepare()
        try engine.start()
        node.play()
        player = node
    }

    func prepareStandby() throws {
        try start()
    }

    func stop() -> [Float] {
        guard !clips.isEmpty else { return [] }
        defer { index += 1 }
        return Self.pcm16(clips[index % clips.count])
    }

    func endSession() {
        player?.stop()
        engine.stop()
        player = nil
    }

    /// 16-bit little-endian PCM wav → [-1, 1] floats.
    static func pcm16(_ url: URL) -> [Float] {
        guard let bytes = try? [UInt8](Data(contentsOf: url)) else { return [] }
        var i = 12
        while i + 8 <= bytes.count {
            let id = String(bytes: bytes[i..<i + 4], encoding: .ascii)
            let size = Int(bytes[i + 4]) | Int(bytes[i + 5]) << 8 | Int(bytes[i + 6]) << 16 | Int(bytes[i + 7]) << 24
            if id == "data" {
                let end = min(bytes.count, i + 8 + size)
                return stride(from: i + 8, to: end - 1, by: 2).map {
                    Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32_768
                }
            }
            i += 8 + size + (size & 1)
        }
        return []
    }
}

/// OD16 seam: in the simulator there is no Notes, so the UI-test app returns to TaipoTestHost.
final class TestHostReturnTargetResolver: ReturnTargetResolver {
    /// `TAIPO_UITEST_NO_RETURN`: no app to go back to, as after a voice key pressed in Taipo itself.
    private let staysInTheApp = ProcessInfo.processInfo.environment["TAIPO_UITEST_NO_RETURN"] != nil

    func target() -> ReturnTarget { staysInTheApp ? .none : .url(URL(string: "taipotesthost://")!) }
}

/// IV42: writes leftover state the way a killed app would leave it.
struct TestSupportSection: View {
    var body: some View {
        Section("UI 測試") {
            Button("寫入殘留狀態") {
                let store = AppGroup.store
                try? store?.write(VoiceState(code: .recording, session: "stale", heartbeat: Date().timeIntervalSince1970 - 60))
                store?.removeResult()
            }
            .accessibilityIdentifier("writeStaleState")
        }
    }
}

/// What a test finds when the app starts. Nothing is left from the test before.
enum UITestStart {
    static func prepare() {
        let environment = ProcessInfo.processInfo.environment
        let settings = TaipoVoiceIPC.VoiceSettings(defaults: AppGroup.defaults)
        settings.restoreS2DefaultOnce()  // the app does it once; not after this
        settings.s2Enabled = environment["TAIPO_UITEST_NO_STANDBY"] == nil
        AppGroup.store?.removeResult()
        if environment["TAIPO_UITEST_WAITING_RESULT"] != nil {
            try? AppGroup.store?.write(VoiceResult(session: "waiting", text: "測試", createdAt: Date().timeIntervalSince1970))
        }
        let folder = IOSQwen3ASRModelManifest.defaultModelDirectory()
        try? FileManager.default.removeItem(at: folder)
        if environment["TAIPO_UITEST_MODEL_FILES"] != nil { installModelFiles(in: folder) }
    }

    /// Small files in place of the downloaded voice model, so the voice page shows 「已下載」 and
    /// 「刪除模型」. The recognition does not use them.
    private static func installModelFiles(in folder: URL) {
        for file in IOSQwen3ASRModelManifest.files {
            let url = folder.appendingPathComponent(file.relativePath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data([1]).write(to: url)
        }
        try? IOSQwen3ASRModelManifest.writeVerifiedMarker(in: folder)
    }
}
