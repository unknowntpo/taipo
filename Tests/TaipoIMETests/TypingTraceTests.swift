import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 044: the typing trace. Every record here is made up; no test reads a real trace.

private let traceRepoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

private func tempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("taipo-044-\(UUID().uuidString)", isDirectory: true)
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ new: Bool) { lock.lock(); value = new; lock.unlock() }
}

private func key(_ code: Int, at ts: Double, composing: Bool = true) -> TypingTraceRecord {
    var record = TypingTraceRecord.key(code: code, mods: 0, composing: composing)
    record.ts = ts
    return record
}

private let ruleRows = [TypingTraceRecord.Row(text: "企鵝", source: "lexicon"), TypingTraceRecord.Row(text: "起額", source: "lexicon")]
private let modelRows = [TypingTraceRecord.Row(text: "模型文字", source: "generated")] + ruleRows

@Suite struct TypingTraceTests {
    @Test("KP1: the typing trace switch defaults to off and round-trips through a preferences domain")
    func switchRoundTrip() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(TypingTraceSettings.isEnabled(in: defaults) == false)
        TypingTraceSettings.setEnabled(true, in: defaults)
        #expect(TypingTraceSettings.isEnabled(in: defaults) == true)
        #expect(defaults.object(forKey: "typingTraceEnabled") as? Bool == true)
        TypingTraceSettings.setEnabled(false, in: defaults)
        #expect(TypingTraceSettings.isEnabled(in: defaults) == false)
        defaults.set("yes", forKey: TypingTraceSettings.enabledKey)
        #expect(TypingTraceSettings.isEnabled(in: defaults) == false)
        #expect(TypingTraceSettings.defaultDirectory(home: URL(fileURLWithPath: "/tmp/home")).path
            == "/tmp/home/Library/Application Support/Taipo/traces")
    }

    @Test("KP2: a key record holds the key code, modifier bits, the composing flag and a millisecond time, and no text")
    func keyRecord() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let date = Date(timeIntervalSince1970: 1_800_000_000.25)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { false }, now: { date })
        recorder.record(.key(code: 38, mods: TypingTraceModifiers.shift, composing: true))
        recorder.flush()
        let url = dir.appendingPathComponent(TypingTraceRecorder.fileName(for: date))
        let line = try String(contentsOf: url, encoding: .utf8)
        #expect(line.hasSuffix("\n") && line.split(separator: "\n").count == 1)
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["v", "kind", "ts", "code", "mods", "composing"])
        #expect(object["v"] as? Int == 1)
        #expect(object["kind"] as? String == "key")
        #expect(object["code"] as? Int == 38)
        #expect(object["mods"] as? Int == 1)
        #expect(object["composing"] as? Bool == true)
        #expect(object["ts"] as? Double == 1_800_000_000_250)
    }

    @Test("KP3: a commit record holds the keys, the text, at most 8 candidates and where the text sits in them")
    func commitRecord() {
        let first = TypingTraceRecord.commit(keys: "fu4", text: "企鵝", rows: ruleRows, how: "key")
        #expect(first.kind == .commit && first.keys == "fu4" && first.text == "企鵝")
        #expect(first.chosen == 0 && first.how == "key" && first.rows == ruleRows && first.rest == "")
        #expect(TypingTraceRecord.commit(keys: "fu4su3", text: "企鵝", rows: ruleRows, how: "key", rest: "su3").rest == "su3")
        #expect(TypingTraceRecord.commit(keys: "fu4", text: "起額", rows: ruleRows, how: "mouse").chosen == 1)
        #expect(TypingTraceRecord.commit(keys: "fu4", text: "fu4", rows: ruleRows, how: "key").chosen == nil)
        let many = (0 ..< 12).map { Candidate(text: "字\($0)", language: .zh, edits: [], score: 0, source: .generated) }
        let rows = TypingTraceRecord.rows(many)
        #expect(rows.count == 8)
        #expect(rows.first == TypingTraceRecord.Row(text: "字0", source: "generated"))
    }

    @Test("KP4: a key2text record holds the keys, the model text, the helper time and whether it was inserted")
    func key2textRecord() throws {
        let record = TypingTraceRecord.key2text(keys: "fu4", text: "模型文字", helperMs: 41.5, inserted: true)
        let back = try JSONDecoder().decode(TypingTraceRecord.self, from: JSONEncoder().encode(record))
        #expect(back == record)
        #expect(back.kind == .key2text && back.keys == "fu4" && back.text == "模型文字")
        #expect(back.helperMs == 41.5 && back.inserted == true)
        #expect(back.code == nil && back.rows == nil)
    }

    @Test("KP5: Control+Option+F is the flag key; F alone and other modifier sets are not")
    func hotkey() {
        let controlOption = TypingTraceModifiers.control | TypingTraceModifiers.option
        #expect(TypingTraceHotkey.isFlag(code: 3, mods: controlOption))
        #expect(!TypingTraceHotkey.isFlag(code: 3, mods: 0))
        #expect(!TypingTraceHotkey.isFlag(code: 3, mods: TypingTraceModifiers.control))
        #expect(!TypingTraceHotkey.isFlag(code: 3, mods: controlOption | TypingTraceModifiers.shift))
        #expect(!TypingTraceHotkey.isFlag(code: 4, mods: controlOption))
        let flag = TypingTraceRecord.flag(keys: "fu4", marked: "企鵝", rows: ruleRows)
        #expect(flag.kind == .flag && flag.keys == "fu4" && flag.text == "企鵝" && flag.rows == ruleRows)
    }

    @Test("KP6: nothing is written while secure input is on; the same call writes once it is off (positive control)")
    func secureInput() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secure = Flag(true)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { secure.get() })
        recorder.record(.key(code: 38, mods: 0, composing: false))
        recorder.record(.commit(keys: "fu4", text: "企鵝", rows: ruleRows, how: "key"))
        recorder.flush()
        #expect(TypingTraceReader.files(in: dir).isEmpty)
        #expect(TypingTraceReader.records(in: dir).isEmpty)
        secure.set(false)
        recorder.record(.key(code: 38, mods: 0, composing: false))
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).map(\.kind) == [.key])
    }

    @Test("KP7: the file is readable by the owner only, the folder too, and one file holds one day")
    func filePermissions() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let day = Flag(false)
        let first = Date(timeIntervalSince1970: 1_800_000_000), second = first.addingTimeInterval(2 * 86400)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { false }, now: { day.get() ? second : first })
        recorder.record(.key(code: 1, mods: 0, composing: false))
        recorder.flush()
        day.set(true)
        recorder.record(.key(code: 2, mods: 0, composing: false))
        recorder.flush()
        let files = TypingTraceReader.files(in: dir)
        #expect(files.map(\.lastPathComponent) == [TypingTraceRecorder.fileName(for: first), TypingTraceRecorder.fileName(for: second)])
        for url in files {
            let mode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
            #expect(mode == 0o600)
        }
        let folder = try #require(FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int)
        #expect(folder == 0o700)
        #expect(TypingTraceRecorder.fileName(for: first, calendar: Calendar(identifier: .gregorian)).hasPrefix("typing-20"))
        #expect(TypingTraceReader.records(in: dir).compactMap(\.code) == [1, 2])
    }

    @Test("KP8: a day's file stops growing at the byte limit; a record that still fits is written (positive control)")
    func byteLimit() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let one = try JSONEncoder().encode({ () -> TypingTraceRecord in
            var record = TypingTraceRecord.key(code: 38, mods: 0, composing: false)
            record.ts = 1_800_000_000_000
            return record
        }()).count + 1
        // One byte short of three records: exactly two fit.
        let recorder = TypingTraceRecorder(directory: dir, maxBytes: one * 3 - 1, isSecureInput: { false }, now: { date })
        for _ in 0 ..< 5 { recorder.record(.key(code: 38, mods: 0, composing: false)) }
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).count == 2)
        recorder.close()
        // A new recorder counts what the file already holds.
        let again = TypingTraceRecorder(directory: dir, maxBytes: one * 3, isSecureInput: { false }, now: { date })
        for _ in 0 ..< 5 { again.record(.key(code: 38, mods: 0, composing: false)) }
        again.flush()
        #expect(TypingTraceReader.records(in: dir).count == 3)
    }

    @Test("KP9: the summary counts keys, commits by position, Key2Text use and key intervals")
    func summary() {
        var records: [TypingTraceRecord] = [
            key(38, at: 1000, composing: false), key(38, at: 1100), key(40, at: 1300), key(40, at: 1600),
            key(41, at: 1650, composing: false),  // starts a buffer: the gap before it is not typing inside one
            key(49, at: 3650),  // exactly 2000 ms still counts
            key(50, at: 9000),  // a longer gap is a pause, not an interval
        ]
        records.append(.commit(keys: "a", text: "企鵝", rows: ruleRows, how: "key"))
        records.append(.commit(keys: "b", text: "起額", rows: ruleRows, how: "key"))
        records.append(.commit(keys: "c", text: "c", rows: ruleRows, how: "key"))
        records.append(.key2text(keys: "d", text: "模型文字", helperMs: 40, inserted: true))
        records.append(.commit(keys: "d", text: "模型文字", rows: modelRows, how: "key"))
        records.append(.key2text(keys: "e", text: "模型文字", helperMs: 40, inserted: true))
        records.append(.commit(keys: "e", text: "企鵝", rows: modelRows, how: "key"))
        records.append(.key2text(keys: "f", text: "企鵝", helperMs: 40, inserted: false))
        // The model's text was already a rule-engine row, so that row was moved up: still the model's text.
        records.append(.key2text(keys: "g", text: "企鵝", helperMs: 40, inserted: true))
        records.append(.commit(keys: "g", text: "企鵝", rows: ruleRows, how: "key"))
        // A punctuation key commits the text plus its mark.
        records.append(.key2text(keys: "h", text: "模型文字", helperMs: 40, inserted: true))
        records.append(.commit(keys: "h", text: "模型文字，", rows: modelRows, how: "key"))
        // More keys came after the answer: the commit is of another buffer.
        records.append(.key2text(keys: "i", text: "模型文字", helperMs: 40, inserted: true))
        records.append(.commit(keys: "ij", text: "起額", rows: ruleRows, how: "key"))
        // A punctuation key with an empty buffer is not a choice.
        records.append(.commit(keys: "", text: "，", rows: [], how: "key"))
        records.append(.flag(keys: "", marked: "", rows: []))
        let summary = TypingTraceSummary(records)
        #expect(summary.keys == 7 && summary.commits == 8 && summary.flags == 1)
        #expect(summary.commitsFirst == 3 && summary.commitsLater == 3 && summary.commitsOther == 2)
        #expect(summary.key2textAnswers == 6 && summary.key2textInserted == 5)
        #expect(summary.commitsGenerated == 3 && summary.key2textOverridden == 1)
        #expect(summary.medianIntervalMs == 200 && summary.p90IntervalMs == 2000)
        #expect(summary.perKey == [
            .init(code: 38, count: 2, medianMs: 100), .init(code: 40, count: 2, medianMs: 200), .init(code: 41, count: 1, medianMs: nil),
            .init(code: 49, count: 1, medianMs: 2000), .init(code: 50, count: 1, medianMs: nil),
        ])
        #expect(TypingTraceSummary.percentile([1, 2, 3, 4, 5], 0.25) == 2)
        #expect(TypingTraceSummary.percentile([1, 2, 3, 4, 5], 1) == 5)
        let empty = TypingTraceSummary([])
        #expect(empty.keys == 0 && empty.medianIntervalMs == nil && empty.perKey.isEmpty)
    }

    @Test("KP10: the summary lines hold numbers only: no key buffer and no text from the records")
    func summaryHasNoContent() {
        let records: [TypingTraceRecord] = [
            key(38, at: 1000), key(40, at: 1200),
            .key2text(keys: "secretkeys", text: "秘密文字", helperMs: 40, inserted: true),
            .commit(keys: "secretkeys", text: "秘密文字", rows: [.init(text: "秘密文字", source: "generated")], how: "key"),
            .flag(keys: "secretkeys", marked: "秘密文字", rows: []),
        ]
        let text = TypingTraceSummary(records).lines.joined(separator: "\n")
        #expect(!text.contains("secretkeys") && !text.contains("秘密") && !text.contains("generated"))
        #expect(text.contains("commits 1 first 1") && text.contains("key_code 38 count 1"))
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-. \n")
        #expect(text.unicodeScalars.allSatisfy { allowed.contains($0) })
    }

    @Test("KP11: flagged pairs each flag with the commit just before it; a flag with no commit has none")
    func flagged() {
        let commitA = TypingTraceRecord.commit(keys: "a", text: "企鵝", rows: ruleRows, how: "key")
        let commitB = TypingTraceRecord.commit(keys: "b", text: "起額", rows: ruleRows, how: "key")
        let early = TypingTraceRecord.flag(keys: "x", marked: "", rows: [])
        let late = TypingTraceRecord.flag(keys: "", marked: "", rows: [])
        let pairs = TypingTraceReader.flagged([early, commitA, key(1, at: 1), commitB, late, commitA])
        #expect(pairs.count == 2)
        #expect(pairs[0].commit == nil && pairs[0].flag == early)
        #expect(pairs[1].commit == commitB && pairs[1].flag == late)
        #expect(TypingTraceReader.flagged([commitA]).isEmpty)
    }

    @Test("KP12: the reader skips broken lines and records of another version, and keeps the rest")
    func readerSkipsBadLines() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let good = String(decoding: try JSONEncoder().encode(key(38, at: 5)), as: UTF8.self)
        let other = good.replacingOccurrences(of: "\"v\":1", with: "\"v\":2")
        #expect(other != good)
        try "\(good)\nnot json\n\(other)\n\n\(good)".write(to: dir.appendingPathComponent("typing-2026-12-01.jsonl"), atomically: true, encoding: .utf8)
        try good.write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        #expect(TypingTraceReader.files(in: dir).map(\.lastPathComponent) == ["typing-2026-12-01.jsonl"])
        #expect(TypingTraceReader.records(in: dir).count == 2)
        #expect(TypingTraceReader.records(in: dir.appendingPathComponent("missing")).isEmpty)
    }

    @Test("KP13: the IME records only through the recorder, which exists only while the switch is on, and asks macOS about secure input")
    func imeWiring() throws {
        let main = try String(contentsOf: traceRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let state = try #require(main.range(of: "enum TypingTraceState {"))
        let stateEnd = try #require(main.range(of: "/// Spec 012: the microphone", range: state.upperBound ..< main.endIndex))
        let body = main[state.upperBound ..< stateEnd.lowerBound]
        #expect(body.contains("if TypingTraceSettings.isEnabled() {"))
        #expect(body.contains("isSecureInput: { IsSecureEventInputEnabled() }"))
        #expect(body.contains("current.close()\n            recorder = nil"))
        // The recorder is created in one place only.
        #expect(main.components(separatedBy: "TypingTraceRecorder(").count == 2)
        // Top level, like the Key2Text observer (Spec 043 KX27).
        #expect(main.contains("\nDistributedNotificationCenter.default().addObserver(forName: TypingTraceSettings.changed, object: nil, queue: .main) { _ in\n    MainActor.assumeIsolated { TypingTraceState.refresh() }\n}\nMainActor.assumeIsolated { TypingTraceState.refresh() }\n"))
        // The key is recorded before the router handles it; the commit uses the state from before the key
        // (refreshed if commit-wait Key2Text inserted a candidate before routing).
        let keyRecord = try #require(main.range(of: "trace.record(.key(code: Int(event.keyCode), mods: mods, composing: !traceKeys.isEmpty))"))
        let commitWaitRefresh = try #require(main.range(of: "if finishKey2TextBeforeCommitIfNeeded(for: key), trace != nil {"))
        let route = try #require(main.range(of: "let response = router.handle(key)"))
        let commit = try #require(main.range(of: "trace.record(.commit(keys: traceKeys, text: text, rows: traceRows, how: \"key\", rest: router.session?.buffer ?? \"\"))"))
        #expect(keyRecord.lowerBound < commitWaitRefresh.lowerBound && commitWaitRefresh.lowerBound < route.lowerBound && route.lowerBound < commit.lowerBound)
        #expect(main.contains("TypingTraceState.recorder?.record(.key2text(keys: buffer, text: answer.text,"))
        #expect(main.contains("helperMs: answer.helperMs, inserted: inserted))"))
        // Behavior 4, 6 on commit-wait path (Spec 043 Behavior 10): clean check before finishBeforeCommit, record guarded by traceClean.
        let commitWaitClean = try #require(main.range(of: "let traceClean = MainActor.assumeIsolated { TypingTraceState.recorder?.bufferIsClean ?? false }"))
        let commitWaitCall = try #require(main.range(of: "Key2TextPolicy.finishBeforeCommit("))
        let commitWaitRecord = try #require(main.range(of: "if traceClean {\n                    TypingTraceState.recorder?.record(.key2text("))
        #expect(commitWaitClean.lowerBound < commitWaitCall.lowerBound && commitWaitCall.lowerBound < commitWaitRecord.lowerBound)
        // Behavior 6: whether the Key2Text answer may be recorded is decided when the keys are sent.
        let clean = try #require(main.range(of: "let traceClean = TypingTraceState.recorder?.bufferIsClean ?? false"))
        let send = try #require(main.range(of: "helper.convert(buffer, maxCandidates: Key2TextPolicy.pauseMaxCandidates) {"))
        let guarded = try #require(main.range(of: "if traceClean {\n                                        TypingTraceState.recorder?.record(.key2text("))
        #expect(clean.lowerBound < send.lowerBound && send.lowerBound < guarded.lowerBound)
        // Behavior 5: the flag key is taken only when the flag was written, and it carries the candidates.
        #expect(main.contains("if trace.record(.flag(keys: traceKeys, marked: router.session?.markedText ?? \"\", rows: traceRows)) {\n                    MainActor.assumeIsolated { ModeHUD.show(\"記\", near: client) }\n                    return true\n                }"))
        // Behavior 3: the Shift tap that switches to English also commits.
        #expect(main.contains("trace?.record(.commit(keys: traceKeys, text: text, rows: traceRows, how: \"shift\", rest: session.buffer))"))
        #expect(main.contains("(flags.contains(.shift) ? TypingTraceModifiers.shift : 0) | (flags.contains(.control) ? TypingTraceModifiers.control : 0)\n            | (flags.contains(.option) ? TypingTraceModifiers.option : 0) | (flags.contains(.command) ? TypingTraceModifiers.command : 0)"))
        // Behavior 10: the only log lines about the trace are the two fixed ones.
        let logLines = main.split(separator: "\n").filter { $0.contains("log.") && ($0.contains("trace") || $0.contains("Trace")) }
        #expect(logLines.map { $0.trimmingCharacters(in: .whitespaces) } == ["log.notice(\"typing trace on\")", "log.notice(\"typing trace off\")"])
        // Voice text never reaches the recorder.
        let voice = try #require(main.range(of: "func insertForVoice(_ text: String) {"))
        let voiceEnd = try #require(main.range(of: "override func recognizedEvents", range: voice.upperBound ..< main.endIndex))
        #expect(!main[voice.upperBound ..< voiceEnd.lowerBound].contains("TypingTrace"))
        #expect(!main.contains("log.notice(\"typing trace \\("))
    }

    @Test("KP19: a buffer with a key typed under secure input is never recorded, even after secure input ends; the next buffer is (positive control)")
    func secureBuffer() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secure = Flag(true)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { secure.get() })
        #expect(!recorder.record(.key(code: 1, mods: 0, composing: false)))
        #expect(!recorder.bufferIsClean)
        secure.set(false)
        // Secure input ended, but the buffer still holds the key typed under it.
        #expect(!recorder.bufferIsClean)
        #expect(!recorder.record(.key(code: 2, mods: 0, composing: true)))
        #expect(!recorder.record(.key2text(keys: "ab", text: "企鵝", helperMs: 1, inserted: true)))
        #expect(!recorder.record(.flag(keys: "ab", marked: "企鵝", rows: ruleRows)))
        #expect(!recorder.record(.commit(keys: "ab", text: "企鵝", rows: ruleRows, how: "key")))
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).isEmpty)
        // A key that starts a new buffer outside secure input clears it.
        #expect(recorder.record(.key(code: 3, mods: 0, composing: false)))
        #expect(recorder.bufferIsClean)
        #expect(recorder.record(.commit(keys: "c", text: "企鵝", rows: ruleRows, how: "key")))
        // Secure input in the middle of a buffer taints the rest of it.
        #expect(recorder.record(.key(code: 4, mods: 0, composing: false)))
        secure.set(true)
        #expect(!recorder.record(.key(code: 5, mods: 0, composing: true)))
        secure.set(false)
        #expect(!recorder.record(.commit(keys: "de", text: "企鵝", rows: ruleRows, how: "key")))
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).map(\.kind) == [.key, .commit, .key])
        #expect(TypingTraceReader.records(in: dir).compactMap(\.keys) == ["c"])
    }

    @Test("KP20: a folder and a file that already exist with wider permissions are tightened to 0700 and 0600")
    func tightensExisting() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let manager = FileManager.default
        try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let url = dir.appendingPathComponent(TypingTraceRecorder.fileName(for: date))
        #expect(manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o644]))
        #expect(try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o644)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { false }, now: { date })
        #expect(recorder.record(.key(code: 1, mods: 0, composing: false)))
        recorder.flush()
        #expect(try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        #expect(try manager.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o700)
        #expect(TypingTraceReader.records(in: dir).count == 1)
    }

    @Test("KP21: record returns false for a dropped record and true for a written one, so the flag key is confirmed only when written")
    func recordResult() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secure = Flag(true)
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { secure.get() })
        #expect(!recorder.record(.flag(keys: "", marked: "", rows: [])))
        secure.set(false)
        #expect(recorder.record(.flag(keys: "", marked: "", rows: [])))
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).map(\.kind) == [.flag])
    }

    @Test("KP22: after close, records are dropped and the file does not grow; before close they are written (positive control)")
    func closed() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = TypingTraceRecorder(directory: dir, isSecureInput: { false })
        #expect(recorder.record(.key(code: 1, mods: 0, composing: false)))
        recorder.close()
        #expect(!recorder.bufferIsClean)
        #expect(!recorder.record(.key(code: 2, mods: 0, composing: false)))
        recorder.flush()
        #expect(TypingTraceReader.records(in: dir).compactMap(\.code) == [1])
    }

    @Test("KP14: the trace code never sends a record to another process or to the log")
    func noOtherSink() throws {
        let source = try String(contentsOf: traceRepoRoot.appendingPathComponent("Sources/TaipoIME/TypingTrace.swift"), encoding: .utf8)
        for banned in ["URLSession", "InspectorFeed", "Logger(", "os_log", "print(", "userInfo", "NSLog", "Pipe(", "Process("] {
            #expect(!source.contains(banned), "\(banned)")
        }
        // One notification only: the switch change, with no payload.
        let posts = source.split(separator: "\n").filter { $0.contains("NotificationCenter") }
        #expect(posts.map { $0.trimmingCharacters(in: .whitespaces) }
            == ["DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)"])
        // One write call only.
        #expect(source.components(separatedBy: ".write(").count == 2)
        #expect(source.contains("handle.write(contentsOf: line)"))
        let ignore = try String(contentsOf: traceRepoRoot.appendingPathComponent(".gitignore"), encoding: .utf8)
        #expect(ignore.split(separator: "\n").contains("typing-*.jsonl"))
    }

    @Test("KP23: taipo-trace fails closed (exit 2) on --dir=..., unknown flags, missing --dir value, or extra args, never falling back to the real folder")
    func cliArgsFailClosed() throws {
        let fallback = URL(fileURLWithPath: "/tmp/real-traces", isDirectory: true)
        for bad in [
            ["summary", "--dir=/tmp/other"],
            ["summary", "--dir="],
            ["summary", "--unknown"],
            ["summary", "--dir"],
            ["summary", "--dir", ""],
            ["summary", "--dir", "--other"],
            ["summary", "--dir", "/tmp/a", "--dir", "/tmp/b"],
            ["summary", "extra"],
            ["unknown"],
            [],
        ] {
            if case .success = TypingTraceCLIArgs.parse(bad, defaultDirectory: fallback) {
                Issue.record("expected failure for args \(bad)")
            }
        }
        // Positive controls: valid --dir <path> and default path.
        let withDir = try TypingTraceCLIArgs.parse(["summary", "--dir", "/tmp/custom"], defaultDirectory: fallback).get()
        #expect(withDir.command == .summary && withDir.directory.path == "/tmp/custom")
        let beforeCmd = try TypingTraceCLIArgs.parse(["--dir", "/tmp/custom", "flagged"], defaultDirectory: fallback).get()
        #expect(beforeCmd.command == .flagged && beforeCmd.directory.path == "/tmp/custom")
        let defaultPath = try TypingTraceCLIArgs.parse(["path"], defaultDirectory: fallback).get()
        #expect(defaultPath.command == .path && defaultPath.directory.path == "/tmp/real-traces")

        // Wiring check: taipo-trace main.swift delegates to TypingTraceCLIArgs.parse and exits 2 on failure.
        let cliMain = try String(contentsOf: traceRepoRoot.appendingPathComponent("Sources/taipo-trace/main.swift"), encoding: .utf8)
        #expect(cliMain.contains("TypingTraceCLIArgs.parse("))
        #expect(cliMain.contains("exit(2)"))
    }
}
