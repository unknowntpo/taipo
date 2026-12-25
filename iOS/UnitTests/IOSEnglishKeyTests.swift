import SwiftUI
import TaipoCore
import TaipoIME
@testable import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest
@testable import Taipo

/// Spec 080: `EN`／`注` in the bottom row, right of `?123`. The tests read the real keyboard through the accessibility
/// tree and `hitTest`, so they also run (and fail) on a keyboard that still has the key on the top rail.
@MainActor
final class IOSEnglishKeyTests: XCTestCase {
    private static let widths: [CGFloat] = [375, 393, 402, 440]
    private static let toEnglish = "切換到英文鍵盤", toZhuyin = "切換到注音鍵盤"
    private static let railBottom = GboardKeyboardMetrics.candidateBarHeight

    private final class NoGlobeController: UIInputViewController {
        override var needsInputModeSwitchKey: Bool { false }
    }

    private let settings = IOSKey2TextSettings()
    private let trials = GboardTrialSettings()
    private var savedAlignment = IOSZhuyinLayoutAlignment.standard
    private var savedTree = false
    private var savedKey2Text = false
    private var savedTrials: [(String, Any?)] = []
    private var keep: [AnyObject] = []
    private var window: UIWindow?

    override func setUp() async throws {
        savedTree = AccessibilityTree.turn(on: true)
        savedAlignment = settings.zhuyinLayoutAlignment
        savedKey2Text = settings.key2textEnabled
        savedTrials = GboardTrialFeature.allCases.map { ($0.defaultsKey, IOSAppGroup.defaults.object(forKey: $0.defaultsKey)) }
        settings.key2textEnabled = false
        for trial in [GboardTrialFeature.idlePunctuationBar, .emojiPanel] { trials.setEnabled(trial, true) }
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    override func tearDown() async throws {
        close()
        AccessibilityTree.turn(on: savedTree)
        settings.zhuyinLayoutAlignment = savedAlignment
        settings.key2textEnabled = savedKey2Text
        for (key, value) in savedTrials { IOSAppGroup.defaults.set(value, forKey: key) }
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func close() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        keep = []
    }

    private func show(_ page: KeyboardPage = .zhuyin, width: CGFloat = 402, globe: Bool = false,
                      alignment: IOSZhuyinLayoutAlignment = .standard, field: FakeHostField? = nil,
                      type keys: String = "") throws -> (KeyboardModel, UIView) {
        close()
        settings.zhuyinLayoutAlignment = alignment
        let controller = KeyboardViewController()
        let field = field ?? FakeHostField("前文")
        controller.hostProxyForTesting = field
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
        model.appeared()
        model.switchPage(page)
        XCTAssertEqual(model.activePage, page)
        XCTAssertEqual(model.zhuyinLayoutAlignment, alignment)
        for ch in keys { model.press(ch == " " ? .space : .char(ch)) }
        let shown: UIInputViewController? = globe ? nil : NoGlobeController()
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: shown))
        host.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        let root = UIViewController()
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: GboardKeyboardMetrics.totalHeight)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        self.window = window
        keep = [controller, field, host, model] + (shown.map { [$0] } ?? [])
        settle(host.view)
        return (model, host.view)
    }

    private func settle(_ view: UIView) {
        for _ in 0 ..< 2 {
            window?.layoutIfNeeded()
            view.setNeedsLayout()
            view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        }
    }

    // MARK: The accessibility tree

    /// Every button of the keyboard, in the order VoiceOver reads them.
    private func nodes(in root: UIView) -> [NSObject] {
        var seen: [ObjectIdentifier: NSObject] = [:], out: [NSObject] = []
        func walk(_ any: Any) {
            guard let node = any as? NSObject, seen.updateValue(node, forKey: ObjectIdentifier(node)) == nil else { return }
            if node.accessibilityLabel != nil || node is UIButton { out.append(node) }
            node.accessibilityElements?.forEach(walk)
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 { (0 ..< count).compactMap { node.accessibilityElement(at: $0) }.forEach(walk) }
            (node as? UIView)?.subviews.forEach(walk)
        }
        walk(root)
        return out
    }

    private func find(_ label: String, in view: UIView) -> NSObject? { nodes(in: view).first { $0.accessibilityLabel == label } }

    private func isDisabled(_ node: NSObject) -> Bool { node.accessibilityTraits.contains(.notEnabled) }

    /// The bottom row from left to right.
    private func bottomRow(in view: UIView, page: KeyboardPage = .zhuyin) -> [NSObject] {
        let top = GboardKeyboardMetrics.totalHeight - GboardKeyboardMetrics.bottomPadding
            - (page == .english ? GboardKeyboardMetrics.englishKeyHeight : GboardKeyboardMetrics.keyHeight) - 6
        var frames: [CGRect] = []
        return nodes(in: view).filter { node in
            let f = node.accessibilityFrame
            guard f.minY >= top, f.width > 20, f.width < 300, f.height > 20,
                  !frames.contains(where: { abs($0.midX - f.midX) < 1 }) else { return false }
            frames.append(f)
            return true
        }.sorted { $0.accessibilityFrame.minX < $1.accessibilityFrame.minX }
    }

    /// The touch area of a key; its keycap is smaller in the bottom row.
    private func touchArea(_ node: NSObject) -> CGRect { node.accessibilityFrame }

    /// The keycaps of a whole bottom row: the touch areas without half a gap between two keys, the margin of the keyboard at
    /// both ends, half of the row spacing above and the padding below (Spec 080 Behavior 10).
    private func keycaps(_ row: [NSObject], page: KeyboardPage = .zhuyin, gap: CGFloat = 4) -> [CGRect] {
        let above = (page == .english ? GboardKeyboardMetrics.englishRowSpacing : GboardKeyboardMetrics.rowSpacing) / 2
        return row.enumerated().map { index, node in
            let area = touchArea(node), left = index == 0 ? 3 : gap / 2, right = index == row.count - 1 ? 3 : gap / 2
            return CGRect(x: area.minX + left, y: area.minY + above, width: area.width - left - right, height: area.height - above - 7)
        }
    }

    /// The keycaps of a bottom row from the sizes in Spec 080 (Behavior 2, 3, 6), not from the keyboard on the screen: a touch
    /// area that is too large must not move the line it is compared with.
    private func specRow(_ page: KeyboardPage, width: CGFloat, globe: Bool, alignment: IOSZhuyinLayoutAlignment) -> (keys: [ClosedRange<CGFloat>], gap: CGFloat) {
        let isLetters = page == .zhuyin || page == .english
        let gap: CGFloat = !isLetters && alignment == .standard ? 5 : 4
        var sizes: [CGFloat]
        if alignment == .grid {
            let columns: CGFloat = isLetters ? 11 : 10, unit = (width - 6 - (columns - 1) * gap) / columns
            let spans: [CGFloat] = isLetters ? (globe ? [1, 1, 1, 1, 4, 1, 2] : [1, 1, 1, 5, 1, 2]) : (globe ? [1, 1, 1, 5, 2] : [1, 1, 6, 2])
            sizes = spans.map { $0 * unit + ($0 - 1) * gap }
        } else {
            sizes = isLetters ? (globe ? [38, 34, 30, 30, 0, 30, 48] : [39, 36, 32, 0, 32, 52]) : (globe ? [52, 40, 46, 0, 64] : [52, 46, 0, 64])
            let space = width - 6 - sizes.reduce(0, +) - gap * CGFloat(sizes.count - 1)
            sizes = sizes.map { $0 == 0 ? space : $0 }
        }
        var x: CGFloat = 3
        return (sizes.map { size in defer { x += size + gap }; return x ... (x + size) }, gap)
    }

    /// Behavior 10: the touch areas as they are, not their keycaps. Two keys of SwiftUI meet in the middle of their gap. The
    /// globe key is a UIKit view: its edges are on whole pixels, so it may pass that middle by one pixel and never stops short.
    /// In Grid the widths are fractions and the edges go to a pixel: up to 0.5 pt from the middle, a limit from how exact a finger
    /// is. There the frame of the globe key is rounded more than once and has no bound of its own; the touches of EK10 decide.
    private func checkTouchAreas(_ row: [NSObject], _ spec: (keys: [ClosedRange<CGFloat>], gap: CGFloat), alignment: IOSZhuyinLayoutAlignment, scale: CGFloat, _ what: String) {
        XCTAssertEqual(row.count, spec.keys.count, what)
        guard row.count == spec.keys.count else { return }
        for index in row.indices.dropLast() {
            let middle = spec.keys[index].upperBound + spec.gap / 2, name = "\(what), keys \(index) and \(index + 1)"
            let left = touchArea(row[index]).maxX, right = touchArea(row[index + 1]).minX, pixel = 1 / scale + 0.01
            let near: CGFloat = alignment == .grid ? 0.5 : 0.1
            if !(row[index] is UIButton), !(row[index + 1] is UIButton) { XCTAssertEqual(left, right, accuracy: 0.1, "\(name): they meet, no overlap") }
            for (edge, node, past) in [(left, row[index], left - middle), (right, row[index + 1], middle - right)] {
                if node is UIButton {
                    guard alignment == .standard else { continue }
                    XCTAssertGreaterThanOrEqual(past, -0.01, "\(name): the globe key stops short, \(edge)")
                    XCTAssertLessThanOrEqual(past, pixel, "\(name): the globe key goes too far, \(edge)")
                } else {
                    XCTAssertEqual(edge, middle, accuracy: near, "\(name): the middle of the gap")
                }
            }
        }
    }

    // MARK: Layout

    /// EK1: standard rows.
    func testEK1StandardBottomRow() throws {
        for width in Self.widths { for globe in [false, true] {
            let what = "\(width), globe \(globe)"
            let (_, view) = try show(width: width, globe: globe)
            let row = bottomRow(in: view)
            let sides: [CGFloat] = globe ? [38, 34, 30, 30, 0, 30, 48] : [39, 36, 32, 0, 32, 52]
            XCTAssertEqual(row.count, sides.count, what)
            guard row.count == sides.count else { continue }
            XCTAssertEqual(row[1].accessibilityLabel, Self.toEnglish, "\(what): EN is right of ?123")
            XCTAssertEqual(row[2].accessibilityLabel, "，", what)
            XCTAssertEqual(row[sides.count - 3].accessibilityLabel, "空白", what)
            XCTAssertEqual(row[sides.count - 2].accessibilityLabel, "。", what)
            let space = width - 6 - sides.reduce(0, +) - 4 * CGFloat(sides.count - 1)
            var x: CGFloat = 3
            for (key, side) in zip(zip(row, keycaps(row)), sides) {
                let w = side == 0 ? space : side, name = key.0.accessibilityLabel ?? "globe"
                XCTAssertEqual(key.1.minX, x, accuracy: 0.6, "\(what): \(name)")
                XCTAssertEqual(key.1.maxX, x + w, accuracy: 0.6, "\(what): \(name)")
                x += w + 4
            }
            XCTAssertEqual(x - 4, width - 3, accuracy: 0.6, what)
        } }
    }

    /// EK2: Grid: every key stands under a column of row 1.
    func testEK2GridBottomRowFollowsTheColumns() throws {
        for width in Self.widths { for globe in [false, true] {
            let what = "\(width), globe \(globe)"
            let (_, view) = try show(width: width, globe: globe, alignment: .grid)
            let columns = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: .grid).prefix(11).map(\.frame)
            let spans: [ClosedRange<Int>] = globe ? [0 ... 0, 1 ... 1, 2 ... 2, 3 ... 3, 4 ... 7, 8 ... 8, 9 ... 10]
                : [0 ... 0, 1 ... 1, 2 ... 2, 3 ... 7, 8 ... 8, 9 ... 10]
            let row = bottomRow(in: view)
            XCTAssertEqual(row.count, spans.count, what)
            guard row.count == spans.count else { continue }
            XCTAssertEqual(row[1].accessibilityLabel, Self.toEnglish, what)
            for (key, span) in zip(keycaps(row), spans) {
                XCTAssertEqual(key.minX, 3 + columns[span.lowerBound].minX, accuracy: 0.6, "\(what): \(span)")
                XCTAssertEqual(key.maxX, 3 + columns[span.upperBound].maxX, accuracy: 0.6, "\(what): \(span)")
            }
        } }
    }

    /// EK3: `注` is where `EN` was, and so is every other key of the row.
    func testEK3TheEnglishPageHasTheSameBottomRow() throws {
        for alignment in IOSZhuyinLayoutAlignment.allCases { for globe in [false, true] {
            let what = "\(alignment), globe \(globe)"
            let (_, zhuyin) = try show(globe: globe, alignment: alignment)
            let before = keycaps(bottomRow(in: zhuyin))
            let (_, english) = try show(.english, globe: globe, alignment: alignment)
            let row = bottomRow(in: english, page: .english)
            XCTAssertEqual(row.count, before.count, what)
            XCTAssertEqual(row.dropFirst().first?.accessibilityLabel, Self.toZhuyin, what)
            for (a, b) in zip(keycaps(row, page: .english), before) {
                XCTAssertEqual(a.minX, b.minX, accuracy: 0.6, what)
                XCTAssertEqual(a.maxX, b.maxX, accuracy: 0.6, what)
            }
        } }
    }

    /// EK4: the last row of the symbol pages: as before in standard, on its own 10 columns in Grid.
    func testEK4SymbolsBottomRow() throws {
        for width in Self.widths { for globe in [false, true] {
            let standard: [CGFloat] = globe ? [52, 40, 46, 0, 64] : [52, 46, 0, 64]
            let (_, plain) = try show(.symbols1, width: width, globe: globe)
            let row = bottomRow(in: plain)
            XCTAssertEqual(row.count, standard.count, "\(width) \(globe)")
            for (key, w) in zip(keycaps(row, gap: 5), standard) where w > 0 { XCTAssertEqual(key.width, w, accuracy: 0.6, "\(width) \(globe)") }

            let (_, grid) = try show(.symbols1, width: width, globe: globe, alignment: .grid)
            let unit = (width - 6 - 36) / 10
            func edge(_ column: Int) -> CGFloat { 3 + CGFloat(column) * (unit + 4) }
            let spans: [(Int, Int)] = globe ? [(0, 1), (1, 1), (2, 1), (3, 5), (8, 2)] : [(0, 1), (1, 1), (2, 6), (8, 2)]
            let aligned = bottomRow(in: grid)
            XCTAssertEqual(aligned.count, spans.count, "\(width) \(globe)")
            for (key, span) in zip(keycaps(aligned), spans) {
                XCTAssertEqual(key.minX, edge(span.0), accuracy: 0.6, "Grid \(width) \(globe) \(span)")
                XCTAssertEqual(key.maxX, edge(span.0 + span.1) - 4, accuracy: 0.6, "Grid \(width) \(globe) \(span)")
            }
        } }
    }

    /// EK1: 320 pt, the narrowest keyboard: every page keeps its keys inside, in order, and at least 24 pt wide.
    func testEK1TheNarrowestKeyboardFits() throws {
        for alignment in IOSZhuyinLayoutAlignment.allCases { for page in [KeyboardPage.zhuyin, .english, .symbols1, .symbols2] { for globe in [false, true] {
            let what = "\(alignment) \(page) globe \(globe)"
            let (_, view) = try show(page, width: 320, globe: globe, alignment: alignment)
            let row = bottomRow(in: view, page: page)
            let isLetters = page == .zhuyin || page == .english
            XCTAssertEqual(row.count, (isLetters ? 6 : 4) + (globe ? 1 : 0), what)
            guard row.count > 2 else { continue }
            if isLetters { XCTAssertEqual(row[1].accessibilityLabel, page == .zhuyin ? Self.toEnglish : Self.toZhuyin, what) }
            let keys = keycaps(row, page: page, gap: !isLetters && alignment == .standard ? 5 : 4)
            for key in keys { XCTAssertGreaterThanOrEqual(key.width, 24, what) }
            for (left, right) in zip(keys, keys.dropFirst()) { XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.1, what) }
            checkTouchAreas(row, specRow(page, width: 320, globe: globe, alignment: alignment), alignment: alignment, scale: view.traitCollection.displayScale, what)
            XCTAssertGreaterThanOrEqual(touchArea(row[0]).minX, 0, what)
            XCTAssertLessThanOrEqual(touchArea(row[row.count - 1]).maxX, 320, what)
        } } }
    }

    // MARK: Rail

    /// EK5: idle: no `EN` on the rail, the smiley at the right edge, the microphone left of it.
    func testEK5TheRailHasNoEnglishKeyAndTheSmileyIsLast() throws {
        for page in [KeyboardPage.zhuyin, .english] {
            let (_, view) = try show(page)
            let onRail = nodes(in: view).filter { touchArea($0).midY < Self.railBottom && touchArea($0).width < 100 }
            XCTAssertFalse(onRail.contains { [Self.toEnglish, Self.toZhuyin].contains($0.accessibilityLabel) }, "\(page)")
            let smiley = try XCTUnwrap(onRail.first { $0.accessibilityLabel == "開啟表情符號" })
            let voice = try XCTUnwrap(onRail.first { $0.accessibilityLabel == "語音輸入" })
            XCTAssertEqual(touchArea(smiley).maxX, 402 - 6, accuracy: 1, "\(page)")
            XCTAssertGreaterThanOrEqual(touchArea(smiley).width, 47.5, "\(page): as wide as EN was")
            let voiceEnd = touchArea(voice).maxX   // read now: a closed keyboard has no frames
            XCTAssertLessThanOrEqual(voiceEnd, touchArea(smiley).minX, "\(page)")
            // The smiley is switched off: its place stays empty, the microphone does not move there.
            trials.setEnabled(.emojiPanel, false)
            let (_, without) = try show(page)
            XCTAssertNil(find("開啟表情符號", in: without))
            XCTAssertEqual(touchArea(try XCTUnwrap(find("語音輸入", in: without))).maxX, voiceEnd, accuracy: 1, "\(page)")
            trials.setEnabled(.emojiPanel, true)
        }
    }

    /// EK5, composing: `⌄` at the right edge, `⌃` in the same place, with 「分段上字」 on and off.
    func testEK5ExpandAndCollapseAreAtTheRightEdge() throws {
        var frames: [Bool: CGRect] = [:]
        InlineDraftAnchorBar.expandKeyFrameObserverForTesting = { frames[$0] = $1 }
        defer { InlineDraftAnchorBar.expandKeyFrameObserverForTesting = nil }
        for trial in [false, true] { for width in Self.widths {
            trials.setEnabled(.segmentPrefixCommit, trial)
            frames = [:]
            let (model, view) = try show(width: width, type: "rup wu0 u4")
            let expand = try XCTUnwrap(frames[false], "\(width)")
            XCTAssertEqual(expand.maxX, width - 6, accuracy: 1, "trial \(trial), \(width)")
            model.inlineDraft.enterGrainEditing()
            model.inlineDraft.tapGrain(0)
            settle(view)
            XCTAssertTrue(model.inlineDraft.isPicking)
            let collapse = try XCTUnwrap(frames[true], "\(width)")
            XCTAssertEqual(collapse.minX, expand.minX, accuracy: 1, "trial \(trial), \(width)")
            XCTAssertEqual(collapse.maxX, expand.maxX, accuracy: 1, "trial \(trial), \(width)")
        } }
    }

    // MARK: When it works

    /// EK6: the draft character by character on the rail, no picker: `EN` is off, in its middle and on its edges, and the
    /// comma next to it does not get the touch; back at the sentences it is on again.
    func testEK6EnglishKeyIsOffWhileEditingCharacters() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for alignment in IOSZhuyinLayoutAlignment.allCases {
            let field = FakeHostField("前文")
            let (model, view) = try show(alignment: alignment, field: field, type: "rup wu0 u4")
            let window = try XCTUnwrap(window)
            window.windowScene = scene
            settle(view)
            XCTAssertFalse(isDisabled(try XCTUnwrap(find(Self.toEnglish, in: view))), "the sentences: on")
            model.inlineDraft.enterGrainEditing()
            settle(view)
            XCTAssertFalse(model.inlineDraft.isPicking)
            XCTAssertFalse(field.marked.isEmpty)
            let key = try XCTUnwrap(find(Self.toEnglish, in: view), "the key stays, dimmed")
            XCTAssertTrue(isDisabled(key))
            let before = (field.text, field.marked, field.writes, field.sends)
            func check(_ what: String) {
                XCTAssertEqual(model.activePage, .zhuyin, "\(alignment) \(what)")
                XCTAssertEqual(field.text, before.0, "\(alignment) \(what)")
                XCTAssertEqual(field.marked, before.1, "\(alignment) \(what)")
                XCTAssertEqual(field.writes, before.2, "\(alignment) \(what)")
                XCTAssertEqual(field.sends, before.3, "\(alignment) \(what)")
            }
            _ = key.accessibilityActivate()
            settle(view)
            check("VoiceOver")
            let row = bottomRow(in: view)
            XCTAssertEqual(row.dropFirst().first?.accessibilityLabel, Self.toEnglish)
            let frame = keycaps(row)[1]
            for point in [CGPoint(x: frame.midX, y: frame.midY), CGPoint(x: frame.minX - 1.6, y: frame.midY), CGPoint(x: frame.maxX + 1.6, y: frame.midY),
                          CGPoint(x: frame.maxX - 0.5, y: frame.midY), CGPoint(x: frame.midX, y: frame.minY - 2), CGPoint(x: frame.midX, y: frame.maxY + 1)] {
                try ScreenFinger.tap(point, in: window)
                check("\(point)")
            }
            model.inlineDraft.showSentenceCandidates()
            settle(view)
            XCTAssertFalse(isDisabled(try XCTUnwrap(find(Self.toEnglish, in: view))))
            try ScreenFinger.tap(CGPoint(x: frame.midX, y: frame.midY), in: window)
            XCTAssertEqual(model.activePage, .english, "positive control: the same touch works again")
            XCTAssertEqual(field.sends, before.3 + 1)
        }
    }

    /// EK7: `EN` while composing sends the draft once and changes the page, like `?123`; `注` comes back and sends nothing.
    func testEK7EnglishKeySendsTheDraftOnceAndChangesThePage() throws {
        for alignment in IOSZhuyinLayoutAlignment.allCases {
            let field = FakeHostField("前文")
            let (model, view) = try show(alignment: alignment, field: field, type: "rup wu0 u4")
            let draft = field.marked
            XCTAssertFalse(draft.isEmpty)
            let key = try XCTUnwrap(find(Self.toEnglish, in: view))
            XCTAssertGreaterThan(touchArea(key).minY, 200, "the key of the bottom row")
            XCTAssertTrue(key.accessibilityActivate())
            settle(view)
            XCTAssertEqual(model.activePage, .english)
            XCTAssertEqual(field.text, "前文" + draft)
            XCTAssertEqual(field.marked, "")
            XCTAssertEqual(field.sends, 1)
            let back = try XCTUnwrap(find(Self.toZhuyin, in: view))
            XCTAssertGreaterThan(touchArea(back).minY, 200)
            XCTAssertTrue(back.accessibilityActivate())
            settle(view)
            XCTAssertEqual(model.activePage, .zhuyin)
            XCTAssertEqual(field.text, "前文" + draft)
            XCTAssertEqual(field.sends, 1)
        }
    }

    /// EK8: a password field has no Zhuyin page: `注` is in the bottom row, dimmed, and does nothing.
    func testEK8ZhuyinKeyIsOffInAPasswordField() throws {
        let (model, view) = try show(.english)
        XCTAssertFalse(isDisabled(try XCTUnwrap(find(Self.toZhuyin, in: view))), "positive control")
        model.secureInputOverrideForTesting = true
        model.hostChanged()
        settle(view)
        XCTAssertTrue(model.isSecureInput)
        let key = try XCTUnwrap(find(Self.toZhuyin, in: view))
        XCTAssertGreaterThan(touchArea(key).minY, 200, "the key of the bottom row")
        XCTAssertTrue(isDisabled(key))
        _ = key.accessibilityActivate()
        settle(view)
        XCTAssertEqual(model.activePage, .english)
    }

    // MARK: Look, touch and VoiceOver

    /// EK9: the small digits on the keycaps.
    func testEK9DigitHintContrast() {
        for scheme in [ColorScheme.dark, .light] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(UIColor(GboardPalette(colorScheme: scheme).mutedHint).getRed(&r, green: &g, blue: &b, alpha: &a))
            let ground = WCAGContrast.RGB(hex: KeyboardColorTokens.keyBackground(dark: scheme == .dark))
            let ink = WCAGContrast.composite(.init(r: Double(r), g: Double(g), b: Double(b)), alpha: Double(a), over: ground)
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(ink, ground), 4.5, "\(scheme)")
        }
    }

    /// What the keyboard did after a touch.
    private enum Did: Equatable { case page(KeyboardPage), wrote(String), globe }
    private var globeTouches = 0
    @objc private func globeTouched() { globeTouches += 1 }

    /// What the keys of the bottom row do, from left to right.
    private func keysDo(_ page: KeyboardPage, globe: Bool) -> [Did] {
        var keys: [Did] = switch page {
        case .zhuyin: [.page(.symbols1), .page(.english), .wrote("，"), .wrote(" "), .wrote("。"), .wrote("\n")]
        case .english: [.page(.symbols1), .page(.zhuyin), .wrote(","), .wrote(" "), .wrote("."), .wrote("\n")]
        default: [.page(.zhuyin), .page(.english), .wrote(" "), .wrote("\n")]
        }
        // Behavior 1 and 6: right of the comma; on the pages of symbols between 注 and ABC.
        if globe { keys.insert(.globe, at: page == .zhuyin || page == .english ? 3 : 1) }
        return keys
    }

    /// Everything a real touch at `point` did. The page is the same again afterwards.
    private func touch(_ point: CGPoint, page: KeyboardPage, model: KeyboardModel, view: UIView, field: FakeHostField) throws -> [Did] {
        globeTouches = 0
        (field.before, field.after) = ("", "")
        // Each time: SwiftUI makes a new globe button when the page comes back.
        for case let button as UIButton in bottomRow(in: view, page: page) {
            button.addTarget(self, action: #selector(globeTouched), for: .touchDown)
        }
        try ScreenFinger.tap(point, in: XCTUnwrap(window))
        var did: [Did] = globeTouches > 0 ? [.globe] : []
        if !field.text.isEmpty { did.append(.wrote(field.text)) }
        if model.activePage != page {
            did.append(.page(model.activePage))
            model.switchPage(page)
            settle(view)
        }
        return did
    }

    /// EK10: the points of the next test are fixed and could miss a narrow place without a key. So the touch areas of every two
    /// neighbours are compared, the globe key too, and where the right one begins after the left one ends, a finger goes there.
    func testEK10NoPlaceBetweenTwoKeysIsWithoutAKey() throws {
        trials.setEnabled(.punctuationStays, false)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for alignment in IOSZhuyinLayoutAlignment.allCases { for globe in [false, true] {
            for page in [KeyboardPage.zhuyin, .english, .symbols1, .symbols2] { for width in [320] + Self.widths {
                let what = "\(alignment) \(page) \(width) globe \(globe)"
                let field = FakeHostField(), (model, view) = try show(page, width: width, globe: globe, alignment: alignment, field: field)
                try XCTUnwrap(window).windowScene = scene
                settle(view)
                // Read once: a page change makes new keys.
                let areas = bottomRow(in: view, page: page).map(touchArea), expected = keysDo(page, globe: globe)
                XCTAssertEqual(areas.count, expected.count, what)
                guard areas.count == expected.count else { continue }
                for index in areas.indices.dropLast() {
                    let end = areas[index].maxX, start = areas[index + 1].minX
                    // 0.000001: a difference in the last digits is no place.
                    guard start - end > 0.000001 else { continue }
                    let did = try touch(CGPoint(x: (end + start) / 2, y: areas[index].midY), page: page, model: model, view: view, field: field)
                    XCTAssertTrue(did == [expected[index]] || did == [expected[index + 1]], "\(what), keys \(index) and \(index + 1): one key takes the touch between \(end) and \(start), not \(did)")
                }
            } }
        } }
    }

    /// EK10: a real touch on every edge and in every gap of the bottom row reaches the nearest key and no other. Read from
    /// what happens, not from `hitTest`, which only tells that some view is there.
    func testEK10EveryTouchInTheBottomRowReachesTheNearestKey() throws {
        trials.setEnabled(.punctuationStays, false)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for alignment in IOSZhuyinLayoutAlignment.allCases { for globe in [false, true] {
            for (page, width) in [(KeyboardPage.zhuyin, 320), (.zhuyin, 375), (.zhuyin, 402), (.english, 320), (.english, 375), (.english, 402), (.symbols1, 320), (.symbols1, 375), (.symbols2, 320), (.symbols2, 375)] as [(KeyboardPage, CGFloat)] {
                let what = "\(alignment) \(page) \(width) globe \(globe)"
                let field = FakeHostField(), (model, view) = try show(page, width: width, globe: globe, alignment: alignment, field: field)
                let window = try XCTUnwrap(window)
                window.windowScene = scene
                settle(view)
                let nodes = bottomRow(in: view, page: page)
                let isSymbols = page == .symbols1 || page == .symbols2
                let row = keycaps(nodes, page: page, gap: isSymbols && alignment == .standard ? 5 : 4)
                let expected = keysDo(page, globe: globe)
                XCTAssertEqual(row.count, expected.count, what)
                guard row.count == expected.count else { continue }
                for key in row { XCTAssertGreaterThanOrEqual(min(key.width, key.height), 24, what) }
                let spec = specRow(page, width: width, globe: globe, alignment: alignment)
                checkTouchAreas(nodes, spec, alignment: alignment, scale: view.traitCollection.displayScale, what)
                /// The middle of the gap right of a key.
                func middle(_ index: Int) -> CGFloat { spec.keys[index].upperBound + spec.gap / 2 }

                func touch(_ x: CGFloat, _ y: CGFloat) throws -> [Did] {
                    try self.touch(CGPoint(x: x, y: y), page: page, model: model, view: view, field: field)
                }
                let y = row[0].midY, bottom = GboardKeyboardMetrics.totalHeight - 2
                // Behavior 10: from here on a touch belongs to its own key.
                let inside: CGFloat = alignment == .grid ? 0.5 : 0.4
                for (index, key) in spec.keys.enumerated() {
                    let want = [expected[index]], name = "\(what), key \(index)", centreX = (key.lowerBound + key.upperBound) / 2
                    let centre = try touch(centreX, y)
                    XCTAssertEqual(centre, want, "\(name): positive control")
                    guard centre == want else { return }
                    let left = index == 0 ? 1 : middle(index - 1) + inside
                    let right = index == row.count - 1 ? width - 1 : middle(index) - inside
                    for x in [left, key.lowerBound + 0.5, key.upperBound - 0.5, right] { XCTAssertEqual(try touch(x, y), want, "\(name): \(x)") }
                    for edge in [row[0].minY - 2, bottom] { XCTAssertEqual(try touch(centreX, edge), want, "\(name): height \(edge)") }
                    guard index + 1 < row.count else { continue }
                    let next = [expected[index + 1]]
                    guard alignment == .standard else {
                        // Nearer to the middle either key may take it, but one of them does. Every point is 0.001 pt to the right: at
                        // 375 pt the border of ABC and the spacebar is 113, and 112.9 + 0.1 gave a number between the end of ABC
                        // (112.99999999999999) and the start of the spacebar (113.0). That is a rounding error, no place for a finger.
                        for step in -4 ... 4 {
                            let did = try touch(middle(index) + CGFloat(step) / 10 + 0.001, y)
                            XCTAssertTrue(did == want || did == next, "\(name): one key takes the touch \(step)/10 pt from the middle of the gap, not \(did)")
                        }
                        continue
                    }
                    // Every size is a whole number, so the middle is a whole or a half number and exact. Beside the globe key also
                    // inside the first pixel.
                    for past in (want + next).contains(.globe) ? [0, 0.001, 0.1, 0.2, 0.3] : [0, 0.001] as [CGFloat] {
                        XCTAssertEqual(try touch(middle(index) + past, y), next, "\(name): the middle of the gap belongs to the key on the right, \(past)")
                    }
                }
            }
        } }
    }

    /// EK11: what VoiceOver says, in the order of the screen.
    func testEK11VoiceOverNamesAndOrder() throws {
        for (page, name) in [(KeyboardPage.zhuyin, Self.toEnglish), (.english, Self.toZhuyin)] {
            for alignment in IOSZhuyinLayoutAlignment.allCases {
                let (_, view) = try show(page, alignment: alignment)
                let row = bottomRow(in: view, page: page)
                XCTAssertEqual(row.prefix(2).map(\.accessibilityLabel), ["切換到數字符號", name], "\(page) \(alignment)")
                XCTAssertTrue(row.prefix(2).allSatisfy { $0.accessibilityTraits.contains(.button) })
                let marks = page == .zhuyin ? ["，", "空白", "。"] : [",", "space", "."]
                XCTAssertEqual(row.dropFirst(2).prefix(3).map(\.accessibilityLabel), marks, "\(page) \(alignment)")
                XCTAssertTrue(row.dropFirst(2).allSatisfy { $0.accessibilityTraits.contains(.button) }, "\(page) \(alignment)")
                let bottom = nodes(in: view).filter { touchArea($0).midY > GboardKeyboardMetrics.totalHeight - 45 }.compactMap(\.accessibilityLabel)
                for label in ["切換到數字符號", name] + marks { XCTAssertEqual(bottom.filter { $0 == label }.count, 1, "\(page) \(alignment): \(label) is one element") }
                let spoken = nodes(in: view).compactMap(\.accessibilityLabel)
                let order = ["切換到數字符號", name, page == .zhuyin ? "，" : ","].map { label in spoken.lastIndex(of: label) ?? -1 }
                XCTAssertEqual(order, order.sorted(), "\(page) \(alignment)")
                let (_, withGlobe) = try show(page, globe: true, alignment: alignment)
                XCTAssertNotNil(find("切換系統鍵盤", in: withGlobe))
            }
        }
    }

    // MARK: The order of the tap

    /// The finger goes down on the Zhuyin key `ch` and stays.
    private func hold(_ ch: Character, in view: UIView) throws { keep.append(try LetterFinger(on: ch, in: view)) }

    /// EK15: the left thumb is still on a letter when the right one taps `EN`: the letter goes into the draft first.
    func testEK15AHeldLetterGoesInBeforeThePageChanges() throws {
        let whole = FakeHostField()
        _ = try show(field: whole, type: "ji3")
        let expected = whole.marked
        let field = FakeHostField()
        let (model, view) = try show(field: field, type: "ji")
        try hold("3", in: view)
        XCTAssertEqual(model.bridge?.session.buffer, "ji", "positive control: the letter is not in yet")
        XCTAssertTrue(try XCTUnwrap(find(Self.toEnglish, in: view)).accessibilityActivate())
        settle(view)
        XCTAssertEqual(model.activePage, .english)
        XCTAssertEqual(field.text, expected)
        XCTAssertEqual(field.sends, 1)
        XCTAssertEqual(model.bridge?.session.buffer, "")
    }

    /// EK15: the field is away and the letter waits for it: the page does not overtake it.
    func testEK15ThePageDoesNotOvertakeALetterThatWaits() throws {
        let field = FakeHostField(), own = field.id
        let (model, view) = try show(field: field)
        model.hostChanged()
        field.id = nil
        model.hostChanged()
        try hold("j", in: view)
        XCTAssertTrue(try XCTUnwrap(find(Self.toEnglish, in: view)).accessibilityActivate())
        XCTAssertEqual(model.activePage, .zhuyin, "the letter was typed on this page")
        field.id = own
        model.hostChanged()
        XCTAssertEqual(model.bridge?.session.buffer, "j")
        XCTAssertEqual(model.activePage, .zhuyin)
        XCTAssertEqual(field.sends, 0)
        settle(view)
        XCTAssertTrue(try XCTUnwrap(find(Self.toEnglish, in: view)).accessibilityActivate())
        XCTAssertEqual(model.activePage, .english)
        XCTAssertEqual(field.sends, 1)
    }

    /// EK16: both ways out of the smileys show the page they were opened from, and say so.
    func testEK16TheSmileysReturnToTheirPage() throws {
        let pages: [(KeyboardPage, String)] = [(.zhuyin, "回到注音鍵盤"), (.english, "回到英文鍵盤"),
                                               (.symbols1, "回到數字符號"), (.symbols2, "回到數字符號")]
        for (page, label) in pages {
            let (model, view) = try show(page)
            for index in 0 ..< 2 {
                model.toggleEmojiPanel()
                settle(view)
                XCTAssertTrue(model.isEmojiPanelOpen)
                let ways = nodes(in: view).filter { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button) }
                XCTAssertGreaterThanOrEqual(ways.count, 2, "\(page): on the rail and in the panel")
                guard ways.count >= 2 else { return }
                XCTAssertTrue((index == 0 ? ways[0] : ways[ways.count - 1]).accessibilityActivate())
                settle(view)
                XCTAssertFalse(model.isEmojiPanelOpen, "\(page)")
                XCTAssertEqual(model.activePage, page)
            }
        }
    }

    /// EK17: made-up calibration data stays as it is while the layout and the page change.
    func testEK17CalibrationSurvivesTheOtherLayout() throws {
        let variant = settings.spatialCalibrationVariant, old = settings.readGripCalibrationSnapshot()
        let layersKey = IOSKey2TextSettings.Keys.hierarchicalCalibrationRecord, oldLayers = IOSAppGroup.defaults.object(forKey: layersKey)
        var made = HierarchicalSpatialCalibrator()
        let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402)
        let layout = HSBKeyLayout(keys: keys, gridWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: 402))
        for _ in 0 ..< 12 {
            made.observe(try XCTUnwrap(made.observation(rawX: keys[13].frame.midX + 3, rawY: keys[13].frame.midY + 8, keyIndex: 13,
                                                        layout: layout, isSecureInput: false)), isSecureInput: false)
        }
        defer {
            IOSAppGroup.defaults.set(oldLayers, forKey: layersKey)
            settings.spatialCalibrationVariant = variant
            settings.writeGripCalibrationSnapshot(old)
        }
        for tried in [SpatialCalibrationVariant.twoZone, .hierarchical] {
            settings.spatialCalibrationVariant = tried
            settings.writeGripCalibrationSnapshot(.init(leftDx: 0.1, leftDy: 0.05, rightDx: -0.1, rightDy: 0.04, leftCount: 40, rightCount: 40))
            XCTAssertTrue(settings.writeHierarchicalCalibration(made))
            XCTAssertNotEqual(settings.readHierarchicalCalibrationSnapshot(), .empty, "positive control")
            let stored = settings.readGripCalibrationSnapshot(), layers = settings.readHierarchicalCalibrationSnapshot()
            for alignment in [IOSZhuyinLayoutAlignment.standard, .grid, .standard, .grid] {
                let (model, view) = try show(alignment: alignment)
                let before = model.spatialCalibrator.twoZone.snapshot
                XCTAssertEqual(before.leftCount, 40, "\(tried) \(alignment): restored")
                for label in [Self.toEnglish, Self.toZhuyin] {
                    XCTAssertTrue(try XCTUnwrap(find(label, in: view)).accessibilityActivate())
                    settle(view)
                }
                XCTAssertEqual(model.spatialCalibrator.twoZone.snapshot, before, "\(tried) \(alignment)")
                XCTAssertEqual(settings.readGripCalibrationSnapshot(), stored, "\(tried) \(alignment)")
                XCTAssertEqual(settings.readHierarchicalCalibrationSnapshot(), layers, "\(tried) \(alignment)")
            }
        }
    }

    /// The four letter rows, their frames and the three likeliest keys of a touch as they were before Spec 080, written out
    /// here from the numbers and without the code of the keyboard.
    private static func likeliest(x: Double, y: Double, width: Double, grid: Bool) -> [(key: Character, p: Double)] {
        let unit = (width - 46) / 11, pitch = unit + 4
        var keys: [(key: Character, half: Double)] = []
        for (row, letters) in ["1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./"].enumerated() {
            let inset = !grid && (row == 1 || row == 2) ? pitch / 2 : 0
            for (column, key) in letters.enumerated() {
                let dx = (x - (inset + Double(column) * pitch + unit / 2)) / (0.35 * unit)
                let dy = (y - (Double(row) * 45 + 19)) / (0.38 * 38)
                keys.append((key, (dx * dx + dy * dy) / 2))
            }
        }
        let top = keys.sorted { $0.half < $1.half }.prefix(3), sum = top.reduce(0) { $0 + exp(-$1.half) }
        return top.map { ($0.key, exp(-$0.half) / sum) }
    }

    /// EK18: the model reads the same three keys and probabilities for a touch as before, down to the last point above the
    /// bottom row, and a touch on a key always has that key among them.
    func testEK18TheLettersReadTouchesAsBefore() throws {
        _ = try requireBundledKey2TextV4()
        let old = (settings.spatialCalibrationVariant, settings.readGripCalibrationSnapshot(), settings.softKeyMixEnabled)
        defer {
            settings.spatialCalibrationVariant = old.0
            settings.writeGripCalibrationSnapshot(old.1)
            settings.softKeyMixEnabled = old.2
        }
        settings.spatialCalibrationVariant = .twoZone
        settings.writeGripCalibrationSnapshot(.init(leftDx: 0, leftDy: 0, rightDx: 0, rightDy: 0, leftCount: 0, rightCount: 0))
        settings.softKeyMixEnabled = true
        settings.key2textEnabled = true
        KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        KeyboardModel.key2TextEngine.prewarmIfNeeded()
        let rows = ["1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./"].map(Array.init)
        // Never the exact middle of a key or of a gap: two keys tie there and either may come first.
        let across = [-0.49, -0.21, 0.07, 0.33, 0.48], down = [0.4, 12.3, 20.1, 31.7, 37.9]
        for alignment in IOSZhuyinLayoutAlignment.allCases { for width in Self.widths {
            let what = "\(alignment) \(width)", grid = alignment == .grid
            let (model, view) = try show(width: width, alignment: alignment)
            let end = Date().addingTimeInterval(30)
            while !model.isSoftKeyMixActive, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(model.isSoftKeyMixActive, "\(what): positive control: the model reads touches")
            settle(view)
            let layer = try XCTUnwrap(LetterFinger.layer(in: view)), resolve = try XCTUnwrap(layer.resolveChar)
            // The layer that takes the touches of the letters is where it was; the bottom row starts below it.
            let frame = layer.convert(layer.bounds, to: view)
            XCTAssertEqual(frame.minX, 3, accuracy: 0.6, what)
            XCTAssertEqual(frame.width, width - 6, accuracy: 0.6, what)
            XCTAssertEqual(frame.height, 173, accuracy: 0.6, what)
            let top = GboardKeyboardMetrics.totalHeight - GboardKeyboardMetrics.bottomPadding - 38 - 7 - 173
            XCTAssertEqual(frame.minY, top, accuracy: 0.6, what)
            let unit = (Double(width) - 46) / 11, pitch = unit + 4
            for (row, letters) in rows.enumerated() { for (column, letter) in letters.enumerated() {
                let inset = !grid && (row == 1 || row == 2) ? pitch / 2 : 0
                let middle = inset + Double(column) * pitch + unit / 2
                for dx in across { for dy in down {
                    let x = middle + dx * unit, y = Double(row) * 45 + dy
                    let soft = try XCTUnwrap(resolve(x, y)?.softKey, "\(what) \(letter)")
                    let before = Self.likeliest(x: x, y: y, width: Double(width), grid: grid)
                    XCTAssertTrue(soft.keys.contains(letter), "\(what): \(letter) at \(dx), \(dy): \(soft.keys)")
                    XCTAssertEqual(soft.keys, before.map(\.key), "\(what): \(letter) at \(dx), \(dy)")
                    for (now, then) in zip(soft.probabilities, before) { XCTAssertEqual(Double(now), then.p, accuracy: 1e-4, "\(what): \(letter)") }
                } }
            } }
        } }
    }
}
