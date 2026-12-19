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
        let driver = KeyboardDriver(field: field)
        try reply(to: "open \(name)", step: 0, in: dir, driver: driver) { try driver.open() }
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
        case "keys": try driver.type(rest)
        case "tap": try driver.tapCandidate(rest)
        case "swipe": try driver.swipe(left: rest != "right")
        case "expand": try driver.tap(id: "expandPicker")
        case "collapse": try driver.tap(id: "collapsePicker")
        case "undo": try driver.tap(id: "draftUndo")
        case "grain": try driver.tapGrain(rest)
        case "grid": try driver.tapGrid(rest)
        case "delete": for _ in 0 ..< max(1, Int(rest) ?? 1) { try driver.press("delete") }
        case "space", "enter": try driver.press(parts[0])
        case "clear": try driver.clear()
        case "wait":
            let result = try driver.wait { $0.candidates.contains { $0.text == rest } }
            if !result.met { throw KeyboardDriver.DriverError(description: "「\(rest)」 did not appear in 20 s") }
        case "sleep": RunLoop.current.run(until: Date().addingTimeInterval(min(Double(rest) ?? 1, 30)))
        case "look", "quit": break
        default: throw KeyboardDriver.DriverError(description: "unknown action: \(parts[0])")
        }
    }

    private func reply(to action: String, step: Int, in dir: URL, driver: KeyboardDriver, _ body: () throws -> Void) throws {
        let start = Date()
        var failure: String?
        do { try body() } catch { failure = "\(error)" }
        let actionMs = Int(Date().timeIntervalSince(start) * 1000)
        let state = (try? driver.settled(4)) ?? .init()
        let shot = dir.appendingPathComponent("\(step).png")
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: shot)
        let reply = Reply(step: step, action: action, ok: failure == nil, error: failure, actionMs: actionMs,
                          totalMs: Int(Date().timeIntervalSince(start) * 1000), screenshot: shot.path, state: state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(reply).write(to: dir.appendingPathComponent("\(step).json"), options: .atomic)
    }
}
