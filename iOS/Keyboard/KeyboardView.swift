import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit

/// Gboard-inspired color palette for Light & Dark Mode.
struct GboardPalette {
    /// Spec 061 KC2: the English letter on Zhuyin keycaps is regular (400) with no text shadow.
    static let englishSubLabelWeight: Font.Weight = .regular

    let colorScheme: ColorScheme
    var englishLegendStyle: IOSEnglishLegendStyle = .default
    var increasedContrast = false

    /// The small English letter on Zhuyin keycaps: system blue by default (Spec 061 KC2), deeper
    /// or brighter with Increased Contrast; `nil` hides it (`純注音`).
    var englishSubLabel: Color? {
        guard englishLegendStyle.showsEnglishLetter else { return nil }
        if englishLegendStyle == .systemBlue {
            return Color(hex: KeyboardColorTokens.englishBlue(dark: colorScheme == .dark, increasedContrast: increasedContrast))
        }
        guard let opacity = englishLegendStyle.grayOpacity(dark: colorScheme == .dark, increasedContrast: increasedContrast) else {
            return englishAccent
        }
        return colorScheme == .dark
            ? Color.white.opacity(opacity)
            : Color(red: 0x4B / 255, green: 0x55 / 255, blue: 0x63 / 255).opacity(opacity)
    }

    /// Spec 061 KC1: dark keycaps about 10 % darker than the old `#545456` (`KeyboardColorTokens`).
    var keyBackground: Color {
        Color(hex: KeyboardColorTokens.keyBackground(dark: colorScheme == .dark))
    }

    var keyPressedBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x6C / 255, green: 0x6C / 255, blue: 0x70 / 255)
            : Color(red: 0xDC / 255, green: 0xE1 / 255, blue: 0xE6 / 255)
    }

    var functionalKey: Color {
        Color(hex: colorScheme == .dark ? KeyboardColorTokens.darkFunctionalKey : KeyboardColorTokens.lightFunctionalKey)
    }

    var functionalKeyPressed: Color {
        colorScheme == .dark
            ? Color(red: 0x54 / 255, green: 0x54 / 255, blue: 0x56 / 255)
            : Color(red: 0xB8 / 255, green: 0xC4 / 255, blue: 0xCA / 255)
    }

    var returnKey: Color {
        colorScheme == .dark
            ? Color(red: 0x8A / 255, green: 0xB4 / 255, blue: 0xF8 / 255)
            : Color(red: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255)
    }

    var returnKeyForeground: Color {
        colorScheme == .dark
            ? Color(red: 0x11 / 255, green: 0x13 / 255, blue: 0x17 / 255)
            : Color.white
    }

    var keyShadow: Color {
        colorScheme == .dark ? Color.black.opacity(0.6) : Color.black.opacity(0.22)
    }

    var popupBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x6C / 255, green: 0x6C / 255, blue: 0x70 / 255)
            : Color.white
    }

    var pillBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x2A / 255, green: 0x2D / 255, blue: 0x33 / 255)
            : Color.white.opacity(0.92)
    }

    var accentPillBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x8A / 255, green: 0xB4 / 255, blue: 0xF8 / 255).opacity(0.22)
            : Color(red: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255).opacity(0.14)
    }

    var accentForeground: Color {
        colorScheme == .dark
            ? Color(red: 0x8A / 255, green: 0xB4 / 255, blue: 0xF8 / 255)
            : Color(red: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255)
    }

    /// Scheme A: crisp pure white (Dark) / near-black #111827 (Light) for Zhuyin primary symbols.
    var zhuyinPrimary: Color {
        colorScheme == .dark
            ? Color.white
            : Color(red: 0x11 / 255, green: 0x18 / 255, blue: 0x27 / 255)
    }

    /// Scheme A+B: high-contrast sky-blue (#7CC4FF Dark / #1A6FE0 Light) for the 26 English letters.
    var englishAccent: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255)
    }

    /// Scheme A+B: neutral muted gray (~55% opacity) for digits/punctuation hints & secondary Zhuyin.
    var mutedHint: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.6)
            : Color(red: 0x4B / 255, green: 0x55 / 255, blue: 0x63 / 255).opacity(0.55)
    }

    /// Scheme B: active sky-blue highlight pill on the Row 5 `中/英` key when English-Lead is active.
    var englishLeadPillBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255).opacity(0.22)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255).opacity(0.15)
    }

    var englishLeadPillBorder: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255).opacity(0.65)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255).opacity(0.55)
    }

    var globeUIColor: UIColor {
        colorScheme == .dark
            ? UIColor(red: 0x34 / 255, green: 0x34 / 255, blue: 0x36 / 255, alpha: 1)
            : UIColor(red: 0xCF / 255, green: 0xD8 / 255, blue: 0xDC / 255, alpha: 1)
    }
}

/// Faithful Gboard-style Taiwan Daqian Zhuyin keyboard with English QWERTY and Symbols sub-layouts.
struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    weak var controller: UIInputViewController?
    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    private var palette: GboardPalette {
        GboardPalette(
            colorScheme: colorScheme,
            englishLegendStyle: model.englishLegendStyle,
            increasedContrast: colorSchemeContrast == .increased
        )
    }
    private var showGlobe: Bool { controller?.needsInputModeSwitchKey ?? true }

    var body: some View {
        Group {
            if model.isVoicePanelActive {
                // The live voice panel fills the whole 270 pt; no top rail while it is open.
                LiveVoicePanelView(model: model)
            } else {
                VStack(spacing: 0) {
                    InlineDraftAnchorBar(model: model, palette: palette, colorScheme: colorScheme)
                    keyArea
                }
            }
        }
        .frame(height: GboardKeyboardMetrics.totalHeight)
        .background(Color.clear)
        .animation(.easeInOut(duration: 0.16), value: model.isVoicePanelActive)
    }

    /// The 230 pt area under the rail: the homophone grid, the emoji panel, or the key board.
    @ViewBuilder
    private var keyArea: some View {
        ZStack {
            // A spacebar glide that opened the grid keeps the board (and its spacebar gesture)
            // mounted under the grid until the finger lifts, so the glide keeps stepping grains.
            if !model.inlineDraft.isPicking || model.isGlidingDraftGrains {
                boardOrPanel
                    .opacity(model.inlineDraft.isPicking ? 0 : 1)
                    .accessibilityHidden(model.inlineDraft.isPicking)
            }
            if model.inlineDraft.isPicking {
                InlineHomophoneGridView(coordinator: model.inlineDraft, colorScheme: colorScheme)
                    .background(Color.clear)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.keyAreaHeight)
    }

    @ViewBuilder
    private var boardOrPanel: some View {
        Group {
            if model.isEmojiPanelOpen {
                LightweightEmojiPanel(recents: model.emojiRecents, colorScheme: colorScheme,
                                      onEmoji: { model.insertEmoji($0) },
                                      onBackspace: { model.pressDirectBackspace() },
                                      onClose: { model.toggleEmojiPanel() })
            } else {
                switch model.activePage {
                case .zhuyin:
                    ZhuyinBoard(model: model, controller: controller, palette: palette, showGlobe: showGlobe)
                case .english:
                    EnglishBoard(model: model, controller: controller, palette: palette, showGlobe: showGlobe)
                case .symbols1:
                    SymbolsBoard(model: model, controller: controller, palette: palette, showGlobe: showGlobe, pageTwo: false)
                case .symbols2:
                    SymbolsBoard(model: model, controller: controller, palette: palette, showGlobe: showGlobe, pageTwo: true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: GboardKeyboardMetrics.keyAreaHeight)
    }
}

extension GboardPalette {
    /// Spec 062 TG8: the 「整句」 tag, text on its ground ≥ 4.5:1 (`IOSUIUXGuardTests`).
    static func sentenceTag(dark: Bool) -> (background: UInt32, text: UInt32) {
        dark ? (0x8AB4F8, 0x1E2128) : (0x174EA6, 0xFFFFFF)
    }

    /// UIKit colors for `ReliableChipStrip` (Spec 051 Behavior 10).
    var draftCaretChipColors: ChipColors {
        let dark = colorScheme == .dark
        let accent = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increasedContrast)
        var colors = chipColors
        colors.accentBackground = UIColor(Color(hex: accent.background))
        colors.accentForeground = UIColor(Color(hex: accent.foreground))
        colors.accentBorder = UIColor(Color(hex: dark ? 0x5B9BFF : 0x2563EB))
        return colors
    }

    var chipColors: ChipColors {
        ChipColors(
            accentBackground: UIColor(accentPillBackground),
            accentForeground: UIColor(accentForeground),
            tagBackground: UIColor(Color(hex: Self.sentenceTag(dark: colorScheme == .dark).background)),
            tagForeground: UIColor(Color(hex: Self.sentenceTag(dark: colorScheme == .dark).text)),
            accentBorder: UIColor(accentForeground.opacity(0.35)),
            normalBackground: UIColor(pillBackground.opacity(0.75)),
            normalForeground: UIColor.label,
            normalBorder: UIColor(Color.primary.opacity(0.08)),
            subtleForeground: UIColor.secondaryLabel
        )
    }
}

// MARK: - Typeless-Style In-Keyboard Live Voice Panel (Exact 270 pt Frame)

private struct LiveVoicePanelView: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        VoiceRecordingControls(
            placement: .keyboard, recognizing: model.banner == .recognizing && !model.recordingLive,
            elapsedSeconds: model.voiceElapsedSeconds, level: model.voiceAudioLevel, preview: model.voicePreviewText,
            cancel: { model.cancelVoice() }, finish: { model.voiceKey() }
        )
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .padding(.horizontal, 12)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Gboard Taiwan Daqian Zhuyin Main Board (Native UIKit Multi-Touch Rollover + Invisible Touch Resizing)

private struct ZhuyinBoard: View {
    @ObservedObject var model: KeyboardModel
    weak var controller: UIInputViewController?
    let palette: GboardPalette
    let showGlobe: Bool

    @State private var activeResolution: TouchResolution?
    @State private var isBackspacePressed = false
    @State private var activeRow5Popup = false
    @StateObject private var flusher = MultiTouchRolloverFlusher()

    private let keySpacing: CGFloat = GboardKeyboardMetrics.keySpacing
    private let rowSpacing: CGFloat = GboardKeyboardMetrics.rowSpacing
    private let keyHeight: CGFloat = GboardKeyboardMetrics.keyHeight

    private var activeRowIndex: Int? {
        guard let key = activeResolution?.key else { return nil }
        for (idx, row) in KeyboardLayout.rows.enumerated() where row.contains(key) {
            return idx
        }
        return nil
    }

    var body: some View {
        GeometryReader { geo in
            let usableWidth = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: geo.size.width)
            let unitWidth = GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: geo.size.width)
            let pitch = GboardKeyboardMetrics.columnPitch(forKeyboardWidth: geo.size.width)
            let fourRowHeight = GboardKeyboardMetrics.fourRowGridHeight
            let isDynamicAutoSwap = model.keycapLegendMode == .dynamicAutoSwap
            let row5 = GboardKeyboardMetrics.row5Layout(
                forKeyboardWidth: geo.size.width,
                showGlobe: showGlobe
            )
            let visualLead: KeycapVisualLead = isDynamicAutoSwap ? model.keycapVisualLead : .zhuyin
            // Drawing and hit-testing read the same alignment, so touch offsets match key centers.
            let alignment = model.zhuyinLayoutAlignment
            let rowInset = CGFloat(alignment.rowInsetPitchFraction)
            let keyGeometries = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: geo.size.width, alignment: alignment)
            let backspaceFrame = GboardKeyboardMetrics.backspaceFrame(forKeyboardWidth: geo.size.width)

            VStack(spacing: rowSpacing) {
                // 4-row character grid: pure visual SwiftUI keycaps (.allowsHitTesting(false))
                // driven by a SINGLE native UIKit MultiTouchTouchCaptureView (isMultipleTouchEnabled = true)
                // so fast two-thumb rollover NEVER drops keys and SwiftUI never competes with UIKit.
                VStack(spacing: rowSpacing) {
                    // Row 1: 11 keys edge-to-edge (ㄅ ㄉ ˇ ˋ ㄓ ˊ ˙ ㄚ ㄞ ㄢ ㄦ)
                    zhuyinRow(
                        KeyboardLayout.rows[0],
                        unitWidth: unitWidth,
                        visualLead: visualLead,
                        animateVisualLead: isDynamicAutoSwap
                    )
                    .zIndex(activeRowIndex == 0 ? 50 : 1)

                    // Row 2: 10 keys, uniform unitWidth, subtle inset (0.34× left, 0.66× right, measured 1:1 Gboard iOS)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                            .frame(width: pitch * rowInset)
                        zhuyinRow(
                            KeyboardLayout.rows[1],
                            unitWidth: unitWidth,
                            visualLead: visualLead,
                            animateVisualLead: isDynamicAutoSwap
                        )
                        Spacer(minLength: 0)
                            .frame(width: pitch * (1 - rowInset))
                    }
                    .zIndex(activeRowIndex == 1 ? 50 : 1)

                    // Row 3: 10 keys, uniform unitWidth, QWERTY staircase (0.66× left, 0.34× right, mirror of Row 2)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                            .frame(width: pitch * rowInset)
                        zhuyinRow(
                            KeyboardLayout.rows[2],
                            unitWidth: unitWidth,
                            visualLead: visualLead,
                            animateVisualLead: isDynamicAutoSwap
                        )
                        Spacer(minLength: 0)
                            .frame(width: pitch * (1 - rowInset))
                    }
                    .zIndex(activeRowIndex == 2 ? 50 : 1)

                    // Row 4: 10 Zhuyin keys + ⌫ = 11 keys edge-to-edge, uniform unitWidth matching Row 1
                    HStack(spacing: keySpacing) {
                        ForEach(KeyboardLayout.rows[3], id: \.self) { key in
                            ZhuyinKeyCap(
                                key: key,
                                zhuyin: Layout.zhuyinSymbol(for: key) ?? String(key),
                                visualLead: visualLead,
                                animateVisualLead: isDynamicAutoSwap,
                                isPressed: activeResolution?.key == key,
                                palette: palette,
                                height: keyHeight,
                                showHomingIndicator: model.homingHapticsEnabled
                            ) {
                                model.press(.char(key))
                            }
                            .frame(width: unitWidth)
                        }
                        BackspaceKeyCap(
                            isPressed: isBackspacePressed,
                            palette: palette,
                            height: keyHeight
                        ) {
                            model.press(.backspace)
                        }
                        .frame(width: unitWidth)
                        .accessibilityIdentifier("backspaceKey")
                    }
                    .zIndex(activeRowIndex == 3 ? 50 : 1)
                }
                .allowsHitTesting(false)
                .frame(width: usableWidth, height: fourRowHeight, alignment: .topLeading)
                .overlay(alignment: .top) {
                    MultiTouchTouchCaptureView(
                        backspaceFrame: backspaceFrame,
                        flusher: flusher,
                        resolveChar: { x, y in
                            model.resolveZhuyinTouch(
                                x: x,
                                y: y,
                                keys: keyGeometries,
                                keyboardWidth: Double(usableWidth)
                            )
                        },
                        onCharTouchDown: { model.keyHaptics.touchDown($0.key) },
                        onCommitChar: { resolved, needsHaptic in
                            model.commitResolvedZhuyinTouch(resolved, needsHaptic: needsHaptic)
                        },
                        onBackspace: {
                            model.press(.backspace)
                        },
                        onHighlightChange: { resolved in
                            activeResolution = resolved
                        },
                        onBackspaceSwipe: model.isTrialEnabled(.backspaceSwipeDelete)
                            ? { words, ended in
                                model.backspaceSwipe(words: words, ended: ended)
                            } : nil,
                        onBackspacePressedChange: { pressed in
                            isBackspacePressed = pressed
                        }
                    )
                    .frame(width: usableWidth, height: fourRowHeight)
                }
                .zIndex(activeResolution != nil ? 50 : 1)

                // Row 5: Clean Gboard bottom utility bar (`EN / 注` lives in the top-right bar)
                // `[?123] [，] [🌐?] [        空白        ] [。] [確認/↵]`
                HStack(spacing: row5.spacing) {
                    FunctionalActionKey(label: "?123", fontSize: 13.5, palette: palette, height: keyHeight) {
                        flusher.flushPendingCharTouches()
                        model.switchPage(.symbols1)
                    }
                    .frame(width: row5.symbolsWidth)
                    .accessibilityIdentifier("symbolsKey")

                    PopupPunctuationKey(
                        primary: "，",
                        alternatives: ["，", "、", "；", "："],
                        expandLeft: false,
                        palette: palette,
                        height: keyHeight,
                        onPopupChange: { open in activeRow5Popup = open },
                        onTouchDown: { model.keyHaptics.touchDown() },
                        onStep: { model.popupSelectionStepped() }
                    ) { char, needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.pressPunctuation(char, needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.commaWidth)
                    .accessibilityIdentifier("commaKey")

                    if showGlobe {
                        GlobeKey(controller: controller, backgroundColor: palette.globeUIColor)
                            .frame(width: row5.globeWidth, height: keyHeight)
                    }

                    SpacebarKey(
                        label: "空白",
                        sublabel: "ˉ",
                        palette: palette,
                        height: keyHeight,
                        onTap: { needsHaptic in
                            flusher.flushPendingCharTouches()
                            model.press(.space, needsHaptic: needsHaptic)
                        },
                        onTouchDown: { model.keyHaptics.touchDown() },
                        glideHint: model.spacebarGlideHint,
                        onPress: { model.spacebarTouchDown() },
                        onGlideBegan: { model.beginSpacebarGlide(needsHaptic: $0) },
                        onGlide: { delta in model.glideCursor(by: delta) },
                        onGlideEnd: { model.endSpacebarGlide(cancelled: $0) },
                        onFlick: model.canCorrectWithSpacebar ? { direction, needsHaptic in
                            flusher.flushPendingCharTouches()
                            return model.handleSpacebarShortFlick(direction, now: ProcessInfo.processInfo.systemUptime, needsHaptic: needsHaptic)
                        } : nil,
                        unfinished: { model.spacebarSyllableIsUnfinished },
                        slidePosition: { model.draftSlidePosition },
                        onSlide: { model.slideDraftCaret(by: $0) },
                        speedMode: model.glideSpeedMode,
                        keyboardWidth: geo.size.width,
                        usageMonitor: model.showsUsage ? model.usageMonitor : nil
                    )
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("spaceKey")

                    PopupPunctuationKey(
                        primary: "。",
                        alternatives: ["。", "？", "！", "…", "～"],
                        expandLeft: true,
                        palette: palette,
                        height: keyHeight,
                        onPopupChange: { open in activeRow5Popup = open },
                        onTouchDown: { model.keyHaptics.touchDown() },
                        onStep: { model.popupSelectionStepped() }
                    ) { char, needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.pressPunctuation(char, needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.periodWidth)
                    .accessibilityIdentifier("periodKey")

                    ReturnActionKey(
                        presentation: model.returnKeyPresentation(composing: model.isComposing),
                        palette: palette,
                        height: keyHeight,
                        onTouchDown: { model.keyHaptics.touchDown() }
                    ) { needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.press(.enter, needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.returnWidth)
                }
                .zIndex(activeRow5Popup ? 50 : 1)
            }
            .padding(.horizontal, GboardKeyboardMetrics.horizontalPadding)
            .padding(.top, GboardKeyboardMetrics.topPadding)
            .padding(.bottom, GboardKeyboardMetrics.bottomPadding)
        }
    }

    private func zhuyinRow(
        _ keys: [Character],
        unitWidth: CGFloat,
        visualLead: KeycapVisualLead,
        animateVisualLead: Bool
    ) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(keys, id: \.self) { key in
                ZhuyinKeyCap(
                    key: key,
                    zhuyin: Layout.zhuyinSymbol(for: key) ?? String(key),
                    visualLead: visualLead,
                    animateVisualLead: animateVisualLead,
                    isPressed: activeResolution?.key == key,
                    palette: palette,
                    height: keyHeight,
                    showHomingIndicator: model.homingHapticsEnabled
                ) {
                    model.press(.char(key))
                }
                .frame(width: unitWidth)
            }
        }
    }
}

// MARK: - 26-Key English QWERTY Board (Native UIKit Multi-Touch Rollover + Exact iPhone Proportions)

private struct EnglishBoard: View {
    @ObservedObject var model: KeyboardModel
    weak var controller: UIInputViewController?
    let palette: GboardPalette
    let showGlobe: Bool

    @State private var activeResolution: TouchResolution?
    @State private var isBackspacePressed = false
    @State private var isShiftPressed = false
    @State private var activeRow5Popup = false
    @StateObject private var flusher = MultiTouchRolloverFlusher()

    private let keySpacing: CGFloat = GboardKeyboardMetrics.englishKeySpacing
    private let rowSpacing: CGFloat = GboardKeyboardMetrics.englishRowSpacing
    private let keyHeight: CGFloat = GboardKeyboardMetrics.englishKeyHeight
    private let modifierGap: CGFloat = GboardKeyboardMetrics.englishModifierGap

    private var isUppercase: Bool { model.shiftState != .off }

    private var activeRowIndex: Int? {
        guard let key = activeResolution?.key else { return nil }
        for (idx, row) in GboardEnglishGeometry.rows.enumerated() where row.contains(key) {
            return idx
        }
        return nil
    }

    var body: some View {
        GeometryReader { geo in
            let usableWidth = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: geo.size.width)
            let unitWidth = GboardKeyboardMetrics.englishUnitKeyWidth(forKeyboardWidth: geo.size.width)
            let homeRowInset = GboardKeyboardMetrics.englishHomeRowInset(forKeyboardWidth: geo.size.width)
            let modifierWidth = GboardKeyboardMetrics.englishModifierWidth(forKeyboardWidth: geo.size.width)
            let letterGridHeight = GboardKeyboardMetrics.englishThreeRowGridHeight
            let keyGeometries = GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: geo.size.width)
            let shiftFrame = GboardKeyboardMetrics.englishShiftFrame(forKeyboardWidth: geo.size.width)
            let backspaceFrame = GboardKeyboardMetrics.englishBackspaceFrame(forKeyboardWidth: geo.size.width)
            let row5 = GboardKeyboardMetrics.englishRow5Layout(
                forKeyboardWidth: geo.size.width,
                showGlobe: showGlobe
            )

            VStack(spacing: rowSpacing) {
                // Gboard iOS 1:1 giant-keycap letter grid (`Q..P`, centered `A..L`, `⇧ Z..M ⌫`):
                // 46.25 pt keys + 11 pt row gaps; with the utility row the board is exactly as tall as Zhuyin (ΔY = 0).
                VStack(spacing: rowSpacing) {
                    // Row 1: Q W E R T Y U I O P (subtle 1..0 digit hints; digits are typed on ?123)
                    HStack(spacing: keySpacing) {
                        ForEach(GboardEnglishGeometry.rows[0], id: \.self) { ch in
                            englishKeyCap(ch, unitWidth: unitWidth, digitHint: Self.digitHints[ch])
                        }
                    }
                    .zIndex(activeRowIndex == 0 ? 50 : 1)

                    // Row 2: A S D F G H J K L (9 uniform keys, centered by 0.5 × pitch)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: homeRowInset)
                        HStack(spacing: keySpacing) {
                            ForEach(GboardEnglishGeometry.rows[1], id: \.self) { ch in
                                englishKeyCap(ch, unitWidth: unitWidth)
                            }
                        }
                        Spacer(minLength: 0).frame(width: homeRowInset)
                    }
                    .zIndex(activeRowIndex == 1 ? 50 : 1)

                    // Row 3: ⇧ + Z X C V B N M + ⌫ (16 pt anti-misclick gaps next to ⇧ and ⌫)
                    HStack(spacing: 0) {
                        ShiftKeyCap(
                            state: model.shiftState,
                            isPressed: isShiftPressed,
                            palette: palette,
                            height: keyHeight
                        ) {
                            model.tapShift()
                        }
                        .frame(width: modifierWidth)
                        .accessibilityIdentifier("shiftKey")

                        Spacer(minLength: 0).frame(width: modifierGap)

                        HStack(spacing: keySpacing) {
                            ForEach(GboardEnglishGeometry.rows[2], id: \.self) { ch in
                                englishKeyCap(ch, unitWidth: unitWidth)
                            }
                        }

                        Spacer(minLength: 0).frame(width: modifierGap)

                        BackspaceKeyCap(
                            isPressed: isBackspacePressed,
                            palette: palette,
                            height: keyHeight
                        ) {
                            model.pressDirectBackspace()
                        }
                        .frame(width: modifierWidth)
                        .accessibilityIdentifier("backspaceKey")
                    }
                    .zIndex(activeRowIndex == 2 ? 50 : 1)
                }
                .allowsHitTesting(false)
                .frame(width: usableWidth, height: letterGridHeight, alignment: .topLeading)
                .overlay {
                    MultiTouchTouchCaptureView(
                        backspaceFrame: backspaceFrame,
                        shiftFrame: shiftFrame,
                        flusher: flusher,
                        resolveChar: { x, y in
                            model.resolveEnglishTouch(
                                x: x,
                                y: y,
                                keys: keyGeometries,
                                keyboardWidth: Double(usableWidth)
                            )
                        },
                        onCharTouchDown: { model.keyHaptics.touchDown($0.key) },
                        onCommitChar: { resolved, needsHaptic in
                            model.commitResolvedEnglishTouch(resolved, needsHaptic: needsHaptic)
                        },
                        onBackspace: {
                            model.pressDirectBackspace()
                        },
                        onShift: {
                            model.tapShift()
                        },
                        onHighlightChange: { resolved in
                            activeResolution = resolved
                        },
                        onBackspaceSwipe: model.isTrialEnabled(.backspaceSwipeDelete)
                            ? { words, ended in model.backspaceSwipe(words: words, ended: ended) } : nil,
                        onBackspacePressedChange: { pressed in
                            isBackspacePressed = pressed
                        },
                        onShiftPressedChange: { pressed in
                            isShiftPressed = pressed
                        }
                    )
                    .frame(width: usableWidth, height: letterGridHeight)
                }
                .zIndex(activeResolution != nil ? 50 : 1)

                // Row 4: `[?123] [,] [🌐?] [        space        ] [.] [↵]` at the giant 46.25 pt key height.
                // Same widths as Zhuyin Row 5 while `EN / 注` stays pinned in the top-right bar.
                HStack(spacing: row5.spacing) {
                    FunctionalActionKey(label: "?123", fontSize: 13.5, palette: palette, height: keyHeight) {
                        flusher.flushPendingCharTouches()
                        model.switchPage(.symbols1)
                    }
                    .frame(width: row5.symbolsWidth)
                    .accessibilityIdentifier("symbolsKey")

                    PlainKeyButton(
                        label: ",",
                        palette: palette,
                        height: keyHeight,
                        onPressChange: { activeRow5Popup = $0 },
                        onTouchDown: { model.keyHaptics.touchDown() }
                    ) { needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.insertDirect(",", needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.commaWidth)
                    .accessibilityIdentifier("englishCommaKey")

                    if showGlobe {
                        GlobeKey(controller: controller, backgroundColor: palette.globeUIColor)
                            .frame(width: row5.globeWidth, height: keyHeight)
                    }

                    SpacebarKey(
                        label: "space",
                        sublabel: nil,
                        palette: palette,
                        height: keyHeight,
                        onTap: { needsHaptic in
                            flusher.flushPendingCharTouches()
                            model.pressDirectSpace(needsHaptic: needsHaptic)
                        },
                        onTouchDown: { model.keyHaptics.touchDown() },
                        onPress: { model.spacebarTouchDown() },
                        onGlideBegan: { model.beginSpacebarGlide(needsHaptic: $0) },
                        onGlide: { delta in model.glideCursor(by: delta) },
                        onGlideEnd: { model.endSpacebarGlide(cancelled: $0) },
                        speedMode: model.glideSpeedMode,
                        keyboardWidth: geo.size.width,
                        usageMonitor: model.showsUsage ? model.usageMonitor : nil
                    )
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("spaceKey")

                    PlainKeyButton(
                        label: ".",
                        palette: palette,
                        height: keyHeight,
                        onPressChange: { activeRow5Popup = $0 },
                        onTouchDown: { model.keyHaptics.touchDown() }
                    ) { needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.insertDirect(".", needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.periodWidth)
                    .accessibilityIdentifier("englishPeriodKey")

                    ReturnActionKey(presentation: model.returnKeyPresentation(composing: model.isEnglishComposing),
                                    palette: palette, height: keyHeight,
                                    onTouchDown: { model.keyHaptics.touchDown() }) { needsHaptic in
                        flusher.flushPendingCharTouches()
                        model.pressDirectReturn(needsHaptic: needsHaptic)
                    }
                    .frame(width: row5.returnWidth)
                }
                .zIndex(activeRow5Popup ? 50 : 1)
            }
            .padding(.horizontal, GboardKeyboardMetrics.englishHorizontalPadding)
            .padding(.top, GboardKeyboardMetrics.englishTopPadding)
            .padding(.bottom, GboardKeyboardMetrics.englishBottomPadding)
        }
    }

    /// Gboard-style top-right digit cues on the `Q..P` row (visual only; digits are typed on `?123`).
    private static let digitHints: [Character: String] = [
        "q": "1", "w": "2", "e": "3", "r": "4", "t": "5", "y": "6", "u": "7", "i": "8", "o": "9", "p": "0",
    ]

    private func englishKeyCap(_ ch: Character, unitWidth: CGFloat, digitHint: String? = nil) -> some View {
        let display = isUppercase ? String(ch).uppercased() : String(ch)
        return EnglishKeyCap(
            label: display,
            isPressed: activeResolution?.key == ch,
            palette: palette,
            height: keyHeight,
            showHomingIndicator: model.homingHapticsEnabled && IOSKeyboardHomingKey.isHomingKey(ch),
            digitHint: digitHint
        ) {
            model.typeEnglishCharacter(display)
        }
        .frame(width: unitWidth)
        .accessibilityIdentifier("en-key-\(ch)")
    }
}

// MARK: - Numbers & Symbols Sub-Layouts (?123 and #+=)

private struct SymbolsBoard: View {
    @ObservedObject var model: KeyboardModel
    weak var controller: UIInputViewController?
    let palette: GboardPalette
    let showGlobe: Bool
    let pageTwo: Bool

    @State private var activePopupRow: Int?

    private static let page1Rows: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["，", "。", "？", "！", "、", "：", "「", "」", "（", "）"],
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'", "…", "～"],
    ]

    private static let page2Rows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
        ["；", "『", "』", "《", "》", "【", "】", "—", "·", "￥"],
        [".", ",", "?", "!", "'", "\"", "`"],
    ]

    private let keySpacing: CGFloat = GboardKeyboardMetrics.keySpacing
    private let rowSpacing: CGFloat = GboardKeyboardMetrics.rowSpacing
    private let keyHeight: CGFloat = GboardKeyboardMetrics.keyHeight

    private var rows: [[String]] { pageTwo ? Self.page2Rows : Self.page1Rows }

    var body: some View {
        VStack(spacing: rowSpacing) {
            symbolRow(rows[0], rowIndex: 0)
                .zIndex(activePopupRow == 0 ? 50 : 1)
            symbolRow(rows[1], rowIndex: 1)
                .zIndex(activePopupRow == 1 ? 50 : 1)
            symbolRow(rows[2], rowIndex: 2)
                .zIndex(activePopupRow == 2 ? 50 : 1)

            HStack(spacing: keySpacing) {
                FunctionalActionKey(
                    label: pageTwo ? "123" : "#+=",
                    fontSize: 13.5,
                    palette: palette,
                    height: keyHeight
                ) {
                    model.switchPage(pageTwo ? .symbols1 : .symbols2)
                }
                .frame(width: 52)

                ForEach(rows[3], id: \.self) { sym in
                    PlainKeyButton(
                        label: sym,
                        fontSize: 18,
                        palette: palette,
                        height: keyHeight,
                        onPressChange: { pressed in activePopupRow = pressed ? 3 : nil },
                        onTouchDown: { model.keyHaptics.touchDown() }
                    ) { needsHaptic in
                        model.insertSymbol(sym, needsHaptic: needsHaptic)
                    }
                }

                RepeatBackspaceKey(palette: palette, height: keyHeight) {
                    model.pressDirectBackspace()
                }
                .frame(width: 52)
            }
            .zIndex(activePopupRow == 3 ? 50 : 1)

            HStack(spacing: 5) {
                FunctionalActionKey(
                    label: model.isSecureInput ? "ABC" : "注",
                    fontSize: 15,
                    palette: palette,
                    height: keyHeight
                ) {
                    model.switchPage(model.isSecureInput ? .english : .zhuyin)
                }
                .frame(width: 52)

                if showGlobe {
                    GlobeKey(controller: controller, backgroundColor: palette.globeUIColor)
                        .frame(width: 40, height: keyHeight)
                }

                FunctionalActionKey(
                    label: "ABC",
                    fontSize: 13.5,
                    palette: palette,
                    height: keyHeight
                ) {
                    model.switchPage(.english)
                }
                .frame(width: 46)

                SpacebarKey(
                    label: "空白",
                    sublabel: nil,
                    palette: palette,
                    height: keyHeight,
                    onTap: { model.pressDirectSpace(needsHaptic: $0) },
                    onTouchDown: { model.keyHaptics.touchDown() },
                    onPress: { model.spacebarTouchDown() },
                    onGlideBegan: { model.beginSpacebarGlide(needsHaptic: $0) },
                    onGlide: { delta in model.glideCursor(by: delta) },
                    onGlideEnd: { model.endSpacebarGlide(cancelled: $0) },
                    speedMode: model.glideSpeedMode,
                    usageMonitor: model.showsUsage ? model.usageMonitor : nil
                )
                .frame(maxWidth: .infinity)

                ReturnActionKey(presentation: model.returnKeyPresentation(composing: false), palette: palette,
                                height: keyHeight, onTouchDown: { model.keyHaptics.touchDown() }) { needsHaptic in
                    model.pressDirectReturn(needsHaptic: needsHaptic)
                }
                .frame(width: 64)
            }
            .zIndex(activePopupRow == 4 ? 50 : 1)
        }
        .padding(.horizontal, GboardKeyboardMetrics.horizontalPadding)
        .padding(.top, GboardKeyboardMetrics.topPadding)
        .padding(.bottom, GboardKeyboardMetrics.bottomPadding)
    }

    private func symbolRow(_ symbols: [String], rowIndex: Int) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(symbols, id: \.self) { sym in
                PlainKeyButton(
                    label: sym,
                    fontSize: 18,
                    palette: palette,
                    height: keyHeight,
                    onPressChange: { pressed in activePopupRow = pressed ? rowIndex : nil },
                    onTouchDown: { model.keyHaptics.touchDown() }
                ) { needsHaptic in
                    model.insertSymbol(sym, needsHaptic: needsHaptic)
                }
            }
        }
    }
}

// MARK: - Keycap Components & Floating Preview Popups

private struct GboardKeyStyle: ButtonStyle {
    let previewText: String
    var previewColor: Color = .primary
    let palette: GboardPalette
    let onPressChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? palette.keyPressedBackground : palette.keyBackground,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .overlay(alignment: .top) {
                if configuration.isPressed {
                    Text(previewText)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(previewColor)
                        .frame(width: 42, height: 44)
                        .background(
                            palette.popupBackground,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
                        .offset(y: -48)
                        .allowsHitTesting(false)
                }
            }
            .zIndex(configuration.isPressed ? 100 : 0)
            .onChange(of: configuration.isPressed) { _, pressed in
                onPressChange(pressed)
            }
    }
}

/// Dual-color Zhuyin/English keycap driven by the 4-row grid's Spatial-LM touch gesture.
/// - Static dual-color (default, zero flicker): 17.5 pt semibold white/#111827 Zhuyin lower-left;
///   26 English letters in UPPERCASE 11.5 pt regular system blue (Spec 061 KC2) top-right;
///   digits/punctuation in subtle 9.5 pt muted gray.
/// - Dynamic Scheme B English-Lead: 26 English letters swap to 17.5 pt bold sky-blue UPPERCASE
///   lower-left with subtle 10 pt muted gray Zhuyin top-right.
private struct ZhuyinKeyCap: View {
    let key: Character
    let zhuyin: String
    let visualLead: KeycapVisualLead
    let animateVisualLead: Bool
    let isPressed: Bool
    let palette: GboardPalette
    let height: CGFloat
    /// Draw the subtle F (ㄑ) / J (ㄨ) homing ridge when homing feedback is on.
    let showHomingIndicator: Bool
    let onAccessibilityTap: () -> Void

    private var isEnglishLetter: Bool { key.isASCII && key.isLetter }
    private var hasHomingRidge: Bool { showHomingIndicator && IOSKeyboardHomingKey.isHomingKey(key) }
    private var uppercaseLetter: String { String(key).uppercased() }
    private var isEnglishProminent: Bool { visualLead == .english && isEnglishLetter }
    private var previewText: String { isEnglishProminent ? uppercaseLetter : zhuyin }
    private var previewColor: Color { isEnglishProminent ? palette.englishAccent : palette.zhuyinPrimary }

    var body: some View {
        ZStack {
            if isEnglishProminent {
                // Scheme B English-Lead: big sky-blue UPPERCASE English lower-left + muted Zhuyin top-right
                Text(uppercaseLetter)
                    .font(.system(size: 17.5, weight: .bold))
                    .foregroundStyle(palette.englishAccent)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 4)
                    .padding(.bottom, 3)

                Text(zhuyin)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.mutedHint)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 2)
                    .padding(.trailing, 2.5)
            } else {
                // Static dual-color / Zhuyin-Lead (also preserves clear tones/punctuation during English-Lead)
                Text(zhuyin)
                    .font(.system(size: visualLead == .english ? 17 : 18.5, weight: .semibold))
                    .foregroundStyle(visualLead == .english ? palette.zhuyinPrimary.opacity(0.82) : palette.zhuyinPrimary)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 3.5)
                    .padding(.bottom, 3)

                Text(isEnglishLetter ? (palette.englishSubLabel == nil ? "" : uppercaseLetter) : String(key))
                    .font(
                        isEnglishLetter
                            ? .system(size: 11.5, weight: GboardPalette.englishSubLabelWeight)
                            : .system(size: 9.5, weight: .regular, design: .rounded)
                    )
                    .foregroundStyle(isEnglishLetter ? (palette.englishSubLabel ?? palette.mutedHint) : palette.mutedHint)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 2)
                    .padding(.trailing, 2.5)
            }
        }
        .animation(animateVisualLead ? .easeInOut(duration: 0.12) : nil, value: visualLead)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            isPressed ? palette.keyPressedBackground : palette.keyBackground,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
        .overlay(alignment: .bottom) {
            // Physical-keyboard homing bar: centered below the glyphs (the Zhuyin glyph sits
            // bottom-leading with 3pt padding, so a 1.5pt inset keeps the 10pt bar clear of it).
            if hasHomingRidge {
                Capsule()
                    .fill(palette.zhuyinPrimary.opacity(0.45))
                    .frame(width: 10, height: 1.5)
                    .padding(.bottom, 1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .top) {
            if isPressed {
                Text(previewText)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(previewColor)
                    .frame(width: 42, height: 44)
                    .background(
                        palette.popupBackground,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
                    .offset(y: -48)
                    .allowsHitTesting(false)
            }
        }
        .zIndex(isPressed ? 100 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(zhuyin)
        .accessibilityIdentifier("key-\(key)")
        .accessibilityAction { onAccessibilityTap() }
    }
}

/// Pure visual 26-key English letter keycap driven by `MultiTouchTouchCaptureView` (no inner Button).
private struct EnglishKeyCap: View {
    let label: String
    let isPressed: Bool
    let palette: GboardPalette
    let height: CGFloat
    /// Draw the subtle F / J homing ridge (caller decides; label may be upper- or lowercase).
    let showHomingIndicator: Bool
    /// Optional muted top-right digit cue (`Q→1` … `P→0`), purely visual.
    var digitHint: String? = nil
    let onAccessibilityTap: () -> Void

    var body: some View {
        Text(label)
            .font(.system(size: 22, weight: .regular))
            .foregroundStyle(.primary)
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                isPressed ? palette.keyPressedBackground : palette.keyBackground,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .overlay(alignment: .topTrailing) {
                if let digitHint {
                    Text(digitHint)
                        .font(.system(size: 9.5, weight: .regular))
                        .foregroundStyle(palette.mutedHint)
                        .padding(.top, 2.5)
                        .padding(.trailing, 3)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottom) {
                // Centered homing bar below the vertically centered F / J glyph.
                if showHomingIndicator {
                    Capsule()
                        .fill(Color.primary.opacity(0.38))
                        .frame(width: 10, height: 1.5)
                        .padding(.bottom, 3)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .top) {
                if isPressed {
                    Text(label)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 48)
                        .background(
                            palette.popupBackground,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
                        .offset(y: -52)
                        .allowsHitTesting(false)
                }
            }
            .zIndex(isPressed ? 100 : 0)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(label)
            .accessibilityAction { onAccessibilityTap() }
    }
}

/// Pure visual Shift keycap driven by `MultiTouchTouchCaptureView` on the 26-key English board.
private struct ShiftKeyCap: View {
    let state: ShiftState
    let isPressed: Bool
    let palette: GboardPalette
    let height: CGFloat
    let onAccessibilityTap: () -> Void

    private var iconName: String {
        switch state {
        case .off: return "shift"
        case .once: return "shift.fill"
        case .capsLock: return "capslock.fill"
        }
    }

    private var backgroundColor: Color {
        if isPressed {
            return state == .off ? palette.functionalKeyPressed : palette.keyPressedBackground
        }
        return state == .off ? palette.functionalKey : palette.keyBackground
    }

    var body: some View {
        Image(systemName: iconName)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(state == .off ? .primary : palette.accentForeground)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                backgroundColor,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(state == .capsLock ? "大寫鎖定" : "大寫")
            .accessibilityAction { onAccessibilityTap() }
    }
}

/// Pure visual Backspace keycap driven by `MultiTouchTouchCaptureView` (repeat timer lives in UIKit).
private struct BackspaceKeyCap: View {
    let isPressed: Bool
    let palette: GboardPalette
    let height: CGFloat
    let onAccessibilityTap: () -> Void

    var body: some View {
        Image(systemName: "delete.left")
            .font(.system(size: 15.5, weight: .medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                isPressed ? palette.functionalKeyPressed : palette.functionalKey,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("刪除")
            .accessibilityAction { onAccessibilityTap() }
    }
}

/// Compact distinct Row 5 quick-switch key (`EN` on Zhuyin board, `注` on 26-key English board).
private struct LanguageSwitchKey: View {
    let label: String
    let fontSize: CGFloat
    let foreground: Color
    let palette: GboardPalette
    let height: CGFloat
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(disabled ? palette.mutedHint : foreground)
                .minimumScaleFactor(0.8)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
        .buttonStyle(FunctionalKeyStyle(palette: palette))
        .disabled(disabled)
    }
}

/// Observes a single contact without replacing the button's normal activation.
private struct KeyTouchDown: ViewModifier {
    let action: () -> Void
    @GestureState private var trackingTouch = false
    @State private var started = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .updating($trackingTouch) { _, tracking, _ in tracking = true }
                    .onChanged { _ in
                        guard !started else { return }
                        started = true
                        action()
                    }
            )
            .onChange(of: trackingTouch) { _, tracking in
                if !tracking { started = false }
            }
    }
}

private struct PlainKeyButton: View {
    let label: String
    var fontSize: CGFloat = 21
    let palette: GboardPalette
    let height: CGFloat
    let onPressChange: (Bool) -> Void
    let onTouchDown: () -> Bool
    let action: (Bool) -> Void

    @State private var needsHaptic = true

    var body: some View {
        Button {
            action(needsHaptic)
            needsHaptic = true
        } label: {
            Text(label)
                .font(.system(size: fontSize, weight: .regular))
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
        .buttonStyle(GboardKeyStyle(previewText: label, palette: palette, onPressChange: onPressChange))
        .modifier(KeyTouchDown { needsHaptic = onTouchDown() })
        .accessibilityAction { action(true) }
    }
}

private struct FunctionalKeyStyle: ButtonStyle {
    let palette: GboardPalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? palette.functionalKeyPressed : palette.functionalKey,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
    }
}

private struct FunctionalActionKey: View {
    let label: String
    let fontSize: CGFloat
    let palette: GboardPalette
    let height: CGFloat
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(disabled ? .tertiary : .primary)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
        .buttonStyle(FunctionalKeyStyle(palette: palette))
        .disabled(disabled)
    }
}

private struct ReturnActionKey: View {
    let presentation: ReturnKeyPresentation
    let palette: GboardPalette
    let height: CGFloat
    let onTouchDown: () -> Bool
    let action: (Bool) -> Void

    @State private var needsHaptic = true

    private var appearance: (background: UInt32, foreground: UInt32) {
        KeyboardColorTokens.prominentAccent(dark: palette.colorScheme == .dark, increasedContrast: palette.increasedContrast)
    }

    var body: some View {
        Button {
            action(needsHaptic)
            needsHaptic = true
        } label: {
            Group {
                switch presentation.content {
                case let .symbol(name, points):
                    Image(systemName: name)
                        .font(.system(size: CGFloat(points), weight: .medium))
                case let .text(title):
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .minimumScaleFactor(0.8)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(Color(hex: presentation.usesAccent ? appearance.foreground :
                KeyboardColorTokens.returnLineBreakForeground(dark: palette.colorScheme == .dark,
                                                              increasedContrast: palette.increasedContrast)))
            .frame(maxWidth: .infinity)
            .frame(height: height)
        }
        .buttonStyle(CapsuleStyle(palette: palette, accent: presentation.usesAccent ? Color(hex: appearance.background) : nil))
        .modifier(KeyTouchDown { needsHaptic = onTouchDown() })
        .accessibilityAction { action(true) }
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityIdentifier("returnKey")
    }

    private struct CapsuleStyle: ButtonStyle {
        let palette: GboardPalette
        let accent: Color?

        func makeBody(configuration: Configuration) -> some View {
            let fill = accent ?? (configuration.isPressed ? palette.functionalKeyPressed : palette.functionalKey)
            let shadow = palette.colorScheme == .dark ? Color.clear : palette.keyShadow
            return configuration.label
                .background { Capsule().fill(fill).shadow(color: shadow, radius: 0.5, x: 0, y: 1) }
                .contentShape(Rectangle())
        }
    }
}

/// Backspace key with instant initial delete and press-and-hold continuous repeat delete.
private struct RepeatBackspaceKey: View {
    let palette: GboardPalette
    let height: CGFloat
    let onDelete: () -> Void

    @State private var isPressed = false
    @State private var initialDelayWork: DispatchWorkItem?
    @State private var repeatTimer: Timer?

    var body: some View {
        Image(systemName: "delete.left")
            .font(.system(size: 15.5, weight: .medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                isPressed ? palette.functionalKeyPressed : palette.functionalKey,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        onDelete()
                        startRepeat()
                    }
                    .onEnded { _ in
                        stopRepeat()
                    }
            )
            .onDisappear { stopRepeat() }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("刪除")
    }

    private func startRepeat() {
        initialDelayWork?.cancel()
        let work = DispatchWorkItem {
            repeatTimer?.invalidate()
            repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
                MainActor.assumeIsolated { onDelete() }
            }
        }
        initialDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
    }

    private func stopRepeat() {
        isPressed = false
        initialDelayWork?.cancel()
        initialDelayWork = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}

/// Gboard spacebar: tap inserts Space/1st-tone, horizontal drag glides the cursor left/right.
private struct SpacebarKey: View {
    let label: String
    let sublabel: String?
    let palette: GboardPalette
    let height: CGFloat
    let onTap: (Bool) -> Void
    let onTouchDown: () -> Bool
    /// The glide hint: 「移動游標」, or 「選要改的字」 when the glide picks draft grains (Spec 057).
    var glideHint = "移動游標"
    /// Spec 060 SG1: touch-down, so the glide haptics are warm before the first step.
    var onPress: () -> SpacebarFlickDistance = { .defaultDistance }
    /// Spec 060 SG1: the drag crossed the glide threshold.
    var onGlideBegan: (Bool) -> Void = { _ in }
    let onGlide: (Int) -> Void
    var onGlideEnd: (Bool) -> Void = { _ in }
    var onFlick: ((SpacebarFlickDirection, Bool) -> Bool)?
    var unfinished: () -> Bool = { false }
    var slidePosition: () -> (position: Int, grainCount: Int, lowerBound: Int)? = { nil }
    var onSlide: (Int) -> Void = { _ in }
    /// Spec 061 GL1: step size and edge auto-scroll (`SpacebarGlideStepper`).
    var speedMode: SpacebarGlideSpeedMode = .defaultMode
    /// The keyboard width for the edge band (the keyboard spans the screen in portrait); 0 = off.
    var keyboardWidth: CGFloat = 0
    /// Spec 063 US2: the usage line; `nil` while it is off.
    var usageMonitor: KeyboardUsageMonitor?

    @State private var isPressed = false
    @State private var needsHaptic = true
    @State private var isGliding = false
    @State private var flick = SpacebarFlick()
    @State private var tracksCorrection = false
    @State private var flickConsumed = false
    @State private var holdWork: DispatchWorkItem?
    @State private var pressStartedAt: TimeInterval = 0
    @State private var stepper = SpacebarGlideStepper(mode: .defaultMode)
    @State private var edgeTimer: Timer?
    @State private var edgeDirection = 0
    /// Resets on end and on a system cancel (where `onEnded` never runs), so `onGlideEnd` always fires.
    @GestureState private var isDragActive = false

    var body: some View {
        let isSliding = isPressed && tracksCorrection && flick.isSliding
        HStack(spacing: 4) {
            if isSliding {
                Text("◀ 滑動游標 ▶").font(.system(size: 13, weight: .medium)).foregroundStyle(palette.accentForeground)
            } else if isGliding {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.accentForeground)
                Text(glideHint).font(.system(size: 13, weight: .medium)).foregroundStyle(palette.accentForeground)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.accentForeground)
            } else {
                Text(label)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.primary.opacity(0.85))
                if let sublabel {
                    Text(sublabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.75))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            // Spec 060 SG1: a clear accent tint while gliding.
            isGliding || isSliding ? palette.accentPillBackground : (isPressed ? palette.keyPressedBackground : palette.keyBackground),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            if isGliding {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.accentForeground.opacity(0.45), lineWidth: 1)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let usageMonitor, !isGliding {
                KeyboardUsageLine(monitor: usageMonitor, colorScheme: palette.colorScheme)
            }
        }
        .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($isDragActive) { _, active, _ in active = true }
                .onChanged { value in
                    if !isPressed {
                        isPressed = true
                        isGliding = false
                        needsHaptic = onTouchDown()
                        let distance = onPress()
                        tracksCorrection = onFlick != nil
                        flickConsumed = false
                        pressStartedAt = ProcessInfo.processInfo.systemUptime
                        if tracksCorrection {
                            flick = SpacebarFlick(distance: distance, unfinished: unfinished())
                            let work = DispatchWorkItem {
                                if isPressed, slidePosition() != nil,
                                   flick.beginSlide(after: ProcessInfo.processInfo.systemUptime - pressStartedAt) {
                                    onSlide(0)
                                }
                            }
                            holdWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + SpacebarFlick.holdDuration, execute: work)
                        } else {
                            stepper = SpacebarGlideStepper(mode: speedMode)
                        }
                    }
                    let x = Double(value.translation.width), y = Double(value.translation.height)
                    if tracksCorrection {
                        let elapsed = ProcessInfo.processInfo.systemUptime - pressStartedAt
                        if let position = slidePosition() {
                            if flick.beginSlide(after: elapsed, x: x) { onSlide(0) }
                            if flick.isSliding {
                                let steps = flick.slide(x: x, position: position.position, grainCount: position.grainCount,
                                                       lowerBound: position.lowerBound)
                                if steps != 0 { onSlide(steps) }
                                return
                            }
                        }
                        if let direction = flick.update(x: x, y: y) {
                            flickConsumed = onFlick?(direction, needsHaptic) == true
                            if !flickConsumed { flick.preventSlide() }
                        }
                        return
                    }
                    let steps = stepper.update(translation: x,
                                               time: ProcessInfo.processInfo.systemUptime)
                    if !isGliding, stepper.isGliding {
                        isGliding = true
                        onGlideBegan(needsHaptic)
                    }
                    if steps != 0 {
                        onGlide(steps)
                    }
                    updateEdgeScroll(stepper.edgeDirection(fingerX: Double(value.location.x),
                                                           keyboardWidth: Double(keyboardWidth)))
                }
                .onEnded { value in
                    let shouldTap = !isGliding
                    isPressed = false
                    isGliding = false
                    stopEdgeScroll()
                    stopHold()
                    if tracksCorrection {
                        if slidePosition() != nil,
                           flick.beginSlide(after: ProcessInfo.processInfo.systemUptime - pressStartedAt,
                                           x: Double(value.translation.width)) { onSlide(0) }
                        if flick.isSliding { return }
                        if let direction = flick.update(x: Double(value.translation.width), y: Double(value.translation.height)) {
                            flickConsumed = onFlick?(direction, needsHaptic) == true
                        }
                        if !flickConsumed { onTap(needsHaptic) }
                    } else if shouldTap {
                        onTap(needsHaptic)
                    }
                }
        )
        .onChange(of: isDragActive) { _, active in
            guard !active else { return }
            stopHold()
            stopEdgeScroll()
            if !tracksCorrection {
                onGlideEnd(false)
            } else if isPressed {
                isPressed = false
            }
        }
        .onDisappear {
            stopHold()
            stopEdgeScroll()
            if !tracksCorrection { onGlideEnd(true) }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(label)
        .accessibilityAction { onTap(true) }
        .accessibilityActions {
            if let onFlick {
                Button("游標往左") { _ = onFlick(.left, true) }
                Button("游標往右") { _ = onFlick(.right, true) }
                Button("換下一個候選") { _ = onFlick(.up, true) }
                Button("退回上一個候選") { _ = onFlick(.down, true) }
            }
        }
    }
}

extension SpacebarKey {
    private func stopHold() {
        holdWork?.cancel()
        holdWork = nil
    }

    /// Spec 061 GL1: while the finger rests within 20 pt of a keyboard edge, one step every 100 ms.
    fileprivate func updateEdgeScroll(_ direction: Int) {
        guard direction != edgeDirection else { return }
        stopEdgeScroll()
        guard direction != 0 else { return }
        edgeDirection = direction
        let glide = onGlide
        let timer = Timer(timeInterval: SpacebarGlideStepper.edgeRepeatInterval, repeats: true) { _ in
            glide(direction)
        }
        // `.common` so the timer also fires while the touch is being tracked.
        RunLoop.main.add(timer, forMode: .common)
        edgeTimer = timer
    }

    fileprivate func stopEdgeScroll() {
        edgeTimer?.invalidate()
        edgeTimer = nil
        edgeDirection = 0
    }
}

/// Punctuation key (`，` or `。`) with quick-tap commit and Gboard long-press slide-to-select popup.
private struct PopupPunctuationKey: View {
    let primary: Character
    let alternatives: [Character]
    let expandLeft: Bool
    let palette: GboardPalette
    let height: CGFloat
    let onPopupChange: (Bool) -> Void
    let onTouchDown: () -> Bool
    /// EXP-TRIAL-1P1 Behavior 11: one tick per cell crossed while sliding in the popup.
    var onStep: () -> Void = {}
    let onSelect: (Character, Bool) -> Void

    @State private var isPressed = false
    @State private var needsHaptic = true
    @State private var showPopup = false
    @State private var selectedIndex = 0
    @State private var holdWork: DispatchWorkItem?

    private let cellWidth: CGFloat = 34

    private var displayedItems: [(originalIndex: Int, char: Character)] {
        let pairs = Array(alternatives.enumerated()).map { ($0.offset, $0.element) }
        return expandLeft ? pairs.reversed() : pairs
    }

    var body: some View {
        ZStack {
            Text(String(primary))
                .font(.system(size: 17.5, weight: .medium))
                .foregroundStyle(.primary)
            VStack {
                HStack {
                    Spacer(minLength: 0)
                    Text("⋯")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary.opacity(0.6))
                        .padding(.top, 2)
                        .padding(.trailing, 3)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            isPressed ? palette.functionalKeyPressed : palette.functionalKey,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
        .overlay(alignment: expandLeft ? .topTrailing : .topLeading) {
            if showPopup {
                HStack(spacing: 2) {
                    ForEach(displayedItems, id: \.originalIndex) { item in
                        Text(String(item.char))
                            .font(.system(size: 19, weight: item.originalIndex == selectedIndex ? .semibold : .regular))
                            .foregroundStyle(item.originalIndex == selectedIndex ? palette.returnKeyForeground : .primary)
                            .frame(width: cellWidth, height: 38)
                            .background(
                                item.originalIndex == selectedIndex ? palette.returnKey : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                    }
                }
                .padding(4)
                .background(palette.popupBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.3), radius: 6, x: 0, y: 3)
                .offset(y: -48)
                .allowsHitTesting(false)
            }
        }
        .zIndex(showPopup ? 120 : 0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isPressed {
                        needsHaptic = onTouchDown()
                        isPressed = true
                        selectedIndex = 0
                        schedulePopup()
                    }
                    if showPopup {
                        let signedDelta = expandLeft ? -value.translation.width : value.translation.width
                        let offset = Int((signedDelta / cellWidth).rounded())
                        let next = min(max(offset, 0), alternatives.count - 1)
                        if next != selectedIndex { onStep() }
                        selectedIndex = next
                    }
                }
                .onEnded { _ in
                    holdWork?.cancel()
                    holdWork = nil
                    let chosen = showPopup ? alternatives[selectedIndex] : primary
                    isPressed = false
                    if showPopup {
                        showPopup = false
                        onPopupChange(false)
                    }
                    onSelect(chosen, needsHaptic)
                }
        )
        .onDisappear {
            holdWork?.cancel()
            holdWork = nil
            isPressed = false
            showPopup = false
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(String(primary))
        .accessibilityAction { onSelect(primary, true) }
    }

    private func schedulePopup() {
        holdWork?.cancel()
        let work = DispatchWorkItem {
            guard isPressed else { return }
            showPopup = true
            onPopupChange(true)
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: work)
    }
}

/// Tactile press highlight for candidate pills so non-primary candidates (`index > 0`) feel crisp & responsive.
struct CandidatePillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// The 🌐 key: UIKit's input-mode list needs a real UIView and touch events.
struct GlobeKey: UIViewRepresentable {
    weak var controller: UIInputViewController?
    var backgroundColor: UIColor = .systemGray3

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "globe"), for: .normal)
        button.tintColor = .label
        button.backgroundColor = backgroundColor
        button.layer.cornerRadius = 6
        if let controller {
            button.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
        }
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {
        uiView.backgroundColor = backgroundColor
    }
}
