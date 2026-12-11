import AppKit
import Carbon
import SwiftUI
import TaipoIME

/// Spec 050 Behavior 3–5: install or update the input method this app carries, open the input
/// source settings, and check GitHub for a newer release.
@MainActor
final class InstallModel: ObservableObject {
    @Published var state: IMEInstallState = .noEmbeddedBundle
    @Published var enabled = false
    @Published var message = ""
    @Published var updateMessage = ""
    @Published var updateURL: URL?
    @Published var busy = false
    @Published var checking = false

    let installer = IMEBundleInstaller(
        embeddedBundle: IMEBundleInstaller.embeddedBundle(resourceURL: Bundle.main.resourceURL),
        installedBundle: IMEBundleInstaller.installedBundle())

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func refresh() {
        state = installer.state()
        enabled = Self.isInputSourceEnabled()
    }

    func install() {
        busy = true
        message = ""
        let installer = installer
        Task.detached {
            let result = Result {
                try installer.install(terminateRunning: Self.terminateRunningIME,
                                      register: { TISRegisterInputSource($0 as CFURL) })
            }
            await MainActor.run {
                self.busy = false
                switch result {
                case .success: self.message = "已安裝。下一步：把 Taipo 加入輸入選單。"
                case let .failure(error): self.message = "安裝失敗：\(error)"
                }
                self.refresh()
            }
        }
    }

    func openInputSourceSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    func checkForUpdate() {
        checking = true
        updateMessage = ""
        updateURL = nil
        let current = currentVersion
        Task {
            var request = URLRequest(url: ReleaseUpdateCheck.releasesURL, timeoutInterval: 10)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let result: ReleaseUpdateCheck
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                result = ReleaseUpdateCheck.evaluate(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                                     body: data, current: current)
            } catch {
                result = .failed(error.localizedDescription)
            }
            checking = false
            switch result {
            case .upToDate: updateMessage = "目前已是最新版本（\(current)）"
            case let .available(version, url): updateMessage = "有新版本 \(version)"; updateURL = url
            case let .failed(reason): updateMessage = "無法檢查更新：\(reason)"
            }
        }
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
                LabeledContent("1. 安裝輸入法", value: "尚未安裝")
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
                Text(model.message).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("檢查更新") { model.checkForUpdate() }.disabled(model.checking)
                if !model.updateMessage.isEmpty {
                    Text(model.updateMessage).font(.caption).foregroundStyle(.secondary)
                }
                if let url = model.updateURL {
                    Link("下載", destination: url).font(.caption)
                }
            }
        }
    }
}
