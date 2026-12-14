#if os(macOS)
import Darwin
import Foundation

/// Spec 050 Behavior 3: `CFBundleShortVersionString` + `CFBundleVersion` of an app bundle.
public struct IMEBundleVersion: Equatable, Sendable, CustomStringConvertible {
    public var short: String
    public var build: String

    public init(short: String, build: String) {
        self.short = short
        self.build = build
    }

    /// nil when the bundle has no readable Info.plist.
    public static func read(bundle: URL) -> IMEBundleVersion? {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return IMEBundleVersion(short: dict["CFBundleShortVersionString"] as? String ?? "?",
                                build: dict["CFBundleVersion"] as? String ?? "?")
    }

    public var description: String { "\(short) (\(build))" }

    /// Spec 050 Behavior 3: semantic order of `short`, then numeric order of `build`.
    public func isNewer(than other: IMEBundleVersion) -> Bool {
        if ReleaseUpdateCheck.isNewer(short, than: other.short) { return true }
        if ReleaseUpdateCheck.isNewer(other.short, than: short) { return false }
        return build.compare(other.build, options: .numeric) == .orderedDescending
    }
}

/// Spec 050 Behavior 3: what the Settings app can do with the input method it carries.
public enum IMEInstallState: Equatable, Sendable {
    /// Dev build (`scripts/install-ime.sh`): the Settings app carries no `TaipoIME.app`.
    case noEmbeddedBundle
    case notInstalled
    case updateAvailable(installed: IMEBundleVersion, bundled: IMEBundleVersion)
    case upToDate(version: IMEBundleVersion)
}

public enum IMEInstallError: Error, Equatable {
    case noEmbeddedBundle
    case copyFailed(String)
    case registerFailed(Int32)
}

/// Spec 050 Behavior 3–4: installs the `TaipoIME.app` carried in the Settings app as
/// `~/Library/Input Methods/Taipo.app`. Everything that touches the running system (ending the
/// input method process, registering with Text Input Sources) is injected, so tests use temporary
/// folders only.
public struct IMEBundleInstaller: Sendable {
    public static let inputSourceID = "com.unknowntpo.inputmethod.Taipo"
    public static let embeddedName = "TaipoIME.app"

    public var embeddedBundle: URL?
    public var installedBundle: URL

    public init(embeddedBundle: URL?, installedBundle: URL) {
        self.embeddedBundle = embeddedBundle
        self.installedBundle = installedBundle
    }

    /// `<resources>/TaipoIME.app` when it exists.
    public static func embeddedBundle(resourceURL: URL?) -> URL? {
        guard let url = resourceURL?.appendingPathComponent(embeddedName, isDirectory: true),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path)
        else { return nil }
        return url
    }

    /// `~/Library/Input Methods/Taipo.app`.
    public static func installedBundle(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Input Methods", isDirectory: true)
            .appendingPathComponent("Taipo.app", isDirectory: true)
    }

    public func state() -> IMEInstallState {
        guard let embeddedBundle, let bundled = IMEBundleVersion.read(bundle: embeddedBundle) else {
            return .noEmbeddedBundle
        }
        guard let installed = IMEBundleVersion.read(bundle: installedBundle) else { return .notInstalled }
        return installed == bundled ? .upToDate(version: bundled) : .updateAvailable(installed: installed, bundled: bundled)
    }

    /// Copies the embedded bundle into a hidden staging folder next to the destination, then ends
    /// the running input method, swaps the staged copy in and registers it. A failed copy leaves
    /// the installed bundle untouched; the staging folder is always removed.
    public func install(
        terminateRunning: () -> Void,
        register: (URL) -> Int32
    ) throws {
        guard let embeddedBundle else { throw IMEInstallError.noEmbeddedBundle }
        let fm = FileManager.default
        let parent = installedBundle.deletingLastPathComponent()
        // Hidden and not named *.app at the top level, so the system does not list it as an input method.
        let staging = parent.appendingPathComponent(".taipo-staging-\(UUID().uuidString)", isDirectory: true)
        let staged = staging.appendingPathComponent(installedBundle.lastPathComponent, isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try fm.copyItem(at: embeddedBundle, to: staged)
            Self.removeQuarantine(under: staged)
        } catch {
            throw IMEInstallError.copyFailed(error.localizedDescription)
        }
        terminateRunning()
        do {
            if fm.fileExists(atPath: installedBundle.path) {
                _ = try fm.replaceItemAt(installedBundle, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: installedBundle)
            }
        } catch {
            throw IMEInstallError.copyFailed(error.localizedDescription)
        }
        let status = register(installedBundle)
        guard status == 0 else { throw IMEInstallError.registerFailed(status) }
    }

    /// The copy came out of a downloaded (quarantined) app. The input method is launched by the
    /// system with no window to answer a Gatekeeper prompt, so the flag is dropped on our own,
    /// already notarized, copy.
    static func removeQuarantine(under root: URL) {
        let name = "com.apple.quarantine"
        removexattr(root.path, name, XATTR_NOFOLLOW)
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return }
        for case let relative as String in walker {
            removexattr(root.appendingPathComponent(relative).path, name, XATTR_NOFOLLOW)
        }
    }
}

/// Spec 050 Behavior 15: on launch the Settings app silently updates an installed, older input
/// method to the one it carries, at most once per launch. It never installs on a machine without
/// Taipo (`notInstalled` keeps the explicit button), never replaces a newer input method
/// (anti-downgrade), and a failure leaves the "更新 Taipo 輸入法" button for a manual retry.
public struct IMEAutoSync: Sendable {
    public private(set) var attempted = false

    public init() {}

    /// The (installed, bundled) pair to install now, or nil. Returns non-nil at most once.
    public mutating func next(for state: IMEInstallState) -> (installed: IMEBundleVersion, bundled: IMEBundleVersion)? {
        guard !attempted, case let .updateAvailable(installed, bundled) = state,
              bundled.isNewer(than: installed) else { return nil }
        attempted = true
        return (installed, bundled)
    }

    /// The status line after an automatic install finished with `result`.
    public static func message(installed: IMEBundleVersion, bundled: IMEBundleVersion, result: Result<Void, Error>) -> String {
        switch result {
        case .success: successMessage(installed: installed, bundled: bundled)
        case let .failure(error): failureMessage(error)
        }
    }

    public static func successMessage(installed: IMEBundleVersion, bundled: IMEBundleVersion) -> String {
        "已自動將輸入法更新至 \(bundled.short)（原 \(installed.short)）"
    }

    public static func failureMessage(_ error: Error) -> String {
        "自動更新輸入法失敗：\(error)。請按「更新 Taipo 輸入法」再試一次。"
    }
}

/// Spec 050 Behavior 5: the "檢查更新" button. It reads the release list, not `/releases/latest`,
/// because `/releases/latest` skips pre-releases such as `v0.1.0-beta`. Drafts are ignored; the
/// highest version in the list is offered only when it is newer than the running app, so an old
/// release never offers a downgrade. 404 (no releases yet) and an empty list mean up to date.
public enum ReleaseUpdateCheck: Equatable, Sendable {
    case upToDate
    case available(version: String, url: URL)
    case failed(String)

    public static let releasesURL = URL(string: "https://api.github.com/repos/unknowntpo/taipo/releases?per_page=10")!
    static let releasesPage = URL(string: "https://github.com/unknowntpo/taipo/releases")!

    public static func evaluate(status: Int, body: Data, current: String) -> ReleaseUpdateCheck {
        if status == 404 { return .upToDate }
        guard (200..<300).contains(status) else { return .failed("HTTP \(status)") }
        guard let list = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]]
        else { return .failed("無法解析版本資訊") }
        var best: (version: String, url: URL)?
        for release in list where release["draft"] as? Bool != true {
            guard let tag = release["tag_name"] as? String else { continue }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            if let best, !isNewer(version, than: best.version) { continue }
            let page = (release["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
            best = (version, page)
        }
        guard let best, isNewer(best.version, than: current) else { return .upToDate }
        return .available(version: best.version, url: best.url)
    }

    /// Semantic version order: numeric core first; for an equal core, a release is newer than a
    /// pre-release (`0.1.0` > `0.1.0-beta`); pre-release labels compare as text.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        func split(_ v: String) -> ([Int], String?) {
            let parts = v.split(separator: "-", maxSplits: 1).map(String.init)
            let core = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (core, parts.count > 1 ? parts[1] : nil)
        }
        let (ca, pa) = split(a), (cb, pb) = split(b)
        for i in 0..<max(ca.count, cb.count) {
            let x = i < ca.count ? ca[i] : 0, y = i < cb.count ? cb[i] : 0
            if x != y { return x > y }
        }
        switch (pa, pb) {
        case (nil, nil): return false
        case (nil, _?): return true
        case (_?, nil): return false
        case let (x?, y?): return x.compare(y, options: .numeric) == .orderedDescending
        }
    }
}
#endif
