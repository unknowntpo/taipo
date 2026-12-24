import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoRustCore

/// Spec 062 Behavior 9: the switch and the device check in 「開發者／實驗功能」. It reads what the keyboard wrote and
/// tests on made-up data; it never opens `user.json`.
struct RustCoreDiagnosticSection: View {
    @State private var enabled = RustPersonalMemorySettings.isEnabled(in: IOSAppGroup.defaults)
    @AppStorage(RustInputSettings.spatialPipeline, store: IOSAppGroup.defaults) private var spatialPipeline = false
    @AppStorage(RustInputSettings.zhuyinLexicon, store: IOSAppGroup.defaults) private var zhuyinLexicon = false
    @State private var keyboard = IOSRustKeyboardDiagnosticFile.read()
    @State private var app: [RustCoreCheck] = []
    @State private var running = false
    @State private var copied = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Section {
            Toggle("Rust 個人詞庫底層（實驗）", isOn: $enabled)
                .disabled(!TaipoRustCoreInfo.isLinked)
                .accessibilityIdentifier("rustPersonalMemoryToggle")
                .onChange(of: enabled) { _, on in RustPersonalMemorySettings.setEnabled(on, in: IOSAppGroup.defaults) }
        } footer: {
            Text(TaipoRustCoreInfo.isLinked ? "預設關閉。下次叫出鍵盤時生效。iOS 鍵盤只查詢，不記錄新詞。" : "這個版本沒有 Rust 函式庫。")
                .foregroundStyle(Color.primary)
        }

        Section {
            Toggle("觸控校準（實驗）", isOn: $spatialPipeline)
                .disabled(!TaipoRustCoreInfo.isLinked)
                .accessibilityIdentifier("rustSpatialPipelineToggle")
            Toggle("注音同音字（實驗）", isOn: $zhuyinLexicon)
                .disabled(!TaipoRustCoreInfo.isLinked)
                .accessibilityIdentifier("rustZhuyinLexiconToggle")
        } footer: {
            Text("預設關閉。下次叫出鍵盤時生效。").foregroundStyle(Color.primary)
        }

        Section {
            if let report = keyboard?.latest {
                row("鍵盤使用", report.rustActive ? "Rust" : "Swift")
                row("鍵盤記憶體", String(format: "%.1f MB", report.footprintMB))
                row("完整取用", report.hasFullAccess ? "開" : "關")
                ForEach(report.checks, id: \.name) { checkRow($0, owner: "鍵盤") }
            } else {
                Text("尚無鍵盤紀錄。叫出 Taipo 鍵盤，等 3 秒再回來。")
            }
            ForEach(app, id: \.name) { checkRow($0, owner: "主 App") }
            Button { runSelfTest() } label: {
                HStack {
                    Text("跑主 App 底層自測")
                    if running { Spacer(); ProgressView().accessibilityLabel("自測中") }
                }
                .frame(minHeight: 44)
            }
            .tint(Self.buttonText)
            .disabled(running)
            .accessibilityIdentifier("runRustSelfTestButton")
            Button { copyReport() } label: {
                Text(copied ? "已複製診斷報告" : "複製診斷報告").frame(minHeight: 44)
            }
            .tint(Self.buttonText)
            .accessibilityIdentifier("copyRustReportButton")
        } header: {
            Text("Rust 底層真機體檢").foregroundStyle(Color.primary)
        } footer: {
            Text("只用測試資料，不讀個人詞庫。報告只有數字與錯誤代碼。").foregroundStyle(Color.primary)
        }
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, new in if new == .active { refresh() } }
    }

    /// The system blue is 3.5:1 on a white row; this blue is above 4.5:1. Dark mode keeps the system blue.
    private static let buttonText = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? .systemBlue : UIColor(red: 0, green: 0.36, blue: 0.75, alpha: 1)
    })

    /// Stacks the value under its title when large text does not fit on one line.
    private func row(_ title: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(title); Spacer(minLength: 12); Text(value).monospacedDigit() }
            VStack(alignment: .leading, spacing: 4) { Text(title); Text(value).monospacedDigit() }
        }
        .accessibilityElement(children: .combine)
    }

    private func checkRow(_ check: RustCoreCheck, owner: String) -> some View {
        let title = "\(owner)：\(IOSRustAppDiagnostics.title(check))"
        let state = check.passed ? "通過" : "失敗"
        return VStack(alignment: .leading, spacing: 4) {
            let icon = check.passed ? "checkmark.circle" : "exclamationmark.triangle.fill"
            // Large text puts the result on its own line, so 「通過」 is never split over two lines.
            if typeSize.isAccessibilitySize {
                Label(title, systemImage: icon)
                Text(state)
            } else {
                Label("\(title)　\(state)", systemImage: icon)
            }
            Text(check.detail).font(.footnote.monospacedDigit())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(state)，\(check.detail)")
    }

    private func refresh() {
        keyboard = IOSRustKeyboardDiagnosticFile.read()
        copied = false
    }

    private func runSelfTest() {
        running = true
        copied = false
        Task {
            app = await IOSRustAppDiagnostics.run()
            running = false
            let failed = app.filter { !$0.passed }.count
            UIAccessibility.post(notification: .announcement, argument: failed == 0 ? "自測通過" : "自測有 \(failed) 項失敗")
        }
    }

    private func copyReport() {
        let info = Bundle.main.infoDictionary
        UIPasteboard.general.string = IOSRustAppDiagnostics.report(
            keyboard: keyboard, app: app, appFootprintMB: iosPhysFootprintMB(),
            version: info?["CFBundleShortVersionString"] as? String ?? "?", build: info?["CFBundleVersion"] as? String ?? "?",
            system: UIDevice.current.systemVersion, hardware: IOSRustAppDiagnostics.hardware)
        copied = true
        UIAccessibility.post(notification: .announcement, argument: "已複製診斷報告")
    }
}
