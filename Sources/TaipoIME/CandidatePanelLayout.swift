/// Platform-independent geometry and pagination math for the native candidate window.
/// Pure Swift (zero AppKit / CoreGraphics / Carbon / InputMethodKit) so `TaipoIME` stays 100% iOS-portable.

public struct PanelPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct PanelSize: Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct PanelRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let zero = PanelRect(x: 0, y: 0, width: 0, height: 0)

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

public struct PageInfo: Equatable, Sendable {
    /// 1-based page number when `totalPages > 0`, otherwise `0`.
    public let currentPage: Int
    /// Total number of pages (`0` when there are no candidates or `pageSize <= 0`).
    public let totalPages: Int

    public init(currentPage: Int, totalPages: Int) {
        self.currentPage = currentPage
        self.totalPages = totalPages
    }

    /// Pagination controls/footer are shown only when there is more than one page.
    public var showsPagination: Bool { totalPages > 1 }

    /// Compact formatted page indicator (e.g. `"1/3"`), or `""` when empty.
    public var label: String {
        guard totalPages > 0 else { return "" }
        return "\(currentPage)/\(totalPages)"
    }
}

public enum CandidatePanelLayout {
    /// Computes 1-based pagination metadata for a candidate list.
    public static func pageInfo(totalCount: Int, pageStart: Int, pageSize: Int) -> PageInfo {
        guard totalCount > 0, pageSize > 0 else {
            return PageInfo(currentPage: 0, totalPages: 0)
        }
        let totalPages = (totalCount + pageSize - 1) / pageSize
        let clampedStart = max(0, min(pageStart, totalCount - 1))
        let currentPage = min(totalPages, clampedStart / pageSize + 1)
        return PageInfo(currentPage: currentPage, totalPages: totalPages)
    }

    /// Computes the panel's bottom-left origin (macOS screen coordinate space) anchored to `caretLine`
    /// inside `visibleScreen`.
    ///
    /// - Places the panel directly below `caretLine` by default (`y = caretLine.minY - panelSize.height - gap`).
    /// - Flips above `caretLine` (`y = caretLine.maxY + gap`) when below would overflow the bottom margin,
    ///   clamping inside `[visibleScreen.minY + margin, visibleScreen.maxY - panelSize.height - margin]`.
    /// - Clamps `x` into `[visibleScreen.minX + margin, visibleScreen.maxX - panelSize.width - margin]`,
    ///   handling right-edge fields and secondary monitors with negative coordinates cleanly.
    public static func anchorOrigin(
        panelSize: PanelSize,
        caretLine: PanelRect,
        visibleScreen: PanelRect,
        gap: Double = 4,
        margin: Double = 6
    ) -> PanelPoint {
        let minAllowedX = visibleScreen.minX + margin
        let maxAllowedX = max(minAllowedX, visibleScreen.maxX - panelSize.width - margin)
        let x = min(max(caretLine.minX, minAllowedX), maxAllowedX)

        let minAllowedY = visibleScreen.minY + margin
        let maxAllowedY = max(minAllowedY, visibleScreen.maxY - panelSize.height - margin)

        let belowY = caretLine.minY - panelSize.height - gap
        let y: Double
        if belowY >= minAllowedY {
            y = min(belowY, maxAllowedY)
        } else {
            let aboveY = caretLine.maxY + gap
            y = min(max(aboveY, minAllowedY), maxAllowedY)
        }

        return PanelPoint(x: x, y: y)
    }
}
