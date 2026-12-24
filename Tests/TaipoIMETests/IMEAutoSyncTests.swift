import CryptoKit
import Foundation
import Testing
@testable import TaipoIME
#if os(macOS)
@testable import TaipoSettingsApp
#endif

/// Spec 050 Behavior 14–15: the launch-time automatic input method install / update and the Sparkle wiring.
/// Temporary folders only; the running input method and Text Input Sources are never touched.
@Suite struct IMEAutoSyncTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func makeBundle(_ url: URL, short: String, build: String, marker: String) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": short, "CFBundleVersion": build,
                                    "CFBundleIdentifier": IMEBundleInstaller.inputSourceID]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(to: contents.appendingPathComponent("MacOS/Taipo"))
    }

    /// (installer, root): bundled 0.1.2, and the installed bundle when `installed` is given.
    private func fixture(installed: (String, String)?) throws -> (IMEBundleInstaller, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ime-autosync-\(UUID().uuidString)")
        let embedded = root.appendingPathComponent("Taipo.app/Contents/Resources/TaipoIME.app")
        let target = root.appendingPathComponent("Input Methods/Taipo.app")
        try makeBundle(embedded, short: "0.1.2", build: "202612142020", marker: "new")
        if let (short, build) = installed { try makeBundle(target, short: short, build: build, marker: "old") }
        return (IMEBundleInstaller(embeddedBundle: embedded, installedBundle: target), root)
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("MB27: an older installed input method is replaced once per launch, the state becomes upToDate and the message names both versions")
    func olderInstalledIsUpdatedOnce() throws {
        let (installer, root) = try fixture(installed: ("0.1.1-beta", "202612141146"))
        defer { try? FileManager.default.removeItem(at: root) }
        var sync = IMEAutoSync()
        var terminated = 0, registered = 0
        let first = sync.next(for: installer.state())
        let action = try #require(first)
        let installed = IMEBundleVersion(short: "0.1.1-beta", build: "202612141146")
        let bundled = IMEBundleVersion(short: "0.1.2", build: "202612142020")
        #expect(action == .update(installed: installed, bundled: bundled))
        let result = Result {
            try installer.install(terminateRunning: { terminated += 1 }, register: { _ in registered += 1; return 0 })
        }
        let message = IMEAutoSync.message(for: action, result: result)
        #expect(message == "已自動將輸入法更新至 0.1.2（原 0.1.1-beta）")
        #expect(installer.state() == .upToDate(version: IMEBundleVersion(short: "0.1.2", build: "202612142020")))
        #expect(try String(contentsOf: installer.installedBundle.appendingPathComponent("Contents/MacOS/Taipo"), encoding: .utf8) == "new")
        #expect(terminated == 1 && registered == 1)
        // Later refreshes in the same launch (onAppear, didBecomeActive, after install) never install again.
        let again = sync.next(for: installer.state())
        let olderAgain = sync.next(for: .updateAvailable(installed: installed, bundled: bundled))
        let missingAgain = sync.next(for: .notInstalled)
        #expect(again == nil && olderAgain == nil && missingAgain == nil)
        #expect(sync.attempted)
    }

    @Test("MB28: a failed automatic update is not retried in the same launch and points to the button; newer, not-newer, upToDate and dev builds never auto-install")
    func failureAndNoAutoInstallStates() throws {
        let (installer, root) = try fixture(installed: ("0.1.1-beta", "202612141146"))
        defer { try? FileManager.default.removeItem(at: root) }
        var sync = IMEAutoSync()
        let first = sync.next(for: installer.state())
        let action = try #require(first)
        guard case let .update(installedVersion, bundledVersion) = action else {
            Issue.record("expected an update, got \(action)")
            return
        }
        let result = Result {
            try installer.install(terminateRunning: {}, register: { _ in -50 })
        }
        let message = IMEAutoSync.message(for: action, result: result)
        #expect(message.hasPrefix("自動更新輸入法失敗："))
        #expect(message.contains("registerFailed(-50)"))
        #expect(message.contains("請按「更新 Taipo 輸入法」再試一次"))
        let retry = sync.next(for: .updateAvailable(installed: installedVersion, bundled: bundledVersion))
        #expect(retry == nil)

        let bundled = IMEBundleVersion(short: "0.1.2", build: "202612142020")
        let newer = IMEBundleVersion(short: "0.1.3", build: "202612200000")
        let sameShortOlderBuild = IMEBundleVersion(short: "0.1.2", build: "202612150000")
        for state: IMEInstallState in [.updateAvailable(installed: newer, bundled: bundled),             // anti-downgrade
                                       .updateAvailable(installed: sameShortOlderBuild, bundled: bundled),
                                       .upToDate(version: bundled), .noEmbeddedBundle] {
            var fresh = IMEAutoSync()
            let decision = fresh.next(for: state)
            #expect(decision == nil, "\(state)")
            #expect(!fresh.attempted)
        }
        // A copy failure keeps the installed version.
        let (missing, root2) = try fixture(installed: ("0.1.1-beta", "202612141146"))
        defer { try? FileManager.default.removeItem(at: root2) }
        try FileManager.default.removeItem(at: missing.embeddedBundle!)
        #expect(throws: IMEInstallError.self) { try missing.install(terminateRunning: {}, register: { _ in 0 }) }
        #expect(IMEBundleVersion.read(bundle: missing.installedBundle)?.short == "0.1.1-beta")
    }

    #if os(macOS)
    @Test("V11: Settings clears the former inspector preference before a failed update and posts no inspector event",
          .timeLimit(.minutes(1)))
    @MainActor
    func cleansInspectorBeforeFailedUpdate() async throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        let (installer, directory) = try fixture(installed: ("0.1.1", "202612142020"))
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.removeItem(at: try #require(installer.embeddedBundle))
        defaults.set(true, forKey: "inspectorEnabled")

        let center = DistributedNotificationCenter.default()
        let checkpoint = Notification.Name("taipo.V11.\(UUID().uuidString)")
        let events = AsyncStream<Bool>.makeStream()
        let inspector = center.addObserver(forName: Notification.Name("com.unknowntpo.inputmethod.Taipo.inspector"),
                                           object: nil, queue: .main) { _ in
            events.continuation.yield(false)
        }
        let control = center.addObserver(forName: checkpoint, object: nil, queue: .main) { _ in
            events.continuation.yield(true)
        }
        defer {
            center.removeObserver(inspector)
            center.removeObserver(control)
            events.continuation.finish()
        }
        let model = InstallModel(installer: installer, inspectorDefaults: defaults)
        #expect(defaults.object(forKey: "inspectorEnabled") == nil)
        #expect(throws: IMEInstallError.self) { try model.installer.install(terminateRunning: {}, register: { _ in 0 }) }
        #expect(defaults.object(forKey: "inspectorEnabled") == nil)

        center.postNotificationName(checkpoint, object: nil, deliverImmediately: true)
        var received = events.stream.makeAsyncIterator()
        let firstEvent = await received.next()
        #expect(firstEvent == true, "only the positive control should arrive")
    }
    #endif

    @Test("MB34: with no input method installed the first launch installs it once (Item #197), the state becomes upToDate (step 2 shows next) and the message is green-path text; a failure is not retried and points to 安裝 Taipo 輸入法")
    func notInstalledIsInstalledOnce() throws {
        let (installer, root) = try fixture(installed: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(installer.state() == .notInstalled)
        var sync = IMEAutoSync()
        var registered = 0
        let first = sync.next(for: installer.state())
        #expect(first == .firstInstall)
        let action = try #require(first)
        let result = Result {
            try installer.install(terminateRunning: {}, register: { _ in registered += 1; return 0 })
        }
        #expect(IMEAutoSync.message(for: action, result: result) == "已自動安裝 Taipo 輸入法。下一步：把 Taipo 加入輸入選單。")
        #expect(installer.state() == .upToDate(version: IMEBundleVersion(short: "0.1.2", build: "202612142020")))
        #expect(registered == 1)
        let again = sync.next(for: installer.state()), missingAgain = sync.next(for: .notInstalled)
        #expect(again == nil && missingAgain == nil)

        // A failed first install keeps notInstalled, is not retried, and names the manual button.
        let (failing, root2) = try fixture(installed: nil)
        defer { try? FileManager.default.removeItem(at: root2) }
        var failingSync = IMEAutoSync()
        let failingFirst = failingSync.next(for: failing.state())
        let failingAction = try #require(failingFirst)
        let failed = Result { try failing.install(terminateRunning: {}, register: { _ in -50 }) }
        let message = IMEAutoSync.message(for: failingAction, result: failed)
        #expect(message.hasPrefix("自動安裝輸入法失敗："))
        #expect(message.contains("請按「安裝 Taipo 輸入法」再試一次"))
        let retry = failingSync.next(for: .notInstalled)
        #expect(retry == nil)

        // The Settings view keeps the manual button for notInstalled (the fallback) and step 2 for upToDate.
        let view = try source("Sources/TaipoSettingsApp/InstallSection.swift")
        #expect(view.contains(#"Button("安裝 Taipo 輸入法") { model.install() }"#))
        #expect(view.contains("IMEAutoSync.message(for: action, result: $0)"))
        #expect(view.contains(#"Button("打開系統設定 → 鍵盤輸入方式")"#))
    }

    @Test("MB31: Settings-Info.plist carries the Sparkle keys and 0.1.4; only TaipoSettingsApp links Sparkle; the Settings app and both build scripts wire and sign it")
    func sparkleWiring() throws {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("Packaging/Settings-Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["SUFeedURL"] as? String == "https://taipo.dev/appcast.xml")
        let key = try #require(Data(base64Encoded: plist["SUPublicEDKey"] as? String ?? ""))
        #expect(key.count == 32)
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        #expect(plist["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(plist["SUScheduledCheckInterval"] as? Int == 86400)
        #expect(plist["SUAutomaticallyUpdate"] as? Bool == false)
        #expect(plist["CFBundleShortVersionString"] as? String == "0.1.4")
        let build = try #require(plist["CFBundleVersion"] as? String)
        #expect(!build.isEmpty && build.allSatisfy(\.isNumber) && Int(build)! > 202612111146)
        let imeData = try Data(contentsOf: Self.repoRoot.appendingPathComponent("Packaging/Info.plist"))
        let ime = try #require(try PropertyListSerialization.propertyList(from: imeData, format: nil) as? [String: Any])
        #expect(ime["CFBundleShortVersionString"] as? String == "0.1.4")
        #expect(ime["CFBundleVersion"] as? String == build)
        #expect(ime["SUFeedURL"] == nil)

        // Package.swift: the Sparkle product appears in exactly one target, TaipoSettingsApp.
        let pkg = try source("Package.swift")
        #expect(pkg.contains(#".package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")"#))
        #expect(pkg.components(separatedBy: #".product(name: "Sparkle""#).count == 2)
        let settingsTarget = try #require(pkg.range(of: ".executableTarget(\n            name: \"TaipoSettingsApp\","))
        let sparkleUse = try #require(pkg.range(of: #".product(name: "Sparkle""#))
        let next = try #require(pkg.range(of: ".executableTarget(", range: settingsTarget.upperBound..<pkg.endIndex))
        #expect(settingsTarget.upperBound < sparkleUse.lowerBound && sparkleUse.lowerBound < next.lowerBound)
        for file in ["Sources/TaipoIMEApp/main.swift", "Sources/TaipoIME/IMEBundleInstaller.swift"] {
            #expect(!(try source(file)).contains("import Sparkle"), "\(file)")
        }

        // Settings app: Sparkle controller, button, toggle, menu item; no GitHub HTML check.
        let updater = try source("Sources/TaipoSettingsApp/UpdaterModel.swift")
        #expect(updater.contains("SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)"))
        #expect(updater.contains(#"bundle.bundleURL.pathExtension == "app""#))
        #expect(updater.contains("controller?.checkForUpdates(nil)"))
        let install = try source("Sources/TaipoSettingsApp/InstallSection.swift")
        #expect(install.contains(#"Button("檢查更新") { updater.checkForUpdates() }"#))
        #expect(install.contains(#"Toggle("自動檢查更新", isOn: $updater.automaticallyChecksForUpdates)"#))
        #expect(install.contains("autoSync.next(for: state)"))
        #expect(!install.contains("ReleaseUpdateCheck"))
        let app = try source("Sources/TaipoSettingsApp/TaipoSettingsApp.swift")
        #expect(app.contains(#"Button("檢查更新…") { updater.checkForUpdates() }"#))
        #expect(app.contains("CommandGroup(after: .appInfo)"))

        // Both scripts embed Sparkle.framework, add the rpath, and sign it inside-out before Taipo.app.
        for (path, prefix, outer) in [("scripts/install-ime.sh", #"codesign --force "$@" "$fw"#, #"codesign --force --sign - "$app""#),
                                      ("scripts/release-macos-dmg.sh", #"sign "$SPARKLE_FW"#, #"sign --entitlements "$SETTINGS_ENT" "$APP""#)] {
            let script = try source(path)
            #expect(script.contains(#"/Contents/Frameworks/Sparkle.framework""#), "\(path)")
            #expect(script.contains("install_name_tool -add_rpath @executable_path/../Frameworks"), "\(path)")
            var last = script.startIndex
            for part in ["/XPCServices/Installer.xpc", "--preserve-metadata=entitlements", "/XPCServices/Downloader.xpc",
                         "/Autoupdate", "/Updater.app"] {
                let r = try #require(script.range(of: part, range: last..<script.endIndex), "\(path): \(part)")
                last = r.upperBound
            }
            let outerSign = try #require(script.range(of: outer, range: last..<script.endIndex), "\(path)")
            #expect(script.range(of: prefix) != nil && last < outerSign.lowerBound, "\(path)")
        }
        let release = try source("scripts/release-macos-dmg.sh")
        let staple = try #require(release.range(of: #"xcrun stapler staple "$DMG""#))
        let appcast = try #require(release.range(of: "appcast --appcast site/appcast.xml"))
        #expect(staple.upperBound < appcast.lowerBound)
        #expect(release.contains("appcast --output .build/release/appcast-dry-run.xml"))
        #expect(release.contains("scripts/check-sparkle-key.sh"))
    }
}
