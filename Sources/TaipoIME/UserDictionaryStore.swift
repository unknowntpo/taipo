import Foundation
import TaipoCore

/// Where the learned choices live and how they are managed and synced (Spec 010, Spec 048).
public enum UserDictionaryStore {
    /// Posted (distributed) after a clear so the running input method forgets auto entries in memory.
    public static let cleared = Notification.Name("com.unknowntpo.inputmethod.Taipo.userDictionaryCleared")
    /// Posted (distributed) with ID/opcode-only `userInfo` after personal memory edits (SL12 / SL17).
    public static let synced = Notification.Name("com.unknowntpo.inputmethod.Taipo.personalMemorySynced")
    /// Posted (distributed) with `userInfo: nil` (SL17) after the IME learns a personal memory entry,
    /// so `TaipoSettingsApp` refreshes its live list without carrying any user text.
    public static let updatedNotification = Notification.Name("com.unknowntpo.inputmethod.Taipo.personalMemoryUpdated")

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Taipo/user.json")
    }

    public static func entryCount(at url: URL = defaultURL) -> Int {
        UserDictionaryFile.entryCount(at: url)
    }

    public static func autoEntryCount(at url: URL = defaultURL) -> Int {
        UserDictionaryFile.autoEntryCount(at: url)
    }

    public static func listEntries(at url: URL = defaultURL) -> [PersonalEntry] {
        UserDictionaryFile.listEntries(at: url)
    }

    public static func listTombstones(at url: URL = defaultURL) -> [PersonalTombstone] {
        UserDictionaryFile.listTombstones(at: url)
    }

    /// Spec 010 / Spec 048 OD-3: clears all `.auto` entries while preserving `.manual` entries and tombstones.
    /// When the file has no manual entries or tombstones, moves `user.json` to Trash via `remove` (preserving Spec 010 recoverability).
    /// Returns false when there was no file (or nothing auto to clear); the notification is still sent.
    /// A failed removal/write throws before anything is posted.
    @discardableResult
    public static func clear(at url: URL = defaultURL,
                             remove: (URL) throws -> Void = moveToTrash,
                             notify: () -> Void = postCleared) throws -> Bool {
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists {
            var dict = UserDictionary(url: url)
            if dict.hasPreservedData {
                let hadAuto = dict.autoEntryCount > 0 || dict.words.contains { $0.origin == .auto }
                try dict.clearAutoEntries(persist: true)
                notify()
                return hadAuto
            }
            // Only remove when the file still exists; a corrupt file was already quarantined to `*.corrupt-<ts>` (Spec 048 N4).
            if FileManager.default.fileExists(atPath: url.path) {
                try remove(url)
            }
        }
        notify()
        return exists
    }

    /// Spec 048 OD-3 secondary action: removes the entire `user.json` (including manual entries and tombstones)
    /// to Trash and notifies the running input method to reset all in-memory state.
    @discardableResult
    public static func resetAll(at url: URL = defaultURL,
                                remove: (URL) throws -> Void = moveToTrash,
                                notify: () -> Void = postResetAll) throws -> Bool {
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists { try remove(url) }
        notify()
        return exists
    }

    /// Removes one personal memory entry by ID and optionally records a "never learn" tombstone,
    /// then posts an ID/opcode-only sync event (ZERO user text in notification payload).
    @discardableResult
    public static func forget(entryID: UUID,
                              addTombstone: Bool,
                              at url: URL = defaultURL,
                              notify: (PersonalMemorySyncEvent) -> Void = postSync) throws -> Bool {
        var dict = UserDictionary(url: url)
        let tombstoneID = addTombstone ? UUID() : nil
        let removed = try dict.forget(entryID: entryID, addTombstone: addTombstone, tombstoneID: tombstoneID, persist: true)
        if removed {
            let opcode: PersonalMemorySyncOpcode = addTombstone ? .forgetWithTombstone : .forget
            notify(PersonalMemorySyncEvent(opcode: opcode, entryID: entryID, tombstoneID: tombstoneID))
        }
        return removed
    }

    /// Removes a "never learn" tombstone by ID and posts an ID/opcode-only sync event.
    @discardableResult
    public static func removeTombstone(id: UUID,
                                       at url: URL = defaultURL,
                                       notify: (PersonalMemorySyncEvent) -> Void = postSync) throws -> Bool {
        var dict = UserDictionary(url: url)
        let removed = try dict.removeTombstone(id: id, persist: true)
        if removed {
            notify(PersonalMemorySyncEvent(opcode: .removeTombstone, tombstoneID: id))
        }
        return removed
    }

    /// Adds a manual entry and posts an ID/opcode-only sync event.
    @discardableResult
    public static func addManualEntry(keys: String,
                                      contextPrefix: String = "",
                                      text: String,
                                      language: Language,
                                      at url: URL = defaultURL,
                                      notify: (PersonalMemorySyncEvent) -> Void = postSync) throws -> PersonalEntry {
        var dict = UserDictionary(url: url)
        let entry = try dict.addManualEntry(keys: keys, contextPrefix: contextPrefix, text: text, language: language, persist: true)
        notify(PersonalMemorySyncEvent(opcode: .addManual, entryID: entry.id))
        return entry
    }

    public static func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public static func postCleared() {
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(
            cleared,
            object: nil,
            userInfo: PersonalMemorySyncEvent(opcode: .clearAuto).userInfo,
            deliverImmediately: true
        )
        #endif
    }

    public static func postResetAll() {
        postSync(PersonalMemorySyncEvent(opcode: .resetAll))
    }

    public static func postSync(_ event: PersonalMemorySyncEvent) {
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(
            synced,
            object: nil,
            userInfo: event.userInfo,
            deliverImmediately: true
        )
        #endif
    }

    /// Posts `updatedNotification` with `userInfo: nil` (SL17: zero user text, keys, or context).
    public static func postUpdated(
        notify: (Notification.Name, [AnyHashable: Any]?) -> Void = { name, userInfo in
            #if os(macOS)
            DistributedNotificationCenter.default().postNotificationName(
                name,
                object: nil,
                userInfo: userInfo,
                deliverImmediately: true
            )
            #else
            _ = (name, userInfo)
            #endif
        }
    ) {
        notify(updatedNotification, nil)
    }
}
