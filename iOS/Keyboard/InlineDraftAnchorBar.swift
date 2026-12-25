import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared

/// Spec 057 colors from the owner's prototype (`taipo-ios-1p1-draft-anchor-prototype.html`): the
/// rail and grid draw over the system keyboard surface.
struct DraftRailPalette {
    let colorScheme: ColorScheme
    private var dark: Bool { colorScheme == .dark }

    var compatibilityRail: Color { dark ? Color(hex: 0x1E2128) : .white }
    var compatibilityGrid: Color { dark ? Color(hex: 0x111318) : Color(hex: 0xDFE4EC) }
    var cellBackground: Color { dark ? Color(hex: 0x1F222A) : .white }
    var border: Color { dark ? Color.white.opacity(0.11) : Color(hex: 0x0F172A).opacity(0.12) }
    var divider: Color { dark ? Color.white.opacity(0.13) : Color(hex: 0x0F172A).opacity(0.14) }
    /// One-point separators between columns and controls on the system keyboard surface.
    var panelDivider: Color { dark ? Color(hex: 0x707885) : Color(hex: 0x697484) }
    var text: Color { dark ? Color(hex: 0xF3F5F8) : Color(hex: 0x0F172A) }
    /// Hint text contrasts with the system keyboard surface. `dimText` is only for the spotlight.
    var secondaryText: Color { dark ? Color(hex: 0xA7B0BE) : Color(hex: 0x475569) }
    var dimText: Color { dark ? Color(hex: 0xF3F5F8).opacity(0.34) : Color(hex: 0x0F172A).opacity(0.30) }
    var slotBackground: Color { dark ? Color(hex: 0x3B82F6).opacity(0.22) : Color(hex: 0x2563EB).opacity(0.12) }
    var slotBorder: Color { dark ? Color(hex: 0x60A5FA) : Color(hex: 0x1E40AF) }
    var savedFlash: Color { Color(hex: 0x22C55E).opacity(dark ? 0.30 : 0.22) }
    /// Spec 061 PK2 `[↩ 復原]`: a text capsule, hidden until an edit can be undone. Text on the
    /// tint over the rail is ≥ 4.5:1 (`IOSUIUXGuardTests`): dark #93C5FD on #5CB0FF 18 % over
    /// #1E2128; light #1E3A8A on #2563EB 12 % over the light keyboard surface.
    var undoPillForeground: Color { dark ? Color(hex: 0x93C5FD) : Color(hex: 0x1E3A8A) }
    var undoPillBackground: Color { dark ? Color(hex: 0x5CB0FF).opacity(0.18) : Color(hex: 0x2563EB).opacity(0.12) }
    var undoPillBorder: Color { dark ? Color(hex: 0x5CB0FF).opacity(0.45) : Color(hex: 0x2563EB).opacity(0.45) }
    /// Spec 061 PK3: the low-key delete glyph (gray, no fill, no red).
    var mutedIcon: Color { dark ? Color(hex: 0x9CA3AF) : Color(hex: 0x475569) }
    var iconBackground: Color { dark ? Color(hex: 0x242832) : .white }
    var iconForeground: Color { dark ? Color(hex: 0xE2E8F0) : Color(hex: 0x1E293B) }
    var englishGrain: Color { Color(hex: 0x94A3B8).opacity(0.12) }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// Spec 057 Behavior 7 / Spec 061: the single 40 pt top rail. It never moves and there is no second
/// row. Three states: idle (punctuation, voice, emoji), composing (sentence candidates and, with Spec 062, prefix
/// words, `[↩ 復原]`, `⌄`) and picking (the draft grains, `[↩ 復原]`, `⌃`); plus the password-field notice.
/// Spec 080: `EN`／`注` is in the bottom row of the keys, never here. The whole
/// keyboard is this rail + the 230 pt key area = 270 pt (iOS 27.3 Spotlight caps the container).
struct InlineDraftAnchorBar: View {
    @ObservedObject var model: KeyboardModel
    @ObservedObject var coordinator: InlineDraftCoordinator
    let palette: GboardPalette
    let colorScheme: ColorScheme

    private var railPalette: DraftRailPalette { DraftRailPalette(colorScheme: colorScheme) }
    private var spotlight: Bool { coordinator.mode != .idle }
    /// Spec 037 IV74: invisible 1/255 black fill keeps transparent rail controls hit-testable on iOS 27.3 remote keyboards.
    static var transparentHitFill: Color { Color.black.opacity(1.0 / 255.0) }

    let opaqueKeyboardCompatibility: Bool

    init(model: KeyboardModel, palette: GboardPalette, colorScheme: ColorScheme,
         opaqueKeyboardCompatibility: Bool = false) {
        self.opaqueKeyboardCompatibility = opaqueKeyboardCompatibility
        self.model = model
        self.coordinator = model.inlineDraft
        self.palette = palette
        self.colorScheme = colorScheme
    }

    /// What the single rail shows. `picking` is the per-grain draft, with or without the grid.
    enum Row: Equatable { case secure, picking, candidates, sentence, wordChips, idle }

    @MainActor
    static func row(model: KeyboardModel, coordinator: InlineDraftCoordinator) -> Row {
        if model.isSecureInput { return .secure }
        if coordinator.mode != .idle, !coordinator.tokens.isEmpty { return .picking }
        if model.isEnglishComposing || (model.isComposing && coordinator.tokens.isEmpty) { return .candidates }
        if model.isComposing, !coordinator.tokens.isEmpty {
            let candidateCount = model.candidates.count + (model.candidateRailCurrentDraft == nil ? 0 : 1)
            return coordinator.showsGrains(sentenceCandidateCount: candidateCount) ? .picking : .sentence
        }
        // Spec 059 EW1: a word typed directly on the English board.
        // Spec 037 IV78: 「插入語音結果」 and what went wrong are in the idle row, and a tap there is the only way to the text.
        if model.activePage == .english, !model.isComposing, !model.englishWordChips.isEmpty,
           model.banner != .insertResult, !model.showsDismissibleBanner { return .wordChips }
        return .idle
    }

    var body: some View {
        let row = Self.row(model: model, coordinator: coordinator)
        HStack(spacing: 6) {
            switch row {
            case .secure:
                Label("密碼欄位不顯示草稿", systemImage: "lock.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(railPalette.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
            case .picking:
                draftGrains(coordinator.tokens)
                pickingActions
            case .candidates:
                candidateStrip(chipItems)
            case .sentence:
                candidateStrip(chipItems)
                expandButton(expanded: false) { coordinator.expand() }
            case .wordChips:
                wordChipStrip
            case .idle:
                idleRow
            }
        }
        .padding(.horizontal, 6)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
        .frame(maxWidth: .infinity)
        .background(opaqueKeyboardCompatibility ? railPalette.compatibilityRail : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle().fill(railPalette.divider).frame(height: 1)
        }
        .accessibilityIdentifier("draftRail")
    }

    private var currentResultChipColors: ChipColors {
        var colors = palette.chipColors
        colors.accentForeground = UIColor(Self.accentText(dark: colorScheme == .dark))
        colors.accentBorder = .clear
        return colors
    }

    /// Text on `accentPillBackground`, at least 4.5:1. `accentForeground` is not enough there.
    private static func accentText(dark: Bool) -> Color { Color(hex: dark ? 0xDCE9FF : 0x174EA6) }

    // MARK: Idle

    @ViewBuilder
    private var idleRow: some View {
        if model.developerModeEnabled { KeyboardUsageBadge(model: model, palette: railPalette) }
        if let notice = voiceNotice {
            notice
        } else if model.isTrialEnabled(.idlePunctuationBar) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(IdlePunctuation.symbols, id: \.self) { symbol in
                        Button { model.insertIdlePunctuation(symbol) } label: {
                            Text(symbol)
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(railPalette.text)
                                .frame(minWidth: 32, minHeight: 36)
                                .background(Self.transparentHitFill)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("輸入\(symbol)")
                        .accessibilityIdentifier("idlePunctuation-\(symbol)")
                    }
                }
            }
        } else {
            Spacer(minLength: 0)
        }
        voiceButton
        // Spec 080: the smiley, or nothing, stands where `EN` was, as wide as it: a thumb that goes there by habit never
        // reaches the microphone.
        if model.isTrialEnabled(.emojiPanel) {
            iconButton(model.isEmojiPanelOpen ? "character.textbox" : "face.smiling",
                       label: model.isEmojiPanelOpen ? LightweightEmojiPanel.returnLabel(to: model.activePage) : "開啟表情符號",
                       id: "emojiEntry", enabled: true, hitWidth: Self.lastKeyWidth) { model.toggleEmojiPanel() }
        } else {
            Color.clear.frame(width: Self.lastKeyWidth, height: 36).accessibilityHidden(true)
        }
    }

    static let lastKeyWidth: CGFloat = 48

    /// Voice status, errors and 「插入語音結果」 replace the punctuation while they are shown.
    private var voiceNotice: AnyView? {
        let status = model.status
        let banner = model.bannerText
        let insert = model.banner == .insertResult
        guard !status.isEmpty || banner != nil || insert else { return nil }
        return AnyView(HStack(spacing: 6) {
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.red).lineLimit(1)
            }
            if let banner {
                Text(banner).font(.caption).foregroundStyle(railPalette.secondaryText).lineLimit(1).truncationMode(.tail)
                    .accessibilityIdentifier("voiceBanner")
            }
            if insert {
                Button("插入語音結果") { model.insertResult() }
                    .font(.caption.bold())
                    .foregroundStyle(Self.insertResultForeground(palette))
                    .padding(.horizontal, 8)
                    .frame(minHeight: Self.insertResultMinHeight)
                    .background(palette.accentPillBackground, in: Capsule())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("insertResult")
            }
            Spacer(minLength: 0)
            // Spec 061 BN1: an error or hint can be closed (it also closes on the next key or after 4 s).
            if model.showsDismissibleBanner {
                Button { model.dismissBanner() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(railPalette.iconForeground)
                        .frame(width: Self.bannerCloseSize.width, height: Self.bannerCloseSize.height)
                        .background(Self.transparentHitFill)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("關閉提示")
                .accessibilityIdentifier("voiceBannerClose")
            }
        })
    }

    /// Spec 037 IV78: the text and the height of 「插入語音結果」.
    static func insertResultForeground(_ palette: GboardPalette) -> Color { accentText(dark: palette.colorScheme == .dark) }
    static let insertResultMinHeight: CGFloat = 32

    /// Spec 061 BN1: the banner's `✕` hit area.
    static let bannerCloseSize = CGSize(width: 32, height: 36)

    /// Spec 061 VK1: the plain `mic.fill` key (no 「說」); stop while recording. Keeps the `voiceKey` identifier.
    private var voiceButton: some View {
        let recording = model.recordingLive || model.banner == .recording
        return Button { model.voiceKey() } label: {
            Image(systemName: recording ? "stop.fill" : "mic.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(recording ? .white : railPalette.iconForeground)
                .frame(width: Self.voiceKeySize.width, height: Self.voiceKeySize.height)
                .background(recording ? Color.red : railPalette.iconBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(railPalette.border, lineWidth: 1))
                .frame(height: 36)
                .background(Self.transparentHitFill)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.voiceKeyLabel(recording: recording))
        .accessibilityIdentifier("voiceKey")
    }

    static let voiceKeySize = CGSize(width: 46, height: 34)

    static func voiceKeyLabel(recording: Bool) -> String { recording ? "停止語音輸入" : "語音輸入" }

    // MARK: Composing

    /// What each chip is: `RailCandidate` (Spec 069 CR1, CR2).
    private var chipItems: [ChipItem] {
        let confirmed = model.bridge?.session.confirmedDraftText ?? ""
        return model.railCandidates.map { chip in
            let current = chip.action == .currentDraft
            return ChipItem(text: chip.text, style: current ? .accent : .normal,
                            accessibilityID: Self.chipID(chip.action), accessibilityLabel: chip.accessibilityLabel,
                            accessibilityValue: current && !confirmed.isEmpty ? "已確定到「\(confirmed)」" : nil)
        }
    }

    /// Spec 051 Behavior 10: the UIKit strip so quick or slightly wobbly taps are never dropped.
    private func candidateStrip(_ items: [ChipItem]) -> some View {
        let chips = model.railCandidates, prefixes = model.segmentPrefixes
        let draftOrigin = model.currentDraftTapOrigin
        return ReliableChipStrip(
            items: items,
            colors: chips.first?.action == .currentDraft ? currentResultChipColors : palette.chipColors,
            draftRevealEpoch: chips.first?.action == .currentDraft ? model.railEpoch : nil,
            updatesInPlace: chips.first?.action == .currentDraft,
            bindsTapAtPress: true,
            // TG7: text was sent, a part locked or picked, or a step taken back since the finger landed: the chip is of
            // another draft.
            epoch: model.railEpoch,
            currentEpoch: { [weak model] in model?.railEpoch },
            onTap: { index, text in
                guard chips.indices.contains(index), chips[index].text == text else { return }
                switch chips[index].action {
                case .currentDraft: model.tapCurrentDraft(from: draftOrigin)
                case let .sentence(i): model.tapCandidate(snapshotIndex: i, text: text)
                case let .prefix(i):
                    guard prefixes.indices.contains(i) else { return }
                    model.tapSegmentPrefix(prefixes[i])
                case .fix: model.tapEnglishWordChip(text)
                }
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }

    private static func chipID(_ action: RailCandidate.Action) -> String {
        switch action {
        case .currentDraft: "currentDraftResult"
        case let .sentence(i): "candidate-\(i)"
        case let .prefix(i): "segmentPrefix-\(i)"
        case let .fix(i): "englishWordFix-\(i)"
        }
    }

    /// Spec 059 EW1: `[typed | fix | fix]`; a tap replaces the word and adds a space (EW2).
    private var wordChipStrip: some View {
        ReliableChipStrip(
            items: model.englishWordChips.enumerated().map { index, text in
                ChipItem(text: text, style: index == 1 ? .accent : .normal, accessibilityID: "englishWordChip-\(index)")
            },
            colors: palette.chipColors,
            onTap: { _, text in model.tapEnglishWordChip(text) }
        )
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }

    // MARK: Draft and picking

    /// The per-grain draft: the UIKit strip so a slightly wobbly tap is never dropped, with large
    /// hit areas (`ReliableDraftGrainStrip`).
    private func draftGrains(_ tokens: [InlineDraftToken]) -> some View {
        ReliableDraftGrainStrip(
            tokens: tokens,
            selectedIndex: coordinator.mode != .idle ? coordinator.selectedIndex : nil,
            savedIndex: coordinator.justSavedIndex,
            spotlight: spotlight,
            colors: railPalette.grainColors,
            // Spec 069 SH3: the top of the picker tells what is picked.
            chosen: coordinator.isPicking && coordinator.picker.target != nil
                ? Set(coordinator.picker.header.indices.filter { coordinator.picker.header[$0].isChosen }) : nil,
            onTap: { index, list in coordinator.tapGrain(index, of: list) }
        )
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }

    /// Spec 062 CX1: the one expand / collapse key at the right end of the rail.
    static let expandKeySize = CGSize(width: 44, height: 36)

    /// CX1 unit-test seam: the hit area of `⌄` (false) and `⌃` (true) on screen.
    static var expandKeyFrameObserverForTesting: ((Bool, CGRect) -> Void)?

    static func expandKeyLabel(expanded: Bool) -> String { expanded ? "收合選字" : "展開選字" }

    private func expandButton(expanded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(railPalette.iconForeground)
                .frame(width: 44, height: 32)
                .background(railPalette.iconBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(railPalette.border, lineWidth: 1))
                .frame(width: Self.expandKeySize.width, height: Self.expandKeySize.height)
                .background(Self.transparentHitFill)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            Self.expandKeyFrameObserverForTesting?(expanded, $0)
        }
        .accessibilityLabel(Self.expandKeyLabel(expanded: expanded))
        .accessibilityIdentifier(expanded ? "collapsePicker" : "expandPicker")
    }

    @MainActor
    static func showsCollapseKey(model: KeyboardModel, coordinator: InlineDraftCoordinator) -> Bool {
        !model.candidates.isEmpty || coordinator.isPicking
    }

    /// The gap between `[↩ 復原]` and 「整句」.
    static let grainActionSpacing: CGFloat = 8

    /// Spec 061 RL3 / Spec 062 CX1 (picking, with or without the grid): `[↩ 復原]` only when an
    /// edit or a delete can be undone, and `⌃` back to the sentence candidates (hidden when the
    /// session has none: an applied edit pins the whole draft, so there is no sentence list until
    /// more keys arrive; CX2: while the grid stays open after a pick, `⌃` is the way back). No confirm button of its own (Spec 060 CK1).
    private var pickingActions: some View {
        HStack(spacing: Self.grainActionSpacing) {
            undoButton()
            if Self.showsCollapseKey(model: model, coordinator: coordinator) {
                expandButton(expanded: true) { coordinator.showSentenceCandidates() }
            }
        }
        .padding(.leading, 4)
        .overlay(alignment: .leading) { Rectangle().fill(railPalette.divider).frame(width: 1, height: 22) }
    }

    /// Spec 061 PK2: the text capsule on the grain picker, only while an edit can be undone.
    @ViewBuilder
    private func undoButton() -> some View {
        if coordinator.canUndo {
            Button {
                coordinator.undo()
            } label: {
                HStack(spacing: Self.undoSpacing) {
                    Image(systemName: Self.undoSymbol).font(.system(size: 12, weight: .semibold))
                    Text(Self.undoTitle).font(Font(Self.undoTitleFont)).lineLimit(Self.undoLineLimit)
                }
                .fixedSize()
                .foregroundStyle(railPalette.undoPillForeground)
                .padding(.horizontal, 10)
                .frame(minWidth: Self.undoPillMinWidth, minHeight: 32)
                .background(railPalette.undoPillBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(railPalette.undoPillBorder, lineWidth: 1))
                .frame(height: Self.undoPillHeight)
                .background(Self.transparentHitFill)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.undoLabel)
            .accessibilityIdentifier("draftUndo")
        }
    }

    static let undoPillMinWidth: CGFloat = 60
    static let undoTitle = "復原"
    static let undoLabel = "復原上一次改字"
    static let undoLineLimit = 1
    static let undoPillHeight: CGFloat = 36
    private static let undoSymbol = "arrow.uturn.backward"
    private static let undoTitleFont = UIFont.systemFont(ofSize: 13, weight: .semibold)
    private static let undoSpacing: CGFloat = 3
    /// Icon-only button: a 32 × 32 pt glyph plate inside a hit area 36 pt high.
    private func iconButton(_ symbol: String, label: String, id: String, enabled: Bool, hitWidth: CGFloat = 34,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(railPalette.iconForeground)
                .frame(width: 32, height: 32)
                .background(railPalette.iconBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(railPalette.border, lineWidth: 1))
                .opacity(enabled ? 1 : 0.28)
                .frame(width: hitWidth, height: 36)
                .background(Self.transparentHitFill)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}
