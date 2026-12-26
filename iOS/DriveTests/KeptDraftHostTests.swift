import XCTest

/// Spec 065 DF25: in a real field, 🌐 in the middle of a sentence and back. It does not matter which words the model gives,
/// only that the same sentence is there again, not confirmed, and goes in once.
@MainActor
final class KeptDraftHostTests: XCTestCase {
    private let host = XCUIApplication(bundleIdentifier: "com.unknowntpo.taipo.ios.testhost")

    private func thereAndBack(_ field: KeyboardDriver.Field) throws {
        let d = KeyboardDriver(field: field)
        try d.open()
        for before in ["", "早安"] {
            try d.clear()
            if !before.isEmpty {
                try d.type("yl3g0 ")
                try d.press("enter")
            }
            let start = try d.settled().hostText
            try d.type("cl3i 5k4ek4")
            let typed = try d.settled()
            XCTAssertGreaterThan(typed.hostText.count, start.count, "positive control")
            host.buttons["Next keyboard"].firstMatch.tap()
            XCTAssertTrue(host.buttons["key-j"].waitForNonExistence(timeout: 5), "another keyboard is on screen")
            try d.showTaipo()
            let back = try d.wait(5) { $0.hostText == typed.hostText }
            XCTAssertEqual(back.state.hostText, typed.hostText)
            XCTAssertEqual(back.state.hostMarked, typed.hostMarked, "not confirmed")
            try d.type("ji3")
            let longer = try d.settled().hostText
            XCTAssertGreaterThan(longer.count, typed.hostText.count, "it goes on")
            try d.press("enter")
            let sent = try d.settled()
            XCTAssertEqual(sent.hostText, longer, "once")
        }
    }

    /// The app empties the field, as after 傳送, while the sentence is not confirmed. Then the keyboard goes without another key.
    private func sentAndBack(_ leave: (KeyboardDriver) throws -> Void) throws {
        for field in [KeyboardDriver.Field.textview, .uitextfield, .texteditor] {
            let d = KeyboardDriver(field: field, hasSecond: true)
            try d.open()
            try d.type("cl3i 5k4ek4")
            XCTAssertFalse(try d.settled().hostText.isEmpty, "\(field): positive control")
            try leave(d)
            XCTAssertTrue(host.buttons["key-j"].waitForNonExistence(timeout: 5), "\(field): the keyboard is gone")
            if !host.keyboards.firstMatch.exists { try d.tapFirstField() }
            try d.showTaipo()
            XCTAssertEqual(try d.settled().hostText, "", "\(field): what was sent does not come back")
        }
    }

    func testHX9c() throws { try sentAndBack { try $0.clear(); host.buttons["Next keyboard"].firstMatch.tap() } }
    func testHX9d() throws { try sentAndBack { _ in host.buttons["hostClearDone"].firstMatch.tap() } }
    func testHX9a() throws { try thereAndBack(.textview) }
    func testHX9b() throws { try thereAndBack(.uitextfield) }
}
