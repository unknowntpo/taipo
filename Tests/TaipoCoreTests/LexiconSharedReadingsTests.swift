import Foundation
@testable import TaipoCore
import XCTest

/// Spec 053 MF1: iOS builds a new `Decoder` per keyboard view controller; the per-character
/// readings map behind the segment panel must be built once per lexicon, not once per decoder.
final class LexiconSharedReadingsTests: XCTestCase {
    private func makeDecoder(_ lexicon: Lexicon) throws -> Decoder {
        try Decoder(lexicon: lexicon, userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-053-\(UUID().uuidString)/user.json"))
    }

    func testMF1_decodersSharingALexiconBuildCharacterReadingsOnce() throws {
        let lexicon = try Lexicon.bundled()
        let first = try makeDecoder(lexicon)
        let second = try makeDecoder(lexicon)
        let readings = first.zhuyinReadings(of: "寄")
        XCTAssertFalse(readings.isEmpty)
        XCTAssertEqual(second.zhuyinReadings(of: "寄"), readings)
        XCTAssertEqual(try makeDecoder(lexicon).zhuyinReadings(of: "記").isEmpty, false)
        XCTAssertEqual(lexicon.characterReadingsBuildCount, 1, "MF1: one readings map per lexicon")
    }
}
