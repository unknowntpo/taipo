import SwiftUI

/// 「試打」: one box for the real Taipo keyboard, and sentences to type.
struct TryOutPage: View {
    @ObservedObject var model: AppModel
    @Binding var draft: String
    @Binding var cursor: VoiceResultCursor
    let isVoiceSessionActive: Bool
    let onBackToSession: () -> Void
    @FocusState private var isEditing: Bool

    static let featured = ["謝謝你幫忙處理這件事真的幫大忙了", "請幫我把 branch 合併到 main", "剛剛在路上遇到一個超可愛的柴犬"]

    static let examples: [(category: String, phrase: String, note: String)] = [
        ("脆上日常＆中英混打", "剛剛滑 Threads 看到這個笑死", "免切鍵盤直接出大寫 Threads"),
        ("脆上日常＆中英混打", "今天真的超 chill 下班直接去喝咖啡", "日常口語＋英文零切換"),
        ("脆上日常＆中英混打", "這個 weekend 終於可以好好放空了", "注音頁直接輸入英文單字"),
        ("脆上日常＆中英混打", "下班前要開個 meeting 好想直接回家", "職場中英夾雜連打免切換"),
        ("脆上日常＆中英混打", "我晚點傳 IG 連結給你", "社群常用英文縮寫自然夾雜"),
        ("脆上日常＆中英混打", "等一下傳 LINE 跟你說地點", "日常聯絡中英混打"),
        ("台灣口語＆懶人免聲調", "買完這杯珍奶我明天開始減肥", "試試整句少打或不打聲調"),
        ("台灣口語＆懶人免聲調", "昨天熬夜追劇今天整個大睡過頭", "口語長句整句自然斷詞"),
        ("台灣口語＆懶人免聲調", "今天天氣這麼好超想請假出去玩", "日常口語連打自動選字"),
        ("台灣口語＆懶人免聲調", "剛剛在路上遇到一個超可愛的柴犬", "長句同音字自動判斷"),
        ("41 鍵快打手滑挑戰", "謝謝你幫忙處理這件事真的幫大忙了", "故意壓鍵帽邊緣測軟鍵容錯"),
        ("41 鍵快打手滑挑戰", "下班要不要順路去吃那家新開的拉麵", "雙拇指快打連打測試"),
        ("工程師日常", "請幫我把 branch 合併到 main", "常用 git 術語免切換"),
        ("工程師日常", "在 iPhone 上跑 TestFlight 測試", "大小寫駝峰專有名詞保留"),
    ]

    var body: some View {
        Form {
            Section {
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("切換到 Taipo 鍵盤試打")
                            .foregroundStyle(.settingsSecondaryText)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextEditor(text: $draft)
                        .contentMargins(.top, nil, for: .scrollContent)
                        .frame(minHeight: 120)
                        .focused($isEditing)
                        // SwiftUI and the tap set the cursor when the editing begins, so this comes after
                        // them, and before the keyboard is up and inserts the result.
                        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { note in
                            guard let editor = note.object as? UITextView, let session = model.pendingVoiceSession else { return }
                            DispatchQueue.main.async {
                                guard isEditing, cursor.movesToEnd(pending: session) else { return }
                                editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
                            }
                        }
                        // The editor insets its text by 5 pt.
                        .padding(.horizontal, -5)
                        .accessibilityLabel("試打，切換到 Taipo 鍵盤")
                        .accessibilityIdentifier("tryField")
                }
                .fullWidthRowDivider()
                Button("清除") { draft = "" }
                    .disabled(draft.isEmpty)
            } footer: {
                SettingsCaption("字數：\(draft.count)")
            }
            VoiceNoticeSection(model: model, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: onBackToSession)
            Section {
                ForEach(Self.featured, id: \.self) { Text($0) }
                DisclosureGroup("全部範例（\(Self.examples.count) 句）") {
                    ForEach(Self.examples, id: \.phrase) { item in
                        SettingsRowLabel(title: item.phrase, caption: "\(item.category)：\(item.note)")
                            .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                SettingsCaption("試打範例")
            }
        }
        .navigationTitle(SettingsPage.tryOut.title)
    }
}
