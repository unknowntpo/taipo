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
    @Published private(set) var installedWithoutEmbedded = false
    @Published var message = ""
    /// Green status line (the last install succeeded).
    @Published var messageSucceeded = false
    @Published var busy = false
    /// Spec 050 Behavior 15: guards the automatic install or update to one attempt per launch.
    private var autoSync: IMEAutoSync

    let installer: IMEBundleInstaller

    init(installer: IMEBundleInstaller = IMEBundleInstaller(
        embeddedBundle: IMEBundleInstaller.embeddedBundle(resourceURL: Bundle.main.resourceURL),
        installedBundle: IMEBundleInstaller.installedBundle()),
        inspectorDefaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        self.installer = installer
        autoSync = IMEAutoSync(cleaningRetiredInspectorIn: inspectorDefaults)
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func refresh() {
        state = installer.state()
        installedWithoutEmbedded = state == .noEmbeddedBundle
            && IMEBundleVersion.read(bundle: installer.installedBundle) != nil
        enabled = Self.isInputSourceEnabled()
        // Spec 050 Behavior 15: a missing (Item #197) or older input method is installed without a
        // click; on success the state is upToDate, so the section shows step 2 next.
        if !busy, let action = autoSync.next(for: state) {
            install { IMEAutoSync.message(for: action, result: $0) }
        }
    }

    func install() {
        guard state == .notInstalled || updateVersion != nil else { return }
        installSelectedVersion()
    }

    private func installSelectedVersion() {
        install { result in
            switch result {
            case .success: "已安裝。下一步：把 Taipo 加入輸入選單。"
            case let .failure(error): "安裝失敗：\(error)"
            }
        }
    }

    struct Downgrade: Equatable {
        let installed: IMEBundleVersion
        let bundled: IMEBundleVersion

        var message: String {
            "從 \(installed) 改裝為 \(bundled)。輸入法可能短暫中斷。"
        }
    }

    var downgrade: Downgrade? {
        guard case let .updateAvailable(installed, bundled) = state,
              installed.isNewer(than: bundled) else { return nil }
        return Downgrade(installed: installed, bundled: bundled)
    }

    var updateVersion: IMEBundleVersion? {
        guard case let .updateAvailable(_, bundled) = state, downgrade == nil else { return nil }
        return bundled
    }

    private var installed: Bool {
        state == .noEmbeddedBundle ? installedWithoutEmbedded : state != .notInstalled
    }

    var ready: Bool { installed && enabled && !busy && (message.isEmpty || messageSucceeded) }
    var canAddToInputMenu: Bool { installed && !enabled && !busy && updateVersion == nil }

    func confirmDowngrade(_ request: Downgrade, developerEnabled: Bool,
                          perform: (() -> Void)? = nil) {
        guard developerEnabled, !busy, downgrade == request else { return }
        if let perform {
            perform()
        } else if installer.state() == state {
            installSelectedVersion()
        } else {
            state = installer.state()
            messageSucceeded = false
            message = "輸入法版本已變更。請確認目前版本後再試一次。"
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
        guard !busy else { return }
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
    @State private var details = false

    var body: some View {
        Section("Taipo 輸入法") {
            if model.busy {
                ProgressView("正在安裝輸入法…")
            } else if model.ready {
                Label("Taipo 已可使用", systemImage: "checkmark.circle")
            }
            if model.ready || model.busy {
                FullRowDisclosureGroup("安裝詳情", isExpanded: $details) { installationStatus }
            } else {
                installationStatus
            }
            if !model.busy {
                if model.state == .notInstalled {
                    Button("安裝 Taipo 輸入法") { model.install() }
                        .buttonStyle(.bordered).fontWeight(.semibold)
                } else if model.updateVersion != nil {
                    Button("更新 Taipo 輸入法") { model.install() }
                        .buttonStyle(.bordered).fontWeight(.semibold)
                } else if model.state == .noEmbeddedBundle && !model.installedWithoutEmbedded {
                    Link("到 taipo.dev 下載 Taipo", destination: URL(string: "https://taipo.dev")!)
                } else if model.canAddToInputMenu {
                    Button("打開系統設定 → 鍵盤輸入方式") { model.openInputSourceSettings() }
                        .buttonStyle(.bordered).fontWeight(.semibold)
                    Text("在「輸入方式」按「+」，選「繁體中文」→「Taipo」。")
                        .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                }
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            }
        }
    }

    @ViewBuilder
    private var installationStatus: some View {
        switch model.state {
        case .noEmbeddedBundle:
            LabeledContent("輸入選單", value: model.enabled ? "已加入" : "尚未加入")
        case .notInstalled:
            LabeledContent("1. 安裝輸入法", value: model.busy ? "正在安裝…" : "尚未安裝")
        case let .updateAvailable(installed, bundled):
            LabeledContent("1. 安裝輸入法", value: model.downgrade == nil
                           ? "可更新為 \(bundled.short)" : "已安裝 \(installed.short)（比這個 App 內附的版本新）")
        case let .upToDate(version):
            LabeledContent("1. 安裝輸入法", value: "已安裝 \(version.short)")
        }
        if model.state != .noEmbeddedBundle && model.state != .notInstalled {
            LabeledContent("2. 加入輸入選單", value: model.enabled ? "已加入" : "尚未加入")
        }
    }
}

struct InstallDeveloperSection: View {
    @ObservedObject var model: InstallModel
    @ObservedObject var developer: DeveloperModeModel
    @State private var downgradeRequest: InstallModel.Downgrade?

    var body: some View {
        if model.state == .noEmbeddedBundle || model.downgrade != nil || model.updateVersion != nil {
            Section("輸入法版本") {
                if model.state == .noEmbeddedBundle {
                    LabeledContent("狀態", value: "開發版（這個 App 未內附輸入法）")
                }
                if case let .updateAvailable(installed, bundled) = model.state {
                    LabeledContent("已安裝", value: installed.description)
                    LabeledContent("App 內附", value: bundled.description)
                }
                if let downgrade = model.downgrade {
                    Button("改裝這個 App 內附的版本…") { downgradeRequest = downgrade }
                        .disabled(model.busy)
                        .alert("改裝這個 App 內附的版本？", isPresented: Binding(
                            get: { downgradeRequest != nil },
                            set: { if !$0 { downgradeRequest = nil } }
                        ), presenting: downgradeRequest) { request in
                            Button("取消", role: .cancel) {}
                            Button("改裝", role: .destructive) {
                                model.confirmDowngrade(request, developerEnabled: developer.enabled)
                            }
                        } message: { request in
                            Text(request.message)
                        }
                }
            }
        }
    }
}

struct UpdateSection: View {
    @ObservedObject var updater: UpdaterModel
    let version: String

    var body: some View {
        Section("Taipo") {
            LabeledContent("版本", value: version)
                .accessibilityIdentifier("versionFooter")
            Button("檢查更新") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
            Toggle("自動檢查更新", isOn: $updater.automaticallyChecksForUpdates)
                .disabled(!updater.available)
            if !updater.available {
                Text("這個版本不支援自動更新。")
                Link("到 taipo.dev 下載新版", destination: URL(string: "https://taipo.dev")!)
            }
        }
    }
}
