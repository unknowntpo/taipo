import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What `Decoder` and `UserDictionaryStore` need from personal memory (Spec 048). `UserDictionary` is the
/// shipping implementation; Spec 062 Behavior 8 adds an opt-in one backed by the Rust core.
public protocol PersonalMemoryStore {
    /// False when the file could not be opened: the store looks empty, but the file may hold data.
    var isAvailable: Bool { get }
    /// Problems worth one log line. Never user text, keys or context (Spec 048 SL11, SL17).
    var diagnostics: [String] { get }
    var words: [UserDictionary.Word] { get }
    var hasEntries: Bool { get }
    var hasPreservedData: Bool { get }
    var autoEntryCount: Int { get }

    func bestMatch(keys: String, precedingText: String) -> PersonalEntry?
    func listEntries() -> [PersonalEntry]
    func listTombstones() -> [PersonalTombstone]

    mutating func record(keys: String, text: String, precedingText: String, language: Language?,
                         newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalMemoryRecordResult
    mutating func addManualEntry(keys: String, contextPrefix: String, text: String, language: Language,
                                 newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalEntry
    mutating func forget(entryID: UUID, addTombstone: Bool, tombstoneID: UUID?, persist: Bool) throws -> Bool
    mutating func removeTombstone(id: UUID, persist: Bool) throws -> Bool
    mutating func clearAutoEntries(persist: Bool) throws
    mutating func resetAll(persist: Bool) throws
    mutating func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool) throws
}

extension UserDictionary: PersonalMemoryStore {
    /// `UserDictionary` moves an unreadable file aside and starts empty, so it is always usable.
    public var isAvailable: Bool { true }
}

/// Swift 6.2 concurrency-safe generation counter: held via `static let` with internal lock, zero mutable `static var`.
public final class PersonalMemoryGenerationCounter: @unchecked Sendable {
    public static let shared = PersonalMemoryGenerationCounter()
    private let lock = NSLock()
    private var next: UInt64 = 1
    private init() {}

    public func allocate() -> UInt64 {
        lock.withLock {
            defer { next &+= 1 }
            return next
        }
    }
}

/// Pure-value clock reading passed across the boundary so non-`@Sendable` `now()` stays on the owner sequence.
public enum PersonalMemoryClockReading: Sendable, Equatable {
    case finite(TimeInterval)
    case invalid
}

/// Reader revocation observation token: no public `init` (prevents forged/reused generations) and no public `revoke()`.
public final class PersonalMemoryReadToken: @unchecked Sendable {
    private let lock = NSLock()
    public let generation: UInt64
    private var _revoked = false
    private var onRevoke: [@Sendable () -> Void] = []

    internal init(generation: UInt64) {
        self.generation = generation
    }

    public var isRevoked: Bool {
        lock.withLock { _revoked }
    }

    public func observeRevocation(_ hook: @escaping @Sendable () -> Void) {
        let already: Bool = lock.withLock {
            if _revoked { return true }
            onRevoke.append(hook)
            return false
        }
        if already { hook() }
    }

    internal func revoke() {
        let hooks: [@Sendable () -> Void] = lock.withLock {
            guard !_revoked else { return [] }
            _revoked = true
            let h = onRevoke
            onRevoke.removeAll()
            return h
        }
        hooks.forEach { $0() }
    }
}

/// Owner-only revocation authority held by `GuardedPersonalMemoryStore`; `deinit` revokes automatically.
internal final class PersonalMemoryReadAuthority: @unchecked Sendable {
    let token: PersonalMemoryReadToken

    init() {
        token = PersonalMemoryReadToken(generation: PersonalMemoryGenerationCounter.shared.allocate())
    }

    func revoke() {
        token.revoke()
    }

    deinit {
        token.revoke()
    }
}

/// Read-only binding handle shared with `CompositionCore`: exposes only revocation token and clock sync, never writes.
public protocol PersonalMemoryReadHandle: AnyObject, Sendable {
    var token: PersonalMemoryReadToken { get }
    func applyClock(_ reading: PersonalMemoryClockReading) throws
}

/// A store that merges with other handles on disk, so re-reading the file is how it follows another process.
public protocol ReloadablePersonalMemoryStore: PersonalMemoryStore {
    /// The file on disk was unreadable or newer; writes fail until `reload` succeeds.
    var isWriteBlocked: Bool { get }
    mutating func reload() throws
    func bindReadHandle(token: PersonalMemoryReadToken) -> (any PersonalMemoryReadHandle)?
}

public extension ReloadablePersonalMemoryStore {
    func bindReadHandle(token: PersonalMemoryReadToken) -> (any PersonalMemoryReadHandle)? { nil }
}

public enum PersonalMemoryStoreError: Error, Equatable, CustomStringConvertible {
    /// Secure Input (macOS) or a secure text field (iOS) is active: nothing is recorded.
    case secureInput
    /// The store could not open its file. The file was not changed.
    case unavailable
    /// `user.json.pre-rust.bak` could not be written, so `user.json` was not written either.
    case backupFailed(errno: Int32)

    public var description: String {
        switch self {
        case .secureInput: return "personal memory: secure input is active"
        case .unavailable: return "personal memory: the store is unavailable"
        case let .backupFailed(code): return "personal memory: backup failed (errno \(code))"
        }
    }
}

/// Chooses the store for one `user.json`. `.swift` (the default everywhere) always gives `UserDictionary`.
public struct PersonalMemoryProvider {
    /// Read before every write, so two processes that share the switch never write with different stores.
    public let isRustEnabled: () -> Bool
    let openRust: (URL, @escaping () -> Date) -> any PersonalMemoryStore
    private let openRustGuarded: ((URL, @escaping () -> Date) -> GuardedPersonalMemoryStore)?
    internal let rawOpener: ((URL, @escaping () -> Date) throws -> any ReloadablePersonalMemoryStore)?
    internal let isSecureInput: (() -> Bool)?

    public static var swift: PersonalMemoryProvider {
        PersonalMemoryProvider(
            isRustEnabled: { false },
            openRust: { UserDictionary(url: $0, now: $1) },
            openRustGuarded: nil,
            rawOpener: nil,
            isSecureInput: nil
        )
    }

    private init(
        isRustEnabled: @escaping () -> Bool,
        openRust: @escaping (URL, @escaping () -> Date) -> any PersonalMemoryStore,
        openRustGuarded: ((URL, @escaping () -> Date) -> GuardedPersonalMemoryStore)?,
        rawOpener: ((URL, @escaping () -> Date) throws -> any ReloadablePersonalMemoryStore)?,
        isSecureInput: (() -> Bool)?
    ) {
        self.isRustEnabled = isRustEnabled
        self.openRust = openRust
        self.openRustGuarded = openRustGuarded
        self.rawOpener = rawOpener
        self.isSecureInput = isSecureInput
    }

    /// `open` opens the Rust store; every handle it returns is wrapped in `GuardedPersonalMemoryStore`.
    public init(
        isRustEnabled: @escaping () -> Bool,
        isSecureInput: @escaping () -> Bool,
        open: @escaping (URL, @escaping () -> Date) throws -> any ReloadablePersonalMemoryStore
    ) {
        self.isRustEnabled = isRustEnabled
        self.isSecureInput = isSecureInput
        self.rawOpener = open
        self.openRust = { url, now in
            GuardedPersonalMemoryStore(url: url, isSecureInput: isSecureInput, now: now) {
                try open(url, now)
            }
        }
        self.openRustGuarded = { url, now in
            GuardedPersonalMemoryStore(url: url, isSecureInput: isSecureInput, now: now) {
                guard isRustEnabled() else { throw PersonalMemoryStoreError.unavailable }
                return try open(url, now)
            }
        }
    }

    public func open(url: URL, now: @escaping () -> Date = Date.init) -> any PersonalMemoryStore {
        isRustEnabled() ? openRust(url, now) : UserDictionary(url: url, now: now)
    }

    /// Typed owner entry point: returns a `GuardedPersonalMemoryStore` directly (zero downcast) when Rust memory
    /// is enabled and configured; returns `nil` for `.swift` or when `isRustEnabled()` is false. Every subsequent
    /// open/retry/`reopen()` re-checks `isRustEnabled()`.
    public func openGuarded(url: URL, now: @escaping () -> Date = Date.init) -> GuardedPersonalMemoryStore? {
        guard isRustEnabled(), let openRustGuarded else { return nil }
        return openRustGuarded(url, now)
    }
}

/// Safety rules around the Rust store (Spec 062 Behavior 8, Spec 079). Pure Swift, so root `swift test` covers it
/// with a fake store:
/// - `record` throws while Secure Input is active and never reaches the store;
/// - before the first write to an existing `user.json`, a copy goes to `user.json.pre-rust.bak` (0600);
/// - a file the store cannot open is left alone: lookups find nothing, writes throw, and the next write or sync
///   event tries to open it again.
public final class GuardedPersonalMemoryStore: PersonalMemoryStore {
    private var url: URL
    private var isSecureInput: () -> Bool
    private let clock: () -> Date
    private var openStore: () throws -> any ReloadablePersonalMemoryStore
    private var store: (any ReloadablePersonalMemoryStore)?
    private var openFailure: String?
    private var isClosed: Bool = false
    private var isTransitioning: Bool = false
    private var isBusy: Bool = false
    private var lifecycleEpoch: UInt64 = 0
    private var authority: PersonalMemoryReadAuthority?
    private var cachedHandle: (any PersonalMemoryReadHandle)?

    public init(
        url: URL,
        isSecureInput: @escaping () -> Bool,
        now: @escaping () -> Date = Date.init,
        open: @escaping () throws -> any ReloadablePersonalMemoryStore
    ) {
        self.url = url
        self.isSecureInput = isSecureInput
        self.clock = now
        self.openStore = open
        isBusy = true
        defer { isBusy = false }
        _ = try? openedInternal()
    }

    deinit {
        authority?.revoke()
    }

    public var isAvailable: Bool {
        guard !isTransitioning && !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        return store != nil
    }

    public var diagnostics: [String] {
        guard !isTransitioning && !isBusy else { return openFailure.map { [$0] } ?? [] }
        isBusy = true
        defer { isBusy = false }
        return (openFailure.map { [$0] } ?? []) + (store?.diagnostics ?? [])
    }

    public var words: [UserDictionary.Word] {
        guard !isTransitioning && !isBusy else { return [] }
        isBusy = true
        defer { isBusy = false }
        return store?.words ?? []
    }

    public var hasEntries: Bool {
        guard !isTransitioning && !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        return hasEntriesInternal()
    }

    public var hasPreservedData: Bool {
        guard !isTransitioning && !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        return hasPreservedDataInternal()
    }

    public var autoEntryCount: Int {
        guard !isTransitioning && !isBusy else { return 0 }
        isBusy = true
        defer { isBusy = false }
        return store?.autoEntryCount ?? 0
    }

    public func bestMatch(keys: String, precedingText: String) -> PersonalEntry? {
        guard !isTransitioning && !isBusy else { return nil }
        isBusy = true
        defer { isBusy = false }
        guard let s = store else { return nil }
        return s.bestMatch(keys: keys, precedingText: precedingText)
    }

    public func listEntries() -> [PersonalEntry] {
        guard !isTransitioning && !isBusy else { return [] }
        isBusy = true
        defer { isBusy = false }
        guard let s = store else { return [] }
        return s.listEntries()
    }

    public func listTombstones() -> [PersonalTombstone] {
        guard !isTransitioning && !isBusy else { return [] }
        isBusy = true
        defer { isBusy = false }
        guard let s = store else { return [] }
        return s.listTombstones()
    }

    public func record(keys: String, text: String, precedingText: String, language: Language?,
                       newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalMemoryRecordResult {
        guard !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        // Evaluate `isSecureInput()` under `isBusy == true` so reentrant calls cannot open or mutate the store,
        // while preserving A's secure-input error precedence during revocation callbacks and after `close()`.
        if isSecureInput() { throw PersonalMemoryStoreError.secureInput }
        guard !isTransitioning && !isClosed else { throw PersonalMemoryStoreError.unavailable }
        return try writeInternal(persist) {
            try $0.record(keys: keys, text: text, precedingText: precedingText, language: language, newWord: newWord, persist: persist)
        }
    }

    public func addManualEntry(keys: String, contextPrefix: String, text: String, language: Language,
                               newWord: UserDictionary.Word?, persist: Bool) throws -> PersonalEntry {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        return try writeInternal(persist) {
            try $0.addManualEntry(keys: keys, contextPrefix: contextPrefix, text: text, language: language, newWord: newWord, persist: persist)
        }
    }

    // The Rust store writes every delete at once, under the directory lock. `persist: false` does not hold it back, so
    // each of these four needs the backup first. To follow a change another process made, reload instead.

    public func forget(entryID: UUID, addTombstone: Bool, tombstoneID: UUID?, persist: Bool) throws -> Bool {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        return try writeInternal(true) {
            try $0.forget(entryID: entryID, addTombstone: addTombstone, tombstoneID: tombstoneID, persist: true)
        }
    }

    public func removeTombstone(id: UUID, persist: Bool) throws -> Bool {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        return try writeInternal(true) { try $0.removeTombstone(id: id, persist: true) }
    }

    public func clearAutoEntries(persist: Bool) throws {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        try clearAutoEntriesInternal()
    }

    public func resetAll(persist: Bool) throws {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        try resetAllInternal()
    }

    /// The sender already changed the file under the directory lock, so the file is the truth: read it again.
    /// It never writes, also for `clearAuto` and `resetAll`: a late or repeated event would delete what was learned
    /// since, and the write would first bring back a backup. The reload drops what this process had only in memory.
    public func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool) throws {
        guard !isTransitioning && !isBusy && !isClosed else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        if store == nil { _ = try openedInternal() } else { try reloadInternal() }
    }

    public func currentReadHandle() -> (any PersonalMemoryReadHandle)? {
        guard !isTransitioning && !isBusy && !isClosed else { return nil }
        isBusy = true
        defer { isBusy = false }
        if store == nil { _ = try? openedInternal() }
        return cachedHandle
    }

    public func matchesCurrentToken(_ token: PersonalMemoryReadToken) -> Bool {
        guard !isTransitioning && !isBusy && !isClosed else { return false }
        return authority?.token === token && !token.isRevoked
    }

    public func readClock() -> PersonalMemoryClockReading {
        guard !isTransitioning && !isBusy else { return .invalid }
        isBusy = true
        defer { isBusy = false }
        let t = clock().timeIntervalSince1970
        return t.isFinite ? .finite(t) : .invalid
    }

    public func reopen() throws {
        guard !isTransitioning && !isBusy else { throw PersonalMemoryStoreError.unavailable }
        isBusy = true
        defer { isBusy = false }
        isClosed = false
        _ = try openedInternal()
    }

    public func close() {
        guard !isTransitioning && !isBusy else { return }
        lifecycleEpoch &+= 1
        isBusy = true
        defer { isBusy = false }
        let oldAuth = authority
        isClosed = true
        authority = nil
        cachedHandle = nil
        store = nil
        openFailure = nil
        do {
            isTransitioning = true
            isBusy = false
            defer {
                isBusy = true
                isTransitioning = false
            }
            oldAuth?.revoke()
        }
    }

    /// Sole public replacement entry point: never overwrites `isSecureInput` before revocation callbacks finish.
    public func replaceStore(url newURL: URL, using provider: PersonalMemoryProvider) throws {
        let clk = self.clock
        let opener: () throws -> any ReloadablePersonalMemoryStore
        if let raw = provider.rawOpener {
            let enabled = provider.isRustEnabled
            opener = {
                guard enabled() else { throw PersonalMemoryStoreError.unavailable }
                return try raw(newURL, clk)
            }
        } else {
            opener = { throw PersonalMemoryStoreError.unavailable }
        }
        try replaceStore(url: newURL, isSecureInput: provider.isSecureInput, open: opener)
    }

    internal func replaceStore(
        url newURL: URL,
        isSecureInput newIsSecureInput: (() -> Bool)? = nil,
        open newOpen: @escaping () throws -> any ReloadablePersonalMemoryStore
    ) throws {
        guard !isTransitioning && !isBusy else {
            throw PersonalMemoryStoreError.unavailable
        }
        lifecycleEpoch &+= 1
        isBusy = true
        defer { isBusy = false }
        let oldAuth = authority
        authority = nil
        cachedHandle = nil
        store = nil
        openFailure = nil
        do {
            isTransitioning = true
            isBusy = false
            defer {
                isBusy = true
                isTransitioning = false
            }
            oldAuth?.revoke()
        }
        url = newURL
        if let newIsSecureInput { isSecureInput = newIsSecureInput }
        openStore = newOpen
        isClosed = false
        _ = try openedInternal()
    }

    private func openedInternal() throws -> any ReloadablePersonalMemoryStore {
        guard !isClosed && !isTransitioning else { throw PersonalMemoryStoreError.unavailable }
        if let store { return store }
        let epoch = lifecycleEpoch
        do {
            let s = try openStore()
            guard epoch == lifecycleEpoch && !isClosed else { throw PersonalMemoryStoreError.unavailable }
            (store, openFailure) = (s, nil)
            let auth = PersonalMemoryReadAuthority()
            authority = auth
            cachedHandle = s.bindReadHandle(token: auth.token)
            return s
        } catch {
            if epoch == lifecycleEpoch && !isClosed {
                openFailure = "rust personal memory unavailable: \(error)"
            }
            throw PersonalMemoryStoreError.unavailable
        }
    }

    private func reloadInternal() throws {
        guard var s = self.store else { throw PersonalMemoryStoreError.unavailable }
        self.store = nil
        let epoch = lifecycleEpoch
        defer { if epoch == self.lifecycleEpoch && !self.isClosed { self.store = s } }
        try s.reload()
    }

    private func writeInternal<T>(_ persist: Bool, _ body: (inout any ReloadablePersonalMemoryStore) throws -> T) throws -> T {
        var s = try openedInternal()
        self.store = nil
        let epoch = lifecycleEpoch
        defer { if epoch == self.lifecycleEpoch && !self.isClosed { self.store = s } }
        if persist {
            try Self.backUp(url)
            // The unreadable file may have been replaced since; a reload that still fails throws the reason.
            if s.isWriteBlocked { try s.reload() }
        }
        return try body(&s)
    }

    private func hasEntriesInternal() -> Bool { store?.hasEntries ?? false }
    private func hasPreservedDataInternal() -> Bool { store?.hasPreservedData ?? false }
    private func clearAutoEntriesInternal() throws { try writeInternal(true) { try $0.clearAutoEntries(persist: true) } }
    private func resetAllInternal() throws { try writeInternal(true) { try $0.resetAll(persist: true) } }

    public static func backupURL(for url: URL) -> URL { url.appendingPathExtension("pre-rust.bak") }

    /// Whether the backup is there. Anything at that path but a regular file with mode 0600 (a folder, a link, other
    /// permissions) is not a backup and throws, so the write that needs it stops.
    private static func hasBackup(at target: URL) throws -> Bool {
        var info = stat()
        guard lstat(target.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw PersonalMemoryStoreError.backupFailed(errno: errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600 else {
            throw PersonalMemoryStoreError.backupFailed(errno: EEXIST)
        }
        return true
    }

    /// Copies `url` to `backupURL(for:)` once: never when there is no file yet or a backup exists. Reads and publishes
    /// under the directory lock, so a clear in Settings cannot finish in between and get the old words back.
    static func backUp(_ url: URL, onBusy: () -> Void = {}) throws {
        guard try !hasBackup(at: backupURL(for: url)), FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            // As long as the Rust store waits for the same lock (`LOCK_TIMEOUT`).
            try UserDictionary.withDiskLock(at: url, timeout: .seconds(2), onBusy: onBusy) { try backUpLocked(url) }
        } catch let error as POSIXError {
            throw PersonalMemoryStoreError.backupFailed(errno: error.code.rawValue)
        }
    }

    /// `backUp` for a caller that already holds the directory lock.
    static func backUpLocked(_ url: URL) throws {
        let target = backupURL(for: url)
        guard try !hasBackup(at: target), FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url) else { throw PersonalMemoryStoreError.backupFailed(errno: errno) }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString)")
        let fd = Darwin.open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PersonalMemoryStoreError.backupFailed(errno: errno) }
        defer { unlink(temp.path) } // gone already after a successful rename
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw PersonalMemoryStoreError.backupFailed(errno: errno)
        }
        // RENAME_EXCL: another process that made the backup first wins; its copy is the older one.
        if renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST, try hasBackup(at: target) else { throw PersonalMemoryStoreError.backupFailed(errno: code) }
        }
    }
}
