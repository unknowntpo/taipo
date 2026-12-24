#if canImport(taipo_core_ffiFFI)
import Foundation
import TaipoCore

/// Maps `TaipoUserDict` to `PersonalMemoryStore` (Spec 062 Behavior 8). It holds no rules of its own: backup,
/// Secure Input and failure handling are in `GuardedPersonalMemoryStore`.
final class RustPersonalMemoryStore: ReloadablePersonalMemoryStore {
    private let dict: TaipoUserDict
    private let now: () -> Date

    init(url: URL, now: @escaping () -> Date) throws {
        self.now = now
        dict = try TaipoUserDict.openWithClock(path: url.path, now: now().timeIntervalSince1970)
    }

    internal func _debugDict() -> TaipoUserDict? { dict }

    func bindReadHandle(token: PersonalMemoryReadToken) -> (any PersonalMemoryReadHandle)? {
        let sharedDict = dict
        let ctors = RustDictCoreConstructors(
            makeBundled: { settings, applier in
                TaipoCompositionCore(settings: settings, memory: sharedDict, applier: applier)
            },
            makeWithTsv: { settings, zhTsv, applier in
                try TaipoCompositionCore.newWithTsv(
                    settings: settings,
                    zhTsv: zhTsv,
                    memory: sharedDict,
                    applier: applier
                )
            }
        )
        RustReadBindingRegistry.shared.register(ctors, for: token)
        return RustPersonalMemoryReadHandle(dict: sharedDict, token: token)
    }

    /// The store follows the caller's clock. A clock that is not finite is rejected by Rust and throws.
    private func timed() throws -> TaipoUserDict {
        try dict.setNow(now: now().timeIntervalSince1970)
        return dict
    }

    var isAvailable: Bool { true }
    var diagnostics: [String] { [] }
    var isWriteBlocked: Bool { dict.isWriteBlocked() }
    var hasEntries: Bool { dict.entryCount() > 0 }
    var autoEntryCount: Int { Int(clamping: dict.autoEntryCount()) }
    var words: [UserDictionary.Word] { dict.listWords().map(UserDictionary.Word.init) }
    var hasPreservedData: Bool {
        dict.entryCount() > dict.autoEntryCount()
            || dict.listWords().contains { $0.origin == .manual }
            || !dict.listTombstones().isEmpty
    }

    func reload() throws { try timed().reload() }

    func bestMatch(keys: String, precedingText: String) -> PersonalEntry? {
        (try? timed())?.bestMatch(keys: keys, precedingText: precedingText).flatMap(PersonalEntry.init)
    }

    func listEntries() -> [PersonalEntry] { dict.listEntries().compactMap(PersonalEntry.init) }
    func listTombstones() -> [PersonalTombstone] { dict.listTombstones().compactMap(PersonalTombstone.init) }

    /// `language` is not passed: Rust infers it with the rule `Decoder` uses (all ASCII = English).
    func record(keys: String, text: String, precedingText: String, language: Language?,
                newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalMemoryRecordResult {
        switch try timed().record(keys: keys, text: text, precedingText: precedingText, persist: persist,
                                  newWord: newWord.map(MemoryWord.init)) {
        case .blockedByTombstone: return .blockedByTombstone
        case let .recorded(id):
            guard let id = UUID(uuidString: id) else { throw PersonalMemoryStoreError.unavailable }
            return .recorded(id)
        }
    }

    func addManualEntry(keys: String, contextPrefix: String, text: String, language: Language,
                        newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalEntry {
        let e = try timed().addManualEntry(keys: keys, contextPrefix: contextPrefix, text: text,
                                           language: MemoryLanguage(language), persist: persist,
                                           newWord: newWord.map(MemoryWord.init))
        guard let entry = PersonalEntry(e) else { throw PersonalMemoryStoreError.unavailable }
        return entry
    }

    // The deletes always write: Rust has no version that stays in memory, so `persist` has no effect here.

    func forget(entryID: UUID, addTombstone: Bool, tombstoneID: UUID?, persist: Bool) throws -> Bool {
        try timed().forget(entryId: entryID.uuidString, addTombstone: addTombstone, tombstoneId: tombstoneID?.uuidString)
    }

    func removeTombstone(id: UUID, persist: Bool) throws -> Bool {
        try timed().removeTombstone(tombstoneId: id.uuidString)
    }

    func clearAutoEntries(persist: Bool) throws { try timed().clearAutoEntries() }
    func resetAll(persist: Bool) throws { try timed().resetAll() }

    /// Not reached through `GuardedPersonalMemoryStore`, which reloads and applies the rest itself.
    func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool) throws { try reload() }
}

private extension MemoryLanguage {
    init(_ l: Language) { self = l == .zh ? .zh : .en }
}

private extension Language {
    init(_ l: MemoryLanguage) { self = l == .zh ? .zh : .en }
}

private extension PersonalEntryOrigin {
    init(_ o: MemoryOrigin) { self = o == .manual ? .manual : .auto }
}

private extension MemoryWord {
    init(_ w: UserDictionary.Word) {
        self.init(text: w.text, language: MemoryLanguage(w.language), keys: w.keys,
                  origin: w.origin == .manual ? .manual : .auto, lastUsedAt: w.lastUsedAt?.timeIntervalSince1970)
    }
}

private extension UserDictionary.Word {
    init(_ w: MemoryWord) {
        self.init(text: w.text, language: Language(w.language), keys: w.keys, origin: PersonalEntryOrigin(w.origin),
                  lastUsedAt: w.lastUsedAt.map(Date.init(timeIntervalSince1970:)))
    }
}

private extension PersonalEntry {
    /// `nil` only for an id that is not a UUID, which Rust already rejects when it reads the file.
    init?(_ e: MemoryEntry) {
        guard let id = UUID(uuidString: e.id) else { return nil }
        self.init(id: id, keys: e.keys, contextPrefix: e.contextPrefix, text: e.text, language: Language(e.language),
                  origin: PersonalEntryOrigin(e.origin), count: Int(clamping: e.count),
                  createdAt: Date(timeIntervalSince1970: e.createdAt), lastUsedAt: Date(timeIntervalSince1970: e.lastUsedAt),
                  distinctDays: Int(clamping: e.distinctDays), lastUsedDay: Int(clamping: e.lastUsedDay))
    }
}

private extension PersonalTombstone {
    init?(_ t: MemoryTombstone) {
        guard let id = UUID(uuidString: t.id) else { return nil }
        self.init(id: id, keys: t.keys, text: t.text, createdAt: Date(timeIntervalSince1970: t.createdAt))
    }
}
#endif
