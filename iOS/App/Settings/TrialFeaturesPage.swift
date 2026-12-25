import SwiftUI
import TaipoIME
import TaipoIOSShared

/// 「試用功能」 (EXP-TRIAL-1P1, Spec 057 Behavior 13): one switch per trial feature. The keyboard
/// reads them from the App Group on its next settings reload.
struct TrialFeaturesPage: View {
    /// Put related trials together first, then use the shared order in its own order, so a new feature gets a row by itself.
    private static let first: [GboardTrialFeature] = [.segmentPrefixCommit, .punctuationStays]
    static let order: [GboardTrialFeature] = first + GboardTrialFeature.allCases.filter { !first.contains($0) }

    @Binding var enabled: Set<GboardTrialFeature>
    private let settings = GboardTrialSettings()
    var body: some View {
        Form {
            Section {
                ForEach(Self.order) { feature in
                    Toggle(isOn: Binding(
                        get: { enabled.contains(feature) },
                        set: { on in
                            settings.setEnabled(feature, on)
                            enabled = settings.snapshot
                        }
                    )) {
                        SettingsRowLabel(title: Self.title(feature), caption: Self.caption(feature))
                    }
                    .accessibilityIdentifier("trial-\(feature.rawValue)")
                }
            } footer: {
                SettingsCaption("之後依試用結果保留或移除")
            }
        }
        .navigationTitle(SettingsPage.trial.title)
    }

    /// Short titles; a feature without one uses its shared title.
    static func title(_ feature: GboardTrialFeature) -> String {
        switch feature {
        case .segmentPrefixCommit: "分段上字"
        case .idlePunctuationBar: "常用標點列"
        case .emojiPanel: "表情符號面板"
        case .symbolsAutoReturn: "點標點後返回"
        case .dynamicReturnKey: "Enter 顯示用途"
        case .backspaceSwipeDelete: "刪除鍵左滑"
        default: feature.displayTitle
        }
    }

    private static func caption(_ feature: GboardTrialFeature) -> String? {
        switch feature {
        case .segmentPrefixCommit: "點前段詞先鎖住，選到最後一個字就整句送出"
        case .punctuationStays: "標點留在句子裡，前面的字還能改。按「確認」一次送出"
        case .symbolsAutoReturn: "在符號頁點常用中文標點，回到原本的鍵盤。長按標點滑動時會震動"
        case .dynamicReturnKey: "例如搜尋、前往、傳送"
        case .backspaceSwipeDelete: "中文逐字，英數整串，放開才刪"
        default: nil
        }
    }
}
