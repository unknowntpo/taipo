// taipo-asr-preview: Spec 031 budget bench (J17 preview latency, J18 CPU, J19 final-latency
// regression, J20 peak memory). A new target so the Spec 029 taipo-asr sources stay unchanged.
//
//   swift run -c release taipo-asr-preview --wav-dir DIR [--files N] [--long-seconds S]
//                                          [--interval 0.4] [--window 8]
//                                          [--helper PATH [--block budget|c17|c19|c20]
//                                           [--cycles 16] [--cold 20] [--idle-seconds 3]]
//
// Drives the real VoiceSession, VoiceRecognizerRouter and SenseVoiceRecognizer. A recorder replays
// one public WAV in real time (its snapshot holds what a microphone would have recorded by now).
// Prints numbers only: never recognized text, never file paths.
//
// Spec 033 Stage 2: `--helper PATH` runs SenseVoice in that TaipoVoiceHelper executable, as the IME
// does. Without it, the output is the Spec 031 bench unchanged. With it, CPU and memory are the sum
// of this process and the helper (`phys_footprint`), and `--block` picks one measurement:
//   budget  J17, J18, J19, J20 and Z11 (Spec 033 C21)
//   c17     memory after each idle end, `--cycles` voice → idle cycles (C17, C18)
//   c19     cold start and first final, `--cold` cycles (C19)
//   c20     IPC overhead: round trip minus the helper's own inference time (C20)
//   long    `--long-count` recordings of `--long-seconds` with preview on (Spec 034 QW20, QW22)
//
// Spec 034 Stage 2: `--engine qwen --helper <TaipoQwenHelper> --model DIR` runs Qwen3-ASR the same
// way, through Qwen3ASRRecognizer (gate, chunks, s2twp) and protocol version 2. The preview
// interval defaults to I_Q = 0.8 s. Every block prints the 1-minute load at its start and end and
// marks itself `PENDING_LOAD` when either is above `--max-load` (default 6).
import AVFoundation
import Darwin
import Foundation
import TaipoIME
import TaipoVoice

struct BenchFailure: Error, CustomStringConvertible {
    let description: String
}

func loadWav(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard format.sampleRate == 16_000, format.channelCount == 1 else {
        throw BenchFailure(description: "expected 16 kHz mono WAV")
    }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw BenchFailure(description: "cannot allocate buffer")
    }
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData?[0] else { throw BenchFailure(description: "no float data") }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
}

func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

func loadAverage() -> String {
    var loads = [Double](repeating: 0, count: 3)
    getloadavg(&loads, 3)
    return loads.map { String(format: "%.1f", $0) }.joined(separator: "/")
}

func rusageSeconds(_ who: Int32) -> Double {
    var usage = rusage()
    getrusage(who, &usage)
    func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return s(usage.ru_utime) + s(usage.ru_stime)
}

/// This process, plus (helper mode) every reaped helper and the live one.
func cpuSeconds() -> Double {
    rusageSeconds(RUSAGE_SELF) + rusageSeconds(RUSAGE_CHILDREN) + (Helper.shared.liveUsage()?.cpuSeconds ?? 0)
}

/// Spec 033/034 thresholds use MB = 10^6 bytes (e.g. memoryLimit 800,000,000 B = 800 MB).
let megabyte = 1_000_000.0

/// `phys_footprint` of this process now and its lifetime peak, in bytes.
func selfFootprint() -> (now: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak))) : (0, 0)
}

struct HelperUsage {
    var footprint: UInt64
    var peakFootprint: UInt64
    var cpuSeconds: Double
}

/// The helper pid comes from the `helper_launch` log line; it is cleared by `helper_exit`.
final class Helper: @unchecked Sendable {
    static let shared = Helper()
    private let lock = NSLock()
    private var pid: Int32?
    private(set) var launchMs: [Double] = []
    private(set) var exits: [String] = []
    private(set) var timings: [VoiceHelperRequestTiming] = []
    /// Mach ticks → seconds for `ri_user_time` / `ri_system_time` (checked against RUSAGE_CHILDREN).
    private let tick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    var currentPid: Int32? { lock.withLock { pid } }
    var launches: [Double] { lock.withLock { launchMs } }
    var exitReasons: [String] { lock.withLock { exits } }
    var requestTimings: [VoiceHelperRequestTiming] { lock.withLock { timings } }

    func log(_ line: String) {
        let fields = Dictionary(line.split(separator: " ").compactMap { part -> (String, String)? in
            let kv = part.split(separator: "=", maxSplits: 1)
            return kv.count == 2 ? (String(kv[0]), String(kv[1])) : nil
        }, uniquingKeysWith: { a, _ in a })
        lock.withLock {
            switch fields["event"] {
            case "helper_launch":
                pid = fields["pid"].flatMap { Int32($0) }
                if let ms = fields["ms"].flatMap(Double.init) { launchMs.append(ms) }
            case "helper_exit":
                pid = nil
                exits.append(fields["reason"] ?? "?")
            default: break
            }
        }
    }

    func record(_ timing: VoiceHelperRequestTiming) { lock.withLock { timings.append(timing) } }
    func clearTimings() { lock.withLock { timings.removeAll() } }

    func usage(_ pid: Int32) -> HelperUsage? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard rc == 0 else { return nil }
        return HelperUsage(footprint: info.ri_phys_footprint, peakFootprint: info.ri_lifetime_max_phys_footprint,
                           cpuSeconds: Double(info.ri_user_time + info.ri_system_time) * tick)
    }

    func liveUsage() -> HelperUsage? { currentPid.flatMap(usage) }
}

/// Samples both processes every 20 ms: the largest same-moment sum, and each process's peak.
final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private(set) var maxSum: UInt64 = 0
    private(set) var maxHelperPeak: UInt64 = 0
    private(set) var samples = 0

    init() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let mine = selfFootprint().now
                let helper = Helper.shared.liveUsage()
                lock.withLock {
                    maxSum = max(maxSum, mine + (helper?.footprint ?? 0))
                    maxHelperPeak = max(maxHelperPeak, helper?.peakFootprint ?? 0)
                    samples += 1
                }
                usleep(20_000)
            }
        }
    }

    func reset() { lock.withLock { maxSum = 0; samples = 0 } }
    var summary: (maxSum: UInt64, helperPeak: UInt64, samples: Int) { lock.withLock { (maxSum, maxHelperPeak, samples) } }
}

func peakRSSMegabytes() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / megabyte  // bytes on macOS
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    let rank = Int((p / 100 * Double(sorted.count)).rounded(.up)) - 1
    return sorted[max(0, min(sorted.count - 1, rank))]
}

/// Replays samples in real time from `start()`.
final class ReplayRecorder: VoiceRecorder, @unchecked Sendable {
    let samples: [Float]
    private var startedAt: Double?
    init(_ samples: [Float]) { self.samples = samples }
    private var available: Int {
        guard let startedAt else { return 0 }
        return min(samples.count, Int((uptime() - startedAt) * 16_000))
    }
    func start() throws { startedAt = uptime() }
    func stop() -> [Float] {
        defer { startedAt = nil }
        return Array(samples.prefix(available))
    }
    func cancel() { startedAt = nil }
    func snapshot(maxSamples: Int) -> [Float] {
        let n = available
        return Array(samples[max(0, n - maxSamples)..<n])
    }
}

/// Records when each preview finished and how much audio (from recording start) it covered.
final class TimedPreviewer: VoicePreviewRecognizer, @unchecked Sendable {
    struct Done { let audioEnd: Double; let finished: Double; let elapsed: Double; let window: Double }
    let inner: VoiceRecognizerRouter
    let audioClock: () -> Double
    private let lock = NSLock()
    private var done: [Done] = []
    init(_ inner: VoiceRecognizerRouter, audioClock: @escaping () -> Double) {
        self.inner = inner
        self.audioClock = audioClock
    }
    var results: [Done] { lock.withLock { done } }
    func transcribe(_ samples: [Float]) async throws -> String { try await inner.transcribe(samples) }
    func recognitionTimeout(for samples: [Float]) -> TimeInterval { inner.recognitionTimeout(for: samples) }
    var warmUp: VoiceWarmUp? { inner.warmUp }
    func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        let audioEnd = audioClock()
        let started = uptime()
        let outcome = try await inner.preview(samples)
        if case .text = outcome {
            let finished = uptime()
            lock.withLock {
                done.append(Done(audioEnd: audioEnd, finished: finished, elapsed: finished - started,
                                 window: Double(samples.count) / 16_000))
            }
        }
        return outcome
    }
}

/// Preview off: the same router, seen only as a plain recognizer.
final class FinalOnly: SpeechRecognizer, @unchecked Sendable {
    let inner: VoiceRecognizerRouter
    init(_ inner: VoiceRecognizerRouter) { self.inner = inner }
    func transcribe(_ samples: [Float]) async throws -> String { try await inner.transcribe(samples) }
    func recognitionTimeout(for samples: [Float]) -> TimeInterval { inner.recognitionTimeout(for: samples) }
}

/// Breeze must never run in this bench.
final class NoBreeze: ManagedSpeechRecognizer, @unchecked Sendable {
    func load() async throws { throw BenchFailure(description: "Breeze used") }
    func unload() {}
    func transcribe(_ samples: [Float]) async throws -> String { throw BenchFailure(description: "Breeze used") }
}

@MainActor
final class BenchHost: VoiceHost {
    var insertedAt: Double?
    var errors = 0
    func commitComposition() {}
    func showVoiceBar(_ bar: VoiceBar) {
        if case .error = bar { errors += 1 }
    }
    func insertVoiceText(_ text: String) { insertedAt = uptime() }
}

struct Options {
    var wavDir: URL?
    var files = 10
    var longSeconds = 60.0
    var interval = VoiceSession.previewInterval
    var window = VoiceSession.previewWindow
    var helper: URL?
    var block = "budget"
    var cycles = 16
    var cold = 20
    var idleSeconds = 3.0
    var engine = "sensevoice"
    var model: URL?
    var hotwords: URL?
    var longCount = 10
    var maxLoad = 6.0
    var intervalSet = false
}

func parse() throws -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst()
    while let flag = args.popFirst() {
        guard let value = args.popFirst() else { throw BenchFailure(description: "missing value for \(flag)") }
        switch flag {
        case "--wav-dir": o.wavDir = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--files": o.files = Int(value) ?? o.files
        case "--long-seconds": o.longSeconds = Double(value) ?? o.longSeconds
        case "--interval": o.interval = Double(value) ?? o.interval; o.intervalSet = true
        case "--window": o.window = Double(value) ?? o.window
        case "--helper": o.helper = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--block": o.block = value
        case "--cycles": o.cycles = Int(value) ?? o.cycles
        case "--cold": o.cold = Int(value) ?? o.cold
        case "--idle-seconds": o.idleSeconds = Double(value) ?? o.idleSeconds
        case "--engine": o.engine = value
        case "--model": o.model = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--hotwords": o.hotwords = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--long-count": o.longCount = Int(value) ?? o.longCount
        case "--max-load": o.maxLoad = Double(value) ?? o.maxLoad
        default: throw BenchFailure(description: "unknown option \(flag)")
        }
    }
    guard o.wavDir != nil else { throw BenchFailure(description: "usage: taipo-asr-preview --wav-dir DIR [--files N]") }
    guard ["budget", "c17", "c19", "c20", "long"].contains(o.block), o.block == "budget" || o.helper != nil else {
        throw BenchFailure(description: "--block budget|c17|c19|c20|long; all but budget need --helper")
    }
    let isQwen = o.engine == "qwen" || o.engine == "qwen-1.7b"
    guard ["sensevoice", "qwen", "qwen-1.7b"].contains(o.engine), !isQwen || (o.helper != nil && o.model != nil) else {
        throw BenchFailure(description: "--engine sensevoice|qwen|qwen-1.7b; qwen needs --helper and --model")
    }
    if o.hotwords != nil && !isQwen {
        throw BenchFailure(description: "--hotwords is only supported with --engine qwen|qwen-1.7b")
    }
    if isQwen, !o.intervalSet { o.interval = Qwen3ASRRecognizer.previewInterval }
    return o
}

@MainActor
func waitUntil(_ deadline: Double) async {
    let delay = deadline - uptime()
    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
}

struct RunResult {
    var finalMs: Double?
    var previews: [TimedPreviewer.Done] = []
    var latenciesMs: [Double] = []
    var cpuPercent = 0.0
    var peakCPUPercent = 0.0
    var errors = 0
}

/// One recording of `samples`, hands-free: tap, real-time audio, tap at the end, wait for the insert.
@MainActor
func record(_ samples: [Float], router: VoiceRecognizerRouter, preview: Bool, options: Options,
            sampleCPU: Bool = false) async -> RunResult {
    let recorder = ReplayRecorder(samples)
    var startedAt = 0.0
    let previewer = TimedPreviewer(router, audioClock: { uptime() - startedAt })
    let recognizer: SpeechRecognizer = preview ? previewer : FinalOnly(router)
    let session = VoiceSession(
        recorder: recorder, recognizer: recognizer, isAvailable: { true },
        schedule: { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        },
        now: uptime, previewInterval: options.interval, previewWindow: options.window)
    let host = BenchHost()
    session.host = host
    let duration = Double(samples.count) / 16_000
    let cpu0 = cpuSeconds()
    session.handle(.triggerDown)
    session.handle(.triggerUp)
    startedAt = uptime()
    // The microphone level stream, so preview text is drawn as in the IME (W13: 30 per second).
    var peak = 0.0
    var lastCPU = (time: startedAt, cpu: cpu0)
    let levels = Array(repeating: Float(0.5), count: VoiceSpectrum.bandCount)
    while uptime() < startedAt + duration {
        session.updateLevels(levels)
        try? await Task.sleep(for: .milliseconds(33))
        if sampleCPU, uptime() - lastCPU.time >= 1.0 {
            let now = (time: uptime(), cpu: cpuSeconds())
            peak = max(peak, (now.cpu - lastCPU.cpu) / (now.time - lastCPU.time) * 100)
            lastCPU = now
        }
    }
    let releasedAt = uptime()
    let cpuDuring = cpuSeconds() - cpu0
    session.handle(.triggerDown)
    session.handle(.triggerUp)
    await session.settle()
    await session.settlePreview()
    var result = RunResult()
    result.cpuPercent = cpuDuring / (releasedAt - startedAt) * 100
    result.peakCPUPercent = peak
    result.errors = host.errors
    if let inserted = host.insertedAt { result.finalMs = (inserted - releasedAt) * 1000 }
    result.previews = previewer.results
    // J17: every 10 ms of audio, the time until the first preview that covered it finished.
    var t = 0.0
    let sorted = result.previews.sorted { $0.audioEnd < $1.audioEnd }
    while t < duration {
        if let first = sorted.first(where: { $0.audioEnd >= t }) {
            result.latenciesMs.append((first.finished - (startedAt + t)) * 1000)
        }
        t += 0.01
    }
    return result
}

func fmt(_ v: Double) -> String { v.isNaN ? "n/a" : String(format: "%.1f", v) }

@MainActor
func main() async throws {
    let options = try parse()
    let dir = options.wavDir!
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        .filter { $0.hasSuffix(".wav") }.sorted()
    var clips: [[Float]] = []
    for name in names {
        let samples = try loadWav(dir.appendingPathComponent(name))
        if samples.count <= 5 * 16_000 { clips.append(samples) }
        if clips.count == options.files { break }
    }
    guard !clips.isEmpty else { throw BenchFailure(description: "no WAV of 5 s or less") }

    let senseVoice: any ManagedSpeechRecognizer
    var qwen: Qwen3ASRRecognizer?
    var qwen1p7B: Qwen3ASRRecognizer?
    var sampler: FootprintSampler?
    let isQwen = options.engine == "qwen" || options.engine == "qwen-1.7b"
    if isQwen, let helper = options.helper, let model = options.model {
        let qwenEngine: VoiceEngine = options.engine == "qwen-1.7b" ? .qwen3ASR1p7B : .qwen3ASR
        let context: String
        if let hotwordsURL = options.hotwords {
            let raw = try String(contentsOf: hotwordsURL, encoding: .utf8)
            let formatted = VoiceHotwords.format(raw)
            context = formatted.context
            print("hotwords terms=\(formatted.terms.count) total=\(formatted.totalTerms) context_bytes=\(formatted.utf8Bytes) truncated=\(formatted.truncated) supports_prompt_context=\(qwenEngine.supportsPromptContext)")
            if !qwenEngine.supportsPromptContext {
                FileHandle.standardError.write(Data("warning: prompt hotwords disabled on \(qwenEngine.rawValue) (FH7); sending empty context — use --engine qwen-1.7b\n".utf8))
            }
        } else {
            context = ""
        }
        let log: @Sendable (String) -> Void = { Helper.shared.log($0) }
        let configuration = VoiceHelperConfiguration(executableURL: helper, onRequestTiming: { Helper.shared.record($0) })
        // The IME's defaults: zh-TW through OpenCC s2twp, the setting G cache limit.
        let q = Qwen3ASRRecognizer(
            engine: qwenEngine,
            modelDirectory: model, helper: configuration,
            idleTimeout: options.block == "c17" ? options.idleSeconds : SenseVoiceRecognizer.defaultIdleTimeout,
            outputScriptProvider: { .traditionalTW },
            contextProvider: { context },
            onLog: log)
        if qwenEngine == .qwen3ASR1p7B {
            qwen1p7B = q
        } else {
            qwen = q
        }
        senseVoice = q
        sampler = FootprintSampler()
    } else if let helper = options.helper {
        let log: @Sendable (String) -> Void = { Helper.shared.log($0) }
        let configuration = VoiceHelperConfiguration(executableURL: helper, onRequestTiming: { Helper.shared.record($0) })
        senseVoice = SenseVoiceRecognizer(
            idleTimeout: options.block == "c17" ? options.idleSeconds : SenseVoiceRecognizer.defaultIdleTimeout,
            makeBackend: SenseVoiceRecognizer.helperBackendFactory(configuration, onLog: log),
            onLog: log)
        sampler = FootprintSampler()
    } else {
        senseVoice = SenseVoiceRecognizer()
    }
    let engine: VoiceEngine = qwen1p7B != nil ? .qwen3ASR1p7B : (qwen != nil ? .qwen3ASR : .senseVoice)
    let router = VoiceRecognizerRouter(breeze: NoBreeze(), senseVoice: !engine.isQwen ? senseVoice : NoBreeze(),
                                       qwen: qwen, qwen1p7B: qwen1p7B,
                                       selectedEngine: { engine }, isVoiceEnabled: { true },
                                       isBreezeInstalled: { false })
    print("config engine=\(engine.rawValue) interval_s=\(options.interval) window_s=\(options.window) clips=\(clips.count) load_start=\(loadAverage())")
    let loadAtStart = currentLoad()
    if let sampler {
        print("mode helper block=\(options.block)")
        switch options.block {
        case "c17": try await blockC17(clips, router: router, options: options, sampler: sampler)
        case "c19": try await blockC19(clips, router: router, senseVoice: senseVoice, options: options)
        case "c20": try await blockC20(clips, router: router, senseVoice: senseVoice, options: options)
        case "long": try await blockLong(clips, router: router, options: options, sampler: sampler)
        default: try await blockBudget(clips, router: router, options: options, sampler: sampler)
        }
        await senseVoice.unloadAndWait()
        print("helper exits=\(Helper.shared.exitReasons.joined(separator: ",")) left=\(Helper.shared.currentPid == nil ? 0 : 1) load_end=\(loadAverage())")
        let loadAtEnd = currentLoad()
        let pending = loadAtStart > options.maxLoad || loadAtEnd > options.maxLoad
        print("block_load start=\(fmt(loadAtStart)) end=\(fmt(loadAtEnd)) max_allowed=\(fmt(options.maxLoad)) verdict=\(pending ? "PENDING_LOAD" : "LOAD_OK")")
        return
    }
    try await blockBudget(clips, router: router, options: options, sampler: nil)
}

func mb(_ bytes: UInt64) -> String { fmt(Double(bytes) / megabyte) }

/// Spec 031 J17-J20 (unchanged without a helper) plus, with one, Spec 030 Z11 and two-process J20.
@MainActor
func blockBudget(_ clips: [[Float]], router: VoiceRecognizerRouter, options: Options,
                 sampler: FootprintSampler?) async throws {
    // Warm-up: load SenseVoice so J17-J19 measure the loaded state (spec: "SenseVoice 已載入").
    _ = try await router.transcribe(clips[0])

    // J17 + J19: each clip with preview on and off, interleaved so load drift hits both.
    var on: [Double] = [], off: [Double] = [], latencies: [Double] = [], errors = 0
    for (i, clip) in clips.enumerated() {
        let a = await record(clip, router: router, preview: i % 2 == 0, options: options)
        let b = await record(clip, router: router, preview: i % 2 != 0, options: options)
        let (withPreview, without) = i % 2 == 0 ? (a, b) : (b, a)
        if let ms = withPreview.finalMs { on.append(ms) }
        if let ms = without.finalMs { off.append(ms) }
        latencies += withPreview.latenciesMs
        errors += a.errors + b.errors
    }
    print("J17 preview_latency_ms p50=\(fmt(percentile(latencies, 50))) p95=\(fmt(percentile(latencies, 95))) n=\(latencies.count) load=\(loadAverage())")
    print("J19 final_ms preview_on p50=\(fmt(percentile(on, 50))) p95=\(fmt(percentile(on, 95))) n=\(on.count)")
    print("J19 final_ms preview_off p50=\(fmt(percentile(off, 50))) p95=\(fmt(percentile(off, 95))) n=\(off.count)")
    print("J19 delta_ms p50=\(fmt(percentile(on, 50) - percentile(off, 50))) p95=\(fmt(percentile(on, 95) - percentile(off, 95))) errors=\(errors) load=\(loadAverage())")

    // J18 + J20: one long recording built from the public clips.
    var long: [Float] = []
    let target = Int(options.longSeconds * 16_000)
    while long.count < target { for clip in clips where long.count < target { long += clip.prefix(target - long.count) } }
    let loadBefore = loadAverage()
    sampler?.reset()
    let r = await record(long, router: router, preview: true, options: options, sampleCPU: true)
    func meanElapsed(near seconds: Double) -> Double {
        let near = r.previews.filter { abs($0.audioEnd - seconds) <= 1.0 }.map { $0.elapsed * 1000 }
        return near.isEmpty ? .nan : near.reduce(0, +) / Double(near.count)
    }
    let at10 = meanElapsed(near: 10), atEnd = meanElapsed(near: options.longSeconds - 1)
    print("J18 cpu_percent mean=\(fmt(r.cpuPercent)) peak_1s=\(fmt(r.peakCPUPercent)) previews=\(r.previews.count) max_window_s=\(fmt(r.previews.map(\.window).max() ?? .nan)) load_before=\(loadBefore) load_after=\(loadAverage())")
    print("J18 preview_ms near_10s=\(fmt(at10)) near_\(Int(options.longSeconds - 1))s=\(fmt(atEnd)) ratio=\(fmt(atEnd / at10 * 100))% final_ms=\(fmt(r.finalMs ?? .nan))")
    print("J20 peak_rss_mb=\(fmt(peakRSSMegabytes()))")
    guard let sampler else { return }
    let s = sampler.summary, mine = selfFootprint()
    print("Z11 final_ms p50=\(fmt(percentile(off, 50))) p95=\(fmt(percentile(off, 95))) n=\(off.count) (preview off, warm, clips <= 5 s)")
    print("J20 two_process_footprint_mb long_recording_max_sum=\(mb(s.maxSum)) self_lifetime_peak=\(mb(mine.peak)) helper_lifetime_peak=\(mb(s.helperPeak)) upper_bound=\(mb(mine.peak + s.helperPeak)) samples=\(s.samples)")
}

/// C17 + C18: memory before the first voice, then after each idle end (helper reaped).
@MainActor
func blockC17(_ clips: [[Float]], router: VoiceRecognizerRouter, options: Options,
              sampler: FootprintSampler) async throws {
    try? await Task.sleep(for: .seconds(1))
    let baseline = Double(selfFootprint().now) / megabyte
    print("C17 baseline_self_mb=\(fmt(baseline)) idle_s=\(options.idleSeconds) load=\(loadAverage())")
    var after: [Double] = [], cpuCheck: [(proc: Double, children: Double)] = []
    for i in 0 ..< options.cycles {
        let exitsBefore = Helper.shared.exitReasons.count
        let r = await record(clips[i % clips.count], router: router, preview: true, options: options)
        let pid = Helper.shared.currentPid
        var lastCPU = Helper.shared.liveUsage()?.cpuSeconds ?? 0
        let children0 = rusageSeconds(RUSAGE_CHILDREN)
        let deadline = uptime() + options.idleSeconds + 15
        while Helper.shared.exitReasons.count == exitsBefore, uptime() < deadline {
            if let u = Helper.shared.liveUsage() { lastCPU = u.cpuSeconds }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let reason = Helper.shared.exitReasons.count > exitsBefore ? Helper.shared.exitReasons.last! : "none"
        cpuCheck.append((lastCPU, rusageSeconds(RUSAGE_CHILDREN) - children0))
        try? await Task.sleep(for: .milliseconds(500))
        let alive = pid.map { kill($0, 0) == 0 || errno != ESRCH } ?? false
        let now = Double(selfFootprint().now) / megabyte
        after.append(now)
        print("C17 cycle=\(i + 1) reason=\(reason) helper_alive=\(alive ? 1 : 0) self_mb=\(fmt(now)) final_ms=\(fmt(r.finalMs ?? .nan)) errors=\(r.errors) load=\(loadAverage())")
    }
    let s = sampler.summary, mine = selfFootprint()
    print("C17 baseline_mb=\(fmt(baseline)) first_mb=\(fmt(after.first ?? .nan)) last_mb=\(fmt(after.last ?? .nan)) max_mb=\(fmt(after.max() ?? .nan)) max_minus_baseline_mb=\(fmt((after.max() ?? .nan) - baseline)) last_minus_first_mb=\(fmt((after.last ?? .nan) - (after.first ?? .nan))) cycles=\(after.count)")
    print("C18 two_process_footprint_mb max_sum=\(mb(s.maxSum)) self_lifetime_peak=\(mb(mine.peak)) helper_lifetime_peak=\(mb(s.helperPeak)) upper_bound=\(mb(mine.peak + s.helperPeak)) samples=\(s.samples)")
    // Unit check: the helper's CPU from proc_pid_rusage (last sample before the kill) against
    // RUSAGE_CHILDREN after the reap. Equal within sampling error means the tick conversion is right.
    let proc = cpuCheck.map(\.proc).reduce(0, +), children = cpuCheck.map(\.children).reduce(0, +)
    print("unit_check helper_cpu_s proc_pid_rusage=\(String(format: "%.3f", proc)) rusage_children=\(String(format: "%.3f", children))")
}

/// C19: cold start (spawn to `ready`, from `helper_launch`) and the first final after it.
@MainActor
func blockC19(_ clips: [[Float]], router: VoiceRecognizerRouter, senseVoice: any ManagedSpeechRecognizer,
              options: Options) async throws {
    _ = try await router.transcribe(clips[0])  // OpenCC loads once per IME process, not per helper
    var launch: [Double] = [], finals: [Double] = [], errors = 0
    for i in 0 ..< options.cold {
        await senseVoice.unloadAndWait()
        let n0 = Helper.shared.launches.count
        let r = await record(clips[i % clips.count], router: router, preview: false, options: options)
        let launches = Helper.shared.launches
        if launches.count > n0 { launch.append(launches[n0]) }
        if let ms = r.finalMs { finals.append(ms) }
        errors += r.errors
    }
    print("C19 cold_start_ms p50=\(fmt(percentile(launch, 50))) p95=\(fmt(percentile(launch, 95))) max=\(fmt(launch.max() ?? .nan)) n=\(launch.count)")
    print("C19 first_final_ms p50=\(fmt(percentile(finals, 50))) p95=\(fmt(percentile(finals, 95))) n=\(finals.count) errors=\(errors) load=\(loadAverage())")
}

/// C20: per request, the IME's round trip minus the helper's own inference time.
@MainActor
func blockC20(_ clips: [[Float]], router: VoiceRecognizerRouter, senseVoice: any ManagedSpeechRecognizer,
              options: Options) async throws {
    _ = try await router.transcribe(clips[0])
    var long: [Float] = []
    let target = 60 * 16_000
    while long.count < target { for clip in clips where long.count < target { long += clip.prefix(target - long.count) } }
    let window = Int(options.window * 16_000)
    func report(_ name: String) {
        let t = Helper.shared.requestTimings
        let overhead = t.map { $0.roundTripMs - $0.helperMs }
        print("C20 \(name) overhead_ms p50=\(fmt(percentile(overhead, 50))) p95=\(fmt(percentile(overhead, 95))) max=\(fmt(overhead.max() ?? .nan)) round_trip_p50=\(fmt(percentile(t.map(\.roundTripMs), 50))) helper_p50=\(fmt(percentile(t.map(\.helperMs), 50))) helper_p95=\(fmt(percentile(t.map(\.helperMs), 95))) samples=\(t.first?.samples ?? 0) n=\(t.count) load=\(loadAverage())")
        Helper.shared.clearTimings()
    }
    Helper.shared.clearTimings()
    for k in 0 ..< 50 {
        let start = (k * 16_000) % (long.count - window)
        _ = try await senseVoice.previewTranscribe(Array(long[start ..< start + window]))
    }
    report("window_\(Int(options.window))s")
    for _ in 0 ..< 10 { _ = try await senseVoice.transcribe(long) }
    report("long_60s")
}

/// The 1-minute load average as a number.
func currentLoad() -> Double {
    var l = [0.0, 0.0, 0.0]
    return getloadavg(&l, 3) == 3 ? l[0] : .nan
}

/// Spec 034 QW20, QW22: `--long-count` recordings of `--long-seconds` (built from the public clips,
/// each starting at a different clip), preview on. Final latency and the same-moment two-process sum.
@MainActor
func blockLong(_ clips: [[Float]], router: VoiceRecognizerRouter, options: Options,
               sampler: FootprintSampler) async throws {
    _ = try await router.transcribe(clips[0])
    let target = Int(options.longSeconds * 16_000)
    var finals: [Double] = [], errors = 0
    sampler.reset()
    for k in 0 ..< options.longCount {
        var long: [Float] = []
        var i = k
        while long.count < target {
            long += clips[i % clips.count].prefix(target - long.count)
            i += 1
        }
        let r = await record(long, router: router, preview: true, options: options)
        if let ms = r.finalMs { finals.append(ms) }
        errors += r.errors
        print("long run=\(k + 1) final_ms=\(fmt(r.finalMs ?? .nan)) previews=\(r.previews.count) errors=\(r.errors) load=\(loadAverage())")
    }
    let s = sampler.summary, mine = selfFootprint()
    print("QW22 long_final_ms p50=\(fmt(percentile(finals, 50))) p95=\(fmt(percentile(finals, 95))) max=\(fmt(finals.max() ?? .nan)) n=\(finals.count) seconds=\(fmt(options.longSeconds)) errors=\(errors)")
    print("QW20 two_process_footprint_mb max_sum=\(mb(s.maxSum)) self_lifetime_peak=\(mb(mine.peak)) helper_lifetime_peak=\(mb(s.helperPeak)) upper_bound=\(mb(mine.peak + s.helperPeak)) samples=\(s.samples)")
}

do {
    try await main()
} catch {
    FileHandle.standardError.write(Data("taipo-asr-preview: \(VoicePrivacyLog.redactHomePath("\(error)"))\n".utf8))
    exit(1)
}
