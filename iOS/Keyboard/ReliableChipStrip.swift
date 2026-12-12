import SwiftUI
import TaipoIME
import UIKit

/// One tappable chip in a `ReliableChipStrip`.
struct ChipItem: Equatable {
    enum Style: Equatable { case accent, normal, subtle }
    let text: String
    let style: Style
    let accessibilityID: String?
}

struct ChipColors: Equatable {
    let accentBackground: UIColor
    let accentForeground: UIColor
    let accentBorder: UIColor
    let normalBackground: UIColor
    let normalForeground: UIColor
    let normalBorder: UIColor
    let subtleForeground: UIColor
}

/// Spec 051 Behavior 10: a UIKit chip strip whose taps never get lost.
/// - `delaysContentTouches = false`, and the scroll view may still cancel a chip touch to scroll.
/// - Travel ≤ `ChipTapTolerance.maxTapTravel` is a tap, even when the scroll pan cancelled it.
/// - New items wait while a finger is down (`CandidateListFreezeGate`); a tap reports the item it
///   started on (index + text), so an async candidate update cannot swallow or redirect it.
struct ReliableChipStrip: UIViewRepresentable {
    enum Layout: Equatable {
        /// One horizontally scrolling row; each chip is the full strip height.
        case row
        /// Wrapping rows of `rowHeight`, scrolling vertically.
        case flow(rowHeight: CGFloat)
    }

    let items: [ChipItem]
    var layout: Layout = .row
    var fontSize: CGFloat = 17.5
    let colors: ChipColors
    /// Spec 051 Behavior 11 (segment strip only): a horizontal drag selects the chip under the
    /// finger instead of scrolling; the strip scrolls itself to keep `revealIndex` visible.
    var onScrub: ((Int, String) -> Void)? = nil
    /// The chip to keep on screen (the selected segment); nil leaves the offset alone.
    var revealIndex: Int? = nil
    let onTap: (Int, String) -> Void

    func makeUIView(context: Context) -> ChipStripScrollView {
        ChipStripScrollView(layout: layout)
    }

    func updateUIView(_ view: ChipStripScrollView, context: Context) {
        view.onTap = onTap
        view.configure(layout: layout, fontSize: fontSize, colors: colors)
        view.setScrub(onScrub)
        view.offer(items)
        view.reveal(revealIndex)
    }
}

final class ChipStripScrollView: UIScrollView, UIScrollViewDelegate {
    var onTap: ((Int, String) -> Void)?
    private var layoutMode: ReliableChipStrip.Layout
    private var fontSize: CGFloat = 17.5
    private var colors: ChipColors?
    private var gate = CandidateListFreezeGate<ChipItem>()
    private var shown: [ChipItem] = []
    private var chips: [ChipControl] = []
    /// The chip whose touch the scroll pan cancelled, and the offset when that touch began (restored
    /// when the drag turns out to be a tap).
    private var pendingChip: ChipControl?
    private var touchStartOffset: CGPoint = .zero
    private var onScrub: ((Int, String) -> Void)?
    private var scrubPan: UIPanGestureRecognizer?
    private var scrubTracker = SegmentScrubTracker()
    private var revealIndex: Int?
    private var needsReveal = false

    private static let horizontalPadding: CGFloat = 12
    private static let spacing: CGFloat = 6
    private static let minChipWidth: CGFloat = 44

    init(layout: ReliableChipStrip.Layout) {
        layoutMode = layout
        super.init(frame: .zero)
        delaysContentTouches = false
        canCancelContentTouches = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        backgroundColor = .clear
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Default UIScrollView never cancels a UIControl's touch, which would make the strip unscrollable from a chip.
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    func configure(layout: ReliableChipStrip.Layout, fontSize: CGFloat, colors: ChipColors) {
        let changed = layout != layoutMode || fontSize != self.fontSize || colors != self.colors
        layoutMode = layout
        self.fontSize = fontSize
        self.colors = colors
        if changed {
            chips.forEach { $0.apply(colors: colors, fontSize: fontSize) }
            setNeedsLayout()
        }
    }

    func offer(_ items: [ChipItem]) {
        guard let next = gate.offer(items) else { return }
        show(next)
    }

    private func show(_ items: [ChipItem]) {
        guard items != shown else { return }
        let resetOffset = items.map(\.text) != shown.map(\.text)
        if !resetOffset, items.count == chips.count {
            // Only styles changed (e.g. the selected segment moved during a scrub): restyle in place,
            // so in-flight touches and the scroll offset survive.
            shown = items
            for (chip, item) in zip(chips, items) {
                chip.restyle(item.style)
                if let colors { chip.apply(colors: colors, fontSize: fontSize) }
            }
            return
        }
        shown = items
        chips.forEach { $0.removeFromSuperview() }
        chips = items.enumerated().map { index, item in
            let chip = ChipControl(item: item, index: index)
            chip.owner = self
            if let colors { chip.apply(colors: colors, fontSize: fontSize) }
            addSubview(chip)
            return chip
        }
        if resetOffset {
            contentOffset = .zero
            needsReveal = true
        }
        setNeedsLayout()
    }

    // MARK: - Scrub (Spec 051 Behavior 11)

    func setScrub(_ handler: ((Int, String) -> Void)?) {
        onScrub = handler
        if handler != nil, scrubPan == nil {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScrub(_:)))
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
            scrubPan = pan
            // The finger scrubs instead of scrolling; `reveal` keeps the selected chip visible.
            isScrollEnabled = false
        } else if handler == nil, let pan = scrubPan {
            removeGestureRecognizer(pan)
            scrubPan = nil
            isScrollEnabled = true
        }
    }

    /// Keeps chip `index` on screen; acts on a change of index or after the items changed.
    func reveal(_ index: Int?) {
        if index != revealIndex { needsReveal = true }
        revealIndex = index
        if needsReveal { setNeedsLayout() }
    }

    @objc private func handleScrub(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            scrubTracker = SegmentScrubTracker(current: revealIndex)
            scrub(to: pan.location(in: self).x)
        case .changed:
            scrub(to: pan.location(in: self).x)
        default:
            break
        }
    }

    private func scrub(to x: CGFloat) {
        let spans = chips.map { Double($0.frame.minX)...Double($0.frame.maxX) }
        guard let index = scrubTracker.move(toX: Double(x), spans: spans), chips.indices.contains(index) else { return }
        onScrub?(index, chips[index].item.text)
    }

    private func revealIfNeeded() {
        guard needsReveal, bounds.width > 0 else { return }
        needsReveal = false
        guard let index = revealIndex, chips.indices.contains(index), contentSize.width > bounds.width else { return }
        // A neighbour's worth of margin, so the next chip is visible and reachable by the scrub.
        let target = chips[index].frame.insetBy(dx: -36, dy: 0)
        let maxX = contentSize.width - bounds.width
        var x = contentOffset.x
        if target.minX < x { x = target.minX }
        if target.maxX > x + bounds.width { x = target.maxX - bounds.width }
        x = min(max(x, 0), maxX)
        if x != contentOffset.x { contentOffset.x = x }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let font = UIFont.systemFont(ofSize: fontSize, weight: .regular)
        func width(_ chip: ChipControl) -> CGFloat {
            let text = (chip.item.text as NSString).size(withAttributes: [.font: font]).width
            return max(Self.minChipWidth, ceil(text) + 2 * Self.horizontalPadding)
        }
        switch layoutMode {
        case .row:
            var x: CGFloat = 0
            for chip in chips {
                let w = width(chip)
                chip.frame = CGRect(x: x, y: 0, width: w, height: bounds.height)
                x += w + Self.spacing
            }
            contentSize = CGSize(width: max(0, x - Self.spacing), height: bounds.height)
        case let .flow(rowHeight):
            var x: CGFloat = 0, y: CGFloat = 0
            let maxWidth = bounds.width
            for chip in chips {
                let w = min(width(chip), maxWidth)
                if x > 0, x + w > maxWidth {
                    x = 0
                    y += rowHeight + Self.spacing
                }
                chip.frame = CGRect(x: x, y: y, width: w, height: rowHeight)
                x += w + Self.spacing
            }
            contentSize = CGSize(width: maxWidth, height: chips.isEmpty ? 0 : y + rowHeight)
        }
        revealIfNeeded()
    }

    // MARK: - Touch arbitration

    fileprivate func chipTouchBegan(_ chip: ChipControl) {
        gate.beginTouch()
        pendingChip = nil
        touchStartOffset = contentOffset
    }

    fileprivate func chipTouchEnded(_ chip: ChipControl, travel: CGFloat) {
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) { fire(chip) }
    }

    fileprivate func chipTouchCancelled(_ chip: ChipControl) {
        pendingChip = chip
        // A cancel without a drag (e.g. a system gesture) never reaches `scrollViewDidEndDragging`.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isDragging, self.pendingChip === chip else { return }
            self.pendingChip = nil
            self.finishTouch()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard let chip = pendingChip else { return }
        pendingChip = nil
        // The finger's travel, not the content's: at an edge the content cannot follow a long swipe.
        let moved = panGestureRecognizer.translation(in: self)
        let travel = (moved.x * moved.x + moved.y * moved.y).squareRoot()
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) {
            setContentOffset(touchStartOffset, animated: false)
            fire(chip)
        }
    }

    private func finishTouch() {
        if let held = gate.endTouch() { show(held) }
    }

    private func fire(_ chip: ChipControl) {
        onTap?(chip.index, chip.item.text)
    }

    fileprivate func activate(_ chip: ChipControl) { fire(chip) }
}

/// One chip: draws a capsule and reports its touch to the strip.
final class ChipControl: UIControl {
    private(set) var item: ChipItem
    let index: Int
    weak var owner: ChipStripScrollView?
    private let label = UILabel()
    private let capsule = CALayer()
    private var startPoint: CGPoint = .zero
    private var travel: CGFloat = 0

    init(item: ChipItem, index: Int) {
        self.item = item
        self.index = index
        super.init(frame: .zero)
        label.text = item.text
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        layer.addSublayer(capsule)
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = item.text
        accessibilityTraits = .button
        accessibilityIdentifier = item.accessibilityID
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func restyle(_ style: ChipItem.Style) {
        item = ChipItem(text: item.text, style: style, accessibilityID: item.accessibilityID)
    }

    func apply(colors: ChipColors, fontSize: CGFloat) {
        switch item.style {
        case .accent:
            capsule.backgroundColor = colors.accentBackground.cgColor
            capsule.borderColor = colors.accentBorder.cgColor
            label.textColor = colors.accentForeground
            label.font = .systemFont(ofSize: fontSize, weight: .semibold)
        case .normal:
            capsule.backgroundColor = colors.normalBackground.cgColor
            capsule.borderColor = colors.normalBorder.cgColor
            label.textColor = colors.normalForeground
            label.font = .systemFont(ofSize: fontSize, weight: .regular)
        case .subtle:
            capsule.backgroundColor = UIColor.clear.cgColor
            capsule.borderColor = colors.normalBorder.cgColor
            label.textColor = colors.subtleForeground
            label.font = .systemFont(ofSize: fontSize, weight: .regular)
        }
        capsule.borderWidth = 0.75
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The whole chip is the hit area; the visible capsule is 34 pt tall at most, centered.
        let visibleHeight = min(bounds.height - 6, 34)
        let rect = CGRect(x: 0, y: (bounds.height - visibleHeight) / 2, width: bounds.width, height: visibleHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        capsule.frame = rect
        capsule.cornerRadius = visibleHeight / 2
        CATransaction.commit()
        label.frame = rect.insetBy(dx: 6, dy: 0)
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        startPoint = touch.location(in: window)
        travel = 0
        owner?.chipTouchBegan(self)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let p = touch.location(in: window)
        travel = max(travel, hypot(p.x - startPoint.x, p.y - startPoint.y))
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch {
            let p = touch.location(in: window)
            travel = max(travel, hypot(p.x - startPoint.x, p.y - startPoint.y))
        }
        owner?.chipTouchEnded(self, travel: travel)
    }

    override func cancelTracking(with event: UIEvent?) {
        owner?.chipTouchCancelled(self)
    }

    override func accessibilityActivate() -> Bool {
        owner?.activate(self)
        return true
    }
}
