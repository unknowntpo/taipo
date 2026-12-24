#if os(macOS)
import AppKit
import Darwin
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoSettingsApp

@MainActor
@Suite struct MacSettingsSidebarTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var url: URL { directory.appendingPathComponent("user.json") }
        var events: [PersonalMemorySyncEvent] = []

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }

        @MainActor
        func model(at url: URL? = nil,
                   read: @escaping (URL) throws -> UserDictionary.Snapshot = UserDictionaryStore.snapshot,
                   remove: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) -> SettingsModel {
            SettingsModel(dictionaryURL: url ?? self.url, readMemory: read,
                          notifyMemory: { self.events.append($0) }, removeFile: remove,
                          notifyClear: { self.events.append(.init(opcode: .clearAuto)) },
                          observeChanges: false, preferences: nil)
        }

        func decoder() throws -> Decoder {
            let zh = directory.appendingPathComponent("zh.tsv")
            let en = directory.appendingPathComponent("en.tsv")
            try Data("ji3\t我\t1\n".utf8).write(to: zh)
            try Data("sample\t1\n".utf8).write(to: en)
            return try Decoder(lexicon: Lexicon(zhURL: zh, enURL: en), userDictionaryURL: url,
                               sharedUserDictionary: true, now: { Date(timeIntervalSince1970: 100_000) })
        }

        func seed() throws -> (manual: PersonalEntry, auto: PersonalEntry, sibling: PersonalEntry) {
            var dictionary = UserDictionary(url: url, now: { Date(timeIntervalSince1970: 100_000) })
            let manual = try dictionary.addManualEntry(keys: "cats", text: "小貓", language: .zh)
            try dictionary.record(keys: "test", text: "小狗", precedingText: "這隻")
            try dictionary.record(keys: "test", text: "小狗", precedingText: "這隻")
            try dictionary.record(keys: "test", text: "小狗", precedingText: "那隻")
            let entries = dictionary.listEntries()
            return (manual, try #require(entries.first { $0.contextPrefix == "這隻" }),
                    try #require(entries.first { $0.contextPrefix == "那隻" }))
        }
    }

    @Test("MS1: sidebar keeps five fixed destinations and one conditional destination")
    func sidebar() {
        #expect(SettingsPage.visible(developer: false) == [.start, .typing, .words, .voice, .updates])
        #expect(SettingsPage.visible(developer: true) == [.start, .typing, .words, .voice, .updates, .developer])
        #expect(SettingsPage.allCases.map(\.rawValue) == ["開始使用", "打字與標點", "個人常用詞", "語音輸入", "版本與更新", "開發者"])
    }

    @Test("MS2: install and input menu states expose the next step")
    func installStates() {
        let model = InstallModel(inspectorDefaults: nil)
        model.state = .notInstalled
        model.enabled = true // A stale registration cannot make a missing bundle usable.
        #expect(!model.ready)
        #expect(!model.canAddToInputMenu)
        model.state = .upToDate(version: .init(short: "1", build: "1"))
        model.enabled = false
        #expect(model.canAddToInputMenu)
        model.enabled = true
        #expect(model.ready)
        #expect(!model.canAddToInputMenu)
    }

    @Test("MS3: punctuation bindings keep their own stored values and Vim is independent")
    func typingPreferences() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        let model = SettingsModel(observeChanges: false, preferences: defaults)
        let original = model.punctuationHalfWidthAfterASCII
        model.punctuationHalfWidthAfterASCII = !original
        model.punctuationHalfWidth = true
        #expect(!model.canSetASCIIWidth)
        #expect(PunctuationSettings.current(in: defaults).halfWidth)
        model.punctuationHalfWidth = false
        #expect(model.canSetASCIIWidth)
        #expect(model.punctuationHalfWidthAfterASCII == !original)
        #expect(PunctuationSettings.current(in: defaults).halfWidthAfterASCII == !original)
        model.vimEditNavigation = true
        model.learning = false
        let reopened = SettingsModel(observeChanges: false, preferences: defaults)
        #expect(reopened.vimEditNavigation)
        #expect(!reopened.learning)
        #expect(reopened.punctuationHalfWidthAfterASCII == !original)
    }

    @Test("MS4: valid empty dictionary and populated snapshot are distinct and preserve complete entries")
    func snapshot() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        var dictionary = UserDictionary(url: fixture.url)
        try dictionary.resetAll(persist: true)
        model.refreshPersonalMemory()
        #expect(model.snapshot?.entries == [])
        #expect(model.snapshot?.entryCount == 0)
        let data = try fixture.seed()
        model.refreshPersonalMemory()
        #expect(model.snapshot?.entries.contains(data.auto) == true)
        #expect(model.snapshot?.entries.contains(data.manual) == true)
        #expect(model.snapshot?.autoCount == 2)
    }

    @Test("MS5: forget and restore write the complete manual entry and send privacy-safe events")
    func forgetUndo() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.manual, addTombstone: false)
        #expect(model.undo?.entry == data.manual)
        #expect(try UserDictionary.snapshot(at: fixture.url).entries.contains(data.manual) == false)
        #expect(fixture.events.last?.userInfo == ["op": "forget", "entryID": data.manual.id.uuidString])
        model.restoreLastEntry()
        #expect(try UserDictionary.snapshot(at: fixture.url).entries.contains(data.manual))
        #expect(model.snapshot?.tombstones == [])
        #expect(model.undo == nil)
        #expect(fixture.events.map(\.opcode) == [.forget, .restoreEntry])
        #expect(model.clearMessage == "已復原詞條")
    }

    @Test("MS6: confirmed clear preserves manual words and exclusions, confirmed reset removes everything")
    func batchScope() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.auto, addTombstone: true)
        var writer = UserDictionary(url: fixture.url)
        try writer.record(keys: "more", text: "更多")
        model.refreshPersonalMemory()
        model.clearLearning()
        #expect(model.snapshot?.entries == [data.manual])
        #expect(model.snapshot?.tombstones.count == 1)
        #expect(model.undo == nil)
        model.resetAllLearning()
        #expect(model.snapshot?.entryCount == 0)
        #expect(model.snapshot?.tombstones == [])
    }

    private func voice(_ fixture: Fixture, defaults: UserDefaults? = nil) -> VoiceModel {
        VoiceModel(preferences: defaults, hotwordsURL: fixture.directory.appendingPathComponent("hotwords.txt"),
                   modelsRoot: fixture.directory.appendingPathComponent("models"), notify: {})
    }

    @Test("MS7: voice controls follow disabled, missing, downloading and ready model states")
    func voiceStates() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = voice(fixture)
        model.selectedEngine = .qwen3ASR1p7B
        #expect(model.modelState == .off)
        model.enabled = true
        #expect(model.modelState == .missing)
        model.qwenDownload = .init(completedBytes: 1, totalBytes: 2)
        #expect(model.modelState == .downloading)
        model.qwenDownload = nil
        model.qwen1p7BReadiness = .ready
        #expect(model.modelState == .ready)
        model.enabled = false
        #expect(model.modelState == .off)
    }

    @Test("MS8: the output picker uses the same persisted voice output setting")
    func voiceOutput() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        let model = voice(fixture, defaults: defaults)
        model.enabled = true
        model.selectedEngine = .qwen3ASR1p7B
        #expect(model.modelState == .missing)
        let source = try String(contentsOf: Self.root.appendingPathComponent("Sources/TaipoSettingsApp/VoiceSection.swift"),
                                encoding: .utf8)
        #expect(source.contains("if model.enabled {"))
        #expect(source.contains(#"Picker("輸出文字", selection: $model.outputScript)"#))
        #expect(source.contains(#".task { if focusOutput { outputFocused = true } }"#))
        #expect(source.contains(#"Button("輸出文字在語音輸入設定", action: openOutputSettings)"#))
        let settings = try String(contentsOf: Self.root.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"),
                                  encoding: .utf8)
        #expect(settings.contains("VoiceDeveloperSection(model: voice) {\n                    focusVoiceOutput = true\n                    selection = .voice"))
        // The picker and focus target are at the enabled section's indentation, outside readiness.
        #expect(source.contains("\n                Picker(\"輸出文字\""))
        model.outputScript = .simplifiedCN
        #expect(VoiceSettings.outputScript(in: defaults) == .simplifiedCN)
        #expect(voice(fixture, defaults: defaults).outputScript == .simplifiedCN)
        model.outputScript = .traditionalTW
        #expect(VoiceSettings.outputScript(in: defaults) == .traditionalTW)
    }

    @Test("MS9: requesting downgrade supplies both versions and only the confirmation invokes install")
    func downgrade() throws {
        let model = InstallModel(inspectorDefaults: nil)
        let newer = IMEBundleVersion(short: "1.1", build: "89")
        let older = IMEBundleVersion(short: "1.1", build: "82")
        model.state = .updateAvailable(installed: newer, bundled: older)
        let request = try #require(model.downgrade)
        #expect(request.message.contains(newer.description))
        #expect(request.message.contains(older.description))
        var installs = 0
        #expect(installs == 0)
        model.confirmDowngrade(request, developerEnabled: true) { installs += 1 }
        #expect(installs == 1)
        #expect(model.updateVersion == nil)
    }

    @Test("MS10: reporting a confirmed typing trace stop keeps the old files and offers Finder")
    func confirmedStop() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let oldTrace = fixture.directory.appendingPathComponent("fixture.jsonl")
        let oldBytes = Data("test trace".utf8)
        try oldBytes.write(to: oldTrace)
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        let notification = Notification.Name(suite)
        _ = TypingTraceSettings.setDeveloperMode(true, in: defaults, developerDefaults: defaults,
                                                 notification: notification, postNotification: false)
        _ = TypingTraceSettings.setEnabled(true, in: defaults, developerDefaults: defaults,
                                           notification: notification, postNotification: false)
        let result = TypingTraceSettings.setDeveloperMode(false, in: defaults, developerDefaults: defaults,
                                                          notification: notification, postNotification: false)
        #expect(result == .stopped)
        #expect(!TypingTraceSettings.isEnabled(in: defaults, developerDefaults: defaults))
        let notice = try #require(TypingTraceNotice(result: result, directory: fixture.directory))
        #expect(notice.title == "已停止打字紀錄")
        #expect(notice.folder == fixture.directory)
        #expect(try Data(contentsOf: oldTrace) == oldBytes)
    }

    @Test("MS11: app-level refresh migrates an unavailable default and keeps the hotword draft and progress")
    func voiceLifecycle() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        defaults.set(true, forKey: VoiceSettings.enabledKey)
        let model = voice(fixture, defaults: defaults)
        #expect(model.selectedEngine == .breeze)
        model.hotwordsRaw = "跨頁草稿"
        model.qwenDownload = .init(completedBytes: 1, totalBytes: 3)
        model.migrateDefaultViewEngine(developerMode: true)
        #expect(model.selectedEngine == .breeze)
        model.migrateDefaultViewEngine(developerMode: false)
        #expect(model.selectedEngine == .qwen3ASR1p7B)
        #expect(model.hotwordsDirty)
        #expect(model.hotwordsRaw == "跨頁草稿")
        #expect(model.qwenDownload?.fraction == 1.0 / 3.0)
    }

    struct ControlCase: Decodable, Sendable, CustomTestStringConvertible {
        let id: String
        let expect: String
        let file: String
        let fragment: String

        var testDescription: String { id }

        static let rows: [Self] = {
            guard let url = Bundle.module.url(forResource: "mac-settings-sidebar-cases", withExtension: "json",
                                               subdirectory: "Cases"),
                  let data = try? Data(contentsOf: url),
                  let rows = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
            return rows
        }()
    }

    @Test("MS12: every inventory item maps to a unique control or state in its owning view")
    func inventory() {
        let expected = [("I", 15), ("Q", 5), ("T", 5), ("P", 14), ("V", 15), ("D", 21), ("F", 3)]
            .flatMap { prefix, count in (1...count).map { String(format: "%@%02d", prefix, $0) } }
        let rows = ControlCase.rows
        #expect(rows.filter { !$0.id.hasPrefix("TRACE_") }.map(\.id) == expected)
        #expect(rows.count == 83)
        #expect(Set(rows.map { "\($0.file)|\($0.expect)|\($0.fragment)" }).count == rows.count)
    }

    @Test("MS12: mapped wiring is executable code in the designated view", arguments: ControlCase.rows)
    func controlWiring(_ row: ControlCase) throws {
        let source = try String(contentsOf: Self.root.appendingPathComponent("Sources/TaipoSettingsApp/\(row.file)"),
                                encoding: .utf8)
        let declaration = try #require(source.range(
            of: #"(?m)^\s*(?:private )?(?:struct|var|func) "# + row.expect + #"\b[^\n]*\{"#,
            options: .regularExpression
        ), "missing declaration for \(row.id)")
        var depth = 1
        let body = source[declaration.upperBound...].prefix { character in
            if character == "{" { depth += 1 }
            if character == "}" { depth -= 1 }
            return depth > 0
        }
        let code = body.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        #expect(code.contains(row.fragment), "\(row.id) missing in \(row.expect)")
    }

    @Test("MS13: undo restores both the selected record and auto siblings in the same transaction")
    func neverLearnUndo() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        let before = model.snapshot
        model.forget(data.auto, addTombstone: true)
        #expect(model.snapshot?.entries == [data.manual])
        #expect(model.snapshot?.tombstones.first?.text == data.auto.text)
        #expect(model.undo?.stoppedLearning == true)
        model.restoreLastEntry()
        #expect(try UserDictionary.snapshot(at: fixture.url) == before)
        #expect(fixture.events.map(\.opcode) == [.forgetWithTombstone, .restoreEntry])
    }

    @Test("MS14: only the last operation remains reversible after waiting, with no undo file")
    func latestUndo() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.manual, addTombstone: false)
        model.forget(data.auto, addTombstone: false)
        try await Task.sleep(for: .seconds(6))
        #expect(model.undo?.entry == data.auto)
        model.restoreLastEntry()
        #expect(model.snapshot?.entries.contains(data.manual) == false)
        #expect(model.snapshot?.entries.contains(data.auto) == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["user.json"])
    }

    @Test("MS15: leaving the page or closing the window clears the in-memory undo")
    func discard() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.manual, addTombstone: false)
        #expect(fixture.model().undo == nil)
        model.discardUndo()
        model.restoreLastEntry()
        #expect(model.undo == nil)
        #expect(model.snapshot?.entries.contains(data.manual) == false)
        model.forget(data.auto, addTombstone: false)
        #expect(model.undo != nil)
        model.clearLearning()
        #expect(model.undo == nil)
        var writer = UserDictionary(url: fixture.url)
        try writer.addManualEntry(keys: "more", text: "更多", language: .zh)
        model.refreshPersonalMemory()
        let manual = try #require(model.snapshot?.entries.first)
        model.forget(manual, addTombstone: false)
        #expect(model.undo != nil)
        model.resetAllLearning()
        #expect(model.undo == nil)

        let source = try String(contentsOf: Self.root.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"),
                                encoding: .utf8)
        #expect(source.contains(".onDisappear { model.discardUndo() }"))
        #expect(source.contains(".onChange(of: selection) { _, page in\n            model.discardUndo()"))
    }

    @Test("MF1: missing and empty snapshots succeed, corrupt and denied reads fail without rewriting")
    func readFailures() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        model.refreshPersonalMemory()
        #expect(model.snapshot?.entryCount == 0)
        let corrupt = Data("invalid JSON".utf8)
        try corrupt.write(to: fixture.url)
        do {
            _ = try UserDictionary.snapshot(at: fixture.url)
            Issue.record("invalid dictionary was accepted")
        } catch {
            #expect(String(describing: error) == "user dictionary read failed")
        }
        model.refreshPersonalMemory()
        #expect(model.snapshot == nil)
        model.resetAllLearning()
        #expect(try Data(contentsOf: fixture.url) == corrupt)
        let denied = fixture.model(read: { _ in throw CocoaError(.fileReadNoPermission) })
        denied.refreshPersonalMemory()
        #expect(denied.snapshot == nil)
    }

    @Test("MF2: retry preserves the original file and recovers when reading is possible")
    func retry() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        var denied = true
        let model = fixture.model(read: { url in
            if denied { throw CocoaError(.fileReadNoPermission) }
            return try UserDictionary.snapshot(at: url)
        })
        let before = try Data(contentsOf: fixture.url)
        model.refreshPersonalMemory()
        model.refreshPersonalMemory()
        #expect(model.snapshot == nil)
        #expect(try Data(contentsOf: fixture.url) == before)
        denied = false
        model.refreshPersonalMemory()
        #expect(model.snapshot?.entries.contains(data.manual) == true)
    }

    @Test("MF3: any malformed field prevents a partial dictionary snapshot")
    func noPartialSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        for bytes in [
            #"{"version":2,"entries":[],"tombstones":[{}],"words":[]}"#,
            #"{"version":2,"entries":[{}],"tombstones":[],"words":[]}"#,
        ] {
            let data = Data(bytes.utf8)
            try data.write(to: fixture.url)
            model.refreshPersonalMemory()
            #expect(model.snapshot == nil)
            model.clearLearning()
            #expect(try Data(contentsOf: fixture.url) == data)
        }
    }

    @Test("MF4: a failed forget leaves the original record and creates no success or undo")
    func forgetFailure() throws { try mutationFailure(addTombstone: false) }

    @Test("MF14: a failed never-learn operation leaves entries and exclusions unchanged")
    func neverLearnFailure() throws { try mutationFailure(addTombstone: true) }

    private func mutationFailure(addTombstone: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model: SettingsModel
        if geteuid() == 0 {
            let invalid = fixture.url.appendingPathComponent("user.json")
            model = fixture.model(at: invalid, read: { _ in try UserDictionary.snapshot(at: fixture.url) })
        } else {
            model = fixture.model()
        }
        model.refreshPersonalMemory()
        let before = model.snapshot
        let bytes = try Data(contentsOf: fixture.url)
        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path) }
        model.forget(data.auto, addTombstone: addTombstone)
        #expect(try Data(contentsOf: fixture.url) == bytes)
        #expect(model.snapshot == before)
        #expect(model.undo == nil)
        #expect(model.clearMessage.hasPrefix("操作失敗"))
        #expect(fixture.events.isEmpty)
    }

    @Test("MF5: a failed restore keeps undo available for retry")
    func restoreFailure() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.manual, addTombstone: false)
        let valid = try Data(contentsOf: fixture.url)
        try Data("broken".utf8).write(to: fixture.url)
        model.restoreLastEntry()
        #expect(model.undoFailed)
        #expect(model.undo?.entry == data.manual)
        #expect(fixture.events.count == 1)
        try valid.write(to: fixture.url)
        model.restoreLastEntry()
        #expect(model.snapshot?.entries.contains(data.manual) == true)
        #expect(!model.undoFailed)
    }

    @Test("MF6: restoring a record after another writer recreates it preserves the newer entry")
    func concurrentLearning() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        var writer = UserDictionary(url: fixture.url)
        let undo = try UserDictionaryStore.forget(data.auto, addTombstone: false, at: fixture.url, notify: { _ in })
        try writer.recordOnDisk(keys: data.auto.keys, text: data.auto.text, precedingText: data.auto.contextPrefix,
                                language: data.auto.language, newWord: nil)
        let before = try UserDictionary.snapshot(at: fixture.url)
        #expect(!before.entries.contains(data.auto))
        #expect(throws: UserDictionary.EditError.self) {
            try UserDictionaryStore.restore(undo, at: fixture.url, notify: { _ in Issue.record("posted on conflict") })
        }
        #expect(try UserDictionary.snapshot(at: fixture.url) == before)
    }

    @Test("SL12: the Mac decoder learns from the current dictionary and applies delayed notifications by reloading")
    func sharedDecoderSettingsIntegration() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let decoder = try fixture.decoder()
        #expect(decoder.learnedMatch(for: data.manual.keys) == data.manual)
        let undo = try UserDictionaryStore.forget(data.manual, addTombstone: false, at: fixture.url, notify: { _ in })
        try decoder.learn(input: "sample", chosen: "sample")
        #expect(try UserDictionary.snapshot(at: fixture.url).entries.contains(data.manual) == false)

        var restored: PersonalMemorySyncEvent?
        try UserDictionaryStore.restore(undo, at: fixture.url) { restored = $0 }
        #expect(decoder.learnedMatch(for: data.manual.keys) == nil)
        try decoder.applySyncEvent(try #require(restored))
        #expect(decoder.learnedMatch(for: data.manual.keys) == data.manual)
        let entries = try UserDictionary.snapshot(at: fixture.url).entries
        #expect(entries.contains(data.manual))
        #expect(entries.contains { $0.keys == "sample" })
        // Delayed notifications cannot replay the deletion over a later restore.
        try decoder.applySyncEvent(.init(opcode: .forget, entryID: data.manual.id))
        #expect(decoder.learnedMatch(for: data.manual.keys) == data.manual)
        #expect(try UserDictionary.snapshot(at: fixture.url).entries == entries)

        let source = try String(contentsOf: Self.root.appendingPathComponent("Sources/TaipoIMEApp/main.swift"),
                                encoding: .utf8)
        #expect(source.range(of: #"Decoder\(lexicon:[^\n]+userDictionaryURL: UserDictionaryStore\.defaultURL,\s+sharedUserDictionary: true, personalMemory: personalMemory\)"#,
                             options: .regularExpression) != nil)
    }

    @Test("SL11: consecutive read-only saves retain both choices and retry without resurrecting a forgotten entry")
    func sharedDecoderFailedWrites() throws {
        guard geteuid() != 0 else { return }
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let decoder = try fixture.decoder()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path) }
        #expect(throws: UserDictionaryError.self) { try decoder.learn(input: "test", chosen: "小狗", precedingText: "這隻") }
        #expect(throws: UserDictionaryError.self) { try decoder.learn(input: "sample", chosen: "sample") }
        #expect(decoder.learnedMatch(for: "test", precedingText: "這隻")?.count == 3)
        #expect(decoder.learnedMatch(for: "sample")?.text == "sample")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path)
        _ = try UserDictionaryStore.forget(data.auto, addTombstone: false, at: fixture.url, notify: { _ in })
        try decoder.learn(input: "another", chosen: "another")
        let entries = try UserDictionary.snapshot(at: fixture.url).entries
        #expect(!entries.contains { $0.keys == data.auto.keys && $0.contextPrefix == data.auto.contextPrefix })
        #expect(entries.contains { $0.keys == "sample" && $0.count == 1 })
        #expect(entries.contains { $0.keys == "another" })
    }

    @Test("SL11: read failures and a held directory lock keep learning in memory with a bounded delay")
    func sharedDecoderReadAndLockFailure() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try fixture.seed()
        let decoder = try fixture.decoder()
        let original = try Data(contentsOf: fixture.url)
        try Data("broken".utf8).write(to: fixture.url)
        #expect(throws: UserDictionaryError.self) { try decoder.learn(input: "sample", chosen: "sample") }
        #expect(decoder.learnedMatch(for: "sample")?.text == "sample")
        try original.write(to: fixture.url)

        let fd = open(fixture.directory.path, O_RDONLY)
        try #require(fd >= 0)
        defer { _ = close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let start = ContinuousClock.now
        #expect(throws: UserDictionaryError.self) { try decoder.learn(input: "another", chosen: "another") }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(decoder.learnedMatch(for: "another")?.text == "another")
        #expect(try Data(contentsOf: fixture.url) == original)
        try #require(flock(fd, LOCK_UN) == 0)
        try decoder.learn(input: "third", chosen: "third")
        let entries = try UserDictionary.snapshot(at: fixture.url).entries
        #expect(entries.contains { $0.keys == "sample" && $0.count == 1 })
        #expect(entries.contains { $0.keys == "another" && $0.count == 1 })
    }

    @Test("MF4: a stale forget clears the preceding undo, and removing an exclusion clears a new undo")
    func staleUndoClearsOnEdits() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.manual, addTombstone: false)
        #expect(model.undo != nil)
        model.forget(data.manual, addTombstone: false)
        #expect(model.undo == nil)
        #expect(model.clearMessage.hasPrefix("操作失敗"))
        model.forget(data.auto, addTombstone: true)
        let excluded = try #require(model.snapshot?.tombstones.first)
        #expect(model.undo != nil)
        model.removeTombstone(excluded)
        #expect(model.undo == nil)
        #expect(model.snapshot?.tombstones.isEmpty == true)
    }

    @Test("MF7: a blocked model directory prevents download and cancellation has its own result")
    func voiceFailures() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let blocked = fixture.directory.appendingPathComponent("models")
        try Data("file".utf8).write(to: blocked)
        let model = voice(fixture)
        model.selectedEngine = .qwen3ASR1p7B
        model.enabled = true
        #expect(model.modelState == .notWritable)
        model.downloadQwen1p7B()
        #expect(model.qwenDownload == nil)
        #expect(QwenDownloadOutcome.finish(.failure(CancellationError()), enabled: false, reload: { _ in }) == "已取消下載")
        #expect(QwenDownloadOutcome.finish(.failure(URLError(.notConnectedToInternet)), enabled: true,
                                          reload: { _ in Issue.record("reloaded on failure") }).hasPrefix("下載失敗"))
    }

    @Test("MF8: an install error leaves an unavailable state and the retry gate")
    func installFailure() {
        let model = InstallModel(inspectorDefaults: nil)
        model.state = .notInstalled
        model.busy = true
        #expect(!model.ready)
        model.busy = false
        model.message = "安裝失敗"
        #expect(!model.ready)
        #expect(model.state == .notInstalled)
    }

    @Test("MF9: downgrade fails closed when developer mode is off, busy, or versions changed")
    func downgradeGuards() throws {
        let model = InstallModel(inspectorDefaults: nil)
        let newer = IMEBundleVersion(short: "2", build: "2")
        let older = IMEBundleVersion(short: "1", build: "1")
        model.state = .updateAvailable(installed: newer, bundled: older)
        let request = try #require(model.downgrade)
        let mustNotInstall: () -> Void = { Issue.record("unexpected install") }
        model.confirmDowngrade(request, developerEnabled: false, perform: mustNotInstall)
        model.busy = true
        model.confirmDowngrade(request, developerEnabled: true, perform: mustNotInstall)
        model.busy = false
        model.state = .upToDate(version: newer)
        model.confirmDowngrade(request, developerEnabled: true, perform: mustNotInstall)
    }

    @Test("MF10: unconfirmed stop never reports success or offers Finder")
    func unconfirmedStop() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let notice = try #require(TypingTraceNotice(result: .unconfirmed, directory: fixture.directory))
        #expect(notice.title == "無法確認打字紀錄已停止")
        #expect(notice.message.contains("重新登入"))
        #expect(notice.folder == nil)
        #expect(TypingTraceNotice(result: .unchanged, directory: fixture.directory) == nil)
    }

    @Test("MF11: unavailable Sparkle cannot start a check")
    func updatesUnavailable() {
        let model = UpdaterModel()
        #expect(!model.available)
        #expect(!model.canCheckForUpdates)
        model.checkForUpdates()
        #expect(!model.canCheckForUpdates)
    }

    @Test("MF12: refreshing app-owned voice state retains a running operation and its result")
    func refreshWhileBusy() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = voice(fixture)
        model.enabled = true
        model.selectedEngine = .qwen3ASR1p7B
        model.qwenDownload = .init(completedBytes: 1, totalBytes: 4)
        model.downloadQwen1p7B()
        model.refreshAvailability()
        #expect(model.qwenDownload?.fraction == 0.25)
        model.qwenDownload = nil
        model.qwenMessage = "已取消下載"
        model.refreshAvailability()
        #expect(model.qwenMessage == "已取消下載")
    }

    @Test("MF13: never-learn undo never removes a replacement tombstone")
    func conflictingTombstone() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model()
        model.refreshPersonalMemory()
        model.forget(data.auto, addTombstone: true)
        let old = try #require(model.snapshot?.tombstones.first)
        var writer = UserDictionary(url: fixture.url)
        try writer.removeTombstone(id: old.id)
        try writer.record(keys: data.auto.keys, text: data.auto.text)
        let entry = try #require(writer.listEntries().first { $0.keys == data.auto.keys })
        try writer.forget(entryID: entry.id, addTombstone: true)
        let before = try UserDictionary.snapshot(at: fixture.url)
        model.restoreLastEntry()
        #expect(model.snapshot == before)
        #expect(!model.undoFailed)
        #expect(model.undo == nil)
        #expect(model.clearMessage == "無法復原，這筆紀錄已變更。")
        #expect(fixture.events.count == 1)
    }

    @Test("MF15: no confirmation changes nothing and failed batch storage preserves the snapshot")
    func batchFailure() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let data = try fixture.seed()
        let model = fixture.model(remove: { _ in throw CocoaError(.fileWriteNoPermission) })
        model.refreshPersonalMemory()
        model.forget(data.auto, addTombstone: true)
        let before = try Data(contentsOf: fixture.url)
        #expect(model.undo != nil)
        #expect(model.clearMessage.isEmpty)
        model.resetAllLearning()
        #expect(try Data(contentsOf: fixture.url) == before)
        #expect(model.snapshot?.tombstones.count == 1)
        #expect(model.clearMessage.hasPrefix("重置失敗"))
        #expect(model.undo == nil)
        #expect(fixture.events.count == 1)
    }

    @Test("MB1: native text and the explicit editor focus border meet contrast thresholds")
    func contrast() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            var result: Result<Void, Error>?
            appearance.performAsCurrentDrawingAppearance {
                result = Result {
                    for (foreground, background, threshold, role) in [
                        (NSColor.labelColor, NSColor.windowBackgroundColor, 4.5, "label"),
                        (SettingsColors.supportingText, NSColor.windowBackgroundColor, 4.5, "supporting text"),
                        (SettingsColors.supportingText, NSColor.controlBackgroundColor, 4.5, "supporting text on controls"),
                        (NSColor.labelColor, NSColor.textBackgroundColor, 3.0, "editor focus border"),
                    ] {
                        let fg = try #require(foreground.usingColorSpace(.sRGB))
                        let bg = try #require(background.usingColorSpace(.sRGB))
                        let background = [bg.redComponent, bg.greenComponent, bg.blueComponent]
                        let raw = [fg.redComponent, fg.greenComponent, fg.blueComponent]
                        let displayed = zip(raw, background).map { a, b in a * fg.alphaComponent + b * (1 - fg.alphaComponent) }
                        func luminance(_ rgb: [CGFloat]) -> CGFloat {
                            let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
                            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
                        }
                        let values = [luminance(displayed), luminance(background)].sorted()
                        let contrast = (values[1] + 0.05) / (values[0] + 0.05)
                        print("MB1 \(name.rawValue) \(role) \(displayed) / \(background): \(contrast)")
                        #expect(contrast >= threshold, "\(role) in \(name.rawValue)")
                    }
                }
            }
            try result?.get()
        }
    }

    @Test("MO1: read and edit errors do not render raw file paths or dictionary records")
    func messagePrivacy() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.model(remove: { _ in throw CocoaError(.fileWriteNoPermission,
                                                                 userInfo: [NSFilePathErrorKey: "/private/example"]) })
        _ = try fixture.seed()
        model.refreshPersonalMemory()
        model.resetAllLearning()
        #expect(model.clearMessage == "重置失敗，請再試一次。")
    }

    @Test("MO2: stopped, unconfirmed, and stopped with no old folder produce distinct notices")
    func tracePresentation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let found = try #require(TypingTraceNotice(result: .stopped, directory: fixture.directory))
        let missing = try #require(TypingTraceNotice(result: .stopped, directory: fixture.url))
        let unconfirmed = try #require(TypingTraceNotice(result: .unconfirmed, directory: fixture.directory))
        #expect(found.message.contains("移到垃圾桶"))
        #expect(missing.message == "找不到舊紀錄的資料夾。")
        #expect(unconfirmed.title != found.title)
        #expect(missing.folder == nil)
    }
}
#endif
