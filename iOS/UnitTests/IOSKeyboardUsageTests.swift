import Darwin
import Foundation
import SwiftUI
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 063: the 「●」 badge with the model name while it is open, the usage line on the spacebar, and its one reading per second.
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

    // MARK: US1 badge

    func testUS1BadgeOnlyInDeveloperModeAndChoiceIsRemembered() throws {
        var model = try show(developer: false, usage: true)
        XCTAssertFalse(model.showsUsage)
        model.toggleUsage()
        XCTAssertTrue(settings.keyboardUsageShown, "no badge, so nothing to toggle")
        hide()

        model = try show(developer: true, usage: false)
        XCTAssertFalse(model.showsUsage)
        // Without a bundled model no variant is selected and the tag is empty.
        XCTAssertEqual(model.modelVariantTag, KeyboardModel.key2TextEngine.selectedModelVariant?.displayTag ?? "")
        model.toggleUsage()
        XCTAssertTrue(model.showsUsage)
        XCTAssertTrue(model.usageMonitor.isRunning)
        hide()

        settings = IOSKey2TextSettings()
        XCTAssertTrue(settings.keyboardUsageShown)
        model = try show(developer: true, usage: settings.keyboardUsageShown)
        XCTAssertTrue(model.showsUsage, "the choice survives a new keyboard")
        model.toggleUsage()
        XCTAssertFalse(model.showsUsage)
        XCTAssertFalse(model.usageMonitor.isRunning)
        XCTAssertFalse(settings.keyboardUsageShown)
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

    /// Everybody else sees no dot and no model name: the punctuation starts at the left edge. VoiceOver never says the name.
    func testUS1NoDotAndNoModelNameWithoutDeveloperMode() throws {
        let savedTree = AccessibilityTree.turn(on: true)
        let bar = GboardTrialFeature.idlePunctuationBar.defaultsKey
        let savedBar = IOSAppGroup.defaults.object(forKey: bar)
        IOSAppGroup.defaults.set(true, forKey: bar)
        defer {
            AccessibilityTree.turn(on: savedTree)
            IOSAppGroup.defaults.set(savedBar, forKey: bar)
        }
        let badge = [KeyboardUsageBadge.label(showing: false), KeyboardUsageBadge.label(showing: true)]
        var left: [Bool: CGFloat] = [:]
        for developer in [false, true] {
            try show(developer: developer, usage: false)
            let nodes = spokenNodes()
            let first = try XCTUnwrap(nodes.first { $0.accessibilityLabel == "輸入\(IdlePunctuation.symbols[0])" }, "developer=\(developer)")
            left[developer] = first.accessibilityFrame.minX - window.frame.minX
            XCTAssertEqual(nodes.contains { badge.contains($0.accessibilityLabel ?? "") }, developer, "developer=\(developer)")
            for variant in IOSKey2TextModelVariant.allCases {
                XCTAssertFalse(nodes.contains { "\($0.accessibilityLabel ?? "") \($0.accessibilityValue ?? "")".contains(variant.displayTag) },
                               "VoiceOver says \(variant.displayTag), developer=\(developer)")
            }
            hide()
            window.isHidden = true
        }
        let off = try XCTUnwrap(left[false]), on = try XCTUnwrap(left[true])
        XCTAssertLessThanOrEqual(off, 12, "nothing stands left of the punctuation")
        XCTAssertGreaterThanOrEqual(on - off, KeyboardUsageBadge.hitSize.width)
    }

    /// Where the badge and the first punctuation mark stand, and the columns between the left edge of the badge and that mark
    /// that something is drawn in. The gap after the badge counts too, so a name that is wider than its badge is seen.
    private struct BadgeLook {
        var badge: CGRect, ink: ClosedRange<CGFloat>, punctuation: CGFloat
    }

    private func assertSame(_ a: BadgeLook, _ b: BadgeLook, _ message: String) {
        XCTAssertEqual(a.badge.minX, b.badge.minX, accuracy: 0.5, message)
        XCTAssertEqual(a.badge.width, b.badge.width, accuracy: 0.5, message)
        XCTAssertEqual(a.ink.lowerBound, b.ink.lowerBound, accuracy: 0.5, message)
        XCTAssertEqual(a.ink.upperBound, b.ink.upperBound, accuracy: 0.5, message)
        XCTAssertEqual(a.punctuation, b.punctuation, accuracy: 0.5, message)
    }

    private func badgeLook(showing: Bool, screenshot name: String) throws -> BadgeLook {
        layout()
        func frame(_ label: String) throws -> CGRect {
            let node = try XCTUnwrap(spokenNodes().first { $0.accessibilityLabel == label }, "\(name): no \(label)")
            return node.accessibilityFrame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        }
        let badge = try frame(KeyboardUsageBadge.label(showing: showing))
        let punctuation = try frame("輸入\(IdlePunctuation.symbols[0])").minX

        let image = attachScreenshot(name), scale = image.scale
        let area = CGRect(x: badge.minX, y: badge.minY + 6, width: punctuation - badge.minX, height: badge.height - 12)
        let pixels = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale).integral
        let crop = try XCTUnwrap(image.cgImage?.cropping(to: pixels))
        let w = crop.width, h = crop.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        try data.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        // The top left corner of the badge is empty: a pixel far from its color is ink.
        var inked: [Int] = []
        for x in 0 ..< w {
            for y in 0 ..< h {
                let at = (y * w + x) * 4
                let distance = (0 ..< 3).map { (c: Int) -> Int in abs(Int(data[at + c]) - Int(data[c])) }.max() ?? 0
                if distance > 40 { inked.append(x); break }
            }
        }
        let first = try XCTUnwrap(inked.first, "\(name): no dot"), last = try XCTUnwrap(inked.last)
        return BadgeLook(badge: badge, ink: CGFloat(first) / scale ... CGFloat(last + 1) / scale, punctuation: punctuation)
    }

    /// Closed, the badge is the dot alone and the punctuation follows it. Open, the model name stands beside the dot. A new
    /// keyboard keeps the choice. The fixed name makes this hold without a bundled model too (public CI).
    func testUS1ModelNameShowsOnlyWhileTheUsageLineIsOn() throws {
        let name = "Test-Model-Name v0p0-00k"
        KeyboardModel.modelVariantTagForTesting = name
        for width in Self.widths {
            for dark in [false, true] {
                let moved = try checkBadgeOpensAndCloses(name: name, dark: dark, width: width, screenshot: "badge-test-name")
                XCTAssertGreaterThan(moved, 60, "\(width) pt, dark=\(dark): the punctuation makes room for the name")
            }
        }
    }

    /// The same with the name of the bundled model, for the pictures.
    func testUS1BundledModelNameShowsOnlyWhileTheUsageLineIsOn() throws {
        let name = try show(developer: true, usage: false).modelVariantTag
        hide()
        window.isHidden = true
        for width in Self.widths {
            for dark in [false, true] {
                try checkBadgeOpensAndCloses(name: name, dark: dark, width: width, screenshot: "badge")
            }
        }
    }

    /// iPhone 17 Pro, and the narrowest iPhone with iOS 18 (SE, 13 mini).
    private static let widths: [CGFloat] = [402, 375]

    /// Returns how far the punctuation moves to the right when the badge opens.
    @discardableResult
    private func checkBadgeOpensAndCloses(name: String, dark: Bool, width: CGFloat, screenshot: String) throws -> CGFloat {
        let savedTree = AccessibilityTree.turn(on: true)
        let bar = GboardTrialFeature.idlePunctuationBar.defaultsKey
        let savedBar = IOSAppGroup.defaults.object(forKey: bar)
        IOSAppGroup.defaults.set(true, forKey: bar)
        defer {
            AccessibilityTree.turn(on: savedTree)
            IOSAppGroup.defaults.set(savedBar, forKey: bar)
        }
        let look = "\(dark ? "dark" : "light")-\(Int(width))"
        var model = try show(developer: true, usage: false, dark: dark, width: width)
        XCTAssertEqual(vc.view.bounds.width, width, look)
        XCTAssertEqual(model.modelVariantTag, name, look)
        let closed = try badgeLook(showing: false, screenshot: "\(screenshot)-closed-\(look)")
        model.toggleUsage()
        let open = try badgeLook(showing: true, screenshot: "\(screenshot)-open-\(look)")
        XCTAssertEqual(model.modelVariantTag, name, look)
        print("[US1] \(look) name 「\(name)」 closed \(closed) open \(open)")
        if !name.isEmpty {
            XCTAssertFalse(spokenNodes().contains { "\($0.accessibilityLabel ?? "") \($0.accessibilityValue ?? "")".contains(name) },
                           "\(look): VoiceOver says the name")
        }

        XCTAssertEqual(closed.badge.width, KeyboardUsageBadge.hitSize.width, accuracy: 0.5, look)
        XCTAssertEqual(closed.badge.height, KeyboardUsageBadge.hitSize.height, accuracy: 0.5, look)
        XCTAssertLessThanOrEqual(closed.ink.upperBound - closed.ink.lowerBound, 6, "\(look): the 5 pt dot and nothing else")
        XCTAssertEqual(closed.punctuation - closed.badge.minX, KeyboardUsageBadge.hitSize.width + 6, accuracy: 0.5,
                       "\(look): the punctuation follows the hit area")

        let font = UIFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        let nameWidth = name.isEmpty ? 0 : 3 + (name as NSString).size(withAttributes: [.font: font]).width
        XCTAssertEqual(open.ink.lowerBound, closed.ink.lowerBound, accuracy: 0.5, "\(look): the dot stays")
        XCTAssertEqual(open.ink.upperBound - open.ink.lowerBound, 5 + nameWidth, accuracy: 3, "\(look): the dot and the whole name")
        XCTAssertEqual(open.badge.width, max(KeyboardUsageBadge.hitSize.width, 5 + nameWidth), accuracy: 2, look)
        XCTAssertLessThanOrEqual(open.ink.upperBound, open.badge.width + 0.5, "\(look): the name stays inside the badge, clear of the punctuation")
        XCTAssertEqual(open.punctuation - closed.punctuation, open.badge.width - closed.badge.width, accuracy: 0.5,
                       "\(look): no room is kept for the name")
        hide()
        window.isHidden = true

        settings = IOSKey2TextSettings()
        model = try show(developer: true, usage: settings.keyboardUsageShown, dark: dark, width: width)
        assertSame(try badgeLook(showing: true, screenshot: "\(screenshot)-open-again-\(look)"), open, "\(look): a new keyboard stays open")
        model.toggleUsage()
        assertSame(try badgeLook(showing: false, screenshot: "\(screenshot)-closed-again-\(look)"), closed, "\(look): both are gone")
        XCTAssertFalse(model.showsUsage)
        hide()
        window.isHidden = true
        return open.punctuation - closed.punctuation
    }

    func testUS1BadgeHitAreaAndLabels() {
        XCTAssertGreaterThanOrEqual(KeyboardUsageBadge.hitSize.width, 24)
        XCTAssertGreaterThanOrEqual(KeyboardUsageBadge.hitSize.height, 24)
        XCTAssertLessThanOrEqual(KeyboardUsageBadge.hitSize.height, GboardKeyboardMetrics.candidateBarHeight)
        XCTAssertEqual(KeyboardUsageBadge.label(showing: false), "顯示鍵盤用量")
        XCTAssertEqual(KeyboardUsageBadge.label(showing: true), "隱藏鍵盤用量")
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
            let key = KeyboardColorTokens.keyBackground(dark: dark)
            for level in [KeyboardUsage.Level.normal, .warning, .critical] {
                let r = WCAGContrast.ratio(KeyboardUsageColors.line(level, dark: dark), key)
                print("[US2] dark=\(dark) \(level): \(String(format: "%.2f", r)):1")
                XCTAssertGreaterThanOrEqual(r, 4.5)
            }
            let rail: UInt32 = dark ? 0x1E2128 : 0xFFFFFF
            for state in [IOSKey2TextEngineState.ready, .loading, .unloaded, .disabled] {
                let r = WCAGContrast.ratio(KeyboardUsageColors.dot(state, key2TextEnabled: true, secureInput: false, dark: dark), rail)
                XCTAssertGreaterThanOrEqual(r, 3, "dark=\(dark) \(state)")
            }
        }
    }

    /// The widest text fits the spacebar on one line, under its label, at 9 pt.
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
