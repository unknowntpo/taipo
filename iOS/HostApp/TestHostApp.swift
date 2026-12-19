import SwiftUI
import UIKit

// Spec 037 Behavior 10: the simulator stand-in for Notes. Shows only the length of its text, so
// UI tests never print recognized text. Opening taipotesthost:// focuses the field again.
//
// Spec 062 HX1: `TAIPO_HOST_FIELD` picks the kind of field (`textfield`, the default; `texteditor`;
// `textview`; `uitextfield`). With it set, the host also shows what it holds as marked text, and the UIKit field
// lists the text-input calls it received. `TAIPO_HOST_SECOND` adds a second field of the same kind (HX8). Only fixed test sentences are typed in that mode.
@main
struct TestHostApp: App {
    enum Field: String { case textfield, texteditor, textview, uitextfield }

    @State private var text = ""
    @State private var secondText = ""
    @FocusState private var focused: Bool
    private let hasSecond = ProcessInfo.processInfo.environment["TAIPO_HOST_SECOND"] != nil
    private let fieldName = ProcessInfo.processInfo.environment["TAIPO_HOST_FIELD"]

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                field($text, id: "hostField").focused($focused)
                if hasSecond { field($secondText, id: "hostField2") }
                Text("len \(text.count)").accessibilityIdentifier("hostLen")
                Button("清除") { text = ""; secondText = "" }.accessibilityIdentifier("hostClear")
                if hasSecond {
                    // HX8: the focus goes to the second field by itself, so that a key can fall into the move.
                    HStack(spacing: 2) {
                        ForEach(Array(stride(from: 300, through: 660, by: 40)), id: \.self) { delay in
                            Button("\(delay)") {
                                DispatchQueue.main.asyncAfter(deadline: .now() + Double(delay) / 1000) { Self.focusSecondField() }
                            }
                            .font(.system(size: 10)).frame(width: 32, height: 24).accessibilityIdentifier("hostMove\(delay)")
                        }
                    }
                    Button("收起鍵盤") { UIResponder.currentFirst?.resignFirstResponder() }.accessibilityIdentifier("hostDone")
                }
                if fieldName != nil { MarkedTextProbe() }
                Spacer()
            }
            .padding()
            .onOpenURL { _ in focused = true }
        }
    }

    private static func focusSecondField() {
        func inputs(in view: UIView) -> [UIView] {
            (view is UITextView || view is UITextField ? [view] : []) + view.subviews.flatMap(inputs)
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows }.joined()
        let fields = windows.flatMap { inputs(in: $0) }
        if fields.count > 1 { fields[1].becomeFirstResponder() }
    }

    @ViewBuilder private func field(_ text: Binding<String>, id: String) -> some View {
        switch fieldName.flatMap(Field.init(rawValue:)) ?? .textfield {
        case .textfield:
            TextField("輸入", text: text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(id)
        case .texteditor:
            TextEditor(text: text)
                .frame(height: 110)
                .border(.secondary)
                .accessibilityIdentifier(id)
        case .textview:
            LoggedTextView(text: text, id: id)
                .frame(height: 110)
                .border(.secondary)
        case .uitextfield:
            PlainTextField(text: text, id: id)
                .frame(height: 44)
                .border(.secondary)
        }
    }
}

/// What the focused field holds as marked text, read through `UITextInput`.
private struct MarkedTextProbe: View {
    @State private var marked = ""
    @State private var calls = ""
    @State private var sends = 0
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack {
            Text("marked[\(marked)]").accessibilityIdentifier("hostMarked")
            Text("sends \(sends)").accessibilityIdentifier("hostSends")
            Text(calls).font(.system(size: 7)).accessibilityIdentifier("hostCalls")
        }
        .onReceive(tick) { _ in
            let input = UIResponder.currentFirst as? UITextInput
            let now = input.map { field in field.markedTextRange.flatMap { field.text(in: $0) } ?? "" } ?? "no focused field"
            if now != marked {
                if now.isEmpty { LoggedUITextView.markedTextEnded() }
                marked = now
            }
            let log = LoggedUITextView.calls.suffix(40).joined(separator: "\n")
            if log != calls { calls = log }
            if LoggedUITextView.sends != sends { sends = LoggedUITextView.sends }
        }
    }
}

private extension UIResponder {
    private static weak var found: UIResponder?
    static var currentFirst: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(reportFirst), to: nil, from: nil, for: nil)
        return found
    }
    @objc func reportFirst() { UIResponder.found = self }
}

/// A plain UIKit field that lists the calls the keyboard's proxy makes on it.
final class LoggedUITextView: UITextView {
    static var calls: [String] = []
    /// Times text became final: marked text finished, or text inserted. Every call counts, also one past `calls`' last 40.
    static var sends = 0
    /// The probe saw the marked text end. Without an `unmarkText` right before it, UIKit ended it by itself.
    static func markedTextEnded() { calls.append(String(format: "%.0f (marked text ended)", ProcessInfo.processInfo.systemUptime * 1000)) }
    private func log(_ call: String) {
        Self.calls.append(String(format: "%.0f ", ProcessInfo.processInfo.systemUptime * 1000) + call)
    }
    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        log("setMarkedText[\(markedText ?? "")]")
        super.setMarkedText(markedText, selectedRange: selectedRange)
    }
    override func unmarkText() { log("unmarkText"); if markedTextRange != nil { Self.sends += 1 }; super.unmarkText() }
    override func insertText(_ text: String) { log("insertText[\(text)]"); Self.sends += 1; super.insertText(text) }
    override func deleteBackward() { log("deleteBackward"); super.deleteBackward() }
    override func setAttributedMarkedText(_ markedText: NSAttributedString?, selectedRange: NSRange) {
        log("setAttributedMarkedText[\(markedText?.string ?? "")]")
        super.setAttributedMarkedText(markedText, selectedRange: selectedRange)
    }
}

private struct LoggedTextView: UIViewRepresentable {
    @Binding var text: String
    let id: String

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: LoggedTextView
        init(_ parent: LoggedTextView) { self.parent = parent }
        func textViewDidChange(_ view: UITextView) { parent.text = view.text }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> LoggedUITextView {
        let view = LoggedUITextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.delegate = context.coordinator
        view.accessibilityIdentifier = id
        return view
    }
    func updateUIView(_ view: LoggedUITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
    }
}

private struct PlainTextField: UIViewRepresentable {
    @Binding var text: String
    let id: String

    final class Coordinator: NSObject {
        var parent: PlainTextField
        init(_ parent: PlainTextField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.accessibilityIdentifier = id
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .editingChanged)
        return field
    }
    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if (field.text ?? "") != text { field.text = text }
    }
}
