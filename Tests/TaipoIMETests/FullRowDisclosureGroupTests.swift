#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TaipoSettingsApp

@MainActor
@Suite("Mac Settings FullRowDisclosureGroup contract and behavior")
struct FullRowDisclosureGroupTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static var settingsDir: URL {
        if let override = ProcessInfo.processInfo.environment["TAIPO_TEST_SETTINGS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return repoRoot.appendingPathComponent("Sources/TaipoSettingsApp")
    }

    /// Strips Swift line and block comments so static contract checks inspect executable code only.
    private static func stripComments(_ source: String) -> String {
        var result = ""
        result.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var inString = false
        var blockDepth = 0
        while i < chars.count {
            if blockDepth > 0 {
                if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                    blockDepth += 1
                    i += 2
                } else if i + 1 < chars.count && chars[i] == "*" && chars[i + 1] == "/" {
                    blockDepth -= 1
                    i += 2
                } else {
                    if chars[i] == "\n" { result.append("\n") }
                    i += 1
                }
                continue
            }
            if inString {
                result.append(chars[i])
                if chars[i] == "\\" && i + 1 < chars.count {
                    i += 1
                    result.append(chars[i])
                } else if chars[i] == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if chars[i] == "\"" {
                inString = true
                result.append(chars[i])
                i += 1
                continue
            }
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                blockDepth = 1
                i += 2
                continue
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    private static func findBareDisclosureGroups(in code: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])DisclosureGroup\s*\("#) else {
            return []
        }
        return code.components(separatedBy: .newlines).enumerated().compactMap { index, line in
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard regex.firstMatch(in: line, range: range) != nil else { return nil }
            return "L\(index + 1): \(line.trimmingCharacters(in: .whitespaces))"
        }
    }

    private static func validateComponentSource(_ source: String) -> [String] {
        let code = stripComments(source)
        var violations: [String] = []
        if !findBareDisclosureGroups(in: code).isEmpty {
            violations.append("component must not wrap native DisclosureGroup")
        }
        let requiredFragments = [
            "Button(action:",
            ".buttonStyle(.plain)",
            ".frame(maxWidth: .infinity,",
            ".contentShape(Rectangle())",
            "Spacer(",
            #"Image(systemName: "chevron.right")"#,
            ".rotationEffect(",
            "SettingsColors.supportingText",
            ".accessibilityHidden(true)",
            ".accessibilityLabel(",
            ".accessibilityValue(",
            ".accessibilityHint(",
            ".accessibilityAddTraits(.isButton)",
        ]
        for fragment in requiredFragments where !code.contains(fragment) {
            violations.append("missing required fragment: \(fragment)")
        }
        if code.contains("onTapGesture") {
            violations.append("must not use onTapGesture; use Button for accessibility and keyboard support")
        }
        // Source contract only: off-screen windows receive no mouse events, so no behaviour test can see these.
        for blocker in [".allowsHitTesting(", ".disabled("] where code.contains(blocker) {
            violations.append("must not block mouse hits: \(blocker)")
        }
        return violations
    }

    @Test("MS16: Settings app replaces all bare native DisclosureGroup usages with FullRowDisclosureGroup")
    func noBareDisclosureGroupInSettingsApp() throws {
        let swiftFiles = try FileManager.default
            .contentsOfDirectory(at: Self.settingsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(swiftFiles.count >= 5)

        var bareUsages: [String] = []
        for file in swiftFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let code = Self.stripComments(source)
            for hit in Self.findBareDisclosureGroups(in: code) {
                bareUsages.append("\(file.lastPathComponent): \(hit)")
            }
        }
        #expect(bareUsages.isEmpty, "Found bare native DisclosureGroup usages: \(bareUsages.joined(separator: "; "))")

        let appCode = Self.stripComments(
            try String(contentsOf: Self.settingsDir.appendingPathComponent("TaipoSettingsApp.swift"), encoding: .utf8)
        )
        #expect(appCode.contains(#"FullRowDisclosureGroup("Vim 鍵位")"#))
        #expect(appCode.contains(#"FullRowDisclosureGroup("不再學習清單（\(snapshot.tombstones.count) 筆）")"#))
        #expect(appCode.contains(#"FullRowDisclosureGroup("清除與重置…", isExpanded: $showingResetActions)"#))

        let installCode = Self.stripComments(
            try String(contentsOf: Self.settingsDir.appendingPathComponent("InstallSection.swift"), encoding: .utf8)
        )
        #expect(installCode.contains(#"FullRowDisclosureGroup("安裝詳情", isExpanded: $details)"#))
    }

    @Test("FullRowDisclosureGroup implementation enforces full-row hit target, system styling, and VoiceOver contract")
    func componentImplementationContract() throws {
        let source = try String(
            contentsOf: Self.settingsDir.appendingPathComponent("FullRowDisclosureGroup.swift"),
            encoding: .utf8
        )
        let violations = Self.validateComponentSource(source)
        #expect(violations.isEmpty, "Component contract violations: \(violations.joined(separator: "; "))")

        // Positive controls: mutations must be caught by the validators.
        let bareMutation = #"DisclosureGroup("安裝詳情", isExpanded: $details) { installationStatus }"#
        #expect(!Self.findBareDisclosureGroups(in: bareMutation).isEmpty)

        let missingHitArea = source.replacingOccurrences(of: ".contentShape(Rectangle())", with: "")
        #expect(!Self.validateComponentSource(missingHitArea).isEmpty)

        let blockedHits = source.replacingOccurrences(of: ".buttonStyle(.plain)", with: ".buttonStyle(.plain).allowsHitTesting(false)")
        #expect(!Self.validateComponentSource(blockedHits).isEmpty)
    }

    @Test("FullRowDisclosureRow toggles and stays synchronized with external Binding<Bool>")
    func externalBindingSynchronization() {
        var externalExpanded = false
        let binding = Binding(
            get: { externalExpanded },
            set: { externalExpanded = $0 }
        )

        let row = FullRowDisclosureRow(title: "清除與重置…", isExpanded: binding) {
            Text("內容")
        }
        #expect(!row.isExpanded)
        #expect(!externalExpanded)

        row.toggle()
        #expect(row.isExpanded)
        #expect(externalExpanded)

        row.toggle()
        #expect(!row.isExpanded)
        #expect(!externalExpanded)

        // External state updates are immediately observed by the row and reversible via toggle.
        externalExpanded = true
        #expect(row.isExpanded)
        row.toggle()
        #expect(!externalExpanded)
        #expect(!row.isExpanded)
    }

    @Test("Accessibility state values, hints, and chevron rotation match expanded/collapsed states")
    func accessibilityAndChevronPresentation() {
        #expect(FullRowDisclosureRow<EmptyView>.accessibilityValue(isExpanded: false) == "已收合")
        #expect(FullRowDisclosureRow<EmptyView>.accessibilityValue(isExpanded: true) == "已展開")
        #expect(FullRowDisclosureRow<EmptyView>.accessibilityHint(isExpanded: false) == "按下以展開")
        #expect(FullRowDisclosureRow<EmptyView>.accessibilityHint(isExpanded: true) == "按下以收合")
        #expect(FullRowDisclosureRow<EmptyView>.chevronRotationDegrees(isExpanded: false) == 0)
        #expect(FullRowDisclosureRow<EmptyView>.chevronRotationDegrees(isExpanded: true) == 90)
    }

    /// SwiftUI accessibility nodes answer the NSAccessibility selectors without conforming to
    /// `NSAccessibilityProtocol`, so a protocol cast misses them.
    private struct AccessibilityNode {
        let object: NSObject

        private func read(_ key: String) -> Any? {
            object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
        }
        var role: String? { read("accessibilityRole") as? String }
        var label: String? { read("accessibilityLabel") as? String }
        var title: String? { read("accessibilityTitle") as? String }
        var value: String? { read("accessibilityValue") as? String }
        var frame: NSRect { read("accessibilityFrame") as? NSRect ?? .zero }
        var children: [AccessibilityNode] {
            (read("accessibilityChildren") as? [Any] ?? []).compactMap { ($0 as? NSObject).map(AccessibilityNode.init) }
        }
        func press() { _ = object.perform(NSSelectorFromString("accessibilityPerformPress")) }

        func first(depth: Int = 0, where matches: (AccessibilityNode) -> Bool) -> AccessibilityNode? {
            if matches(self) { return self }
            guard depth < 40 else { return nil }
            for child in children {
                if let match = child.first(depth: depth + 1, where: matches) { return match }
            }
            return nil
        }
    }

    /// SwiftUI builds its accessibility tree only while an assistive client is present.
    private static func enableAccessibilityTree() {
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString
        )
    }

    private static func pumpMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private static func makeOffscreenWindow<V: View>(for view: V) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 480, height: 240)
        let host = NSHostingView(rootView: view)
        host.frame = rect
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        pumpMainRunLoop()
        return (window, host)
    }

    private static func disclosureButton(in host: NSView, titled title: String) -> AccessibilityNode? {
        AccessibilityNode(object: host).first {
            $0.role == NSAccessibility.Role.button.rawValue && ($0.label == title || $0.title == title)
        }
    }

    @MainActor
    private final class BoundExpansionHolder: ObservableObject {
        @Published var isExpanded = false
    }

    private struct BoundDisclosureHostView: View {
        @ObservedObject var holder: BoundExpansionHolder

        var body: some View {
            Form {
                Section {
                    FullRowDisclosureGroup("清除與重置…", isExpanded: $holder.isExpanded) {
                        Text("清除動作")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 240)
        }
    }

    @Test("MS16: Hosted FullRowDisclosureGroup renders a full-width accessible button and toggles both owned state and external binding")
    func hostedFullRowInteractionAndWidth() throws {
        Self.enableAccessibilityTree()
        // 1. Owned internal state (default collapsed, like "Vim 鍵位" and "不再學習清單").
        let (ownedWindow, ownedHost) = Self.makeOffscreenWindow(
            for: Form {
                Section {
                    FullRowDisclosureGroup("Vim 鍵位") {
                        Text("內部設定內容")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 240)
        )
        defer { ownedWindow.contentView = nil }

        let ownedButton = try #require(
            Self.disclosureButton(in: ownedHost, titled: "Vim 鍵位"),
            "expected an AXButton labeled 'Vim 鍵位'"
        )
        #expect(ownedButton.value == "已收合")
        let ownedFrame = ownedButton.frame
        #expect(ownedFrame.width > 300, "disclosure header button should span the full form row width, got \(ownedFrame.width)")

        ownedButton.press()
        ownedHost.layoutSubtreeIfNeeded()
        Self.pumpMainRunLoop()
        let ownedExpanded = try #require(Self.disclosureButton(in: ownedHost, titled: "Vim 鍵位"))
        #expect(ownedExpanded.value == "已展開")

        ownedExpanded.press()
        ownedHost.layoutSubtreeIfNeeded()
        Self.pumpMainRunLoop()
        let ownedCollapsed = try #require(Self.disclosureButton(in: ownedHost, titled: "Vim 鍵位"))
        #expect(ownedCollapsed.value == "已收合")

        // 2. External Binding<Bool> (like "清除與重置…" and "安裝詳情").
        let holder = BoundExpansionHolder()
        let (boundWindow, boundHost) = Self.makeOffscreenWindow(
            for: BoundDisclosureHostView(holder: holder)
        )
        defer { boundWindow.contentView = nil }

        let boundButton = try #require(
            Self.disclosureButton(in: boundHost, titled: "清除與重置…"),
            "expected an AXButton labeled '清除與重置…'"
        )
        #expect(!holder.isExpanded)
        #expect(boundButton.value == "已收合")
        let boundFrame = boundButton.frame
        #expect(boundFrame.width > 300, "bound disclosure header button should span the full form row width, got \(boundFrame.width)")

        boundButton.press()
        boundHost.layoutSubtreeIfNeeded()
        Self.pumpMainRunLoop()
        #expect(holder.isExpanded)
        let boundExpanded = try #require(Self.disclosureButton(in: boundHost, titled: "清除與重置…"))
        #expect(boundExpanded.value == "已展開")

        boundExpanded.press()
        boundHost.layoutSubtreeIfNeeded()
        Self.pumpMainRunLoop()
        #expect(!holder.isExpanded)
        let boundCollapsed = try #require(Self.disclosureButton(in: boundHost, titled: "清除與重置…"))
        #expect(boundCollapsed.value == "已收合")

        // External mutation to the binding propagates into the hosted row.
        holder.isExpanded = true
        boundHost.layoutSubtreeIfNeeded()
        Self.pumpMainRunLoop()
        let externallyExpanded = try #require(Self.disclosureButton(in: boundHost, titled: "清除與重置…"))
        #expect(externallyExpanded.value == "已展開")
    }

    private enum DisclosureKind { case native, fullRow }

    /// Same shape as the reset group: one row above, then a disclosure with two buttons.
    private struct ResetGroupView: View {
        let kind: DisclosureKind
        @ObservedObject var holder: BoundExpansionHolder

        @ViewBuilder private var actions: some View {
            Button("清除自動記住的詞…", role: .destructive) {}.disabled(true)
            Button("全部重置…", role: .destructive) {}
        }

        var body: some View {
            Form {
                Section {
                    LabeledContent("目前紀錄", value: "12 筆")
                    switch kind {
                    case .native: DisclosureGroup("清除與重置…", isExpanded: $holder.isExpanded) { actions }
                    case .fullRow: FullRowDisclosureGroup("清除與重置…", isExpanded: $holder.isExpanded) { actions }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 480, height: 240)
        }
    }

    /// The section's group box. The hosting view is an AXGroup too, so the search must skip the root.
    private static func group(in host: NSView) -> AccessibilityNode? {
        AccessibilityNode(object: host).first {
            $0.object !== host && $0.role == NSAccessibility.Role.group.rawValue && $0.frame.width > 300
        }
    }

    private static func text(_ text: String, in host: NSView) -> AccessibilityNode? {
        AccessibilityNode(object: host).first {
            $0.role == NSAccessibility.Role.staticText.rawValue && ($0.value == text || $0.label == text)
        }
    }

    private static func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        pumpMainRunLoop()
        host.layoutSubtreeIfNeeded()
    }

    @Test("MS16: the collapsed button fills its whole row up to the group edges and stays off the row above")
    func collapsedButtonFillsRow() throws {
        Self.enableAccessibilityTree()
        let holder = BoundExpansionHolder()
        let (window, host) = Self.makeOffscreenWindow(for: BoundDisclosureHostView(holder: holder))
        defer { window.contentView = nil }
        let group = try #require(Self.group(in: host)).frame
        let button = try #require(Self.disclosureButton(in: host, titled: "清除與重置…")).frame
        #expect(abs(button.minX - group.minX) <= 1 && abs(button.maxX - group.maxX) <= 1, "\(button) vs group \(group)")
        #expect(abs(button.minY - group.minY) <= 1 && abs(button.maxY - group.maxY) <= 1, "\(button) vs group \(group)")
        #expect(abs(group.height - 42) <= 1, "the row height must not change, got \(group.height)")

        let (window2, host2) = Self.makeOffscreenWindow(for: ResetGroupView(kind: .fullRow, holder: BoundExpansionHolder()))
        defer { window2.contentView = nil }
        let group2 = try #require(Self.group(in: host2)).frame
        let button2 = try #require(Self.disclosureButton(in: host2, titled: "清除與重置…")).frame
        let above = try #require(Self.text("目前紀錄", in: host2)).frame
        #expect(abs(button2.minX - group2.minX) <= 1 && abs(button2.maxX - group2.maxX) <= 1)
        #expect(abs(button2.minY - group2.minY) <= 1, "screen coordinates: minY is the bottom edge of the group")
        #expect(abs(button2.height - group.height) <= 1)
        #expect(above.minY - button2.maxY >= 9, "the button must not cover the row above")
    }

    @Test("MS16: expanded content is visible and laid out like the native DisclosureGroup")
    func expandedLayoutMatchesNative() throws {
        Self.enableAccessibilityTree()
        func layout(_ kind: DisclosureKind) throws -> (height: CGFloat, clear: NSRect, reset: NSRect) {
            let holder = BoundExpansionHolder()
            let (window, host) = Self.makeOffscreenWindow(for: ResetGroupView(kind: kind, holder: holder))
            defer { window.contentView = nil }
            #expect(Self.disclosureButton(in: host, titled: "全部重置…") == nil, "content must be absent while collapsed")
            holder.isExpanded = true
            Self.settle(host)
            return (try #require(Self.group(in: host)).frame.height,
                    try #require(Self.disclosureButton(in: host, titled: "清除自動記住的詞…"), "content must be visible").frame,
                    try #require(Self.disclosureButton(in: host, titled: "全部重置…"), "content must be visible").frame)
        }
        let native = try layout(.native)
        let fullRow = try layout(.fullRow)
        #expect(abs(fullRow.height - native.height) <= 3, "expanded height \(fullRow.height) vs native \(native.height)")
        #expect(abs(fullRow.clear.minX - native.clear.minX) <= 1)
        #expect(abs(fullRow.reset.minX - native.reset.minX) <= 1)
        #expect(abs((fullRow.clear.minY - fullRow.reset.minY) - (native.clear.minY - native.reset.minY)) <= 1)
    }
}
#endif
