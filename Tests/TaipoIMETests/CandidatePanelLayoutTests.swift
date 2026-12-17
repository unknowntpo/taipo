import Foundation
import TaipoCore
import TaipoIME
import Testing

@Suite("CandidatePanelLayout — Pure-Swift Geometry & Pagination")
struct CandidatePanelLayoutTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // MARK: - anchorOrigin tests

    @Test("anchorOrigin places panel directly below caret in normal room")
    func anchorBelowCaretNormal() {
        let screen = PanelRect(x: 0, y: 0, width: 1440, height: 900)
        let caret = PanelRect(x: 300, y: 500, width: 2, height: 20)
        let panel = PanelSize(width: 180, height: 240)

        let origin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: caret,
            visibleScreen: screen,
            gap: 4,
            margin: 6
        )

        #expect(origin == PanelPoint(x: 300, y: 500 - 240 - 4))
    }

    @Test("anchorOrigin flips above caret when below would overflow bottom margin")
    func anchorFlipsAboveNearBottom() {
        let screen = PanelRect(x: 0, y: 40, width: 1440, height: 860) // Dock at bottom (minY = 40)
        let caret = PanelRect(x: 300, y: 120, width: 2, height: 20)
        let panel = PanelSize(width: 180, height: 240)

        // belowY = 120 - 240 - 4 = -124 < 40 + 6 -> flips to caret.maxY + 4 = 144
        let origin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: caret,
            visibleScreen: screen,
            gap: 4,
            margin: 6
        )

        #expect(origin == PanelPoint(x: 300, y: 144))
    }

    @Test("anchorOrigin clamps vertically when neither below nor above fits cleanly")
    func anchorClampsTightVerticalSpace() {
        let screen = PanelRect(x: 0, y: 0, width: 800, height: 300)
        let caret = PanelRect(x: 100, y: 150, width: 2, height: 20)
        let panel = PanelSize(width: 160, height: 240)

        // belowY = 150 - 240 - 4 = -94 < 6 -> aboveY = 174 -> clamped to maxY - height - margin = 300 - 240 - 6 = 54
        let origin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: caret,
            visibleScreen: screen,
            gap: 4,
            margin: 6
        )

        #expect(origin == PanelPoint(x: 100, y: 54))
    }

    @Test("anchorOrigin clamps horizontally on right edge and left edge")
    func anchorClampsHorizontalEdges() {
        let screen = PanelRect(x: 0, y: 0, width: 1440, height: 900)
        let panel = PanelSize(width: 220, height: 200)

        let rightCaret = PanelRect(x: 1380, y: 500, width: 2, height: 20)
        let rightOrigin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: rightCaret,
            visibleScreen: screen,
            gap: 4,
            margin: 6
        )
        #expect(rightOrigin == PanelPoint(x: 1440 - 220 - 6, y: 500 - 200 - 4))

        let leftCaret = PanelRect(x: -10, y: 500, width: 2, height: 20)
        let leftOrigin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: leftCaret,
            visibleScreen: screen,
            gap: 4,
            margin: 6
        )
        #expect(leftOrigin == PanelPoint(x: 6, y: 500 - 200 - 4))
    }

    @Test("anchorOrigin handles secondary monitor with negative X and negative Y coordinates")
    func anchorSecondaryMonitorNegativeCoords() {
        // Secondary display positioned to the left and below the primary display
        let screen = PanelRect(x: -1920, y: -1080, width: 1920, height: 1080)
        let panel = PanelSize(width: 200, height: 260)

        // Normal placement in middle of secondary monitor
        let midCaret = PanelRect(x: -1000, y: -400, width: 2, height: 20)
        let midOrigin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: midCaret,
            visibleScreen: screen
        )
        #expect(midOrigin == PanelPoint(x: -1000, y: -400 - 260 - 4))

        // Near bottom-right corner of secondary monitor: flips above and clamps X to right edge (0 - 200 - 6 = -206)
        let cornerCaret = PanelRect(x: -50, y: -1000, width: 2, height: 20)
        let cornerOrigin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: cornerCaret,
            visibleScreen: screen
        )
        #expect(cornerOrigin == PanelPoint(x: -206, y: -980 + 4))

        // Past left edge of secondary monitor: clamps X to -1920 + 6 = -1914
        let farLeftCaret = PanelRect(x: -1950, y: -500, width: 2, height: 20)
        let farLeftOrigin = CandidatePanelLayout.anchorOrigin(
            panelSize: panel,
            caretLine: farLeftCaret,
            visibleScreen: screen
        )
        #expect(farLeftOrigin == PanelPoint(x: -1914, y: -500 - 260 - 4))
    }

    // MARK: - pageInfo tests

    @Test("pageInfo hides pagination for single page and formats multi-page labels accurately")
    func pageInfoSingleAndMultiPage() {
        // Single page (exact boundary and under boundary)
        let single1 = CandidatePanelLayout.pageInfo(totalCount: 5, pageStart: 0, pageSize: 9)
        #expect(single1 == PageInfo(currentPage: 1, totalPages: 1))
        #expect(!single1.showsPagination)
        #expect(single1.label == "1/1")

        let single9 = CandidatePanelLayout.pageInfo(totalCount: 9, pageStart: 0, pageSize: 9)
        #expect(single9 == PageInfo(currentPage: 1, totalPages: 1))
        #expect(!single9.showsPagination)
        #expect(single9.label == "1/1")

        // Multi-page: 25 items, pageSize 9 -> 3 pages (0..8, 9..17, 18..24)
        let page1 = CandidatePanelLayout.pageInfo(totalCount: 25, pageStart: 0, pageSize: 9)
        #expect(page1 == PageInfo(currentPage: 1, totalPages: 3))
        #expect(page1.showsPagination)
        #expect(page1.label == "1/3")

        let page2 = CandidatePanelLayout.pageInfo(totalCount: 25, pageStart: 9, pageSize: 9)
        #expect(page2 == PageInfo(currentPage: 2, totalPages: 3))
        #expect(page2.showsPagination)
        #expect(page2.label == "2/3")

        let page3 = CandidatePanelLayout.pageInfo(totalCount: 25, pageStart: 18, pageSize: 9)
        #expect(page3 == PageInfo(currentPage: 3, totalPages: 3))
        #expect(page3.showsPagination)
        #expect(page3.label == "3/3")
    }

    @Test("pageInfo handles empty, zero pageSize, negative pageStart, and out-of-bounds pageStart safely")
    func pageInfoEdgeCases() {
        let empty = CandidatePanelLayout.pageInfo(totalCount: 0, pageStart: 0, pageSize: 9)
        #expect(empty == PageInfo(currentPage: 0, totalPages: 0))
        #expect(!empty.showsPagination)
        #expect(empty.label == "")

        let invalidPageSize = CandidatePanelLayout.pageInfo(totalCount: 10, pageStart: 0, pageSize: 0)
        #expect(invalidPageSize == PageInfo(currentPage: 0, totalPages: 0))
        #expect(!invalidPageSize.showsPagination)

        let negativeStart = CandidatePanelLayout.pageInfo(totalCount: 20, pageStart: -5, pageSize: 9)
        #expect(negativeStart == PageInfo(currentPage: 1, totalPages: 3))
        #expect(negativeStart.label == "1/3")

        let beyondEnd = CandidatePanelLayout.pageInfo(totalCount: 20, pageStart: 999, pageSize: 9)
        #expect(beyondEnd == PageInfo(currentPage: 3, totalPages: 3))
        #expect(beyondEnd.label == "3/3")
    }

    // MARK: - CompositionSession currentCount & iOS portability

    @Test("CompositionSession.currentCount matches active candidate list in both normal and segment cursor modes")
    func currentCountMatchesNormalAndCursorModes() throws {
        let session = try makeSession()
        for key in parseKeys("su3cl3") {
            _ = session.handle(key)
        }
        // Enter Stage 2 normal selection (cursor == nil)
        _ = session.handle(.down)
        #expect(session.segmentCursor == nil)
        #expect(session.showsCandidateWindow)
        #expect(session.currentCount == session.candidates.count)
        #expect(session.currentCount >= 1)

        let normalPage = CandidatePanelLayout.pageInfo(
            totalCount: session.currentCount,
            pageStart: session.pageStart,
            pageSize: CompositionSession.pageSize
        )
        #expect(normalPage.currentPage == 1)
        #expect(normalPage.totalPages >= 1)

        // Move into segment cursor mode (cursor != nil). Item #179: with the list open ← pages,
        // so Esc closes it first.
        _ = session.handle(.escape)
        _ = session.handle(.left)
        #expect(session.segmentCursor != nil)
        // Item #232 PD-08: ← focuses with the list closed; ↓ opens the segment list.
        #expect(!session.showsCandidateWindow)
        _ = session.handle(.down)
        #expect(session.showsCandidateWindow)
        #expect(session.currentCount >= session.visibleCandidates.count)
        #expect(session.currentCount >= 1)

        let cursorPage = CandidatePanelLayout.pageInfo(
            totalCount: session.currentCount,
            pageStart: session.pageStart,
            pageSize: CompositionSession.pageSize
        )
        #expect(cursorPage.currentPage == 1)
        #expect(cursorPage.totalPages >= 1)
    }

    @Test("CandidatePanelLayout stays 100% iOS-portable (zero AppKit/CoreGraphics/Carbon/InputMethodKit) and CandidatePanel has zero IMKCandidates")
    func portabilityAndZeroIMKCandidates() throws {
        let layoutSrc = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoIME/CandidatePanelLayout.swift"),
            encoding: .utf8
        )
        for forbidden in ["import AppKit", "import CoreGraphics", "import Carbon", "import InputMethodKit"] {
            #expect(!layoutSrc.contains(forbidden), "CandidatePanelLayout.swift must not contain \(forbidden)")
        }

        let panelSrc = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Sources/TaipoIMEApp/CandidatePanel.swift"),
            encoding: .utf8
        )
        #expect(!panelSrc.contains("IMKCandidates"))
        #expect(panelSrc.contains(".nonactivatingPanel"))
        #expect(panelSrc.contains("CGWindowLevelForKey(.popUpMenuWindow)"))
    }
}
