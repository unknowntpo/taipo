import Foundation
import XCTest

/// Spec 066 source guards for the settings pages. Foundation and XCTest only, so this file also runs
/// on the Mac without a simulator.
final class IOSSettingsMapTests: XCTestCase {
    func testHP23SettingsStackSharesTitleSpacingAcrossDestinations() throws {
        let app = try text("iOS/App/TaipoApp.swift")
        XCTAssertTrue(app.contains(".navigationDestination(for: SettingsPage.self) { page($0) }"))
        XCTAssertTrue(app.contains(".settingsLargeTitleSpacing()"))
        let rows = try text("iOS/App/Settings/SettingsRows.swift")
        XCTAssertTrue(rows.contains("contentMargins(.top, SettingsMetrics.largeTitleScrollMargin, for: .scrollContent)"))
    }

    func testHP23InlineTitlesAndEditorResetScrollMargins() throws {
        let folder = "iOS/App/Settings"
        let pages = try FileManager.default.contentsOfDirectory(atPath: Self.root.appendingPathComponent(folder).path)
            .filter { $0.hasSuffix(".swift") }
            .filter { try text("\(folder)/\($0)").contains(".navigationBarTitleDisplayMode(.inline)") }.sorted()
        XCTAssertEqual(pages, ["FeedbackPage.swift", "PrivacyPage.swift"], "every page with an inline title is checked below")
        for page in pages {
            let source = try text("\(folder)/\(page)")
            XCTAssertTrue(source.contains(".navigationBarTitleDisplayMode(.inline)\n        .contentMargins(.top, nil, for: .scrollContent)"), page)
        }
        let tryOut = try text("iOS/App/Settings/TryOutPage.swift")
        XCTAssertTrue(tryOut.contains("TextEditor(text: $draft)\n                        .contentMargins(.top, nil, for: .scrollContent)"))
    }

    /// HP23: the extra space above the first item. A larger one makes the title gap wider than the section gap.
    func testHP23LargeTitleSpacingValue() throws {
        let rows = try code("iOS/App/Settings/SettingsRows.swift")
        XCTAssertTrue(rows.contains("static let largeTitleScrollMargin: CGFloat = 12 }"), "the approved title spacing is 12 pt")
    }

    /// HP24: the home page gives the version row what the app bundle says.
    func testHP24HomeReadsTheBundleVersion() throws {
        let home = try code("iOS/App/Settings/SettingsHomePage.swift")
        XCTAssertTrue(home.contains("""
            if pages.contains(.privacy) { \
            SettingsVersionRow(details: SettingsVersionDetails(info: Bundle.main.infoDictionary ?? [:])) \
            .accessibilityIdentifier("versionFooter") }
            """), "the version row does not read the bundle")
    }

    /// HP5: the home page has nine rows: 「回報問題」 is above 「隱私與授權」, the version below it.
    func testHP5FeedbackAndVersionRows() throws {
        let home = try code("iOS/App/Settings/SettingsHomePage.swift")
        XCTAssertTrue(home.contains("""
            Section { if pages.contains(.privacy) { feedbackRows } ForEach(pages, id: \\.self) { row($0) } \
            if pages.contains(.privacy) { SettingsVersionRow(
            """), "HP5-ROW")
        XCTAssertTrue(home.contains("Button(action: onFeedback) { SettingsRowLabel(title: \"回報問題\", icon: \"envelope\") }"))
        XCTAssertFalse(try text("iOS/App/Settings/SlipCorrectionPage.swift").contains("回報問題"), "one entry")
    }

    /// HP24: a tap opens the dialog, the dialog shows the build number, and 「複製」 writes it to the clipboard.
    func testHP24VersionRowShowsAndCopiesTheBuild() throws {
        let row = try code("iOS/App/Settings/SettingsVersionRow.swift")
        XCTAssertTrue(row.contains("if let build = details.build { Button { showsBuild = true } label: { label }"),
                      "a tap does not open the dialog")
        XCTAssertTrue(row.contains(".alert(\"settings.version.build\", isPresented: $showsBuild) {"), "no dialog")
        XCTAssertTrue(row.contains("""
            Button("settings.version.copy-build") { details.copyBuild { UIPasteboard.general.string = $0 } }
            """), "the copy button does not write the build number to the clipboard")
        XCTAssertTrue(row.contains("message: { Text(build) } } else { label }"), "the dialog does not show the build number")
    }

    /// HP24: the row shows the version, and the date when there is one.
    func testHP24VersionRowShowsTheVersionAndDate() throws {
        let row = try code("iOS/App/Settings/SettingsVersionRow.swift")
        XCTAssertTrue(row.contains("""
            Text(details.version) .foregroundStyle(Color.primary) \
            if let date = details.updateDate { Text("settings.version.updated \\(date)") .font(.caption)
            """), "the row does not show the version and the date")
    }

    /// HP25: the icon column grows with the text, as in the rows above it, and both languages have every string.
    func testHP25VersionRowScalesAndIsTranslated() throws {
        for file in ["SettingsVersionRow", "SettingsRows"] {
            let source = try code("iOS/App/Settings/\(file).swift")
            XCTAssertTrue(source.contains("@ScaledMetric(relativeTo: .body) private var iconWidth = 28 "), "\(file): fixed icon width")
            XCTAssertTrue(source.contains(".foregroundStyle(.settingsAccent) .frame(width: iconWidth) .accessibilityHidden(true)"),
                          "\(file): the icon does not use the scaled width")
        }
        let keys = ["title", "updated %@", "show-build", "build", "copy-build", "close"].map { "settings.version.\($0)" }
        for language in ["en", "zh-Hant"] {
            let path = "iOS/App/\(language).lproj/Localizable.strings"
            let strings = try XCTUnwrap(NSDictionary(contentsOf: Self.root.appendingPathComponent(path)) as? [String: String], path)
            for key in keys { XCTAssertFalse((strings[key] ?? "").isEmpty, "\(path): \(key)") }
        }
    }

    /// HP24: every app target built from any of the three project files records the Taiwan date of the build.
    func testHP24EveryProjectRecordsTheBuildDate() throws {
        let project = try yaml("iOS/project.yml")
        let app = try XCTUnwrap(project.components(separatedBy: "\n  VoiceApp:\n").last?
            .components(separatedBy: "\n  VoiceKeyboard:\n").first)
        XCTAssertTrue(app.contains("""
                postBuildScripts:
                  - name: Record Taiwan Build Date
                    basedOnDependencyAnalysis: false
                    inputFiles:
                      - $(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)
                    script: |
                      set -eu
                      date="$(LC_ALL=C TZ=Asia/Taipei /bin/date +%Y/%m/%d)"
                      /usr/bin/plutil -replace TaipoBuildDate -string "$date" "$SCRIPT_INPUT_FILE_0"
            """), "iOS/project.yml does not record the build date")
        for target in ["Taipo", "TaipoUITestApp"] {
            let body = try XCTUnwrap(project.components(separatedBy: "\n  \(target):\n    templates: [VoiceApp]\n").dropFirst().first, target)
            let own = body.components(separatedBy: "\n").prefix { $0.hasPrefix("    ") }
            XCTAssertFalse(own.contains { $0.contains("postBuildScripts") }, "\(target) replaces the build date script")
        }
        // The other two files get the script from the file they include, so they must include it and not replace it.
        for (path, parent) in [("scripts/ci-ios-sim/project.yml", "../../iOS/project.yml"),
                               ("scripts/taipo-core-ffi/ios-project.yml", "../ci-ios-sim/project.yml")] {
            let overlay = try yaml(path)
            XCTAssertTrue(overlay.contains("include:\n  - path: \(parent)\n    relativePaths: true\n"), "\(path) does not include \(parent)")
            XCTAssertFalse(overlay.contains("postBuildScripts"), "\(path) replaces the build date script")
            XCTAssertNil(overlay.range(of: "\\b(targetTemplates|targets|VoiceApp|Taipo|TaipoUITestApp):REPLACE", options: .regularExpression),
                         "\(path) replaces the app target")
        }
    }

    #if os(macOS)
    /// HP24: runs the script of iOS/project.yml on a property list, as Xcode does after a build.
    func testHP24BuildDateScriptWritesTheTaiwanDate() throws {
        let script = try XCTUnwrap(try text("iOS/project.yml").components(separatedBy: "- name: Record Taiwan Build Date\n").dropFirst().first?
            .components(separatedBy: "script: |\n").dropFirst().first, "no build date script")
            .components(separatedBy: "\n").prefix { $0.hasPrefix("          ") }.joined(separator: "\n")
        let plist = FileManager.default.temporaryDirectory.appendingPathComponent("build-date-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: plist) }
        try PropertyListSerialization.data(fromPropertyList: ["TaipoBuildDate": ""], format: .xml, options: 0).write(to: plist)
        func today() -> String {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(identifier: "Asia/Taipei")
            format.dateFormat = "yyyy/MM/dd"
            return format.string(from: Date())
        }
        let before = today()
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", script]
        shell.environment = ["SCRIPT_INPUT_FILE_0": plist.path, "TZ": "Pacific/Kiritimati"]
        try shell.run()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        let written = (NSDictionary(contentsOf: plist) as? [String: String])?["TaipoBuildDate"]
        XCTAssertTrue([before, today()].contains(written), "wrote \(written ?? "nothing")")
    }
    #endif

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
        "hapticTryOutStrip", "hapticTryOutReset",
        "$model.softKeyMixEnabled", "$model.keycapLegendMode", "$model.hapticsEnabled", "$model.homingHapticsEnabled",
        "$model.gripCalibrationEnabled", "$model.spatialCalibrationVariant", "$model.englishLegendStyle",
        "$model.zhuyinLayoutAlignment", "$model.s2Enabled", "$model.developerModeEnabled", "$model.key2TextEnabled",
        "$model.modelVariant", "$model.enKey2TextEnabled", "$model.key2TextBeamSize",
        "model.debugLines", "model.footprint", "TestSupportSection",
    ]

    /// Where each item is now: the identifiers, bindings or words that each file must have. Same as the table of Spec 066.
    private static let pages: [String: Set<String>] = [
        "iOS/App/Settings/VoiceNoticeSection.swift": ["voiceBackToSession", "voiceNeedsModel", "openVoicePageButton",
            "openMicSettingsButton", "voiceStatus"],
        "iOS/App/Settings/KeyboardSetupPage.swift": ["openSystemSettingsButton", "新增 Taipo 鍵盤", "開啟「允許完整取用」",
            "本地 AI 在 iPhone 上執行，不上傳"],
        "iOS/App/Settings/TryOutPage.swift": ["tryField", "清除", "字數：", "全部範例"],
        "iOS/App/Settings/LookAndFeelPage.swift": ["keycapLegendModePicker", "$model.keycapLegendMode",
            "$model.hapticsEnabled", "homingHapticsToggle", "$model.homingHapticsEnabled",
            "keyHapticPresetPicker", "keyHapticPreviewRegular", "keyHapticPreviewHoming"],
        "iOS/App/Settings/SlipCorrectionPage.swift": ["tryoutSoftKeyMixToggle", "$model.softKeyMixEnabled",
            "gripCalibrationToggle", "$model.gripCalibrationEnabled", "spatialCalibrationVariantPicker",
            "$model.spatialCalibrationVariant", "openTouchProfilingSandboxButton", "resetGripCalibrationButton"],
        "iOS/App/Settings/VoiceInputPage.swift": ["qwen3DownloadButton", "qwen3CancelDownloadButton",
            "qwen3ModelReadyLabel", "qwen3DeleteButton", "s2Toggle", "$model.s2Enabled"],
        "iOS/App/Settings/TrialFeaturesPage.swift": ["trial-"],
        "iOS/App/Settings/PrivacyPage.swift": ["privacyPolicyLink", "thirdPartyNoticesButton", "thirdPartyNoticesContent",
            "App 原始碼採用 Apache-2.0", "clearDeviceRecordsButton"],
        "iOS/App/Settings/SettingsHomePage.swift": ["feedbackButton", "feedbackOutcome", "versionFooter",
            "developerModeToggle", "$model.developerModeEnabled"],
        "iOS/App/Settings/FeedbackPage.swift": ["feedbackCopyLetter", "feedbackCopyAddress", "feedbackOpenMailApp",
            "feedbackLetterBody", "feedbackClose", "feedbackVoiceNotice", "feedbackVoiceClose"],
        "iOS/App/Settings/DeveloperPage.swift": ["englishLegendStylePicker", "$model.englishLegendStyle",
            "zhuyinLayoutAlignmentPicker", "$model.zhuyinLayoutAlignment", "key2TextToggle", "$model.key2TextEnabled",
            "enKey2TextToggle", "$model.enKey2TextEnabled", "$model.key2TextBeamSize", "modelVariantPicker",
            "$model.modelVariant", "keyboardUsageToggle", "$model.keyboardUsageShown", "TestSupportSection"],
        "iOS/App/SpacebarFeelSection.swift": ["glideSpeedModePicker", "glideHapticStylePicker", "glideHapticNote",
            "glideHapticCooldownToggle", "hapticTryOutStrip", "hapticTryOutReset"],
        "iOS/App/Settings/EngineStatusPage.swift": ["activeModelVariantLabel", "softKeyMixStatus", "內建模型", "鍵盤引擎狀態",
            "softKeyCountLabel", "最近推論延遲", "鍵盤記憶體", "model.debugLines", "model.footprint"],
        "iOS/App/Settings/CalibrationStatsPage.swift": ["spatialTelemetryRow-"],
        "iOS/App/Settings/MemoryFlightRecorderPage.swift": ["flightRecorderPeakLabel", "flightRecorderPidChangesLabel",
            "flightRecorderPreviousEndLabel", "copyFlightRecorderReportButton", "reloadFlightRecorderButton",
            "clearFlightRecorderButton"],
    ]

    /// HP1: every old item has a page, and the file of that page really has it.
    func testHP1EverySettingHasAPage() throws {
        for (file, names) in Self.pages {
            let source = (try? text(file)) ?? ""
            for name in names { XCTAssertTrue(source.contains(name), "\(file) has no \(name)") }
        }
        XCTAssertEqual(Set(Self.before).subtracting(Self.pages.values.joined()), [], "not in the table")
        try checkSpecTable()
    }

    /// The table of Spec 066 says the same. docs/ is private (Spec 019 G54): the public repository skips only this part
    /// and says so. scripts/ci-ios-sim.sh passes TAIPO_REPOSITORY; without `public` there, a missing spec fails.
    private func checkSpecTable() throws {
        let path = "docs/specs/066-ios-settings-categories/spec.md"
        let isPublic = ProcessInfo.processInfo.environment["TAIPO_REPOSITORY"] == "public"
        func has(_ file: String) -> Bool { (try? text(file)) != nil }
        if !has(path), isPublic, has("Package.swift"), has("Sources/taipo-dev/main.swift"), !has(".public-exclude"),
           !FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("private").path) {
            print("HP1: comparison with the table of Spec 066 skipped: \(path) is not in the public repository")
            return
        }
        let spec = try text(path)
        var table: [String: Set<String>] = [:]
        for line in spec.components(separatedBy: "\n") where line.hasPrefix("| ") && line.hasSuffix(".swift` |") {
            let cells = line.components(separatedBy: " | ")
            XCTAssertEqual(cells.count, 5, line)
            guard cells.count == 5 else { continue }
            let file = cells[4].replacingOccurrences(of: "`", with: "").replacingOccurrences(of: " |", with: "")
            table[file, default: []].formUnion(Self.codeSpans(cells[1]))
        }
        XCTAssertEqual(table, Self.pages, "Spec 066 and this test name different items")
    }

    func testHP1KeyHapticControlsAreOnTheLookPageOnly() throws {
        let files = try settingsFiles()
        for identifier in ["keyHapticPresetPicker", "keyHapticPreviewRegular", "keyHapticPreviewHoming"] {
            XCTAssertEqual(files.filter { $0.value.contains(identifier) }.map(\.key), ["LookAndFeelPage.swift"])
        }
        XCTAssertFalse(files.values.contains { $0.contains("keyHapticTrialTiming") || $0.contains("放手才震") })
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
                         ("iOS/App/Settings/PrivacyPage.swift", "清除檢查與語音紀錄？", "model.clearDeviceRecords()"),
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

    /// HP26: the note under the developer switch says what is recorded, what stops and what stays.
    func testHP26DeveloperSwitchNote() throws {
        let home = try text("iOS/App/Settings/SettingsHomePage.swift")
        XCTAssertFalse(home.contains("只會隱藏選項"))
        for words in ["記憶體用量", "操作次數", "時間", "檢查結果", "不含打的字", "關閉後停止記錄", "部分實驗功能也會停用", "設定和舊紀錄會保留"] {
            XCTAssertTrue(home.contains(words), words)
        }
    }

    /// HP22: Full Access is for the voice input and the touch test; no page says that only one of them needs it.
    func testHP22FullAccessNote() throws {
        XCTAssertTrue(try text("iOS/App/Settings/KeyboardSetupPage.swift").contains("caption: \"語音輸入和觸控落點測試需要，一般打字不用\""))
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 15)
        for url in files {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("只有語音"), url.lastPathComponent)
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

    /// HP19, HP20: the two secondary buttons of the voice screen share one style and differ by icon; the
    /// swipe hint takes no taps; 「完成」 and 「取消」 are not part of what scrolls.
    func testHP19VoiceScreenButtons() throws {
        let source = try text("iOS/App/VoiceSessionView.swift")
        for (id, icon) in [("endSession", "mic.slash"), ("voiceShowSettings", "gearshape")] {
            let button = ".buttonStyle(VoiceCapsuleButtonStyle(icon: \"\(icon)\", outlineInIncreasedContrast: true))\n"
            let after = try XCTUnwrap(source.components(separatedBy: button).dropFirst().first, "\(id) has another style")
            XCTAssertTrue(after.trimmingCharacters(in: .whitespaces).hasPrefix(".accessibilityIdentifier(\"\(id)\")"), id)
        }
        let hint = try XCTUnwrap(source.components(separatedBy: "struct SwipeBackHint").last)
        XCTAssertTrue(hint.contains(".allowsHitTesting(false)"), "the hand takes taps")
        XCTAssertFalse(hint.contains("settingsAccent"), "the hand has the colour of a button")
        let scrolls = try XCTUnwrap(source.components(separatedBy: "ScrollView {").last?.components(separatedBy: ".scrollBounceBehavior").first)
        XCTAssertTrue(scrolls.contains("actions"))
        XCTAssertFalse(scrolls.contains("VoiceRecordingControls"), "「完成」 can scroll away")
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

    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Swift source without comments, with every run of white space as one space: a commented-out line does not count.
    private func code(_ path: String) throws -> String {
        try text(path)
            .replacingOccurrences(of: "(?s)/\\*.*?\\*/", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "//[^\n]*", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// YAML without its comment lines.
    private func yaml(_ path: String) throws -> String {
        try text(path).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }.joined(separator: "\n")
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
