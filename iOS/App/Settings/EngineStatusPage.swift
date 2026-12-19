import SwiftUI
import TaipoIOSShared

/// 「引擎狀態」: status codes and numbers only, never text the user typed or said.
struct EngineStatusPage: View {
    @ObservedObject var model: AppModel
    private var telemetry: IOSKey2TextTelemetry { model.key2TextTelemetry }

    var body: some View {
        Section {
            row("目前載入模型", IOSKey2TextModelVariant(telemetryCode: telemetry.activeVariantCode)?.displayTag ?? "未載入")
                .accessibilityIdentifier("activeModelVariantLabel")
            row("內建模型", model.bundledModelSizeMiB.map { String(format: "v4，%.2f MiB", $0) } ?? "未內建（規則備援）")
            row("鍵盤引擎狀態", model.key2TextEnabled
                ? telemetry.state.displayTitle(supportsSoftKeyMix: model.isSoftKeyV3UI)
                : IOSKey2TextEngineState.disabled.displayTitle)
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
