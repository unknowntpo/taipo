import SwiftUI
import UIKit
import WebKit

// Spec 037 Behavior 10: the simulator stand-in for Notes. Shows only the length of its text, so
// UI tests never print recognized text. Opening taipotesthost:// focuses the field again.
//
// Spec 062 HX1: `TAIPO_HOST_FIELD` picks the kind of field (`textfield`, the default; `texteditor`;
// `textview`; `uitextfield`). With it set, the host also shows what it holds as marked text, and the UIKit field
// lists the text-input calls it received. `TAIPO_HOST_SECOND` adds a second field of the same kind (HX8). Only fixed test sentences are typed in that mode.
@main
struct TestHostApp: App {
    enum Field: String {
        case textfield, texteditor, textview, plaintextview, uitextfield, searchfield, webinput, webtextarea

        var isWeb: Bool { self == .webinput || self == .webtextarea }
    }

    @State private var text = ""
    @State private var secondText = ""
    @State private var webSelection = ""
    @FocusState private var focused: Bool
    private let hasSecond = ProcessInfo.processInfo.environment["TAIPO_HOST_SECOND"] != nil
    private let fieldName = ProcessInfo.processInfo.environment["TAIPO_HOST_FIELD"]
    private var kind: Field { fieldName.flatMap(Field.init(rawValue:)) ?? .textfield }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                field($text, id: "hostField").focused($focused)
                if hasSecond { field($secondText, id: "hostField2") }
                Text("len \(text.count)").accessibilityIdentifier("hostLen")
                if kind.isWeb {
                    Text(text).accessibilityIdentifier("hostWebText").accessibilityValue(webSelection)
                } else {
                    Button("清除") { text = ""; secondText = "" }.accessibilityIdentifier("hostClear")
                    if fieldName != nil {
                        Button("設定前後文", action: seedContext).accessibilityIdentifier("hostSeed")
                    }
                    if kind == .textview, ProcessInfo.processInfo.environment["TAIPO_HOST_BUSY_MARK"] == "1" {
                        Button("暫停下一次組字") {
                            (UIResponder.currentFirst as? LoggedUITextView)?.stallNextMark = true
                        }.accessibilityIdentifier("hostBusyMark")
                    }
                }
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
                    // HX9d: 傳送 in an app that also closes the keyboard.
                    Button("清除並收起") { text = ""; UIResponder.currentFirst?.resignFirstResponder() }.accessibilityIdentifier("hostClearDone")
                }
                if fieldName != nil { MarkedTextProbe() }
                Spacer()
            }
            .padding()
            .onOpenURL { _ in focused = true }
        }
    }

    private func seedContext() {
        guard let input = UIResponder.currentFirst as? UITextInput,
              let all = input.textRange(from: input.beginningOfDocument, to: input.endOfDocument) else { return }
        text = "早安再見"
        input.replace(all, withText: text)
        if let middle = input.position(from: input.beginningOfDocument, offset: 2) {
            input.selectedTextRange = input.textRange(from: middle, to: middle)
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
        switch kind {
        case .textfield:
            TextField("輸入", text: text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(id)
        case .texteditor:
            TextEditor(text: text)
                .frame(height: 110)
                .border(.secondary)
                .accessibilityIdentifier(id)
        case .textview, .plaintextview:
            LoggedTextView(text: text, id: id, logsInput: fieldName == Field.textview.rawValue)
                .frame(height: 110)
                .border(.secondary)
        case .uitextfield, .searchfield:
            PlainTextField(text: text, id: id, returnKeyType: kind == .searchfield ? .search : .default)
                .frame(height: 44)
                .border(.secondary)
        case .webinput, .webtextarea:
            WebDraftField(text: text, selection: $webSelection, id: id, multiline: kind == .webtextarea)
                .frame(height: 170)
                .border(.secondary)
        }
    }
}

/// A local HTML field with an independent report of the text and caret seen by the page.
private struct WebDraftField: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: String
    let id: String
    let multiline: Bool

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var parent: WebDraftField
        init(_ parent: WebDraftField) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let data = message.body as? [String: Any], let text = data["text"] as? String,
                  let start = data["start"] as? Int, let length = data["length"] as? Int else { return }
            parent.text = text
            parent.selection = "\(start)+\(length)"
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "draftState")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.scrollView.isScrollEnabled = false
        let attributes = "id=\"\(id)\" aria-label=\"\(id)\" autocomplete=\"off\""
        let field = multiline ? "<textarea \(attributes) rows=\"3\"></textarea>" : "<input \(attributes) type=\"text\">"
        view.loadHTMLString("""
            <!doctype html>
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
              body { margin: 8px; font: 17px -apple-system; }
              input, textarea { box-sizing: border-box; display: block; width: 100%; font: inherit; }
              button { margin-top: 8px; min-height: 40px; font: inherit; }
            </style>
            \(field)
            <button id="hostClear" aria-label="hostClear" onclick="seed('', 0)">清除</button>
            <button id="hostSeed" aria-label="hostSeed" onclick="seed('早安再見', 2)">設定前後文</button>
            <script>
              const field = document.getElementById('\(id)');
              function report() {
                window.webkit.messageHandlers.draftState.postMessage({
                  text: field.value, start: field.selectionStart,
                  length: field.selectionEnd - field.selectionStart
                });
              }
              function seed(text, position) {
                field.value = text;
                field.focus();
                field.setSelectionRange(position, position);
                report();
              }
              field.addEventListener('input', report);
              field.addEventListener('select', report);
              field.addEventListener('focus', report);
              document.addEventListener('selectionchange', report);
              report();
            </script>
            """, baseURL: nil)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "draftState")
    }
}

/// What the focused field holds as marked text, read through `UITextInput`.
private struct MarkedTextProbe: View {
    @State private var marked = ""
    @State private var ranges = "-|-"
    @State private var calls = ""
    @State private var sends = 0
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack {
            Text("marked[\(marked)]").accessibilityValue(ranges).accessibilityIdentifier("hostMarked")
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
            if let input {
                func describe(_ range: UITextRange?) -> String {
                    guard let range else { return "-" }
                    let start = input.offset(from: input.beginningOfDocument, to: range.start)
                    return "\(start)+\(input.offset(from: range.start, to: range.end))"
                }
                let report = "\(describe(input.markedTextRange))|\(describe(input.selectedTextRange))"
                if ranges != report { ranges = report }
            } else if ranges != "-|-" {
                ranges = "-|-"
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
    var stallNextMark = false
    /// The probe saw the marked text end. Without an `unmarkText` right before it, UIKit ended it by itself.
    static func markedTextEnded() { calls.append(String(format: "%.0f (marked text ended)", ProcessInfo.processInfo.systemUptime * 1000)) }
    private func log(_ call: String) {
        Self.calls.append(String(format: "%.0f ", ProcessInfo.processInfo.systemUptime * 1000) + call)
    }
    private func stallMarkIfRequested() {
        guard stallNextMark else { return }
        stallNextMark = false
        log("busy mark began")
        Thread.sleep(forTimeInterval: 0.35)
        log("busy mark ended")
    }
    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        log("setMarkedText[\(markedText ?? "")]")
        stallMarkIfRequested()
        super.setMarkedText(markedText, selectedRange: selectedRange)
    }
    override func unmarkText() { log("unmarkText"); if markedTextRange != nil { Self.sends += 1 }; super.unmarkText() }
    override func insertText(_ text: String) { log("insertText[\(text)]"); Self.sends += 1; super.insertText(text) }
    override func deleteBackward() { log("deleteBackward"); super.deleteBackward() }
    override func setAttributedMarkedText(_ markedText: NSAttributedString?, selectedRange: NSRange) {
        log("setAttributedMarkedText[\(markedText?.string ?? "")]")
        stallMarkIfRequested()
        super.setAttributedMarkedText(markedText, selectedRange: selectedRange)
    }
}

private struct LoggedTextView: UIViewRepresentable {
    @Binding var text: String
    let id: String
    let logsInput: Bool

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: LoggedTextView
        init(_ parent: LoggedTextView) { self.parent = parent }
        func textViewDidChange(_ view: UITextView) { parent.text = view.text }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = logsInput ? LoggedUITextView() : UITextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.delegate = context.coordinator
        view.accessibilityIdentifier = id
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
    }
}

private struct PlainTextField: UIViewRepresentable {
    @Binding var text: String
    let id: String
    let returnKeyType: UIReturnKeyType

    final class Coordinator: NSObject {
        var parent: PlainTextField
        init(_ parent: PlainTextField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.returnKeyType = returnKeyType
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
