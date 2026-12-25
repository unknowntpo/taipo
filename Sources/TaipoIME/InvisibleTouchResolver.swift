import Foundation
import TaipoCore
import TaipoKey2Text

/// Touch hit-testing helpers on `PanelRect` (defined in `CandidatePanelLayout.swift`).
extension PanelRect {
    @inline(__always)
    public func contains(x px: Double, y py: Double) -> Bool {
        px >= minX && px <= maxX && py >= minY && py <= maxY
    }

    /// Squared Euclidean distance from `(px, py)` to the nearest point inside this rect (0 if inside).
    @inline(__always)
    public func squaredDistanceToEdge(x px: Double, y py: Double) -> Double {
        let dx: Double
        if px < minX {
            dx = minX - px
        } else if px > maxX {
            dx = px - maxX
        } else {
            dx = 0
        }
        let dy: Double
        if py < minY {
            dy = minY - py
        } else if py > maxY {
            dy = py - maxY
        } else {
            dy = 0
        }
        return dx * dx + dy * dy
    }
}

/// Geometry of a single character key on the 4-row Taiwan Daqian keyboard grid.
public struct KeyGeometry: Equatable, Sendable {
    public let char: Character
    public let frame: PanelRect

    public init(char: Character, frame: PanelRect) {
        self.char = char
        self.frame = frame
    }
}

/// Output of `InvisibleTouchResolver.resolve(...)`.
public struct TouchResolution: Equatable, Sendable {
    /// The same finger on another key: it still belongs to the field where it went down.
    func keepingOrigin(of first: TouchResolution) -> TouchResolution {
        var next = self
        next.origin = first.origin
        return next
    }

    /// Final resolved key character after optional spatial-LM adaptation.
    public let key: Character
    /// Literal geometric key containing or nearest to the touch point.
    public let geometricKey: Character
    /// `true` iff the bilingual language model adapted the touch away from `geometricKey`.
    public let wasAdapted: Bool
    /// Optional numeric-only raw coordinate metadata for Tier 1 grip-offset calibration (never contains text).
    public let tapObservation: TouchOffsetCalibrator.PendingTap?
    /// Optional layout-agnostic Top-3 soft key probability distribution around the calibrated touch point.
    public let softKey: Key2TextSoftKey?
    /// Grip calibration variant used to resolve this touch, if enabled.
    public let appliedCalibrationVariant: SpatialCalibrationVariant?
    /// Spec 080 Behavior 13: the field where the finger went down. Set once by the touch layer.
    public var origin: KeyTouchOrigin?

    public init(
        key: Character,
        geometricKey: Character,
        wasAdapted: Bool,
        tapObservation: TouchOffsetCalibrator.PendingTap? = nil,
        softKey: Key2TextSoftKey? = nil,
        appliedCalibrationVariant: SpatialCalibrationVariant? = nil
    ) {
        self.key = key
        self.geometricKey = geometricKey
        self.wasAdapted = wasAdapted
        self.tapObservation = tapObservation
        self.softKey = softKey
        self.appliedCalibrationVariant = appliedCalibrationVariant
    }

    public static func == (lhs: TouchResolution, rhs: TouchResolution) -> Bool {
        lhs.key == rhs.key && lhs.geometricKey == rhs.geometricKey && lhs.wasAdapted == rhs.wasAdapted
    }
}

/// Tunable parameters for Spatial-LM Invisible Touch-Target Resizing
/// (Goodman IUI 2002 / Gunawardana IUI 2010).
public struct InvisibleTouchConfig: Equatable, Sendable {
    /// Inner safe-core half-width fraction (`|dx| <= safeCoreRatioX * keyWidth`).
    /// Intentional taps inside the safe core are NEVER overridden.
    public let safeCoreRatioX: Double
    /// Inner safe-core half-height fraction (`|dy| <= safeCoreRatioY * keyHeight`).
    public let safeCoreRatioY: Double
    /// Neighborhood search radius as a multiple of `max(keyWidth, keyHeight)`.
    public let neighborRadiusFactor: Double
    /// Horizontal Gaussian spatial std-dev as a fraction of `keyWidth`.
    public let sigmaXFactor: Double
    /// Vertical Gaussian spatial std-dev as a fraction of `keyHeight`.
    public let sigmaYFactor: Double
    /// Weight `lambda` balancing bilingual language prior against spatial log-likelihood.
    public let lmLambda: Double

    public static let `default` = InvisibleTouchConfig()

    public init(
        safeCoreRatioX: Double = 0.30,
        safeCoreRatioY: Double = 0.30,
        neighborRadiusFactor: Double = 1.25,
        sigmaXFactor: Double = 0.42,
        sigmaYFactor: Double = 0.45,
        lmLambda: Double = 0.55
    ) {
        self.safeCoreRatioX = safeCoreRatioX
        self.safeCoreRatioY = safeCoreRatioY
        self.neighborRadiusFactor = neighborRadiusFactor
        self.sigmaXFactor = sigmaXFactor
        self.sigmaYFactor = sigmaYFactor
        self.lmLambda = lmLambda
    }
}

/// Pure-Swift deterministic generator for the 41 character key frames in the 4-row Gboard Taiwan
/// Daqian Zhuyin grid (origin `(0, 0)` at top-left of Row 1 inside outer horizontal/top padding).
public enum GboardZhuyinGeometry {
    public static let keyHeight: Double = 38.0
    public static let rowSpacing: Double = 7.0
    /// Item #160: 4 pt inter-key gap, measured from Apple's built-in Zhuyin keyboard (iPhone Air,
    /// 420 pt @3x): `unitKeyWidth` is 34.0 pt at 420 pt (32.2 pt with the old 6 pt gap).
    public static let keySpacing: Double = 4.0
    /// 3 pt outer edge margin.
    public static let horizontalPadding: Double = 3.0
    /// Item #160: Row 2 (`ㄆ..ㄣ`) and Row 3 (`ㄇ..ㄤ`) both hold 10 keys centered under the 11-key
    /// rows: half a column pitch on each side, as Apple's Zhuyin keyboard draws them.
    public static let row2LeadingPitchFraction: Double = 0.50
    public static let row3LeadingPitchFraction: Double = 0.50

    public static var fourRowGridHeight: Double {
        4.0 * keyHeight + 3.0 * rowSpacing
    }

    public static func usableWidth(forKeyboardWidth width: Double) -> Double {
        max(width - horizontalPadding * 2.0, 200.0)
    }

    public static func unitKeyWidth(forKeyboardWidth width: Double) -> Double {
        (usableWidth(forKeyboardWidth: width) - keySpacing * 10.0) / 11.0
    }

    public static func columnPitch(forKeyboardWidth width: Double) -> Double {
        unitKeyWidth(forKeyboardWidth: width) + keySpacing
    }

    /// Exact deterministic frames of all 41 character keys in Rows 1–4 for `keyboardWidth`.
    /// `rowInsetPitchFraction` is the leading inset of Rows 2 and 3 in column pitches: the default
    /// `0.5` is the standard stagger; `0` aligns every Dachen column in one straight line (iOS
    /// Grid experiment). The keyboard draws and hit-tests with the same value.
    public static func makeKeys(keyboardWidth: Double = 402.0, rowInsetPitchFraction: Double? = nil) -> [KeyGeometry] {
        let unitWidth = unitKeyWidth(forKeyboardWidth: keyboardWidth)
        let pitch = columnPitch(forKeyboardWidth: keyboardWidth)
        let rowPitch = keyHeight + rowSpacing

        var result: [KeyGeometry] = []
        result.reserveCapacity(41)

        let rowLeading: [Double] = [
            0.0,
            pitch * (rowInsetPitchFraction ?? row2LeadingPitchFraction),
            pitch * (rowInsetPitchFraction ?? row3LeadingPitchFraction),
            0.0,
        ]

        for (rowIndex, chars) in KeyboardLayout.rows.enumerated() {
            let y = Double(rowIndex) * rowPitch
            let leading = rowLeading[rowIndex]
            for (colIndex, ch) in chars.enumerated() {
                let x = leading + Double(colIndex) * pitch
                result.append(
                    KeyGeometry(
                        char: ch,
                        frame: PanelRect(x: x, y: y, width: unitWidth, height: keyHeight)
                    )
                )
            }
        }
        return result
    }

    /// Frame of Row 4's Backspace (`⌫`) key in the same 4-row grid coordinate space.
    public static func backspaceFrame(forKeyboardWidth keyboardWidth: Double = 402.0) -> PanelRect {
        let unitWidth = unitKeyWidth(forKeyboardWidth: keyboardWidth)
        let pitch = columnPitch(forKeyboardWidth: keyboardWidth)
        let rowPitch = keyHeight + rowSpacing
        return PanelRect(x: 10.0 * pitch, y: 3.0 * rowPitch, width: unitWidth, height: keyHeight)
    }
}

/// Pure-Swift deterministic generator for the 26-key 3-letter-row Gboard iOS English QWERTY grid
/// (`Q..P` 10 keys, `A..L` 9 centered keys, `⇧ Z..M ⌫` 7 letters + Shift + Backspace), measured 1:1 from
/// native Gboard iOS (420 pt @3x): giant 46.25 pt keycaps, 11 pt row gaps, 6 pt key gaps, 16 pt modifier gaps.
/// With the bottom utility row the English board has 4 rows whose total height equals the 5-row Zhuyin
/// board exactly (`4 × 46.25 + 3 × 11 = 218 pt == 5 × 38 + 4 × 7`), so `注 <-> EN` never jumps (`ΔY = 0`).
/// Origin `(0, 0)` is top-left of the `Q..P` row inside outer horizontal/top padding.
public enum GboardEnglishGeometry {
    public static let rows: [[Character]] = [
        Array("qwertyuiop"),
        Array("asdfghjkl"),
        Array("zxcvbnm"),
    ]

    public static let keyHeight: Double = 46.25
    public static let rowSpacing: Double = 11.0
    public static let keySpacing: Double = 6.0
    public static let horizontalPadding: Double = GboardZhuyinGeometry.horizontalPadding
    /// Anti-misclick gap between `⇧`/`Z` and `M`/`⌫` (Gboard iOS measures ~16–17 pt).
    public static let modifierGap: Double = 16.0

    /// Height of the 3 letter rows (`3 × 46.25 + 2 × 11 = 160.75 pt`).
    public static var threeRowGridHeight: Double {
        3.0 * keyHeight + 2.0 * rowSpacing
    }

    /// Height of the full 4-row board including the bottom utility row (`218 pt`, equal to 5-row Zhuyin).
    public static var fourRowBoardHeight: Double {
        4.0 * keyHeight + 3.0 * rowSpacing
    }

    public static func usableWidth(forKeyboardWidth width: Double) -> Double {
        max(width - horizontalPadding * 2.0, 200.0)
    }

    public static func unitKeyWidth(forKeyboardWidth width: Double) -> Double {
        (usableWidth(forKeyboardWidth: width) - keySpacing * 9.0) / 10.0
    }

    public static func columnPitch(forKeyboardWidth width: Double) -> Double {
        unitKeyWidth(forKeyboardWidth: width) + keySpacing
    }

    /// Leading and trailing inset of the centered home row (`A..L`): exactly `0.5 * pitch`.
    public static func homeRowInset(forKeyboardWidth width: Double) -> Double {
        0.5 * columnPitch(forKeyboardWidth: width)
    }

    /// Width of Shift (`⇧`) and Backspace (`⌫`) (`1.5 * pitch - modifierGap`), placing `Z..M`
    /// directly centered under `S..K` and `M` one `modifierGap` away from `⌫`.
    public static func modifierWidth(forKeyboardWidth width: Double) -> Double {
        max(1.5 * columnPitch(forKeyboardWidth: width) - modifierGap, unitKeyWidth(forKeyboardWidth: width))
    }

    /// Exact deterministic frames of all 26 letter keys in the 3 letter rows for `keyboardWidth`.
    public static func makeKeys(keyboardWidth: Double = 402.0) -> [KeyGeometry] {
        let unitWidth = unitKeyWidth(forKeyboardWidth: keyboardWidth)
        let pitch = columnPitch(forKeyboardWidth: keyboardWidth)
        let rowPitch = keyHeight + rowSpacing

        let rowLeading: [Double] = [
            0.0,
            0.5 * pitch,
            1.5 * pitch,
        ]

        var result: [KeyGeometry] = []
        result.reserveCapacity(26)

        for (rowIndex, chars) in rows.enumerated() {
            let y = Double(rowIndex) * rowPitch
            let leading = rowLeading[rowIndex]
            for (colIndex, ch) in chars.enumerated() {
                let x = leading + Double(colIndex) * pitch
                result.append(
                    KeyGeometry(
                        char: ch,
                        frame: PanelRect(x: x, y: y, width: unitWidth, height: keyHeight)
                    )
                )
            }
        }
        return result
    }

    /// Frame of Shift (`⇧`) on the `Z..M` row in the 3-letter-row grid coordinate space.
    public static func shiftFrame(forKeyboardWidth keyboardWidth: Double = 402.0) -> PanelRect {
        let rowPitch = keyHeight + rowSpacing
        return PanelRect(x: 0.0, y: 2.0 * rowPitch, width: modifierWidth(forKeyboardWidth: keyboardWidth), height: keyHeight)
    }

    /// Frame of Backspace (`⌫`) on the `Z..M` row in the 3-letter-row grid coordinate space.
    public static func backspaceFrame(forKeyboardWidth keyboardWidth: Double = 402.0) -> PanelRect {
        let usable = usableWidth(forKeyboardWidth: keyboardWidth)
        let width = modifierWidth(forKeyboardWidth: keyboardWidth)
        let rowPitch = keyHeight + rowSpacing
        return PanelRect(x: usable - width, y: 2.0 * rowPitch, width: width, height: keyHeight)
    }
}

/// Prior selection mode for `InvisibleTouchResolver`.
public enum TouchPriorMode: Equatable, Sendable {
    /// Combined Taiwan Daqian Zhuyin + English bilingual prior (41-key Zhuyin board).
    case bilingual
    /// Pure English word-prefix prior (26-key English QWERTY board).
    case englishOnly
}

/// Lightweight, allocation-free bilingual key prior combining:
/// 1. Taiwan Daqian Zhuyin valid-syllable prefixes & frequencies from `zh.tsv`.
/// 2. English word prefix frequencies from `en.tsv` (zero-copy over `Lexicon`'s byte trie)
///    plus a compact modern developer/bilingual vocabulary table (e.g. `github`, `api`, `xcode`).
public final class BilingualKeyPrior: Sendable {
    /// Pre-parsed tail context extracted once per tap from `rawBuffer`.
    struct TailContext: Sendable {
        let partialZhPacked: UInt32
        let partialZhLength: Int
        let partialZhImpossible: Bool
        let trailingAlphaLength: Int
        let enBaseNode: Lexicon.EnglishPrefixIndex.PrefixNode?
        let techBasePacked: UInt64
        let techBaseEligible: Bool
    }

    /// Packed 1..4 ASCII byte Daqian Zhuyin prefix -> normalized frequency in `[0, 1]`.
    private let zhPrefixNormalized: [UInt32: Double]
    /// Zero-copy English prefix index over `Lexicon.en`.
    private let enIndex: Lexicon.EnglishPrefixIndex
    private let enLogpSpan: Double
    /// Compact packed 1..8 lowercase ASCII byte prefixes for modern tech/bilingual terms not in SCOWL.
    private let techPrefixNormalized: [UInt64: Double]

    private static let impossibleLogP: Double = -4.0
    private static let boundaryToneLogP: Double = -3.5

    /// High-frequency modern developer / bilingual English words absent from SCOWL (`en.tsv`).
    private static let modernTechWords: [String] = [
        "api", "apis", "sdk", "cli", "url", "urls", "http", "https", "json", "yaml", "toml",
        "sql", "nosql", "html", "css", "dom", "ssh", "tls", "ssl", "dns", "vpn", "cdn",
        "cpu", "gpu", "npu", "ram", "ssd", "llm", "llms", "rag", "mcp", "ocr", "asr",
        "git", "github", "gitlab", "gboard", "taipo", "ios", "macos", "ipad", "iphone",
        "xcode", "swift", "swiftui", "uikit", "coreml", "metal", "docker", "kubernetes",
        "kubectl", "helm", "terraform", "kafka", "redis", "postgres", "mysql", "sqlite",
        "mongodb", "nginx", "envoy", "grpc", "graphql", "oauth", "jwt", "cors", "webhook",
        "webhooks", "repo", "repos", "config", "configs", "dev", "prod", "staging",
        "async", "await", "struct", "enum", "func", "impl", "npm", "pnpm", "yarn", "pip",
        "pytest", "cmake", "bazel", "gradle", "maven", "typescript", "javascript", "golang",
        "nodejs", "nextjs", "reactjs", "vuejs", "tailwind", "prisma", "supabase", "vercel",
        "cloudflare", "aws", "gcp", "azure", "linux", "ubuntu", "debian", "zsh", "bash",
        "tmux", "vim", "neovim", "vscode", "cursor", "slack", "notion", "figma", "linear",
        "jira", "gmail", "youtube", "spotify", "discord", "telegram", "whatsapp",
        "instagram", "threads", "twitter", "openai", "chatgpt", "claude", "gemini",
        "codex", "copilot", "pytorch", "tensorflow", "onnx", "mlx", "vllm", "llama",
        "qwen", "whisper", "markdown", "readme", "changelog", "dockerfile", "makefile",
        "localhost", "endpoint", "endpoints", "middleware", "backend", "frontend",
        "fullstack", "devops", "mlops", "wifi", "emoji", "pdf", "csv", "tsv", "png",
        "jpg", "svg", "mp3", "mp4", "wav",
    ]

    public static func bundled() throws -> BilingualKeyPrior {
        try BilingualKeyPrior(lexicon: Lexicon.bundled())
    }

    public init(lexicon: Lexicon) {
        // 1. Build Zhuyin syllable prefix map (1..4 ASCII bytes packed into UInt32).
        let syllables = lexicon.singleSyllableZhuyinMaxLogP()
        var zhRaw: [UInt32: Float] = [:]
        zhRaw.reserveCapacity(2200)
        var minZh: Float = .infinity
        var maxZh: Float = -.infinity

        for (syllable, logp) in syllables {
            if logp < minZh { minZh = logp }
            if logp > maxZh { maxZh = logp }
            var packed: UInt32 = 0
            var count = 0
            for byte in syllable.utf8 where count < 4 {
                packed = (packed << 8) | UInt32(byte)
                count += 1
                if let existing = zhRaw[packed] {
                    if logp > existing { zhRaw[packed] = logp }
                } else {
                    zhRaw[packed] = logp
                }
            }
        }
        let zhSpan = Double(max(maxZh - minZh, 1.0))
        var zhNorm: [UInt32: Double] = [:]
        zhNorm.reserveCapacity(zhRaw.count)
        for (key, logp) in zhRaw {
            let t = min(max(Double(logp - minZh) / zhSpan, 0.0), 1.0)
            zhNorm[key] = t
        }
        self.zhPrefixNormalized = zhNorm

        // 2. Build zero-copy English prefix index over `Lexicon.en`.
        let enIdx = lexicon.makeEnglishPrefixIndex()
        self.enIndex = enIdx
        self.enLogpSpan = Double(max(enIdx.maxWordLogp - enIdx.minWordLogp, 1.0))

        // 3. Build compact modern tech/bilingual prefix table (up to length 8, packed into UInt64).
        var techNorm: [UInt64: Double] = [:]
        techNorm.reserveCapacity(1024)
        for word in Self.modernTechWords {
            var packed: UInt64 = 0
            var count = 0
            for byte in word.utf8 where count < 8 {
                packed = (packed << 8) | UInt64(byte)
                count += 1
                techNorm[packed] = 0.92
            }
        }
        self.techPrefixNormalized = techNorm
    }

    /// True if `byte` is one of the 37 non-tone Daqian Zhuyin keys (i.e. excludes tones `' '`, `3`, `4`, `6`, `7`).
    @inline(__always)
    private static func isNonToneDaqianByte(_ byte: UInt8) -> Bool {
        if byte >= 97 && byte <= 122 { return true } // a-z
        switch byte {
        case 44, 45, 46, 47, // , - . /
             48, 49, 50, 53, 56, 57, // 0 1 2 5 8 9
             59: // ;
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func lowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? (byte + 32) : byte
    }

    @inline(__always)
    private static func isLowerASCIILetter(_ byte: UInt8) -> Bool {
        byte >= 97 && byte <= 122
    }

    /// Extracts Zhuyin partial syllable and English trailing alpha context ONCE per touch (zero heap allocations).
    func extractContext(from rawBuffer: String) -> TailContext {
        let utf8 = rawBuffer.utf8

        // 1. Trailing incomplete Daqian Zhuyin syllable since last tone/space/delimiter.
        var zhStart = utf8.endIndex
        var zhLen = 0
        while zhStart > utf8.startIndex {
            let prev = utf8.index(before: zhStart)
            let b = Self.lowerASCII(utf8[prev])
            if Self.isNonToneDaqianByte(b) {
                zhStart = prev
                zhLen += 1
            } else {
                break
            }
        }
        var zhPacked: UInt32 = 0
        let zhImpossible = zhLen >= 4
        if zhLen > 0 && !zhImpossible {
            var idx = zhStart
            while idx < utf8.endIndex {
                zhPacked = (zhPacked << 8) | UInt32(Self.lowerASCII(utf8[idx]))
                idx = utf8.index(after: idx)
            }
        }

        // 2. Trailing ASCII letters since last non-letter.
        var enStart = utf8.endIndex
        var enLen = 0
        while enStart > utf8.startIndex {
            let prev = utf8.index(before: enStart)
            let b = Self.lowerASCII(utf8[prev])
            if Self.isLowerASCIILetter(b) {
                enStart = prev
                enLen += 1
            } else {
                break
            }
        }

        var enNode: Lexicon.EnglishPrefixIndex.PrefixNode? = enIndex.rootNode
        var techPacked: UInt64 = 0
        let techEligible = enLen <= 7
        if enLen > 0 {
            var idx = enStart
            while idx < utf8.endIndex {
                let b = Self.lowerASCII(utf8[idx])
                if let current = enNode {
                    enNode = enIndex.child(of: current, asciiByte: b)
                }
                if techEligible {
                    techPacked = (techPacked << 8) | UInt64(b)
                }
                idx = utf8.index(after: idx)
            }
        }

        return TailContext(
            partialZhPacked: zhPacked,
            partialZhLength: zhLen,
            partialZhImpossible: zhImpossible,
            trailingAlphaLength: enLen,
            enBaseNode: enNode,
            techBasePacked: techPacked,
            techBaseEligible: techEligible
        )
    }

    /// Zhuyin phonotactic log-prior for candidate key `char` given pre-extracted `context`.
    func zhuyinLogPrior(for candidate: Character, context: TailContext) -> Double {
        guard let rawByte = candidate.asciiValue else { return Self.impossibleLogP }
        let byte = Self.lowerASCII(rawByte)

        if context.partialZhImpossible {
            return Self.impossibleLogP
        }

        if context.partialZhLength == 0 {
            // Syllable boundary: 37 valid starting Zhuyin keys get neutral-positive prior; tones cannot start.
            if let t = zhPrefixNormalized[UInt32(byte)] {
                return -0.90 + 0.30 * t
            }
            return Self.boundaryToneLogP
        }

        // Continuing an incomplete Daqian syllable (length 1..3 -> 2..4).
        let extended = (context.partialZhPacked << 8) | UInt32(byte)
        if let t = zhPrefixNormalized[extended] {
            return -0.80 + 0.50 * t
        }
        return Self.impossibleLogP
    }

    /// English prefix log-prior for candidate key `char` given pre-extracted `context`.
    func englishLogPrior(for candidate: Character, context: TailContext) -> Double {
        guard let rawByte = candidate.asciiValue else { return Self.impossibleLogP }
        let byte = Self.lowerASCII(rawByte)
        guard Self.isLowerASCIILetter(byte) else { return Self.impossibleLogP }

        var bestT: Double = -1.0

        if let baseNode = context.enBaseNode,
           let maxLogp = enIndex.maxLogp(extendingNode: baseNode, withASCIIByte: byte) {
            let t = min(max(Double(maxLogp - enIndex.minWordLogp) / enLogpSpan, 0.0), 1.0)
            bestT = max(bestT, t)
        }

        if context.techBaseEligible {
            let extended = (context.techBasePacked << 8) | UInt64(byte)
            if let techT = techPrefixNormalized[extended] {
                bestT = max(bestT, techT)
            }
        }

        guard bestT >= 0.0 else {
            return Self.impossibleLogP
        }

        if context.trailingAlphaLength == 0 {
            // Word boundary: gentle neutral-positive prior so spatial proximity dominates.
            return -0.95 + 0.25 * bestT
        }
        // Active English prefix continuation: up to -0.20 for high-frequency words.
        return -0.90 + 0.70 * bestT
    }

    /// Combined bilingual log-prior `max(zhLogP, enLogP)` for candidate key `char`.
    func combinedLogPrior(for candidate: Character, context: TailContext) -> Double {
        max(
            zhuyinLogPrior(for: candidate, context: context),
            englishLogPrior(for: candidate, context: context)
        )
    }

    /// Convenience public API for inspection and unit testing.
    public func zhuyinLogPrior(for candidate: Character, rawBuffer: String) -> Double {
        zhuyinLogPrior(for: candidate, context: extractContext(from: rawBuffer))
    }

    /// Convenience public API for inspection and unit testing.
    public func englishLogPrior(for candidate: Character, rawBuffer: String) -> Double {
        englishLogPrior(for: candidate, context: extractContext(from: rawBuffer))
    }

    /// Convenience public API for inspection and unit testing.
    public func combinedLogPrior(for candidate: Character, rawBuffer: String) -> Double {
        combinedLogPrior(for: candidate, context: extractContext(from: rawBuffer))
    }
}

/// Pure-Swift Spatial-LM Invisible Touch-Target Resizing resolver for Taiwan Daqian Zhuyin + English.
///
/// Implements Goodman (IUI 2002) / Gunawardana (IUI 2010) with strict safety guards:
/// 1. Password / Secure Input (`isSecureInput == true`): 100% literal geometric key, zero adaptation.
/// 2. Safe-Core Guard: intentional center taps (`|dx| <= 0.30w && |dy| <= 0.30h`) NEVER override.
/// 3. Border / Gap Zone: combines spatial Gaussian log-likelihood with bilingual Zhuyin+English LM prior
///    across immediate neighbors within `1.25 * max(keyWidth, keyHeight)`.
public final class InvisibleTouchResolver: Sendable {
    public let prior: BilingualKeyPrior
    public let config: InvisibleTouchConfig

    public static func bundled(config: InvisibleTouchConfig = .default) throws -> InvisibleTouchResolver {
        try InvisibleTouchResolver(prior: BilingualKeyPrior.bundled(), config: config)
    }

    public init(lexicon: Lexicon, config: InvisibleTouchConfig = .default) {
        self.prior = BilingualKeyPrior(lexicon: lexicon)
        self.config = config
    }

    public init(prior: BilingualKeyPrior, config: InvisibleTouchConfig = .default) {
        self.prior = prior
        self.config = config
    }

    /// Resolves a touch point `(x, y)` in keyboard grid coordinates against `keys`.
    public func resolve(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        rawBuffer: String,
        isSecureInput: Bool,
        mode: TouchPriorMode = .bilingual
    ) -> TouchResolution? {
        guard let geometric = geometricKey(atX: x, y: y, keys: keys) else {
            return nil
        }

        // Rule 1: Secure Input / Password red line — zero touch adaptation.
        if isSecureInput {
            return TouchResolution(key: geometric.char, geometricKey: geometric.char, wasAdapted: false)
        }

        // Rule 1b: In English-only mode never hijack a digit tap into a letter (defensive: digit keys may share a grid).
        if mode == .englishOnly, geometric.char.isNumber {
            return TouchResolution(key: geometric.char, geometricKey: geometric.char, wasAdapted: false)
        }

        // Rule 2: Safe-Core Guard — never fight an intentional center tap.
        let geoDx = x - geometric.frame.midX
        let geoDy = y - geometric.frame.midY
        if abs(geoDx) <= config.safeCoreRatioX * geometric.frame.width,
           abs(geoDy) <= config.safeCoreRatioY * geometric.frame.height {
            return TouchResolution(key: geometric.char, geometricKey: geometric.char, wasAdapted: false)
        }

        // Rule 3: Ambiguous Border / Gap Zone Adaptation.
        let radius = config.neighborRadiusFactor * max(geometric.frame.width, geometric.frame.height)
        let radiusSq = radius * radius
        let context = prior.extractContext(from: rawBuffer)

        var bestKey = geometric
        var bestScore = -Double.infinity
        var geometricScore = -Double.infinity

        for candidate in keys {
            let dx = x - candidate.frame.midX
            let dy = y - candidate.frame.midY
            let isGeo = candidate.char == geometric.char
            if !isGeo && (dx * dx + dy * dy) > radiusSq {
                continue
            }

            let sigmaX = max(config.sigmaXFactor * candidate.frame.width, 1e-6)
            let sigmaY = max(config.sigmaYFactor * candidate.frame.height, 1e-6)
            let spatialLogP = -0.5 * ((dx / sigmaX) * (dx / sigmaX) + (dy / sigmaY) * (dy / sigmaY))
            let lmLogP: Double = switch mode {
            case .bilingual:
                prior.combinedLogPrior(for: candidate.char, context: context)
            case .englishOnly:
                prior.englishLogPrior(for: candidate.char, context: context)
            }
            let score = spatialLogP + config.lmLambda * lmLogP

            if isGeo {
                geometricScore = score
            }
            if score > bestScore + 1e-9 {
                bestScore = score
                bestKey = candidate
            }
        }

        // Deterministic tie-break: if best candidate does not strictly beat geometric key, stay geometric.
        if bestKey.char != geometric.char, bestScore <= geometricScore + 1e-9 {
            bestKey = geometric
        }

        return TouchResolution(
            key: bestKey.char,
            geometricKey: geometric.char,
            wasAdapted: bestKey.char != geometric.char
        )
    }

    /// Finds the literal geometric key containing `(x, y)`, or the nearest key if `(x, y)` lands in a gap.
    public func geometricKey(atX x: Double, y: Double, keys: [KeyGeometry]) -> KeyGeometry? {
        Self.geometricKey(atX: x, y: y, keys: keys)
    }

    /// Pure static literal geometric hit-test matching `GboardZhuyinGeometry` / touch grid coordinates.
    public static func geometricKey(atX x: Double, y: Double, keys: [KeyGeometry]) -> KeyGeometry? {
        guard !keys.isEmpty else { return nil }

        // Fast exact hit test first.
        for key in keys where key.frame.contains(x: x, y: y) {
            return key
        }

        // Tap landed in a gap or margin: choose minimum edge distance, breaking ties by center distance.
        var nearest = keys[0]
        var bestEdgeDistSq = nearest.frame.squaredDistanceToEdge(x: x, y: y)
        let initDx = x - nearest.frame.midX
        let initDy = y - nearest.frame.midY
        var bestCenterDistSq = initDx * initDx + initDy * initDy

        for key in keys.dropFirst() {
            let edgeDistSq = key.frame.squaredDistanceToEdge(x: x, y: y)
            let dx = x - key.frame.midX
            let dy = y - key.frame.midY
            let centerDistSq = dx * dx + dy * dy
            if edgeDistSq < bestEdgeDistSq - 1e-9
                || (abs(edgeDistSq - bestEdgeDistSq) <= 1e-9 && centerDistSq < bestCenterDistSq) {
                nearest = key
                bestEdgeDistSq = edgeDistSq
                bestCenterDistSq = centerDistSq
            }
        }
        return nearest
    }
}
