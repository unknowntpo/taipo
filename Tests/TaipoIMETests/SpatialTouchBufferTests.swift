import Foundation
import Testing
import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

/// Frozen copy of the Python training/eval reference geometry
/// (`private/training/typing/spatial_key2text/geometry_41key.py`: 4.5 pt gaps, 3.5 pt padding,
/// Row 2/3 insets 0.45/0.75; English: 36-key number-row QWERTY, 38 pt keys, 7 pt rows, 5 pt gaps). The live iOS grid moved to measured 1:1 Gboard iOS constants, but the
/// numerical-parity test below still checks `computeTopKSoftKeys` against those Python numbers.
private enum PythonReferenceGeometry {
    static let keyHeight = 38.0
    static let rowSpacing = 7.0
    static let padding = 3.5

    static func zhuyin(width: Double) -> (keys: [KeyGeometry], unitW: Double) {
        let spacing = 4.5
        let unitW = (width - padding * 2 - spacing * 10) / 11
        let pitch = unitW + spacing
        return (grid(KeyboardLayout.rows, leading: [0, pitch * 0.45, pitch * 0.75, 0], pitch: pitch, unitW: unitW), unitW)
    }

    static func english(width: Double) -> (keys: [KeyGeometry], unitW: Double) {
        let spacing = 5.0
        let unitW = (width - padding * 2 - spacing * 9) / 10
        let pitch = unitW + spacing
        let rows: [[Character]] = [Array("1234567890"), Array("qwertyuiop"), Array("asdfghjkl"), Array("zxcvbnm")]
        return (grid(rows, leading: [0, 0, 0.5 * pitch, 1.5 * pitch], pitch: pitch, unitW: unitW), unitW)
    }

    private static func grid(_ rows: [[Character]], leading: [Double], pitch: Double, unitW: Double) -> [KeyGeometry] {
        rows.enumerated().flatMap { rowIndex, chars in
            chars.enumerated().map { colIndex, ch in
                KeyGeometry(
                    char: ch,
                    frame: PanelRect(
                        x: leading[rowIndex] + Double(colIndex) * pitch,
                        y: Double(rowIndex) * (keyHeight + rowSpacing),
                        width: unitW,
                        height: keyHeight
                    )
                )
            }
        }
    }
}

@Suite struct SpatialTouchBufferTests {
    @Test("computeTopKSoftKeys matches exact Python reference probabilities (< 1e-6) across BOTH 41-key Zhuyin and 36-key English QWERTY")
    func topKSoftKeysNumericalParityBothLayouts() throws {
        let width = 402.0

        // 1. 41-key Zhuyin geometry parity (frozen Python reference grid)
        let (zhKeys, zhUnitW) = PythonReferenceGeometry.zhuyin(width: width)
        let zhKeyH = PythonReferenceGeometry.keyHeight
        let zhByChar = Dictionary(uniqueKeysWithValues: zhKeys.map { ($0.char, $0) })

        let kG = try #require(zhByChar["g"])
        let zhGCenter = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: kG.frame.midX, y: kG.frame.midY, keys: zhKeys, unitKeyWidth: zhUnitW, keyHeight: zhKeyH
        ))
        #expect(zhGCenter.keys == ["g", "n", "f"])
        for (got, exp) in zip(zhGCenter.probabilities, [Float(0.9896230), Float(0.0055243), Float(0.0048527)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        let kR = try #require(zhByChar["r"])
        let kE = try #require(zhByChar["e"])
        let zhRtoE = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: kR.frame.midX + 0.58 * (kE.frame.midX - kR.frame.midX),
            y: kR.frame.midY + 0.58 * (kE.frame.midY - kR.frame.midY),
            keys: zhKeys, unitKeyWidth: zhUnitW, keyHeight: zhKeyH
        ))
        #expect(zhRtoE.keys == ["e", "r", "d"])
        for (got, exp) in zip(zhRtoE.probabilities, [Float(0.6918150), Float(0.2954418), Float(0.0127433)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        let k1 = try #require(zhByChar["1"])
        let zh1Corner = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: k1.frame.minX + 2.0, y: k1.frame.minY + 3.0, keys: zhKeys, unitKeyWidth: zhUnitW, keyHeight: zhKeyH
        ))
        #expect(zh1Corner.keys == ["1", "2", "q"])
        for (got, exp) in zip(zh1Corner.probabilities, [Float(0.9999031), Float(8.35e-05), Float(1.34e-05)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        // 2. 36-key English QWERTY geometry parity (frozen Python reference grid)
        let (enKeys, enUnitW) = PythonReferenceGeometry.english(width: width)
        let enKeyH = PythonReferenceGeometry.keyHeight
        let enByChar = Dictionary(uniqueKeysWithValues: enKeys.map { ($0.char, $0) })

        let eA = try #require(enByChar["a"])
        let enACenter = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: eA.frame.midX, y: eA.frame.midY, keys: enKeys, unitKeyWidth: enUnitW, keyHeight: enKeyH
        ))
        #expect(enACenter.keys == ["a", "s", "q"])
        for (got, exp) in zip(enACenter.probabilities, [Float(0.9931557), Float(0.0048056), Float(0.0020387)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        let eC = try #require(enByChar["c"])
        let eF = try #require(enByChar["f"])
        let enCtoF = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: eC.frame.midX + 0.58 * (eF.frame.midX - eC.frame.midX),
            y: eC.frame.midY + 0.58 * (eF.frame.midY - eC.frame.midY),
            keys: enKeys, unitKeyWidth: enUnitW, keyHeight: enKeyH
        ))
        #expect(enCtoF.keys == ["f", "c", "d"])
        for (got, exp) in zip(enCtoF.probabilities, [Float(0.6827545), Float(0.3139418), Float(0.0033036)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        let eI = try #require(enByChar["i"])
        let eU = try #require(enByChar["u"])
        let enItoU = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: eI.frame.midX + 0.58 * (eU.frame.midX - eI.frame.midX),
            y: eI.frame.midY + 0.58 * (eU.frame.midY - eI.frame.midY),
            keys: enKeys, unitKeyWidth: enUnitW, keyHeight: enKeyH
        ))
        #expect(enItoU.keys == ["u", "i", "j"])
        for (got, exp) in zip(enItoU.probabilities, [Float(0.6918461), Float(0.2948261), Float(0.0133278)]) {
            #expect(abs(got - exp) < 1e-6)
        }

        // Non-finite inputs return nil cleanly
        #expect(SpatialTouchNormalizer.computeTopKSoftKeys(x: .nan, y: 10, keys: zhKeys, unitKeyWidth: zhUnitW, keyHeight: zhKeyH) == nil)
        #expect(SpatialTouchNormalizer.computeTopKSoftKeys(x: 10, y: .infinity, keys: enKeys, unitKeyWidth: enUnitW, keyHeight: enKeyH) == nil)
        #expect(SpatialTouchNormalizer.computeTopKSoftKeys(x: 10, y: 10, keys: [], unitKeyWidth: zhUnitW, keyHeight: zhKeyH) == nil)
    }

    @Test("Live Item #160 Apple-width Zhuyin grid constants and Top-3 soft-key border-slip rescue at 375–430 pt")
    func liveGboardGeometryBorderSlipRescue() throws {
        // The frozen reference must equal what GboardZhuyinGeometry produced before the 1:1 change.
        #expect(GboardZhuyinGeometry.keySpacing == 4.0)
        #expect(GboardZhuyinGeometry.horizontalPadding == 3.0)
        #expect(GboardZhuyinGeometry.row2LeadingPitchFraction == 0.50)
        #expect(GboardZhuyinGeometry.row3LeadingPitchFraction == 0.50)
        #expect(GboardZhuyinGeometry.keyHeight == PythonReferenceGeometry.keyHeight)
        #expect(GboardZhuyinGeometry.rowSpacing == PythonReferenceGeometry.rowSpacing)
        #expect(GboardEnglishGeometry.horizontalPadding == GboardZhuyinGeometry.horizontalPadding)

        for width in [375.0, 390.0, 402.0, 420.0, 430.0] {
            let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
            let unitW = GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: width)
            let keyH = GboardZhuyinGeometry.keyHeight
            let byChar = Dictionary(uniqueKeysWithValues: keys.map { ($0.char, $0) })

            // Key centers: the intended key wins with near certainty.
            for key in keys {
                let sk = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
                    x: key.frame.midX, y: key.frame.midY, keys: keys, unitKeyWidth: unitW, keyHeight: keyH
                ))
                #expect(sk.keys.first == key.char)
                #expect(sk.probabilities[0] > 0.9)
            }

            // 58% slips toward a horizontal or diagonal neighbor: the touched key is top-1 and the
            // intended source key stays in the Top-3 (border-slip rescue signal for Key2Text v3).
            for (src, dst) in [("w", "e"), ("9", "8"), ("1", "2"), ("j", "h"), ("f", "g"), ("g", "t"), ("u", "j"), (";", "/")] {
                let a = try #require(byChar[Character(src)])
                let b = try #require(byChar[Character(dst)])
                let sk = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
                    x: a.frame.midX + 0.58 * (b.frame.midX - a.frame.midX),
                    y: a.frame.midY + 0.58 * (b.frame.midY - a.frame.midY),
                    keys: keys, unitKeyWidth: unitW, keyHeight: keyH
                ))
                #expect(sk.keys.count == 3)
                #expect(sk.keys.first == Character(dst), "\(src)->\(dst) @\(width)")
                #expect(sk.keys.contains(Character(src)), "\(src)->\(dst) @\(width)")
                #expect(abs(sk.probabilities.reduce(0, +) - 1) < 1e-5)
            }
        }
    }

    @Test("Item #160: 420 pt gives 34.0 pt keys; Row 2 and Row 3 sit half a pitch in on both sides; grid height unchanged")
    func appleWidthZhuyinGeometry() throws {
        #expect(GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: 420) == 34.0)
        #expect(GboardZhuyinGeometry.keyHeight == 38.0)
        #expect(GboardZhuyinGeometry.rowSpacing == 7.0)
        #expect(GboardZhuyinGeometry.fourRowGridHeight == 173.0)
        for width in [375.0, 402.0, 420.0] {
            let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
            let pitch = GboardZhuyinGeometry.columnPitch(forKeyboardWidth: width)
            let usable = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width)
            for row in [1, 2] {
                let rowKeys = Array(keys.filter { Int(($0.frame.y / (38.0 + 7.0)).rounded()) == row })
                #expect(rowKeys.count == 10)
                let first = try #require(rowKeys.first), last = try #require(rowKeys.last)
                #expect(abs(first.frame.x - 0.5 * pitch) < 1e-9, "row \(row) leading @\(width)")
                #expect(abs((usable - last.frame.maxX) - 0.5 * pitch) < 1e-9, "row \(row) trailing @\(width)")
            }
            // Row 2 and Row 3 keys line up vertically (`ㄆ` over `ㄇ`).
            let q = try #require(keys.first { $0.char == "q" }), a = try #require(keys.first { $0.char == "a" })
            #expect(q.frame.x == a.frame.x)
        }
    }

    @Test("SpatialTouchBuffer stays 1:1 synchronized across soft-key insert, Space/oneHot, backspace, trimLeading, reset, and Secure Input")
    func bufferSynchronizationAndSecureInput() {
        var buf = SpatialTouchBuffer()
        let sj = Key2TextSoftKey(keys: ["j", "k", "u"], probabilities: [0.7, 0.2, 0.1], fallbackKey: "j")
        let si = Key2TextSoftKey(keys: ["i", "o", "k"], probabilities: [0.65, 0.25, 0.1], fallbackKey: "i")
        let s3 = Key2TextSoftKey(keys: ["3", "2", "4"], probabilities: [0.8, 0.15, 0.05], fallbackKey: "3")

        // 1. Insert 4-row touch keys + Row 5 Spacebar (.oneHot(" "))
        buf.reconcile(previousBuffer: "", currentBuffer: "j", appendedSoftKey: sj)
        buf.reconcile(previousBuffer: "j", currentBuffer: "ji", appendedSoftKey: si)
        buf.reconcile(previousBuffer: "ji", currentBuffer: "ji ", appendedSoftKey: nil)
        #expect(buf.keys == "ji ")
        #expect(buf.softKeys == [sj, si, .oneHot(" ")])
        #expect(buf.softKeys(forKey2TextInput: "ji ") == [sj, si, .oneHot(" ")])

        // 2. Backspace pops last entry
        buf.reconcile(previousBuffer: "ji ", currentBuffer: "ji", appendedSoftKey: nil)
        #expect(buf.keys == "ji")
        #expect(buf.softKeys == [sj, si])

        // 3. Re-insert tone key '3'
        buf.reconcile(previousBuffer: "ji", currentBuffer: "ji3", appendedSoftKey: s3)
        #expect(buf.softKeys(forKey2TextInput: "ji3") == [sj, si, s3])

        // 4. Tail slice for clause after punctuation boundary (key2TextInput == suffix of buffer)
        #expect(buf.softKeys(forKey2TextInput: "i3") == [si, s3])
        // Mismatched characters fail closed to nil
        #expect(buf.softKeys(forKey2TextInput: "jx3") == nil)

        // 5. Explicit candidate prefix commit (`trimLeading`) preserves trailing aligned soft keys
        buf.trimLeading(toBuffer: "i3")
        #expect(buf.keys == "i3")
        #expect(buf.softKeys == [si, s3])

        // 6. Commit / clear empties buffer
        buf.reconcile(previousBuffer: "i3", currentBuffer: "")
        #expect(buf.isEmpty)
        #expect(buf.softKeys(forKey2TextInput: "i3") == nil)

        // 7. Secure Input red line: clears existing state and refuses to record or return soft keys
        buf.append(key: "j", softKey: sj, isSecureInput: false)
        #expect(buf.count == 1)
        #expect(buf.softKeys(forKey2TextInput: "j", isSecureInput: true) == nil)
        buf.append(key: "i", softKey: si, isSecureInput: true)
        #expect(buf.isEmpty)
        buf.reconcile(previousBuffer: "", currentBuffer: "a", appendedSoftKey: sj, isSecureInput: true)
        #expect(buf.isEmpty)
    }

    @Test("B1: hostChanged mid-composition and 158-key commit-and-append stay 1:1 synchronized for subsequent keys")
    func b1HostChangedAnd158KeyCommitAndAppend() {
        let sa = Key2TextSoftKey(keys: ["a", "s"], probabilities: [0.7, 0.3], fallbackKey: "a")
        let sb = Key2TextSoftKey(keys: ["b", "v"], probabilities: [0.75, 0.25], fallbackKey: "b")
        let sc = Key2TextSoftKey(keys: ["c", "x"], probabilities: [0.8, 0.2], fallbackKey: "c")
        let sd = Key2TextSoftKey(keys: ["d", "f"], probabilities: [0.65, 0.35], fallbackKey: "d")
        let se = Key2TextSoftKey(keys: ["e", "r"], probabilities: [0.6, 0.4], fallbackKey: "e")

        // Trigger 1a: hostChanged() calls sync(toBuffer:) mid-composition without losing existing soft keys.
        var buf = SpatialTouchBuffer()
        buf.reconcile(previousBuffer: "", currentBuffer: "a", appendedSoftKey: sa)
        buf.reconcile(previousBuffer: "a", currentBuffer: "ab", appendedSoftKey: sb)
        buf.reconcile(previousBuffer: "ab", currentBuffer: "abc", appendedSoftKey: sc)
        buf.sync(toBuffer: "abc", isSecureInput: false)
        #expect(buf.softKeys(forKey2TextInput: "abc") == [sa, sb, sc])
        buf.reconcile(previousBuffer: "abc", currentBuffer: "abcd", appendedSoftKey: sd)
        buf.reconcile(previousBuffer: "abcd", currentBuffer: "abcde", appendedSoftKey: se)
        #expect(buf.softKeys(forKey2TextInput: "abcde") == [sa, sb, sc, sd, se])

        // Trigger 1b: after an unexpected clear while composition "abc" is still active,
        // fallback rebuild populates .oneHot for "abc" and keeps sd, se for subsequent keys.
        buf.clear()
        buf.reconcile(previousBuffer: "abc", currentBuffer: "abcd", appendedSoftKey: sd)
        buf.reconcile(previousBuffer: "abcd", currentBuffer: "abcde", appendedSoftKey: se)
        #expect(buf.count == 5)
        #expect(buf.softKeys(forKey2TextInput: "abcde") == [.oneHot("a"), .oneHot("b"), .oneHot("c"), sd, se])

        // Trigger 2: 158-key whole-sentence commit-and-append with new key "x" distinct from old first/last.
        var longBuf = SpatialTouchBuffer()
        let oldChars = Array(repeating: Character("a"), count: 158)
        let old158 = String(oldChars)
        for ch in oldChars {
            longBuf.append(key: ch, softKey: sa)
        }
        let sx = Key2TextSoftKey(keys: ["x", "z"], probabilities: [0.68, 0.32], fallbackKey: "x")
        let sy = Key2TextSoftKey(keys: ["y", "u"], probabilities: [0.72, 0.28], fallbackKey: "y")
        longBuf.reconcile(previousBuffer: old158, currentBuffer: "x", appendedSoftKey: sx)
        #expect(longBuf.keys == "x")
        #expect(longBuf.softKeys(forKey2TextInput: "x") == [sx])
        longBuf.reconcile(previousBuffer: "x", currentBuffer: "xy", appendedSoftKey: sy)
        #expect(longBuf.keys == "xy")
        #expect(longBuf.softKeys(forKey2TextInput: "xy") == [sx, sy])
    }

    @Test("B2: 158-key commit-and-append never inherits stale soft keys, periodic abab->ab fails closed, and trimLeading serves tapCandidate")
    func b2NoStaleSoftKeyInheritanceAndExplicitTrimLeading() {
        let oldPrefix = String(repeating: "a", count: 157)
        let old158EndC = oldPrefix + "c"
        let sStaleFirst = Key2TextSoftKey(keys: ["a", "q"], probabilities: [0.6, 0.4], fallbackKey: "a")
        let sStaleLast = Key2TextSoftKey(keys: ["c", "v"], probabilities: [0.62, 0.38], fallbackKey: "c")

        // Case 1a: 158-key buffer ends in 'c'; commit-and-append starts new composition with 'c'.
        var bufLast = SpatialTouchBuffer()
        for (i, ch) in old158EndC.enumerated() {
            let s = (i == 0) ? sStaleFirst : ((i == 157) ? sStaleLast : .oneHot(ch))
            bufLast.append(key: ch, softKey: s)
        }
        let sNewC = Key2TextSoftKey(keys: ["c", "f"], probabilities: [0.55, 0.45], fallbackKey: "c")
        let sNextD = Key2TextSoftKey(keys: ["d", "s"], probabilities: [0.7, 0.3], fallbackKey: "d")
        bufLast.reconcile(previousBuffer: old158EndC, currentBuffer: "c", appendedSoftKey: sNewC)
        #expect(bufLast.keys == "c")
        #expect(bufLast.softKeys == [sNewC])
        #expect(bufLast.softKeys != [sStaleLast])
        bufLast.reconcile(previousBuffer: "c", currentBuffer: "cd", appendedSoftKey: sNextD)
        #expect(bufLast.softKeys(forKey2TextInput: "cd") == [sNewC, sNextD])

        // Case 1b: 158-key buffer starts with 'a'; commit-and-append starts new composition with 'a'.
        var bufFirst = SpatialTouchBuffer()
        for (i, ch) in old158EndC.enumerated() {
            bufFirst.append(key: ch, softKey: (i == 0) ? sStaleFirst : .oneHot(ch))
        }
        let sNewA = Key2TextSoftKey(keys: ["a", "z"], probabilities: [0.58, 0.42], fallbackKey: "a")
        bufFirst.reconcile(previousBuffer: old158EndC, currentBuffer: "a", appendedSoftKey: sNewA)
        #expect(bufFirst.keys == "a")
        #expect(bufFirst.softKeys == [sNewA])
        #expect(bufFirst.softKeys != [sStaleFirst])

        // Case 2: periodic buffer shrink "abab" -> "ab" fails closed to [.oneHot("a"), .oneHot("b")].
        let s0 = Key2TextSoftKey(keys: ["a", "q"], probabilities: [0.7, 0.3], fallbackKey: "a")
        let s1 = Key2TextSoftKey(keys: ["b", "v"], probabilities: [0.7, 0.3], fallbackKey: "b")
        let s2 = Key2TextSoftKey(keys: ["a", "s"], probabilities: [0.6, 0.4], fallbackKey: "a")
        let s3 = Key2TextSoftKey(keys: ["b", "n"], probabilities: [0.6, 0.4], fallbackKey: "b")
        let sc = Key2TextSoftKey(keys: ["c", "x"], probabilities: [0.8, 0.2], fallbackKey: "c")

        var periodic = SpatialTouchBuffer()
        for (ch, s) in zip(Array("abab"), [s0, s1, s2, s3]) {
            periodic.append(key: ch, softKey: s)
        }
        periodic.reconcile(previousBuffer: "abab", currentBuffer: "ab", appendedSoftKey: nil)
        #expect(periodic.keys == "ab")
        #expect(periodic.softKeys == [.oneHot("a"), .oneHot("b")])
        periodic.reconcile(previousBuffer: "ab", currentBuffer: "abc", appendedSoftKey: sc)
        #expect(periodic.softKeys(forKey2TextInput: "abc") == [.oneHot("a"), .oneHot("b"), sc])

        var periodicSync = SpatialTouchBuffer()
        for (ch, s) in zip(Array("abab"), [s0, s1, s2, s3]) {
            periodicSync.append(key: ch, softKey: s)
        }
        periodicSync.sync(toBuffer: "ab")
        #expect(periodicSync.softKeys == [.oneHot("a"), .oneHot("b")])

        // Case 3: explicit trimLeading (called only by tapCandidate) preserves trailing soft keys on prefix commit.
        var candidateBuf = SpatialTouchBuffer()
        let s4 = Key2TextSoftKey(keys: ["e", "r"], probabilities: [0.7, 0.3], fallbackKey: "e")
        let s5 = Key2TextSoftKey(keys: ["f", "g"], probabilities: [0.75, 0.25], fallbackKey: "f")
        for (ch, s) in zip(Array("abcdef"), [s0, s1, s2, s3, s4, s5]) {
            candidateBuf.append(key: ch, softKey: s)
        }
        candidateBuf.trimLeading(toBuffer: "def")
        #expect(candidateBuf.keys == "def")
        #expect(candidateBuf.softKeys == [s3, s4, s5])
        let sg = Key2TextSoftKey(keys: ["g", "h"], probabilities: [0.8, 0.2], fallbackKey: "g")
        candidateBuf.reconcile(previousBuffer: "def", currentBuffer: "defg", appendedSoftKey: sg)
        #expect(candidateBuf.softKeys(forKey2TextInput: "defg") == [s3, s4, s5, sg])

        // Mismatched trimLeading rebuilds one-hot entries rather than leaving buffer empty.
        candidateBuf.trimLeading(toBuffer: "xyz")
        #expect(candidateBuf.keys == "xyz")
        #expect(candidateBuf.softKeys == [.oneHot("x"), .oneHot("y"), .oneHot("z")])
    }

    @Test("reconcile falls back to .oneHot(lastChar) when appendedSoftKey does not contain the actual last buffer character")
    func reconcileFallsBackToOneHotOnMismatchedAppendedSoftKey() {
        var buf = SpatialTouchBuffer()
        let sa = Key2TextSoftKey(keys: ["a", "s"], probabilities: [0.7, 0.3], fallbackKey: "a")
        let mismatchedForZ = Key2TextSoftKey(keys: ["q", "w", "e"], probabilities: [0.6, 0.3, 0.1], fallbackKey: "q")

        // 1. Incremental append where appendedSoftKey does not contain 'z' -> falls back to .oneHot("z")
        buf.reconcile(previousBuffer: "", currentBuffer: "a", appendedSoftKey: sa)
        buf.reconcile(previousBuffer: "a", currentBuffer: "az", appendedSoftKey: mismatchedForZ)
        #expect(buf.keys == "az")
        #expect(buf.softKeys == [sa, .oneHot("z")])

        // 2. Non-incremental transition where appendedSoftKey does not contain trailing 'm' -> falls back to .oneHot("m")
        buf.reconcile(previousBuffer: "az", currentBuffer: "km", appendedSoftKey: mismatchedForZ)
        #expect(buf.keys == "km")
        #expect(buf.softKeys == [.oneHot("k"), .oneHot("m")])
    }

    @Test("SoftKeyMix-vs-v2 dispatch enforces no-double-override contract and applies Tier 1 grip calibration first on both Zhuyin and English grids")
    func softKeyMixVsV2NoDoubleOverrideContract() throws {
        let resolver = try InvisibleTouchResolver.bundled()
        let width = 402.0
        let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
        let byChar = Dictionary(uniqueKeysWithValues: keys.map { ($0.char, $0) })

        // Border tap inside '-' near its left edge next to '0' after rawBuffer "ru":
        let kDash = try #require(byChar["-"])
        let borderX = kDash.frame.minX + 0.08 * kDash.frame.width
        let borderY = kDash.frame.midY
        let zeroCal = TouchOffsetCalibrator()

        // 1. Discrete v2.0 mode (`supportsSoftKeyMix == false`): InvisibleTouchResolver adapts '-' -> '0', softKey == nil.
        let v2Resolved = try #require(SpatialTouchNormalizer.resolveZhuyinTouch(
            x: borderX,
            y: borderY,
            keys: keys,
            keyboardWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width),
            rawBuffer: "ru",
            calibrator: zeroCal,
            gripCalibrationEnabled: true,
            resolver: resolver,
            invisibleTouchEnabled: true,
            supportsSoftKeyMix: false,
            isSecureInput: false
        ))
        #expect(v2Resolved.geometricKey == "-")
        #expect(v2Resolved.key == "0")
        #expect(v2Resolved.wasAdapted == true)
        #expect(v2Resolved.softKey == nil)

        // 2. SoftKeyMix mode (`supportsSoftKeyMix == true`): NO double override — keeps geometricKey '-'
        //    paired with Top-3 softKey placing strong probability mass on both '-' and '0'.
        let softResolved = try #require(SpatialTouchNormalizer.resolveZhuyinTouch(
            x: borderX,
            y: borderY,
            keys: keys,
            keyboardWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width),
            rawBuffer: "ru",
            calibrator: zeroCal,
            gripCalibrationEnabled: true,
            resolver: resolver,
            invisibleTouchEnabled: true,
            supportsSoftKeyMix: true,
            isSecureInput: false
        ))
        #expect(softResolved.geometricKey == "-")
        #expect(softResolved.key == "-")
        #expect(softResolved.wasAdapted == false)
        let sk = try #require(softResolved.softKey)
        #expect(sk.keys.first == "-")
        #expect(sk.keys.contains("0"))
        #expect(abs(sk.probabilities.reduce(0, +) - 1.0) < 1e-6)

        // 3. Tier 1 grip-offset calibration applies BEFORE geometric nearest key and Top-3 soft key calculation.
        let shiftedCal = TouchOffsetCalibrator(
            snapshot: TouchOffsetCalibrator.Snapshot(
                leftDx: 0, leftDy: 0,
                rightDx: 0.25, rightDy: 0.0,
                leftCount: 20, rightCount: 20
            )
        )
        let calibratedSoft = try #require(SpatialTouchNormalizer.resolveZhuyinTouch(
            x: borderX,
            y: borderY,
            keys: keys,
            keyboardWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width),
            rawBuffer: "ru",
            calibrator: shiftedCal,
            gripCalibrationEnabled: true,
            resolver: resolver,
            invisibleTouchEnabled: true,
            supportsSoftKeyMix: true,
            isSecureInput: false
        ))
        #expect(calibratedSoft.geometricKey == "0")
        #expect(calibratedSoft.key == "0")
        #expect(calibratedSoft.wasAdapted == false)
        let calSk = try #require(calibratedSoft.softKey)
        #expect(calSk.keys.first == "0")

        // 4. Secure Input red line bypasses BOTH calibration AND soft key recording.
        let secureResolved = try #require(SpatialTouchNormalizer.resolveZhuyinTouch(
            x: borderX,
            y: borderY,
            keys: keys,
            keyboardWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width),
            rawBuffer: "ru",
            calibrator: shiftedCal,
            gripCalibrationEnabled: true,
            resolver: resolver,
            invisibleTouchEnabled: true,
            supportsSoftKeyMix: true,
            isSecureInput: true
        ))
        #expect(secureResolved.geometricKey == "-")
        #expect(secureResolved.key == "-")
        #expect(secureResolved.wasAdapted == false)
        #expect(secureResolved.softKey == nil)

        // 5. Layout-agnostic English grid support: resolveEnglishTouch produces Top-3 English soft keys when enabled.
        // Gboard 1:1 giant-keycap English grid across narrow-to-wide iPhone widths.
        for enWidth in [320.0, 375.0, 390.0, 402.0, 420.0, 430.0] {
            let enKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: enWidth)
            let enByChar = Dictionary(uniqueKeysWithValues: enKeys.map { ($0.char, $0) })
            let eC = try #require(enByChar["c"])
            let eF = try #require(enByChar["f"])
            let enSoftResolved = try #require(SpatialTouchNormalizer.resolveEnglishTouch(
                x: eC.frame.midX + 0.58 * (eF.frame.midX - eC.frame.midX),
                y: eC.frame.midY + 0.58 * (eF.frame.midY - eC.frame.midY),
                keys: enKeys,
                keyboardWidth: GboardEnglishGeometry.usableWidth(forKeyboardWidth: enWidth),
                rawBuffer: "ra",
                calibrator: zeroCal,
                gripCalibrationEnabled: true,
                resolver: resolver,
                invisibleTouchEnabled: true,
                supportsSoftKeyMix: true,
                isSecureInput: false
            ))
            #expect(enSoftResolved.geometricKey == "f", "@\(enWidth)")
            #expect(enSoftResolved.key == "f", "@\(enWidth)")
            #expect(enSoftResolved.wasAdapted == false)
            let enSk = try #require(enSoftResolved.softKey)
            // Touched `f` first, slipped-from `c` second (third neighbor depends on geometry).
            #expect(Array(enSk.keys.prefix(2)) == ["f", "c"], "@\(enWidth)")
            #expect(enSk.keys.count == 3)

            // Key centers resolve to themselves on every width.
            for ch in "qpalzm" {
                let k = try #require(enByChar[ch])
                let centered = try #require(SpatialTouchNormalizer.resolveEnglishTouch(
                    x: k.frame.midX, y: k.frame.midY, keys: enKeys,
                    keyboardWidth: GboardEnglishGeometry.usableWidth(forKeyboardWidth: enWidth),
                    rawBuffer: "", calibrator: zeroCal, gripCalibrationEnabled: true, resolver: resolver,
                    invisibleTouchEnabled: true, supportsSoftKeyMix: true, isSecureInput: false
                ))
                #expect(centered.key == ch, "\(ch) @\(enWidth)")
            }
        }
    }

    @Test("HostTextChangeGuard suppresses synchronous and short-window self-triggered textDidChange while allowing genuine external host changes")
    func hostTextChangeGuardReentrancyAndExternalChange() throws {
        // 1. Direct state-machine checks: synchronous nesting, short-window async, external timeout,
        //    buffer divergence, and Secure Input red line.
        var guardState = HostTextChangeGuard(suppressionWindowSeconds: 0.15)
        #expect(!guardState.shouldIgnoreHostChange(now: 10.0, currentBuffer: "e8"))

        guardState.beginSelfMutation(now: 10.0)
        #expect(guardState.isApplyingOwnMutation)
        // Synchronous re-entrancy inside setMarkedText is ignored even before reconcile updates buffer.
        #expect(guardState.shouldIgnoreHostChange(now: 10.0, currentBuffer: "e86"))
        // Secure Input transition is NEVER suppressed, even mid-mutation.
        #expect(!guardState.shouldIgnoreHostChange(now: 10.0, currentBuffer: "e86", secureInputChanged: true))

        guardState.endSelfMutation(now: 10.002, buffer: "e86")
        #expect(!guardState.isApplyingOwnMutation)
        // Async XPC textDidChange arriving 25 ms later with matching buffer is ignored.
        #expect(guardState.shouldIgnoreHostChange(now: 10.027, currentBuffer: "e86"))
        // Buffer diverged externally within window -> do NOT ignore.
        #expect(!guardState.shouldIgnoreHostChange(now: 10.027, currentBuffer: "xyz"))
        // Genuine external tap/field switch after suppression window (> 150 ms) -> do NOT ignore.
        #expect(!guardState.shouldIgnoreHostChange(now: 10.20, currentBuffer: "e86"))
        // Reset clears suppression immediately (e.g. on viewDidDisappear).
        guardState.beginSelfMutation(now: 20.0)
        guardState.endSelfMutation(now: 20.0, buffer: "a")
        guardState.reset()
        #expect(!guardState.shouldIgnoreHostChange(now: 20.01, currentBuffer: "a"))

        // 2. End-to-end KeyboardBridge + SpatialTouchBuffer reproduction:
        //    Simulates UIKit firing textDidChange synchronously inside setMarkedText on every key.
        final class ReentrantTarget: TextTarget {
            var onWillMutate: (() -> Void)?
            var onDidMutate: (() -> Void)?
            var onTextDidChange: (() -> Void)?
            func insert(_ string: String) {
                onWillMutate?()
                onTextDidChange?()
                onDidMutate?()
            }
            func setMarked(_ string: String) {
                onWillMutate?()
                onTextDidChange?()
                onDidMutate?()
            }
            func unmark() {
                onWillMutate?()
                onTextDidChange?()
                onDidMutate?()
            }
            func deleteBackward() {
                onWillMutate?()
                onTextDidChange?()
                onDidMutate?()
            }
            func moveCursor(by offset: Int) {
                onWillMutate?()
                onTextDidChange?()
                onDidMutate?()
            }
        }

        let tempDict = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-reentrancy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempDict) }
        let decoder = try Decoder(lexicon: Lexicon.bundled(), userDictionaryURL: tempDict)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { false },
            wholeSentenceKey2Text: { true }
        )
        let target = ReentrantTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        var touchBuf = SpatialTouchBuffer()
        var bridgeGuard = HostTextChangeGuard(suppressionWindowSeconds: 0.15)
        var now = 100.0
        var externalSyncCount = 0

        target.onWillMutate = {
            bridgeGuard.beginSelfMutation(now: now)
        }
        target.onDidMutate = {
            bridgeGuard.endSelfMutation(now: now, buffer: bridge.session.buffer)
        }
        target.onTextDidChange = {
            guard !bridgeGuard.shouldIgnoreHostChange(now: now, currentBuffer: bridge.session.buffer) else {
                return
            }
            externalSyncCount += 1
            touchBuf.sync(toBuffer: bridge.session.buffer, isSecureInput: false)
        }

        let sk1 = Key2TextSoftKey(keys: ["e", "w", "r"], probabilities: [0.55, 0.35, 0.10], fallbackKey: "e")
        let sk2 = Key2TextSoftKey(keys: ["8", "9", "7"], probabilities: [0.52, 0.38, 0.10], fallbackKey: "8")
        let sk3 = Key2TextSoftKey(keys: ["6", "5", "7"], probabilities: [0.85, 0.10, 0.05], fallbackKey: "6")

        for (ch, sk) in [("e", sk1), ("8", sk2), ("6", sk3)] as [(Character, Key2TextSoftKey)] {
            now += 0.05
            let before = bridge.session.buffer
            bridge.press(.char(ch))
            touchBuf.reconcile(previousBuffer: before, currentBuffer: bridge.session.buffer, appendedSoftKey: sk)
            // Also simulate delayed async XPC textDidChange arriving 20 ms after setMarkedText.
            now += 0.02
            target.onTextDidChange?()
        }

        // All 3 multi-candidate soft keys MUST survive intact (not wiped to .oneHot).
        #expect(externalSyncCount == 0)
        #expect(touchBuf.keys == "e86")
        #expect(touchBuf.softKeys(forKey2TextInput: "e86") == [sk1, sk2, sk3])

        // Genuine external host change 300 ms later triggers sync cleanly.
        now += 0.30
        target.onTextDidChange?()
        #expect(externalSyncCount == 1)
        // Because buffer still matches "e86", sync preserves aligned entries; if host cleared buffer, sync clears it.
        #expect(touchBuf.softKeys(forKey2TextInput: "e86") == [sk1, sk2, sk3])
        bridge.discardComposition()
        now += 0.30
        target.onTextDidChange?()
        #expect(externalSyncCount == 2)
        #expect(touchBuf.isEmpty)
    }
}
