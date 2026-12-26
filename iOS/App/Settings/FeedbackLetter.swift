import Foundation

/// Spec 066 Behavior 18: the letter that 「回報問題」 fills in. It is built from five device values and nothing
/// else, so it cannot hold typed text, the personal dictionary, a recording or recognized text. Foundation only:
/// `IOSFeedbackLetterTests` also runs on the Mac.
struct FeedbackLetter: Equatable {
    let version: String
    let build: String
    let system: String
    let hardware: String
    let model: String

    /// `modelTag` is `IOSKey2TextModelVariant.displayTag`; nil when the build has no such model.
    init(version: String, build: String?, system: String, hardware: String, modelTag: String?) {
        self.version = version
        self.build = build ?? "未知"
        self.system = system
        self.hardware = hardware
        // The tag can start with an internal word (「Clean-Room v2p9a-30k」); the version is its last word.
        model = modelTag?.split(separator: " ").last.map(String.init) ?? "未內建"
    }

    var subject: String { "[Taipo 回報] iPhone \(version) (\(build))" }

    var body: String {
        [
            "我打的是：",
            "",
            "我想要的是：",
            "",
            "結果變成：",
            "",
            "（三格可以不填，直接寫問題也可以）",
            "",
            "———",
            "找問題用的資訊，不想附可以刪掉",
            "App 版本：\(version)",
            "建置編號：\(build)",
            "iOS 版本：\(system)",
            "機型：\(hardware)",
            "模型版本：\(model)",
            "",
            "Taipo 沒有自動附上打過的字、個人詞庫、錄音或辨識文字。",
            "信件怎麼處理：taipo.dev/privacy",
        ].joined(separator: "\n")
    }

    /// The same letter for the default mail app (RFC 6068: line breaks are CR LF).
    func mailto(_ recipient: String) -> URL? {
        func encoded(_ text: String) -> String {
            text.replacingOccurrences(of: "\n", with: "\r\n").addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? ""
        }
        return URL(string: "mailto:\(recipient)?subject=\(encoded(subject))&body=\(encoded(body))")
    }

    /// Hands the letter to the default mail app. `open` is the system's; `failed` runs when no app takes the letter.
    func openInMailApp(_ recipient: String, with open: (URL, @escaping (Bool) -> Void) -> Void, failed: @escaping () -> Void) {
        guard let url = mailto(recipient) else { return failed() }
        open(url) { opened in if !opened { failed() } }
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
