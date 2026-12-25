import Foundation
import SwiftUI
@testable import TaipoIOSShared
import TaipoVoiceIPC
import XCTest
@testable import Taipo

/// Spec 061 + ADR 007 guard rails: contrast is computed (never claimed), helper hit areas meet
/// WCAG 2.5.8 (≥ 24 pt), and the main app's copy stays clean.
@MainActor
final class IOSUIUXGuardTests: XCTestCase {
    private typealias RGB = WCAGContrast.RGB

    private func ratio(_ fg: UInt32, on bg: UInt32) -> Double { WCAGContrast.ratio(fg, bg) }

    // MARK: Contrast

    /// What `DraftRailPalette` really draws, with its opacity over `surface`.
    private func drawn(_ color: Color, over surface: RGB? = nil) -> RGB {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a))
        let own = RGB(r: Double(r), g: Double(g), b: Double(b))
        guard a < 1 else { return own }
        guard let surface else {
            XCTFail("a color with opacity needs what is behind it")
            return own
        }
        return WCAGContrast.composite(own, alpha: Double(a), over: surface)
    }

    private static let palettes = [("dark", DraftRailPalette(colorScheme: .dark)), ("light", DraftRailPalette(colorScheme: .light))]

    private static func keyboardHostSurface(dark: Bool, increased: Bool) -> RGB {
        // Representative host surfaces from the voice design. The keyboard does not draw these.
        switch (dark, increased) {
        case (false, false): RGB(hex: 0xD8DCE2)
        case (false, true): RGB(hex: 0xCFD5DC)
        case (true, false): RGB(hex: 0x242527)
        case (true, true): RGB(hex: 0x1C1D1F)
        }
    }

    /// PK4 / ADR 007 keyboard rule 1: hint text (`secondaryText`) ≥ 4.5:1 on the rail and on the grid.
    func testPK4SecondaryTextContrast() {
        for (name, palette) in Self.palettes {
            for increased in [false, true] {
                let ground = Self.keyboardHostSurface(dark: palette.colorScheme == .dark, increased: increased)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.secondaryText), ground), 4.5, name)
            }
        }
        XCTAssertTrue(InlineHomophoneGridView.emptyHint.contains("確認"))
        XCTAssertFalse(InlineHomophoneGridView.emptyHint.contains("重打"), "no dead retype button or hint")
    }

    /// Spec 080 EK9: the small digits on a keycap, at rest and pressed.
    func testEK9DigitHintsOnKeycaps() {
        for scheme in [ColorScheme.dark, .light] { for pressed in [false, true] {
            let palette = GboardPalette(colorScheme: scheme)
            let ground = drawn(pressed ? palette.keyPressedBackground : palette.keyBackground)
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.mutedHint(pressed: pressed), over: ground), ground), 4.5,
                                        "\(scheme) pressed \(pressed)")
        } }
    }

    func testProminentAccentContrast() {
        for (name, palette) in Self.palettes {
            let dark = palette.colorScheme == .dark
            for increased in [false, true] {
                let surface = Self.keyboardHostSurface(dark: dark, increased: increased)
                let accent = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increased)
                let selected = RGB(hex: accent.background)
                let letters = RGB(hex: accent.foreground)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(selected, letters), 4.5, name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(selected, surface), 3, name)
                if dark { XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(selected, RGB(hex: 0x202126)), 7.6) }
            }
        }
    }

    /// PK2: `[↩ 復原]`, its text and its arrow alone, on its tint over the rail ≥ 4.5:1 in both modes.
    func testPK2UndoPillContrast() {
        for (name, palette) in Self.palettes {
            for increased in [false, true] {
                let host = Self.keyboardHostSurface(dark: palette.colorScheme == .dark, increased: increased)
                let ground = drawn(palette.undoPillBackground, over: host)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.undoPillForeground), ground), 4.5, name)
            }
        }
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.undoPillMinWidth, 44)
    }

    /// Spec 062 TG8: the text of the 「整句」 tag on its ground ≥ 4.5:1 in both modes.
    func testTG8SentenceTagContrast() {
        for dark in [false, true] {
            let tag = GboardPalette.sentenceTag(dark: dark)
            XCTAssertGreaterThanOrEqual(ratio(tag.text, on: tag.background), 4.5, "dark=\(dark)")
        }
    }

    /// KC1 + KC2: darker dark keycaps; the system-blue English letter is regular weight and ≥ 4.5:1
    /// on its keycap in all four light / dark × normal / Increased Contrast combinations.
    func testKC1_KC2EnglishSubLabelContrastAndWeight() {
        XCTAssertEqual(KeyboardColorTokens.darkKeyBackground, 0x3C3C3F)
        XCTAssertEqual(GboardPalette.englishSubLabelWeight, .regular)
        XCTAssertEqual(IOSEnglishLegendStyle.default, .systemBlue)
        for dark in [false, true] {
            var normal = 0.0
            for increased in [false, true] {
                let r = ratio(KeyboardColorTokens.englishBlue(dark: dark, increasedContrast: increased),
                              on: KeyboardColorTokens.keyBackground(dark: dark))
                print("[KC2] dark=\(dark) increased=\(increased): \(String(format: "%.2f", r)):1")
                XCTAssertGreaterThanOrEqual(r, 4.5, "dark=\(dark) increased=\(increased)")
                if increased { XCTAssertGreaterThan(r, normal, "Increased Contrast raises the contrast") } else { normal = r }
            }
        }
    }

    func testGT4ReturnCapsuleContrastInFourAppearances() {
        let appearances: [(Bool, Bool, UInt32, UInt32, UInt32, UInt32)] = [
            (false, false, 0x1967D2, 0xFFFFFF, 0xECEFF1, 0x111827),
            (false, true, 0x1458B8, 0xFFFFFF, 0xECEFF1, 0x0B1220),
            (true, false, 0x8AB4F8, 0x111827, 0x1F2024, 0xE8EAED),
            (true, true, 0xAECBFA, 0x0B1220, 0x1F2024, 0xFFFFFF),
        ]
        XCTAssertEqual(KeyboardColorTokens.darkFunctionalKey, 0x34373E)
        XCTAssertEqual(KeyboardColorTokens.lightFunctionalKey, 0xCFD8DC)
        for (dark, increased, fill, ink, referenceCanvas, neutralInk) in appearances {
            let colors = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increased)
            let palette = GboardPalette(colorScheme: dark ? .dark : .light, increasedContrast: increased)
            let regularInk = KeyboardColorTokens.returnLineBreakForeground(dark: dark, increasedContrast: increased)
            XCTAssertEqual(colors.background, fill)
            XCTAssertEqual(colors.foreground, ink)
            XCTAssertEqual(regularInk, neutralInk)
            XCTAssertGreaterThanOrEqual(ratio(ink, on: fill), 4.5)
            XCTAssertGreaterThanOrEqual(ratio(fill, on: referenceCanvas), 3)
            let host = Self.keyboardHostSurface(dark: dark, increased: increased)
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(RGB(hex: fill), host), 3)
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(RGB(hex: regularInk), drawn(palette.functionalKey)),
                                        increased ? 11 : 4.5)
        }
    }

    func testIV74VoiceSurfaceAndCapsuleContrast() throws {
        let appearances: [(dark: Bool, increased: Bool, canvas: UInt32, neutral: UInt32, recording: UInt32)] = [
            (false, false, 0xF2F2F7, 0xDCE1E7, 0xC5221F),
            (false, true, 0xEEF1F5, 0xCDD5DE, 0xB31412),
            (true, false, 0x121316, 0x272930, 0xF28B82),
            (true, true, 0x000000, 0x2C2F36, 0xF28B82),
        ]
        for (dark, increased, canvas, neutral, recording) in appearances {
            let voice = VoiceRecordingPalette(dark: dark, increasedContrast: increased)
            let confirm = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increased)
            XCTAssertEqual(voice.canvas, canvas)
            XCTAssertEqual(voice.neutral, neutral)
            XCTAssertEqual(voice.recording, recording)
            XCTAssertEqual(voice.accent.background, confirm.background)
            XCTAssertEqual(voice.accent.foreground, confirm.foreground)
            let pairs = [(voice.text, canvas), (voice.secondaryText, canvas), (voice.text, neutral),
                         (voice.accent.foreground, voice.accent.background),
                         (recording, canvas), (voice.accent.background, canvas)]
            for (ink, fill) in pairs {
                XCTAssertGreaterThanOrEqual(ratio(ink, on: fill), 4.5, String(format: "%06X on %06X", ink, fill))
            }
            let host = Self.keyboardHostSurface(dark: dark, increased: increased)
            for ink in [voice.text, voice.secondaryText] {
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(RGB(hex: ink), host), 4.5)
            }
            if increased {
                let border = try XCTUnwrap(voice.neutralBorder)
                XCTAssertGreaterThanOrEqual(ratio(border, on: neutral), 3)
                XCTAssertGreaterThanOrEqual(ratio(border, on: canvas), 3)
            } else {
                XCTAssertNil(voice.neutralBorder)
            }
        }
    }

    func testIV74SharedVoiceControlsFitAccessibilitySizeAndNameFinish() {
        XCTAssertEqual(VoiceRecordingControls.Placement.keyboard.finishAccessibilityLabel, "完成語音並輸入")
        XCTAssertEqual(VoiceRecordingControls.Placement.app.finishAccessibilityLabel, "完成錄音並辨識")
        for recognizing in [false, true] {
            let view = VoiceRecordingControls(placement: .app, recognizing: recognizing,
                                              elapsedSeconds: 8, level: 0.4, preview: "",
                                              cancel: { XCTFail("not tapped") }, finish: { XCTFail("not tapped") })
                .fixedSize(horizontal: false, vertical: true)
            let room: CGFloat = 320 - 2 * 16
            let normal = UIHostingController(rootView: view.environment(\.dynamicTypeSize, .large))
                .sizeThatFits(in: CGSize(width: room, height: 1_000))
            let large = UIHostingController(rootView: view.environment(\.dynamicTypeSize, .accessibility3))
                .sizeThatFits(in: CGSize(width: room, height: 1_000))
            XCTAssertLessThanOrEqual(large.width, room + 0.5)
            XCTAssertGreaterThanOrEqual(large.height, 88)
            XCTAssertGreaterThan(large.height, normal.height)
        }
    }

    func testIV74TransparentKeyboardSurfaceAndTimerCopy() throws {
        let keyboard = try String(contentsOf: Self.repo("iOS/Keyboard/KeyboardView.swift"), encoding: .utf8)
        let controller = try String(contentsOf: Self.repo("iOS/Keyboard/KeyboardViewController.swift"), encoding: .utf8)
        let engineStatus = try String(contentsOf: Self.repo("iOS/App/Settings/EngineStatusPage.swift"), encoding: .utf8)
        let recording = try String(contentsOf: Self.repo("iOS/Shared/VoiceRecordingControls.swift"), encoding: .utf8)
        let suite = "taipo-keyboard-compatibility-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // 1.1 default: unset -> opaque (true); explicitly turned off -> transparent (false); explicitly on -> opaque (true).
        XCTAssertTrue(IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility)
        XCTAssertTrue(IOSKey2TextSettings(defaults: defaults).opaqueKeyboardCompatibility,
                      "unset preference must default to opaque")
        defaults.set(false, forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
        XCTAssertFalse(IOSKey2TextSettings(defaults: defaults).opaqueKeyboardCompatibility,
                       "explicitly turned off preference must remain transparent")
        defaults.set(true, forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
        XCTAssertTrue(IOSKey2TextSettings(defaults: defaults).opaqueKeyboardCompatibility)
        // Host app and keyboard extension must share the exact same single default constant.
        XCTAssertTrue(engineStatus.contains("IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility"))
        XCTAssertTrue(controller.contains("IOSKey2TextSettings.defaultOpaqueKeyboardCompatibility"))
        XCTAssertEqual(keyboard.components(separatedBy:
            ".background(opaqueKeyboardCompatibility ? compatibilityCanvas : Color.clear)").count, 3)
        XCTAssertTrue(controller.contains("view.backgroundColor = opaqueKeyboardCompatibility ? UIColor"))
        XCTAssertTrue(controller.contains("super.viewDidLoad()\n        view.backgroundColor = .clear"))
        XCTAssertTrue(controller.contains("host.view.backgroundColor = .clear"))
        for name in ["InlineDraftAnchorBar", "InlineHomophoneGridView", "LightweightEmojiPanel"] {
            let source = try String(contentsOf: Self.repo("iOS/Keyboard/\(name).swift"), encoding: .utf8)
            let compatibilityFills = source.split(separator: "\n").filter {
                $0.contains(".background(") && $0.contains(".compatibility")
            }
            XCTAssertFalse(compatibilityFills.isEmpty, name)
            XCTAssertTrue(compatibilityFills.allSatisfy {
                $0.contains("opaqueKeyboardCompatibility ?") && $0.contains(": Color.clear")
            }, name)
            for background in ["railBackground", "gridBackground", "canvas"] {
                XCTAssertFalse(source.contains(background), "\(name): \(background)")
            }
        }
        let capture = try String(contentsOf: Self.repo("iOS/Keyboard/MultiTouchKeyGrid.swift"), encoding: .utf8)
        XCTAssertEqual(capture.components(separatedBy: "backgroundColor = ").count, 2)
        XCTAssertTrue(capture.contains("backgroundColor = UIColor.black.withAlphaComponent(1.0 / 255.0)"))
        XCTAssertTrue(capture.contains("remote keyboard can skip hitTest"))
        XCTAssertTrue(keyboard.contains(".accessibilityLabel(zhuyin)"))
        XCTAssertTrue(keyboard.contains(".accessibilityAction { onAccessibilityTap() }"))
        XCTAssertFalse(recording.contains("離線語音"))
        XCTAssertFalse(recording.contains("Image(systemName: \"waveform\")"))
        XCTAssertTrue(recording.contains(".monospacedDigit()"))
    }

    func testIV74RecordingActionsHaveEqualWidths() {
        XCTAssertEqual(VoiceRecordingActionLayout.gap, 10)
        for rowWidth: CGFloat in [268, 296, 366, 406] {
            let widths = VoiceRecordingActionLayout.widths(for: rowWidth)
            XCTAssertEqual(widths.cancel, widths.finish)
            XCTAssertEqual(widths.cancel + widths.finish + VoiceRecordingActionLayout.gap, rowWidth)
        }
        XCTAssertEqual(VoiceRecordingActionLayout.widths(for: 268).cancel, 129)
    }

    func testIV74StandbyControlsAppearOnlyOutsideRecordingAndRecognition() {
        for recording in [false, true] {
            for recognizing in [false, true] {
                XCTAssertEqual(
                    VoiceSessionView.showsStandbyControls(isRecording: recording, recognizing: recognizing),
                    !recording && !recognizing
                )
            }
        }
    }

    func testIV74RecognitionKeepsControlGroupHeight() {
        for placement in [VoiceRecordingControls.Placement.app, .keyboard] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                func height(recognizing: Bool) -> CGFloat {
                    let controls = VoiceRecordingControls(
                        placement: placement, recognizing: recognizing,
                        elapsedSeconds: 15, level: 0.4, preview: recognizing ? "" : "測試",
                        cancel: {}, finish: {}
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.dynamicTypeSize, size)
                    return UIHostingController(rootView: controls)
                        .sizeThatFits(in: CGSize(width: 358, height: 1_000)).height
                }
                XCTAssertEqual(height(recognizing: false), height(recognizing: true), accuracy: 0.5)
            }
        }
    }

    func testIV74DarkVoiceControlsSnapshot() throws {
        let palette = VoiceRecordingPalette(dark: true, increasedContrast: false)
        for recognizing in [false, true] {
            let view = VoiceRecordingControls(placement: .keyboard, recognizing: recognizing,
                                              elapsedSeconds: 8, level: 0.42, preview: "",
                                              cancel: {}, finish: {})
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
                .frame(width: 390, height: 270)
                .background(VoiceRecordingPalette.color(palette.canvas))
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let contents = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: contents)
            attachment.name = recognizing ? "voice-dark-recognizing" : "voice-dark-listening"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// Spec 068 NR13: a reading on the column, plain and highlighted, ≥ 4.5:1; the bar of the highlighted one ≥ 3:1.
    /// It also has a trait and a heavier weight: never the color alone.
    func testNR13ReadingColumnContrast() throws {
        for (name, palette) in Self.palettes {
            for increased in [false, true] {
                let surface = Self.keyboardHostSurface(dark: palette.colorScheme == .dark, increased: increased)
                let tinted = drawn(palette.slotBackground, over: surface)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.text), surface), 4.5, name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.text), tinted), 4.5, name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.slotBorder), tinted), 3, name)
            }
        }
        let grid = try String(contentsOf: Self.repo("iOS/Keyboard/InlineHomophoneGridView.swift"), encoding: .utf8)
        XCTAssertTrue(grid.contains(".accessibilityAddTraits(isSelected ? .isSelected : [])"))
        XCTAssertTrue(grid.contains("weight: isSelected ? .semibold : .regular"))
    }

    /// Spec 069 SH13: the three states on top of the picker and 「✓ …」 on the rail ≥ 4.5:1, the bar of a picked
    /// character ≥ 3:1, in the colors the strip gets. The weight, the tint and the bar differ too: never the color alone.
    func testSH13PickerHeaderContrast() {
        for (name, palette) in Self.palettes {
            for increased in [false, true] {
                let surface = Self.keyboardHostSurface(dark: palette.colorScheme == .dark, increased: increased)
                let colors = palette.grainColors
                let tinted = drawn(Color(uiColor: colors.slotBackground), over: surface)
                func ratio(_ color: UIColor, _ ground: RGB) -> Double { WCAGContrast.ratio(drawn(Color(uiColor: color)), ground) }
                XCTAssertGreaterThanOrEqual(ratio(colors.text, surface), 4.5, "\(name): picked")
                XCTAssertGreaterThanOrEqual(ratio(colors.pendingText, surface), 4.5, "\(name): left")
                XCTAssertGreaterThanOrEqual(ratio(colors.text, tinted), 4.5, "\(name): open")
                XCTAssertGreaterThanOrEqual(ratio(colors.slotBorder, surface), 3, "\(name): the bar")
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.text), surface), 4.5, "\(name): 「✓」")
                XCTAssertNotEqual(drawn(Color(uiColor: colors.pendingText)), drawn(Color(uiColor: colors.text)), "\(name): left looks like picked")
            }
        }
    }

    func testIV74TransparentPickerAndEmojiControlContrast() {
        for (name, palette) in Self.palettes {
            for increased in [false, true] {
                let surface = Self.keyboardHostSurface(dark: palette.colorScheme == .dark, increased: increased)
                let highlighted = drawn(palette.slotBackground, over: surface)
                for ink in [palette.iconForeground, palette.mutedIcon, palette.slotBorder] {
                    XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(ink), surface), 4.5, name)
                }
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.iconForeground), highlighted), 4.5, name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.iconForeground), drawn(palette.iconBackground)), 4.5, name)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(drawn(palette.panelDivider), surface), 3, name)
            }
        }
    }

    /// Spec 069 SH12 / B2: bottom-right picker 「確認」 button is in slot 5 (no duplicate collapse key),
    /// carries the action-first VoiceOver label, and meets ≥ 4.5:1 text contrast (≥ 3:1 against surfaces)
    /// across light/dark and normal/increased-contrast appearances.
    func testSH12PickerConfirmButtonContrastAndAccessibility() {
        let tools = InlineHomophoneGridView.Tool.allCases
        XCTAssertEqual(tools.map(\.id), ["gridPreviousPage", "gridNextPage", "gridDelete", "gridOnlyCharacters", "gridConfirm"])
        XCTAssertEqual(tools.last?.label, "確認，將整句輸入目前欄位")
        for (name, palette) in Self.palettes {
            let dark = palette.colorScheme == .dark
            for increased in [false, true] {
                let colors = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increased)
                let textRatio = ratio(colors.foreground, on: colors.background)
                XCTAssertGreaterThanOrEqual(textRatio, 4.5, "\(name) increased=\(increased): \(textRatio)")
                let host = Self.keyboardHostSurface(dark: dark, increased: increased)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(RGB(hex: colors.background), host), 3.0, "\(name) host")
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(RGB(hex: colors.background), drawn(palette.compatibilityRail)), 3.0, "\(name) rail")
            }
        }
    }

    /// Spec 037 IV78: the text of 「插入語音結果」 ≥ 4.5:1 on its capsule, over the host and over the opaque rail; the
    /// button is large enough for a finger.
    func testIV78InsertResultButtonContrastAndSize() {
        for (name, palette) in Self.palettes {
            let dark = palette.colorScheme == .dark
            for increased in [false, true] {
                let keys = GboardPalette(colorScheme: palette.colorScheme, increasedContrast: increased)
                let host = Self.keyboardHostSurface(dark: dark, increased: increased)
                for (place, ground) in [("host", host), ("rail", drawn(palette.compatibilityRail, over: host))] {
                    let capsule = drawn(keys.accentPillBackground, over: ground)
                    let text = drawn(InlineDraftAnchorBar.insertResultForeground(keys), over: capsule)
                    let contrast = WCAGContrast.ratio(text, capsule)
                    XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(name) increased=\(increased) \(place): \(contrast)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.insertResultMinHeight, 24)
    }

    // MARK: Hit areas

    /// Spec 068 NR13: five readings fill the key area, each large enough for a finger; VoiceOver says what they are.
    /// Without readings the grid has the columns of 1.1 (5).
    func testNR13ReadingColumnSizeAndLabels() {
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.readingSize.width, 44)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.readingSize.height, 44)
        XCTAssertEqual(InlineHomophoneGridView.readingSize.height * 5, GboardKeyboardMetrics.keyAreaHeight, accuracy: 0.01)
        XCTAssertEqual(InlineHomophoneGridView.readingLabel("ㄅㄢ"), "讀音 ㄅㄢ")
        XCTAssertEqual(InlineHomophoneGridView.readingHint, "換成這個讀音的字")
        XCTAssertEqual(InlineHomophoneGridView.columnCount(isEnglish: false, hasReadings: false), 7)
        XCTAssertEqual(InlineHomophoneGridView.columnCount(isEnglish: true, hasReadings: false), 3)
        // Beside the column on the narrowest phone a cell is still wider than 36 pt.
        for english in [true, false] {
            let columns = CGFloat(InlineHomophoneGridView.columnCount(isEnglish: english, hasReadings: true))
            let room = 375 - InlineHomophoneGridView.readingSize.width - 2 * InlineHomophoneGridView.gridPadding
            XCTAssertGreaterThanOrEqual((room - InlineHomophoneGridView.cellSpacing * (columns - 1)) / columns, 36)
        }
    }

    /// PK3 + BN1 + VK1: helper controls ≥ 24 pt (WCAG 2.5.8); delete sits apart from collapse.
    func testPK3HelperHitAreas() {
        let minimum: CGFloat = 24
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.barHeight, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.collapseWidth, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.deleteWidth, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.deleteGap, 24, "delete is kept away from collapse")
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.bannerCloseSize.width, 32)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.bannerCloseSize.height, 36)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.voiceKeySize.width, 44)
        XCTAssertLessThanOrEqual(InlineDraftAnchorBar.voiceKeySize.width, 48)
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeySize.height, 34)

        let grid = try? String(contentsOf: Self.repo("iOS/Keyboard/InlineHomophoneGridView.swift"), encoding: .utf8)
        XCTAssertFalse(grid?.contains("\"keyboard\"") ?? true, "no retype key in the grid bar")
        XCTAssertFalse(grid?.contains("gridRetype") ?? true)
    }

    /// UP1 (Spec 062): `[↩ 復原]` stays on one line and is not squeezed by the candidates; CX1:
    /// the `⌄`／`⌃` key is ≥ 24 × 24 pt with action-first VoiceOver labels; 「改字」 is gone.
    func testUP1UndoPillSingleLineAndCX1ExpandKey() throws {
        XCTAssertEqual(InlineDraftAnchorBar.undoLineLimit, 1)
        XCTAssertEqual(InlineDraftAnchorBar.undoTitle, "復原")
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.undoPillMinWidth, 44)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.undoPillHeight, 36)
        XCTAssertTrue(InlineDraftAnchorBar.undoLabel.hasPrefix("復原"))
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.expandKeySize.width, 24)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.expandKeySize.height, 24)
        XCTAssertEqual(InlineDraftAnchorBar.expandKeyLabel(expanded: false), "展開選字")
        XCTAssertEqual(InlineDraftAnchorBar.expandKeyLabel(expanded: true), "收合選字")
        let bar = try String(contentsOf: Self.repo("iOS/Keyboard/InlineDraftAnchorBar.swift"), encoding: .utf8)
        XCTAssertTrue(bar.contains(".lineLimit(Self.undoLineLimit)"))
        XCTAssertFalse(bar.contains("\"改字\""), "the 改字 capsule is replaced by ⌄")
        XCTAssertFalse(bar.contains("\"整句\""), "the 整句 capsule is replaced by ⌃")
    }

    /// VK1: the voice key is a plain microphone with action-first labels.
    func testVK1VoiceKeyLabels() {
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeyLabel(recording: false), "語音輸入")
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeyLabel(recording: true), "停止語音輸入")
    }

    // MARK: Banner

    /// BN1: errors and hints can be closed and close themselves; recording, recognizing and the
    /// insert-result action never do. No engineering jargon in the banner text.
    func testBN1DismissibleBanners() {
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.error(.modelUnavailable)))
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.containerUnavailable))
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.needsFullAccess))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.recording))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.recognizing))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.insertResult))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.none))
        XCTAssertEqual(KeyboardModel.bannerAutoDismissSeconds, 4)
        let text = KeyboardModel.bannerText(for: .containerUnavailable) ?? ""
        XCTAssertFalse(text.contains("共用容器"), text)
        XCTAssertFalse(text.isEmpty)
    }

    // MARK: Copy hygiene

    /// UX1: every main-app file uses 「」 only, no internal jargon and no 「說」 key name. Names of outside
    /// people are checked by the public sync (`scripts/public_leak_gate.py`), not here.
    func testUX1MainAppCopyHygiene() throws {
        let app = Self.repo("iOS/App").path
        let pages = (FileManager.default.enumerator(atPath: app)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") }.map { "iOS/App/" + $0 }
        XCTAssertGreaterThan(pages.count, 8)
        for file in pages {
            let text = try String(contentsOf: Self.repo(file), encoding: .utf8)
            XCTAssertFalse(text.contains("『") || text.contains("』"), "\(file): use 「」")
            XCTAssertFalse(text.contains("共用容器"), "\(file): engineering jargon")
            XCTAssertFalse(text.contains("按「說」") || text.contains("按『說』"), "\(file): the key is the mic icon now")
            XCTAssertFalse(text.contains("按「停」"), "\(file): the button that ends a recording is 「完成」 now")
        }
    }

    func testUX1KeyHapticCopyUsesAccessibleSettingsRows() throws {
        let path = "iOS/App/Settings/LookAndFeelPage.swift"
        let page = try String(contentsOf: Self.repo(path), encoding: .utf8)
        for label in ["按鍵震感", "細緻刻度（預設）", "輕快", "溫潤", "紮實"] {
            XCTAssertTrue(page.contains("\"\(label)\""))
        }
        for preview in ["試按一般鍵", "試按定位鍵"] {
            XCTAssertTrue(page.contains("SettingsRowLabel(title: \"\(preview)\")"))
        }
        XCTAssertTrue(page.contains("SettingsChoiceRow("))
        XCTAssertTrue(page.contains(".accessibilityLabel(\"按鍵震感\")"))
        XCTAssertTrue(page.contains(".accessibilityValue(Self.title(preset))"))
        XCTAssertTrue(page.contains(".frame(minHeight: SettingsMetrics.minimumRowHeight)"))
        XCTAssertFalse(page.contains("你"))
    }

    private static func repo(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(path)
    }
}
