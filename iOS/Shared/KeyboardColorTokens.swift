import Foundation

/// Spec 061 KC1–KC2 / ADR 007: named color tokens whose contrast is computed in unit tests
/// (`IOSUIUXGuardTests`) instead of claimed. Hex is sRGB `0xRRGGBB`.
public enum KeyboardColorTokens {
    /// Dark character keycap: about 10 % darker than the old `#545456`, so white Zhuyin and the
    /// blue English letter halate less (UI/UX 設計師's dark-mode review).
    public static let darkKeyBackground: UInt32 = 0x3C3C3F
    public static let darkFunctionalKey: UInt32 = 0x34373E
    public static let lightFunctionalKey: UInt32 = 0xCFD8DC
    public static let lightKeyBackground: UInt32 = 0xFFFFFF

    /// Spec 080: the small digits and punctuation on light keycaps, about 5.6:1 on white.
    public static let lightMutedHint: UInt32 = 0x5F6875
    /// The same on a pressed light keycap (`#DCE1E6`), about 5.7:1.
    public static let lightPressedMutedHint: UInt32 = 0x4B5563

    /// The main app recording page uses an opaque surface.
    public static func voiceAppCanvas(dark: Bool, increasedContrast: Bool) -> UInt32 {
        switch (dark, increasedContrast) {
        case (false, false): 0xF2F2F7
        case (false, true): 0xEEF1F5
        case (true, false): 0x121316
        case (true, true): 0x000000
        }
    }

    /// Spec 057: the main action uses this prominent accent.
    public static func prominentAccent(dark: Bool, increasedContrast: Bool) -> (background: UInt32, foreground: UInt32) {
        switch (dark, increasedContrast) {
        case (false, false): (0x1967D2, 0xFFFFFF)
        case (false, true): (0x1458B8, 0xFFFFFF)
        case (true, false): (0x8AB4F8, 0x111827)
        case (true, true): (0xAECBFA, 0x0B1220)
        }
    }

    public static func returnLineBreakForeground(dark: Bool, increasedContrast: Bool) -> UInt32 {
        switch (dark, increasedContrast) {
        case (false, false): 0x111827
        case (false, true): 0x0B1220
        case (true, false): 0xE8EAED
        case (true, true): 0xFFFFFF
        }
    }

    /// The system-blue English letter on Zhuyin keycaps (`IOSEnglishLegendStyle.systemBlue`).
    /// Increased Contrast switches to the deeper / brighter value.
    public static func englishBlue(dark: Bool, increasedContrast: Bool) -> UInt32 {
        switch (dark, increasedContrast) {
        case (true, false): 0x5CB0FF
        case (true, true): 0x8FCBFF
        case (false, false): 0x1A73E8
        case (false, true): 0x0B57D0
        }
    }

    /// The keycap the English letter sits on.
    public static func keyBackground(dark: Bool) -> UInt32 { dark ? darkKeyBackground : lightKeyBackground }
}

/// WCAG 2.2 relative luminance and contrast ratio (SC 1.4.3), with alpha compositing.
public enum WCAGContrast {
    public struct RGB: Equatable, Sendable {
        public var r: Double, g: Double, b: Double
        public init(r: Double, g: Double, b: Double) { self.r = r; self.g = g; self.b = b }
        public init(hex: UInt32) {
            self.init(r: Double((hex >> 16) & 0xFF) / 255, g: Double((hex >> 8) & 0xFF) / 255, b: Double(hex & 0xFF) / 255)
        }
    }

    /// `top` at `alpha` over the opaque `bottom`.
    public static func composite(_ top: RGB, alpha: Double, over bottom: RGB) -> RGB {
        RGB(r: top.r * alpha + bottom.r * (1 - alpha), g: top.g * alpha + bottom.g * (1 - alpha),
            b: top.b * alpha + bottom.b * (1 - alpha))
    }

    public static func luminance(_ c: RGB) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    public static func ratio(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double { ratio(RGB(hex: a), RGB(hex: b)) }
}
