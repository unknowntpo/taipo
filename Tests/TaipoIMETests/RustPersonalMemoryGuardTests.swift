// Spec 062 Behavior 8 without Rust: a fake store stands in for `TaipoUserDict`, so root `swift test` covers the
// switch, the backup, Secure Input and the failure rules. Every file is in a temporary directory.
import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Keeps its data in a `UserDictionary` on the same file and counts the calls that reach it.
private final class FakeStore: ReloadablePersonalMemoryStore {
    final class Log { var opens = 0, records = 0, reloads = 0; var openError: Error?; var blocked = false }
    struct Corrupt: Error {}
    private var dict: UserDictionary
    private let url: URL
    private let log: Log

    init(_ url: URL, _ log: Log) throws {
        log.opens += 1
        if let e = log.openError { throw e }
        (self.url, self.log, dict) = (url, log, UserDictionary(url: url))
    }

    var isAvailable: Bool { true }
    var isWriteBlocked: Bool { log.blocked }
    var diagnostics: [String] { [] }
    var words: [UserDictionary.Word] { dict.words }
    var hasEntries: Bool { dict.hasEntries }
    var hasPreservedData: Bool { dict.hasPreservedData }
    var autoEntryCount: Int { dict.autoEntryCount }
    func reload() throws {
        log.reloads += 1
        if let e = log.openError { throw e }
        log.blocked = false
        dict = UserDictionary(url: url)
    }
    func bestMatch(keys: String, precedingText: String) -> PersonalEntry? { dict.bestMatch(keys: keys, precedingText: precedingText) }
    func listEntries() -> [PersonalEntry] { dict.listEntries() }
    func listTombstones() -> [PersonalTombstone] { dict.listTombstones() }
    func record(keys: String, text: String, precedingText: String, language: Language?, newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalMemoryRecordResult {
        log.records += 1
        return try dict.record(keys: keys, text: text, precedingText: precedingText, language: language, newWord: newWord, persist: persist)
    }
    func addManualEntry(keys: String, contextPrefix: String, text: String, language: Language, newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalEntry {
        try dict.addManualEntry(keys: keys, contextPrefix: contextPrefix, text: text, language: language, newWord: newWord, persist: persist)
    }
    func forget(entryID: UUID, addTombstone: Bool, tombstoneID: UUID?, persist: Bool) throws -> Bool {
        try dict.forget(entryID: entryID, addTombstone: addTombstone, tombstoneID: tombstoneID, persist: persist)
    }
    func removeTombstone(id: UUID, persist: Bool) throws -> Bool { try dict.removeTombstone(id: id, persist: persist) }
    func clearAutoEntries(persist: Bool) throws { try dict.clearAutoEntries(persist: persist) }
    func resetAll(persist: Bool) throws { try dict.resetAll(persist: persist) }
    func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool) throws { try reload() }
}

private final class Switch { var on = false; var secure = false }

private struct Fixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-rust-guard-\(UUID().uuidString)")
    let log = FakeStore.Log()
    let flags = Switch()
    var url: URL { dir.appendingPathComponent("user.json") }
    var backup: URL { dir.appendingPathComponent("user.json.pre-rust.bak") }
    var provider: PersonalMemoryProvider {
        PersonalMemoryProvider(isRustEnabled: { [flags] in flags.on }, isSecureInput: { [flags] in flags.secure }) { [log] url, _ in
            try FakeStore(url, log)
        }
    }

    init() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    func remove() { try? FileManager.default.removeItem(at: dir) }
    /// A two-syllable word: lookup returns it after one use, unlike a single syllable (Spec 048).
    func seed() throws {
        var d = UserDictionary(url: url)
        _ = try d.record(keys: "su3cl3", text: "妳好")
    }
    func decoder() throws -> Decoder {
        try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url, personalMemory: provider)
    }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }
}

@Test("UF20: the switch is off by default and for any non-Bool value; off means UserDictionary, no backup and no Rust call")
func rustMemoryDefaultsOff() throws {
    let suite = "taipo.uf20.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(RustPersonalMemorySettings.enabledKey == "useRustPersonalMemory")
    #expect(!RustPersonalMemorySettings.isEnabled(in: defaults))
    #expect(!RustPersonalMemorySettings.isEnabled(in: nil))
    defaults.set("yes", forKey: RustPersonalMemorySettings.enabledKey)
    #expect(!RustPersonalMemorySettings.isEnabled(in: defaults))
    RustPersonalMemorySettings.setEnabled(true, in: defaults)
    #expect(RustPersonalMemorySettings.isEnabled(in: defaults))

    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    let d = try f.decoder()
    #expect(!d.usesRustPersonalMemory)
    try d.learn(input: "su3cl3", chosen: "妳好")
    #expect(f.log.opens == 0)
    #expect(try f.names() == ["user.json"])
    #expect(f.provider.open(url: f.url) is UserDictionary)
    #expect(PersonalMemoryProvider.swift.open(url: f.url) is UserDictionary)
}

@Test("UF20: only a Bool turns the switch on; the numbers 1, 0 and 1.0 count as off")
func rustMemoryIgnoresNumbers() throws {
    let suite = "taipo.uf20.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = RustPersonalMemorySettings.enabledKey
    for number in [1, 0, 1.0, NSNumber(value: Int8(1))] as [Any] {
        defaults.set(number, forKey: key)
        #expect(!RustPersonalMemorySettings.isEnabled(in: defaults), "\(number)")
        RustPersonalMemorySettings.setEnabled(true, in: defaults)
        #expect(RustPersonalMemorySettings.isEnabled(in: defaults), "the user can still turn it on after \(number)")
        defaults.removeObject(forKey: key)
    }
    defaults.set(true, forKey: key)
    #expect(RustPersonalMemorySettings.isEnabled(in: defaults))
    defaults.set(false, forKey: key)
    #expect(!RustPersonalMemorySettings.isEnabled(in: defaults))
}

@Test("UF21: the first Rust write copies user.json to user.json.pre-rust.bak (0600) once; a later write never changes the copy")
func rustMemoryBacksUpOnce() throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    let before = try Data(contentsOf: f.url)
    f.flags.on = true
    let d = try f.decoder()
    #expect(d.usesRustPersonalMemory)
    #expect(d.learnedMatch(for: "su3cl3")?.text == "妳好")
    #expect(try f.names() == ["user.json"], "opening and looking up write nothing")
    try d.learn(input: "up ", chosen: "音")
    #expect(try Data(contentsOf: f.backup) == before)
    let mode = try #require(FileManager.default.attributesOfItem(atPath: f.backup.path)[.posixPermissions] as? Int)
    #expect(mode == 0o600)
    try d.learn(input: "ji3", chosen: "婐")
    #expect(try Data(contentsOf: f.backup) == before, "one time only")
    #expect(try f.names() == ["user.json", "user.json.pre-rust.bak"], "no temp file left")

    // No file yet: there is nothing to copy, and the write still works.
    let g = try Fixture(); defer { g.remove() }
    g.flags.on = true
    try g.decoder().learn(input: "up ", chosen: "音")
    #expect(try g.names() == ["user.json"])
}

@Test("UF21: when the copy cannot be written, user.json is not written either")
func rustMemoryNeedsTheBackup() throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    f.flags.on = true
    let d = try f.decoder()
    let before = try Data(contentsOf: f.url)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.dir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.dir.path) }
    #expect(throws: PersonalMemoryStoreError.backupFailed(errno: EACCES)) { try d.learn(input: "su3cl3", chosen: "妳好") }
    #expect(f.log.records == 0)
    #expect(try Data(contentsOf: f.url) == before)
}

@Test("UF21: a folder, a link or a file that is not 0600 at the backup path stops the write; user.json stays the same",
      arguments: ["folder", "link", "dangling link", "0644 file"])
func rustMemoryNeedsARealBackup(_ kind: String) throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    let files = FileManager.default
    let other = f.dir.appendingPathComponent("other")
    switch kind {
    case "folder": try files.createDirectory(at: f.backup, withIntermediateDirectories: false)
    case "link":
        #expect(files.createFile(atPath: other.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        try files.createSymbolicLink(at: f.backup, withDestinationURL: other)
    case "dangling link": try files.createSymbolicLink(at: f.backup, withDestinationURL: other)
    default: #expect(files.createFile(atPath: f.backup.path, contents: Data(), attributes: [.posixPermissions: 0o644]))
    }
    let (before, names) = (try Data(contentsOf: f.url), try f.names())
    f.flags.on = true
    let d = try f.decoder()
    #expect(throws: PersonalMemoryStoreError.backupFailed(errno: EEXIST)) { try d.learn(input: "up ", chosen: "音") }
    #expect(f.log.records == 0)
    #expect(try Data(contentsOf: f.url) == before)
    #expect(try f.names() == names, "no temp file left")
}

@Test("UF22: record throws under Secure Input before it reaches the Rust store or the disk; it works again after")
func rustMemoryNeverRecordsUnderSecureInput() throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = true
    let d = try f.decoder()
    f.flags.secure = true
    #expect(throws: PersonalMemoryStoreError.secureInput) { try d.learn(input: "up ", chosen: "音") }
    #expect(f.log.records == 0)
    #expect(try f.names() == [])

    // The session keeps running: the failed learn is one diagnostic line without the text.
    f.flags.secure = false
    let session = CompositionSession(decoder: d, isLearningEnabled: { true }, isSecureInput: { f.flags.secure })
    for key in parseKeys("g4cl3") { _ = session.handle(key) }
    f.flags.secure = true
    for key in parseKeys("{Down}{Down}{Enter}") { _ = session.handle(key) }
    #expect(f.log.records == 0)
    f.flags.secure = false
    try d.learn(input: "up ", chosen: "音")
    #expect(f.log.records == 1)
}

@Test("UF23: a file the Rust store cannot open gives no match, throws on write, is left alone, and is tried again later")
func rustMemoryDegradesWhenUnavailable() throws {
    let f = try Fixture(); defer { f.remove() }
    let newer = Data(#"{"version":3}"#.utf8)
    try newer.write(to: f.url)
    f.flags.on = true
    f.log.openError = FakeStore.Corrupt()
    let d = try f.decoder()
    #expect(d.usesRustPersonalMemory)
    #expect(d.diagnostics.count == 1)
    #expect(d.learnedMatch(for: "up ") == nil)
    #expect(!d.hasPersonalEntries)
    #expect(d.candidates(for: "su3cl3", previousLanguage: nil).first?.text == "你好", "typing goes on")
    #expect(throws: PersonalMemoryStoreError.unavailable) { try d.learn(input: "up ", chosen: "音") }
    #expect(throws: PersonalMemoryStoreError.unavailable) { try d.applySyncEvent(.init(opcode: .clearAuto)) }
    var removed: [URL] = []
    #expect(throws: PersonalMemoryStoreError.unavailable) {
        try UserDictionaryStore.clear(at: f.url, memory: f.provider, remove: { removed.append($0) }, notify: {})
    }
    #expect(removed == [], "a file that could not be read never goes to Trash as empty")
    #expect(try f.names() == ["user.json"])
    #expect(try Data(contentsOf: f.url) == newer)

    try FileManager.default.removeItem(at: f.url)
    f.log.openError = nil
    try d.learn(input: "su3cl3", chosen: "妳好")
    #expect(d.learnedMatch(for: "su3cl3")?.text == "妳好")
    #expect(d.diagnostics == [])
}

@Test("UF23: a store whose writes are blocked reloads before the next write")
func rustMemoryReloadsWhenBlocked() throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = true
    let d = try f.decoder()
    f.log.blocked = true
    try d.learn(input: "up ", chosen: "音")
    #expect(f.log.reloads == 1)
    #expect(UserDictionary(url: f.url).listEntries().map(\.text) == ["音"])
}

@Test("UF24: the running decoder follows the switch before its next write, both ways, and keeps every entry")
func rustMemoryFollowsTheSwitch() throws {
    let f = try Fixture(); defer { f.remove() }
    let d = try f.decoder()
    try d.learn(input: "up ", chosen: "音")
    f.flags.on = true
    try d.learn(input: "su3cl3", chosen: "妳好")
    #expect(d.usesRustPersonalMemory)
    #expect(f.log.records == 1)
    f.flags.on = false
    try d.learn(input: "ji3", chosen: "婐")
    #expect(!d.usesRustPersonalMemory)
    #expect(f.log.records == 1)
    #expect(Set(d.listPersonalEntries().map(\.text)) == ["音", "妳好", "婐"])
    #expect(Set(UserDictionary(url: f.url).listEntries().map(\.text)) == ["音", "妳好", "婐"])
}

@Test("UF24: Settings writes with the same store, and a sync event makes the input method read the file again")
func rustMemorySettingsUseTheSameStore() throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = true
    let ime = try f.decoder()
    try ime.learn(input: "up ", chosen: "音")
    try ime.learn(input: "su3cl3", chosen: "妳好")
    let id = try #require(ime.listPersonalEntries().first { $0.text == "音" }?.id)
    var event: PersonalMemorySyncEvent?
    let opens = f.log.opens
    #expect(try UserDictionaryStore.forget(entryID: id, addTombstone: true, at: f.url, memory: f.provider) { event = $0 })
    #expect(f.log.opens == opens + 1)
    try ime.applySyncEvent(try #require(event))
    #expect(ime.listPersonalEntries().map(\.text) == ["妳好"])
    #expect(ime.listPersonalTombstones().map(\.id) == [try #require(event).tombstoneID])
    #expect(try ime.learn(input: "up ", chosen: "音") == .blockedByTombstone)
    _ = try UserDictionaryStore.addManualEntry(keys: "ji3", text: "婐", language: .zh, at: f.url, memory: f.provider) { event = $0 }
    try ime.applySyncEvent(try #require(event))
    #expect(ime.learnedMatch(for: "ji3")?.origin == .manual)
    try ime.learn(input: "su3cl3", chosen: "妳好")
    try UserDictionaryStore.clearForSettings(reset: false, confirmed: UserDictionary.oldCopies(of: f.url), onlyOldCopies: false, at: f.url,
                                             remove: { try FileManager.default.removeItem(at: $0) }, notify: {})
    try ime.applySyncEvent(.init(opcode: .clearAuto))
    #expect(ime.listPersonalEntries().map(\.text) == ["婐"], "clearing keeps manual entries")
}

@Test("UF24: Mac Settings forget and restore back up the file and reload the shared Rust decoder")
func macSettingsRustProviderForgetAndRestore() throws {
    let f = try Fixture()
    defer { f.remove() }
    try f.seed()
    f.flags.on = true
    let provider = f.provider
    let ime = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: f.url,
                          sharedUserDictionary: true, personalMemory: provider)
    #expect(ime.usesRustPersonalMemory)
    let original = try Data(contentsOf: f.url)
    let entry = try #require(ime.listPersonalEntries().first)
    #expect(!FileManager.default.fileExists(atPath: f.backup.path))

    var event: PersonalMemorySyncEvent?
    let undo = try UserDictionaryStore.forget(entry, addTombstone: true, at: f.url, memory: provider) { event = $0 }
    #expect(try Data(contentsOf: f.backup) == original)
    let forgot = try #require(event)
    #expect(forgot.opcode == .forgetWithTombstone)
    let tombstoneID = try #require(forgot.tombstoneID)
    #expect(ime.listPersonalEntries() == [entry])
    try UserDictionaryStore.receive(forgot, decoder: ime, at: f.url, memory: provider)
    #expect(ime.listPersonalEntries().isEmpty)
    #expect(ime.listPersonalTombstones().map(\.id) == [tombstoneID])
    #expect(f.log.reloads == 1)

    event = nil
    try UserDictionaryStore.restore(undo, at: f.url, memory: provider) { event = $0 }
    let restored = try #require(event)
    #expect(restored.opcode == .restoreEntry)
    try UserDictionaryStore.receive(restored, decoder: ime, at: f.url, memory: provider)
    #expect(ime.listPersonalEntries() == [entry])
    #expect(ime.listPersonalTombstones().isEmpty)
    #expect(f.log.reloads == 2)
    #expect(try Data(contentsOf: f.backup) == original)
}

@Test("UF21: Mac Settings reset removes the dictionary and its Rust backup before notifying")
func macSettingsRustProviderReset() throws {
    let f = try Fixture()
    defer { f.remove() }
    try f.seed()
    f.flags.on = true
    try f.decoder().learn(input: "su3cl3", chosen: "妳好")
    let files = FileManager.default
    try #require(files.fileExists(atPath: f.url.path))
    try #require(files.fileExists(atPath: f.backup.path))

    var notified = false
    try UserDictionaryStore.clearForSettings(reset: true, confirmed: UserDictionary.oldCopies(of: f.url), onlyOldCopies: false, at: f.url,
                                            remove: { try files.removeItem(at: $0) }) {
        #expect(!files.fileExists(atPath: f.url.path))
        #expect(!files.fileExists(atPath: f.backup.path))
        notified = true
    }
    #expect(notified)
}

@Test("UF21: 「全部重置」 also removes the copy made before the first Rust write")
func rustMemoryResetRemovesTheBackup() throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    f.flags.on = true
    try f.decoder().learn(input: "su3cl3", chosen: "妳好")
    var removed: [URL] = []
    #expect(try UserDictionaryStore.resetAll(at: f.url, remove: { removed.append($0) }, notify: {}))
    #expect(removed.map(\.lastPathComponent) == ["user.json", "user.json.pre-rust.bak"])
}

@Test("UF41: a reset event reads the file again and never writes it; what others wrote after the reset stays")
func rustMemoryResetEventOnlyReloads() throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = true
    let ime = try f.decoder()
    try ime.learn(input: "up ", chosen: "音")
    try FileManager.default.removeItem(at: f.url) // what the sender did
    _ = try UserDictionaryStore.addManualEntry(keys: "ji3", text: "婐", language: .zh, at: f.url, memory: f.provider) { _ in }
    let before = try Data(contentsOf: f.url)
    try ime.applySyncEvent(.init(opcode: .resetAll))
    #expect(try Data(contentsOf: f.url) == before)
    #expect(ime.listPersonalEntries().map(\.text) == ["婐"])
    try FileManager.default.removeItem(at: f.url)
    for opcode in [PersonalMemorySyncOpcode.resetAll, .clearAuto] { try ime.applySyncEvent(.init(opcode: opcode)) }
    #expect(ime.listPersonalEntries().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: f.url.path), "no empty file comes back")
}

@Test("UF41: the four deletes back up the file and write it, also with persist: false")
func rustMemoryDeletesAlwaysWrite() throws {
    let steps: [(inout any PersonalMemoryStore, PersonalEntry) throws -> Void] = [
        { _ = try $0.forget(entryID: $1.id, addTombstone: true, tombstoneID: nil, persist: false) },
        { store, _ in try store.clearAutoEntries(persist: false) },
        { store, _ in try store.resetAll(persist: false) },
    ]
    for step in steps {
        let f = try Fixture(); defer { f.remove() }
        try f.seed()
        let before = try Data(contentsOf: f.url)
        f.flags.on = true
        var store = f.provider.open(url: f.url)
        try step(&store, try #require(store.listEntries().first))
        #expect(UserDictionary(url: f.url).listEntries().isEmpty)
        #expect(try Data(contentsOf: f.backup) == before)
    }
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = true
    var store = f.provider.open(url: f.url)
    let e = try store.addManualEntry(keys: "ji3", contextPrefix: "", text: "婐", language: .zh, newWord: nil, persist: true)
    #expect(try store.forget(entryID: e.id, addTombstone: true, tombstoneID: nil, persist: false))
    #expect(try store.removeTombstone(id: try #require(store.listTombstones().first?.id), persist: false))
    #expect(UserDictionary(url: f.url).listTombstones().isEmpty)
}

@Test("UF41: a late or repeated reset event never removes or changes user.json or its backup", arguments: [false, true])
func rustMemoryLateResetEventLeavesTheFiles(rust: Bool) throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = rust
    try f.seed()
    let ime = try f.decoder()
    #expect(ime.usesRustPersonalMemory == rust)
    let removeFile: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    // Settings: trash the files, post the event, then add a word before the input method sees the event.
    var events: [PersonalMemorySyncEvent] = []
    try UserDictionaryStore.resetAll(at: f.url, remove: removeFile, notify: { events.append(.init(opcode: .resetAll)) })
    #expect(try f.names() == [], "the sender removes the files")
    try UserDictionaryStore.addManualEntry(keys: "wj06", text: "糰", language: .zh, at: f.url, memory: f.provider, notify: { _ in })
    try Data("backup".utf8).write(to: f.backup)
    let before = try [f.url, f.backup].map { try Data(contentsOf: $0) }

    for event in events + events {
        var removed: [String] = []
        try UserDictionaryStore.receive(event, decoder: ime, at: f.url, memory: f.provider,
                                        remove: { removed.append($0.lastPathComponent); try removeFile($0) })
        #expect(removed == [])
        #expect([f.url, f.backup].map { try? Data(contentsOf: $0) } == before)
        #expect(!ime.listPersonalEntries().contains { $0.text == "妳好" }, "the old word is gone from memory")
        if rust { #expect(ime.listPersonalEntries().map(\.text) == ["糰"], "the new word is read from the file") }
    }
}

@Test("UF42: a late or repeated clearAuto event only reads the file again: newer words stay and no backup appears",
      arguments: [false, true])
func rustMemoryLateClearEventKeepsNewWords(rust: Bool) throws {
    let f = try Fixture(); defer { f.remove() }
    f.flags.on = rust
    try f.seed()
    let ime = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: f.url,
                          sharedUserDictionary: true, personalMemory: f.provider)
    #expect(ime.usesRustPersonalMemory == rust)
    #expect(ime.learnedMatch(for: "su3cl3")?.text == "妳好")
    let removeFile: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    var events: [PersonalMemorySyncEvent] = []
    try UserDictionaryStore.clearForSettings(reset: false, confirmed: .init(), onlyOldCopies: false, at: f.url, remove: removeFile,
                                             notify: { events.append(.init(opcode: .clearAuto)) })
    try #require(events.count == 1)
    // Another process learns a word before the input method sees the event, then the event comes twice.
    var other = UserDictionary(url: f.url)
    try other.record(keys: "wj06", text: "糰")
    let before = try Data(contentsOf: f.url)
    for event in events + events {
        try UserDictionaryStore.receive(event, decoder: ime, at: f.url, memory: f.provider, remove: removeFile)
        #expect(try Data(contentsOf: f.url) == before)
        #expect(ime.listPersonalEntries().map(\.text) == ["糰"], "the cleared word is gone, the new one stays")
        #expect(try f.names() == ["user.json"], "no backup comes back")
    }
}

/// One `backUp` on its own thread. `reported` is signalled when it finds the lock held, or when it ends.
private final class BackupRun: @unchecked Sendable {
    private let reported = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
    private var blocked = false
    private var result: Result<Void, Error>?

    init(_ url: URL) {
        Thread.detachNewThread { [self] in
            result = Result {
                try GuardedPersonalMemoryStore.backUp(url) {
                    guard !blocked else { return }
                    blocked = true
                    reported.signal()
                }
            }
            reported.signal()
            ended.signal()
        }
    }

    /// Whether the first thing it reported was the held lock.
    func waitUntilBlocked() throws -> Bool {
        try #require(reported.wait(timeout: .now() + 10) == .success, "the backup never started")
        return blocked
    }

    func finish() throws {
        try #require(ended.wait(timeout: .now() + 10) == .success, "the backup never ended")
        try result?.get()
    }
}

@Test("UF43: a first Rust write during a clear or reset cannot bring the old words back as a new backup",
      arguments: [false, true])
func rustBackupWaitsForTheClear(reset: Bool) throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    var d = UserDictionary(url: f.url)
    _ = try d.addManualEntry(keys: "ji3", text: "婐", language: .zh)
    let old = try Data(contentsOf: f.url)
    try Data("corrupt".utf8).write(to: f.dir.appendingPathComponent("user.json.corrupt-1"))

    // Settings holds the lock and has listed the old copies; now the input method starts its first Rust write.
    let url = f.url
    var backup: BackupRun?
    try UserDictionaryStore.clearForSettings(
        reset: reset, confirmed: UserDictionary.oldCopies(of: url), onlyOldCopies: false, at: url,
        remove: { file in
            if backup == nil {
                let run = BackupRun(url)
                backup = run
                #expect(try run.waitUntilBlocked(), "the backup waits for the lock")
                #expect(!FileManager.default.fileExists(atPath: f.backup.path), "nothing is published while Settings holds the lock")
            }
            try FileManager.default.removeItem(at: file)
        }, notify: {})
    let current = try? Data(contentsOf: url)
    try #require(backup).finish()
    #expect(current != old)
    #expect((try? Data(contentsOf: f.backup)) == current, "a backup holds only what the clear left; none after a reset")
    #expect(try f.names() == (reset ? [] : ["user.json", "user.json.pre-rust.bak"]))
}

@Test("UF43: the backup reads and publishes only while it holds the directory lock, and a lock that stays held stops the write")
func rustBackupNeedsTheLock() throws {
    let f = try Fixture(); defer { f.remove() }
    try f.seed()
    let before = try Data(contentsOf: f.url)
    f.flags.on = true
    let store = try f.decoder()
    let fd = open(f.dir.path, O_RDONLY | O_CLOEXEC)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(throws: PersonalMemoryStoreError.backupFailed(errno: ETIMEDOUT)) { try store.learn(input: "up ", chosen: "音") }
    #expect(f.log.records == 0)
    #expect(try f.names() == ["user.json"])
    #expect(try Data(contentsOf: f.url) == before)
    #expect(flock(fd, LOCK_UN) == 0)
    try store.learn(input: "up ", chosen: "音")
    #expect(try Data(contentsOf: f.backup) == before)
}
