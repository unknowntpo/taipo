import Testing
import TaipoIME

@Test("GT4: the four Return appearances use the icon or action text and speak the action")
func returnKeyPresentation() {
    let confirm = ReturnKeyPresentation(composing: true, action: .search, showsFieldAction: true)
    #expect(confirm.content == .symbol("checkmark", points: 17))
    #expect(confirm.usesAccent)
    #expect(confirm.accessibilityLabel == "確認")

    let search = ReturnKeyPresentation(composing: false, action: .search, showsFieldAction: true)
    #expect(search.content == .symbol("magnifyingglass", points: 17))
    #expect(search.usesAccent)
    #expect(search.accessibilityLabel == "搜尋")

    let send = ReturnKeyPresentation(composing: false, action: .labeled("傳送"), showsFieldAction: true)
    #expect(send.content == .text("傳送"))
    #expect(send.usesAccent)
    #expect(send.accessibilityLabel == "傳送")

    let newline = ReturnKeyPresentation(composing: false, action: nil, showsFieldAction: true)
    #expect(newline.content == .symbol("return", points: 16))
    #expect(!newline.usesAccent)
    #expect(newline.accessibilityLabel == "換行")

    for (action, expected) in [(ReturnKeyPresentation.FieldAction.search, "搜尋"), (.labeled("前往"), "前往"), (.labeled("傳送"), "傳送")] {
        let hidden = ReturnKeyPresentation(composing: false, action: action, showsFieldAction: false)
        #expect(hidden.content == .symbol("return", points: 16))
        #expect(!hidden.usesAccent)
        #expect(hidden.accessibilityLabel == expected)
    }
    for presentation in [confirm, search, send, newline] {
        #expect(!presentation.accessibilityLabel.contains("放大鏡"))
        #expect(!presentation.accessibilityLabel.contains("按鈕"))
    }
}
