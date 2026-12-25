import UIKit
import XCTest

/// Spec 062 HX1/HX2: types on the real Taipo keyboard extension inside a real host field, and reads
/// back what the host holds. Simulator only; only fixed test sentences are typed.
@MainActor
final class KeyboardDriver {
    enum Field: String, CaseIterable {
        /// The try-out box of the Taipo app (SwiftUI `TextEditor`).
        case taipo
        case textfield, texteditor, textview, plaintextview, uitextfield, searchfield, webinput, webtextarea

        var isWeb: Bool { self == .webinput || self == .webtextarea }
    }

    struct Chip: Codable, Equatable {
        let id: String, text: String
        /// The left edge, and where a tap reaches the chip: the middle of the part nothing covers.
        let x: Int, tapX: Int
        let visible: Bool
    }

    struct TextRange: Codable, Equatable {
        let start: Int
        let length: Int

        init?(_ report: Substring?) {
            guard let numbers = report?.split(separator: "+").compactMap({ Int($0) }),
                  numbers.count == 2 else { return nil }
            (start, length) = (numbers[0], numbers[1])
        }
    }

    struct State: Codable, Equatable {
        var hostText = ""
        var hostFrame: CGRect?
        var screenWidth: CGFloat?
        /// The second field of the test host (`hasSecond`).
        var secondText = ""
        /// Nil in the Taipo app: it does not report its marked text.
        var hostMarked: String?
        var hostMarkedRange: TextRange?
        var hostSelection: TextRange?
        var candidates: [Chip] = []
        var grains: [Chip] = []
        var grid: [Chip] = []
        var buttons: [String] = []
        var hostCalls: [String] = []
        var returnKeyLabel: String?
        /// How often the host field was told to finish its marked text since it opened.
        var sends = 0
    }

    struct DriverError: Error, CustomStringConvertible { let description: String }

    let field: Field
    let app: XCUIApplication
    /// What each host reports: the Taipo app nothing, the test host its marked text, its UIKit field also the calls.
    var reportsMarkedText: Bool { field != .taipo }
    var reportsCalls: Bool { field == .textview }
    private var fieldID: String { field == .taipo ? "tryField" : "hostField" }
    private var input: XCUIElement {
        if field.isWeb {
            return app.webViews.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ OR label == %@", fieldID, fieldID)).firstMatch
        }
        return app.descendants(matching: .any)[fieldID].firstMatch
    }
    private var frames: [String: CGRect] = [:]
    private var railMidY: CGFloat?

    private let hasSecond: Bool

    init(field: Field, hasSecond: Bool = false) {
        self.field = field
        self.hasSecond = hasSecond
        app = XCUIApplication(bundleIdentifier: field == .taipo ? "com.unknowntpo.taipo.ios" : "com.unknowntpo.taipo.ios.testhost")
    }

    // MARK: - Opening

    func open() throws {
        app.terminate()
        if field != .taipo { app.launchEnvironment["TAIPO_HOST_FIELD"] = field.rawValue }
        if hasSecond { app.launchEnvironment["TAIPO_HOST_SECOND"] = "1" }
        // Optional: scripts/ios/drive/TextInputLog.m lists the text-input calls the field receives.
        let env = ProcessInfo.processInfo.environment
        let usesSystemZhuyin = env["TAIPO_DRIVE_SYSTEM_ZHUYIN"] == "1"
        if let library = env["TAIPO_DRIVE_CALL_LIBRARY"], let log = env["TAIPO_DRIVE_CALL_LOG"] {
            app.launchEnvironment["DYLD_INSERT_LIBRARIES"] = library
            app.launchEnvironment["TAIPO_HOST_LOG"] = log
        }
        if env["TAIPO_DRIVE_CONFIGURE_KEYBOARD"] == "1" {
            try enableKeyboardInSimulatorSettings(systemZhuyin: usesSystemZhuyin)
        }
        app.launch()
        if field == .taipo {
            // Spec 066: the try-out box has its own page.
            let row = app.descendants(matching: .any)["settings-tryOut"].firstMatch
            guard row.waitForExistence(timeout: 10) else { throw DriverError(description: "no 試打 row on the home page") }
            row.tap()
        }
        let box = input
        for _ in 0 ..< 6 where !(box.waitForExistence(timeout: 5) && box.isHittable) { app.swipeUp() }
        guard box.exists else { throw DriverError(description: "field \(fieldID) not found") }
        box.tap()
        if usesSystemZhuyin { try showSystemZhuyin() } else { try showTaipo() }
        try clear()
    }

    /// Xcode may re-register the extension when it installs the test app. Add the keyboard
    /// through Settings when the simulator has not accepted the injected preferences.
    private func enableKeyboardInSimulatorSettings(systemZhuyin: Bool) throws {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()

        func item(_ titles: [String]) -> XCUIElement {
            let labels = NSCompoundPredicate(orPredicateWithSubpredicates: titles.map {
                NSPredicate(format: "label == %@ OR label BEGINSWITH %@", $0, $0 + ",")
            })
            let cell = settings.cells.matching(labels).firstMatch
            if cell.exists { return cell }
            let button = settings.buttons.matching(labels).firstMatch
            if button.exists { return button }
            // The keyboard preferences page itself is also titled Keyboards.
            return settings.scrollViews.descendants(matching: .staticText).matching(labels).firstMatch
        }

        func open(_ titles: [String]) throws {
            let viewport = settings.frame.insetBy(dx: 0, dy: 70)
            for _ in 0..<6 {
                let row = item(titles)
                if row.waitForExistence(timeout: 1) {
                    let frame = row.frame
                    if !frame.isEmpty, viewport.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        let topLeft = settings.coordinate(withNormalizedOffset: .zero)
                        topLeft.withOffset(CGVector(dx: frame.midX - settings.frame.minX,
                                                   dy: frame.midY - settings.frame.minY)).tap()
                        return
                    }
                    if !frame.isEmpty, frame.midY > viewport.maxY {
                        settings.swipeUp()
                    } else {
                        settings.swipeDown()
                    }
                } else {
                    settings.swipeUp()
                }
            }
            throw DriverError(description: "Simulator Settings could not open \(titles.joined(separator: " / "))")
        }

        let add = ["Add New Keyboard…", "Add New Keyboard...", "Add New Keyboard", "新增鍵盤⋯", "新增鍵盤…", "新增鍵盤"]
        let keyboards = ["Keyboards", "鍵盤"]
        let chinese = ["Chinese, Traditional", "Chinese (Traditional)", "繁體中文", "中文（繁體）"]
        let zhuyin = ["Zhuyin – Standard", "Zhuyin - Standard", "注音－標準", "注音"]
        let target = systemZhuyin ? chinese : ["Taipo"]
        if !item(add).exists {
            if !item(keyboards).exists {
                if !item(["Keyboard", "鍵盤"]).exists { try open(["General", "一般"]) }
                try open(["Keyboard", "鍵盤"])
            }
            try open(keyboards)
        }
        if !item(target).exists {
            try open(add)
            try open(target)
            if systemZhuyin {
                try open(zhuyin)
                try open(["Done", "完成"])
            }
        }
        settings.terminate()
    }

    /// Taps 🌐 until the Taipo keys show.
    func showTaipo() throws {
        let end = Date().addingTimeInterval(90)
        while Date() < end {
            if app.buttons["key-j"].waitForExistence(timeout: 2) { return }
            // A new simulator first explains 🌐 (and slide-to-type) over the keyboard.
            let tip = app.buttons["Continue"].firstMatch
            if tip.exists { tip.tap(); continue }
            let globe = app.buttons["Next keyboard"].firstMatch
            if globe.exists, globe.isHittable { globe.tap() }
        }
        throw DriverError(description: "the Taipo keyboard is not on screen")
    }

    private func showSystemZhuyin() throws {
        if systemKey("ㄨ").exists { return }
        let globe = app.buttons["Next keyboard"].firstMatch
        guard globe.waitForExistence(timeout: 3) else {
            throw DriverError(description: "no keyboard switch for system Zhuyin")
        }
        if app.buttons["key-j"].exists { globe.tap() }
        globe.press(forDuration: 0.7)
        let native = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS %@",
            "Chinese, Traditional", "Zhuyin", "繁體中文"
        )).firstMatch
        if native.waitForExistence(timeout: 3) { native.tap() }
        guard systemKey("ㄨ").waitForExistence(timeout: 3) else {
            print(app.debugDescription)
            throw DriverError(description: "the system Zhuyin keyboard is not on screen")
        }
    }

    private func systemKey(_ text: String) -> XCUIElement {
        let keys = app.keyboards.firstMatch.keys
        return keys.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@ OR identifier == %@",
                                         text, text + ",", text)).firstMatch
    }

    func typeSystemZhuyin(_ phonetics: String) throws {
        for symbol in phonetics {
            let key = systemKey(String(symbol))
            guard key.waitForExistence(timeout: 3) else {
                throw DriverError(description: "no system Zhuyin key \(symbol)")
            }
            key.tap()
        }
    }

    func pickSystemZhuyin(_ text: String) throws {
        let chip = app.keyboards.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", text)).firstMatch
        guard chip.waitForExistence(timeout: 3) else {
            throw DriverError(description: "no system Zhuyin candidate \(text)")
        }
        chip.tap()
    }

    /// The first field again, after the second one or after the keyboard was closed.
    func tapFirstField() throws { input.tap() }

    func seedContext() throws {
        app.buttons["hostSeed"].firstMatch.tap()
        let seeded = try wait(5) { $0.hostText == "早安再見" && $0.hostSelection?.start == 2 }
        guard seeded.met else { throw DriverError(description: "the test field did not place the caret between the words") }
    }

    /// Closes the keyboard in the host (test host with a second field only).
    func closeKeyboard() throws {
        app.buttons["hostDone"].firstMatch.tap()
        guard app.buttons["key-j"].waitForNonExistence(timeout: 10) else { throw DriverError(description: "the keyboard did not close") }
    }

    /// Goes to the second field; the keyboard stays.
    func tapSecondField() throws { app.descendants(matching: .any)["hostField2"].firstMatch.tap() }

    /// Empties the field with the app's own 「清除」 button.
    func clear() throws {
        if field == .taipo {
            let button = app.buttons["清除"].firstMatch
            if button.exists, button.isEnabled { button.tap() }
        } else {
            app.buttons["hostClear"].firstMatch.tap()
        }
    }

    // MARK: - Reading

    /// The rail's own buttons by VoiceOver label: SwiftUI gives them all the rail's identifier.
    private static let railButtons = ["展開選字": "expandPicker", "收合選字": "collapsePicker", "復原上一次改字": "draftUndo",
                                      "取消": "cancelDraftReplacement",
                                      "切換到英文鍵盤": "englishSwitchKey", "切換到注音鍵盤": "zhuyinSwitchKey"]

    private func walk(_ node: XCUIElementSnapshot, _ visit: (XCUIElementSnapshot) -> Void) {
        visit(node)
        node.children.forEach { walk($0, visit) }
    }

    /// Everything on screen from one accessibility snapshot.
    func state() throws -> State {
        var out = State()
        let width = app.frame.width
        out.screenWidth = width
        var barButtons: [CGRect] = []
        var rail: [(id: String, text: String, frame: CGRect)] = []
        var webSelection: TextRange?
        let root = try app.snapshot()
        walk(root) { node in
            let id = (node.elementType == .button ? Self.railButtons[node.label] : nil) ?? node.identifier
            if field.isWeb, (node.elementType == .textView || node.elementType == .textField),
               node.identifier == fieldID || node.label == fieldID {
                out.hostFrame = node.frame
            }
            guard !id.isEmpty else { return }
            switch id {
            case fieldID:
                let value = node.value as? String ?? ""
                if node.elementType == .textView || node.elementType == .textField {
                    out.hostText = value == node.placeholderValue ? "" : value
                    out.hostFrame = node.frame
                }
            case "hostField2":
                let value = node.value as? String ?? ""
                if node.elementType == .textView || node.elementType == .textField {
                    out.secondText = value == node.placeholderValue ? "" : value
                }
            case "hostWebText":
                out.hostText = node.label
                webSelection = TextRange((node.value as? String).map { $0[...] })
            case "hostMarked":
                out.hostMarked = String(node.label.dropFirst("marked[".count).dropLast())
                let ranges = (node.value as? String)?.split(separator: "|")
                out.hostMarkedRange = TextRange(ranges?.first)
                out.hostSelection = TextRange(ranges?.dropFirst().first)
            case "returnKey": out.returnKeyLabel = node.label
            case "hostSends": out.sends = Int(node.label.dropFirst("sends ".count)) ?? 0
            case "hostCalls": out.hostCalls = node.label.isEmpty ? [] : node.label.components(separatedBy: "\n")
            case "expandPicker", "collapsePicker", "draftUndo", "voiceKey", "englishSwitchKey", "zhuyinSwitchKey",
                 "cancelDraftReplacement", "gridCollapse", "gridDelete", "gridPreviousPage", "gridNextPage", "gridOnlyCharacters", "gridConfirm":
                out.buttons.append(id)
                barButtons.append(node.frame)
            default: break
            }
            let chip = { Self.chip(id, Self.plain(node.label), node.frame, end: width) }
            if id == "currentDraftResult" || id.hasPrefix("candidate-") || id.hasPrefix("segmentPrefix-")
                || id.hasPrefix("correctGrain-") || id.hasPrefix("draftReplacement-") {
                rail.append((id, Self.plain(node.label), node.frame))
            }
            if id.hasPrefix("draftGrain-") { out.grains.append(chip()) }
            if id.hasPrefix("gridCandidate-") { out.grid.append(chip()) }
        }
        if field.isWeb { out.hostSelection = webSelection }
        // The rail scrolls under the buttons on its right.
        out.candidates = rail.map { item in
            let end = barButtons.filter { $0.midX > width / 2 && abs($0.midY - item.frame.midY) < 20 }.map(\.minX).min() ?? width
            return Self.chip(item.id, item.text, item.frame, end: end)
        }
        return out
    }

    /// Longest blue horizontal stroke inside the input field, in points. A caret is too narrow to count.
    func blueUnderlineWidth(in screenshot: XCUIScreenshot, state: State) -> CGFloat? {
        guard let frame = state.hostFrame, let width = state.screenWidth, width > 0,
              let image = UIImage(data: screenshot.pngRepresentation)?.cgImage else { return nil }
        let scale = CGFloat(image.width) / width
        // Leave out WebKit's blue focus border. A SwiftUI text field can end at the text baseline.
        let interior = field.isWeb ? frame.insetBy(dx: 4, dy: 4) : frame.insetBy(dx: 2, dy: -1)
        let box = interior.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard let crop = image.cropping(to: box) else { return nil }
        let stride = crop.width * 4
        var bytes = [UInt8](repeating: 0, count: stride * crop.height)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        return bytes.withUnsafeMutableBytes { pixels in
            guard let context = CGContext(data: pixels.baseAddress, width: crop.width, height: crop.height,
                                          bitsPerComponent: 8, bytesPerRow: stride,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: bitmapInfo) else { return nil }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            var longest = 0
            for row in 0..<crop.height {
                var run = 0
                for offset in Swift.stride(from: row * stride, to: (row + 1) * stride, by: 4) {
                    let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
                    run = b >= 160 && b - r >= 80 && g - r >= 25 ? run + 1 : 0
                    longest = max(longest, run)
                }
            }
            return CGFloat(longest) / scale
        }
    }

    private static func chip(_ id: String, _ text: String, _ frame: CGRect, end: CGFloat) -> Chip {
        let left = max(frame.minX, 0), right = min(frame.maxX, end)
        return Chip(id: id, text: text, x: Int(frame.minX), tapX: Int((left + right) / 2),
                    visible: right - left >= min(frame.width, 40))
    }

    /// The VoiceOver label of a chip that locks a part is 鎖住「…」 or 第一個字改成「…」並鎖住, of another sentence 整句「…」.
    private static func plain(_ label: String) -> String {
        guard label.hasPrefix("目前的字「") || label.contains("鎖住") || label.hasPrefix("整句「") || label.hasPrefix("送出「") || label.hasPrefix("確認「"), let a = label.firstIndex(of: "「"), let b = label.lastIndex(of: "」") else { return label }
        return String(label[label.index(after: a) ..< b])
    }

    /// Polls until `test` holds; returns the last state read either way.
    @discardableResult
    func wait(_ timeout: TimeInterval = 20, until test: (State) -> Bool) throws -> (met: Bool, state: State) {
        let end = Date().addingTimeInterval(timeout)
        var now = try state()
        while !test(now) {
            if Date() > end { return (false, now) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            now = try state()
        }
        return (true, now)
    }

    /// Polls until two reads in a row agree.
    func settled(_ timeout: TimeInterval = 10) throws -> State {
        let end = Date().addingTimeInterval(timeout)
        var last = try state()
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            let now = try state()
            if now == last { return now }
            last = now
        }
        return last
    }

    // MARK: - Acting

    /// Taps the middle of a key. Frames are read once per key: the keyboard does not move.
    private func fixedFrame(_ id: String) throws -> CGRect {
        if frames[id] == nil {
            let key = app.buttons[id].firstMatch
            guard key.exists || key.waitForExistence(timeout: 5) else { throw DriverError(description: "key \(id) is not on screen") }
            let frame = key.frame
            guard frame.midY > app.frame.height / 2 else { throw DriverError(description: "key \(id) is at \(frame), not on the keyboard") }
            frames[id] = frame
        }
        return try XCTUnwrap(frames[id])
    }

    private func tapFixed(_ id: String) throws {
        let frame = try fixedFrame(id)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    /// Dachen keys; a space is the first-tone key.
    func type(_ keys: String) throws {
        for key in keys { try tapFixed(key == " " ? "spaceKey" : "key-\(key)") }
    }

    func press(_ name: String) throws {
        let ids = ["space": "spaceKey", "enter": "returnKey", "delete": "backspaceKey"]
        guard let id = ids[name] else { throw DriverError(description: "unknown key \(name)") }
        try tapFixed(id)
    }

    enum Direction: String { case up, down, left, right }

    func flick(_ direction: Direction, afterTyping key: Character? = nil) throws {
        let space = try fixedFrame("spaceKey")
        let start = CGPoint(x: space.midX, y: direction == .down ? space.minY + 5 : space.midY)
        let dx: CGFloat = direction == .left ? -24 : direction == .right ? 24 : 0
        let dy: CGFloat = direction == .up ? -24 : direction == .down ? 24 : 0
        let end = CGPoint(x: start.x + dx, y: start.y + dy)
        let delay = key == nil ? 0.0 : 0.14
        let gesture = [
            DriveTouchPoint(point: start, time: delay),
            DriveTouchPoint(point: end, time: delay + 0.08),
            DriveTouchPoint(point: end, time: delay + 0.10),
        ]
        if let key {
            let frame = try fixedFrame("key-\(key)")
            let down = CGPoint(x: frame.midX, y: frame.midY)
            try sendTouches([DriveTouchPoint(point: down, time: 0), DriveTouchPoint(point: down, time: 0.05)],
                            then: gesture)
        } else {
            try sendTouches(gesture)
        }
    }

    /// Each signed count is one leg of the same held finger. Positive slides right.
    func holdSpacebar(sliding counts: [Int] = []) throws {
        let space = try fixedFrame("spaceKey")
        let x = (counts.first ?? 0) < 0 ? space.maxX - 8 : space.midX
        let origin = CGPoint(x: x, y: space.midY)
        let rightEdge = app.frame.maxX - 3
        var path = [DriveTouchPoint(point: origin, time: 0)]
        var offset = 0
        var time = 0.36
        for count in counts {
            let direction = count < 0 ? -1 : 1
            for _ in 0..<abs(count) {
                offset += direction
                time += 0.035
                let x = min(rightEdge, max(3, origin.x + CGFloat(12 * offset) + CGFloat(direction) * 0.25))
                path.append(DriveTouchPoint(point: CGPoint(x: x, y: origin.y), time: time))
            }
        }
        path.append(DriveTouchPoint(point: path.last?.point ?? origin, time: time + 0.05))
        try sendTouches(path)
    }

    /// Taps real keys at the specified interval without waiting for XCTest to idle between keys.
    func type(_ keys: String, interval: TimeInterval) throws {
        try tapSequence(keys.map { $0 == " " ? "spaceKey" : "key-\($0)" }, interval: interval)
    }

    func confirmAndType(_ keys: String) throws {
        try tapSequence(["returnKey"] + keys.map { $0 == " " ? "spaceKey" : "key-\($0)" }, interval: 0.08)
    }

    func typeAndConfirmWhileHostIsBusy(_ keys: String) throws {
        app.buttons["hostBusyMark"].tap()
        try tapSequence(keys.map { "key-\($0)" } + ["returnKey"], interval: 0.08)
    }

    private func tapSequence(_ identifiers: [String], interval: TimeInterval) throws {
        let points = try identifiers.enumerated().flatMap { index, identifier in
            let frame = try fixedFrame(identifier)
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let time = Double(index) * interval
            return [DriveTouchPoint(point: point, time: time),
                    DriveTouchPoint(point: point, time: time + min(0.055, interval / 2))]
        }
        try waitForTouches(timeout: Double(identifiers.count) * interval + 12) { completion in
            try points.withUnsafeBufferPointer { path in
                guard let start = path.baseAddress else { throw DriverError(description: "empty key sequence") }
                driveSendTapSequence(start, UInt(path.count), completion)
            }
        }
    }

    private func sendTouches(_ first: [DriveTouchPoint], then second: [DriveTouchPoint] = []) throws {
        try waitForTouches(timeout: 8) { completion in
            try first.withUnsafeBufferPointer { first in
                guard let start = first.baseAddress else { throw DriverError(description: "empty spacebar touch path") }
                second.withUnsafeBufferPointer { second in
                    let secondStart = second.isEmpty ? nil : second.baseAddress
                    driveSendTouches(start, UInt(first.count), secondStart, UInt(second.count), completion)
                }
            }
        }
    }

    private func waitForTouches(timeout: TimeInterval, _ send: (@escaping (Error?) -> Void) throws -> Void) throws {
        let complete = XCTestExpectation(description: "keyboard touch events finished")
        var failure: Error?
        try send { error in
            DispatchQueue.main.async {
                failure = error
                complete.fulfill()
            }
        }
        guard XCTWaiter.wait(for: [complete], timeout: timeout) == .completed else {
            throw DriverError(description: "XCTest did not finish the keyboard touch")
        }
        if let failure { throw failure }
    }

    /// Taps a button by accessibility ID; its frame is read now.
    func tap(id: String) throws {
        let label = Self.railButtons.first { $0.value == id }?.key
        let button = label.map { app.buttons[$0].firstMatch } ?? app.descendants(matching: .any)[id].firstMatch
        guard button.waitForExistence(timeout: 5) else { throw DriverError(description: "\(id) is not on screen") }
        let frame = button.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    /// Taps the chip that shows exactly `text` (or has that ID), scrolling the rail until it is visible.
    func tapCandidate(_ text: String) throws {
        for _ in 0 ..< 12 {
            let chips = try settled(4).candidates  // the rail may still be scrolling
            guard let chip = chips.first(where: { $0.text == text || $0.id == text }) else {
                throw DriverError(description: "no candidate 「\(text)」; on the rail: \(chips.map(\.text))")
            }
            if chip.visible {
                let y = try railY(chip)
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: CGFloat(chip.tapX), dy: y)).tap()
                return
            }
            try scroll(by: CGFloat(chip.x) - 60)
        }
        throw DriverError(description: "candidate 「\(text)」 did not scroll into view")
    }

    /// Scrolls the candidate rail one page; `left` shows later candidates.
    func swipe(left: Bool) throws { try scroll(by: left ? 190 : -190) }

    /// The rail's height on screen; it does not move. A frame is sometimes given from the keyboard's own top
    /// edge instead of the screen's, so a value above the keyboard is read again.
    private func railY(_ chip: Chip) throws -> CGFloat {
        if let known = railMidY { return known }
        let end = Date().addingTimeInterval(10)
        repeat {
            let y = app.descendants(matching: .any)[chip.id].firstMatch.frame.midY
            if y > app.frame.height / 2 { railMidY = y; return y }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < end
        throw DriverError(description: "the rail's place on screen is not known")
    }

    /// Drags the rail by `dx` points (at most one page).
    private func scroll(by dx: CGFloat) throws {
        guard let chip = try state().candidates.first(where: \.visible) else {
            throw DriverError(description: "no candidate rail to scroll")
        }
        let y = try railY(chip)
        let distance = (dx < 0 ? -1 : 1) * min(max(abs(dx), 30), 190)
        let from: CGFloat = dx > 0 ? 250 : 60
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: from, dy: y))
            .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: from - distance, dy: y)),
                   withVelocity: .default, thenHoldForDuration: 0.1)
    }

    /// Opens the homophone grid of the draft's character `text` (or of grain number `text`).
    func tapGrain(_ text: String) throws {
        let grains = try state().grains
        guard let grain = grains.first(where: { $0.text == text || $0.id == "draftGrain-\(text)" }) else {
            throw DriverError(description: "no draft grain 「\(text)」; on the rail: \(grains.map(\.text))")
        }
        try tap(id: grain.id)
    }

    /// With the trial on the picker shows one page (Spec 069 SH4): turns the pages until 「text」 is on screen. False: it is
    /// on none of them. With the trial off there is one list.
    func showInGrid(_ text: String) throws -> Bool {
        guard try wait(10, until: { !$0.grid.isEmpty }).met else { return false }
        var now = try settled(4)
        for _ in 0 ..< 30 where !now.grid.contains(where: { $0.text == text }) {
            guard now.buttons.contains("gridNextPage") else { return try wait(6) { $0.grid.contains { $0.text == text } }.met }
            let before = now.grid
            try tap(id: "gridNextPage")
            now = try settled(4)
            if now.grid == before { return false }
        }
        return now.grid.contains { $0.text == text }
    }

    func tapGrid(_ text: String) throws {
        let grid = try state().grid
        guard let cell = grid.first(where: { $0.text == text }) else {
            throw DriverError(description: "no grid cell 「\(text)」; first ones: \(grid.prefix(20).map(\.text))")
        }
        try tap(id: cell.id)
    }
}
