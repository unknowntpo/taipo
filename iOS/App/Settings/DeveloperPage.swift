import SwiftUI
import TaipoIOSShared

/// 「開發者選項」: trial looks, the model, and numbers. Shown only with the developer switch on.
struct DeveloperPage: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                SettingsChoiceRow(
                    title: "英文小字顏色", value: model.englishLegendStyle.displayTitle, selection: $model.englishLegendStyle,
                    options: IOSEnglishLegendStyle.allCases.map { ($0, $0.displayTitle) })
                    .accessibilityIdentifier("englishLegendStylePicker")
                SettingsChoiceRow(
                    title: "注音鍵排列", value: model.zhuyinLayoutAlignment.displayTitle, selection: $model.zhuyinLayoutAlignment,
                    options: IOSZhuyinLayoutAlignment.allCases.map { ($0, $0.displayTitle) })
                    .accessibilityIdentifier("zhuyinLayoutAlignmentPicker")
                page("空白鍵手感") { SpacebarFeelSection(settings: model.key2TextSettings) }
            } header: {
                SettingsCaption("手感實驗")
            }
            Section {
                Toggle("Key2Text 整句模型", isOn: $model.key2TextEnabled)
                    .accessibilityIdentifier("key2TextToggle")
                Toggle(isOn: $model.enKey2TextEnabled) {
                    SettingsRowLabel(title: "英文鍵盤容錯", caption: "Return 送出修正結果；密碼欄直接輸入")
                }
                .accessibilityIdentifier("enKey2TextToggle")
                .disabled(!model.key2TextEnabled)
                SettingsChoiceRow(
                    title: "候選搜尋寬度", value: "\(model.key2TextBeamSize)", selection: $model.key2TextBeamSize,
                    options: [(1, "1：只出 1 句（對照）"), (2, "2：停頓出前 2 句（預設）")])
                    .accessibilityIdentifier("beamSizePicker")
                    .disabled(!model.key2TextEnabled)
                // Only in a build that bundles more than one model (TAIPO_BUNDLE_V5_EXP=1).
                if model.bundledModelVariants.count > 1 {
                    SettingsChoiceRow(
                        title: "整句模型版本", value: model.modelVariant.displayTag,
                        note: "鍵盤先釋放目前的模型再載入另一個，兩個模型不會同時在記憶體",
                        selection: $model.modelVariant,
                        options: model.bundledModelVariants.map {
                            ($0, $0 == .defaultVariant ? "\($0.displayTag)（預設）" : "\($0.displayTag)（實驗）")
                        })
                        .accessibilityIdentifier("modelVariantPicker")
                }
            } header: {
                SettingsCaption("模型")
            }
            Section {
                page("引擎狀態") { EngineStatusPage(model: model) }
                page("校準統計") { CalibrationStatsPage(model: model) }
                page("記憶體取樣紀錄") { MemoryFlightRecorderPage() }
            } header: {
                SettingsCaption("診斷")
            }
            #if TAIPO_UITEST
            TestSupportSection()
            #endif
        }
        .navigationTitle(SettingsPage.developer.title)
    }

    private func page(_ title: String, @ViewBuilder _ content: @escaping () -> some View) -> some View {
        NavigationLink {
            Form { content() }.navigationTitle(title)
        } label: {
            SettingsRowLabel(title: title)
        }
    }
}
