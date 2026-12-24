import Accelerate
import Foundation

// Spec 012: voice input. Everything here is pure logic; the microphone, the recognizer, timers
// and the client are injected so the hold / release state machine is unit-tested with fakes.

/// The "語音輸入" switch and model location, shared by the IME and the Taipo app.
public enum VoiceSettings {
    public static let enabledKey = "voiceInputEnabled"
    /// Posted (distributed) by the Taipo app when the switch changes or the model is downloaded.
    public static let changed = Notification.Name("com.unknowntpo.inputmethod.Taipo.voiceSettingsChanged")

    /// Breeze-ASR-25 GGML q5_0 (W4 decision), pinned to one Hugging Face revision.
    public static let modelFileName = "ggml-breeze-asr-25-q5_0.bin"
    public static let modelDownloadURL = URL(string:
        "https://huggingface.co/shdennlin/breeze-asr-25-ggml/resolve/36c726093efe1760d1dd39c3cfe8b6a7282437d1/ggml-breeze-asr-25-q5_0.bin")!
    public static let modelSHA256 = "f51573bd6ef9b1fac0bd09a1652eda58a1a638d824a08771ccdee1102fe5990a"
    public static let modelBytes: Int64 = 1_080_732_091

    public static var modelDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Taipo/models")
        #else
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Taipo/models")
        #endif
    }
    public static var modelURL: URL { modelDirectory.appendingPathComponent(modelFileName) }

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.bool(forKey: enabledKey) ?? false
    }

    public static func setEnabled(_ value: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults,
                                  notify: () -> Void = postVoiceSettingsChanged) {
        defaults?.set(value, forKey: enabledKey)
        notify()
    }

    public static func isModelInstalled(at url: URL = modelURL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// W3 / Spec 030 Z5: right Shift is only intercepted when the switch is on and the selected backend's files are installed.
    public static func isAvailable(
        defaults: UserDefaults? = DecisionSettings.sharedDefaults,
        modelURL: URL = modelURL,
        sherpaLibraryURL: URL = sherpaLibraryURL,
        senseVoiceModelURL: URL = senseVoiceModelURL,
        senseVoiceTokensURL: URL = senseVoiceTokensURL
    ) -> Bool {
        guard isEnabled(in: defaults) else { return false }
        if isExperimentalSenseVoiceEnabled(in: defaults) {
            return isSenseVoiceInstalled(
                libraryURL: sherpaLibraryURL,
                modelURL: senseVoiceModelURL,
                tokensURL: senseVoiceTokensURL
            )
        }
        return isModelInstalled(at: modelURL)
    }
}

/// Behavior 4: trim the ends and delete standalone fillers 嗯 / 呃 / 欸. A filler is standalone when
/// it forms a whole word between separators (start, end, whitespace or punctuation); "嗯哼" or
/// "欸你好" are kept. The separator before the filler goes with it, or the one after at the start.
public enum FillerFilter {
    public static let fillers: Set<Character> = ["嗯", "呃", "欸"]

    public static func clean(_ text: String) -> String {
        var runs: [(text: String, isSeparator: Bool)] = []
        for c in text {
            let sep = isSeparator(c)
            if let last = runs.last, last.isSeparator == sep { runs[runs.count - 1].text.append(c) }
            else { runs.append((String(c), sep)) }
        }
        var i = 0
        while i < runs.count {
            let run = runs[i]
            guard !run.isSeparator, run.text.allSatisfy(fillers.contains) else { i += 1; continue }
            if i > 0 {
                runs.removeSubrange((i - 1)...i)  // the separator before goes with the filler
                i -= 1
            } else {
                runs.removeSubrange(0...min(1, runs.count - 1))
            }
        }
        let joined = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.contains(where: { !isSeparator($0) }) ? joined : ""
    }

    private static func isSeparator(_ c: Character) -> Bool {
        c.isWhitespace || c.isPunctuation || c.isSymbol
    }
}

/// What voice input sees of the keyboard.
public enum VoiceEvent: Equatable, Sendable { case triggerDown, triggerUp, escape, otherKey }

/// Behavior 1: the trigger is right Shift (keyCode 60) pressed alone, seen as `flagsChanged`.
/// 2026-10-26: was right Command, which did nothing on the user's Mac (cause not investigated).
public enum RightShift {
    public static let keyCode: UInt16 = 60
    /// Device-independent bits of NSEvent.ModifierFlags. The left/right device bits are not
    /// used: they were absent from the events the IME received (2026-10-26, right ⌘ and the
    /// left-⇧ toggle both never fired), so the side comes from the keyCode alone.
    static let shift: UInt = 1 << 17
    static let control: UInt = 1 << 18, option: UInt = 1 << 19, command: UInt = 1 << 20, function: UInt = 1 << 23

    /// Maps one `flagsChanged` event. Any other modifier change is `.otherKey`, so a shortcut
    /// held from right Shift discards the recording. A capital letter typed with right Shift is
    /// a keyDown while armed, which also resets and passes the key on (W1).
    public static func event(keyCode: UInt16, flags: UInt) -> VoiceEvent {
        guard keyCode == Self.keyCode else { return .otherKey }
        guard flags & shift != 0 else { return .triggerUp }
        return flags & (control | option | command | function) == 0 ? .triggerDown : .otherKey
    }
}

/// Records 16 kHz mono Float32 into memory (Behavior 2). Never writes audio to disk.
public protocol VoiceRecorder: AnyObject {
    func start() throws
    /// Stops and returns the samples recorded since `start`.
    func stop() -> [Float]
    /// Stops and discards.
    func cancel()
    /// Spec 031 Behavior 9: the newest `maxSamples` samples recorded so far, without stopping or
    /// consuming them; empty when not recording. `stop()` still returns the whole recording.
    func snapshot(maxSamples: Int) -> [Float]
}

/// Spec 031 Behavior 9: the in-memory sample store behind a recorder. A snapshot copies the tail and
/// leaves the store as it was, so `take()` returns the same samples whether or not snapshots were read.
public struct VoiceSampleBuffer: Sendable {
    public let capacity: Int
    public private(set) var samples: [Float] = []

    public init(capacity: Int) { self.capacity = capacity }

    /// Appends up to the capacity; the rest is dropped.
    public mutating func append<C: Collection>(_ frames: C) where C.Element == Float {
        let room = capacity - samples.count
        if room > 0 { samples.append(contentsOf: frames.prefix(room)) }
    }

    public func snapshot(maxSamples: Int) -> [Float] {
        Array(samples.suffix(max(0, maxSamples)))
    }

    /// Returns every sample and empties the store.
    public mutating func take() -> [Float] {
        defer { samples = [] }
        return samples
    }

    public mutating func clear() { samples.removeAll(keepingCapacity: true) }
}

/// Turns 16 kHz mono samples into text (Behavior 3). Must honour task cancellation.
public protocol SpeechRecognizer: AnyObject, Sendable {
    func transcribe(_ samples: [Float]) async throws -> String
    /// The recognition timeout `VoiceSession` waits for `transcribe(samples)` (Spec 012: 10 s).
    /// Spec 034 Behavior 8 (2026-11-25): Qwen's budget grows with the chunk count. A wrapper must
    /// forward this, or the session cuts a long Qwen final at 10 s.
    func recognitionTimeout(for samples: [Float]) -> TimeInterval
}

public extension SpeechRecognizer {
    func recognitionTimeout(for samples: [Float]) -> TimeInterval { VoiceSession.recognitionTimeout }
}

/// Spec 031: what one preview inference produced.
public enum VoicePreviewOutcome: Sendable, Equatable {
    /// The preview ran; the text is the engine's output (s2twp applied, `FillerFilter` not yet).
    case text(String)
    /// The recognizer was busy (a refresh, the final inference or another preview); nothing was queued.
    case skipped
    /// The selected engine does not preview (Breeze, OD4); nothing ran.
    case inactive
    /// Spec 034 Behavior 5: the tail window has no speech; no request was sent and the bar keeps
    /// the last preview text.
    case gated
}

/// Spec 031 Behavior 8: a recognizer that can also run a preview inference on 16 kHz mono samples.
/// A preview never waits in line: when the recognizer is busy it returns `.skipped` at once.
public protocol VoicePreviewRecognizer: SpeechRecognizer {
    func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome
    /// The preview interval for the engine selected now: Spec 031 I = 0.4 s, Spec 034 I_Q = 0.8 s.
    /// Read once when a recording starts.
    var previewInterval: Double { get }
    /// Spec 034 Behavior 11 (QW32): the selected engine's warm-up hint and helper state, or nil when
    /// the engine has no hint. Read on the main actor at every redraw, so it must never block.
    var warmUp: VoiceWarmUp? { get }
}

public extension VoicePreviewRecognizer {
    var previewInterval: Double { VoiceSession.previewInterval }
    var warmUp: VoiceWarmUp? { nil }
}

/// Spec 034 QW32: what the bar needs to tell a cold start in this recording from a warm helper.
public struct VoiceWarmUp: Equatable, Sendable {
    /// The bar text, for example 「Qwen 載入中…」.
    public let hint: String
    /// The helper is launched and `ready` has not come back yet.
    public let isStarting: Bool
    /// Helper launches begun so far, counted when a launch starts.
    public let launches: Int

    public init(hint: String, isStarting: Bool, launches: Int) {
        self.hint = hint
        self.isStarting = isStarting
        self.launches = launches
    }
}

/// Spec 031 Behavior 11: the non-content preview counters of one recording.
public struct VoicePreviewSummary: Sendable, Equatable {
    public var runs = 0
    public var skips = 0
    public var errors = 0
    /// Spec 034 Behavior 13: ticks whose tail window the gate rejected (no request sent).
    public var gated = 0
    /// Elapsed time of each finished preview inference, in ms.
    public var elapsedMs: [Double] = []
    public var maxWindowSeconds = 0.0

    public init() {}

    public var p50Ms: Double {
        guard !elapsedMs.isEmpty else { return 0 }
        let sorted = elapsedMs.sorted()
        return sorted[(sorted.count - 1) / 2]
    }

    public var maxMs: Double { elapsedMs.max() ?? 0 }
}

/// Spec 031 Behavior 5: fits the preview text into the bar. The text keeps its end; when it is too
/// wide, characters are dropped from the start and the line starts with "…".
public enum VoicePreviewLine {
    public static let ellipsis = "…"

    public static func fit(_ text: String, maxWidth: Double, measure: (String) -> Double) -> String {
        guard measure(text) > maxWidth else { return text }
        var tail = Substring(text.hasPrefix(ellipsis) ? String(text.dropFirst()) : text)
        while !tail.isEmpty, measure(ellipsis + tail) > maxWidth { tail = tail.dropFirst() }
        return tail.isEmpty ? "" : ellipsis + tail
    }
}

/// Spec 031 Behavior 5, OD8: the bar width while recording never shrinks within one recording and
/// never exceeds `maximum`. `reset()` at the start of each recording.
public struct VoiceBarWidth: Sendable {
    public static let maximum = 560.0
    private var widest = 0.0

    public init() {}

    public mutating func reset() { widest = 0 }

    public mutating func width(needed: Double) -> Double {
        widest = min(Self.maximum, max(widest, needed))
        return widest
    }
}

/// What the floating bar shows (Behavior 8). The composition area is never used for voice status.
public enum VoiceBar: Equatable, Sendable {
    case hidden
    /// Recording, but no microphone levels yet (W16): muted bars with a travelling pulse.
    case arming
    /// Recording; one smoothed level per band, 0…1 (see `VoiceSpectrum`, `LevelSmoother`), and the
    /// preview text (Spec 031), empty when there is none. Before the first preview text, a Qwen helper
    /// that cold-started in this recording shows its hint here instead (Spec 034 QW32); the hint is never inserted.
    case listening(levels: [Float], text: String = "")
    case recognizing
    /// One line, shown for `VoiceSession.errorDuration`.
    case error(String)
}

/// W13: the bar's band levels from 16 kHz microphone samples. Each 512-sample frame (32 ms) gets
/// its mean removed and a Hann window, then a real DFT (vDSP). The bins between 400 and 4000 Hz,
/// where speech is, are grouped into 9 bands that widen with frequency. A band's mean power in dB
/// maps from `floorDB` (0) to `ceilingDB` (1), then ×`gain` and ^`curve`, clamped; each inner band
/// then blends 15% of each neighbour. The approach and constants follow Handy's audio visualizer
/// (MIT, github.com/cjpais/Handy), reimplemented here.
public struct VoiceSpectrum {
    public static let bandCount = 9, windowSize = 512
    public static let sampleRate = 16_000.0
    public static let lowHz = 400.0, highHz = 4000.0
    /// The dB scale is per-bin power relative to the window size, not dBFS: speech lands around
    /// -32, a quiet room around -48.
    public static let floorDB: Float = -68, ceilingDB: Float = -30, gain: Float = 1.3, curve: Float = 0.7

    /// The DFT bins of each band; band b spans lowHz + (highHz - lowHz) × (b / 9)² up to (b + 1).
    public static let bins: [Range<Int>] = (0..<bandCount).map { b in
        func bin(_ fraction: Double) -> Int {
            let hz = lowHz + (highHz - lowHz) * fraction * fraction
            return min(windowSize / 2, Int(hz * Double(windowSize) / sampleRate))
        }
        let start = bin(Double(b) / Double(bandCount))
        return start..<max(start + 1, bin(Double(b + 1) / Double(bandCount)))
    }

    private static let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                            count: windowSize, isHalfWindow: false)
    /// Shared and never destroyed; vDSP DFT setups are safe to use from several threads.
    nonisolated(unsafe) private static let setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(windowSize), .FORWARD)!
    private var pending: [Float] = []

    public init() {}

    /// Adds samples; returns band levels each time a full window has arrived, else nil. The
    /// newest `windowSize` samples are used and the rest dropped, so the bars stay current.
    public mutating func feed(_ samples: [Float]) -> [Float]? {
        pending.append(contentsOf: samples)
        guard pending.count >= Self.windowSize else { return nil }
        let frame = Array(pending.suffix(Self.windowSize))
        pending.removeAll(keepingCapacity: true)
        return Self.blend(levels(of: frame))
    }

    private func levels(of frame: [Float]) -> [Float] {
        let centered = vDSP.add(-vDSP.mean(frame), frame)
        let windowed = vDSP.multiply(centered, Self.window)
        // complexReal takes the even samples as the real part and the odd ones as the imaginary.
        let even = stride(from: 0, to: Self.windowSize, by: 2).map { windowed[$0] }
        let odd = stride(from: 1, to: Self.windowSize, by: 2).map { windowed[$0] }
        var re = [Float](repeating: 0, count: Self.windowSize / 2), im = re
        vDSP_DFT_Execute(Self.setup, even, odd, &re, &im)
        // vDSP's real DFT is 2× the textbook DFT; im[0] holds Nyquist, not part of any band.
        let n = Float(Self.windowSize)
        return Self.bins.map { range in
            var power: Float = 0
            for k in range where k < Self.windowSize / 2 {
                let x = re[k] / 2, y = k == 0 ? 0 : im[k] / 2
                power += x * x + y * y
            }
            let mean = power / Float(range.count)
            let db: Float = mean > 1e-12 ? 10 * log10(mean) - 20 * log10(n) : -80
            return Self.level(db: db)
        }
    }

    /// The dB → 0…1 mapping.
    public static func level(db: Float) -> Float {
        let normalized = min(1, max(0, (db - floorDB) / (ceilingDB - floorDB)))
        return min(1, max(0, pow(normalized * gain, curve)))
    }

    /// Each inner band keeps 70% and takes 15% from each neighbour (from the unblended values).
    public static func blend(_ levels: [Float]) -> [Float] {
        guard levels.count > 2 else { return levels }
        var out = levels
        for i in 1..<(levels.count - 1) { out[i] = 0.7 * levels[i] + 0.15 * (levels[i - 1] + levels[i + 1]) }
        return out
    }
}

/// W17: per-band exponential smoothing for the bars, previous × 0.7 + new × 0.3, from 0.
public struct LevelSmoother: Sendable {
    public static let keep: Float = 0.7
    private var levels: [Float] = []

    public init() {}

    public mutating func smooth(_ new: [Float]) -> [Float] {
        if levels.count != new.count { levels = Array(repeating: 0, count: new.count) }
        levels = zip(levels, new).map { Self.keep * $0 + (1 - Self.keep) * $1 }
        return levels
    }
}

/// W18, W25: the bar's visibility. Every show and hide takes a new generation; a finished
/// fade-out orders the panel out only if nothing came after its hide, so a new session is never
/// hidden by an old fade. A show fades in whenever the bar is not fully on screen, and a fade-out
/// that ends after a show restores the bar, so no order of shows and hides leaves it transparent.
public struct BarFade: Sendable {
    /// What a show does to the panel.
    public enum Show: Sendable, Equatable {
        /// Order the panel in and fade it to fully opaque.
        case fadeIn
        /// The bar is already on screen and opaque; only its content or width changes.
        case keep
    }

    /// What the panel does when a fade-out ends.
    public enum FadeOutEnd: Sendable, Equatable {
        /// No show came after this hide: order the panel out.
        case orderOut
        /// A show came after this hide: make sure the panel is on screen and opaque.
        case restore
        /// A later hide owns the panel.
        case ignore
    }

    private var generation = 0
    public private(set) var isShown = false

    public init() {}

    /// `visible` and `opaque` describe the panel now; a bar marked shown but not on screen is shown again.
    @discardableResult public mutating func show(visible: Bool = false, opaque: Bool = false) -> Show {
        if isShown && visible && opaque { return .keep }
        isShown = true
        generation += 1
        return .fadeIn
    }

    /// Returns the token the fade-out passes to `fadeOutEnded`, or nil when the bar is already hidden.
    public mutating func hide() -> Int? {
        guard isShown else { return nil }
        isShown = false
        generation += 1
        return generation
    }

    public func fadeOutEnded(_ hide: Int) -> FadeOutEnd {
        if hide == generation { return .orderOut }
        return isShown ? .restore : .ignore
    }
}

/// W13: lets at most one level update through per `interval` (30 per second).
public struct LevelThrottle: Sendable {
    public static let interval = 1.0 / 30
    private var last: Double?

    public init() {}

    public mutating func allow(at time: Double) -> Bool {
        if let last, time - last < Self.interval { return false }
        last = time
        return true
    }
}

/// The input client as voice input sees it.
@MainActor public protocol VoiceHost: AnyObject {
    /// Sends the current composition, if any (Behavior 1: composing, then right Shift).
    func commitComposition()
    /// Shows, updates or hides the floating bar (Behavior 8).
    func showVoiceBar(_ bar: VoiceBar)
    /// Inserts recognized text at the cursor (Behavior 5).
    func insertVoiceText(_ text: String)
}

/// One finished voice input, used to summarize recognition in the IME log (W10).
public struct VoiceReport: Sendable, Equatable {
    public let audioSeconds: Double
    public let recognitionSeconds: Double
    public let text: String?
    public let error: String?
}

/// The hold / release state machine (Spec 012 Behavior 1, 2, 5, 7).
@MainActor public final class VoiceSession {
    public enum State: Equatable, Sendable { case idle, armed, recording, recognizing }

    public static let minimumHold = 0.3
    public static let maximumRecording = 60.0
    nonisolated public static let recognitionTimeout = 10.0
    public static let errorDuration = 2.0
    /// Spec 012 Behavior 10.
    public static let secureInputMessage = "安全輸入開啟中，不能使用語音"
    /// Spec 031 OD2: the preview interval I.
    nonisolated public static let previewInterval = 0.4
    /// Spec 031 OD3: the preview tail window W.
    nonisolated public static let previewWindow = 8.0
    static let sampleRate = 16_000.0

    public private(set) var state = State.idle
    public weak var host: VoiceHost?
    public var onReport: ((VoiceReport) -> Void)?
    /// Spec 031 Behavior 11: one summary per recording when the recognizer previews. Never holds text.
    public var onPreviewSummary: ((VoicePreviewSummary) -> Void)?

    private let recorder: VoiceRecorder
    private let recognizer: SpeechRecognizer
    private let isAvailable: () -> Bool
    private let isSecureInput: () -> Bool
    private let schedule: (Double, @escaping @MainActor () -> Void) -> Void
    private let now: () -> Double
    /// Bumped on every transition out of a timed state, so stale timers and late results are ignored.
    private var generation = 0
    private var showsError = false
    private var smoother = LevelSmoother()
    /// Recording was started by a tap and runs until the next tap (W20).
    private var handsFree = false
    /// In hands-free recording, right Shift is down again; its release stops (W21).
    private var stopPending = false
    private var task: Task<Void, Never>?

    // Spec 031 preview state, per recording.
    private var previewTask: Task<Void, Never>?
    /// The recording whose preview inference is in flight (Behavior 3: at most one).
    private var previewInFlight: Int?
    private var previewText = ""
    /// Spec 034 QW32 (2026-11-25): helper launches when this recording started; nil until known.
    private var warmUpBaseline: Int?
    /// QW32: a helper cold start happened in this recording, so the hint shows until it ends.
    private var coldStarted = false
    /// QW32: the hint ended in this recording (the first preview text or a preview error came back).
    private var warmUpOver = false
    /// The last smoothed levels, so a preview result can redraw the bar with the current waveform.
    private var lastLevels: [Float]?
    private var recordingStarted = 0.0
    /// Non-nil while recording with a preview recognizer; emitted once when the recording ends.
    private var previewSummary: VoicePreviewSummary?
    private(set) var previewLaunches = 0
    /// Whether a preview inference of any recording is in flight (tests).
    var isPreviewInFlight: Bool { previewInFlight != nil }

    /// A fixed interval from the caller (budget bench); nil means the recognizer's own.
    private let fixedInterval: Double?
    /// The interval of the current recording (Spec 034 Behavior 11: I_Q for Qwen).
    private var interval: Double
    private let window: Double

    /// `previewInterval` and `previewWindow` exist for the Spec 031 budget bench; the IME uses the
    /// defaults (OD2, OD3). Without `previewInterval`, each recording uses the recognizer's
    /// `previewInterval` (Spec 034 Behavior 11).
    public init(recorder: VoiceRecorder, recognizer: SpeechRecognizer, isAvailable: @escaping () -> Bool,
                isSecureInput: @escaping () -> Bool = { false },
                schedule: @escaping (Double, @escaping @MainActor () -> Void) -> Void, now: @escaping () -> Double,
                previewInterval: Double? = nil, previewWindow: Double = VoiceSession.previewWindow) {
        self.fixedInterval = previewInterval
        self.interval = previewInterval ?? VoiceSession.previewInterval
        self.window = previewWindow
        self.recorder = recorder
        self.recognizer = recognizer
        self.isAvailable = isAvailable
        self.isSecureInput = isSecureInput
        self.schedule = schedule
        self.now = now
    }

    /// Returns true when voice input took the event. For a keyDown that means the app must not
    /// receive it; for right Shift it means voice input acted (W3).
    @discardableResult public func handle(_ event: VoiceEvent) -> Bool {
        if state == .recording || state == .recognizing, event == .escape || event == .otherKey {
            // Spec 012 Behavior 10: the key goes where it would go without Secure Input.
            let consumed = state == .recording && event == .escape
            if stopForSecureInput() { return consumed }
        }
        switch (state, event) {
        case (.idle, .triggerDown):
            guard isAvailable() else { return false }
            clearError()
            state = .armed
            generation += 1
            let armed = generation
            schedule(Self.minimumHold) { [weak self] in
                guard let self, self.state == .armed, self.generation == armed else { return }
                self.beginRecording()
            }
            return true
        case (.armed, .triggerDown):
            return true  // Electron apps deliver each flagsChanged twice; the repeat changes nothing
        case (.recording, .triggerDown):
            if handsFree { stopPending = true }  // the stopping tap; it stops on release (W21)
            return true
        case (.armed, .triggerUp):
            // A lone tap, shorter than minimumHold: hands-free recording until the next tap (W20).
            handsFree = true
            beginRecording()
            return true
        case (.armed, _):
            reset()  // Shift+letter (a capital) or a shortcut: the key goes to the app
            return false
        case (.recording, .triggerUp):
            // In hands-free mode only the release of a second press stops; a repeated up of the
            // starting tap changes nothing (W22).
            guard !handsFree || stopPending else { return true }
            finishRecording()
            return true
        case (.recording, .escape):
            recorder.cancel()
            endPreview()
            reset()
            host?.showVoiceBar(.hidden)
            return true
        case (.recording, _):
            recorder.cancel()
            endPreview()
            reset()
            host?.showVoiceBar(.hidden)
            return false
        case (.idle, .escape), (.idle, .otherKey):
            clearError()
            return false
        default:
            return false
        }
    }

    /// Focus left the client, or ✕ on the bar (W12): stop and discard whatever is in progress.
    public func cancel() {
        if state == .recording {
            recorder.cancel()
            endPreview()
        }
        if state == .recording || state == .recognizing { host?.showVoiceBar(.hidden) }
        task?.cancel()
        reset()
        clearError()
    }

    /// Spec 012 W26: the microphone failed after `start()` returned (the device starts off the main
    /// thread). The same error as a start that throws; the recording is discarded and the recorder
    /// cancelled, so a `MutingRecorder` restores the output (Spec 027).
    public func microphoneFailed(_ message: String) {
        guard state == .recording else { return }
        recorder.cancel()
        endPreview()
        fail("麥克風無法使用：\(message)")
    }

    /// The microphone band levels, 0…1, from `VoiceSpectrum`; shown smoothed (W17) and only while
    /// recording (W11). The first update ends arming (W16).
    public func updateLevels(_ levels: [Float]) {
        guard state == .recording else { return }
        if stopForSecureInput() { return }
        let smoothed = smoother.smooth(levels)
        lastLevels = smoothed
        host?.showVoiceBar(.listening(levels: smoothed, text: barText()))
    }

    /// Spec 034 QW32 (2026-11-25): the preview text, or the warm-up hint while there is none. A
    /// helper launch that began after this recording started (or is starting now) counts as a cold
    /// start; the hint then stays until the first preview text or a preview error, even after
    /// `ready`. A warm helper never shows it. The hint lives only here, never in `previewText`, so
    /// it is never inserted or logged.
    private func barText() -> String {
        guard previewText.isEmpty, !warmUpOver, let previewer = recognizer as? VoicePreviewRecognizer,
              let warmUp = previewer.warmUp else { return previewText }
        let baseline = warmUpBaseline ?? warmUp.launches
        warmUpBaseline = baseline
        if warmUp.isStarting || warmUp.launches != baseline { coldStarted = true }
        return coldStarted ? warmUp.hint : previewText
    }

    /// Waits for the pending recognition (tests and tools).
    public func settle() async { await task?.value }

    /// Waits for the latest preview inference (tests and tools).
    public func settlePreview() async { await previewTask?.value }

    private func reset() {
        state = .idle
        handsFree = false
        stopPending = false
        generation += 1
    }

    private func beginRecording() {
        if stopForSecureInput() { return }  // before the composition is sent
        host?.commitComposition()
        if stopForSecureInput() { return }  // it may have turned on inside that call
        do {
            try recorder.start()
        } catch {
            fail("麥克風無法使用：\(error.localizedDescription)")
            return
        }
        state = .recording
        smoother = LevelSmoother()
        previewText = ""
        coldStarted = false
        warmUpOver = false
        warmUpBaseline = (recognizer as? VoicePreviewRecognizer)?.warmUp?.launches
        lastLevels = nil
        host?.showVoiceBar(.arming)
        let recording = generation
        schedule(Self.maximumRecording) { [weak self] in
            guard let self, self.state == .recording, self.generation == recording else { return }
            self.finishRecording()
        }
        if let previewer = recognizer as? VoicePreviewRecognizer {
            interval = fixedInterval ?? previewer.previewInterval
            previewSummary = VoicePreviewSummary()
            recordingStarted = now()
            schedulePreviewTick(1, recording: recording)
        }
    }

    // MARK: Spec 031 preview

    /// Behavior 2: tick n is due at recording start + n × I, so the ticks do not drift.
    private func schedulePreviewTick(_ n: Int, recording: Int) {
        let due = recordingStarted + Double(n) * interval
        schedule(max(0, due - now())) { [weak self] in
            guard let self, self.state == .recording, self.generation == recording else { return }
            self.schedulePreviewTick(n + 1, recording: recording)
            self.previewTick(recording: recording)
        }
    }

    /// Behavior 3, 4: skip while a preview is in flight; otherwise run one on the tail window.
    private func previewTick(recording: Int) {
        guard let previewer = recognizer as? VoicePreviewRecognizer else { return }
        if stopForSecureInput() { return }
        if previewInFlight == recording {
            previewSummary?.skips += 1
            return
        }
        let window = Int(self.window * Self.sampleRate)
        let snapshot = recorder.snapshot(maxSamples: window + 1)
        let trimmed = snapshot.count > window
        let samples = trimmed ? Array(snapshot.suffix(window)) : snapshot
        if var summary = previewSummary {
            summary.maxWindowSeconds = max(summary.maxWindowSeconds, Double(samples.count) / Self.sampleRate)
            previewSummary = summary
        }
        previewInFlight = recording
        previewLaunches += 1
        let started = now()
        previewTask = Task { [weak self] in
            let result: Result<VoicePreviewOutcome, Error>
            do { result = .success(try await previewer.preview(samples)) } catch { result = .failure(error) }
            self?.previewFinished(result, recording: recording, trimmed: trimmed, started: started)
        }
    }

    /// Behavior 7: only a result for the recording still in progress updates the bar.
    private func previewFinished(_ result: Result<VoicePreviewOutcome, Error>, recording: Int, trimmed: Bool,
                                 started: Double) {
        if previewInFlight == recording { previewInFlight = nil }
        guard state == .recording, generation == recording else { return }
        if stopForSecureInput() { return }
        switch result {
        case let .success(.text(text)):
            previewSummary?.runs += 1
            previewSummary?.elapsedMs.append((now() - started) * 1000)
            let cleaned = FillerFilter.clean(text)
            previewText = cleaned.isEmpty || !trimmed ? cleaned : VoicePreviewLine.ellipsis + cleaned
            if !previewText.isEmpty { warmUpOver = true }  // QW32: the first preview text ends the hint
            if let lastLevels { host?.showVoiceBar(.listening(levels: lastLevels, text: barText())) }
        case .success(.skipped):
            previewSummary?.skips += 1
        case .success(.inactive):
            break
        case .success(.gated):
            previewSummary?.gated += 1  // Spec 034 Behavior 5: nothing sent; the old text stays
        case .failure:
            previewSummary?.errors += 1  // Behavior 11 / J11: no error on the bar; the old text stays
            warmUpOver = true  // QW32: a failed launch or decode ends the hint
        }
    }

    /// Behavior 11: one summary when a recording ends (release, cap, Esc, other key, ✕, focus loss).
    private func endPreview() {
        guard let summary = previewSummary else { return }
        previewSummary = nil
        onPreviewSummary?(summary)
    }

    private func finishRecording() {
        if stopForSecureInput() { return }
        let samples = recorder.stop()
        endPreview()
        state = .recognizing
        handsFree = false
        stopPending = false
        generation += 1
        let current = generation
        host?.showVoiceBar(.recognizing)
        let audioSeconds = Double(samples.count) / Self.sampleRate
        let started = now()
        let recognizer = recognizer
        let timeout = recognizer.recognitionTimeout(for: samples)
        task = Task { [weak self] in
            let result: Result<String, Error>
            do { result = .success(try await recognizer.transcribe(samples)) } catch { result = .failure(error) }
            guard let self, self.state == .recognizing, self.generation == current else { return }
            let seconds = self.now() - started
            switch result {
            case let .success(text):
                self.deliver(text, audioSeconds: audioSeconds, seconds: seconds)
            case let .failure(error):
                self.fail("辨識失敗：\(error.localizedDescription)")
                self.onReport?(VoiceReport(audioSeconds: audioSeconds, recognitionSeconds: seconds, text: nil, error: "\(error)"))
            }
        }
        schedule(timeout) { [weak self] in
            guard let self, self.state == .recognizing, self.generation == current else { return }
            self.task?.cancel()
            self.fail("辨識逾時")
            self.onReport?(VoiceReport(audioSeconds: audioSeconds, recognitionSeconds: timeout,
                                       text: nil, error: "timeout"))
        }
    }

    private func deliver(_ text: String, audioSeconds: Double, seconds: Double) {
        if stopForSecureInput() { return }
        reset()
        let delivering = generation
        let cleaned = FillerFilter.clean(text)
        host?.showVoiceBar(.hidden)
        if !cleaned.isEmpty {
            // Each host call can cancel this voice input (focus loss) or see Secure Input turn on.
            guard generation == delivering else { return }
            if stopForSecureInput() { return }
            host?.commitComposition()
            guard generation == delivering else { return }
            if stopForSecureInput() { return }
            host?.insertVoiceText(cleaned)
        }
        onReport?(VoiceReport(audioSeconds: audioSeconds, recognitionSeconds: seconds, text: cleaned, error: nil))
    }

    /// Spec 012 Behavior 10: a checkpoint. If macOS Secure Input is on now, discards whatever is in
    /// progress and says why; true when it did.
    private func stopForSecureInput() -> Bool {
        guard isSecureInput() else { return false }
        if state == .recording {
            recorder.cancel()
            endPreview()
        }
        task?.cancel()
        previewText = ""
        fail(Self.secureInputMessage)
        return true
    }

    /// Behavior 7: one line for 2 s, nothing sent, keys keep working. Under Secure Input every
    /// failure shows the Secure Input message (Behavior 10).
    private func fail(_ message: String) {
        reset()
        showsError = true
        host?.showVoiceBar(.error(isSecureInput() ? Self.secureInputMessage : message))
        let shown = generation
        schedule(Self.errorDuration) { [weak self] in
            guard let self, self.showsError, self.generation == shown else { return }
            self.clearError()
        }
    }

    private func clearError() {
        guard showsError else { return }
        showsError = false
        host?.showVoiceBar(.hidden)
    }
}

