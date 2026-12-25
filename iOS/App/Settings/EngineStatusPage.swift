import SwiftUI
import TaipoIOSShared

/// 「引擎狀態」: status codes and numbers only, never text the user typed or said.
struct EngineStatusPage: View {
    @ObservedObject var model: AppModel
    @AppStorage(IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility, store: IOSAppGroup.defaults)
    private var opaqueKeyboardCompatibility = IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility
    private var telemetry: IOSKey2TextTelemetry { model.key2TextTelemetry }

    private var engineStatus: String {
        guard model.key2TextEnabled else { return IOSKey2TextEngineState.disabled.displayTitle }
        switch telemetry.state {
        case .ready: return "就緒"
        case .loading: return "載入中"
        case .unloaded: return "待命（開始輸入時載入）"
        default: return telemetry.state.displayTitle
        }
    }

    var body: some View {
        Section {
            row("目前載入模型", IOSKey2TextModelVariant(telemetryCode: telemetry.activeVariantCode)?.displayTag ?? "未載入")
                .accessibilityIdentifier("activeModelVariantLabel")
            let bundledModels = model.bundledModelVariants.compactMap { variant in
                model.bundledModelSizesMiB[variant].map { String(format: "%@，%.2f MiB", variant.displayTag, $0) }
            }
            row("內建模型", bundledModels.isEmpty ? "未內建（規則備援）" : bundledModels.joined(separator: "／"))
            if !bundledModels.isEmpty {
                row("選用模型", model.modelVariant.displayTag)
            }
            row("鍵盤引擎狀態", engineStatus)
            row("自動救回按歪的鍵", model.softKeyMixEnabled ? "開，在「手滑修正」切換" : "關，在「手滑修正」切換")
                .accessibilityIdentifier("softKeyMixStatus")
            if model.isSoftKeyV3UI {
                row("軟鍵混合輸入", telemetry.supportsSoftKeyMix
                    ? "已啟用，最近 \(telemetry.lastSoftKeyCount) 鍵" : "最近送出 \(telemetry.lastSoftKeyCount) 鍵")
                    .accessibilityIdentifier("softKeyCountLabel")
            }
            row("最近推論延遲", telemetry.lastLatencyMs > 0
                ? String(format: "%.1f ms（Beam=%d）", telemetry.lastLatencyMs, telemetry.lastBeamSize) : "尚無紀錄")
            row("鍵盤記憶體", telemetry.lastFootprintMB > 0
                ? String(format: "%.1f MiB", telemetry.lastFootprintMB) : "尚無紀錄")
        }
        Section {
            Toggle("不透明鍵盤底色", isOn: $opaqueKeyboardCompatibility)
            SettingsCaption("預設開啟；關閉可切回透明鍵盤底色，下次開啟鍵盤生效")
            NavigationLink("記憶體取樣紀錄") {
                Form { MemoryFlightRecorderPage() }.navigationTitle("記憶體取樣紀錄")
            }
            row("語音狀態", model.statusText)
            row("主 App 記憶體", String(format: "%.1f MB", model.footprint))
            ForEach(Array(model.debugLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced())
            }
        } header: {
            SettingsCaption("除錯（只有狀態代碼與數字）")
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        SettingsRowLabel(title: title, value: value).accessibilityElement(children: .combine)
    }
}
