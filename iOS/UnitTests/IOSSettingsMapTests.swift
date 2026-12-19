import Foundation
import XCTest

/// Spec 066 source guards for the settings pages. Foundation and XCTest only, so this file also runs
/// on the Mac without a simulator.
final class IOSSettingsMapTests: XCTestCase {
    /// Every identifier and binding of the one-page settings (commit a2ea7aa), before the split.
    /// `thirdPartyNoticesDoneButton` is the only one that is gone: the page has a back button.
    private static let before = [
        "voiceBackToSession", "openSystemSettingsButton", "openMicSettingsButton", "tryField", "tryoutSoftKeyMixToggle",
        "openTouchProfilingSandboxButton", "keycapLegendModePicker", "homingHapticsToggle", "gripCalibrationToggle",
        "spatialCalibrationVariantPicker", "spatialTelemetryRow-", "englishLegendStylePicker",
        "zhuyinLayoutAlignmentPicker", "resetGripCalibrationButton", "s2Toggle", "voiceStatus", "developerModeToggle",
        "key2TextToggle", "activeModelVariantLabel", "modelVariantPicker", "enKey2TextToggle", "softKeyMixStatus",
        "softKeyCountLabel", "privacyPolicyLink", "thirdPartyNoticesButton", "thirdPartyNoticesContent", "versionFooter",
        "flightRecorderPeakLabel", "flightRecorderPidChangesLabel", "flightRecorderPreviousEndLabel",
        "copyFlightRecorderReportButton", "reloadFlightRecorderButton", "clearFlightRecorderButton",
        "qwen3DownloadButton", "qwen3CancelDownloadButton", "qwen3ModelReadyLabel", "qwen3DeleteButton", "trial-",
        "glideSpeedModePicker", "glideHapticStylePicker", "glideHapticNote", "glideHapticCooldownToggle",
        "composingGlideBehaviorPicker", "hapticTryOutStrip", "hapticTryOutReset",
        "$model.softKeyMixEnabled", "$model.keycapLegendMode", "$model.hapticsEnabled", "$model.homingHapticsEnabled",
        "$model.gripCalibrationEnabled", "$model.spatialCalibrationVariant", "$model.englishLegendStyle",
        "$model.zhuyinLayoutAlignment", "$model.s2Enabled", "$model.developerModeEnabled", "$model.key2TextEnabled",
        "$model.modelVariant", "$model.enKey2TextEnabled", "$model.key2TextBeamSize",
        "model.debugLines", "model.footprint", "TestSupportSection",
    ]

    /// HP1: the table of Spec 066 names every old item, and the file it names really has it.
    func testHP1EverySettingHasAPage() throws {
        let spec = try text("docs/specs/066-ios-settings-categories/spec.md")
        var mapped = Set<String>()
        for line in spec.components(separatedBy: "\n") where line.hasPrefix("| ") && line.hasSuffix(".swift` |") {
            let cells = line.components(separatedBy: " | ")
            XCTAssertEqual(cells.count, 5, line)
            guard cells.count == 5 else { continue }
            let file = cells[4].replacingOccurrences(of: "`", with: "").replacingOccurrences(of: " |", with: "")
            let source = (try? text(file)) ?? ""
            for name in Self.codeSpans(cells[1]) {
                mapped.insert(name)
                XCTAssertTrue(source.contains(name), "\(file) has no \(name)")
            }
        }
        XCTAssertEqual(Set(Self.before).subtracting(mapped), [], "not in the table")
    }

    /// HP6: quotes, wording, spacing between Chinese and Latin text, colours and truncation.
    func testHP6CopyAndStyle() throws {
        let files = try settingsFiles()
        XCTAssertGreaterThanOrEqual(files.count, 8, "one file per page")
        let spacing = try NSRegularExpression(pattern: "[\\u4e00-\\u9fff][A-Za-z0-9]|[A-Za-z0-9%][\\u4e00-\\u9fff]")
        for (name, source) in files {
            for style in [".secondary)", ".tertiary)", ".orange", ".red)", ".green)", ".lineLimit(", ".truncationMode(", "minimumScaleFactor"] {
                XCTAssertFalse(source.contains(style), "\(name): \(style)")
            }
            for line in source.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for copy in Self.literals(line) {
                    for word in ["『", "』", "您", "點擊", "共用容器", "按「說」", "請注意", "成功"] {
                        XCTAssertFalse(copy.contains(word), "\(name): \(copy)")
                    }
                    // An interpolation reads as a space here: 「\(n) 句」 is written with its own space.
                    let plain = copy.replacingOccurrences(of: "\\\\\\([^)]*\\)+", with: " ", options: .regularExpression)
                    let range = NSRange(plain.startIndex..., in: plain)
                    XCTAssertNil(spacing.firstMatch(in: plain, range: range), "\(name): half-width space in \(copy)")
                }
            }
        }
    }

    /// HP7: the confirmation, the microphone way out and the one ungated touch-test entry stay.
    func testHP7SafetyAndEntries() throws {
        let files = try settingsFiles()
        // What cannot be undone asks first: one place each, as the action of a `ConfirmedButton`.
        let confirmed = [("iOS/App/Settings/SlipCorrectionPage.swift", "重設個人握姿？", "model.resetGripCalibration()"),
                         ("iOS/App/Settings/VoiceInputPage.swift", "刪除模型？", "manager.deleteModel()"),
                         ("iOS/App/Settings/MemoryFlightRecorderPage.swift", "清除紀錄？", "recorder.clear()"),
                         ("iOS/App/TouchProfilingSandboxView.swift", "清除結果？", "session.clearResult()")]
        for (path, question, action) in confirmed {
            let source = try text(path)
            XCTAssertEqual(source.components(separatedBy: action).count - 1, 1, "\(path): \(action)")
            let call = try XCTUnwrap(source.components(separatedBy: "ConfirmedButton(").first { $0.contains(action) && $0.contains(question) }, path)
            XCTAssertFalse(try XCTUnwrap(call.components(separatedBy: action).first).contains("Button("), "\(path): another button before it")
        }
        let rows = try XCTUnwrap(files["SettingsRows.swift"])
        XCTAssertTrue(rows.contains("Button(verb, role: .destructive, action: action)"), "only the dialog acts")
        XCTAssertTrue(rows.contains("Button { asks = true } label: {"), "the row only asks")
        let slip = try XCTUnwrap(files["SlipCorrectionPage.swift"])
        XCTAssertFalse(slip.contains("showsDeveloper"))
        XCTAssertEqual(files.values.joined().components(separatedBy: "openTouchProfilingSandboxButton").count - 1, 1)
        let notice = try XCTUnwrap(files["VoiceNoticeSection.swift"])
        XCTAssertTrue(notice.contains("Button(\"前往設定\") { MainView.openSystemSettings() }"), "the button opens the settings")
        // The walk in SettingsWalkTests may reach the page of Taipo by hand, so the address is checked here.
        XCTAssertTrue(try text("iOS/App/TaipoApp.swift").contains("""
            static func openSystemSettings() {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        """), "the settings button opens the system's address for the settings of this app")
        XCTAssertTrue(notice.contains("NavigationLink(\"前往下載\", value: SettingsPage.voice)"), "the way to the download")
        for page in ["SettingsHomePage.swift", "TryOutPage.swift", "VoiceInputPage.swift"] {
            XCTAssertTrue(files[page]?.contains("VoiceNoticeSection(") ?? false, page)
        }
    }

    /// HP15: no button of the main app does nothing; only a dialog's cancel button may be empty.
    func testHP15NoEmptyButtons() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 15)
        for url in files {
            XCTAssertEqual(Self.emptyButtons(try String(contentsOf: url, encoding: .utf8)), [], url.lastPathComponent)
        }
        // Controls: the shapes the pages use.
        for empty in ["Button(\"A\") {}", "Button(\"A\") { }", "Button(\"A\") {\n            // TODO\n        }", "Button {} label: { Text(\"A\") }",
                      "Button(\"重設\", role: .destructive) {}", "Button(\"A\", action: {})"] {
            XCTAssertEqual(Self.emptyButtons(empty).count, 1, empty)
        }
        for fine in ["Button(\"取消\", role: .cancel) {}", "Button(\"A\") { go() }", "Button(\"A\", action: onOpen)", "Button { go() } label: { Text(\"A\") }"] {
            XCTAssertEqual(Self.emptyButtons(fine), [], fine)
        }
    }

    private static func emptyButtons(_ source: String) -> [String] {
        let code = source.replacingOccurrences(of: "//[^\n]*", with: "", options: .regularExpression)
        let pattern = "Button\\s*(\\([^{}]*\\))?\\s*\\{\\s*\\}|Button\\([^{}]*action:\\s*\\{\\s*\\}"
        var found: [String] = []
        var from = code.startIndex
        while let range = code.range(of: pattern, options: .regularExpression, range: from ..< code.endIndex) {
            if !code[range].contains("role: .cancel") { found.append(String(code[range])) }
            from = range.upperBound
        }
        return found
    }

    /// HP10: the whole main app uses the purpose colours for text: no system secondary text (3.44:1 on
    /// white), no system orange or red text (2.20:1 and 3.55:1), no system accent, no default headers.
    func testHP10OneSetOfTextColours() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 15)
        let banned = ["foregroundStyle(.secondary)", "foregroundStyle(.tertiary)", "foregroundColor(.secondary)",
                      "foregroundStyle(.orange)", "foregroundStyle(.red)", "? Color.red : Color.primary", "accentColor",
                      "role: .destructive) {\n                session", "Section(\""]
        for url in files {
            let source = try String(contentsOf: url, encoding: .utf8)
            for style in banned { XCTAssertFalse(source.contains(style), "\(url.lastPathComponent): \(style)") }
        }
    }

    // MARK: - Helpers

    private func text(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The settings pages by file name.
    private func settingsFiles() throws -> [String: String] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Settings")
        var out: [String: String] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            where url.pathExtension == "swift" {
            out[url.lastPathComponent] = try String(contentsOf: url, encoding: .utf8)
        }
        out["SpacebarFeelSection.swift"] = try text("iOS/App/SpacebarFeelSection.swift")
        return out
    }

    private static func codeSpans(_ cell: String) -> [String] {
        cell.components(separatedBy: "`").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
    }

    private static func literals(_ line: String) -> [String] {
        line.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
    }
}
