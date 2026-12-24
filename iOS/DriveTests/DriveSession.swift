import XCTest

/// Spec 062 HX2: one long UI test that reads an action, runs it, and writes what the screen shows,
/// until `quit`. `scripts/ios/drive.sh` starts it and sends the actions. See docs/ios-keyboard-drive.md.
@MainActor
final class DriveSession: XCTestCase {
    struct Reply: Codable {
        var step: Int
        var action: String
        var ok: Bool
        var error: String?
        var actionMs: Int
        var totalMs: Int
        var capturedUptimeMs: Int
        var blueUnderlineWidth: CGFloat?
        var screenshot: String
        var state: KeyboardDriver.State
    }

    func testDrive() throws {
        guard let path = ProcessInfo.processInfo.environment["TAIPO_DRIVE_DIR"] else {
            throw XCTSkip("started by scripts/ios/drive.sh only")
        }
        let dir = URL(fileURLWithPath: path)
        let name = ProcessInfo.processInfo.environment["TAIPO_DRIVE_FIELD"] ?? "taipo"
        guard let field = KeyboardDriver.Field(rawValue: name) else { return XCTFail("unknown field \(name)") }
        let idle = TimeInterval(ProcessInfo.processInfo.environment["TAIPO_DRIVE_IDLE"] ?? "") ?? 1800
        let hasSecond = ProcessInfo.processInfo.environment["TAIPO_DRIVE_SECOND"] == "1"
        let driver = KeyboardDriver(field: field, hasSecond: hasSecond)
        let opened = try reply(to: "open \(name)", step: 0, in: dir, driver: driver) { try driver.open() }
        guard opened else { return XCTFail("The driver could not open the field; see step 0.") }
        var step = 1
        var last = Date()
        while Date().timeIntervalSince(last) < idle {
            let file = dir.appendingPathComponent("\(step).action")
            guard let action = try? String(contentsOf: file, encoding: .utf8) else {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                continue
            }
            let line = action.trimmingCharacters(in: .newlines)
            try reply(to: line, step: step, in: dir, driver: driver) { try run(line, driver) }
            if line == "quit" { return }
            step += 1
            last = Date()
        }
    }

    private func run(_ line: String, _ driver: KeyboardDriver) throws {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "seed-context": try driver.seedContext()
        case "enter-next": try driver.confirmAndType(rest)
        case "system-compose": try driver.typeSystemZhuyin(rest)
        case "system-confirm": try driver.pickSystemZhuyin(rest)
        case "key":
            guard rest.count == 1 else { throw KeyboardDriver.DriverError(description: "key needs one Dachen key") }
            try driver.type(rest)
        case "keys": try driver.type(rest)
        case "timed":
            let args = rest.split(separator: " ", maxSplits: 1)
            guard args.count == 2, let interval = Double(args[0]), (0.06...1).contains(interval) else {
                throw KeyboardDriver.DriverError(description: "timed needs an interval in seconds and the keys")
            }
            try driver.type(String(args[1]), interval: interval)
        case "flick":
            guard let direction = KeyboardDriver.Direction(rawValue: rest) else {
                throw KeyboardDriver.DriverError(description: "flick needs up, down, left or right")
            }
            try driver.flick(direction)
        case "slide":
            let legs = rest.split(separator: " ")
            let counts = legs.compactMap { Int($0) }
            guard !counts.isEmpty, counts.count == legs.count, counts.allSatisfy({ (-30...30).contains($0) && $0 != 0 }) else {
                throw KeyboardDriver.DriverError(description: "slide needs signed step counts between −30 and 30")
            }
            try driver.holdSpacebar(sliding: counts)
        case "hold":
            try driver.holdSpacebar()
        case "quick":
            let args = rest.split(separator: " ")
            guard args.count == 2, args[0].count == 1, let key = args[0].first,
                  let direction = KeyboardDriver.Direction(rawValue: String(args[1])) else {
                throw KeyboardDriver.DriverError(description: "quick needs one key and a direction")
            }
            try driver.flick(direction, afterTyping: key)
        case "field":
            if rest == "second" { try driver.tapSecondField() }
            else if rest == "first" { try driver.tapFirstField() }
            else { throw KeyboardDriver.DriverError(description: "field needs first or second") }
        case "tap": try driver.tapCandidate(rest)
        case "swipe": try driver.swipe(left: rest != "right")
        case "expand": try driver.tap(id: "expandPicker")
        case "collapse": try driver.tap(id: "collapsePicker")
        case "undo": try driver.tap(id: "draftUndo")
        case "cancel": try driver.tap(id: "cancelDraftReplacement")
        case "grain": try driver.tapGrain(rest)
        case "grid": try driver.tapGrid(rest)
        case "delete": for _ in 0 ..< max(1, Int(rest) ?? 1) { try driver.press("delete") }
        case "space", "enter": try driver.press(parts[0])
        case "clear": try driver.clear()
        case "wait":
            let result = try driver.wait { $0.candidates.contains { $0.text == rest } }
            if !result.met { throw KeyboardDriver.DriverError(description: "「\(rest)」 did not appear in 20 s") }
        case "sleep": RunLoop.current.run(until: Date().addingTimeInterval(min(Double(rest) ?? 1, 30)))
        case "look", "now", "quit": break
        default: throw KeyboardDriver.DriverError(description: "unknown action: \(parts[0])")
        }
    }

    @discardableResult
    private func reply(to action: String, step: Int, in dir: URL, driver: KeyboardDriver, _ body: () throws -> Void) throws -> Bool {
        let start = Date()
        var failure: String?
        do { try body() } catch { failure = "\(error)" }
        let actionMs = Int(Date().timeIntervalSince(start) * 1000)
        let state: KeyboardDriver.State
        if step == 0, failure != nil {
            state = .init()
        } else if action == "now" || ["key ", "quick ", "timed "].contains(where: action.hasPrefix) {
            state = (try? driver.state()) ?? .init()
        } else {
            state = (try? driver.settled(4)) ?? .init()
        }
        let capturedUptimeMs = Int(ProcessInfo.processInfo.systemUptime * 1000)
        let shot = dir.appendingPathComponent("\(step).png")
        let screenshot = XCUIScreen.main.screenshot()
        try screenshot.pngRepresentation.write(to: shot)
        let underlineWidth = driver.blueUnderlineWidth(in: screenshot, state: state)
        let reply = Reply(step: step, action: action, ok: failure == nil, error: failure, actionMs: actionMs,
                          totalMs: Int(Date().timeIntervalSince(start) * 1000),
                          capturedUptimeMs: capturedUptimeMs,
                          blueUnderlineWidth: underlineWidth,
                          screenshot: shot.path, state: state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(reply).write(to: dir.appendingPathComponent("\(step).json"), options: .atomic)
        return reply.ok
    }
}
