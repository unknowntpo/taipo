// Spec 033 test-only fake helper (FC13): the real helper's channel setup and parent watch, but no
// model. It answers each request by a scripted step, so CI can test real crashes, hangs, protocol
// errors and orphans. Not shipped in Taipo.app.
//
// Environment:
//   TAIPO_FAKE_HELPER_RECORD  file; each launch appends "launch <pid>", each request
//                             "req <type> <id> <payload bytes>", and "overlap" if a second request
//                             arrived before the response was sent.
//   TAIPO_FAKE_HELPER_PLAN    JSON file: an array with one step list per launch, chosen by the
//                             number of "launch" lines already recorded. Steps apply to requests in
//                             order; after the list ends: load → ready, transcribe → "samples=<n>".
//                             A version 2 `load` also appends "qwenload language=<l> cache=<bytes>"
//                             and "qwenmodel audio=1 dir=<last path component>" (Stage 5).
//
//   TAIPO_FAKE_HELPER_SIGNAL_PROBE=1  install a no-op SIGUSR1 handler that only the parent-watch
//                             thread can take, so a SIGUSR1 makes its `kevent` return EINTR.
//   TAIPO_FAKE_HELPER_PROBE_INO  inode of a file the test opened without close-on-exec;
//                             `fdinfo` reports whether this process inherited it.
//   TAIPO_FAKE_HELPER_VERSION  protocol version this fake speaks: 1 (default, TaipoVoiceHelper) or 2
//                             (TaipoQwenHelper, Spec 034 Behavior 4). A request of another version
//                             ends it as a protocol error, like the real helpers.
//
// Step ops: ready, text(text), echo, echoContext, textBytes(bytes), textSplit(text), fdinfo, error(code), exit(code), sigkill,
// hang (read the request, never answer), stall (never read the payload), badMagic, badVersion,
// overLength, wrongID, badUTF8, otherVersion (a text frame of the version this fake does not speak).
// Every step may carry "ms": a delay before acting, and "hold": a name. A held step records
// "held <name>" and waits (at most 600 s) until the file `release-<name>` exists next to the record
// file, so the test, not a real-time delay, decides when the step answers.
//
// `--intermediate idle|decoding [2]`: act as a parent for C14 (and QW15 with version 2). Spawn this binary as a helper, load it,
// optionally send one transcribe, print the helper pid, then wait to be killed.
import Darwin
import Foundation
import TaipoVoiceHelperProtocol

struct Step: Decodable {
    let op: String
    var text: String?
    var scores: [Float]?
    var inferenceMs: Double?
    var ms: Int?
    var code: Int?
    var bytes: Int?
    var hold: String?
}

func env(_ key: String) -> String? { ProcessInfo.processInfo.environment[key] }

func record(_ line: String) {
    guard let path = env("TAIPO_FAKE_HELPER_RECORD") else { return }
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    let bytes = Array((line + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress!, bytes.count) }
    close(fd)
}

func launchIndex() -> Int {
    guard let path = env("TAIPO_FAKE_HELPER_RECORD"),
          let text = try? String(contentsOfFile: path, encoding: .utf8) else { return 0 }
    return text.split(separator: "\n").filter { $0.hasPrefix("launch ") }.count
}

func loadSteps(index: Int) -> [Step] {
    guard let path = env("TAIPO_FAKE_HELPER_PLAN"),
          let data = FileManager.default.contents(atPath: path),
          let plan = try? JSONDecoder().decode([[Step]].self, from: data),
          index < plan.count else { return [] }
    return plan[index]
}

func sleepMs(_ ms: Int?) {
    if let ms, ms > 0 { usleep(useconds_t(ms) * 1000) }
}

/// Waits until the test creates `release-<name>` next to the record file (at most 600 s).
func holdUntilReleased(_ name: String) {
    record("held \(name)")
    guard let path = env("TAIPO_FAKE_HELPER_RECORD") else { return }
    let release = URL(fileURLWithPath: path).deletingLastPathComponent()
        .appendingPathComponent("release-\(name)").path
    let deadline = Date().addingTimeInterval(600)
    while !FileManager.default.fileExists(atPath: release), Date() < deadline { usleep(2_000) }
}

func sleepForever() -> Never {
    while true { sleep(1000) }
}

// MARK: --intermediate (C14)

func runIntermediate(decoding: Bool, version: UInt8) -> Never {
    let me = CommandLine.arguments[0]
    let environment = VoiceHelperSpawn.environment(adding: ["TAIPO_FAKE_HELPER_VERSION": "\(version)"])
    guard let child = try? VoiceHelperSpawn.spawn(executablePath: me, environment: environment) else {
        exit(10)
    }
    let channel = VoiceHelperRuntime.Channel(input: child.responseFD, output: child.requestFD, parent: getpid(), version: version)
    if version == VoiceHelperFrame.qwenVersion {
        let load = VoiceHelperFrame.QwenLoadRequest(modelDirectory: "-", language: "Chinese", cacheLimitBytes: 0)
        VoiceHelperRuntime.write(channel, try! VoiceHelperFrame.encodeQwenLoad(id: 1, load))
    } else {
        let load = VoiceHelperFrame.LoadRequest(libraryPath: "-", modelPath: "-", tokensPath: "-",
                                                language: "zh", numThreads: 1, useITN: true)
        VoiceHelperRuntime.write(channel, try! VoiceHelperFrame.encodeLoad(id: 1, load))
    }
    let header = try! VoiceHelperFrame.decodeHeader(VoiceHelperRuntime.readExactly(channel, VoiceHelperFrame.headerSize),
                                                    version: version)
    _ = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    if decoding {
        VoiceHelperRuntime.write(channel, try! VoiceHelperFrame.encodeTranscribe(id: 2, samples: [0], version: version))
        usleep(200_000)  // let the helper enter its long "decode"
    }
    let line = Array("\(child.pid)\n".utf8)
    _ = line.withUnsafeBytes { write(1, $0.baseAddress!, line.count) }
    sleepForever()
}

let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "--intermediate" {
    runIntermediate(decoding: arguments[2] == "decoding",
                    version: arguments.count >= 4 ? UInt8(arguments[3]) ?? 1 : 1)
}

// MARK: helper mode

// Same order as the real helper: fd 0–2 first, then the watcher, then any file access.
let channel = VoiceHelperRuntime.prepareChannel(
    version: ProcessInfo.processInfo.environment["TAIPO_FAKE_HELPER_VERSION"].flatMap(UInt8.init) ?? VoiceHelperFrame.version
)
let signalProbe = ProcessInfo.processInfo.environment["TAIPO_FAKE_HELPER_SIGNAL_PROBE"] == "1"
if signalProbe {
    // No SA_RESTART: a delivery interrupts the watcher's kevent with EINTR.
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { _ in }
    action.sa_flags = 0
    sigemptyset(&action.sa_mask)
    sigaction(SIGUSR1, &action, nil)
}
VoiceHelperRuntime.startParentWatch(channel)
if signalProbe {
    // The watcher started with SIGUSR1 unblocked; block it here so only the watcher takes it.
    var set = sigset_t()
    sigemptyset(&set)
    sigaddset(&set, SIGUSR1)
    pthread_sigmask(SIG_BLOCK, &set, nil)
}
let index = launchIndex()
record("launch \(getpid())")
var steps = loadSteps(index: index)[...]
var loadedQwenContext = ""

func rawResponse(type: UInt8, id: UInt32, payload: [UInt8], magic: UInt32 = VoiceHelperFrame.magic,
                 version: UInt8 = channel.version, length: UInt32? = nil) -> [UInt8] {
    var out: [UInt8] = []
    var m = magic.littleEndian
    withUnsafeBytes(of: &m) { out += $0 }
    out += [version, type, 0, 0]
    var i = id.littleEndian
    withUnsafeBytes(of: &i) { out += $0 }
    var l = (length ?? UInt32(payload.count)).littleEndian
    withUnsafeBytes(of: &l) { out += $0 }
    return out + payload
}

func textPayload(_ bytes: [UInt8]) -> [UInt8] {
    var ms = (1.0).bitPattern.littleEndian
    var out: [UInt8] = []
    withUnsafeBytes(of: &ms) { out += $0 }
    return out + bytes
}

func isDevNull(_ fd: Int32) -> Bool {
    var a = stat(), b = stat()
    guard fstat(fd, &a) == 0, stat("/dev/null", &b) == 0 else { return false }
    return (a.st_mode & S_IFMT) == S_IFCHR && a.st_rdev == b.st_rdev
}

/// Stage 0 lessons as observed from inside: fd 0–2 on /dev/null, private fds close-on-exec, and
/// no fd inherited from the parent beyond 0–2.
func fdInfo(_ channel: VoiceHelperRuntime.Channel) -> String {
    let null = (0 ... 2).map { isDevNull(Int32($0)) ? "1" : "0" }.joined()
    let cloexec = [channel.input, channel.output].allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 }
    var probe = "none"
    if let wanted = ProcessInfo.processInfo.environment["TAIPO_FAKE_HELPER_PROBE_INO"].flatMap(UInt64.init) {
        probe = "closed"
        for fd: Int32 in 3 ..< 256 {
            var st = stat()
            if fstat(fd, &st) == 0, UInt64(st.st_ino) == wanted { probe = "open"; break }
        }
    }
    return "null=\(null) cloexec=\(cloexec ? 1 : 0) probe=\(probe)"
}

func pendingInput(_ channel: VoiceHelperRuntime.Channel) -> Bool {
    var p = pollfd(fd: channel.input, events: Int16(POLLIN), revents: 0)
    return poll(&p, 1, 0) == 1 && p.revents & Int16(POLLIN) != 0
}

while true {
    let header = VoiceHelperRuntime.readHeader(channel)
    let step = steps.popFirst()
    if step?.op == "stall" {
        record("req \(header.type) \(header.requestID) \(header.length) stalled")
        sleepForever()
    }
    let payload = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    record("req \(header.type) \(header.requestID) \(header.length)")
    if header.type == .load, channel.version == VoiceHelperFrame.qwenVersion,
       let load = try? VoiceHelperFrame.decodeQwenLoad(payload) {
        loadedQwenContext = load.context
        // Spec 034 Behavior 3, 9: what the IME asked for (numbers and the language only, no path).
        record("qwenload language=\(load.language) cache=\(load.cacheLimitBytes)")
        // Spec 034 Stage 5 (D3): the audio-encoder flag (always 1 after OD11) and the directory's last component only.
        record("qwenmodel audio=1 dir=\(URL(fileURLWithPath: load.modelDirectory).lastPathComponent)")
        // Spec 045 (HW9): byte count only, never raw hotword text.
        record("qwencontext bytes=\(load.context.utf8.count)")
    }
    if let name = step?.hold { holdUntilReleased(name) }
    sleepMs(step?.ms)
    if pendingInput(channel) { record("overlap") }
    let id = header.requestID
    guard let step else {
        if header.type == .load {
            VoiceHelperRuntime.respond(channel, id: id, .ready(loadMs: 1))
        } else if header.type == .scoreCandidates {
            guard let candidates = try? VoiceHelperFrame.decodeScoreCandidates(payload) else {
                _exit(VoiceHelperRuntime.ExitCode.protocolError)
            }
            let scores = candidates.indices.map { -10.0 - Float($0) }
            VoiceHelperRuntime.respond(channel, id: id, .candidateScores(scores, inferenceMs: 1))
        } else {
            VoiceHelperRuntime.respond(channel, id: id, .text("samples=\(payload.count / 4)", inferenceMs: 1))
        }
        continue
    }
    switch step.op {
    case "ready":
        VoiceHelperRuntime.respond(channel, id: id, .ready(loadMs: 1))
    case "scores":
        let scores = step.scores ?? [-10.0, -5.0]
        VoiceHelperRuntime.respond(channel, id: id, .candidateScores(scores, inferenceMs: step.inferenceMs ?? 1))
    case "badScoresCount":
        let count = step.code ?? 5
        var raw: [UInt8] = []
        var ms = (1.0).bitPattern.littleEndian
        withUnsafeBytes(of: &ms) { raw += $0 }
        var c = UInt16(count).littleEndian
        withUnsafeBytes(of: &c) { raw += $0 }
        for i in 0 ..< count {
            var v = Float(-1.0 - Float(i)).bitPattern.littleEndian
            withUnsafeBytes(of: &v) { raw += $0 }
        }
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.candidateScores.rawValue, id: id, payload: raw))
    case "nanScore":
        var raw: [UInt8] = []
        var ms = (1.0).bitPattern.littleEndian
        withUnsafeBytes(of: &ms) { raw += $0 }
        raw += [2, 0]
        var s0 = Float(-10.0).bitPattern.littleEndian
        var s1 = Float.nan.bitPattern.littleEndian
        withUnsafeBytes(of: &s0) { raw += $0 }
        withUnsafeBytes(of: &s1) { raw += $0 }
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.candidateScores.rawValue, id: id, payload: raw))
    case "text":
        VoiceHelperRuntime.respond(channel, id: id, .text(step.text ?? "", inferenceMs: 1))
    case "fdinfo":
        VoiceHelperRuntime.respond(channel, id: id, .text(fdInfo(channel), inferenceMs: 1))
    case "textSplit":
        // One frame in three writes with gaps, so the reader sees partial reads.
        let frame = try! VoiceHelperFrame.encodeResponse(id: id, .text(step.text ?? "", inferenceMs: 1), version: channel.version)
        let cuts = [0, 5, VoiceHelperFrame.headerSize + 3, frame.count]
        for i in 0 ..< 3 {
            VoiceHelperRuntime.write(channel, Array(frame[cuts[i] ..< cuts[i + 1]]))
            usleep(30_000)
        }
    case "echo":
        VoiceHelperRuntime.respond(channel, id: id, .text("samples=\(payload.count / 4)", inferenceMs: 1))
    case "echoContext":
        VoiceHelperRuntime.respond(channel, id: id, .text(loadedQwenContext, inferenceMs: 1))
    case "textBytes":
        let body = [UInt8](repeating: UInt8(ascii: "a"), count: step.bytes ?? 0)
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id, payload: textPayload(body)))
    case "error":
        let code = VoiceHelperErrorCode(rawValue: UInt8(step.code ?? 3)) ?? .loadFailed
        VoiceHelperRuntime.respond(channel, id: id, .error(code))
    case "exit":
        exit(Int32(step.code ?? 255))
    case "sigkill":
        kill(getpid(), SIGKILL)
        sleepForever()
    case "hang":
        sleepForever()
    case "badMagic":
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id,
                                                      payload: textPayload(Array("x".utf8)), magic: 0xDEAD_BEEF))
    case "badVersion":
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id,
                                                      payload: textPayload(Array("x".utf8)), version: 9))
    case "overLength":
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id, payload: [],
                                                      length: UInt32(8 + VoiceHelperFrame.maxTextBytes + 1)))
        sleepForever()
    case "wrongID":
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id &+ 7,
                                                      payload: textPayload(Array("部分".utf8))))
    case "otherVersion":
        let other: UInt8 = channel.version == VoiceHelperFrame.version ? VoiceHelperFrame.qwenVersion : VoiceHelperFrame.version
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id,
                                                      payload: textPayload(Array("部分".utf8)), version: other))
    case "badUTF8":
        VoiceHelperRuntime.write(channel, rawResponse(type: VoiceHelperFrameType.text.rawValue, id: id,
                                                      payload: textPayload(Array("部分".utf8) + [0xFF, 0xFE])))
    default:
        exit(9)
    }
}
