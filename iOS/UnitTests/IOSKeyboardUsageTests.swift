import Darwin
import Foundation
import SwiftUI
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 063: the 「● v4.2」 badge, the usage line on the spacebar, and its one reading per second.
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

    private func attachScreenshot(_ name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        if let dir = ProcessInfo.processInfo.environment["TAIPO_SHOT_DIR"], let png = image.pngData() {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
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
            let space = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: true).spacebarWidth
            XCTAssertLessThanOrEqual(size.width + 7, space, "\(width)")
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
