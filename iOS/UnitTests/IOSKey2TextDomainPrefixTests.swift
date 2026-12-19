import Foundation
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import XCTest

/// iOS sends the `<ios>` domain prefix after `<bos>` on every Key2Text load (Key2Text v4.2).
final class IOSKey2TextDomainPrefixTests: XCTestCase {
    func testIOSUsesIOSDomainPrefix() {
        XCTAssertEqual(IOSKey2TextEngine.domainPrefix, .ios)
    }

    func testDefaultLoaderSendsIOSDomainTokenWithBundledModel() throws {
        let modelDir = try requireBundledKey2TextV4()
        let converter = try IOSKey2TextEngine.defaultConverterLoader(modelDir, .cpuOnly)
        XCTAssertEqual(converter.domainPrefix, .ios)
        // The bundled Key2Text v4.2 key tokenizer declares `"ios": 101`.
        XCTAssertEqual(converter.domainTokenID, 101)
        let output = try converter.convert("ni hao")
        XCTAssertFalse(output.isEmpty, "v4.2 decode with <ios> returned empty output")
    }
}
