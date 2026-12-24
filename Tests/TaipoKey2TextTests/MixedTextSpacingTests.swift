import Testing
@testable import TaipoKey2Text

// Spec 084: one space between Chinese characters and English words in model texts (Mac only; pure text rules here).

private func spaced(_ text: String, _ keys: String = "") -> String { Key2TextOutputFilter.spaceMixedText(text, keys: keys) }

@Test("ZS1: exactly one space between a Chinese character and an English word, and a second pass changes nothing", arguments: [
    ("這個bug很難修", "這個 bug 很難修"),
    ("這個 bug很難修", "這個 bug 很難修"),
    ("這個  bug  很難修", "這個 bug 很難修"),
    ("我想看netflix", "我想看 netflix"),
    ("netflix很好看", "netflix 很好看"),
    ("用line傳給我", "用 line 傳給我"),
    ("送出npm後用kubectl看", "送出 npm 後用 kubectl 看"),
    ("我要hello world的檔案", "我要 hello world 的檔案"),
    ("我買iPhone 15", "我買 iPhone 15"),
    ("用gpt4和mp3", "用 gpt4 和 mp3"),
    ("我don't知道", "我 don't 知道"),
    ("用line，再用bug。", "用 line，再用 bug。"),
    ("我想看net", "我想看 net"),
])
func zs1EnglishWords(_ c: (text: String, expected: String)) {
    #expect(spaced(c.text) == c.expected)
    #expect(spaced(c.expected) == c.expected)
}

@Test("ZS2: other ASCII runs keep the model's spacing", arguments: [
    "我買T恤", "我要K歌", "我買3C產品", "我要A4紙", "5G網路", "選a還是b", "k歌",
    "MP3播放", "我買SIM卡", "我要PO文", "NBA球員", "我買USB線", "我有10GB資料",
    "2026年", "我要2026", "第3個",
    "用https://taipo.dev看", "寄到test@example.com了", "打開report_v2.pdf看", "用node.js寫", "v0.1.4版", "用C++寫", "用e-mail寄",
    "bug,很難修", "這(bug)很難", "這（bug）很難", "「bug」",
    "我  CPU", "我  CPU  很貴", "用ab''cd", "用ab\"cd", "用v2'0", "用'ab", "用ab'",
    "su3cl3", "hello world", "你好", "", " ", "這是 A 方案", "我選 a", "更新 CPU 設定",
])
func zs2OtherRuns(_ text: String) {
    #expect(spaced(text) == text)
}

@Test("ZS3: a Space the user typed next to a run stays, on both sides, once", arguments: [
    ("CPU很貴", "CPU cp3ejo4", "CPU 很貴"),
    ("加LINE喔", "ru8 LINE i ", "加 LINE 喔"),
    ("加 LINE喔", "ru8  LINE i ", "加 LINE 喔"),
    ("這是A方案", "5k4g4A z; 04", "這是 A 方案"),
    ("我買3C", "ji3a93 3C", "我買 3C"),
    ("用node.js寫", "m/4node.js vu,3", "用 node.js 寫"),
    ("2026年", "2026 su06", "2026 年"),
    ("用line", "m/4 line", "用 line"),
    // The first Space after `ru8` is the first tone of 加, no gap.
    ("加LINE", "ru8 LINE", "加LINE"),
    ("喝CPU", "ck CPU", "喝CPU"),
    ("喝CPU", "ck  CPU", "喝 CPU"),
    // `a` stands twice in the keys: which one is the letter is unknown.
    ("嗎a還是", "a87a c96g4", "嗎a還是"),
    ("我買T恤", "ji3a93Tvm4", "我買T恤"),
    ("我買T恤", "", "我買T恤"),
])
func zs3TypedSpaces(_ c: (text: String, keys: String, expected: String)) {
    #expect(spaced(c.text, c.keys) == c.expected)
    #expect(spaced(c.expected, c.keys) == c.expected)
}

@Test("ZS10: the last typed run stays as the model wrote it while it may be Zhuyin without its tone", arguments: [
    ("今天天氣vu", "rup wu0 wu0 fu4vu", "今天天氣vu"),
    ("今天天氣 vu", "rup wu0 wu0 fu4vu", "今天天氣 vu"),
    ("vu的vu", "vu2k7vu", "vu 的vu"),
    ("去vu ", "fm4vu ", "去 vu "),
    ("去vu的", "fm4vu2k7", "去 vu 的"),
    ("去vu", "fm4vv", "去 vu"),
    ("我想看net", "ji3vu;3d04net", "我想看 net"),
])
func zs10UnfinishedZhuyin(_ c: (text: String, keys: String, expected: String)) {
    #expect(Key2TextOutputFilter.spaceMixedText(c.text, keys: c.keys, isSyllable: { $0 == "vu" }) == c.expected)
}

private struct Boundary: CustomTestStringConvertible {
    let text: String, keys: String, before: String, expected: Bool?, endsDraft: Bool
    init(_ text: String, _ keys: String, after before: String, _ expected: Bool?, endsDraft: Bool = true) {
        self.text = text
        self.keys = keys
        self.before = before
        self.expected = expected
        self.endsDraft = endsDraft
    }
    var testDescription: String { "\(before)|\(keys) \(text)" }
}

@Test("ZS11: what stands between a Chinese word and the text after it", arguments: [
    Boundary("CPU", "CPU", after: "k ", nil), Boundary("CPU", "CPU", after: "  ", true), Boundary("CPU", "CPU", after: "3 ", true),
    Boundary("CPU", " CPU", after: "u3", true), Boundary("CPU", " CPU", after: "k ", true), Boundary("CPU", " CPU", after: "ck", nil),
    Boundary("CPU很貴", "CPU cp3ejo4", after: "k ", true), Boundary("CPU 很貴", "CPU cp3ejo4", after: "k ", true),
    Boundary("CPU很貴", "CPUcp3ejo4", after: "k ", false), Boundary("CPU很貴", " CPUcp3ejo4", after: "u3", true),
    Boundary("T恤", "Tvm4", after: "93", false), Boundary("T", "T", after: "93", nil),
    Boundary("vu", "vu", after: "k ", false), Boundary("vu", "vu", after: "3 ", true), Boundary("vu", "vu", after: "k ", true, endsDraft: false),
    Boundary("bug", "bug", after: "k7", true), Boundary("bug很難修", "bug cp3s06vu. ", after: "k7", true),
    Boundary("5", "5", after: "k ", nil), Boundary("2026年", "2026su06", after: "l4", false),
    Boundary("很好", "cp3cl3", after: "3 ", nil), Boundary("，bug", "<bug", after: "3 ", nil), Boundary("", "", after: "", nil),
])
private func zs11SpaceBefore(_ c: Boundary) {
    #expect(Key2TextOutputFilter.spaceBefore(c.text, keys: c.keys, before: c.before, endsDraft: c.endsDraft,
                                             isSyllable: { ["vu", "5"].contains($0) }) == c.expected)
}

@Test("ZS3: the Space before the keys counts when it is a gap", arguments: [
    ("CPUcp3ejo4", "  ", "CPU 很貴"), ("CPUcp3ejo4", "3 ", "CPU 很貴"), ("CPUcp3ejo4", "k ", "CPU很貴"), (" CPUcp3ejo4", "u3", "CPU 很貴"),
])
func zs3GapBeforeTheKeys(_ c: (keys: String, before: String, expected: String)) {
    #expect(Key2TextOutputFilter.spaceMixedText("CPU很貴", keys: c.keys, before: c.before) == c.expected)
}

@Test("ZS5: the form without mixed spaces drops only the spaces between Chinese and ASCII", arguments: [
    ("用 line", "用line"), ("這個  bug 很難修", "這個bug很難修"), ("我要 hello world 的", "我要hello world的"),
    ("bug ", "bug "), (" bug", " bug"), ("用line", "用line"), ("好 ，bug", "好 ，bug"),
])
func zs5SameForm(_ c: (text: String, form: String)) {
    #expect(Key2TextOutputFilter.withoutMixedSpaces(c.text) == c.form)
}
