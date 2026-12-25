import SwiftUI
import TaipoIME
import TaipoIOSShared

/// 「手滑修正」: rescue of near misses and the touch-offset calibration.
struct SlipCorrectionPage: View {
    @ObservedObject var model: AppModel
    let onOpenTouchTest: () -> Void

    private var status: SlipStatus { SlipStatus(model) }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("自動救回按歪的鍵", isOn: $model.softKeyMixEnabled)
                        .accessibilityIdentifier("tryoutSoftKeyMixToggle")
                        .disabled(status.rescueNote != nil)
                    // Outside the disabled switch, so it is not dimmed.
                    if let rescueNote = status.rescueNote {
                        SettingsCaption(rescueNote).accessibilityIdentifier("slipRescueNote")
                    }
                }
                Toggle("適應雙拇指握姿", isOn: $model.gripCalibrationEnabled)
                    .accessibilityIdentifier("gripCalibrationToggle")
                SettingsChoiceRow(
                    title: "校準方式",
                    value: model.spatialCalibrationVariant == .twoZone ? "標準" : "進階分層",
                    note: "進階分層逐列微調落點。兩種方式分開保存",
                    selection: $model.spatialCalibrationVariant,
                    options: [(.twoZone, "標準（2 區）"), (.hierarchical, "進階分層（試用）")])
                    .accessibilityIdentifier("spatialCalibrationVariantPicker")
                    .disabled(!model.gripCalibrationEnabled)
            } footer: {
                SettingsCaption("平常打字不記錄文字，密碼欄停用")
            }
            Section {
                Button("測試觸控落點", action: onOpenTouchTest)
                    .accessibilityIdentifier("openTouchProfilingSandboxButton")
            } footer: {
                SettingsCaption("約 1 分鐘，設計是只記錄測試欄。報告由自己決定寄不寄")
            }
            Section {
                ConfirmedButton(
                    title: "重設個人握姿", question: "重設個人握姿？", verb: "重設", message: "兩種方式學到的落點都會清除，無法復原",
                    id: "resetGripCalibrationButton") { model.resetGripCalibration() }
                    .disabled(model.hasNoGripCalibration)
            }
        }
        .navigationTitle(SettingsPage.slip.title)
    }
}

extension SlipStatus {
    @MainActor init(_ model: AppModel) {
        self.init(rescueSwitch: model.softKeyMixEnabled, hasSoftKeyModel: model.isSoftKeyV3UI, key2TextEnabled: model.key2TextEnabled,
                  developerMode: model.developerModeEnabled, gripCalibration: model.gripCalibrationEnabled)
    }
}
