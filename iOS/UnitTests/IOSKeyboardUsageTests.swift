import Darwin
import Foundation
import SwiftUI
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 063: the line with the model name and the usage on the spacebar, only in Developer Mode, and its one reading per second.
@MainActor
final class IOSKeyboardUsageTests: XCTestCase {
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private var settings = IOSKey2TextSettings()
    private var saved: (developer: Bool, usage: Bool) = (false, false)

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.developerModeEnabled, settings.keyboardUsageShown)
    }

    override func tearDown() async throws {
        KeyboardModel.modelVariantTagForTesting = nil
        KeyboardModel.usageReadingForTesting = nil
        hide()
        window?.rootViewController = nil
        window?.isHidden = true
        KeyboardViewController.resetAttachedControllersForTesting()
        settings.developerModeEnabled = saved.developer
        settings.keyboardUsageShown = saved.usage
    }

    @discardableResult
    private func show(developer: Bool, usage: Bool, dark: Bool = false, width: CGFloat = 402) throws -> KeyboardModel {
        settings.developerModeEnabled = developer
        settings.keyboardUsageShown = usage
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 300, width: width, height: 270)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        vc = KeyboardViewController()
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        model.switchPage(.zhuyin)
        layout()
        return model
    }

    private func hide() {
        guard let shown = vc else { return }
        shown.beginAppearanceTransition(false, animated: false)
        shown.endAppearanceTransition()
        vc = nil
    }

    private func layout() {
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }

    @discardableResult
    private func attachScreenshot(_ name: String) -> UIImage {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        if let dir = ProcessInfo.processInfo.environment["TAIPO_SHOT_DIR"], let png = image.pngData() {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
        return image
    }

    // MARK: US1 only in Developer Mode, never in the draft rail

    func testUS1ShowsOnlyInDeveloperModeAndIsRemembered() throws {
        for (developer, usage) in [(false, false), (true, false), (false, true), (true, true)] {
            let model = try show(developer: developer, usage: usage)
            let state = "developer=\(developer) switch=\(usage)"
            XCTAssertEqual(model.showsUsage, developer && usage, state)
            XCTAssertEqual(model.usageMonitor.isRunning, developer && usage, state)
            XCTAssertEqual(settings.keyboardUsageShown, usage, "\(state): the keyboard does not change the switch")
            hide()
            window.isHidden = true
        }
    }

    /// Developer Mode is turned off and on again while the keyboard is loaded: the line goes and comes back.
    func testUS1TheLineGoesWithDeveloperMode() throws {
        let model = try show(developer: true, usage: true)
        XCTAssertTrue(model.showsUsage)
        settings.developerModeEnabled = false
        model.appeared()
        XCTAssertFalse(model.showsUsage)
        XCTAssertFalse(model.usageMonitor.isRunning)
        XCTAssertNil(model.usageMonitor.usage)
        settings.developerModeEnabled = true
        model.appeared()
        XCTAssertTrue(model.showsUsage)
    }

    /// The settings change while the keyboard stays loaded: its own timer applies them within a second or two, without `appeared()`.
    func testUS1TheSwitchWorksWhileTheKeyboardStays() throws {
        let model = try show(developer: true, usage: true)
        XCTAssertTrue(model.usageMonitor.isRunning)
        for (developer, usage) in [(true, false), (true, true), (false, true), (true, true), (true, false)] {
            let state = "developer=\(developer) switch=\(usage)", shows = developer && usage
            settings.developerModeEnabled = developer
            settings.keyboardUsageShown = usage
            let end = Date().addingTimeInterval(3)
            while model.showsUsage != shows, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            XCTAssertEqual(model.showsUsage, shows, "\(state): the loaded keyboard did not follow")
            XCTAssertEqual(model.usageMonitor.isRunning, shows, "\(state): the readings did not follow")
            XCTAssertEqual(model.usageMonitor.usage != nil, shows, "\(state): the numbers did not follow")
        }
        let count = model.usageMonitor.readingCount
        RunLoop.main.run(until: Date().addingTimeInterval(2.2))
        XCTAssertEqual(model.usageMonitor.readingCount, count, "readings go on after the switch was turned off")
        XCTAssertTrue(vc.modelForLeakTest === model, "the keyboard was built again")
    }

    /// Every node that VoiceOver can reach in the keyboard.
    private func spokenNodes() -> [NSObject] {
        var seen: [ObjectIdentifier: NSObject] = [:], out: [NSObject] = []
        func walk(_ any: Any) {
            guard let node = any as? NSObject, seen.updateValue(node, forKey: ObjectIdentifier(node)) == nil else { return }
            if node.accessibilityLabel != nil { out.append(node) }
            node.accessibilityElements?.forEach(walk)
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 { (0 ..< count).compactMap { node.accessibilityElement(at: $0) }.forEach(walk) }
            (node as? UIView)?.subviews.forEach(walk)
        }
        walk(vc.view!)
        return out
    }

    /// One picture of the keyboard as plain colors, in pixels.
    private struct Picture {
        let width: Int, height: Int, scale: CGFloat, data: [UInt8]

        init(_ image: UIImage) throws {
            let source = try XCTUnwrap(image.cgImage)
            let w = source.width, h = source.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(
                    data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            width = w
            height = h
            scale = image.scale
            data = bytes
        }

        /// The biggest difference of the three colors.
        func distance(_ x: Int, _ y: Int, to other: Picture, _ ox: Int, _ oy: Int) -> Int {
            let a = (y * width + x) * 4, b = (oy * other.width + ox) * 4
            return max(abs(Int(data[a]) - Int(other.data[b])), abs(Int(data[a + 1]) - Int(other.data[b + 1])),
                       abs(Int(data[a + 2]) - Int(other.data[b + 2])))
        }

        /// The pixels that differ from `other`. Rows with the same bytes are passed over, or this takes seconds.
        func changes(from other: Picture) -> [Pixel] {
            guard width == other.width, height == other.height else { return [Pixel(x: 0, y: 0), Pixel(x: width - 1, y: height - 1)] }
            let row = width * 4
            var found: [Pixel] = []
            for y in 0 ..< height {
                let same = data.withUnsafeBytes { a in
                    other.data.withUnsafeBytes { b in memcmp(a.baseAddress! + y * row, b.baseAddress! + y * row, row) == 0 }
                }
                if same { continue }
                for x in 0 ..< width where distance(x, y, to: other, x, y) > 24 { found.append(Pixel(x: x, y: y)) }
            }
            return found
        }
    }

    private struct Pixel { let x: Int, y: Int }

    private func bounds(_ pixels: [Pixel], _ scale: CGFloat) -> CGRect {
        let xs = pixels.map { $0.x }, ys = pixels.map { $0.y }
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return .null }
        return CGRect(x: CGFloat(left) / scale, y: CGFloat(top) / scale,
                      width: CGFloat(right + 1 - left) / scale, height: CGFloat(bottom + 1 - top) / scale)
    }

    private static let pages: [(page: KeyboardPage, name: String, space: String)] = [
        (.zhuyin, "zhuyin", "空白"), (.english, "english", "space"), (.symbols1, "symbols", "空白"),
    ]

    /// Shows a new keyboard and takes a picture of each page.
    private func pictures(developer: Bool, usage: Bool, dark: Bool, width: CGFloat, name: String?) throws -> [Picture] {
        let model = try show(developer: developer, usage: usage, dark: dark, width: width)
        XCTAssertEqual(vc.view.bounds.width, width)
        // The first reading has no CPU yet.
        if model.usageMonitor.isRunning { model.usageMonitor.takeReading() }
        var out: [Picture] = []
        for (page, pageName, space) in Self.pages {
            model.switchPage(page)
            layout()
            let look = "\(pageName)-\(dark ? "dark" : "light")-\(Int(width))"
            let nodes = spokenNodes()
            XCTAssertTrue(nodes.contains { $0.accessibilityLabel == space }, "\(look): no spacebar")
            if !model.modelVariantTag.isEmpty {
                XCTAssertFalse(nodes.contains { "\($0.accessibilityLabel ?? "") \($0.accessibilityValue ?? "")".contains(model.modelVariantTag) },
                               "\(look): VoiceOver says the model name")
            }
            if page == .zhuyin {
                let first = try XCTUnwrap(nodes.first { $0.accessibilityLabel == "輸入\(IdlePunctuation.symbols[0])" }, look)
                XCTAssertLessThanOrEqual(first.accessibilityFrame.minX - window.frame.minX, 12,
                                         "\(look) developer=\(developer) switch=\(usage): something stands left of the punctuation")
            }
            out.append(try Picture(attachScreenshot(name.map { "\($0)-\(look)" } ?? "compare")))
        }
        hide()
        window.isHidden = true
        return out
    }

    /// Four keyboards, one for each choice of Developer Mode and the switch. Three of them are the same picture. In the fourth only the line
    /// is new: it is on the spacebar, as long as its text, and no stroke of it touches the label. The draft rail never changes.
    private func checkTheLine(expected: [CGFloat: String], screenshot: String) throws {
        let savedTree = AccessibilityTree.turn(on: true)
        let bar = GboardTrialFeature.idlePunctuationBar.defaultsKey
        let savedBar = IOSAppGroup.defaults.object(forKey: bar)
        IOSAppGroup.defaults.set(true, forKey: bar)
        defer {
            AccessibilityTree.turn(on: savedTree)
            IOSAppGroup.defaults.set(savedBar, forKey: bar)
        }
        for (width, text) in expected.sorted(by: { $0.key > $1.key }) {
            for dark in [false, true] {
                let plain = try pictures(developer: false, usage: false, dark: dark, width: width, name: "\(screenshot)-off")
                for (developer, usage) in [(true, false), (false, true)] {
                    let other = try pictures(developer: developer, usage: usage, dark: dark, width: width, name: nil)
                    for (i, page) in Self.pages.enumerated() {
                        let new = bounds(other[i].changes(from: plain[i]), plain[i].scale)
                        XCTAssertTrue(new.isNull, "\(page.name) \(width) dark=\(dark) developer=\(developer) switch=\(usage): something changed at \(new)")
                    }
                }
                let shown = try pictures(developer: true, usage: true, dark: dark, width: width, name: "\(screenshot)-on")
                for (i, page) in Self.pages.enumerated() {
                    try checkOneLine(shown[i], plain[i], text: page.page == .zhuyin ? text : nil, "\(page.name) \(width) dark=\(dark)")
                }
            }
        }
    }

    private func checkOneLine(_ on: Picture, _ off: Picture, text: String?, _ message: String) throws {
        XCTAssertEqual(on.width, off.width, message)
        let pixels = on.changes(from: off), line = bounds(pixels, on.scale)
        guard !line.isNull else { return XCTFail("\(message): no line") }
        print("[US1] \(message) line \(line)")
        XCTAssertGreaterThan(line.minY, CGFloat(on.height) / on.scale - GboardKeyboardMetrics.keyHeight - 12, "\(message): not in the last row")
        XCTAssertLessThan(line.height, 12, "\(message): more than one line")
        if let text {
            let font = UIFont.monospacedDigitSystemFont(ofSize: KeyboardUsageLine.fontSize, weight: .regular)
            XCTAssertEqual(line.width, (text as NSString).size(withAttributes: [.font: font]).width, accuracy: 3, "\(message): 「\(text)」")
        }
        // The label: what is drawn on the plain spacebar, from the left end of the line to the next key.
        let keyX = max(Int(line.minX * on.scale) - 6, 0), keyY = Int(line.midY * on.scale)
        func isInk(_ x: Int, _ y: Int) -> Bool { off.distance(x, y, to: off, keyX, keyY) > 24 }
        // The light keycap is only 14 away from the color around it.
        func isKey(_ x: Int, _ y: Int) -> Bool { off.distance(x, y, to: off, keyX, keyY) <= 6 }
        // Left of the line nothing is drawn: up and down from there the next color is the end of the key.
        var top = keyY, bottom = keyY
        while top > 0, isKey(keyX, top - 1) { top -= 1 }
        while bottom + 1 < off.height, isKey(keyX, bottom + 1) { bottom += 1 }
        // Near the top of the key nothing is drawn: there the next color to the right is the end of the key.
        let probe = min(top + Int(3 * on.scale), bottom), rows = probe ... bottom
        var end = keyX
        while end + 1 < off.width, isKey(end + 1, probe) { end += 1 }
        guard end - 6 > keyX else { return XCTFail("\(message): the line at \(line) is not in the lower left corner of the spacebar") }
        var label = Set<Int>()
        for y in rows { for x in keyX ..< end - 6 where isInk(x, y) { label.insert(y * off.width + x) } }
        XCTAssertGreaterThan(label.count, 50, "\(message): the label was not found")
        XCTAssertLessThan(line.maxX * on.scale, CGFloat(end), "\(message): the line leaves the spacebar")
        let touching = pixels.filter { p in
            (-1 ... 1).contains { dy in (-1 ... 1).contains { dx in label.contains((p.y + dy) * off.width + p.x + dx) } }
        }
        XCTAssertEqual(touching.count, 0, "\(message): the line touches the label at \(bounds(touching, on.scale))")
    }

    /// Always the same numbers, as wide as they get: 「CPU 188%  88 MB  餘 88」.
    private func fixTheNumbers() {
        var time = 0.0
        KeyboardModel.usageReadingForTesting = {
            time += 1
            return KeyboardUsageMonitor.Reading(uptime: time, cpuSeconds: time * 1.88, memoryMB: 88, remainingMB: 88)
        }
    }

    /// The fixed name makes this hold without a bundled model too (public CI).
    func testUS1TheLineIsOnTheSpacebarOnlyInDeveloperMode() throws {
        fixTheNumbers()
        KeyboardModel.modelVariantTagForTesting = "Test-Model-Name v0p0a-00k"
        try checkTheLine(expected: [402: "v0p0a-00k  CPU 188%  88 MB  餘 88", 375: "v0p0a  CPU 188%  88 MB  餘 88"], screenshot: "line-test-name")
    }

    /// The same with the name of the bundled model, for the pictures.
    func testUS1TheLineShowsTheBundledModel() throws {
        fixTheNumbers()
        let name = try show(developer: true, usage: false).modelVariantTag
        hide()
        window.isHidden = true
        var expected: [CGFloat: String] = [:]
        for width: CGFloat in [402, 375] {
            let space = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: false).spacebarWidth
            expected[width] = KeyboardUsageLine.text(KeyboardUsageLine.widest, modelName: name, keyWidth: space)
        }
        print("[US1] name 「\(name)」 \(expected[402] ?? "") / \(expected[375] ?? "")")
        try checkTheLine(expected: expected, screenshot: "line")
    }

    // MARK: US2 line

    func testUS2TextAndLevels() {
        XCTAssertEqual(KeyboardUsage(cpuPercent: 12.4, memoryMB: 48.2, remainingMB: 22.1).text, "CPU 12%  48 MB  餘 22")
        XCTAssertEqual(KeyboardUsage(cpuPercent: nil, memoryMB: 48, remainingMB: nil).text, "CPU –  48 MB")
        func level(_ mb: Double?) -> KeyboardUsage.Level { KeyboardUsage(cpuPercent: 0, memoryMB: 48, remainingMB: mb).level }
        XCTAssertEqual(level(nil), .normal)
        XCTAssertEqual(level(15), .normal)
        XCTAssertEqual(level(14.9), .warning)
        XCTAssertEqual(level(8), .warning)
        XCTAssertEqual(level(7.9), .critical)
    }

    func testUS2Contrast() {
        for dark in [false, true] {
            let palette = GboardPalette(colorScheme: dark ? .dark : .light)
            for (pressed, color) in [(false, palette.keyBackground), (true, palette.keyPressedBackground)] {
                // The colors of the keycap as they are drawn, so a new color of the keys is checked too.
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
                XCTAssertTrue(UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: nil))
                let key = WCAGContrast.RGB(r: Double(red), g: Double(green), b: Double(blue))
                for level in [KeyboardUsage.Level.normal, .warning, .critical] {
                    let r = WCAGContrast.ratio(WCAGContrast.RGB(hex: KeyboardUsageColors.line(level, dark: dark, pressed: pressed)), key)
                    print("[US2] dark=\(dark) pressed=\(pressed) \(level): \(String(format: "%.2f", r)):1")
                    XCTAssertGreaterThanOrEqual(r, 4.5, "dark=\(dark) pressed=\(pressed) \(level)")
                }
            }
        }
    }

    /// The name gets shorter before the text gets smaller.
    func testUS2TheNameGivesWayFirst() {
        let name = "Clean-Room v2p9a-30k"
        func shown(_ width: CGFloat) -> String { KeyboardUsageLine.shownName(name, keyWidth: width) }
        XCTAssertEqual([240, 180, 155, 130, 100].map { shown($0) }, [name, "v2p9a-30k", "v2p9a", "v2p9a", ""])
        XCTAssertEqual(KeyboardUsageLine.shownName("v4.2", keyWidth: 180), "v4.2")
        XCTAssertEqual(KeyboardUsageLine.shownName("", keyWidth: 180), "")
        let usage = KeyboardUsage(cpuPercent: 12, memoryMB: 48, remainingMB: 22)
        XCTAssertEqual(KeyboardUsageLine.text(usage, modelName: name, keyWidth: 180), "v2p9a-30k  CPU 12%  48 MB  餘 22")
        XCTAssertEqual(KeyboardUsageLine.text(usage, modelName: name, keyWidth: 100), "CPU 12%  48 MB  餘 22")
        XCTAssertEqual(KeyboardUsageLine.text(usage, modelName: "", keyWidth: 180), "CPU 12%  48 MB  餘 22")
        // Wider and wider keys never show less of the name.
        let lengths = stride(from: CGFloat(60), through: 260, by: 1).map { shown($0).count }
        XCTAssertEqual(lengths, lengths.sorted())
        // On every iPhone with iOS 18, with and without the globe key, some of the name is there and the text is at least 80 % as big.
        let font = UIFont.monospacedDigitSystemFont(ofSize: KeyboardUsageLine.fontSize, weight: .regular)
        for width in [375.0, 390, 393, 402, 414, 420, 428, 430, 440] {
            for globe in [false, true] {
                for alignment in IOSZhuyinLayoutAlignment.allCases {
                    let space = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: globe, alignment: alignment).spacebarWidth
                    let text = KeyboardUsageLine.text(KeyboardUsageLine.widest, modelName: name, keyWidth: space)
                    XCTAssertTrue(text.hasPrefix("v2p9a"), "\(width) globe=\(globe) \(alignment): \(text)")
                    XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: font]).width * KeyboardUsageLine.minimumScale + 7, space)
                }
            }
        }
    }

    /// The widest usage without a name fits the spacebar on one line, under its label, at 9 pt.
    func testUS2LineFitsUnderTheSpacebarLabel() throws {
        let font = UIFont.monospacedDigitSystemFont(ofSize: KeyboardUsageLine.fontSize, weight: .bold)
        let widest = KeyboardUsage(cpuPercent: 188, memoryMB: 188, remainingMB: 188).text
        let size = (widest as NSString).size(withAttributes: [.font: font])
        for width in [375.0, 402.0, 440.0] {
            for alignment in IOSZhuyinLayoutAlignment.allCases {
                let space = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: true, alignment: alignment).spacebarWidth
                // Grid with the globe at 375 pt is 2 pt short of the widest text; the line shrinks to 80 % at most.
                XCTAssertLessThanOrEqual(size.width * (alignment == .grid ? 0.95 : 1) + 7, space, "\(alignment) \(width)")
            }
        }
        // Capital letters and digits only: the ink spans the cap height above the baseline.
        let inkTop = GboardKeyboardMetrics.keyHeight - 1 + font.descender - font.capHeight
        let label = UIFont.systemFont(ofSize: 14)
        let labelInkBottom = GboardKeyboardMetrics.keyHeight / 2 + label.lineHeight / 2 + label.descender + 2
        print("[US2] width \(size.width), usage ink top \(inkTop), label ink bottom \(labelInkBottom), key \(GboardKeyboardMetrics.keyHeight)")
        XCTAssertGreaterThanOrEqual(inkTop, labelInkBottom)
    }

    func testUS2LineShowsWhileTypingAndKeepsTheHeight() throws {
        for dark in [false, true] {
            let model = try show(developer: true, usage: true, dark: dark)
            let height = vc.view.bounds.height
            attachScreenshot("usage-idle-\(dark ? "dark" : "light")")
            model.press(.char("j")); model.press(.char("i")); model.press(.char("3"))
            layout()
            XCTAssertTrue(model.showsUsage)
            XCTAssertNotNil(model.usageMonitor.usage)
            XCTAssertEqual(vc.view.bounds.height, height)
            attachScreenshot("usage-typing-\(dark ? "dark" : "light")")
            hide()
            window.isHidden = true
        }
    }

    // MARK: US3 sampling

    func testUS3OneReadingPerSecondAndNoneWhileOff() {
        var clock = KeyboardUsageMonitor.Reading(uptime: 10, cpuSeconds: 1, memoryMB: 48, remainingMB: 22)
        let monitor = KeyboardUsageMonitor { clock }
        XCTAssertEqual(monitor.readingCount, 0)
        XCTAssertFalse(monitor.isRunning)
        monitor.start()
        monitor.start()
        XCTAssertEqual(monitor.readingCount, 1)
        XCTAssertNil(monitor.usage?.cpuPercent)
        clock.uptime = 12
        clock.cpuSeconds = 1.5
        monitor.takeReading()
        XCTAssertEqual(try XCTUnwrap(monitor.usage?.cpuPercent), 25, accuracy: 0.001)
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        XCTAssertEqual(monitor.readingCount, 4, "two timer readings in 2.5 s")
        monitor.stop()
        XCTAssertNil(monitor.usage)
        RunLoop.main.run(until: Date().addingTimeInterval(1.3))
        XCTAssertEqual(monitor.readingCount, 4)
    }

    func testUS3KeyboardReadsNothingWhileOffAndStopsWhenHidden() throws {
        var model = try show(developer: true, usage: false)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(model.usageMonitor.readingCount, 0)
        XCTAssertFalse(model.usageMonitor.isRunning)
        hide()
        model = try show(developer: true, usage: true)
        let monitor = model.usageMonitor
        XCTAssertTrue(monitor.isRunning)
        hide()
        XCTAssertFalse(monitor.isRunning)
        let count = monitor.readingCount
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(monitor.readingCount, count)
    }

    func testUS3CurrentReadingIsPlausible() {
        let a = KeyboardUsageMonitor.Reading.current()
        XCTAssertGreaterThan(a.memoryMB, 1)
        XCTAssertGreaterThan(a.cpuSeconds, 0)
        if let left = a.remainingMB { XCTAssertGreaterThan(left, 0) }
    }

    /// [measure] CPU and footprint of an idle keyboard, the line off and on, 20 s each.
    func testUS5MeasureCost() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TAIPO_MEASURE"] == "1", "measurement only")
        for usage in [false, true, false, true] {
            let model = try show(developer: true, usage: usage)
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            let a = KeyboardUsageMonitor.Reading.current()
            RunLoop.main.run(until: Date().addingTimeInterval(20))
            let b = KeyboardUsageMonitor.Reading.current()
            print(String(format: "[IOS_063_COST] usage=%@ cpu %.3f%% footprint %.2f -> %.2f MB readings %d",
                         usage ? "on" : "off", (b.cpuSeconds - a.cpuSeconds) / (b.uptime - a.uptime) * 100,
                         a.memoryMB, b.memoryMB, model.usageMonitor.readingCount))
            hide()
            window.isHidden = true
        }
    }
}
