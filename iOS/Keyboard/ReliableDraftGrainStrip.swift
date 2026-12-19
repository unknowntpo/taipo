import SwiftUI
import TaipoIME
import UIKit

/// UIKit colors for `ReliableDraftGrainStrip`, from `DraftRailPalette`.
struct DraftGrainColors: Equatable {
    let text: UIColor
    let dimText: UIColor
    let slotBackground: UIColor
    let slotBorder: UIColor
    let savedFlash: UIColor
    let englishGrain: UIColor
}

extension DraftRailPalette {
    var grainColors: DraftGrainColors {
        DraftGrainColors(text: UIColor(text), dimText: UIColor(dimText), slotBackground: UIColor(slotBackground),
                         slotBorder: UIColor(slotBorder), savedFlash: UIColor(savedFlash),
                         englishGrain: UIColor(englishGrain))
    }
}

/// Spec 057 Behavior 7: the per-grain draft as a UIKit strip whose taps are never lost (the
/// `ReliableChipStrip` arbitration of Spec 051 Behavior 10). A finger that wobbles 2–4 pt is a
/// tap; a drag scrolls. Each editable Chinese grain has a hit area at least 30 pt wide, an
/// English or multi-character grain at least 38 pt; every grain fills the rail height.
struct ReliableDraftGrainStrip: UIViewRepresentable {
    let tokens: [InlineDraftToken]
    /// The grain whose grid is open (picking only).
    let selectedIndex: Int?
    /// The grain that just changed (green flash).
    let savedIndex: Int?
    /// Picking or retyping: the grains that are not selected dim.
    let spotlight: Bool
    let colors: DraftGrainColors
    let onTap: (Int) -> Void

    /// Minimum hit widths (owner feedback, Build 202612161024: grains were hard to hit).
    static let minChineseHitWidth: CGFloat = 30
    static let minWordHitWidth: CGFloat = 38
    /// The visible gap a `separatorAfter` space leaves between two grains.
    static let separatorWidth: CGFloat = 5

    static func font(for token: InlineDraftToken, selected: Bool) -> UIFont {
        .systemFont(ofSize: token.isEnglish ? 17 : 19, weight: selected ? .semibold : .medium)
    }

    /// The hit width of one grain: the text plus its padding, never below the minimum for its kind.
    static func hitWidth(for token: InlineDraftToken) -> CGFloat {
        let text = ceil((token.text as NSString).size(withAttributes: [.font: font(for: token, selected: true)]).width)
        guard token.isEditable else { return text + 4 }
        let minimum = token.text.count == 1 && !token.isEnglish ? minChineseHitWidth : minWordHitWidth
        return max(minimum, text + 16)
    }

    func makeUIView(context: Context) -> DraftGrainScrollView { DraftGrainScrollView() }

    func updateUIView(_ view: DraftGrainScrollView, context: Context) {
        view.onTap = onTap
        view.update(tokens: tokens, style: .init(selectedIndex: selectedIndex, savedIndex: savedIndex,
                                                spotlight: spotlight, colors: colors))
    }
}

final class DraftGrainScrollView: UIScrollView, UIScrollViewDelegate {
    struct Style: Equatable {
        var selectedIndex: Int?
        var savedIndex: Int?
        var spotlight: Bool
        var colors: DraftGrainColors
    }

    var onTap: ((Int) -> Void)?
    private var gate = CandidateListFreezeGate<InlineDraftToken>()
    private(set) var shown: [InlineDraftToken] = []
    private(set) var grains: [DraftGrainControl] = []
    private var style: Style?
    private var pendingGrain: DraftGrainControl?
    private var touchStartOffset: CGPoint = .zero
    private enum Reveal { case trailing, center }
    private var reveal: Reveal?

    init() {
        super.init(frame: .zero)
        delaysContentTouches = false
        canCancelContentTouches = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        backgroundColor = .clear
        delegate = self
        accessibilityIdentifier = "draftGrains"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    func update(tokens: [InlineDraftToken], style: Style) {
        let selectionMoved = style.selectedIndex != self.style?.selectedIndex
        self.style = style
        if let next = gate.offer(tokens) { show(next) }
        restyle()
        if selectionMoved, style.selectedIndex != nil, reveal == nil { reveal = .center }
        if reveal != nil { setNeedsLayout() }
    }

    private func show(_ tokens: [InlineDraftToken]) {
        guard tokens != shown else { return }
        shown = tokens
        grains.forEach { $0.removeFromSuperview() }
        grains = tokens.enumerated().map { index, token in
            let grain = DraftGrainControl(token: token, index: index)
            grain.owner = self
            addSubview(grain)
            return grain
        }
        reveal = .trailing
        setNeedsLayout()
    }

    private func restyle() {
        guard let style else { return }
        for grain in grains {
            grain.apply(selected: style.selectedIndex == grain.index, saved: style.savedIndex == grain.index,
                        spotlight: style.spotlight, colors: style.colors)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var x: CGFloat = 0
        for grain in grains {
            let w = ReliableDraftGrainStrip.hitWidth(for: grain.token)
            grain.frame = CGRect(x: x, y: 0, width: w, height: bounds.height)
            x += w + (grain.token.separatorAfter.isEmpty ? 0 : ReliableDraftGrainStrip.separatorWidth)
        }
        contentSize = CGSize(width: x, height: bounds.height)
        revealIfNeeded()
    }

    /// Spec 062 RV1: the grain to reveal: the selected one, else the one just changed (a pick in
    /// the middle of the draft), else the last one.
    static func revealIndex(selected: Int?, saved: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        return min(selected ?? saved ?? (count - 1), count - 1)
    }

    /// New tokens: the selected grain (or the last one) at the trailing edge. A new selection, or a
    /// grain that just changed (Spec 062 RV1): centered.
    private func revealIfNeeded() {
        guard let mode = reveal, bounds.width > 0 else { return }
        reveal = nil
        // A finger that is scrolling wins over the automatic reveal.
        guard !isDragging, !isDecelerating,
              let index = Self.revealIndex(selected: style?.selectedIndex, saved: style?.savedIndex, count: grains.count)
        else { return }
        let frame = grains[index].frame
        let maxX = max(0, contentSize.width - bounds.width)
        let centered = mode == .center || (style?.selectedIndex == nil && style?.savedIndex != nil)
        let target: CGFloat = centered ? frame.midX - bounds.width / 2 : frame.maxX - bounds.width
        let x = min(max(target, 0), maxX)
        guard x != contentOffset.x else { return }
        setContentOffset(CGPoint(x: x, y: 0), animated: mode == .center)
    }

    // MARK: - Touch arbitration (same rules as `ChipStripScrollView`)

    fileprivate func grainTouchBegan(_ grain: DraftGrainControl) {
        gate.beginTouch()
        pendingGrain = nil
        touchStartOffset = contentOffset
    }

    fileprivate func grainTouchEnded(_ grain: DraftGrainControl, travel: CGFloat) {
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) { fire(grain) }
    }

    fileprivate func grainTouchCancelled(_ grain: DraftGrainControl) {
        pendingGrain = grain
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isDragging, self.pendingGrain === grain else { return }
            self.pendingGrain = nil
            self.finishTouch()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard let grain = pendingGrain else { return }
        pendingGrain = nil
        let moved = panGestureRecognizer.translation(in: self)
        let travel = (moved.x * moved.x + moved.y * moved.y).squareRoot()
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) {
            setContentOffset(touchStartOffset, animated: false)
            fire(grain)
        }
    }

    private func finishTouch() {
        if let held = gate.endTouch() {
            show(held)
            restyle()
        }
    }

    private func fire(_ grain: DraftGrainControl) {
        guard grain.token.isEditable else { return }
        onTap?(grain.index)
    }

    fileprivate func activate(_ grain: DraftGrainControl) { fire(grain) }
}

/// One grain: the text, its plate (selected blue frame, green flash, English tint) and the caret
/// triangle under the selected grain. The whole control is the hit area.
final class DraftGrainControl: UIControl {
    let token: InlineDraftToken
    let index: Int
    weak var owner: DraftGrainScrollView?
    private let label = UILabel()
    private let plate = CALayer()
    private let caret = CAShapeLayer()
    private(set) var isSelectedGrain = false
    private var startPoint: CGPoint = .zero
    private var travel: CGFloat = 0

    private static let plateHeight: CGFloat = 28

    init(token: InlineDraftToken, index: Int) {
        self.token = token
        self.index = index
        super.init(frame: .zero)
        label.text = token.text
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        plate.cornerRadius = 7
        plate.cornerCurve = .continuous
        layer.addSublayer(plate)
        layer.addSublayer(caret)
        addSubview(label)
        isEnabled = token.isEditable
        isAccessibilityElement = true
        accessibilityLabel = token.text
        accessibilityHint = token.isEditable ? "點兩下改這個字" : ""
        accessibilityTraits = token.isEditable ? .button : [.button, .notEnabled]
        accessibilityIdentifier = "draftGrain-\(index)"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(selected: Bool, saved: Bool, spotlight: Bool, colors: DraftGrainColors) {
        isSelectedGrain = selected
        label.font = ReliableDraftGrainStrip.font(for: token, selected: selected)
        label.textColor = spotlight && !selected ? colors.dimText : colors.text
        let fill: UIColor = selected ? colors.slotBackground
            : saved ? colors.savedFlash
            : (token.isEnglish && !spotlight ? colors.englishGrain : .clear)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.25)
        plate.backgroundColor = fill.cgColor
        CATransaction.commit()
        plate.borderColor = colors.slotBorder.cgColor
        plate.borderWidth = selected ? 1.5 : 0
        caret.fillColor = colors.slotBorder.cgColor
        caret.isHidden = !selected
        accessibilityTraits = token.isEditable ? (selected ? [.button, .selected] : .button) : [.button, .notEnabled]
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let textWidth = ceil(label.intrinsicContentSize.width)
        let pad: CGFloat = isSelectedGrain ? 7 : (token.isEnglish ? 5 : 2)
        let plateWidth = min(bounds.width, textWidth + 2 * pad)
        // Plate a little above center, the 5 pt caret under it, all inside the rail height.
        let y = max(0, (bounds.height - Self.plateHeight) / 2 - 3)
        let rect = CGRect(x: (bounds.width - plateWidth) / 2, y: y, width: plateWidth, height: Self.plateHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        plate.frame = rect
        let path = UIBezierPath()
        path.move(to: CGPoint(x: rect.midX - 6, y: rect.maxY + 1))
        path.addLine(to: CGPoint(x: rect.midX + 6, y: rect.maxY + 1))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY + 6))
        path.close()
        caret.path = path.cgPath
        CATransaction.commit()
        label.frame = rect
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        startPoint = touch.location(in: window)
        travel = 0
        owner?.grainTouchBegan(self)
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
        owner?.grainTouchEnded(self, travel: travel)
    }

    override func cancelTracking(with event: UIEvent?) {
        owner?.grainTouchCancelled(self)
    }

    override func accessibilityActivate() -> Bool {
        owner?.activate(self)
        return true
    }
}
