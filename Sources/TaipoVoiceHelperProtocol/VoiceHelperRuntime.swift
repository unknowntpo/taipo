import Darwin
import Foundation

/// Spec 033 Behavior 7, 8, 11: the helper side of the channel, shared by the real helper and the
/// test-only fake helper, so the Stage 0 probe lessons are tested in the code that ships.
///
/// Order matters (Stage 0 report, "探針 bug"):
/// 1. `prepareChannel()` copies fd 0 and 1 to private fds ≥ 3 with `F_DUPFD_CLOEXEC`, then points
///    fd 0, 1 and 2 at `/dev/null`. Only then may anything else (a thread, a kqueue, sherpa-onnx) open
///    an fd; otherwise that fd can land on 0–2 and be overwritten.
/// 2. `startParentWatch()` ends the helper only when `getppid()` changes or an event carries
///    `NOTE_EXIT`. A `kevent` error is never taken as "parent gone".
public enum VoiceHelperRuntime {
    public enum ExitCode {
        /// Request pipe EOF: the parent closed the channel.
        public static let endOfInput: Int32 = 0
        public static let parentGone: Int32 = 3
        public static let writeFailed: Int32 = 4
        public static let protocolError: Int32 = 5
        public static let setupFailed: Int32 = 6
    }

    public struct Channel: Sendable {
        public let input: Int32
        public let output: Int32
        /// The parent pid seen before any setup.
        public let parent: pid_t
        /// The one protocol version this helper speaks (Spec 034 Behavior 4: 1 SenseVoice, 2 Qwen).
        public let version: UInt8

        public init(input: Int32, output: Int32, parent: pid_t, version: UInt8 = VoiceHelperFrame.version) {
            self.input = input
            self.output = output
            self.parent = parent
            self.version = version
        }
    }

    /// Must be the first call in `main`, before any thread or library starts.
    public static func prepareChannel(version: UInt8 = VoiceHelperFrame.version) -> Channel {
        let parent = getppid()
        // launchd never starts the helper; a parent of 1 means the IME already died.
        if parent == 1 { _exit(ExitCode.parentGone) }
        let input = fcntl(0, F_DUPFD_CLOEXEC, 3)
        let output = fcntl(1, F_DUPFD_CLOEXEC, 3)
        guard input >= 3, output >= 3 else { _exit(ExitCode.setupFailed) }
        let null = open("/dev/null", O_RDWR)
        guard null >= 0 else { _exit(ExitCode.setupFailed) }
        for fd: Int32 in 0 ... 2 where fd != null {
            guard dup2(null, fd) == fd else { _exit(ExitCode.setupFailed) }
        }
        if null > 2 { close(null) }
        return Channel(input: input, output: output, parent: parent, version: version)
    }

    /// Behavior 7: a thread that is never blocked by decoding watches the parent.
    public static func startParentWatch(_ channel: Channel) {
        let parent = channel.parent
        let thread = Thread { watchParent(parent) }
        thread.stackSize = 64 * 1024
        thread.start()
    }

    static func watchParent(_ parent: pid_t) -> Never {
        let queue = kqueue()
        var registered = false
        if queue >= 0 {
            var change = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD),
                                fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            registered = kevent(queue, &change, 1, nil, 0, nil) == 0
        }
        // The parent may have died before the registration; getppid() covers that window.
        if getppid() != parent { _exit(ExitCode.parentGone) }
        while true {
            var event = kevent()
            // 250 ms timeout: getppid() is also the fallback when kqueue is unavailable.
            var timeout = timespec(tv_sec: 0, tv_nsec: 250_000_000)
            let n: Int32 = registered ? kevent(queue, nil, 0, &event, 1, &timeout) : 0
            if getppid() != parent { _exit(ExitCode.parentGone) }
            if n == 1, event.flags & UInt16(EV_ERROR) == 0, event.fflags & UInt32(NOTE_EXIT) != 0 {
                _exit(ExitCode.parentGone)
            }
            // n < 0 (an error) or no kqueue: never a reason to exit; poll getppid() instead.
            if n < 0 || !registered { usleep(100_000) }
        }
    }

    // MARK: Frame I/O (blocking; the helper has nothing else to do)

    /// Reads exactly `count` bytes, or ends the helper on EOF (Behavior 7).
    public static func readExactly(_ channel: Channel, _ count: Int) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes { read(channel.input, $0.baseAddress! + got, count - got) }
            if n > 0 {
                got += n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                _exit(ExitCode.endOfInput)
            }
        }
        return buffer
    }

    /// Reads and validates a request header; any protocol error, a frame of another version included,
    /// ends the helper.
    public static func readHeader(_ channel: Channel) -> VoiceHelperFrame.Header {
        let bytes = readExactly(channel, VoiceHelperFrame.headerSize)
        guard let header = try? VoiceHelperFrame.decodeHeader(bytes, version: channel.version), header.type.isRequest else {
            _exit(ExitCode.protocolError)
        }
        return header
    }

    public static func write(_ channel: Channel, _ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(channel.output, $0.baseAddress! + sent, bytes.count - sent) }
            if n > 0 {
                sent += n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                _exit(ExitCode.writeFailed)
            }
        }
    }

    public static func respond(_ channel: Channel, id: UInt32, _ response: VoiceHelperFrame.Response) {
        guard let bytes = try? VoiceHelperFrame.encodeResponse(id: id, response, version: channel.version) else {
            _exit(ExitCode.protocolError)
        }
        write(channel, bytes)
    }

    /// Milliseconds on a monotonic clock, for the timings carried in `ready` and `text`.
    public static func monotonicMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6
    }
}

public struct VoiceHelperSpawnError: Error, Equatable, Sendable {
    public let code: Int32
}

/// A spawned helper and the parent's ends of its two pipes.
public struct VoiceHelperSpawnedProcess: Sendable {
    public let pid: pid_t
    /// Parent writes requests here (child fd 0). Close-on-exec and no SIGPIPE (Behavior 10).
    public let requestFD: Int32
    /// Parent reads responses here (child fd 1). Close-on-exec.
    public let responseFD: Int32
}

public enum VoiceHelperSpawn {
    /// `posix_spawn` with only fd 0 (requests), 1 (responses) and 2 (`/dev/null`) inherited
    /// (`POSIX_SPAWN_CLOEXEC_DEFAULT`), SIGPIPE at its default and an empty signal mask.
    /// `environment` entries are `KEY=VALUE`.
    public static func spawn(executablePath: String, arguments: [String] = [],
                             environment: [String]) throws(VoiceHelperSpawnError) -> VoiceHelperSpawnedProcess {
        var request: [Int32] = [-1, -1]
        var response: [Int32] = [-1, -1]
        guard pipe(&request) == 0 else { throw VoiceHelperSpawnError(code: errno) }
        guard pipe(&response) == 0 else {
            let code = errno
            close(request[0]); close(request[1])
            throw VoiceHelperSpawnError(code: code)
        }
        let parentWrite = request[1], parentRead = response[0]
        let childRead = request[0], childWrite = response[1]
        _ = fcntl(parentWrite, F_SETFD, FD_CLOEXEC)
        _ = fcntl(parentRead, F_SETFD, FD_CLOEXEC)
        _ = fcntl(parentWrite, F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, childRead, 0)
        posix_spawn_file_actions_adddup2(&actions, childWrite, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let argv = ([executablePath] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executablePath, &actions, &attributes, argv, envp)
        close(childRead)
        close(childWrite)
        guard rc == 0 else {
            close(parentWrite)
            close(parentRead)
            throw VoiceHelperSpawnError(code: rc)
        }
        return VoiceHelperSpawnedProcess(pid: pid, requestFD: parentWrite, responseFD: parentRead)
    }

    /// `KEY=VALUE` entries of the current environment with `extra` added or replaced.
    public static func environment(adding extra: [String: String]) -> [String] {
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in extra { merged[key] = value }
        return merged.map { "\($0.key)=\($0.value)" }.sorted()
    }
}
