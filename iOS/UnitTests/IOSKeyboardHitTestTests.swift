import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

final class IOSKeyboardHitTestTests: XCTestCase {
    private final class Made {
        weak var model: KeyboardModel?
        init(_ model: KeyboardModel) { self.model = model }
    }
    private var made: [Made] = []

    @MainActor
    private func makeModel(_ controller: KeyboardViewController) -> KeyboardModel {
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier())
        made.append(Made(model))
        return model
    }

    /// The keyboard of a closed window goes only when the objects of the test are let go and the run loop turns. A model that is
    /// still there would be freed in the middle of a later test that counts models (Spec 053 MF10). The count alone is not
    /// enough: an older model that goes at the same time would hide one of this test.
    override func invokeTest() {
        let before = IOSMemoryFlightRecorder.shared.counters.liveModels
        autoreleasepool { super.invokeTest() }
        func left() -> Int { autoreleasepool { made.filter { $0.model != nil }.count } }
        let end = Date().addingTimeInterval(3)
        while left() > 0 || IOSMemoryFlightRecorder.shared.counters.liveModels > before, Date() < end {
            autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        }
        XCTAssertEqual(left(), 0, "a keyboard model of this test is still there")
        XCTAssertLessThanOrEqual(IOSMemoryFlightRecorder.shared.counters.liveModels, before, "this test leaves a keyboard model")
    }

    @MainActor
    func testIV74TransparentKeyboardCapturesKeyCentersAndGaps() throws {
        let width: CGFloat = 414
        let controller = KeyboardViewController()
        let model = makeModel(controller)
        model.activePage = .zhuyin
        let host = UIHostingController(rootView: KeyboardView(model: model, controller: nil))
        host.view.backgroundColor = .clear
        let keyboardHeight = GboardKeyboardMetrics.totalHeight
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        let root = UIViewController()
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboardHeight)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()

        func capture(in view: UIView) -> MultiTouchCaptureUIView? {
            if let capture = view as? MultiTouchCaptureUIView { return capture }
            for child in view.subviews {
                if let capture = capture(in: child) { return capture }
            }
            return nil
        }

        let surface = try XCTUnwrap(capture(in: host.view))
        let frame = surface.convert(surface.bounds, to: window)
        XCTAssertEqual(frame.width, GboardKeyboardMetrics.usableWidth(forKeyboardWidth: width), accuracy: 1)
        XCTAssertEqual(frame.height, GboardKeyboardMetrics.fourRowGridHeight, accuracy: 1)
        XCTAssertEqual(surface.backgroundColor?.cgColor.alpha ?? 0, 1.0 / 255.0, accuracy: 0.0001)
        XCTAssertEqual(surface.alpha, 1)
        XCTAssertFalse(surface.isOpaque)
        XCTAssertTrue(surface.isMultipleTouchEnabled)
        XCTAssertFalse(surface.isAccessibilityElement)
        XCTAssertTrue(surface.accessibilityElementsHidden)

        func assertCapture(x: Double, y: Double, file: StaticString = #filePath, line: UInt = #line) {
            let point = surface.convert(CGPoint(x: x, y: y), to: window)
            XCTAssertTrue(window.hitTest(point, with: nil) === surface, "point: \(point)", file: file, line: line)
        }

        let keys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: model.zhuyinLayoutAlignment)
        XCTAssertEqual(keys.count, 41)
        for key in keys {
            assertCapture(x: key.frame.midX, y: key.frame.midY)
        }
        for (left, right) in zip(keys, keys.dropFirst()) where left.frame.minY == right.frame.minY {
            assertCapture(x: (left.frame.maxX + right.frame.minX) / 2, y: left.frame.midY)
        }
        for row in 1..<4 {
            let boundary = CGFloat(row) * (GboardKeyboardMetrics.keyHeight + GboardKeyboardMetrics.rowSpacing)
            assertCapture(x: Double(frame.width / 2), y: Double(boundary - GboardKeyboardMetrics.rowSpacing / 2))
        }

        let row = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: width, showGlobe: true)
        let globeStart = row.symbolsWidth + row.languageWidth + row.commaWidth + 3 * row.spacing
        let y = frame.maxY + GboardKeyboardMetrics.rowSpacing + GboardKeyboardMetrics.keyHeight / 2
        let controlCenters = [
            globeStart + row.globeWidth / 2,
            globeStart + row.globeWidth + row.spacing + row.spacebarWidth / 2,
            frame.width - row.returnWidth / 2,
        ]
        for x in controlCenters {
            let point = CGPoint(x: frame.minX + x, y: y)
            XCTAssertTrue(window.bounds.contains(point), "control \(point), window \(window.bounds), capture \(frame)")
            XCTAssertFalse(frame.contains(point))
            XCTAssertFalse(window.hitTest(point, with: nil) is MultiTouchCaptureUIView)
        }
    }

    /// Spec 037 IV74 / Spec 069 SH12: right toolColumn (5 buttons), unselected left readingColumn rows,
    /// and editable top sentence grains must carry the same invisible 1/255 black hit-fill as the typing
    /// capture layer so every button's four inner corners and center hit-test to itself and render non-zero alpha.
    ///
    /// Simulator limitation: iOS Simulator does not run the iOS 27.3 remote-keyboard compositor that drops
    /// touches on alpha-0 regions, so this test verifies both `UIWindow.hitTest` AND rendered RGBA pixel alpha
    /// (`>= 1` and `<= 2` at unfilled inner corners) to fail immediately if the 1/255 fill is removed.
    @MainActor
    func testIV74PickerToolReadingAndGrainHitAreasHaveNonZeroTransparentFill() throws {
        _ = try requireBundledKey2TextV4()
        let width: CGFloat = 402
        let keyboardHeight = GboardKeyboardMetrics.totalHeight
        let settings = IOSKey2TextSettings()
        let trials = GboardTrialSettings()
        let savedK2T = settings.key2textEnabled
        let savedSeg = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        settings.key2textEnabled = true
        trials.setEnabled(.segmentPrefixCommit, true)
        KeyboardViewController.resetAttachedControllersForTesting()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.key2textEnabled = savedK2T
            IOSAppGroup.defaults.set(savedSeg, forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        }

        let field = FakeHostField()
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        let model = makeModel(controller)
        model.switchPage(.zhuyin)
        // 「之前的東西在那沒有上線」: opens Spec 069 paged picker with >1 page, near readings, and multiple grains.
        let keys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04"
        for ch in keys { model.press(ch == " " ? .space : .char(ch)) }
        KeyboardModel.key2TextEngine.cancelPending()
        _ = model.bridge?.insertGenerated(["之前的東西在那沒有上線", "之前的東西在那沒有上限"],
                                          ifBuffer: model.bridge?.session.key2TextInput ?? "")
        model.update()
        model.inlineDraft.expand()
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertNotNil(model.inlineDraft.picker.target)
        XCTAssertGreaterThan(model.inlineDraft.picker.pageCount, 1, "positive control: nextPage is active")
        XCTAssertGreaterThan(model.inlineDraft.readings.count, 1, "positive control: unselected near readings exist")
        XCTAssertGreaterThan(model.inlineDraft.tokens.count, 2, "positive control: multiple top grains exist")

        let host = UIHostingController(rootView: KeyboardView(model: model, controller: controller,
                                                              opaqueKeyboardCompatibility: false))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        window.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboardHeight)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()

        // Render host.view into a native-scale 16-bit RGBA bitmap with a fully transparent background so
        // 1/255 (~257/65535) is never lost to 8-bit 3x->1x downsampling while alpha=0 stays strictly 0.
        let renderSize = CGSize(width: ceil(host.view.bounds.width), height: ceil(host.view.bounds.height))
        let renderScale = max(1, host.traitCollection.displayScale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = renderScale
        format.opaque = false
        format.preferredRange = .extended
        let rendered = UIGraphicsImageRenderer(size: renderSize, format: format).image { _ in
            host.view.drawHierarchy(in: CGRect(origin: .zero, size: renderSize), afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(rendered.cgImage)
        let imgWidth = cgImage.width
        let imgHeight = cgImage.height
        let bytesPerRow = imgWidth * 8 // 4 x UInt16
        var pixels = [UInt16](repeating: 0, count: imgWidth * imgHeight * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let ctx = CGContext(data: &pixels, width: imgWidth, height: imgHeight, bitsPerComponent: 16,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return XCTFail("failed to create 16-bit RGBA context")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: imgWidth, height: imgHeight))

        /// Rendered alpha normalized to 0...255 (exact 0 for transparent; ~1.0 for 1/255 fill).
        func alpha255(atWindowPoint pt: CGPoint) -> Double {
            let local = host.view.convert(pt, from: window)
            let px = min(max(Int((local.x * renderScale).rounded(.down)), 0), imgWidth - 1)
            let py = min(max(Int((local.y * renderScale).rounded(.down)), 0), imgHeight - 1)
            let raw = pixels[(py * imgWidth + px) * 4 + 3]
            return Double(raw) / 65535.0 * 255.0
        }

        func samplePoints(in rect: CGRect, inset: CGFloat = 3) -> [(String, CGPoint)] {
            [
                ("topLeft", CGPoint(x: rect.minX + inset, y: rect.minY + inset)),
                ("topRight", CGPoint(x: rect.maxX - inset, y: rect.minY + inset)),
                ("bottomLeft", CGPoint(x: rect.minX + inset, y: rect.maxY - inset)),
                ("bottomRight", CGPoint(x: rect.maxX - inset, y: rect.maxY - inset)),
                ("center", CGPoint(x: rect.midX, y: rect.midY)),
            ]
        }

        // 1. Top sentence grains (UIKit DraftGrainControl): hitTest must return the grain itself AND alpha >= 0.5/255.
        func collectGrains(in view: UIView) -> [DraftGrainControl] {
            var out: [DraftGrainControl] = []
            if let grain = view as? DraftGrainControl { out.append(grain) }
            for sub in view.subviews { out.append(contentsOf: collectGrains(in: sub)) }
            return out
        }
        let visibleEditableGrains = collectGrains(in: host.view).filter {
            $0.token.isEditable && $0.isDrawn && $0.bounds.width > 0
                && host.view.bounds.contains(host.view.convert($0.bounds, from: $0))
        }
        XCTAssertGreaterThanOrEqual(visibleEditableGrains.count, 2, "positive control: visible editable grains exist")
        let unselectedGrains = visibleEditableGrains.filter { !$0.isSelectedGrain }
        XCTAssertFalse(unselectedGrains.isEmpty, "positive control: unselected top grains exist")

        for grain in visibleEditableGrains {
            XCTAssertEqual(grain.backgroundColor?.cgColor.alpha ?? 0, 1.0 / 255.0, accuracy: 0.0001,
                           "grain \(grain.index) must carry 1/255 hit fill")
            let rect = grain.convert(grain.bounds, to: window)
            for (corner, pt) in samplePoints(in: rect, inset: 2) {
                XCTAssertTrue(window.hitTest(pt, with: nil) === grain,
                              "grain \(grain.index) \(corner) at \(pt) must hit itself")
                let a = alpha255(atWindowPoint: pt)
                XCTAssertGreaterThanOrEqual(a, 0.5, "grain \(grain.index) \(corner) rendered alpha must be non-zero (fails if 1/255 fill removed)")
                if !grain.isSelectedGrain, corner != "center" {
                    XCTAssertLessThanOrEqual(a, 2.5, "unselected grain \(grain.index) \(corner) must remain visually invisible (alpha <= 2.5/255)")
                }
            }
        }

        // 2. Right toolColumn (all 5 buttons: previousPage, nextPage, stepBack, onlyCharacters, confirm).
        let gridTop = host.view.convert(CGPoint(x: 0, y: GboardKeyboardMetrics.candidateBarHeight), to: window).y
        let toolW = InlineHomophoneGridView.toolSize.width
        let toolH = InlineHomophoneGridView.toolSize.height
        let toolX = host.view.convert(CGPoint(x: host.view.bounds.width - toolW, y: 0), to: window).x
        let toolNames = ["previousPage", "nextPage", "stepBack", "onlyCharacters", "confirm"]
        let toolRects = (0..<5).map { idx in
            CGRect(x: toolX, y: gridTop + CGFloat(idx) * toolH, width: toolW, height: toolH)
        }
        for (idx, rect) in toolRects.enumerated() {
            for (corner, pt) in samplePoints(in: rect, inset: 5) {
                // Must lie exclusively inside its own rect (never a sibling tool button).
                let matchingIndices = toolRects.indices.filter { toolRects[$0].contains(pt) }
                XCTAssertEqual(matchingIndices, [idx], "tool \(toolNames[idx]) \(corner) must belong exclusively to itself")
                let hit = window.hitTest(pt, with: nil)
                XCTAssertNotNil(hit, "tool \(toolNames[idx]) \(corner) must hit a view")
                XCTAssertTrue(hit?.isDescendant(of: host.view) == true,
                              "tool \(toolNames[idx]) \(corner) must hit inside keyboard host view")
                let a = alpha255(atWindowPoint: pt)
                XCTAssertGreaterThanOrEqual(a, 0.5, "tool \(toolNames[idx]) \(corner) rendered alpha must be non-zero (fails if 1/255 fill removed)")
                // 「確認」 has a fill of its own (Spec 069 SH21).
                if corner != "center", toolNames[idx] != "confirm" {
                    XCTAssertLessThanOrEqual(a, 2.5, "tool \(toolNames[idx]) \(corner) must remain visually invisible (alpha <= 2.5/255)")
                }
            }
        }

        // 3. Left readingColumn unselected rows.
        let readingW = InlineHomophoneGridView.readingSize.width
        let readingH = InlineHomophoneGridView.readingSize.height
        let readingX = host.view.convert(CGPoint(x: 0, y: 0), to: window).x
        let visibleReadingCount = min(5, model.inlineDraft.readings.count)
        let readingRects = (0..<visibleReadingCount).map { idx in
            CGRect(x: readingX, y: gridTop + CGFloat(idx) * readingH, width: readingW, height: readingH)
        }
        var checkedUnselectedReading = 0
        for (idx, rect) in readingRects.enumerated() {
            let isSelected = model.inlineDraft.readings[idx].keys == model.inlineDraft.selectedReadingKeys
            for (corner, pt) in samplePoints(in: rect, inset: 5) {
                let matchingIndices = readingRects.indices.filter { readingRects[$0].contains(pt) }
                XCTAssertEqual(matchingIndices, [idx], "reading \(idx) \(corner) must belong exclusively to itself")
                let hit = window.hitTest(pt, with: nil)
                XCTAssertTrue(hit?.isDescendant(of: host.view) == true,
                              "reading \(idx) \(corner) must hit inside keyboard host view")
                let a = alpha255(atWindowPoint: pt)
                XCTAssertGreaterThanOrEqual(a, 0.5, "reading \(idx) \(corner) rendered alpha must be non-zero (fails if 1/255 fill removed)")
                if !isSelected, corner != "center" {
                    XCTAssertLessThanOrEqual(a, 2.5, "unselected reading \(idx) \(corner) must remain visually invisible (alpha <= 2.5/255)")
                }
            }
            if !isSelected { checkedUnselectedReading += 1 }
        }
        XCTAssertGreaterThanOrEqual(checkedUnselectedReading, 1, "positive control: verified >= 1 unselected reading row")

        // 4. Opaque mode (1.1 default) must also keep all 5 tools, reading rows, and top grains hit-testable
        // at every inner corner and center.
        let opaqueHost = UIHostingController(rootView: KeyboardView(model: model, controller: controller,
                                                                    opaqueKeyboardCompatibility: true))
        opaqueHost.safeAreaRegions = []
        opaqueHost.view.backgroundColor = .clear
        opaqueHost.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboardHeight)
        root.addChild(opaqueHost)
        root.view.addSubview(opaqueHost.view)
        opaqueHost.didMove(toParent: root)
        window.layoutIfNeeded()
        opaqueHost.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let opaqueGrains = collectGrains(in: opaqueHost.view).filter {
            $0.token.isEditable && $0.isDrawn && $0.bounds.width > 0
                && opaqueHost.view.bounds.contains(opaqueHost.view.convert($0.bounds, from: $0))
        }
        XCTAssertGreaterThanOrEqual(opaqueGrains.count, 2)
        for grain in opaqueGrains {
            let rect = grain.convert(grain.bounds, to: window)
            for (corner, pt) in samplePoints(in: rect, inset: 2) {
                XCTAssertTrue(window.hitTest(pt, with: nil) === grain, "opaque grain \(grain.index) \(corner) must hit itself")
            }
        }
        for (idx, rect) in toolRects.enumerated() {
            for (corner, pt) in samplePoints(in: rect, inset: 5) {
                XCTAssertTrue(window.hitTest(pt, with: nil)?.isDescendant(of: opaqueHost.view) == true,
                              "opaque tool \(toolNames[idx]) \(corner) must hit inside keyboard")
            }
        }
        for (idx, rect) in readingRects.enumerated() {
            for (corner, pt) in samplePoints(in: rect, inset: 5) {
                XCTAssertTrue(window.hitTest(pt, with: nil)?.isDescendant(of: opaqueHost.view) == true,
                              "opaque reading \(idx) \(corner) must hit inside keyboard")
            }
        }
        opaqueHost.willMove(toParent: nil)
        opaqueHost.view.removeFromSuperview()
        opaqueHost.removeFromParent()

        // Optional screenshot capture for owner visual inspection (light & dark x typing/picker/voice, opaque default).
        if let outDir = ProcessInfo.processInfo.environment["TAIPO_IV74_SCREENSHOT_DIR"], !outDir.isEmpty {
            let dirURL = URL(fileURLWithPath: outDir)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let snapScale: CGFloat = 3
            func snap(_ view: some View, style: UIUserInterfaceStyle, name: String) throws {
                let scheme: ColorScheme = (style == .dark) ? .dark : .light
                window.overrideUserInterfaceStyle = style
                root.overrideUserInterfaceStyle = style
                let hc = UIHostingController(rootView: view.environment(\.colorScheme, scheme))
                hc.safeAreaRegions = []
                hc.overrideUserInterfaceStyle = style
                hc.view.backgroundColor = .clear
                hc.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboardHeight)
                root.addChild(hc)
                root.view.addSubview(hc.view)
                hc.didMove(toParent: root)
                defer {
                    hc.willMove(toParent: nil)
                    hc.view.removeFromSuperview()
                    hc.removeFromParent()
                }
                window.layoutIfNeeded()
                hc.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                let fmt = UIGraphicsImageRendererFormat()
                fmt.scale = snapScale
                fmt.opaque = true
                let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: keyboardHeight), format: fmt).image { _ in
                    hc.view.drawHierarchy(in: CGRect(x: 0, y: 0, width: width, height: keyboardHeight), afterScreenUpdates: true)
                }
                let png = try XCTUnwrap(img.pngData())
                XCTAssertGreaterThan(png.count, 15_000, "screenshot \(name) must not be blank")
                try png.write(to: dirURL.appendingPathComponent(name))
            }

            // 1) Picker (already open on `model`)
            for (style, tag) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
                try snap(KeyboardView(model: model, controller: controller, opaqueKeyboardCompatibility: true),
                         style: style, name: "picker-\(tag).png")
            }

            // 2) Typing page (idle Zhuyin keyboard)
            let typingModel = makeModel(controller)
            typingModel.switchPage(.zhuyin)
            for (style, tag) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
                try snap(KeyboardView(model: typingModel, controller: controller, opaqueKeyboardCompatibility: true),
                         style: style, name: "typing-\(tag).png")
            }

            // 3) Voice panel (in-keyboard recording controls on opaque keyboard canvas)
            for (style, tag) in [(UIUserInterfaceStyle.light, "light"), (.dark, "dark")] {
                let dark = (style == .dark)
                let voiceCanvas = Color(hex: KeyboardColorTokens.voiceAppCanvas(dark: dark, increasedContrast: false))
                let voiceView = VoiceRecordingControls(
                    placement: .keyboard, recognizing: false, elapsedSeconds: 12, level: 0.45,
                    preview: "", cancel: {}, finish: {}
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(voiceCanvas)
                .frame(width: width, height: keyboardHeight)
                try snap(voiceView, style: style, name: "voice-\(tag).png")
            }
        }
    }

    /// R4 single-source picker verification: verifies real SwiftUI-laid-out frames, shared boundary ownership
    /// between adjacent right-column tools and left-column readings, candidate-cell all-4-corners + center hit fill,
    /// and actual page turn (`gridNextPage` -> page 1, `gridPreviousPage` -> page 0), disabled state enforcement,
    /// `gridOnlyCharacters` toggle, and reading switch (`nearReading-1`) through the trigger of the
    /// real `Button` in `gridActionButton` (emptying its action, or `use(tool)`, fails this test).
    ///
    /// Simulator boundary: iOS Simulator does not run the iOS 27.3 on-device remote-keyboard compositor, so this
    /// test cannot prove on-device remote-keyboard alpha compositing behavior; it guards real frames, pixel alpha
    /// (`1/255`), `UIWindow.hitTest`, and what the real buttons do when triggered. It sends no touch.
    @MainActor
    func testR3PickerToolRealFramesPageTurnReadingSwitchAndCandidateCornerFill() throws {
        _ = try requireBundledKey2TextV4()
        let width: CGFloat = 402
        let keyboardHeight = GboardKeyboardMetrics.totalHeight
        let settings = IOSKey2TextSettings()
        let trials = GboardTrialSettings()
        let savedK2T = settings.key2textEnabled
        let savedSeg = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        settings.key2textEnabled = true
        trials.setEnabled(.segmentPrefixCommit, true)
        KeyboardViewController.resetAttachedControllersForTesting()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.key2textEnabled = savedK2T
            IOSAppGroup.defaults.set(savedSeg, forKey: GboardTrialFeature.segmentPrefixCommit.defaultsKey)
        }

        let field = FakeHostField()
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        let model = makeModel(controller)
        model.switchPage(.zhuyin)
        let keys = "5 fu062k72j/ vu y94s84ao6u.3g;4vu04"
        for ch in keys { model.press(ch == " " ? .space : .char(ch)) }
        KeyboardModel.key2TextEngine.cancelPending()
        _ = model.bridge?.insertGenerated(["之前的東西在那沒有上線", "之前的東西在那沒有上限"],
                                          ifBuffer: model.bridge?.session.key2TextInput ?? "")
        model.update()
        model.inlineDraft.expand()
        XCTAssertTrue(model.inlineDraft.isPicking)
        XCTAssertGreaterThan(model.inlineDraft.picker.pageCount, 1)
        XCTAssertGreaterThan(model.inlineDraft.readings.count, 1)

        struct ObservedButton {
            var frame: CGRect
            var enabled: Bool
            var action: () -> Void
        }
        var buttons: [String: ObservedButton] = [:]
        InlineHomophoneGridView.buttonObserverForTesting = { id, frame, enabled, action in
            buttons[id] = ObservedButton(frame: frame, enabled: enabled, action: action)
        }
        defer { InlineHomophoneGridView.buttonObserverForTesting = nil }

        let host = UIHostingController(rootView: KeyboardView(model: model, controller: controller,
                                                              opaqueKeyboardCompatibility: false))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 600))
        window.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: keyboardHeight)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()

        // 1. Real SwiftUI-laid-out frames for all 5 right-column tools: non-overlapping + adjacent boundary ownership.
        let toolIDs = ["gridPreviousPage", "gridNextPage", "gridDelete", "gridOnlyCharacters", "gridConfirm"]
        let toolFrames = try toolIDs.map { try XCTUnwrap(buttons[$0], "missing tool button \($0)").frame }
        for (idx, frame) in toolFrames.enumerated() {
            XCTAssertEqual(frame.width, InlineHomophoneGridView.toolSize.width, accuracy: 1.5,
                           "\(toolIDs[idx]) real frame width")
            XCTAssertEqual(frame.height, InlineHomophoneGridView.toolSize.height, accuracy: 1.5,
                           "\(toolIDs[idx]) real frame height")
        }

        // Render host.view into a native-scale 16-bit RGBA bitmap to verify pixel alpha at real boundaries & outer corners.
        let renderSize = CGSize(width: ceil(host.view.bounds.width), height: ceil(host.view.bounds.height))
        let renderScale = max(1, host.traitCollection.displayScale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = renderScale
        format.opaque = false
        format.preferredRange = .extended
        let rendered = UIGraphicsImageRenderer(size: renderSize, format: format).image { _ in
            host.view.drawHierarchy(in: CGRect(origin: .zero, size: renderSize), afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(rendered.cgImage)
        var pixels = [UInt16](repeating: 0, count: cgImage.width * cgImage.height * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let ctx = CGContext(data: &pixels, width: cgImage.width, height: cgImage.height, bitsPerComponent: 16,
                                  bytesPerRow: cgImage.width * 8, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: bitmapInfo) else {
            return XCTFail("failed to create 16-bit RGBA context")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        func alpha255(atGlobalPoint pt: CGPoint) -> Double {
            let local = host.view.convert(pt, from: window)
            let px = min(max(Int((local.x * renderScale).rounded(.down)), 0), cgImage.width - 1)
            let py = min(max(Int((local.y * renderScale).rounded(.down)), 0), cgImage.height - 1)
            return Double(pixels[(py * cgImage.width + px) * 4 + 3]) / 65535.0 * 255.0
        }

        for idx in 0..<(toolFrames.count - 1) {
            let upper = toolFrames[idx]
            let lower = toolFrames[idx + 1]
            let sharedY = upper.maxY
            XCTAssertEqual(sharedY, lower.minY, accuracy: 1.0,
                           "adjacent tools \(toolIDs[idx]) and \(toolIDs[idx + 1]) must share border without gap/overlap")
            let above = CGPoint(x: upper.minX + 4, y: sharedY - 2)
            let below = CGPoint(x: lower.minX + 4, y: sharedY + 2)
            XCTAssertTrue(upper.contains(above) && !lower.contains(above),
                          "2pt above boundary must belong exclusively to \(toolIDs[idx])")
            XCTAssertTrue(lower.contains(below) && !upper.contains(below),
                          "2pt below boundary must belong exclusively to \(toolIDs[idx + 1])")
            XCTAssertTrue(window.hitTest(above, with: nil)?.isDescendant(of: host.view) == true)
            XCTAssertTrue(window.hitTest(below, with: nil)?.isDescendant(of: host.view) == true)
            XCTAssertGreaterThanOrEqual(alpha255(atGlobalPoint: above), 0.5,
                                        "2pt above boundary in \(toolIDs[idx]) must have non-zero hit-fill alpha")
            XCTAssertGreaterThanOrEqual(alpha255(atGlobalPoint: below), 0.5,
                                        "2pt below boundary in \(toolIDs[idx + 1]) must have non-zero hit-fill alpha")
        }

        // 2. Candidate cell all 4 outer corners (outside 9pt rounded corner) + center must carry hit fill.
        let candidate0 = try XCTUnwrap(buttons["gridCandidate-0"], "missing gridCandidate-0")
        let candidateCorners: [(String, CGPoint)] = [
            ("topLeft", CGPoint(x: candidate0.frame.minX + 1, y: candidate0.frame.minY + 1)),
            ("topRight", CGPoint(x: candidate0.frame.maxX - 1, y: candidate0.frame.minY + 1)),
            ("bottomLeft", CGPoint(x: candidate0.frame.minX + 1, y: candidate0.frame.maxY - 1)),
            ("bottomRight", CGPoint(x: candidate0.frame.maxX - 1, y: candidate0.frame.maxY - 1)),
        ]
        for (name, pt) in candidateCorners {
            XCTAssertTrue(window.hitTest(pt, with: nil)?.isDescendant(of: host.view) == true,
                          "candidate cell \(name) must hit inside keyboard")
            XCTAssertGreaterThanOrEqual(alpha255(atGlobalPoint: pt), 0.5,
                                        "candidate cell \(name) outside 9pt radius must carry 1/255 hit fill")
            XCTAssertLessThanOrEqual(alpha255(atGlobalPoint: pt), 2.5,
                                     "candidate cell \(name) hit fill must remain visually invisible")
        }
        let candidateCenter = CGPoint(x: candidate0.frame.midX, y: candidate0.frame.midY)
        XCTAssertTrue(window.hitTest(candidateCenter, with: nil)?.isDescendant(of: host.view) == true)
        XCTAssertGreaterThanOrEqual(alpha255(atGlobalPoint: candidateCenter), 0.5)

        // 3. Single formal action path: disabled gate on page 0, page turn 0 -> 1 -> 0, and onlyCharacters toggle.
        XCTAssertEqual(model.inlineDraft.picker.pageIndex, 0)
        let prevBtnOnPage0 = try XCTUnwrap(buttons["gridPreviousPage"])
        XCTAssertFalse(prevBtnOnPage0.enabled, "previousPage must be disabled on page 0")
        prevBtnOnPage0.action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(model.inlineDraft.picker.pageIndex, 0,
                       "disabled previousPage action must be a no-op on page 0")

        let nextBtn = try XCTUnwrap(buttons["gridNextPage"])
        XCTAssertTrue(nextBtn.enabled, "nextPage must be enabled on page 0")
        nextBtn.action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.inlineDraft.picker.pageIndex, 1,
                       "tapping gridNextPage must turn to page 1 through formal use(tool)")

        let prevBtnOnPage1 = try XCTUnwrap(buttons["gridPreviousPage"])
        XCTAssertTrue(prevBtnOnPage1.enabled, "previousPage must be enabled on page 1")
        prevBtnOnPage1.action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.inlineDraft.picker.pageIndex, 0,
                       "tapping gridPreviousPage must turn back to page 0 through formal use(tool)")

        let onlyCharsBtn = try XCTUnwrap(buttons["gridOnlyCharacters"])
        XCTAssertTrue(onlyCharsBtn.enabled)
        let beforeOnlyChars = model.inlineDraft.picker.showsOnlyCharacters
        onlyCharsBtn.action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.inlineDraft.picker.showsOnlyCharacters, !beforeOnlyChars,
                       "tapping gridOnlyCharacters must toggle showsOnlyCharacters through formal use(tool)")
        try XCTUnwrap(buttons["gridOnlyCharacters"]).action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.inlineDraft.picker.showsOnlyCharacters, beforeOnlyChars)

        // 4. Actual near-reading switch via real SwiftUI button action + shared boundary ownership.
        let reading0 = try XCTUnwrap(buttons["nearReading-0"], "missing nearReading-0")
        let reading1 = try XCTUnwrap(buttons["nearReading-1"], "missing nearReading-1")
        XCTAssertEqual(reading0.frame.maxY, reading1.frame.minY, accuracy: 1.0,
                       "adjacent readings must share border without gap/overlap")
        let aboveReading = CGPoint(x: reading0.frame.minX + 4, y: reading0.frame.maxY - 2)
        let belowReading = CGPoint(x: reading1.frame.minX + 4, y: reading1.frame.minY + 2)
        XCTAssertTrue(reading0.frame.contains(aboveReading) && !reading1.frame.contains(aboveReading))
        XCTAssertTrue(reading1.frame.contains(belowReading) && !reading0.frame.contains(belowReading))
        XCTAssertGreaterThanOrEqual(alpha255(atGlobalPoint: belowReading), 0.5,
                                    "unselected nearReading-1 boundary must carry 1/255 hit fill")
        let expectedSecondReadingKeys = model.inlineDraft.readings[1].keys
        XCTAssertNotEqual(model.inlineDraft.selectedReadingKeys, expectedSecondReadingKeys)
        reading1.action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.inlineDraft.selectedReadingKeys, expectedSecondReadingKeys,
                       "tapping nearReading-1 must switch selected reading")
    }
}
