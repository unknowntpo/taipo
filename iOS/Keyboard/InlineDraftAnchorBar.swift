import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared

/// Spec 057 colors from the owner's prototype (`taipo-ios-1p1-draft-anchor-prototype.html`): the
/// rail and the grid use different surfaces with a 1 pt divider, readable in dark and light mode.
struct DraftRailPalette {
    let colorScheme: ColorScheme
    private var dark: Bool { colorScheme == .dark }

    var railBackground: Color { dark ? Color(hex: 0x1E2128) : .white }
    var gridBackground: Color { dark ? Color(hex: 0x111318) : Color(hex: 0xDFE4EC) }
    var cellBackground: Color { dark ? Color(hex: 0x1F222A) : .white }
    var border: Color { dark ? Color.white.opacity(0.11) : Color(hex: 0x0F172A).opacity(0.12) }
    var divider: Color { dark ? Color.white.opacity(0.13) : Color(hex: 0x0F172A).opacity(0.14) }
    var text: Color { dark ? Color(hex: 0xF3F5F8) : Color(hex: 0x0F172A) }
    /// Hint text (password field, empty slot, empty grid): ≥ 4.5:1 on both surfaces
    /// (#A7B0BE on #1E2128 ≈ 7.4:1; #475569 on white ≈ 7.6:1). `dimText` is only for the spotlight.
    var secondaryText: Color { dark ? Color(hex: 0xA7B0BE) : Color(hex: 0x475569) }
    var dimText: Color { dark ? Color(hex: 0xF3F5F8).opacity(0.34) : Color(hex: 0x0F172A).opacity(0.30) }
    var slotBackground: Color { dark ? Color(hex: 0x3B82F6).opacity(0.22) : Color(hex: 0x2563EB).opacity(0.12) }
    var slotBorder: Color { dark ? Color(hex: 0x60A5FA) : Color(hex: 0x2563EB) }
    var savedFlash: Color { Color(hex: 0x22C55E).opacity(dark ? 0.30 : 0.22) }
    /// Spec 061 PK2 `[↩ 復原]`: a text capsule, hidden until an edit can be undone. Text on the
    /// tint over the rail is ≥ 4.5:1 (`IOSUIUXGuardTests`): dark #93C5FD on #5CB0FF 18 % over
    /// #1E2128; light #1D4ED8 on #2563EB 12 % over white.
    var undoPillForeground: Color { dark ? Color(hex: 0x93C5FD) : Color(hex: 0x1D4ED8) }
    var undoPillBackground: Color { dark ? Color(hex: 0x5CB0FF).opacity(0.18) : Color(hex: 0x2563EB).opacity(0.12) }
    var undoPillBorder: Color { dark ? Color(hex: 0x5CB0FF).opacity(0.45) : Color(hex: 0x2563EB).opacity(0.45) }
    /// Spec 061 PK3: the low-key delete glyph (gray, no fill, no red).
    var mutedIcon: Color { dark ? Color(hex: 0x9CA3AF) : Color(hex: 0x6B7280) }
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
/// row. Three states: idle (punctuation, emoji, voice, `EN`), composing (sentence candidates and,
/// with Spec 062, prefix words, `[↩ 復原]`, `⌄`, `EN`) and picking (the draft grains, `[↩ 復原]`,
/// `⌃`); plus the
/// password-field notice. The whole
/// keyboard is this rail + the 230 pt key area = 270 pt (iOS 27.3 Spotlight caps the container).
struct InlineDraftAnchorBar: View {
    @ObservedObject var model: KeyboardModel
    @ObservedObject var coordinator: InlineDraftCoordinator
    let palette: GboardPalette
    let colorScheme: ColorScheme

    private var railPalette: DraftRailPalette { DraftRailPalette(colorScheme: colorScheme) }
    private var spotlight: Bool { coordinator.mode != .idle }

    init(model: KeyboardModel, palette: GboardPalette, colorScheme: ColorScheme) {
        self.model = model
        self.coordinator = model.inlineDraft
        self.palette = palette
        self.colorScheme = colorScheme
    }

    /// What the single rail shows. `EN`／`注` appears in `secure`, `candidates`, `sentence` and
    /// `idle`; not in `picking` (the per-grain draft, with or without the grid), where a slip on it
    /// would send the draft. Its place stays empty there.
    enum Row: Equatable {
        case secure, picking, candidates, sentence, wordChips, idle

        var showsLanguageSwitch: Bool {
            switch self {
            case .secure, .candidates, .sentence, .wordChips, .idle: true
            case .picking: false
            }
        }
    }

    @MainActor
    static func row(model: KeyboardModel, coordinator: InlineDraftCoordinator) -> Row {
        if model.isSecureInput { return .secure }
        if coordinator.mode != .idle, !coordinator.tokens.isEmpty { return .picking }
        if model.isEnglishComposing || (model.isComposing && coordinator.tokens.isEmpty) { return .candidates }
        if model.isComposing, !coordinator.tokens.isEmpty {
            return coordinator.showsGrains(sentenceCandidateCount: model.candidates.count) ? .picking : .sentence
        }
        // Spec 059 EW1: a word typed directly on the English board.
        if model.activePage == .english, !model.isComposing, !model.englishWordChips.isEmpty { return .wordChips }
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
                candidateStrip
            case .sentence:
                candidateStrip
                sentenceActions
            case .wordChips:
                wordChipStrip
            case .idle:
                idleRow
            }
            if row.showsLanguageSwitch {
                languageSwitch
            } else {
                // Spec 062 CX1: its place stays empty, so `⌃` sits exactly where `⌄` was.
                Color.clear.frame(width: GboardKeyboardMetrics.topRightLanguageSwitchWidth, height: 36)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
        .frame(maxWidth: .infinity)
        .background(railPalette.railBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(railPalette.divider).frame(height: 1)
        }
        .accessibilityIdentifier("draftRail")
    }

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
        if model.isTrialEnabled(.emojiPanel) {
            iconButton(model.isEmojiPanelOpen ? "character.textbox" : "face.smiling",
                       label: model.isEmojiPanelOpen ? "回到注音鍵盤" : "開啟表情符號",
                       id: "emojiEntry", enabled: true) { model.toggleEmojiPanel() }
        }
        voiceButton
    }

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
                    .foregroundStyle(palette.accentForeground)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 32)
                    .background(palette.accentPillBackground, in: Capsule())
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("insertResult")
            }
            Spacer(minLength: 0)
            // Spec 061 BN1: an error or hint can be closed (it also closes on the next key or after 4 s).
            if banner != nil, KeyboardModel.isDismissibleBanner(model.banner) {
                Button { model.dismissBanner() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(railPalette.iconForeground)
                        .frame(width: Self.bannerCloseSize.width, height: Self.bannerCloseSize.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("關閉提示")
                .accessibilityIdentifier("voiceBannerClose")
            }
        })
    }

    /// Spec 061 BN1: the banner's `✕` hit area.
    static let bannerCloseSize = CGSize(width: 32, height: 36)

    /// Spec 061 VK1: the plain `mic.fill` key (no 「說」), the same size as `EN`／`注`; stop while
    /// recording. Keeps the `voiceKey` identifier.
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
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.voiceKeyLabel(recording: recording))
        .accessibilityIdentifier("voiceKey")
    }

    static let voiceKeySize = CGSize(width: 46, height: 34)

    static func voiceKeyLabel(recording: Bool) -> String { recording ? "停止語音輸入" : "語音輸入" }

    /// The `EN` / `注` page switch (Row 5 has no language key), the same pixel in every state that
    /// shows it (not the per-grain draft, picking or retyping).
    private var languageSwitch: some View {
        let onEnglish = model.activePage == .english
        let disabled = onEnglish && model.isSecureInput
        return Button {
            model.switchPage(onEnglish ? .zhuyin : .english)
        } label: {
            Text(onEnglish ? "注" : "EN")
                .font(.system(size: onEnglish ? 15 : 13.5, weight: .semibold))
                .foregroundStyle(onEnglish ? palette.zhuyinPrimary : palette.englishAccent)
                .frame(width: GboardKeyboardMetrics.topRightLanguageSwitchWidth,
                       height: GboardKeyboardMetrics.topRightLanguageSwitchHeight)
                .background(onEnglish ? palette.pillBackground : palette.englishLeadPillBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(onEnglish ? Color.primary.opacity(0.14) : palette.englishLeadPillBorder,
                                                lineWidth: 0.9))
                .opacity(disabled ? 0.35 : 1)
                .frame(height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(onEnglish ? "切換到注音鍵盤" : "切換到英文鍵盤")
        .accessibilityIdentifier(onEnglish ? "zhuyinSwitchKey" : "englishSwitchKey")
    }

    // MARK: Composing

    /// Spec 051 Behavior 10: the UIKit strip so quick or slightly wobbly taps are never dropped.
    /// Indexes are the original `model.candidates` indexes.
    private var candidateStrip: some View {
        // Spec 059 EW1: an EN Key2Text composition also offers the fixes of its last word after the sentences.
        let sentences = model.candidates
        let fixes = model.isEnglishComposing
            ? Array(model.englishWordChips.dropFirst().filter { !sentences.contains($0) }) : []
        let prefixes = model.isEnglishComposing ? [] : model.segmentPrefixes
        let bindsTapAtPress = model.isTrialEnabled(.segmentPrefixCommit)
        let slots = Self.candidateSlots(sentences: sentences, prefixes: prefixes, fixCount: fixes.count)
        let words = prefixes.filter(\.isWord).count
        return ReliableChipStrip(
            items: slots.map { slot in
                switch slot {
                case let .sentence(index):
                    ChipItem(text: sentences[index], style: index == 0 ? .accent : .normal,
                             accessibilityID: "candidate-\(index)",
                             // TG8: only next to a prefix word, so never with the trial off.
                             yieldsToNext: index == 0 && bindsTapAtPress ? min(words, 2) : 0)
                case let .prefix(index):
                    ChipItem(text: prefixes[index].text, style: .prefix,
                             accessibilityID: "segmentPrefix-\(index)",
                             accessibilityLabel: Self.prefixLabel(prefixes[index]))
                case let .fix(index):
                    ChipItem(text: fixes[index], style: .normal, accessibilityID: "englishWordFix-\(index)")
                }
            },
            colors: palette.chipColors,
            bindsTapAtPress: bindsTapAtPress,
            // TG7: text was sent, or a part locked, since the finger landed: the chip would repeat some of it.
            epoch: model.railEpoch,
            currentEpoch: { [weak model] in model?.railEpoch },
            onTap: { index, text in
                guard slots.indices.contains(index) else { return }
                switch slots[index] {
                case let .sentence(i): model.tapCandidate(snapshotIndex: i, text: text)
                case let .prefix(i): model.tapSegmentPrefix(prefixes[i])
                case .fix: model.tapEnglishWordChip(text)
                }
            }
        )
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }

    /// Spec 062 TG2: what each chip of the composing strip is.
    enum CandidateSlot: Equatable { case sentence(Int), prefix(Int), fix(Int) }

    /// Spec 062 TG2: sentence #1, the prefix words (longest first), the other sentences, the first character and
    /// its homophones, the English fixes. A text is offered once. Without anything to lock the order is the
    /// sentences, then the fixes.
    static func candidateSlots(sentences: [String], prefixes: [SegmentPrefixCandidate], fixCount: Int) -> [CandidateSlot] {
        let rest = sentences.indices.dropFirst().filter { index in !prefixes.contains { $0.text == sentences[index] } }
        let words = prefixes.indices.filter { prefixes[$0].isWord }, characters = prefixes.indices.filter { !prefixes[$0].isWord }
        return sentences.indices.prefix(1).map(CandidateSlot.sentence) + words.map(CandidateSlot.prefix)
            + rest.map(CandidateSlot.sentence) + characters.map(CandidateSlot.prefix) + (0 ..< fixCount).map(CandidateSlot.fix)
    }

    /// Spec 062 TG2: VoiceOver for a chip that locks a part.
    static func prefixLabel(_ prefix: SegmentPrefixCandidate) -> String {
        prefix.replacesFirstCharacter ? "第一個字改成「\(prefix.text)」並鎖住" : "鎖住「\(prefix.text)」"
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
            onTap: { index in coordinator.tapGrain(index) }
        )
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }

    /// Spec 061 RL2 / Spec 062 CX1 (composing, the default): `[↩ 復原]` only when an edit can be
    /// undone, then `⌄`, which opens the per-grain draft (or, with one grain left, its grid).
    private var sentenceActions: some View {
        HStack(spacing: 4) {
            undoButton
            expandButton(expanded: false) { coordinator.expand() }
        }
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
        !model.candidates.isEmpty || (coordinator.isPicking && coordinator.keepsPickerOpen())
    }

    /// The gap between `[↩ 復原]` and 「整句」.
    static let grainActionSpacing: CGFloat = 8

    /// Spec 061 RL3 / Spec 062 CX1 (picking, with or without the grid): `[↩ 復原]` only when an
    /// edit or a delete can be undone, and `⌃` back to the sentence candidates (hidden when the
    /// session has none: an applied edit pins the whole draft, so there is no sentence list until
    /// more keys arrive; CX2: while the grid stays open after a pick, `⌃` is the way back). No `EN`, and no confirm button of its own (Spec 060 CK1).
    private var pickingActions: some View {
        HStack(spacing: Self.grainActionSpacing) {
            undoButton
            if Self.showsCollapseKey(model: model, coordinator: coordinator) {
                expandButton(expanded: true) { coordinator.showSentenceCandidates() }
            }
        }
        .padding(.leading, 4)
        .overlay(alignment: .leading) { Rectangle().fill(railPalette.divider).frame(width: 1, height: 22) }
    }

    /// Spec 061 PK2: `[↩ 復原]`, a high-contrast text capsule, only while an edit can be undone.
    @ViewBuilder
    private var undoButton: some View {
        if coordinator.canUndo {
            Button { coordinator.undo() } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 12, weight: .semibold))
                    // Spec 062 UP1: one line, never squeezed by the candidates beside it.
                    Text(Self.undoTitle).font(.system(size: 13, weight: .semibold)).lineLimit(Self.undoLineLimit)
                }
                .fixedSize()
                .foregroundStyle(railPalette.undoPillForeground)
                .padding(.horizontal, 10)
                .frame(minWidth: Self.undoPillMinWidth, minHeight: 32)
                .background(railPalette.undoPillBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(railPalette.undoPillBorder, lineWidth: 1))
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("復原上一次改字")
            .accessibilityIdentifier("draftUndo")
        }
    }

    static let undoPillMinWidth: CGFloat = 60
    static let undoTitle = "復原"
    static let undoLineLimit = 1

    /// Icon-only button: a 32 × 32 pt glyph plate inside a 34 × 36 pt hit area.
    private func iconButton(_ symbol: String, label: String, id: String, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(railPalette.iconForeground)
                .frame(width: 32, height: 32)
                .background(railPalette.iconBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(railPalette.border, lineWidth: 1))
                .opacity(enabled ? 1 : 0.28)
                .frame(width: 34, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

private extension SegmentPrefixCandidate {
    /// A prefix word, not the first character alone or a homophone of it.
    var isWord: Bool { !isInsideWord && !replacesFirstCharacter }
}
