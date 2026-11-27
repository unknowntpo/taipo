import SwiftUI

// Spec 037 Behavior 10: the simulator stand-in for Notes. Shows only the length of its text, so
// UI tests never print recognized text. Opening taipotesthost:// focuses the field again.
@main
struct TestHostApp: App {
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                TextField("輸入", text: $text, axis: .vertical)
                    .focused($focused)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("hostField")
                Text("len \(text.count)").accessibilityIdentifier("hostLen")
                Button("清除") { text = "" }.accessibilityIdentifier("hostClear")
                Spacer()
            }
            .padding()
            .onOpenURL { _ in focused = true }
        }
    }
}
