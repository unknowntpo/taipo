import SwiftUI
import TaipoIOSShared

// EXP-TRIAL-1P1 — Spec 057 Behavior 10: a light emoji panel. System font glyphs in a `LazyVGrid`,
// a static catalog (no images, no emoji data files), recents in the keyboard's own defaults.

enum EmojiCatalog {
    struct Category: Identifiable, Equatable {
        let id: String
        let title: String
        let symbol: String
        let emoji: [String]
    }

    // The newest emoji are written as escapes: the public-sync gate runs an older Unicode table and would take
    // this file for a binary one.
    static let categories: [Category] = [
        Category(id: "faces", title: "表情", symbol: "face.smiling", emoji: split(
            "😀😃😄😁😆😅😂🤣🥲😊😇🙂🙃😉😌😍🥰😘😗😙😚😋😛😝😜🤪🤨🧐🤓😎🥸🤩🥳😏😒😞😔😟😕🙁😣😖😫😩🥺😢😭😤😠😡🤬🤯😳🥵🥶😱😨😰😥😓🤗🤔\u{1FAE3}🤭\u{1FAE2}🤫🤥😶😐😑😬🙄😯😦😧😮😲🥱😴🤤😪😵🤐🥴🤢🤮🤧😷🤒🤕")),
        Category(id: "hands", title: "手勢", symbol: "hand.wave", emoji: split(
            "👋🤚🖐✋🖖👌🤌🤏✌️🤞\u{1FAF0}🤟🤘🤙👈👉👆👇☝️👍👎✊👊🤛🤜👏🙌\u{1FAF6}👐🤲🤝🙏✍️💪🦾\u{1FAE1}")),
        Category(id: "hearts", title: "愛心", symbol: "heart", emoji: split(
            "❤️🧡💛💚💙💜🖤🤍🤎💔❤️‍🔥❣️💕💞💓💗💖💘💝💟♥️💋💯✨🌟⭐️🔥🎉🎊")),
        Category(id: "objects", title: "物件", symbol: "lightbulb", emoji: split(
            "📱💻⌨️🖥🖨📷🎧🎮⏰📌📎✏️📝📚📖💼🎁🎈🛒💡🔑🔒🧸☕️🍵🧋🍺🍰🍕🍜🍣🍚🍎🍓🚗🚌🚇✈️🏠🏢⛰🌧☀️🌙⛱")),
        Category(id: "animals", title: "動物", symbol: "pawprint", emoji: split(
            "🐶🐱🐭🐹🐰🦊🐻🐼🐨🐯🦁🐮🐷🐸🐵🙈🙉🙊🐔🐧🐦🐤🦆🦉🐺🐴🦄🐝🦋🐌🐞🐢🐍🐙🐠🐟🐬🐳🦈🐘🦒🐿🦔🌸🌷🌹🌻🍀🌲")),
        Category(id: "symbols", title: "符號", symbol: "number", emoji: split(
            "✅☑️✔️❌⭕️❗️❓‼️⁉️⚠️🚫💤💢💬💭🗯🔔🔕🎵🎶➕➖✖️➗♾💲💱©️®️™️🔝🆗🆕🆒🆓🔴🟠🟡🟢🔵🟣⚫️⚪️⬆️⬇️⬅️➡️🔄")),
    ]

    static let recentsKey = "ios.trial1p1.recentEmoji"
    static let recentsLimit = 28

    private static func split(_ string: String) -> [String] { string.map(String.init) }
}

/// Recents in the keyboard's own `UserDefaults.standard` (no Full Access needed).
@MainActor
final class EmojiRecents: ObservableObject {
    @Published private(set) var items: [String]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.stringArray(forKey: EmojiCatalog.recentsKey) ?? []
    }

    func record(_ emoji: String) {
        var next = items.filter { $0 != emoji }
        next.insert(emoji, at: 0)
        if next.count > EmojiCatalog.recentsLimit { next.removeLast(next.count - EmojiCatalog.recentsLimit) }
        items = next
        defaults.set(next, forKey: EmojiCatalog.recentsKey)
    }

    func clear() {
        items = []
        defaults.removeObject(forKey: EmojiCatalog.recentsKey)
    }
}

struct LightweightEmojiPanel: View {
    @ObservedObject var recents: EmojiRecents
    let colorScheme: ColorScheme
    /// The page under the panel: closing it shows that page again.
    let returnsTo: KeyboardPage
    let opaqueKeyboardCompatibility: Bool
    /// Writes the emoji and records it: only the keyboard knows whether the field is a password field.
    let onEmoji: (String) -> Void
    let onBackspace: () -> Void
    let onClose: () -> Void

    @State private var categoryID: String
    /// What 「最近使用」 shows. A tap is recorded but moves nothing under the finger: the new order shows when the panel
    /// opens again or the user comes back from another tab.
    @State private var recentOrder: [String]

    init(recents: EmojiRecents, colorScheme: ColorScheme, returnsTo: KeyboardPage = .zhuyin, initialCategoryID: String = "recent",
         opaqueKeyboardCompatibility: Bool = false,
         onEmoji: @escaping (String) -> Void, onBackspace: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.recents = recents
        self.colorScheme = colorScheme
        self.returnsTo = returnsTo
        self.opaqueKeyboardCompatibility = opaqueKeyboardCompatibility
        self.onEmoji = onEmoji
        self.onBackspace = onBackspace
        self.onClose = onClose
        _categoryID = State(initialValue: initialCategoryID)
        _recentOrder = State(initialValue: recents.items)
    }
    private var palette: DraftRailPalette { DraftRailPalette(colorScheme: colorScheme) }
    /// Spec 037 IV74: invisible 1/255 black fill keeps transparent emoji controls hit-testable on remote keyboards.
    static var transparentHitFill: Color { Color.black.opacity(1.0 / 255.0) }

    static func returnTitle(to page: KeyboardPage) -> String {
        switch page {
        case .zhuyin: "注"
        case .english: "ABC"
        case .symbols1: "123"
        case .symbols2: "#+="
        }
    }

    static func returnLabel(to page: KeyboardPage) -> String {
        switch page {
        case .zhuyin: "回到注音鍵盤"
        case .english: "回到英文鍵盤"
        case .symbols1, .symbols2: "回到數字符號"
        }
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 8)

    private var shown: [String] {
        if categoryID == "recent" {
            return recentOrder.isEmpty ? (EmojiCatalog.categories.first?.emoji ?? []) : recentOrder
        }
        return EmojiCatalog.categories.first { $0.id == categoryID }?.emoji ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, emoji in
                        Button { onEmoji(emoji) } label: {
                            Text(emoji)
                                .font(.system(size: 28))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Self.transparentHitFill)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(emoji)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(opaqueKeyboardCompatibility ? palette.compatibilityGrid : Color.clear)
            .accessibilityIdentifier("emojiGrid")

            HStack(spacing: 2) {
                Button(action: onClose) {
                    Text(Self.returnTitle(to: returnsTo)).font(.system(size: returnsTo == .zhuyin ? 15 : 13.5, weight: .semibold)).frame(width: 40, height: 34)
                        .foregroundStyle(palette.iconForeground)
                        .background(Self.transparentHitFill)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.returnLabel(to: returnsTo))
                .accessibilityIdentifier("emojiClose")
                tab("recent", symbol: "clock", title: "最近使用")
                ForEach(EmojiCatalog.categories) { category in
                    tab(category.id, symbol: category.symbol, title: category.title)
                }
                Button(action: onBackspace) {
                    Image(systemName: "delete.left").font(.system(size: 16, weight: .medium))
                        .frame(width: 40, height: 34).foregroundStyle(palette.iconForeground)
                        .background(Self.transparentHitFill)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刪除")
                .accessibilityIdentifier("emojiBackspace")
            }
            .padding(.horizontal, 4)
            .frame(height: 44)
            .background(opaqueKeyboardCompatibility ? palette.compatibilityRail : Color.clear)
            .overlay(alignment: .top) { Rectangle().fill(palette.panelDivider).frame(height: 1) }
        }
        .frame(height: GboardKeyboardMetrics.keyAreaHeight)
        .onChange(of: recents.items.isEmpty) { _, isEmpty in if isEmpty { recentOrder = [] } }
    }

    private func tab(_ id: String, symbol: String, title: String) -> some View {
        Button {
            if id == "recent", categoryID != id { recentOrder = recents.items }
            categoryID = id
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: categoryID == id ? .bold : .regular))
                .foregroundStyle(categoryID == id ? palette.slotBorder : palette.iconForeground)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(Self.transparentHitFill)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(categoryID == id ? .isSelected : [])
        .accessibilityIdentifier("emojiTab-\(id)")
    }
}
