import AppKit
import InputMethodKit
import TaipoIME

/// Borderless non-activating panel that never takes key or main focus from the client app.
private final class NonActivatingCandidatePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// High-contrast native candidate window for Taipo.
///
/// Designed for an `LSBackgroundOnly` `IMKServer` process: renders an opaque-leaning, crisp
/// container (unaffected by macOS 26 Liquid Glass transparency) that stays legible on both pure
/// white webpages and dark apps, never steals focus, and updates synchronously on the main thread.
@MainActor
final class CandidatePanel {
    private var panel: NonActivatingCandidatePanel?
    private let contentView = CandidatePanelContentView(frame: .zero)
    private var lastSize: NSSize = .zero

    /// Queries the caret's `lineHeightRectangle` in screen coordinates, with safe fallback to
    /// character index `0` and finally mouse location if the client reports `.zero`.
    static func caretLineRect(for client: IMKTextInput, caretUTF16Offset: Int) -> NSRect {
        var line = NSRect.zero
        let offset = max(0, caretUTF16Offset)
        _ = client.attributes(forCharacterIndex: offset, lineHeightRectangle: &line)
        if !isUsableRect(line) && offset > 0 {
            line = .zero
            _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &line)
        }
        if !isUsableRect(line) {
            let mouse = NSEvent.mouseLocation
            return NSRect(x: mouse.x, y: mouse.y, width: 1, height: 18)
        }
        return line
    }

    private static func isUsableRect(_ rect: NSRect) -> Bool {
        guard rect != .zero else { return false }
        return rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
    }

    /// Shows or updates the candidate panel synchronously at `caretLine`.
    func show(
        candidates: [String],
        selectedIndex: Int,
        pageStart: Int,
        pageSize: Int,
        totalCount: Int,
        caretLine: NSRect,
        onSelect: @escaping (Int) -> Void
    ) {
        guard !candidates.isEmpty else {
            hide()
            return
        }

        let panel = ensurePanel()
        let effectiveAppearance = NSApplication.shared.effectiveAppearance
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        panel.appearance = effectiveAppearance

        let clampedSelected = max(0, min(candidates.count - 1, selectedIndex))
        let pageInfo = CandidatePanelLayout.pageInfo(
            totalCount: totalCount,
            pageStart: pageStart,
            pageSize: pageSize
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let size = contentView.update(
            candidates: candidates,
            selectedIndex: clampedSelected,
            pageInfo: pageInfo,
            isDark: isDark,
            appearance: effectiveAppearance,
            onSelect: onSelect
        )

        let caretPoint = NSPoint(x: caretLine.midX, y: caretLine.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(caretPoint) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin = CandidatePanelLayout.anchorOrigin(
            panelSize: PanelSize(width: Double(size.width), height: Double(size.height)),
            caretLine: PanelRect(
                x: Double(caretLine.origin.x),
                y: Double(caretLine.origin.y),
                width: Double(caretLine.size.width),
                height: Double(caretLine.size.height)
            ),
            visibleScreen: PanelRect(
                x: Double(visibleFrame.origin.x),
                y: Double(visibleFrame.origin.y),
                width: Double(visibleFrame.size.width),
                height: Double(visibleFrame.size.height)
            )
        )

        let frame = NSRect(
            x: CGFloat(origin.x).rounded(),
            y: CGFloat(origin.y).rounded(),
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true)
        contentView.frame = NSRect(origin: .zero, size: size)
        contentView.layoutSubtreeIfNeeded()
        if size != lastSize {
            panel.invalidateShadow()
            lastSize = size
        }
        panel.orderFrontRegardless()

        CATransaction.commit()
    }

    /// Hides the candidate panel and clears transient interaction state.
    func hide() {
        contentView.clearInteractionState()
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NonActivatingCandidatePanel {
        if let panel { return panel }
        let p = NonActivatingCandidatePanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.ignoresMouseEvents = false
        p.isMovable = false
        contentView.autoresizingMask = [.width, .height]
        p.contentView = contentView
        panel = p
        return p
    }
}

/// High-contrast color palette that stays legible regardless of desktop or webpage luminance.
private struct CandidatePalette {
    let background: NSColor
    let border: NSColor
    let selectedPill: NSColor
    let selectedText: NSColor
    let selectedIndex: NSColor
    let text: NSColor
    let index: NSColor
    let hoverFill: NSColor
    let footerDivider: NSColor
    let footerText: NSColor

    static let dark = CandidatePalette(
        background: NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 0.96),
        border: NSColor.white.withAlphaComponent(0.18),
        selectedPill: NSColor.controlAccentColor,
        selectedText: .white,
        selectedIndex: .white,
        text: NSColor(srgbRed: 0.97, green: 0.98, blue: 0.99, alpha: 1.0),
        index: NSColor(srgbRed: 0.65, green: 0.68, blue: 0.73, alpha: 1.0),
        hoverFill: NSColor.white.withAlphaComponent(0.10),
        footerDivider: NSColor.white.withAlphaComponent(0.14),
        footerText: NSColor(srgbRed: 0.62, green: 0.65, blue: 0.70, alpha: 1.0)
    )

    static let light = CandidatePalette(
        background: NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 0.97),
        border: NSColor.black.withAlphaComponent(0.15),
        selectedPill: NSColor.controlAccentColor,
        selectedText: .white,
        selectedIndex: .white,
        text: NSColor(srgbRed: 0.07, green: 0.09, blue: 0.15, alpha: 1.0),
        index: NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1.0),
        hoverFill: NSColor.black.withAlphaComponent(0.06),
        footerDivider: NSColor.black.withAlphaComponent(0.12),
        footerText: NSColor(srgbRed: 0.45, green: 0.48, blue: 0.53, alpha: 1.0)
    )

    static func forMode(isDark: Bool) -> CandidatePalette {
        isDark ? .dark : .light
    }
}

/// One candidate row inside `CandidatePanelContentView`: index digit (`1`–`9`) + candidate text.
@MainActor
private final class CandidateRowView: NSView {
    static let indexWidth: CGFloat = 14
    static let leadingInset: CGFloat = 8
    static let trailingInset: CGFloat = 10
    static let indexGap: CGFloat = 6
    static let cornerRadius: CGFloat = 6

    private let indexLabel = NSTextField(labelWithString: "")
    private let textLabel = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true

        indexLabel.alignment = .center
        indexLabel.isEditable = false
        indexLabel.isSelectable = false
        indexLabel.drawsBackground = false
        indexLabel.isBezeled = false

        textLabel.alignment = .left
        textLabel.isEditable = false
        textLabel.isSelectable = false
        textLabel.drawsBackground = false
        textLabel.isBezeled = false
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.maximumNumberOfLines = 1
        textLabel.usesSingleLineMode = true
        textLabel.cell?.truncatesLastVisibleLine = true

        addSubview(indexLabel)
        addSubview(textLabel)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(
        index: Int,
        text: String,
        isSelected: Bool,
        isHovered: Bool,
        palette: CandidatePalette,
        indexRegularFont: NSFont,
        indexSelectedFont: NSFont,
        textRegularFont: NSFont,
        textSelectedFont: NSFont
    ) {
        indexLabel.stringValue = "\(index + 1)"
        indexLabel.font = isSelected ? indexSelectedFont : indexRegularFont
        indexLabel.textColor = isSelected ? palette.selectedIndex : palette.index

        textLabel.stringValue = text
        textLabel.font = isSelected ? textSelectedFont : textRegularFont
        textLabel.textColor = isSelected ? palette.selectedText : palette.text

        if isSelected {
            layer?.backgroundColor = palette.selectedPill.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.hoverFill.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let indexHeight = ceil(indexLabel.intrinsicContentSize.height)
        let textHeight = ceil(textLabel.intrinsicContentSize.height)

        indexLabel.frame = NSRect(
            x: Self.leadingInset,
            y: ((h - indexHeight) / 2).rounded(),
            width: Self.indexWidth,
            height: indexHeight
        )
        let textX = Self.leadingInset + Self.indexWidth + Self.indexGap
        let textWidth = max(0, bounds.width - textX - Self.trailingInset)
        textLabel.frame = NSRect(
            x: textX,
            y: ((h - textHeight) / 2).rounded(),
            width: textWidth,
            height: textHeight
        )
    }
}

/// Content view hosting the candidate rows, optional pagination footer, hover tracking, and click handling.
@MainActor
private final class CandidatePanelContentView: NSView {
    private static let containerPadding: CGFloat = 6
    private static let cornerRadius: CGFloat = 10
    private static let rowHeight: CGFloat = 28
    private static let rowSpacing: CGFloat = 2
    private static let minWidth: CGFloat = 84
    private static let maxWidth: CGFloat = 420
    private static let textMeasurementSlack: CGFloat = 6

    private static let footerTopGap: CGFloat = 5
    private static let footerDividerHeight: CGFloat = 1
    private static let footerLabelTopGap: CGFloat = 4
    private static let footerLabelHeight: CGFloat = 14
    private static let footerHorizontalInset: CGFloat = 8

    private let textRegularFont = NSFont.systemFont(ofSize: 16, weight: .regular)
    private let textSelectedFont = NSFont.systemFont(ofSize: 16, weight: .bold)
    private let indexRegularFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private let indexSelectedFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)
    private let footerFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)

    private var rowViews: [CandidateRowView] = []
    private let footerDivider = NSView(frame: .zero)
    private let footerLabel = NSTextField(labelWithString: "")

    private var candidates: [String] = []
    private var selectedIndex: Int = 0
    private var hoveredIndex: Int?
    private var pageInfo = PageInfo(currentPage: 0, totalPages: 0)
    private var isDark = false
    private var activeAppearance: NSAppearance?
    private var onSelect: ((Int) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.borderWidth = 1
        layer?.masksToBounds = true

        footerDivider.wantsLayer = true
        footerLabel.font = footerFont
        footerLabel.alignment = .center
        footerLabel.isEditable = false
        footerLabel.isSelectable = false
        footerLabel.drawsBackground = false
        footerLabel.isBezeled = false
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.maximumNumberOfLines = 1

        addSubview(footerDivider)
        addSubview(footerLabel)

        for _ in 0..<CompositionSession.pageSize {
            let row = CandidateRowView(frame: .zero)
            row.isHidden = true
            addSubview(row)
            rowViews.append(row)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let appAppearance = NSApplication.shared.effectiveAppearance
        let dark = appAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if dark != isDark {
            isDark = dark
            activeAppearance = appAppearance
            applyColors()
        }
    }

    func clearInteractionState() {
        hoveredIndex = nil
        onSelect = nil
    }

    /// Updates rows, pagination footer, and palette, returning the required panel size.
    func update(
        candidates: [String],
        selectedIndex: Int,
        pageInfo: PageInfo,
        isDark: Bool,
        appearance: NSAppearance,
        onSelect: @escaping (Int) -> Void
    ) -> NSSize {
        if candidates != self.candidates {
            hoveredIndex = nil
        } else if let hovered = hoveredIndex, !candidates.indices.contains(hovered) {
            hoveredIndex = nil
        }

        self.candidates = candidates
        self.selectedIndex = selectedIndex
        self.pageInfo = pageInfo
        self.isDark = isDark
        self.activeAppearance = appearance
        self.onSelect = onSelect

        while rowViews.count < candidates.count {
            let row = CandidateRowView(frame: .zero)
            addSubview(row)
            rowViews.append(row)
        }

        // TB23: the open list pages with - / = (h / l in Vim mode); ← / → move between characters.
        let pageHint = ReviewSettings.candidatePageHint(vim: ReviewSettings.isVimEditNavigationEnabled())
        let footerText = pageInfo.showsPagination
            ? "\(pageInfo.currentPage) / \(pageInfo.totalPages)  ·  \(pageHint)"
            : ""
        footerLabel.stringValue = footerText
        footerDivider.isHidden = !pageInfo.showsPagination
        footerLabel.isHidden = !pageInfo.showsPagination

        applyColors()
        let size = computeSize(candidates: candidates, footerText: footerText)
        needsLayout = true
        return size
    }

    private func computeSize(candidates: [String], footerText: String) -> NSSize {
        let textAttrs: [NSAttributedString.Key: Any] = [.font: textSelectedFont]
        var maxTextWidth: CGFloat = 0
        for candidate in candidates {
            let w = (candidate as NSString).size(withAttributes: textAttrs).width
            if w > maxTextWidth { maxTextWidth = w }
        }

        let rowChrome = CandidateRowView.leadingInset
            + CandidateRowView.indexWidth
            + CandidateRowView.indexGap
            + CandidateRowView.trailingInset
        var contentWidth = rowChrome + ceil(maxTextWidth) + Self.textMeasurementSlack

        if !footerText.isEmpty {
            let footerW = ceil((footerText as NSString).size(withAttributes: [.font: footerFont]).width)
                + Self.footerHorizontalInset * 2
            contentWidth = max(contentWidth, footerW)
        }

        let width = min(Self.maxWidth, max(Self.minWidth, ceil(contentWidth + Self.containerPadding * 2)))

        let count = candidates.count
        let rowsHeight = CGFloat(count) * Self.rowHeight
            + CGFloat(max(0, count - 1)) * Self.rowSpacing
        let footerHeight: CGFloat = footerText.isEmpty
            ? 0
            : (Self.footerTopGap + Self.footerDividerHeight + Self.footerLabelTopGap + Self.footerLabelHeight)
        let height = ceil(Self.containerPadding * 2 + rowsHeight + footerHeight)
        return NSSize(width: width, height: height)
    }

    private func applyColors() {
        let appearance = activeAppearance ?? effectiveAppearance
        appearance.performAsCurrentDrawingAppearance {
            let palette = CandidatePalette.forMode(isDark: isDark)
            layer?.backgroundColor = palette.background.cgColor
            layer?.borderColor = palette.border.cgColor
            footerDivider.layer?.backgroundColor = palette.footerDivider.cgColor
            footerLabel.textColor = palette.footerText

            for (i, row) in rowViews.enumerated() {
                guard i < candidates.count else {
                    row.isHidden = true
                    continue
                }
                row.isHidden = false
                row.configure(
                    index: i,
                    text: candidates[i],
                    isSelected: i == selectedIndex,
                    isHovered: hoveredIndex == i,
                    palette: palette,
                    indexRegularFont: indexRegularFont,
                    indexSelectedFont: indexSelectedFont,
                    textRegularFont: textRegularFont,
                    textSelectedFont: textSelectedFont
                )
            }
        }
    }

    override func layout() {
        super.layout()
        let innerWidth = max(0, bounds.width - Self.containerPadding * 2)
        var y = Self.containerPadding
        for i in 0..<candidates.count {
            let row = rowViews[i]
            row.frame = NSRect(x: Self.containerPadding, y: y, width: innerWidth, height: Self.rowHeight)
            row.layoutSubtreeIfNeeded()
            y += Self.rowHeight
            if i + 1 < candidates.count {
                y += Self.rowSpacing
            }
        }
        if pageInfo.showsPagination {
            y += Self.footerTopGap
            footerDivider.frame = NSRect(
                x: Self.containerPadding + 4,
                y: y,
                width: max(0, innerWidth - 8),
                height: Self.footerDividerHeight
            )
            y += Self.footerDividerHeight + Self.footerLabelTopGap
            footerLabel.frame = NSRect(
                x: Self.containerPadding,
                y: y,
                width: innerWidth,
                height: Self.footerLabelHeight
            )
        }
    }

    private func rowIndex(at localPoint: NSPoint) -> Int? {
        guard !candidates.isEmpty else { return nil }
        guard localPoint.x >= Self.containerPadding,
              localPoint.x <= bounds.width - Self.containerPadding else { return nil }
        for i in 0..<candidates.count {
            let rowTop = Self.containerPadding + CGFloat(i) * (Self.rowHeight + Self.rowSpacing)
            if localPoint.y >= rowTop && localPoint.y <= rowTop + Self.rowHeight {
                return i
            }
        }
        return nil
    }

    private func updateHover(from event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let next = rowIndex(at: local)
        guard next != hoveredIndex else { return }
        hoveredIndex = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyColors()
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(from: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(from: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard hoveredIndex != nil else { return }
        hoveredIndex = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyColors()
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let index = rowIndex(at: local) else { return }
        onSelect?(index)
    }
}
