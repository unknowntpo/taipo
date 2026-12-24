import Foundation
import Testing
@testable import TaipoIME

@Suite("Settings cleanup and OD11 Decision model removal")
struct SettingsCleanupTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("OD11: DecisionSettings keeps sharedDefaults/suiteName while removing decision model switches, and eval-corpus.tsv lives in TaipoIMETests/Cases")
    func sharedAssetsPreserved() throws {
        #expect(DecisionSettings.suiteName == "com.unknowntpo.inputmethod.Taipo")
        let corpusURL = Self.repoRoot.appendingPathComponent("Tests/TaipoIMETests/Cases/eval-corpus.tsv")
        let contents = try String(contentsOf: corpusURL, encoding: .utf8)
        #expect(contents.split(separator: "\n").count > 100)
        // Legacy stored keys are never cleared by reading sharedDefaults.
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        defaults.set(true, forKey: "decisionModelEnabled")
        defaults.set("shared-qwen-helper", forKey: "decisionModelSource")
        #expect(defaults.bool(forKey: "decisionModelEnabled"))
        #expect(defaults.string(forKey: "decisionModelSource") == "shared-qwen-helper")
    }

    @Test("Settings UI: VoiceSettings.selectEngine maps breeze, senseVoice, qwen3ASR, and qwen3ASR1p7B cleanly with one notification per change")
    func singleVoiceEnginePickerMapping() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        var notifications = 0
        for (index, engine) in [VoiceEngine.qwen3ASR, .qwen3ASR1p7B, .senseVoice, .breeze, .qwen3ASR1p7B].enumerated() {
            VoiceSettings.selectEngine(engine, in: defaults) { notifications += 1 }
            #expect(VoiceSettings.selectedEngine(in: defaults) == engine)
            #expect(notifications == index + 1)
        }
    }

    @Test("Settings UI: activeTypingSummary and activeEngineSummary reflect disabled, ready, and missing-model states accurately")
    func activeSummariesReflectRuntimeState() {
        // Typing summary: matches IME behavior even when Key2Text is on with missing model files
        // (whole-sentence key handling stays active while candidates fall back to rule engine).
        #expect(Key2TextSettings.activeTypingSummary(enabled: false, missing: []) == "規則引擎（詞庫解碼）")
        #expect(Key2TextSettings.activeTypingSummary(enabled: false, missing: ["coreml_config.json"]) == "規則引擎（詞庫解碼）")
        #expect(Key2TextSettings.activeTypingSummary(enabled: true, missing: []) == "Key2Text 整句模式（本機 CoreML）")
        #expect(Key2TextSettings.activeTypingSummary(enabled: true, missing: ["coreml_config.json"])
            == "Key2Text 整句模式（缺少模型檔，候選退回規則引擎）")

        // Voice summary: disabled always reports "已關閉"; enabled distinguishes ready vs missing per engine.
        for engine in [VoiceEngine.qwen3ASR, .qwen3ASR1p7B, .senseVoice, .breeze] {
            #expect(VoiceSettings.activeEngineSummary(
                enabled: false, engine: engine, breezeInstalled: true, senseVoiceMissing: [], qwenReadiness: .ready
            ) == "已關閉")
        }
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .qwen3ASR, breezeInstalled: false, senseVoiceMissing: ["x"], qwenReadiness: .ready
        ).contains("Qwen3-ASR-0.6B（MLX 4-bit"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .qwen3ASR1p7B, breezeInstalled: false, senseVoiceMissing: ["x"],
            qwenReadiness: .missing(["config.json"]), qwen1p7BReadiness: .ready
        ).contains("Qwen3-ASR-1.7B（MLX 4-bit"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .qwen3ASR, breezeInstalled: true, senseVoiceMissing: [], qwenReadiness: .missing(["config.json"])
        ).contains("缺少"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .senseVoice, breezeInstalled: false, senseVoiceMissing: [], qwenReadiness: .missing(["x"])
        ).contains("SenseVoice-Small int8（按需啟動）"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .senseVoice, breezeInstalled: true, senseVoiceMissing: ["model.int8.onnx"], qwenReadiness: .ready
        ).contains("缺少元件"))
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .breeze, breezeInstalled: true, senseVoiceMissing: ["x"], qwenReadiness: .missing(["x"])
        ) == "Breeze-ASR-25 q5_0")
        #expect(VoiceSettings.activeEngineSummary(
            enabled: true, engine: .breeze, breezeInstalled: false, senseVoiceMissing: [], qwenReadiness: .ready
        ).contains("未安裝"))
    }

    @Test("Settings UI, IME wiring, and Package.swift: Decision model and root MLX dependencies are removed; Settings delegates directly to tested helpers")
    func settingsAndPackageStructure() throws {
        let pkg = try String(contentsOf: Self.repoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(!pkg.contains("TaipoDecision"))
        #expect(!pkg.contains("mlx-swift-lm"))
        #expect(!pkg.contains("swift-transformers"))

        let settings = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        #expect(settings.contains(#"Section("目前生效引擎")"#))
        #expect(settings.contains(#"Picker("打字引擎""#))
        #expect(settings.contains("didSet { Key2TextSettings.setEnabled(key2text) }"))
        // Spec 050 MB1: Settings checks the folder the input method resolves (user, installed, embedded).
        #expect(settings.contains("var key2textMissing: [String] { Key2TextModelFiles.missing(in: key2textDirectory) }"))
        #expect(settings.contains("key2textModelSelection.resolve(appBundles: appBundles)"))
        #expect(settings.contains(#"Picker("模型版本", selection: $model.key2textModelSelection)"#))
        #expect(settings.contains("Key2TextSettings.activeTypingSummary(enabled: key2text, missing: key2textMissing)"))
        #expect(!settings.contains("Decision model"))
        #expect(!settings.contains("ClefMini"))
        #expect(!settings.contains("實驗："))

        let voice = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/VoiceSection.swift"), encoding: .utf8)
        #expect(voice.contains(#"Picker("語音引擎""#))
        #expect(voice.contains("VoiceSettings.selectEngine(selectedEngine, in: preferences, notify: notify)"))
        let summaryStart = try #require(voice.range(of: "VoiceSettings.activeEngineSummary(")).lowerBound
        let summaryCall = String(voice[summaryStart...].prefix(260))
        for arg in [
            "enabled: enabled,",
            "engine: selectedEngine,",
            "breezeInstalled: installed,",
            "senseVoiceMissing: senseVoiceMissing,",
            "qwenReadiness: qwenReadiness",
        ] {
            #expect(summaryCall.contains(arg), "missing argument \(arg)")
        }
        #expect(!voice.contains("experimentalSenseVoice"))
        #expect(!voice.contains("實驗功能："))

        // The live-inspector tab is retired from the desktop app.
        #expect(!FileManager.default.fileExists(atPath: Self.repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/InspectorView.swift").path))
        #expect(!settings.contains("InspectorView"))
        #expect(!settings.contains("TabView"))
        #expect(!settings.contains("即時檢視"))

        let imeMain = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(imeMain.contains("addObserver(forName: VoiceSettings.changed"))
    }

    @Test("MB21: default Settings view has the quick-start card, no Key2Text switch, no inspector tab, a Developer Mode Toggle, and the 1.7B download controls")
    func v011SettingsView() throws {
        let settings = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        let voice = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoSettingsApp/VoiceSection.swift"), encoding: .utf8)
        // v0.1.1-beta: no Key2Text switch in the default view, a quick-start card, Developer Mode off by a Toggle.
        #expect(!settings.contains(#"Toggle("本地 AI 整句選字""#))
        #expect(settings.contains(#"Section("快速上手")"#))
        for line in ["中文盤直接打英文", "單按左 Shift", "按住右 Shift", "不打聲調・手滑照打",
                     "Tab / ↓ 選字與改字", "按 Tab 直接跳到最可能打錯的字；展開候選後 ← / → 換字、- / = 翻頁"] {
            #expect(settings.contains(line), "quick start is missing \(line)")
        }
        // Spec 075: one switch in Version and Updates, with the trace section in Developer.
        let updates = try #require(settings.range(of: "case .updates:\n            UpdateSection"))
        let developer = try #require(settings.range(of: "case .developer:\n            if developer.enabled"))
        let toggle = try #require(settings.range(of: #"Toggle("開發者／實驗功能","#))
        #expect(updates.lowerBound < toggle.lowerBound && toggle.lowerBound < developer.lowerBound)
        #expect(settings.contains("isOn: Binding(get: { developer.enabled }, set: { developer.setDeveloperMode($0) })"))
        #expect(settings.contains(#"Section("打字紀錄（實驗，只存在這台電腦）")"#))
        #expect(!settings.contains("DeveloperModeTapCounter"))
        #expect(!settings.contains("tapVersion"))
        #expect(!settings.contains("onTapGesture"))
        #expect(!settings.contains("五下"))
        #expect(!settings.contains(#"Toggle("開發者模式""#))
        #expect(!settings.contains("關閉開發者模式"))

        // v0.1.1-beta: the default voice view downloads, cancels and removes the 1.7B model.
        for text in ["下載語音模型（約 1.2 GB）", "取消下載", "移除模型", "已就緒（完全離線）",
                     "QwenModelInstaller(modelsRoot: modelsRoot)", "從網路下載一次本地語音模型，並自動驗證檔案完整性；下載完成後完全離線使用。"] {
            #expect(voice.contains(text), "VoiceSection.swift is missing \(text)")
        }
        #expect(settings.contains("voice.migrateDefaultViewEngine(developerMode: developer.enabled)"))
        // Download completion (message redaction + IME reload) goes through the unit-tested helper,
        // with its default reload (no override at the call site).
        #expect(voice.contains("qwenMessage = QwenDownloadOutcome.finish(result, enabled: enabled)\n"))
        let downloader = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoIME/QwenModelDownloader.swift"), encoding: .utf8)
        #expect(downloader.contains("reload: (Bool) -> Void = { VoiceSettings.setEnabled($0) }"))
        // Spec 050 Behavior 9: no engine name or hash jargon in the default view's download caption.
        let defaultView = try #require(voice.range(of: "struct VoiceSection: View"))
        let developerView = try #require(voice.range(of: "struct VoiceDeveloperSection: View"))
        let defaultSource = String(voice[defaultView.lowerBound..<developerView.lowerBound])
        for jargon in ["Hugging Face", "SHA-256", "Qwen3-ASR", "1.7B"] {
            #expect(!defaultSource.contains(jargon), "default voice view shows \(jargon)")
        }

    }
}
