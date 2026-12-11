import Foundation
import TaipoCore
import TaipoIME
import Testing

private let sharedTouchResolver: Result<InvisibleTouchResolver, Error> = Result {
    try InvisibleTouchResolver(lexicon: Lexicon.bundled())
}

private let airKeys: [KeyGeometry] = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402.0)

private func keyFrame(_ ch: Character) -> PanelRect {
    airKeys.first(where: { $0.char == ch })!.frame
}

/// Point right in the inter-key gap midpoint (`GboardZhuyinGeometry.keySpacing`) between two horizontally adjacent keys on the same row.
private func horizontalSeamMidpoint(_ left: Character, _ right: Character) -> (x: Double, y: Double) {
    let a = keyFrame(left)
    let b = keyFrame(right)
    return ((a.midX + b.midX) * 0.5, (a.midY + b.midY) * 0.5)
}

/// Point slightly onto `wrong`'s outer edge facing `target` (outside `wrong`'s 0.30 safe core,
/// so geometric hit lands on `wrong`, testing border-slip rescue).
private func outerEdgeSlip(on wrong: Character, toward target: Character) -> (x: Double, y: Double) {
    let w = keyFrame(wrong)
    let t = keyFrame(target)
    let dir = t.midX >= w.midX ? 1.0 : -1.0
    // 0.42 * width from wrong's center: inside `wrong`'s frame (< 0.50w) but outside its 0.30w safe core.
    return (w.midX + dir * 0.42 * w.width, w.midY)
}

@Test("InvisibleTouchResolver: 41-key Gboard Taiwan Zhuyin geometry covers all rows cleanly")
func gboardGeometryMatches41Keys() {
    #expect(airKeys.count == 41)
    let chars = Set(airKeys.map(\.char))
    #expect(chars.count == 41)
    let backspace = GboardZhuyinGeometry.backspaceFrame(forKeyboardWidth: 402.0)
    let slash = keyFrame("/")
    #expect(backspace.minX > slash.maxX)
    #expect(abs(backspace.minY - slash.minY) < 0.001)
}

@Test("InvisibleTouchResolver: Safe-Core Guard NEVER overrides an intentional center tap")
func safeCoreGuardNeverOverridesCenterTap() throws {
    let resolver = try sharedTouchResolver.get()

    let intentionalCases: [(buffer: String, tapped: Character)] = [
        ("depl", "x"),
        ("depl", "i"),
        ("depl", "p"),
        ("gith", "y"),
        ("gith", "j"),
        ("ji", "2"),
        ("ji", "w"),
        ("1j", "5"),
        ("ap", "q"),
        ("", "3"),
        ("ji3", "3"),
    ]

    for item in intentionalCases {
        let frame = keyFrame(item.tapped)
        // Test exact center AND corners just inside the 0.30w × 0.30h safe core.
        let offsets: [(Double, Double)] = [
            (0.0, 0.0),
            (-0.29, -0.29),
            (0.29, -0.29),
            (-0.29, 0.29),
            (0.29, 0.29),
        ]
        for (ox, oy) in offsets {
            let res = try #require(resolver.resolve(
                x: frame.midX + ox * frame.width,
                y: frame.midY + oy * frame.height,
                keys: airKeys,
                rawBuffer: item.buffer,
                isSecureInput: false
            ))
            #expect(
                res.key == item.tapped && res.geometricKey == item.tapped && !res.wasAdapted,
                "Safe core overridden for buffer='\(item.buffer)' key='\(item.tapped)' offset=(\(ox),\(oy))"
            )
        }
    }
}

@Test("InvisibleTouchResolver: English border & gap rescue (deploy, github, api, mixed sentence)")
func englishBorderAndGapRescue() throws {
    let resolver = try sharedTouchResolver.get()

    // 1. After "depl", seam between 'i' and 'o' -> snaps to 'o' ("deploy")
    let ioSeam = horizontalSeamMidpoint("i", "o")
    let ioRes = try #require(resolver.resolve(x: ioSeam.x, y: ioSeam.y, keys: airKeys, rawBuffer: "depl", isSecureInput: false))
    #expect(ioRes.key == "o")

    // Outer edge slip on 'i' toward 'o' -> rescues to 'o' with wasAdapted == true
    let iSlip = outerEdgeSlip(on: "i", toward: "o")
    let iSlipRes = try #require(resolver.resolve(x: iSlip.x, y: iSlip.y, keys: airKeys, rawBuffer: "depl", isSecureInput: false))
    #expect(iSlipRes.key == "o")
    #expect(iSlipRes.geometricKey == "i")
    #expect(iSlipRes.wasAdapted)

    // 2. After "depl", inter-key gap between 'o' and 'p' AND slip on 'p' -> snaps to 'o' ("deploy")
    let opSeam = horizontalSeamMidpoint("o", "p")
    let opRes = try #require(resolver.resolve(x: opSeam.x, y: opSeam.y, keys: airKeys, rawBuffer: "depl", isSecureInput: false))
    #expect(opRes.key == "o")

    let pSlip = outerEdgeSlip(on: "p", toward: "o")
    let pSlipRes = try #require(resolver.resolve(x: pSlip.x, y: pSlip.y, keys: airKeys, rawBuffer: "depl", isSecureInput: false))
    #expect(pSlipRes.key == "o")
    #expect(pSlipRes.geometricKey == "p")
    #expect(pSlipRes.wasAdapted)

    // 3. After "gith", seam between 'y' and 'u' AND slip on 'y' -> snaps to 'u' ("github")
    let yuSeam = horizontalSeamMidpoint("y", "u")
    let yuRes = try #require(resolver.resolve(x: yuSeam.x, y: yuSeam.y, keys: airKeys, rawBuffer: "gith", isSecureInput: false))
    #expect(yuRes.key == "u")

    let ySlip = outerEdgeSlip(on: "y", toward: "u")
    let ySlipRes = try #require(resolver.resolve(x: ySlip.x, y: ySlip.y, keys: airKeys, rawBuffer: "gith", isSecureInput: false))
    #expect(ySlipRes.key == "u")
    #expect(ySlipRes.geometricKey == "y")
    #expect(ySlipRes.wasAdapted)

    // 4. After "ap", seam between 'u' and 'i' -> snaps to 'i' ("api")
    let uiSlip = outerEdgeSlip(on: "u", toward: "i")
    let apiRes = try #require(resolver.resolve(x: uiSlip.x, y: uiSlip.y, keys: airKeys, rawBuffer: "ap", isSecureInput: false))
    #expect(apiRes.key == "i")
    #expect(apiRes.geometricKey == "u")
    #expect(apiRes.wasAdapted)

    // 5. Mixed bilingual sentence: Zhuyin followed by space + "depl"
    let mixedRes = try #require(resolver.resolve(
        x: pSlip.x,
        y: pSlip.y,
        keys: airKeys,
        rawBuffer: "ji3ap7rup wu0 ul4 depl",
        isSecureInput: false
    ))
    #expect(mixedRes.key == "o")
    #expect(mixedRes.wasAdapted)
}

@Test("InvisibleTouchResolver: Zhuyin phonotactic border & gap rescue (ji3 我, su3 你, 1j4 不, ap6 門)")
func zhuyinPhonotacticBorderRescue() throws {
    let resolver = try sharedTouchResolver.get()

    // 1. After "ji" (ㄨㄛ), seam between '2' (ㄉ) and '3' (ˇ) -> snaps to '3' (ji3 = 我)
    let seam23 = horizontalSeamMidpoint("2", "3")
    let jiSeamRes = try #require(resolver.resolve(x: seam23.x, y: seam23.y, keys: airKeys, rawBuffer: "ji", isSecureInput: false))
    #expect(jiSeamRes.key == "3")

    let slip2 = outerEdgeSlip(on: "2", toward: "3")
    let jiSlipRes = try #require(resolver.resolve(x: slip2.x, y: slip2.y, keys: airKeys, rawBuffer: "ji", isSecureInput: false))
    #expect(jiSlipRes.key == "3")
    #expect(jiSlipRes.geometricKey == "2")
    #expect(jiSlipRes.wasAdapted)

    // 2. Multi-syllable buffer "ji3su" (我 + ㄋㄧ) -> snaps '2'/'3' slip to '3' (你)
    let suSlipRes = try #require(resolver.resolve(x: slip2.x, y: slip2.y, keys: airKeys, rawBuffer: "ji3su", isSecureInput: false))
    #expect(suSlipRes.key == "3")
    #expect(suSlipRes.geometricKey == "2")
    #expect(suSlipRes.wasAdapted)

    // 3. Digit-starting Daqian syllable "1j" (ㄅㄨ) -> snaps '5'/'4' slip to '4' (1j4 = 不)
    let slip5 = outerEdgeSlip(on: "5", toward: "4")
    let buRes = try #require(resolver.resolve(x: slip5.x, y: slip5.y, keys: airKeys, rawBuffer: "1j", isSecureInput: false))
    #expect(buRes.key == "4")
    #expect(buRes.geometricKey == "5")
    #expect(buRes.wasAdapted)

    // 4. Ambiguous bilingual prefix "ap" (ㄇㄣ) -> snaps '5'/'6' slip to '6' (ap6 = 門)
    let slip5to6 = outerEdgeSlip(on: "5", toward: "6")
    let menRes = try #require(resolver.resolve(x: slip5to6.x, y: slip5to6.y, keys: airKeys, rawBuffer: "ap", isSecureInput: false))
    #expect(menRes.key == "6")
    #expect(menRes.geometricKey == "5")
    #expect(menRes.wasAdapted)
}

@Test("InvisibleTouchResolver: NEVER teleports across a full key")
func neverTeleportsAcrossFullKey() throws {
    let resolver = try sharedTouchResolver.get()

    // After "depl", tapping outer edge of 'u' (2 keys left of 'o', facing 'i') must NOT jump to 'o'.
    let uEdge = outerEdgeSlip(on: "u", toward: "i")
    let res = try #require(resolver.resolve(x: uEdge.x, y: uEdge.y, keys: airKeys, rawBuffer: "depl", isSecureInput: false))
    #expect(res.key != "o")
}

@Test("InvisibleTouchResolver: Secure Input red line ALWAYS returns literal geometric key")
func secureInputAlwaysBypassesAdaptation() throws {
    let resolver = try sharedTouchResolver.get()

    let slipCases: [(buffer: String, wrong: Character, target: Character)] = [
        ("depl", "i", "o"),
        ("depl", "p", "o"),
        ("gith", "y", "u"),
        ("ji", "2", "3"),
        ("1j", "5", "4"),
    ]

    for item in slipCases {
        let pt = outerEdgeSlip(on: item.wrong, toward: item.target)
        let res = try #require(resolver.resolve(
            x: pt.x,
            y: pt.y,
            keys: airKeys,
            rawBuffer: item.buffer,
            isSecureInput: true
        ))
        #expect(res.key == item.wrong)
        #expect(res.geometricKey == item.wrong)
        #expect(!res.wasAdapted)
    }
}

@Test("InvisibleTouchResolver: 1,000 resolutions complete well under 50 ms (< 0.05 ms/tap)")
func performanceUnder50msFor1000Taps() throws {
    let resolver = try sharedTouchResolver.get()

    let samples: [(x: Double, y: Double, buffer: String)] = [
        (outerEdgeSlip(on: "i", toward: "o").x, outerEdgeSlip(on: "i", toward: "o").y, "depl"),
        (outerEdgeSlip(on: "y", toward: "u").x, outerEdgeSlip(on: "y", toward: "u").y, "gith"),
        (outerEdgeSlip(on: "2", toward: "3").x, outerEdgeSlip(on: "2", toward: "3").y, "ji"),
        (outerEdgeSlip(on: "5", toward: "4").x, outerEdgeSlip(on: "5", toward: "4").y, "1j"),
        (keyFrame("k").midX, keyFrame("k").midY, "ji3su3"),
    ]

    // Warm up
    for sample in samples {
        _ = resolver.resolve(x: sample.x, y: sample.y, keys: airKeys, rawBuffer: sample.buffer, isSecureInput: false)
    }

    let start = DispatchTime.now().uptimeNanoseconds
    var adaptedCount = 0
    for i in 0..<1000 {
        let s = samples[i % samples.count]
        if let res = resolver.resolve(x: s.x, y: s.y, keys: airKeys, rawBuffer: s.buffer, isSecureInput: false),
           res.wasAdapted {
            adaptedCount += 1
        }
    }
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
    let msPerTap = elapsedMs / 1000.0
    print(String(format: "[INVISIBLE_TOUCH_BENCH] 1000_taps_ms=%.3f ms_per_tap=%.5f adapted=%d", elapsedMs, msPerTap, adaptedCount))

    #expect(adaptedCount == 800)
    #expect(elapsedMs < 50.0, "Expected 1,000 resolutions < 50 ms, got \(elapsedMs) ms")
}
