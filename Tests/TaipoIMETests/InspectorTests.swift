import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

@Test("V10: the IME removes the old inspector preference at startup and has no broadcast path")
func retiredInspectorDoesNotBroadcast() throws {
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    defaults.set(true, forKey: "inspectorEnabled")
    defaults.set(true, forKey: TypingTraceSettings.enabledKey)
    #expect(defaults.bool(forKey: "inspectorEnabled"))

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let ime = try String(contentsOf: root.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    let startup = try #require(ime.range(of: "\nDecisionSettings.removeRetiredInspectorPreference()\n"))
    let server = try #require(ime.range(of: "\nlet server = IMKServer"))
    #expect(startup.lowerBound < server.lowerBound)
    #expect(!ime.contains("InspectorFeed"))
    #expect(!ime.contains("Self.inspect("))
    #expect(!ime.contains("com.unknowntpo.inputmethod.Taipo.inspector"))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/TaipoIME/Inspector.swift").path))

    DecisionSettings.removeRetiredInspectorPreference(in: defaults)
    #expect(defaults.object(forKey: "inspectorEnabled") == nil)
    #expect(defaults.bool(forKey: TypingTraceSettings.enabledKey))
}

@Test("V5: every Dachen key has its Zhuyin label for the keycap view")
func dachenLabels() {
    #expect(Layout.zhuyinSymbol(for: "j") == "ㄨ")
    #expect(Layout.zhuyinSymbol(for: "3") == "ˇ")
    #expect(Layout.zhuyinSymbol(for: " ") == "ˉ")
    #expect(Layout.zhuyinSymbol(for: "!") == nil)
    #expect("1qaz2wsxedcrfv5tgbyhnujm8ik,9ol.0p;/-6347 ".allSatisfy { Layout.zhuyinSymbol(for: $0) != nil })
}
