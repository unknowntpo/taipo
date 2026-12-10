import Foundation
import TaipoCore

/// Spec 044 Behavior 1: the switch, in the shared preferences domain. Off unless the user turns it on:
/// a trace can be turned back into what the user typed.
public enum TypingTraceSettings {
    public static let enabledKey = "typingTraceEnabled"
    public static let changed = Notification.Name("com.unknowntpo.inputmethod.Taipo.typingTraceSettingsChanged")
    public static let folderName = "traces"

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? false
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: enabledKey)
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
        #endif
    }

    /// `~/Library/Application Support/Taipo/traces`.
    public static func defaultDirectory(home: URL? = nil) -> URL {
        let base: URL
        if let home {
            base = home
        } else {
            #if os(macOS)
            base = FileManager.default.homeDirectoryForCurrentUser
            #else
            base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            #endif
        }
        return base.appendingPathComponent("Library/Application Support/Taipo", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }
}

/// Spec 044 Behavior 2–5: one line of a trace file.
public struct TypingTraceRecord: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case key, commit, key2text, flag }

    public struct Row: Codable, Equatable, Sendable {
        public let text: String
        public let source: String

        public init(text: String, source: String) {
            self.text = text
            self.source = source
        }
    }

    public static let version = 1
    public static let maxRows = 8

    public var v = TypingTraceRecord.version
    public let kind: Kind
    /// Unix time in milliseconds.
    public var ts: Double = 0
    /// `key`: the hardware key code (the key's position on the keyboard).
    public var code: Int?
    /// `key`: modifier bits, see `TypingTraceModifiers`.
    public var mods: Int?
    /// `key`: true when the key arrived while the buffer was not empty.
    public var composing: Bool?
    /// `commit`, `key2text`, `flag`: the key buffer.
    public var keys: String?
    /// `commit`: the committed text. `key2text`: the model's text. `flag`: the marked text.
    public var text: String?
    /// `commit`, `flag`: the first candidates at that moment.
    public var rows: [Row]?
    /// `commit`: the index of the committed text in `rows`; nil when it is not one of them.
    public var chosen: Int?
    /// `commit`: `key`, `mouse` or `shift` (the Shift tap that switches to English).
    public var how: String?
    /// `commit`: the key buffer left after the commit. Not empty when only the front was committed.
    public var rest: String?
    /// `key2text`: the helper's inference time.
    public var helperMs: Double?
    /// `key2text`: true when the text became the first candidate.
    public var inserted: Bool?

    public init(kind: Kind) { self.kind = kind }

    public static func rows(_ candidates: [Candidate]) -> [Row] {
        candidates.prefix(maxRows).map { Row(text: $0.text, source: $0.source.rawValue) }
    }

    public static func key(code: Int, mods: Int, composing: Bool) -> TypingTraceRecord {
        var record = TypingTraceRecord(kind: .key)
        record.code = code
        record.mods = mods
        record.composing = composing
        return record
    }

    /// `rows` are the candidates before the committing key; `chosen` is where `text` sits in them.
    public static func commit(keys: String, text: String, rows: [Row], how: String, rest: String = "") -> TypingTraceRecord {
        var record = TypingTraceRecord(kind: .commit)
        record.keys = keys
        record.rest = rest
        record.text = text
        record.rows = rows
        record.chosen = rows.firstIndex { $0.text == text }
        record.how = how
        return record
    }

    public static func key2text(keys: String, text: String, helperMs: Double, inserted: Bool) -> TypingTraceRecord {
        var record = TypingTraceRecord(kind: .key2text)
        record.keys = keys
        record.text = text
        record.helperMs = helperMs
        record.inserted = inserted
        return record
    }

    public static func flag(keys: String, marked: String, rows: [Row]) -> TypingTraceRecord {
        var record = TypingTraceRecord(kind: .flag)
        record.keys = keys
        record.text = marked
        record.rows = rows
        return record
    }
}

public enum TypingTraceModifiers {
    public static let shift = 1, control = 2, option = 4, command = 8
}

/// Spec 044 Behavior 5: Control+Option+F marks the last sentence as worth a look.
public enum TypingTraceHotkey {
    public static let flagKeyCode = 3  // the F key's position

    public static func isFlag(code: Int, mods: Int) -> Bool {
        code == flagKeyCode && mods == TypingTraceModifiers.control | TypingTraceModifiers.option
    }
}

/// Spec 044 Behavior 2, 6, 7: appends records to one file per day, off the caller's thread.
/// Nothing is written while secure input is on, nothing that belongs to a buffer with a key typed
/// under secure input, and a day's file stops growing at `maxBytes`.
public final class TypingTraceRecorder: @unchecked Sendable {
    public static let defaultMaxBytes = 8 * 1024 * 1024

    private let directory: URL
    private let maxBytes: Int
    private let isSecureInput: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.unknowntpo.inputmethod.Taipo.typing-trace", qos: .utility)
    private let lock = NSLock()
    // Lock-guarded.
    /// True from a key typed under secure input until a key starts a new buffer outside it.
    private var tainted = false
    private var closed = false
    // Queue-confined.
    private var handle: FileHandle?
    private var fileName = ""
    private var written = 0

    public init(directory: URL, maxBytes: Int = TypingTraceRecorder.defaultMaxBytes,
                isSecureInput: @escaping @Sendable () -> Bool,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.isSecureInput = isSecureInput
        self.now = now
    }

    public static func fileName(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "typing-%04d-%02d-%02d.jsonl", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// True when a record about the current buffer may be written. Read it when a Key2Text request
    /// is sent: the answer comes back later, and must not be recorded for a buffer that was not clean.
    public var bufferIsClean: Bool {
        let secure = isSecureInput()
        lock.lock()
        defer { lock.unlock() }
        return !secure && !tainted && !closed
    }

    /// Returns false when the record was dropped. Pass every key through here, in order: a `key`
    /// record also tells the recorder where a buffer starts.
    @discardableResult
    public func record(_ record: TypingTraceRecord) -> Bool {
        // Checked on the caller's thread: it must describe the moment of the key, not of the write.
        let secure = isSecureInput()
        lock.lock()
        if record.kind == .key {
            if secure {
                tainted = true
            } else if record.composing == false {
                tainted = false
            }
        }
        let drop = secure || tainted || closed
        lock.unlock()
        guard !drop else { return false }
        let date = now()
        var copy = record
        copy.ts = (date.timeIntervalSince1970 * 1000).rounded()
        let stamped = copy
        queue.async { self.append(stamped, date: date) }
        return true
    }

    /// Waits for queued records to reach the file.
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    /// Ends the recorder: later records are dropped.
    public func close() {
        lock.lock()
        closed = true
        lock.unlock()
        queue.sync {
            try? handle?.close()
            handle = nil
            fileName = ""
        }
    }

    private func append(_ record: TypingTraceRecord, date: Date) {
        guard var line = try? JSONEncoder().encode(record) else { return }
        line.append(0x0A)
        let name = Self.fileName(for: date)
        if name != fileName || handle == nil {
            try? handle?.close()
            handle = nil
            fileName = name
            written = 0
            let manager = FileManager.default
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
            let url = directory.appendingPathComponent(name)
            if !manager.fileExists(atPath: url.path) {
                manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            // An older folder or file may have wider permissions.
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            guard let opened = try? FileHandle(forWritingTo: url) else { return }
            written = Int((try? opened.seekToEnd()) ?? 0)
            handle = opened
        }
        guard written + line.count <= maxBytes, let handle else { return }
        guard (try? handle.write(contentsOf: line)) != nil else { return }
        written += line.count
    }
}

/// Spec 044 Behavior 8, 9: reads trace files. The summary holds numbers only.
public enum TypingTraceReader {
    public static func files(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("typing-") && $0.hasSuffix(".jsonl") }.sorted()
            .map { directory.appendingPathComponent($0) }
    }

    /// Lines that are not a version 1 record are skipped.
    public static func records(in directory: URL) -> [TypingTraceRecord] {
        var all: [TypingTraceRecord] = []
        let decoder = JSONDecoder()
        for url in files(in: directory) {
            guard let data = try? Data(contentsOf: url) else { continue }
            for line in data.split(separator: 0x0A) {
                if let record = try? decoder.decode(TypingTraceRecord.self, from: Data(line)),
                   record.v == TypingTraceRecord.version {
                    all.append(record)
                }
            }
        }
        return all
    }

    /// Each flag with the commit just before it, oldest first.
    public static func flagged(_ records: [TypingTraceRecord]) -> [(commit: TypingTraceRecord?, flag: TypingTraceRecord)] {
        var result: [(commit: TypingTraceRecord?, flag: TypingTraceRecord)] = []
        var last: TypingTraceRecord?
        for record in records {
            switch record.kind {
            case .commit: last = record
            case .flag: result.append((last, record))
            default: break
            }
        }
        return result
    }
}

public struct TypingTraceSummary: Equatable, Sendable {
    public struct KeyStat: Equatable, Sendable {
        public let code: Int
        public let count: Int
        /// Median time from the previous key to this one, in milliseconds; nil with no interval.
        public let medianMs: Double?
    }

    /// A longer gap is a pause between thoughts, not typing speed.
    public static let maxIntervalMs = 2000.0

    public var keys = 0
    public var commits = 0
    public var flags = 0
    /// Commits of the first candidate, of a later one, and of text that was not a candidate.
    public var commitsFirst = 0
    public var commitsLater = 0
    public var commitsOther = 0
    public var key2textAnswers = 0
    public var key2textInserted = 0
    /// Commits of the keys the model answered, where the committed text starts with the model's text
    /// (a punctuation key adds its mark after it).
    public var commitsGenerated = 0
    /// Commits of the keys the model answered, with another text.
    public var key2textOverridden = 0
    public var medianIntervalMs: Double?
    public var p90IntervalMs: Double?
    public var perKey: [KeyStat] = []

    public init(_ records: [TypingTraceRecord]) {
        var intervals: [Double] = []
        var byCode: [Int: (count: Int, intervals: [Double])] = [:]
        var lastKeyTs: Double?
        var inserted: (keys: String, text: String)?
        for record in records {
            switch record.kind {
            case .key:
                keys += 1
                let code = record.code ?? -1
                var stat = byCode[code] ?? (0, [])
                stat.count += 1
                if let last = lastKeyTs, record.composing == true {
                    let gap = record.ts - last
                    if gap >= 0, gap <= Self.maxIntervalMs {
                        intervals.append(gap)
                        stat.intervals.append(gap)
                    }
                }
                byCode[code] = stat
                lastKeyTs = record.ts
            case .commit:
                // A punctuation key with an empty buffer commits its mark: not a choice.
                guard let keys = record.keys, !keys.isEmpty else { break }
                commits += 1
                switch record.chosen {
                case .some(0): commitsFirst += 1
                case .some: commitsLater += 1
                case .none: commitsOther += 1
                }
                if let answer = inserted, answer.keys == keys {
                    if record.text?.hasPrefix(answer.text) == true {
                        commitsGenerated += 1
                    } else {
                        key2textOverridden += 1
                    }
                }
                inserted = nil
            case .key2text:
                key2textAnswers += 1
                if record.inserted == true, let keys = record.keys, let text = record.text, !text.isEmpty {
                    key2textInserted += 1
                    inserted = (keys, text)
                }
            case .flag:
                flags += 1
            }
        }
        medianIntervalMs = Self.percentile(intervals, 0.5)
        p90IntervalMs = Self.percentile(intervals, 0.9)
        perKey = byCode.map { KeyStat(code: $0.key, count: $0.value.count, medianMs: Self.percentile($0.value.intervals, 0.5)) }
            .sorted { $0.code < $1.code }
    }

    /// Nearest-rank percentile; nil for no values.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    /// Numbers only: no key buffer and no text.
    public var lines: [String] {
        func ms(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "-" }
        var out = [
            "keys \(keys)",
            "commits \(commits) first \(commitsFirst) later \(commitsLater) other \(commitsOther)",
            "key2text answers \(key2textAnswers) inserted \(key2textInserted) committed \(commitsGenerated) overridden \(key2textOverridden)",
            "interval_ms median \(ms(medianIntervalMs)) p90 \(ms(p90IntervalMs))",
            "flags \(flags)",
        ]
        for stat in perKey {
            out.append("key_code \(stat.code) count \(stat.count) median_ms \(ms(stat.medianMs))")
        }
        return out
    }
}

/// Spec 044 KP23: fail-closed CLI argument parser for `taipo-trace`.
public struct TypingTraceCLIArgs: Equatable, Sendable {
    public enum Command: String, Equatable, Sendable {
        case summary
        case flagged
        case path
    }

    public struct ParseError: Error, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    public let command: Command
    public let directory: URL

    /// Accepts `summary|flagged|path` and at most one `--dir <path>`.
    /// Fails closed on `--dir=<path>`, missing/empty `--dir` value, duplicate `--dir`, unknown flags, or extra arguments.
    public static func parse(_ args: [String], defaultDirectory: URL = TypingTraceSettings.defaultDirectory()) -> Result<Self, ParseError> {
        var command: Command?
        var directory: URL?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--dir" {
                guard directory == nil else { return .failure(ParseError("duplicate --dir")) }
                guard index + 1 < args.count, !args[index + 1].isEmpty, !args[index + 1].hasPrefix("-") else {
                    return .failure(ParseError("--dir needs a path"))
                }
                directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                return .failure(ParseError("unknown flag: \(arg) (use --dir <path>)"))
            }
            guard command == nil, let parsed = Command(rawValue: arg) else {
                return .failure(ParseError("usage: taipo-trace summary|flagged|path [--dir <path>]"))
            }
            command = parsed
            index += 1
        }
        guard let command else {
            return .failure(ParseError("usage: taipo-trace summary|flagged|path [--dir <path>]"))
        }
        return .success(Self(command: command, directory: directory ?? defaultDirectory))
    }
}
