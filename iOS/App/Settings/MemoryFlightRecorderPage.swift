import SwiftUI
import TaipoIOSShared
import UIKit

/// Spec 053 Behavior 4: the keyboard's offline memory flight recorder, read from the App Group.
/// Numbers and enum codes only; this view never records, it only reads, copies, and clears.
struct MemoryFlightRecorderPage: View {
    @State private var entries: [IOSMemoryFlightEntry] = []
    @State private var copied = false
    private let recorder = IOSMemoryFlightRecorder(
        fileURL: IOSMemoryFlightRecorder.defaultFileURL, isEnabled: { false })

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    var body: some View {
        let summary = IOSMemoryFlightSummary(entries)
        Section {
            if let latest = summary.latest {
                let peak = summary.peak ?? latest
                Text(String(format: "Peak %.1f MB（ledger %.1f）· 目前 %.1f MB",
                            peak.snapshot.physFootprintMB, summary.maxLedgerPeakMB,
                            latest.snapshot.physFootprintMB))
                    .font(.caption.monospacedDigit())
                    .accessibilityIdentifier("flightRecorderPeakLabel")
                Text(String(format: "Peak 時 Internal %.1f · External/CoreML %.1f · Compressed %.1f MB",
                            peak.snapshot.internalMB, peak.snapshot.externalMB, peak.snapshot.compressedMB))
                    .font(.caption2.monospacedDigit())
                Text("liveVC \(latest.liveVC) / totalVCInits \(latest.totalVCInits) · liveModels \(latest.liveModels) · totalDecodes \(latest.totalDecodes)")
                    .font(.caption2.monospacedDigit())
                Text("PID 變化次數（推估重啟/Jetsam）：\(summary.pidChanges) · 共 \(summary.count) 筆")
                    .font(.caption2.monospacedDigit())
                    .accessibilityIdentifier("flightRecorderPidChangesLabel")
                if let end = summary.previousEnd {
                    Text(String(format: "上一次鍵盤：%@，最後一筆 %.1f MB",
                                (summary.previousHasNoCloseRow ? "沒有收起的紀錄（可能異常結束，或在密碼欄收起）" : "正常收起") as NSString,
                                end.snapshot.physFootprintMB))
                        .font(.caption2.monospacedDigit().weight(summary.previousHasNoCloseRow ? .semibold : .regular))
                        .accessibilityIdentifier("flightRecorderPreviousEndLabel")
                }
                Text(IOSMemoryFlightSummary.columns).font(.caption2.monospaced())
                    .foregroundStyle(.settingsSecondaryText)
                ForEach(Array(entries.suffix(8).enumerated()), id: \.offset) { _, entry in
                    Text(IOSMemoryFlightSummary.row(entry)).font(.caption2.monospaced())
                }
            } else {
                SettingsCaption("尚無紀錄。開著開發者模式使用 Taipo 鍵盤，再回來看")
            }
            Button(copied ? "已複製" : "複製診斷報告") {
                UIPasteboard.general.string = IOSMemoryFlightSummary.report(entries, build: build)
                copied = true
            }
            .disabled(entries.isEmpty)
            .accessibilityIdentifier("copyFlightRecorderReportButton")
            Button("重新整理") { reload() }
                .accessibilityIdentifier("reloadFlightRecorderButton")
            ConfirmedButton(
                title: "清除紀錄", question: "清除紀錄？", verb: "清除", message: "\(entries.count) 筆取樣會全部刪除，無法復原",
                id: "clearFlightRecorderButton") {
                    recorder.clear()
                    reload()
                }
                .disabled(entries.isEmpty)
        } footer: {
            SettingsCaption("只記數字與事件代碼，不記打字內容、按鍵、App 名稱。存在這支手機，最多 200 筆，不上網。關閉開發者模式就停止記錄")
        }
        .onAppear { reload() }
    }

    private func reload() {
        entries = recorder.entries()
        copied = false
    }
}
