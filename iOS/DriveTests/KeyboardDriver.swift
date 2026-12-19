import XCTest

/// Spec 062 HX1/HX2: types on the real Taipo keyboard extension inside a real host field, and reads
/// back what the host holds. Simulator only; only fixed test sentences are typed.
@MainActor
final class KeyboardDriver {
    enum Field: String, CaseIterable {
        /// The try-out box of the Taipo app (SwiftUI `TextEditor`).
        case taipo
        case textfield, texteditor, textview, uitextfield
    }

    struct Chip: Codable, Equatable {
        let id: String, text: String
        /// The left edge, and where a tap reaches the chip: the middle of the part nothing covers.
        let x: Int, tapX: Int
        let visible: Bool
    }

    struct State: Codable, Equatable {
        var hostText = ""
        /// The second field of the test host (`hasSecond`).
        var secondText = ""
        /// Nil in the Taipo app: it does not report its marked text.
        var hostMarked: String?
        var candidates: [Chip] = []
        var grains: [Chip] = []
        var grid: [Chip] = []
        var buttons: [String] = []
        var hostCalls: [String] = []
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
        if let library = env["TAIPO_DRIVE_CALL_LIBRARY"], let log = env["TAIPO_DRIVE_CALL_LOG"] {
            app.launchEnvironment["DYLD_INSERT_LIBRARIES"] = library
            app.launchEnvironment["TAIPO_HOST_LOG"] = log
        }
        app.launch()
        if field == .taipo {
            // Spec 066: the try-out box has its own page.
            let row = app.descendants(matching: .any)["settings-tryOut"].firstMatch
            guard row.waitForExistence(timeout: 10) else { throw DriverError(description: "no 試打 row on the home page") }
            row.tap()
        }
        let box = app.descendants(matching: .any)[fieldID].firstMatch
        for _ in 0 ..< 6 where !(box.waitForExistence(timeout: 5) && box.isHittable) { app.swipeUp() }
        guard box.exists else { throw DriverError(description: "field \(fieldID) not found") }
        box.tap()
        try showTaipo()
        try clear()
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

    /// The first field again, after the second one or after the keyboard was closed.
    func tapFirstField() throws { app.descendants(matching: .any)[fieldID].firstMatch.tap() }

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
                                      "切換到英文鍵盤": "englishSwitchKey", "切換到注音鍵盤": "zhuyinSwitchKey"]

    private func walk(_ node: XCUIElementSnapshot, _ visit: (XCUIElementSnapshot) -> Void) {
        visit(node)
        node.children.forEach { walk($0, visit) }
    }

    /// Everything on screen from one accessibility snapshot.
    func state() throws -> State {
        var out = State()
        let width = app.frame.width
        var barButtons: [CGRect] = []
        var rail: [(id: String, text: String, frame: CGRect)] = []
        let root = try app.snapshot()
        walk(root) { node in
            let id = (node.elementType == .button ? Self.railButtons[node.label] : nil) ?? node.identifier
            guard !id.isEmpty else { return }
            switch id {
            case fieldID:
                let value = node.value as? String ?? ""
                if node.elementType == .textView || node.elementType == .textField {
                    out.hostText = value == node.placeholderValue ? "" : value
                }
            case "hostField2":
                let value = node.value as? String ?? ""
                if node.elementType == .textView || node.elementType == .textField {
                    out.secondText = value == node.placeholderValue ? "" : value
                }
            case "hostMarked": out.hostMarked = String(node.label.dropFirst("marked[".count).dropLast())
            case "hostSends": out.sends = Int(node.label.dropFirst("sends ".count)) ?? 0
            case "hostCalls": out.hostCalls = node.label.isEmpty ? [] : node.label.components(separatedBy: "\n")
            case "expandPicker", "collapsePicker", "draftUndo", "voiceKey", "englishSwitchKey", "zhuyinSwitchKey",
                 "gridCollapse", "gridDelete":
                out.buttons.append(id)
                barButtons.append(node.frame)
            default: break
            }
            let chip = { Self.chip(id, Self.plain(node.label), node.frame, end: width) }
            if id.hasPrefix("candidate-") || id.hasPrefix("segmentPrefix-") { rail.append((id, Self.plain(node.label), node.frame)) }
            if id.hasPrefix("draftGrain-") { out.grains.append(chip()) }
            if id.hasPrefix("gridCandidate-") { out.grid.append(chip()) }
        }
        // The rail scrolls under the buttons on its right.
        out.candidates = rail.map { item in
            let end = barButtons.filter { $0.midX > width / 2 && abs($0.midY - item.frame.midY) < 20 }.map(\.minX).min() ?? width
            return Self.chip(item.id, item.text, item.frame, end: end)
        }
        return out
    }

    private static func chip(_ id: String, _ text: String, _ frame: CGRect, end: CGFloat) -> Chip {
        let left = max(frame.minX, 0), right = min(frame.maxX, end)
        return Chip(id: id, text: text, x: Int(frame.minX), tapX: Int((left + right) / 2),
                    visible: right - left >= min(frame.width, 40))
    }

    /// The VoiceOver label of a chip that locks a part is 鎖住「…」 or 第一個字改成「…」並鎖住.
    private static func plain(_ label: String) -> String {
        guard label.contains("鎖住"), let a = label.firstIndex(of: "「"), let b = label.lastIndex(of: "」") else { return label }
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
    private func tapFixed(_ id: String) throws {
        if frames[id] == nil {
            let key = app.buttons[id].firstMatch
            guard key.waitForExistence(timeout: 5) else { throw DriverError(description: "key \(id) is not on screen") }
            let frame = key.frame
            guard frame.midY > app.frame.height / 2 else { throw DriverError(description: "key \(id) is at \(frame), not on the keyboard") }
            frames[id] = frame
        }
        let frame = frames[id]!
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

    func tapGrid(_ text: String) throws {
        let grid = try state().grid
        guard let cell = grid.first(where: { $0.text == text }) else {
            throw DriverError(description: "no grid cell 「\(text)」; first ones: \(grid.prefix(20).map(\.text))")
        }
        try tap(id: cell.id)
    }
}
