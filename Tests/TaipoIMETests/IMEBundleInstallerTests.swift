import Foundation
import Testing
@testable import TaipoIME

/// Spec 050: the Settings app installs the input method it carries. Temporary folders only; the
/// running input method and Text Input Sources are never touched.
@Suite struct IMEBundleInstallerTests {
    private func makeBundle(_ url: URL, short: String, build: String, marker: String = "") throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": short, "CFBundleVersion": build,
                                    "CFBundleIdentifier": IMEBundleInstaller.inputSourceID]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(to: contents.appendingPathComponent("MacOS/Taipo"))
    }

    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ime-installer-\(UUID().uuidString)")
    }

    @Test("MB3: state is noEmbeddedBundle, notInstalled, updateAvailable or upToDate from the two bundle versions")
    func states() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("Settings.app/Contents/Resources/TaipoIME.app")
        let installed = root.appendingPathComponent("Input Methods/Taipo.app")
        #expect(IMEBundleInstaller(embeddedBundle: nil, installedBundle: installed).state() == .noEmbeddedBundle)
        #expect(IMEBundleInstaller.embeddedBundle(resourceURL: embedded.deletingLastPathComponent()) == nil)
        try makeBundle(embedded, short: "0.1.0-beta", build: "202612110000")
        #expect(IMEBundleInstaller.embeddedBundle(resourceURL: embedded.deletingLastPathComponent())?.path == embedded.path)
        let installer = IMEBundleInstaller(embeddedBundle: embedded, installedBundle: installed)
        #expect(installer.state() == .notInstalled)
        try makeBundle(installed, short: "0.1.0", build: "1")
        #expect(installer.state() == .updateAvailable(installed: .init(short: "0.1.0", build: "1"),
                                                      bundled: .init(short: "0.1.0-beta", build: "202612110000")))
        try FileManager.default.removeItem(at: installed)
        try makeBundle(installed, short: "0.1.0-beta", build: "202612110000")
        #expect(installer.state() == .upToDate(version: .init(short: "0.1.0-beta", build: "202612110000")))
        #expect(IMEBundleInstaller.installedBundle(home: URL(fileURLWithPath: "/tmp/h")).path
            == "/tmp/h/Library/Input Methods/Taipo.app")
    }

    @Test("MB4: install copies into a fresh folder, ends the running input method after staging, swaps, registers, and leaves no staging folder")
    func installFresh() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("TaipoIME.app")
        let installed = root.appendingPathComponent("Input Methods/Taipo.app")
        try makeBundle(embedded, short: "0.1.0-beta", build: "2", marker: "new")
        var events: [String] = []
        try IMEBundleInstaller(embeddedBundle: embedded, installedBundle: installed).install(
            terminateRunning: {
                // Staged before the process ends: the old bundle is still in place, the copy is ready.
                let staging = try? FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
                events.append("terminate staged=\(staging?.contains { $0.hasPrefix(".taipo-staging-") } == true)")
            },
            register: { url in events.append("register \(url.lastPathComponent)"); return 0 })
        #expect(events == ["terminate staged=true", "register Taipo.app"])
        #expect(try String(contentsOf: installed.appendingPathComponent("Contents/MacOS/Taipo"), encoding: .utf8) == "new")
        let left = try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
        #expect(left == ["Taipo.app"])
    }

    @Test("MB4: install replaces an older bundle whole, so no file from the old version survives")
    func installReplaces() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("TaipoIME.app")
        let installed = root.appendingPathComponent("Input Methods/Taipo.app")
        try makeBundle(embedded, short: "0.1.0-beta", build: "2", marker: "new")
        try makeBundle(installed, short: "0.1.0", build: "1", marker: "old")
        try Data().write(to: installed.appendingPathComponent("Contents/stale.txt"))
        let installer = IMEBundleInstaller(embeddedBundle: embedded, installedBundle: installed)
        try installer.install(terminateRunning: {}, register: { _ in 0 })
        #expect(try String(contentsOf: installed.appendingPathComponent("Contents/MacOS/Taipo"), encoding: .utf8) == "new")
        #expect(!FileManager.default.fileExists(atPath: installed.appendingPathComponent("Contents/stale.txt").path))
        #expect(installer.state() == .upToDate(version: .init(short: "0.1.0-beta", build: "2")))
    }

    @Test("MB4: a failed copy leaves the installed bundle untouched and never ends the running input method")
    func installCopyFails() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = root.appendingPathComponent("Input Methods/Taipo.app")
        try makeBundle(installed, short: "0.1.0", build: "1", marker: "old")
        var terminated = false
        let installer = IMEBundleInstaller(embeddedBundle: root.appendingPathComponent("missing.app"), installedBundle: installed)
        #expect(throws: IMEInstallError.self) {
            try installer.install(terminateRunning: { terminated = true }, register: { _ in 0 })
        }
        #expect(!terminated)
        #expect(try String(contentsOf: installed.appendingPathComponent("Contents/MacOS/Taipo"), encoding: .utf8) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path) == ["Taipo.app"])
        #expect(throws: IMEInstallError.noEmbeddedBundle) {
            try IMEBundleInstaller(embeddedBundle: nil, installedBundle: installed).install(terminateRunning: {}, register: { _ in 0 })
        }
    }

    @Test("MB4: a register failure is reported with its status")
    func registerFails() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("TaipoIME.app")
        try makeBundle(embedded, short: "1", build: "1")
        #expect(throws: IMEInstallError.registerFailed(-50)) {
            try IMEBundleInstaller(embeddedBundle: embedded, installedBundle: root.appendingPathComponent("IM/Taipo.app"))
                .install(terminateRunning: {}, register: { _ in -50 })
        }
    }

    @Test("MB4: the staged copy drops the quarantine flag")
    func quarantineRemoved() throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("TaipoIME.app")
        let installed = root.appendingPathComponent("IM/Taipo.app")
        try makeBundle(embedded, short: "1", build: "1")
        let file = embedded.appendingPathComponent("Contents/MacOS/Taipo")
        let value = Array("0081;00000000;Safari;".utf8)
        #expect(setxattr(file.path, "com.apple.quarantine", value, value.count, 0, 0) == 0)
        try IMEBundleInstaller(embeddedBundle: embedded, installedBundle: installed).install(terminateRunning: {}, register: { _ in 0 })
        #expect(getxattr(installed.appendingPathComponent("Contents/MacOS/Taipo").path, "com.apple.quarantine", nil, 0, 0, 0) == -1)
        // Positive control: the source still carries it.
        #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }

    @Test("MB5: the update check treats 404 as up to date, compares semantic versions and reports other failures")
    func updateCheck() throws {
        let current = "0.1.0-beta"
        #expect(ReleaseUpdateCheck.releasesURL.absoluteString
            == "https://api.github.com/repos/unknowntpo/taipo/releases?per_page=10")
        #expect(ReleaseUpdateCheck.evaluate(status: 404, body: Data(), current: current) == .upToDate)
        #expect(ReleaseUpdateCheck.evaluate(status: 500, body: Data(), current: current) == .failed("HTTP 500"))
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: Data("x".utf8), current: current) == .failed("無法解析版本資訊"))
        // The /releases/latest object shape is not a list: reported, never silently "up to date".
        let object = Data(#"{"tag_name":"v0.2.0"}"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: object, current: current) == .failed("無法解析版本資訊"))
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: Data("[]".utf8), current: current) == .upToDate)
        let same = Data(#"[{"tag_name":"v0.1.0-beta","html_url":"https://example.com/r"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: same, current: current) == .upToDate)
        let newer = Data(#"[{"tag_name":"v0.1.0","html_url":"https://example.com/r"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: newer, current: current)
            == .available(version: "0.1.0", url: URL(string: "https://example.com/r")!))
        #expect(ReleaseUpdateCheck.isNewer("0.2.0", than: "0.1.9"))
        #expect(ReleaseUpdateCheck.isNewer("0.10.0", than: "0.9.0"))
        #expect(ReleaseUpdateCheck.isNewer("0.1.0-beta.2", than: "0.1.0-beta"))
        #expect(!ReleaseUpdateCheck.isNewer("0.1.0-beta", than: "0.1.0"))
        #expect(!ReleaseUpdateCheck.isNewer("0.1.0", than: "0.1.0"))
    }

    @Test("MB5: a newer pre-release is offered, drafts are skipped and the highest version wins in any order")
    func updateCheckReleaseList() throws {
        let current = "0.1.0-beta"
        let prerelease = Data(#"[{"tag_name":"v0.1.1-beta","prerelease":true,"draft":false,"html_url":"https://example.com/b"},{"tag_name":"v0.1.0-beta","prerelease":true,"html_url":"https://example.com/a"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: prerelease, current: current)
            == .available(version: "0.1.1-beta", url: URL(string: "https://example.com/b")!))
        let draft = Data(#"[{"tag_name":"v0.3.0","draft":true,"html_url":"https://example.com/d"},{"tag_name":"v0.1.0-beta","html_url":"https://example.com/a"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: draft, current: current) == .upToDate)
        // Not sorted by version: the stable 0.1.0 is listed after a newer-dated older beta.
        let mixed = Data(#"[{"tag_name":"v0.1.0-beta.2","html_url":"https://example.com/b2"},{"tag_name":"v0.1.0","html_url":"https://example.com/s"},{"tag_name":"v0.1.0-beta","html_url":"https://example.com/a"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: mixed, current: current)
            == .available(version: "0.1.0", url: URL(string: "https://example.com/s")!))
        // The running app is newer than every release: no downgrade is offered.
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: mixed, current: "0.2.0") == .upToDate)
        let noURL = Data(#"[{"tag_name":"v0.2.0"}]"#.utf8)
        #expect(ReleaseUpdateCheck.evaluate(status: 200, body: noURL, current: current)
            == .available(version: "0.2.0", url: URL(string: "https://github.com/unknowntpo/taipo/releases")!))
    }

    @Test("MB3: bundle versions order by semantic short version, then numeric build")
    func bundleVersionOrder() {
        let beta = IMEBundleVersion(short: "0.1.0-beta", build: "202612111200")
        #expect(IMEBundleVersion(short: "0.1.0-beta", build: "202612120900").isNewer(than: beta))
        #expect(!beta.isNewer(than: IMEBundleVersion(short: "0.1.0-beta", build: "202612120900")))
        #expect(IMEBundleVersion(short: "0.1.0", build: "1").isNewer(than: beta))
        #expect(!beta.isNewer(than: IMEBundleVersion(short: "0.1.0", build: "1")))
        #expect(!beta.isNewer(than: beta))
    }
}
