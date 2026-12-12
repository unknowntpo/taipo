import SwiftUI
import TaipoIME

/// Spec 051 Behavior 6: the segment panel's bottom bar, `返回鍵盤` · `刪除這詞` · `確認送出`.
/// Every button gets a fixed width from `SegmentEditActionBarGeometry` (0.3 · 0.3 · 0.4), so no
/// button can be squeezed to zero width (a `layoutPriority` on `確認送出` once did that at 420 pt).
/// Lives in `TaipoIOSShared` so the iOS unit tests can lay it out.
public struct SegmentEditActionBar: View {
    public struct Colors {
        public let normalBackground: Color
        public let normalForeground: Color
        public let prominentBackground: Color
        public let prominentForeground: Color

        public init(normalBackground: Color, normalForeground: Color,
                    prominentBackground: Color, prominentForeground: Color) {
            self.normalBackground = normalBackground
            self.normalForeground = normalForeground
            self.prominentBackground = prominentBackground
            self.prominentForeground = prominentForeground
        }
    }

    public static let cancelID = "segmentEditCancel"
    public static let deleteID = "segmentEditDelete"
    public static let commitID = "segmentEditCommit"

    let colors: Colors
    let canDelete: Bool
    let onCancel: () -> Void
    let onDelete: () -> Void
    let onCommit: () -> Void
    /// Test hook: the laid-out width of each button, keyed by accessibility identifier.
    let onButtonWidths: (([String: CGFloat]) -> Void)?

    public init(colors: Colors, canDelete: Bool, onCancel: @escaping () -> Void, onDelete: @escaping () -> Void,
                onCommit: @escaping () -> Void, onButtonWidths: (([String: CGFloat]) -> Void)? = nil) {
        self.colors = colors
        self.canDelete = canDelete
        self.onCancel = onCancel
        self.onDelete = onDelete
        self.onCommit = onCommit
        self.onButtonWidths = onButtonWidths
    }

    public var body: some View {
        GeometryReader { geo in
            let widths = SegmentEditActionBarGeometry.buttonWidths(forKeyboardWidth: Double(geo.size.width)).map { CGFloat($0) }
            HStack(spacing: CGFloat(SegmentEditActionBarGeometry.spacing)) {
                button("返回鍵盤", id: Self.cancelID, width: widths[0], prominent: false, action: onCancel)
                button("刪除這詞", id: Self.deleteID, width: widths[1], prominent: false, action: onDelete)
                    .disabled(!canDelete)
                button("確認送出", id: Self.commitID, width: widths[2], prominent: true, action: onCommit)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: CGFloat(SegmentEditActionBarGeometry.height))
        .onPreferenceChange(ActionButtonWidthsKey.self) { widths in onButtonWidths?(widths) }
    }

    private func button(_ title: String, id: String, width: CGFloat, prominent: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: prominent ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(prominent ? colors.prominentForeground : colors.normalForeground)
                .frame(width: width, height: CGFloat(SegmentEditActionBarGeometry.buttonHeight))
                .background(prominent ? colors.prominentBackground : colors.normalBackground,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: width)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: ActionButtonWidthsKey.self, value: [id: proxy.size.width])
        })
        .accessibilityIdentifier(id)
    }
}

private struct ActionButtonWidthsKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}
