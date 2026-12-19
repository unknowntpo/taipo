import Foundation
import SwiftUI
import TaipoIOSShared
import TaipoVoiceIPC
import XCTest

/// Spec 061 + ADR 007 guard rails: contrast is computed (never claimed), helper hit areas meet
/// WCAG 2.5.8 (≥ 24 pt), and the main app's copy stays clean.
@MainActor
final class IOSUIUXGuardTests: XCTestCase {
    private typealias RGB = WCAGContrast.RGB

    private func ratio(_ fg: UInt32, on bg: UInt32) -> Double { WCAGContrast.ratio(fg, bg) }

    /// Text on a tint (`alpha`) drawn over an opaque surface.
    private func ratio(_ fg: UInt32, onTint tint: UInt32, alpha: Double, over surface: UInt32) -> Double {
        WCAGContrast.ratio(RGB(hex: fg), WCAGContrast.composite(RGB(hex: tint), alpha: alpha, over: RGB(hex: surface)))
    }

    // MARK: Contrast

    /// PK4 / ADR 007 keyboard rule 1: hint text (`secondaryText`) ≥ 4.5:1 on the rail and on the grid.
    func testPK4SecondaryTextContrast() {
        let pairs: [(String, UInt32, UInt32)] = [
            ("dark rail", 0xA7B0BE, 0x1E2128), ("dark grid", 0xA7B0BE, 0x111318),
            ("light rail", 0x475569, 0xFFFFFF), ("light grid", 0x475569, 0xDFE4EC),
        ]
        for (name, fg, bg) in pairs {
            let r = ratio(fg, on: bg)
            print("[PK4] secondaryText \(name): \(String(format: "%.2f", r)):1")
            XCTAssertGreaterThanOrEqual(r, 4.5, name)
        }
        XCTAssertTrue(InlineHomophoneGridView.emptyHint.contains("確認"))
        XCTAssertFalse(InlineHomophoneGridView.emptyHint.contains("重打"), "no dead retype button or hint")
    }

    /// PK2: `[↩ 復原]` text on its tint over the rail ≥ 4.5:1 in both modes (values mirror
    /// `DraftRailPalette.undoPill*`).
    func testPK2UndoPillContrast() {
        let dark = ratio(0x93C5FD, onTint: 0x5CB0FF, alpha: 0.18, over: 0x1E2128)
        let light = ratio(0x1D4ED8, onTint: 0x2563EB, alpha: 0.12, over: 0xFFFFFF)
        print("[PK2] undo pill dark \(String(format: "%.2f", dark)):1, light \(String(format: "%.2f", light)):1")
        XCTAssertGreaterThanOrEqual(dark, 4.5)
        XCTAssertGreaterThanOrEqual(light, 4.5)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.undoPillMinWidth, 44)
    }

    /// Spec 062 TG8: the text of the 「整句」 tag on its ground ≥ 4.5:1 in both modes.
    func testTG8SentenceTagContrast() {
        for dark in [false, true] {
            let tag = GboardPalette.sentenceTag(dark: dark)
            XCTAssertGreaterThanOrEqual(ratio(tag.text, on: tag.background), 4.5, "dark=\(dark)")
        }
    }

    /// KC1 + KC2: darker dark keycaps; the system-blue English letter is regular weight and ≥ 4.5:1
    /// on its keycap in all four light / dark × normal / Increased Contrast combinations.
    func testKC1_KC2EnglishSubLabelContrastAndWeight() {
        XCTAssertEqual(KeyboardColorTokens.darkKeyBackground, 0x3C3C3F)
        XCTAssertEqual(GboardPalette.englishSubLabelWeight, .regular)
        XCTAssertEqual(IOSEnglishLegendStyle.default, .systemBlue)
        for dark in [false, true] {
            var normal = 0.0
            for increased in [false, true] {
                let r = ratio(KeyboardColorTokens.englishBlue(dark: dark, increasedContrast: increased),
                              on: KeyboardColorTokens.keyBackground(dark: dark))
                print("[KC2] dark=\(dark) increased=\(increased): \(String(format: "%.2f", r)):1")
                XCTAssertGreaterThanOrEqual(r, 4.5, "dark=\(dark) increased=\(increased)")
                if increased { XCTAssertGreaterThan(r, normal, "Increased Contrast raises the contrast") } else { normal = r }
            }
        }
    }

    // MARK: Hit areas

    /// PK3 + BN1 + VK1: helper controls ≥ 24 pt (WCAG 2.5.8); delete sits apart from collapse.
    func testPK3HelperHitAreas() {
        let minimum: CGFloat = 24
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.barHeight, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.collapseWidth, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.deleteWidth, minimum)
        XCTAssertGreaterThanOrEqual(InlineHomophoneGridView.deleteGap, 24, "delete is kept away from collapse")
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.bannerCloseSize.width, 32)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.bannerCloseSize.height, 36)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.voiceKeySize.width, 44)
        XCTAssertLessThanOrEqual(InlineDraftAnchorBar.voiceKeySize.width, 48)
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeySize.height, 34)

        let grid = try? String(contentsOf: Self.repo("iOS/Keyboard/InlineHomophoneGridView.swift"), encoding: .utf8)
        XCTAssertFalse(grid?.contains("\"keyboard\"") ?? true, "no retype key in the grid bar")
        XCTAssertFalse(grid?.contains("gridRetype") ?? true)
    }

    /// UP1 (Spec 062): `[↩ 復原]` stays on one line and is not squeezed by the candidates; CX1:
    /// the `⌄`／`⌃` key is ≥ 24 × 24 pt with action-first VoiceOver labels; 「改字」 is gone.
    func testUP1UndoPillSingleLineAndCX1ExpandKey() throws {
        XCTAssertEqual(InlineDraftAnchorBar.undoLineLimit, 1)
        XCTAssertEqual(InlineDraftAnchorBar.undoTitle, "復原")
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.expandKeySize.width, 24)
        XCTAssertGreaterThanOrEqual(InlineDraftAnchorBar.expandKeySize.height, 24)
        XCTAssertEqual(InlineDraftAnchorBar.expandKeyLabel(expanded: false), "展開選字")
        XCTAssertEqual(InlineDraftAnchorBar.expandKeyLabel(expanded: true), "收合選字")
        let bar = try String(contentsOf: Self.repo("iOS/Keyboard/InlineDraftAnchorBar.swift"), encoding: .utf8)
        XCTAssertTrue(bar.contains(".lineLimit(Self.undoLineLimit)"))
        XCTAssertFalse(bar.contains("\"改字\""), "the 改字 capsule is replaced by ⌄")
        XCTAssertFalse(bar.contains("\"整句\""), "the 整句 capsule is replaced by ⌃")
    }

    /// VK1: the voice key is a plain microphone with action-first labels.
    func testVK1VoiceKeyLabels() {
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeyLabel(recording: false), "語音輸入")
        XCTAssertEqual(InlineDraftAnchorBar.voiceKeyLabel(recording: true), "停止語音輸入")
    }

    // MARK: Banner

    /// BN1: errors and hints can be closed and close themselves; recording, recognizing and the
    /// insert-result action never do. No engineering jargon in the banner text.
    func testBN1DismissibleBanners() {
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.error(.modelUnavailable)))
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.containerUnavailable))
        XCTAssertTrue(KeyboardModel.isDismissibleBanner(.needsFullAccess))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.recording))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.recognizing))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.insertResult))
        XCTAssertFalse(KeyboardModel.isDismissibleBanner(.none))
        XCTAssertEqual(KeyboardModel.bannerAutoDismissSeconds, 4)
        let text = KeyboardModel.bannerText(for: .containerUnavailable) ?? ""
        XCTAssertFalse(text.contains("共用容器"), text)
        XCTAssertFalse(text.isEmpty)
    }

    // MARK: Copy hygiene

    /// UX1: every main-app file uses 「」 only, no internal jargon and no 「說」 key name. Names of outside
    /// people are checked by the public sync (`scripts/public_leak_gate.py`), not here.
    func testUX1MainAppCopyHygiene() throws {
        let app = Self.repo("iOS/App").path
        let pages = (FileManager.default.enumerator(atPath: app)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") }.map { "iOS/App/" + $0 }
        XCTAssertGreaterThan(pages.count, 8)
        for file in pages {
            let text = try String(contentsOf: Self.repo(file), encoding: .utf8)
            XCTAssertFalse(text.contains("『") || text.contains("』"), "\(file): use 「」")
            XCTAssertFalse(text.contains("共用容器"), "\(file): engineering jargon")
            XCTAssertFalse(text.contains("按「說」") || text.contains("按『說』"), "\(file): the key is the mic icon now")
        }
    }

    private static func repo(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(path)
    }
}
