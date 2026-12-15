import AppKit
import Carbon
import SwiftUI
import TaipoIME

/// Spec 050 Behavior 3–4, 14–15: install or update the input method this app carries (automatically
/// once per launch when Taipo is not installed or an older Taipo is installed), open the input source
/// settings, and check for a newer app with Sparkle.
@MainActor
final class InstallModel: ObservableObject {
    @Published var state: IMEInstallState = .noEmbeddedBundle
    @Published var enabled = false
    @Published var message = ""
    /// Green status line (the last install succeeded).
    @Published var messageSucceeded = false
    @Published var busy = false
    /// Spec 050 Behavior 15: guards the automatic install or update to one attempt per launch.
    private var autoSync = IMEAutoSync()

    let installer = IMEBundleInstaller(
        embeddedBundle: IMEBundleInstaller.embeddedBundle(resourceURL: Bundle.main.resourceURL),
        installedBundle: IMEBundleInstaller.installedBundle())

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func refresh() {
        state = installer.state()
        enabled = Self.isInputSourceEnabled()
        // Spec 050 Behavior 15: a missing (Item #197) or older input method is installed without a
        // click; on success the state is upToDate, so the section shows step 2 next.
        if !busy, let action = autoSync.next(for: state) {
            install { IMEAutoSync.message(for: action, result: $0) }
        }
    }

    func install() {
        install { result in
            switch result {
            case .success: "已安裝。下一步：把 Taipo 加入輸入選單。"
            case let .failure(error): "安裝失敗：\(error)"
            }
        }
    }

    /// MB35: holds a quit (window close or ⌘Q) until a running install has finished copying.
    @MainActor
    enum TerminationGate {
        private static var running = 0
        private static var quitPending = false

        static func begin() { running += 1 }

        static func end() {
            running = max(0, running - 1)
            if running == 0, quitPending {
                quitPending = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }

        static func shouldTerminateNow() -> Bool {
            if running == 0 { return true }
            quitPending = true
            return false
        }
    }

    private func install(message: @escaping @MainActor (Result<Void, Error>) -> String) {
        busy = true
        TerminationGate.begin()
        self.message = ""
        let installer = installer
        Task.detached {
            let result = Result {
                try installer.install(terminateRunning: Self.terminateRunningIME,
                                      register: { TISRegisterInputSource($0 as CFURL) })
            }
            await MainActor.run {
                TerminationGate.end()
                self.busy = false
                self.message = message(result)
                if case .success = result { self.messageSucceeded = true } else { self.messageSucceeded = false }
                self.refresh()
            }
        }
    }

    func openInputSourceSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    /// Ends only the input method process (never `pkill -x Taipo`: this app is also named Taipo).
    nonisolated static func terminateRunningIME() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: IMEBundleInstaller.inputSourceID)
        running.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(2)
        while running.contains(where: { !$0.isTerminated }) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    /// True when Taipo is in the user's enabled input sources.
    static func isInputSourceEnabled() -> Bool {
        let filter = [kTISPropertyBundleID as String: IMEBundleInstaller.inputSourceID] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
            return false
        }
        return !list.isEmpty
    }
}

struct InstallSection: View {
    @ObservedObject var model: InstallModel
    @ObservedObject var updater: UpdaterModel
    var developerMode = false

    var body: some View {
        Section("Taipo 輸入法") {
            switch model.state {
            case .noEmbeddedBundle:
                if developerMode {
                    LabeledContent("狀態", value: "開發版（輸入法由 scripts/install-ime.sh 安裝）")
                }
                LabeledContent("輸入選單", value: model.enabled ? "已加入" : "尚未加入")
            case .notInstalled:
                // Item #197: the automatic first install runs on launch; the button is the fallback
                // when it failed.
                LabeledContent("1. 安裝輸入法", value: model.busy ? "正在自動安裝…" : "尚未安裝")
                Button("安裝 Taipo 輸入法") { model.install() }.disabled(model.busy)
            case let .updateAvailable(installed, bundled):
                if installed.isNewer(than: bundled) {
                    // An older app must not offer to replace a newer input method.
                    LabeledContent("1. 安裝輸入法", value: "已安裝 \(installed.short)（比這個 App 內附的版本新）")
                    if developerMode {
                        Button("改裝這個 App 內附的版本 \(bundled.short)") { model.install() }.disabled(model.busy)
                    }
                } else {
                    LabeledContent("1. 安裝輸入法", value: "可更新為 \(bundled.short)")
                    Button("更新 Taipo 輸入法") { model.install() }.disabled(model.busy)
                }
            case let .upToDate(version):
                LabeledContent("1. 安裝輸入法", value: "已安裝 \(version.short)")
            }
            if model.state != .noEmbeddedBundle && model.state != .notInstalled {
                LabeledContent("2. 加入輸入選單", value: model.enabled ? "已加入" : "尚未加入")
                if !model.enabled {
                    Button("打開系統設定 → 鍵盤輸入方式") { model.openInputSourceSettings() }
                    Text("在「輸入方式」按「+」，選「繁體中文」→「Taipo」。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if developerMode, case let .updateAvailable(installed, bundled) = model.state {
                Text("已安裝 \(installed)，App 內附 \(bundled)").font(.caption).foregroundStyle(.secondary)
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption)
                    .foregroundStyle(model.messageSucceeded ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            }
            // Spec 050 Behavior 14: Sparkle checks https://taipo.dev/appcast.xml and installs the new app.
            HStack {
                Button("檢查更新") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
                Toggle("自動檢查更新", isOn: $updater.automaticallyChecksForUpdates)
                    .disabled(!updater.available)
            }
            if !updater.available {
                Text("這個版本不支援自動更新，請到 taipo.dev 下載新版。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
