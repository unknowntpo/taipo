import CoreGraphics
import TaipoIME

/// Exact Gboard Taiwan Zhuyin & 26-Key English QWERTY proportions for iOS (Item #136 v4).
/// Kept separate from `TaipoIME.KeyboardMetrics` so Spec 037's `IV36` height test stays intact.
public enum GboardKeyboardMetrics {
    /// Compact total keyboard height above the iOS globe/mic chin (`40 + 5×38 + 4×7 + 5 + 7 = 270 pt`).
    public static let height: CGFloat = 270
    /// Spec 057 Behavior 7: the single top rail (draft, punctuation, candidates, retype slot), the
    /// same height in every state.
    public static let candidateBarHeight: CGFloat = 40
    /// The 5-row key area under the top rail (`5×38 + 4×7 + 5 + 7 = 230 pt`); the homophone grid
    /// and the emoji panel replace it at the same height.
    public static var keyAreaHeight: CGFloat { height - candidateBarHeight }
    /// Spec 057 DR8: the whole keyboard in every state. iOS 27.3 Spotlight gives a keyboard only
    /// ~270–280 pt at priority 1000 (Build 202612160637 on device), so this must stay <= 270.
    public static var totalHeight: CGFloat { height }
    /// Near-square Zhuyin / Symbols / Bottom-row key height.
    public static let keyHeight: CGFloat = CGFloat(GboardZhuyinGeometry.keyHeight)
    /// Five key rows on the Zhuyin & Symbols boards.
    public static let keyRows: Int = 5
    /// Vertical gap between key rows.
    public static let rowSpacing: CGFloat = CGFloat(GboardZhuyinGeometry.rowSpacing)
    /// Horizontal gap between adjacent keys in Rows 1–4 (bound to `GboardZhuyinGeometry` so the
    /// drawn layout and touch hit-testing can never diverge).
    public static let keySpacing: CGFloat = CGFloat(GboardZhuyinGeometry.keySpacing)
    /// Outer horizontal margin on the left and right edges (shared across Zhuyin & English so Row 5 aligns pixel-for-pixel).
    public static let horizontalPadding: CGFloat = CGFloat(GboardZhuyinGeometry.horizontalPadding)
    /// Top and bottom padding around the 5-row key area.
    public static let topPadding: CGFloat = 5
    public static let bottomPadding: CGFloat = 7

    /// Row 2 (10 keys) inset fractions of one column pitch (`unitKeyWidth + keySpacing`).
    public static let row2LeadingPitchFraction: CGFloat = CGFloat(GboardZhuyinGeometry.row2LeadingPitchFraction)
    public static let row2TrailingPitchFraction: CGFloat = 1 - row2LeadingPitchFraction

    /// Row 3 (10 keys) QWERTY-staggered inset fractions of one column pitch.
    public static let row3LeadingPitchFraction: CGFloat = CGFloat(GboardZhuyinGeometry.row3LeadingPitchFraction)
    public static let row3TrailingPitchFraction: CGFloat = 1 - row3LeadingPitchFraction

    /// 4-row Gboard iOS giant-keycap English board metrics (3 letter rows + utility row); total height
    /// equals the 5-row Zhuyin board (`ΔY = 0 pt`).
    public static let englishKeyHeight: CGFloat = CGFloat(GboardEnglishGeometry.keyHeight)
    public static let englishRowSpacing: CGFloat = CGFloat(GboardEnglishGeometry.rowSpacing)
    public static let englishKeySpacing: CGFloat = CGFloat(GboardEnglishGeometry.keySpacing)
    public static let englishHorizontalPadding: CGFloat = CGFloat(GboardEnglishGeometry.horizontalPadding)
    public static let englishModifierGap: CGFloat = CGFloat(GboardEnglishGeometry.modifierGap)
    public static let englishTopPadding: CGFloat = topPadding
    public static let englishBottomPadding: CGFloat = bottomPadding

    /// Total computed content height for the 5-row Zhuyin board (270 pt).
    public static var contentHeight: CGFloat {
        candidateBarHeight
            + CGFloat(keyRows) * keyHeight
            + CGFloat(keyRows - 1) * rowSpacing
            + topPadding
            + bottomPadding
    }

    /// Total computed content height for the 4-row giant-keycap English board (exact 270 pt parity).
    public static var englishContentHeight: CGFloat {
        candidateBarHeight
            + 4 * englishKeyHeight
            + 3 * englishRowSpacing
            + englishTopPadding
            + englishBottomPadding
    }

    /// Usable inner width inside outer horizontal padding.
    public static func usableWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        max(width - horizontalPadding * 2, 200)
    }

    /// Uniform 11-column key width shared across ALL 4 Zhuyin rows (Row 1, Row 2, Row 3, and Row 4).
    public static func unitKeyWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        (usableWidth(forKeyboardWidth: width) - keySpacing * 10) / 11
    }

    /// Width of one Zhuyin column plus one inter-key gap (`unitKeyWidth + keySpacing`).
    public static func columnPitch(forKeyboardWidth width: CGFloat) -> CGFloat {
        unitKeyWidth(forKeyboardWidth: width) + keySpacing
    }

    /// Exact height of the 4-row Zhuyin character grid (`4 × 38 + 3 × 7 = 173 pt`).
    public static var fourRowGridHeight: CGFloat {
        4 * keyHeight + 3 * rowSpacing
    }

    /// Deterministic frames of all 41 character keys in the 4-row Zhuyin grid coordinate space.
    public static func zhuyinKeyGeometries(
        forKeyboardWidth width: CGFloat,
        alignment: IOSZhuyinLayoutAlignment = .standard
    ) -> [KeyGeometry] {
        GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width), rowInsetPitchFraction: alignment.rowInsetPitchFraction)
    }

    /// Deterministic frame of Row 4's Backspace (`⌫`) key in the 4-row Zhuyin grid coordinate space.
    public static func backspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardZhuyinGeometry.backspaceFrame(forKeyboardWidth: Double(width))
    }

    // MARK: - 4-Row Giant-Keycap English QWERTY Geometry (ΔY = 0 Parity with Zhuyin)

    /// Exact height of the 3 English letter rows (`3 × 46.25 + 2 × 11 = 160.75 pt`).
    public static var englishThreeRowGridHeight: CGFloat {
        CGFloat(GboardEnglishGeometry.threeRowGridHeight)
    }

    /// Uniform 10-column English key width shared across `Q..P`, `A..L`, and `Z..M`.
    public static func englishUnitKeyWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: Double(width)))
    }

    /// Leading and trailing inset of the home row (`A..L`) on the English board (`0.5 × pitch`).
    public static func englishHomeRowInset(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.homeRowInset(forKeyboardWidth: Double(width)))
    }

    /// Width of Shift (`⇧`) and Backspace (`⌫`) on the `Z..M` row of the English board.
    public static func englishModifierWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.modifierWidth(forKeyboardWidth: Double(width)))
    }

    /// Deterministic frames of all 26 English letter keys in the 3-letter-row grid coordinate space.
    public static func englishKeyGeometries(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardEnglishGeometry.makeKeys(keyboardWidth: Double(width))
    }

    /// Deterministic frame of Shift (`⇧`) in the 3-letter-row English grid coordinate space.
    public static func englishShiftFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardEnglishGeometry.shiftFrame(forKeyboardWidth: Double(width))
    }

    /// Deterministic frame of Backspace (`⌫`) in the 3-letter-row English grid coordinate space.
    public static func englishBackspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardEnglishGeometry.backspaceFrame(forKeyboardWidth: Double(width))
    }

    // MARK: - Voice Button & Bottom Row Layouts

    /// Generous top-bar voice pill dimensions so `🎤 說` / `⏹ 停` is effortless to hit with a thumb.
    public static let voiceButtonMinWidth: CGFloat = 78
    public static let voiceButtonRecordingMinWidth: CGFloat = 96
    public static let voiceButtonHeight: CGFloat = 34

    /// Spec 080: the bottom row of the Zhuyin and English pages, the same on both so a thumb finds `EN` and `注` in one
    /// place: `[?123] [EN／注] [，] [🌐?] [        空白        ] [。] [確認/↵]`.
    public struct Row5Layout: Equatable, Sendable {
        public let spacing: CGFloat
        public let symbolsWidth: CGFloat
        public let languageWidth: CGFloat
        public let commaWidth: CGFloat
        public let globeWidth: CGFloat
        public let spacebarWidth: CGFloat
        public let periodWidth: CGFloat
        public let returnWidth: CGFloat
        /// Grid keycaps are one column wide, so the key says `123`.
        public let symbolsLabel: String
    }

    public static func row5Layout(
        forKeyboardWidth width: CGFloat,
        showGlobe: Bool,
        alignment: IOSZhuyinLayoutAlignment = .standard
    ) -> Row5Layout {
        let usable = usableWidth(forKeyboardWidth: width)
        let widths: (symbols: CGFloat, language: CGFloat, comma: CGFloat, globe: CGFloat, period: CGFloat, ret: CGFloat)
        switch alignment {
        case .standard:
            // Spec 060 SG4 widths; `EN` takes its place from the spacebar.
            widths = showGlobe ? (38, 34, 30, 30, 30, 48) : (39, 36, 32, 0, 32, 52)
        case .grid:
            // Under the 11 columns of rows 1–4: one column each, two for Return.
            let unit = unitKeyWidth(forKeyboardWidth: width)
            widths = (unit, unit, unit, showGlobe ? unit : 0, unit, unit * 2 + keySpacing)
        }
        // The spacebar takes exactly the rest, so the row never overflows (320 pt with the globe key).
        let fixed = widths.symbols + widths.language + widths.comma + widths.globe + widths.period + widths.ret
            + keySpacing * (showGlobe ? 6 : 5)
        return Row5Layout(
            spacing: keySpacing,
            symbolsWidth: widths.symbols,
            languageWidth: widths.language,
            commaWidth: widths.comma,
            globeWidth: widths.globe,
            spacebarWidth: max(usable - fixed, 0),
            periodWidth: widths.period,
            returnWidth: widths.ret,
            symbolsLabel: alignment == .grid ? "123" : "?123"
        )
    }

    /// The last row of the symbol pages: `[注] [🌐?] [ABC] [     空白     ] [↵]`; the spacebar takes the rest.
    public struct SymbolsRowLayout: Equatable, Sendable {
        public let spacing: CGFloat
        public let zhuyinWidth: CGFloat
        public let globeWidth: CGFloat
        public let englishWidth: CGFloat
        public let returnWidth: CGFloat
    }

    /// Spec 080: in Grid the row stands under the 10 columns of the symbol rows above it.
    public static func symbolsRowLayout(forKeyboardWidth width: CGFloat, alignment: IOSZhuyinLayoutAlignment) -> SymbolsRowLayout {
        switch alignment {
        case .standard:
            return SymbolsRowLayout(spacing: 5, zhuyinWidth: 52, globeWidth: 40, englishWidth: 46, returnWidth: 64)
        case .grid:
            let unit = (usableWidth(forKeyboardWidth: width) - keySpacing * 9) / 10
            return SymbolsRowLayout(spacing: keySpacing, zhuyinWidth: unit, globeWidth: unit, englishWidth: unit,
                                    returnWidth: unit * 2 + keySpacing)
        }
    }
}
