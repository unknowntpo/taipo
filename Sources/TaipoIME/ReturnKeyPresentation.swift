/// Spec 057: the bottom-right action changes its content and emphasis while keeping the same key.
public struct ReturnKeyPresentation: Equatable, Sendable {
    public enum FieldAction: Equatable, Sendable {
        case search
        case labeled(String)

        var label: String {
            switch self {
            case .search: "搜尋"
            case let .labeled(title): title
            }
        }
    }

    public enum Content: Equatable, Sendable {
        case symbol(String, points: Int)
        case text(String)
    }

    public let content: Content
    public let usesAccent: Bool
    public let accessibilityLabel: String

    public init(composing: Bool, action: FieldAction?, showsFieldAction: Bool) {
        if composing {
            content = .symbol("checkmark", points: 17)
            usesAccent = true
            accessibilityLabel = "確認"
        } else if showsFieldAction, let action {
            switch action {
            case .search: content = .symbol("magnifyingglass", points: 17)
            case let .labeled(title): content = .text(title)
            }
            usesAccent = true
            accessibilityLabel = action.label
        } else {
            content = .symbol("return", points: 16)
            usesAccent = false
            accessibilityLabel = action?.label ?? "換行"
        }
    }
}
