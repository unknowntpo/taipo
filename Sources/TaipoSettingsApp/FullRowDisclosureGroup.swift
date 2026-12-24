import SwiftUI

/// Full-row clickable disclosure control for macOS grouped settings forms.
/// Replaces native `DisclosureGroup`, whose hit target in `.formStyle(.grouped)` is limited
/// to the small disclosure chevron.
struct FullRowDisclosureGroup<Content: View>: View {
    let title: String
    private let externalExpanded: Binding<Bool>?
    @State private var ownedExpanded: Bool
    private let content: () -> Content

    init(_ title: String, isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.externalExpanded = isExpanded
        self._ownedExpanded = State(initialValue: isExpanded.wrappedValue)
        self.content = content
    }

    init(_ title: String, initiallyExpanded: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.externalExpanded = nil
        self._ownedExpanded = State(initialValue: initiallyExpanded)
        self.content = content
    }

    var body: some View {
        FullRowDisclosureRow(
            title: title,
            isExpanded: externalExpanded ?? $ownedExpanded,
            content: content
        )
    }
}

struct FullRowDisclosureRow<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Button(action: toggleAnimated) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                        .rotationEffect(.degrees(Self.chevronRotationDegrees(isExpanded: isExpanded)))
                        .frame(width: 12, alignment: .center)
                        .accessibilityHidden(true)
                    Text(title)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .padding(rowInsets)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(rowInsets.negated)  // give back the space, so the title keeps its place and the row its height
            .accessibilityLabel(title)
            .accessibilityValue(Self.accessibilityValue(isExpanded: isExpanded))
            .accessibilityHint(Self.accessibilityHint(isExpanded: isExpanded))
            .accessibilityAddTraits(.isButton)

            if isExpanded {
                // One form row with centred children, like the native DisclosureGroup.
                VStack { content() }
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// Inner margin that a grouped form puts around each row (10 pt, measured on macOS 26). The button takes it
    /// over so the whole row reacts. When expanded, the content starts right below the title, so the bottom stays 0.
    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 10, leading: 10, bottom: isExpanded ? 0 : 10, trailing: 10)
    }

    func toggle(animated: Bool = false) {
        if animated {
            withAnimation(.easeInOut(duration: 0.15)) {
                isExpanded.toggle()
            }
        } else {
            isExpanded.toggle()
        }
    }

    private func toggleAnimated() {
        toggle(animated: !reduceMotion)
    }

    nonisolated static func accessibilityValue(isExpanded: Bool) -> String {
        isExpanded ? "已展開" : "已收合"
    }

    nonisolated static func accessibilityHint(isExpanded: Bool) -> String {
        isExpanded ? "按下以收合" : "按下以展開"
    }

    nonisolated static func chevronRotationDegrees(isExpanded: Bool) -> Double {
        isExpanded ? 90 : 0
    }
}

private extension EdgeInsets {
    var negated: EdgeInsets { EdgeInsets(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing) }
}
