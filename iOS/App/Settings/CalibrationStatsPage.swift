import SwiftUI
import TaipoIME
import TaipoIOSShared

/// 「校準統計」 (Spec 059 TC3): both calibrations side by side; switching never clears the other one.
struct CalibrationStatsPage: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            ForEach([SpatialCalibrationVariant.twoZone, .hierarchical], id: \.self) { variant in
                SettingsRowLabel(
                    title: Self.title(variant) + (variant == model.spatialCalibrationVariant ? "・使用中" : ""),
                    caption: Self.format(model.spatialCalibrationTelemetry[variant]))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("spatialTelemetryRow-\(variant.rawValue)")
            }
        } footer: {
            SettingsCaption("各方式只計自己使用中的擊鍵。分歧率是另一個方式判成不同鍵的比例，不是錯字率")
        }
    }

    static func title(_ variant: SpatialCalibrationVariant) -> String {
        variant == .twoZone ? "標準（2 區）" : "進階分層"
    }

    /// Numbers only: `N 擊 · 退格率 X.X% · 分歧率 Y.Y%`.
    static func format(_ t: SpatialCalibrationTelemetry) -> String {
        String(format: "%d 擊 · 退格率 %.1f%% · 分歧率 %.1f%%", t.taps, t.backspaceRate * 100, t.divergenceRate * 100)
    }
}
