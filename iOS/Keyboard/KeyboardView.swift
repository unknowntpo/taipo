import SwiftUI
import TaipoCore
import TaipoIME
import TaipoVoiceIPC
import UIKit

/// Dachen keyboard: each key shows its Zhuyin symbol and the key it types (Spec 009), plus the
/// voice key 「說」 (Spec 037 Behavior 3, 4).
struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    weak var controller: UIInputViewController?

    private let spacing: CGFloat = 5

    var body: some View {
        VStack(spacing: 0) {
            CandidateBar(model: model)
            VStack(spacing: 9) {
                ForEach(Array(KeyboardLayout.rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: spacing) {
                        ForEach(row, id: \.self) { key in
                            KeyButton(top: Layout.zhuyinSymbol(for: key) ?? String(key), bottom: String(key)) {
                                model.press(.char(key))
                            }
                            .accessibilityIdentifier("key-\(key)")
                        }
                    }
                }
                HStack(spacing: spacing) {
                    if controller?.needsInputModeSwitchKey ?? true {
                        GlobeKey(controller: controller).frame(width: 44)
                    }
                    // OD17: while a recording is live the key stops it.
                    KeyButton(top: model.recordingLive ? "停" : "說",
                              bottom: model.recordingLive ? "停止" : "語音") { model.voiceKey() }
                        .frame(width: 52)
                        .accessibilityIdentifier("voiceKey")
                    KeyButton(top: "ˉ 空白", bottom: "一聲／送出", wide: true) { model.press(.space) }
                    SystemKey(symbol: "delete.left") { model.press(.backspace) }.frame(width: 52)
                    SystemKey(symbol: "return") { model.press(.enter) }.frame(width: 60)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 8)
        }
        .frame(height: KeyboardMetrics.height)
        .background(Color(uiColor: .systemGray5))
    }
}

struct CandidateBar: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if !model.status.isEmpty {
                    Text(model.status).font(.footnote).foregroundStyle(.red)
                }
                if let text = model.bannerText {
                    Text(text).font(.footnote).foregroundStyle(.orange).lineLimit(2)
                        .accessibilityIdentifier("voiceBanner")
                }
                if model.banner == .insertResult {
                    Button("插入語音結果") { model.insertResult() }
                        .font(.footnote.bold())
                        .accessibilityIdentifier("insertResult")
                }
                ForEach(Array(model.candidates.enumerated()), id: \.offset) { index, text in
                    Button { model.tap(index) } label: {
                        Text(text)
                            .font(.system(size: 19, weight: index == 0 ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(index == 0 ? Color(uiColor: .systemBackground) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("candidate-\(index)")
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 44)
    }
}

struct KeyButton: View {
    let top: String
    let bottom: String
    var wide = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(top).font(.system(size: wide ? 15 : 19))
                Text(bottom).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 6))
            .shadow(color: .black.opacity(0.25), radius: 0, y: 1)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

struct SystemKey: View {
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Color(uiColor: .systemGray3), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

/// The 🌐 key: UIKit's input-mode list needs a real UIView and touch events.
struct GlobeKey: UIViewRepresentable {
    weak var controller: UIInputViewController?

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "globe"), for: .normal)
        button.tintColor = .label
        button.backgroundColor = .systemGray3
        button.layer.cornerRadius = 6
        if let controller {
            button.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
        }
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {}
}
