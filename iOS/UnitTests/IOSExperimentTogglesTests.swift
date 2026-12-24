import CoreGraphics
import Foundation
import TaipoIME
import TaipoIOSShared
import XCTest
@testable import Taipo

/// Temporary TestFlight 1.0.1 experiments: English sub-label color, Zhuyin Grid alignment, and the
/// composing Return label (Spec 056).
final class IOSExperimentTogglesTests: XCTestCase {
    private func isolatedSettings() throws -> (IOSKey2TextSettings, UserDefaults, String) {
        let suite = "com.unknowntpo.taipo.ios.test.exp.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (IOSKey2TextSettings(defaults: defaults), defaults, suite)
    }

    // MARK: - EX1 English sub-label color

    /// Spec 061 KC2 moved the default to `systemBlue`; the gray styles stay as options.
    func testEX1_englishLegendStyleDefaultsToSystemBlueAndGrayDeepensWithIncreasedContrast() throws {
        let (settings, defaults, suite) = try isolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(settings.englishLegendStyle, .systemBlue)
        XCTAssertEqual(IOSEnglishLegendStyle.allCases.map(\.displayTitle), ["系統藍（預設）", "中性灰", "極淡灰", "純注音", "原版藍"])
        XCTAssertNil(IOSEnglishLegendStyle.systemBlue.grayOpacity(dark: true, increasedContrast: true))

        XCTAssertEqual(IOSEnglishLegendStyle.neutralGray.grayOpacity(dark: true, increasedContrast: false), 0.56)
        XCTAssertEqual(IOSEnglishLegendStyle.neutralGray.grayOpacity(dark: false, increasedContrast: false), 0.68)
        for style in [IOSEnglishLegendStyle.neutralGray, .faintGray] {
            for dark in [true, false] {
                let normal = try XCTUnwrap(style.grayOpacity(dark: dark, increasedContrast: false))
                let increased = try XCTUnwrap(style.grayOpacity(dark: dark, increasedContrast: true))
                XCTAssertGreaterThan(increased, normal, "\(style) dark=\(dark): Increased Contrast deepens the gray")
            }
        }
        XCTAssertLessThan(try XCTUnwrap(IOSEnglishLegendStyle.faintGray.grayOpacity(dark: true, increasedContrast: false)), 0.56)
        XCTAssertNil(IOSEnglishLegendStyle.zhuyinOnly.grayOpacity(dark: true, increasedContrast: false))
        XCTAssertFalse(IOSEnglishLegendStyle.zhuyinOnly.showsEnglishLetter)
        XCTAssertNil(IOSEnglishLegendStyle.originalBlue.grayOpacity(dark: false, increasedContrast: false))

        settings.englishLegendStyle = .zhuyinOnly
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).englishLegendStyle, .zhuyinOnly)
        defaults.set("rainbow", forKey: IOSKey2TextSettings.Keys.englishLegendStyle)
        XCTAssertEqual(settings.englishLegendStyle, .systemBlue, "unknown values fall back to the default")
    }

    // MARK: - EX2 Grid alignment: one geometry for drawing and hit-testing

    func testEX2_gridAlignmentLinesUpEveryDachenColumnAndStandardStaysUnchanged() throws {
        let (settings, defaults, suite) = try isolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(settings.zhuyinLayoutAlignment, .standard)
        settings.zhuyinLayoutAlignment = .grid
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).zhuyinLayoutAlignment, .grid)
        XCTAssertEqual(IOSZhuyinLayoutAlignment.allCases.map(\.displayTitle), ["標準錯位", "Grid 對齊直列"])

        for width: CGFloat in [375, 390, 402, 430] {
            let standard = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width)
            XCTAssertEqual(standard, GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width)),
                           "standard alignment is the existing geometry @\(width)")
            XCTAssertEqual(GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: .standard), standard)

            let grid = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: .grid)
            XCTAssertEqual(grid.count, 41)
            let pitch = Double(GboardKeyboardMetrics.columnPitch(forKeyboardWidth: width))
            for alignment in IOSZhuyinLayoutAlignment.allCases {
                let keys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: alignment)
                // KeyboardView draws Rows 2–3 after a leading spacer of `pitch × rowInsetPitchFraction`.
                for (row, chars) in KeyboardLayout.rows.enumerated() {
                    let inset = (row == 1 || row == 2) ? alignment.rowInsetPitchFraction * pitch : 0
                    for (col, ch) in chars.enumerated() {
                        let frame = try XCTUnwrap(keys.first { $0.char == ch }?.frame)
                        XCTAssertEqual(frame.x, inset + Double(col) * pitch, accuracy: 1e-9,
                                       "\(alignment) \(ch) @\(width): hit-test frame matches the drawn key")
                    }
                }
            }
            // Grid: the four keys of each Dachen column share one center x (ㄅㄆㄇㄈ is 1 q a z).
            for col in 0..<10 {
                let xs = KeyboardLayout.rows.map { row in grid.first { $0.char == row[col] }!.frame.midX }
                XCTAssertEqual(Set(xs.map { ($0 * 1000).rounded() }).count, 1, "column \(col) @\(width)")
            }
        }
    }

    func testEX2_touchProfilingRecordsLayoutAlignmentAndDrawsTheSameGeometry() throws {
        let keys = TouchProfilingKeyboardGeometry.keys(for: .zh, keyboardWidth: 402, alignment: .grid)
        XCTAssertEqual(keys, GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: 402, alignment: .grid))
        let meta = TouchProfilingSessionMetadata(
            recordedAtISO: "2026-12-16T04:45:00.000Z", appVersion: "1.0.1", buildNumber: "1", deviceModel: "iPhone17,1",
            screenSizePt: TouchProfilingSize(width: 402, height: 874), screenScale: 3, orientation: "portrait",
            keyboardSizePt: TouchProfilingSize(width: 402, height: 270), activeModel: "v4.2")
        let session = TouchProfilingAnalysis(events: []).buildSession(
            metadata: meta, gripMode: .twoThumb, layoutAlignment: .grid, intendedText: nil, userNote: nil)
        XCTAssertEqual(session.layoutAlignment, "grid")
        let json = try XCTUnwrap(String(data: session.encodedJSONData(), encoding: .utf8))
        XCTAssertTrue(json.contains(#""layout_alignment" : "grid""#))
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: session.encodedJSONData()) as? [String: Any])
        old.removeValue(forKey: "layout_alignment")
        XCTAssertNil(try TouchProfilingSession.decode(from: JSONSerialization.data(withJSONObject: old)).layoutAlignment)
    }

    // MARK: - EX3 Composing Return label

    @MainActor
    func testEX3_composingReturnKeyReadsConfirm() throws {
        for showsFieldAction in [false, true] {
            let confirm = KeyboardModel.returnKeyPresentation(composing: true, fieldType: .send,
                                                              showsFieldAction: showsFieldAction)
            XCTAssertEqual(confirm.content, .symbol("checkmark", points: 17))
            XCTAssertTrue(confirm.usesAccent)
            XCTAssertEqual(confirm.accessibilityLabel, "確認")
        }
        let iosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = iosDir.appendingPathComponent("Keyboard/KeyboardView.swift")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("source not reachable") }
        let view = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(view.contains("Text(\"送出\")"))
        XCTAssertEqual(view.components(separatedBy: "ReturnActionKey(").count - 1, 3)
        XCTAssertTrue(view.contains("returnKeyPresentation(composing: model.isComposing)"))
        XCTAssertTrue(view.contains("returnKeyPresentation(composing: model.isEnglishComposing)"))
    }
}
