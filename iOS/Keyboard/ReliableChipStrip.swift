import SwiftUI
import TaipoIME
import UIKit

/// One tappable chip in a `ReliableChipStrip`.
struct ChipItem: Equatable {
    /// Spec 069 CR1: on the candidate rail only the first sentence is `accent`; all others are `normal`.
    enum Style: Equatable { case accent, normal, subtle }
    let text: String
    let style: Style
    let accessibilityID: String?
    /// VoiceOver label when it differs from `text`.
    var accessibilityLabel: String? = nil
    /// Spec 062 TG8 (the first chip of a `.row` strip): how many of the next chips, at most 2, it makes room for.
    /// Too long for that, it is drawn as the tag 「整句」 and the end of the sentence. `text` stays complete for taps, comparison and
    /// VoiceOver. 0: it makes room for none, but is no wider than the strip. Nil: always drawn whole.
    var yieldsToNext: Int?
    /// Spec 069 CR2: 「整句」 in small letters beside the whole text: a tap sends. Not the tag of a shortened first chip.
    var tag: String?
    var accessibilityValue: String? = nil
}

struct ChipColors: Equatable {
    var accentBackground: UIColor
    var accentForeground: UIColor
    /// The 「整句」 tag (Spec 062 TG8).
    let tagBackground: UIColor
    let tagForeground: UIColor
    var accentBorder: UIColor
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
    var draftRevealEpoch: Int? = nil
    /// Spec 062 TG4: a tap runs the `onTap` of the list the finger landed on, not of a list that
    /// arrived while it was down (the same index may be another kind of chip there).
    var updatesInPlace = false
    var bindsTapAtPress = false
    /// Spec 062 TG7: the epoch `items` were built in, and the epoch now. A tap whose press saw an older
    /// epoch is dropped. No check without `currentEpoch`.
    var epoch = 0
    var currentEpoch: (() -> Int?)? = nil
    let onTap: (Int, String) -> Void

    func makeUIView(context: Context) -> ChipStripScrollView {
        ChipStripScrollView(layout: layout)
    }

    func updateUIView(_ view: ChipStripScrollView, context: Context) {
        view.onTap = onTap
        view.updatesInPlace = updatesInPlace
        view.bindsTapAtPress = bindsTapAtPress
        view.epoch = epoch
        view.currentEpoch = currentEpoch
        view.configure(layout: layout, fontSize: fontSize, colors: colors)
        view.setScrub(onScrub)
        view.offer(items)
        view.revealDraft(when: draftRevealEpoch)
        view.reveal(revealIndex)
    }
}

final class ChipStripScrollView: UIScrollView, UIScrollViewDelegate {
    /// While a finger is down with `bindsTapAtPress`, the chip keeps the handler it was pressed with.
    var onTap: ((Int, String) -> Void)?
    var bindsTapAtPress = false
    var updatesInPlace = false
    var epoch = 0
    var currentEpoch: (() -> Int?)?
    private var pressedEpoch = 0
    private var layoutMode: ReliableChipStrip.Layout
    private var fontSize: CGFloat = 17.5
    private var colors: ChipColors?
    private var gate = CandidateListFreezeGate<ChipItem>()
    private var shown: [ChipItem] = []
    private(set) var chips: [ChipControl] = []
    /// The chip whose touch the scroll pan cancelled, and the offset when that touch began (restored
    /// when the drag turns out to be a tap).
    private var pendingChip: ChipControl?
    private var pressedTap: ((Int, String) -> Void)?
    private var touchStartOffset: CGPoint = .zero
    private var onScrub: ((Int, String) -> Void)?
    private var scrubPan: UIPanGestureRecognizer?
    private var scrubTracker = SegmentScrubTracker()
    private var revealIndex: Int?
    private var needsReveal = false
    private var draftRevealEpoch: Int?
    private var needsDraftReveal = false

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
        if updatesInPlace {
            shown = items
            for (chip, item) in zip(chips, items) {
                chip.restyle(item)
                if let colors { chip.apply(colors: colors, fontSize: fontSize) }
            }
            while chips.count > items.count { chips.removeLast().removeFromSuperview() }
            while chips.count < items.count { chips.append(makeChip(items[chips.count], index: chips.count)) }
            setNeedsLayout()
            return
        }
        let resetOffset = items.map(\.text) != shown.map(\.text)
        if !resetOffset, items.count == chips.count {
            // Only styles changed (e.g. the selected segment moved during a scrub): restyle in place,
            // so in-flight touches and the scroll offset survive.
            shown = items
            for (chip, item) in zip(chips, items) {
                chip.restyle(item)
                if let colors { chip.apply(colors: colors, fontSize: fontSize) }
            }
            return
        }
        shown = items
        chips.forEach { $0.removeFromSuperview() }
        chips = items.enumerated().map { makeChip($0.element, index: $0.offset) }
        if resetOffset {
            contentOffset = .zero
            needsReveal = true
        }
        setNeedsLayout()
    }

    private func makeChip(_ item: ChipItem, index: Int) -> ChipControl {
        let chip = ChipControl(item: item, index: index)
        chip.owner = self
        if let colors { chip.apply(colors: colors, fontSize: fontSize) }
        addSubview(chip)
        return chip
    }

    // MARK: - Shortened first chip (Spec 062 TG8)

    /// The width of the first chip before chips of `next` points: its own `full` width when the second chip fits
    /// whole and the third shows enough to be tapped. Otherwise at most half of `visible`, and down to a third of
    /// it to show more of the third chip, or less for the second chip to fit whole. Never under `least`, which shows the
    /// last two characters (Spec 069 CR6): the second chip gives way before that.
    static func firstChipWidth(full: CGFloat, least: CGFloat, next: [CGFloat], visible: CGFloat) -> CGFloat {
        guard let second = next.first else { return min(full, visible) }
        let room = visible - spacing - second
        let third = next.dropFirst().first
        if full + (third.map { spacing + min($0, minChipWidth) } ?? 0) <= room { return full }
        let target = third.map { max(visible / 3, room - spacing - $0) } ?? visible / 2
        return min(full, visible, max(minChipWidth, least, min(visible / 2, target, room)))
    }

    static let tag = "整句"
    static let tagFont = UIFont.systemFont(ofSize: 12, weight: .bold)
    static let tagWidth = ceil((tag as NSString).size(withAttributes: [.font: tagFont]).width) + 8
    static let tagGap: CGFloat = 3
    /// The part of the third chip the 「✓」 label makes room for (Spec 069 CR6).
    private static let smallestPeek: CGFloat = 20
    /// On each side of a tagged chip; with the tag alone, 6.
    static let taggedPadding: CGFloat = 9
    /// What a tagged chip needs beside its text.
    private static let aroundTagged = 2 * taggedPadding + tagWidth + tagGap

    /// 「…」 and the end of `text`, at most `width` points wide; empty when nothing fits. Whole Chinese characters,
    /// emoji and English words only.
    static func ending(of text: String, toWidth width: CGFloat, font: UIFont, atMostWords limit: Int = .max) -> String {
        func isWordPart(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber || ch == "'") }
        var words: [String] = []
        for ch in text {
            if let last = words.last?.last, isWordPart(last), isWordPart(ch) { words[words.count - 1].append(ch) } else { words.append(String(ch)) }
        }
        var best = "", count = 0
        for i in words.indices.dropFirst().reversed() where !words[i].allSatisfy(\.isWhitespace) {
            let drawn = "…" + words[i...].joined().trimmingCharacters(in: .whitespaces)
            count += 1
            guard count <= limit, textWidth(drawn, font) <= width else { break }
            best = drawn
        }
        return best
    }

    private static func textWidth(_ text: String, _ font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Spec 069 CR6: the least a sentence shows that is too long for `visible` points: its last two characters or words.
    /// One word when two would leave less than 44 pt for the next chip; the last letters of a word that is too long
    /// alone. Two Chinese characters always show while the strip has the place for them.
    static func leastEnding(of text: String, visible: CGFloat, font: UIFont) -> String {
        let all = visible - aroundTagged
        let room = min(all, max(textWidth("…" + tag, font), all - spacing - minChipWidth))
        var end = ending(of: text, toWidth: room, font: font, atMostWords: 2)
        guard end.isEmpty else { return end }
        for count in stride(from: 1, to: text.count, by: 1) {
            let drawn = "…" + text.suffix(count)
            guard textWidth(drawn, font) <= room else { break }
            end = drawn
        }
        return end
    }

    /// The `least` of `firstChipWidth` for `text`, which is `full` points wide when it is drawn whole.
    private static func leastWidth(of text: String, full: CGFloat, visible: CGFloat, font: UIFont) -> CGFloat {
        let end = leastEnding(of: text, visible: visible, font: font)
        return end.isEmpty ? min(full, minChipWidth) : min(full, aroundTagged + textWidth(end, font))
    }

    /// Spec 069 CR6: what the 「✓」 label leaves for `items`, when `visible` is their room beside the shortest label.
    /// `sentence`: the first one with its last two characters. `candidates`: the first one, whole if it can be, the second
    /// one whole and a part of the third one.
    static func roomNeeded(for items: [ChipItem], visible: CGFloat, fontSize: CGFloat = 17.5) -> (sentence: CGFloat, candidates: CGFloat) {
        guard let first = items.first, let count = first.yieldsToNext else { return (0, 0) }
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let full = chipWidth(for: first.text, fontSize: fontSize)
        let next = items.dropFirst().prefix(count).map { chipWidth(for: $0.text, fontSize: fontSize) }
        let least = leastWidth(of: first.text, full: full, visible: visible, font: font)
        let isWhole = firstChipWidth(full: full, least: least, next: next, visible: visible) == full
        var candidates = isWhole ? full : least
        if let second = next.first { candidates += spacing + second }
        if let third = next.dropFirst().first { candidates += spacing + (isWhole ? min(third, minChipWidth) : smallestPeek) }
        return (min(full, aroundTagged + textWidth("…" + tag, font)), candidates)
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

    /// The width of one chip for `text` (at least 44 pt).
    static func chipWidth(for text: String, fontSize: CGFloat = 17.5, weight: UIFont.Weight = .regular) -> CGFloat {
        let font = UIFont.systemFont(ofSize: fontSize, weight: weight)
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        return max(minChipWidth, ceil(width) + 2 * horizontalPadding)
    }

    /// The width a `.row` strip needs to show every chip of `texts` without scrolling (measured in
    /// the semibold accent weight, so it is never short).
    static func rowWidth(for texts: [String], fontSize: CGFloat = 17.5) -> CGFloat {
        guard !texts.isEmpty else { return 0 }
        return texts.map { chipWidth(for: $0, fontSize: fontSize, weight: .semibold) }.reduce(0, +)
            + spacing * CGFloat(texts.count - 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        func width(_ chip: ChipControl) -> CGFloat {
            let text = Self.textWidth(chip.item.text, chip.font)
            if chip.item.tag != nil { return Self.aroundTagged + text }
            return max(Self.minChipWidth, text + 2 * Self.horizontalPadding)
        }
        switch layoutMode {
        case .row:
            var x: CGFloat = 0
            for (i, chip) in chips.enumerated() {
                var w = width(chip)
                if let count = chip.item.yieldsToNext, bounds.width > 0 {
                    let next = chips.dropFirst(i + 1).prefix(count).map(width), visible = bounds.width
                    let least = Self.leastWidth(of: chip.item.text, full: w, visible: visible, font: chip.font)
                    let room = Self.firstChipWidth(full: w, least: least, next: next, visible: visible)
                    if room < w {
                        var end = Self.ending(of: chip.item.text, toWidth: room - Self.aroundTagged, font: chip.font)
                        if end.isEmpty { end = Self.leastEnding(of: chip.item.text, visible: visible, font: chip.font) }
                        w = end.isEmpty ? min(room, Self.minChipWidth)
                            : min(room, max(Self.minChipWidth, Self.aroundTagged + Self.textWidth(end, chip.font)))
                        chip.draw(end, isTagged: true)
                    } else {
                        chip.draw(chip.item.text)
                    }
                } else if i == 1, (chips[0].item.yieldsToNext ?? 0) > 0, x + w > bounds.width {
                    // Spec 069 CR6: the longest prefix word gives way to the sentence: it shows its end too. With no place
                    // for that it is whole, and the strip scrolls to it.
                    let end = Self.ending(of: chip.item.text, toWidth: bounds.width - x - 2 * Self.horizontalPadding, font: chip.font)
                    if !end.isEmpty { w = max(Self.minChipWidth, Self.textWidth(end, chip.font) + 2 * Self.horizontalPadding) }
                    chip.draw(end.isEmpty ? chip.item.text : end)
                } else {
                    chip.draw(chip.item.text, isTagged: chip.item.tag != nil)
                }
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
        revealDraftIfNeeded()
    }

    func revealDraft(when epoch: Int?) {
        guard epoch != draftRevealEpoch else { return }
        draftRevealEpoch = epoch
        needsDraftReveal = epoch != nil
        if needsDraftReveal { setNeedsLayout() }
    }

    private func revealDraftIfNeeded() {
        guard needsDraftReveal, !gate.isTouching, !isDragging, bounds.width > 0, let first = chips.first else { return }
        needsDraftReveal = false
        let offset = CGFloat(DraftRailReveal.offset(endOfDraft: Double(first.frame.maxX), viewport: Double(bounds.width),
                                                    content: Double(contentSize.width)))
        if contentOffset.x != offset { setContentOffset(CGPoint(x: offset, y: contentOffset.y), animated: false) }
    }

    // MARK: - Touch arbitration

    func chipTouchBegan(_ chip: ChipControl) {
        // A second finger lands on the list that is still shown for the first one.
        if !gate.isTouching {
            pressedTap = bindsTapAtPress ? onTap : nil
            pressedEpoch = epoch
        }
        chip.pressedTap = pressedTap
        chip.pressedEpoch = pressedEpoch
        gate.beginTouch()
        pendingChip = nil
        touchStartOffset = contentOffset
    }

    func chipTouchEnded(_ chip: ChipControl, travel: CGFloat) {
        let text = chip.item.text
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) { fire(chip, text: text) }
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

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { gate.beginTouch() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard let chip = pendingChip else { finishTouch(); return }
        pendingChip = nil
        // The finger's travel, not the content's: at an edge the content cannot follow a long swipe.
        let moved = panGestureRecognizer.translation(in: self)
        let travel = (moved.x * moved.x + moved.y * moved.y).squareRoot()
        let text = chip.item.text
        finishTouch()
        if ChipTapTolerance.isTap(travel: Double(travel)) {
            setContentOffset(touchStartOffset, animated: false)
            fire(chip, text: text)
        }
    }

    private func finishTouch() {
        if let held = gate.endTouch() { show(held) }
        if needsDraftReveal { setNeedsLayout() }
    }

    private func fire(_ chip: ChipControl, text: String) {
        let tap = chip.pressedTap ?? onTap
        chip.pressedTap = nil
        if let currentEpoch, currentEpoch() != chip.pressedEpoch { return }
        tap?(chip.index, text)
    }

    fileprivate func activate(_ chip: ChipControl) {
        chip.pressedTap = nil
        chip.pressedEpoch = epoch
        fire(chip, text: chip.item.text)
    }
}

/// One chip: draws a capsule and reports its touch to the strip.
final class ChipControl: UIControl {
    private(set) var item: ChipItem
    let index: Int
    weak var owner: ChipStripScrollView?
    /// Spec 062 TG4: the tap handler of the list this chip was pressed on.
    var pressedTap: ((Int, String) -> Void)?
    /// Spec 062 TG7: the strip's epoch when this chip was pressed.
    var pressedEpoch = 0
    private let label = UILabel()
    private let tagLabel = UILabel()
    private let capsule = CALayer()
    private var startPoint: CGPoint = .zero
    private var travel: CGFloat = 0

    init(item: ChipItem, index: Int) {
        self.item = item
        self.index = index
        super.init(frame: .zero)
        // Spec 037 IV74: invisible 1/255 black fill covers the full 40 pt hit area (including `.subtle` chips).
        backgroundColor = UIColor.black.withAlphaComponent(1.0 / 255.0)
        label.text = item.text
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        layer.addSublayer(capsule)
        addSubview(label)
        tagLabel.text = ChipStripScrollView.tag
        tagLabel.font = ChipStripScrollView.tagFont
        tagLabel.textAlignment = .center
        tagLabel.layer.cornerRadius = 5
        tagLabel.layer.masksToBounds = true
        tagLabel.isHidden = true
        addSubview(tagLabel)
        isAccessibilityElement = true
        accessibilityLabel = item.accessibilityLabel ?? item.text
        accessibilityValue = item.accessibilityValue
        accessibilityTraits = .button
        accessibilityIdentifier = item.accessibilityID
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The same text in another style or with another meaning; it is laid out again when the width may change.
    func restyle(_ item: ChipItem) {
        if item.yieldsToNext != self.item.yieldsToNext || item.tag != self.item.tag { owner?.setNeedsLayout() }
        self.item = item
        accessibilityLabel = item.accessibilityLabel ?? item.text
        accessibilityValue = item.accessibilityValue
        accessibilityIdentifier = item.accessibilityID
    }

    /// Spec 062 TG8: what the chip shows; `item.text` stays the complete text.
    func draw(_ text: String, isTagged: Bool = false) {
        if label.text != text { label.text = text }
        if tagLabel.isHidden == isTagged {
            tagLabel.isHidden = !isTagged
            setNeedsLayout()
        }
    }

    var drawnText: String { label.text ?? "" }
    var isTagged: Bool { !tagLabel.isHidden }
    /// The parts of a tagged chip, for tests.
    var partFrames: (tag: CGRect, text: CGRect) { (tagLabel.frame, label.frame) }
    var font: UIFont { label.font }

    func apply(colors: ChipColors, fontSize: CGFloat) {
        // Only the first sentence is blue, its tag too.
        tagLabel.textColor = item.tag == nil ? colors.tagForeground : colors.normalForeground
        tagLabel.backgroundColor = item.tag == nil ? colors.tagBackground : .clear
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
        guard isTagged else {
            label.frame = rect.insetBy(dx: 6, dy: 0)
            return
        }
        let width = ChipStripScrollView.tagWidth, isAlone = drawnText.isEmpty
        tagLabel.frame = CGRect(x: isAlone ? (bounds.width - width) / 2 : ChipStripScrollView.taggedPadding,
                           y: rect.midY - 9, width: width, height: 18)
        let x = tagLabel.frame.maxX + ChipStripScrollView.tagGap
        label.frame = CGRect(x: x, y: rect.minY, width: max(0, bounds.width - x - ChipStripScrollView.taggedPadding), height: rect.height)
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
