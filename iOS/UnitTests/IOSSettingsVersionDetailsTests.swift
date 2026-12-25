import XCTest
#if os(iOS)
@testable import Taipo
#endif

final class IOSSettingsVersionDetailsTests: XCTestCase {
    func testHP24VersionFormatting() {
        for (raw, expected) in [("", "0"), ("1.", "1."), ("1.1-beta", "1.1-beta"),
                                (" 1.1 ", "1.1.0"), ("1.2.3", "1.2.3"), ("１.１", "１.１")] {
            XCTAssertEqual(SettingsVersionDetails(info: ["CFBundleShortVersionString": raw]).version, expected)
        }
    }

    func testHP24BuildDate() {
        for raw in ["", "   ", "$(VAR)", "2026/12/22 $(VAR)"] {
            XCTAssertNil(SettingsVersionDetails(info: ["TaipoBuildDate": raw]).updateDate)
        }
        XCTAssertEqual(SettingsVersionDetails(info: ["TaipoBuildDate": " 2026/12/22\n"]).updateDate, "2026/12/22")
    }

    func testHP24BuildTextAndCopy() {
        var writes: [String] = []
        for raw in ["", "   ", " 29.10.12345\n"] {
            let details = SettingsVersionDetails(info: ["CFBundleVersion": raw])
            XCTAssertEqual(details.build, raw.isEmpty || raw == "   " ? nil : "29.10.12345")
            details.copyBuild { writes.append($0) }
        }
        XCTAssertEqual(writes, ["29.10.12345"])
    }
}
