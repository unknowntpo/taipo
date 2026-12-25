import Foundation
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import XCTest

/// iOS sends the `<ios>` domain prefix after `<bos>` on every Key2Text load (Key2Text v4.2 and later).
final class IOSKey2TextDomainPrefixTests: XCTestCase {
    func testIOSUsesIOSDomainPrefix() {
        XCTAssertEqual(IOSKey2TextEngine.domainPrefix, .ios)
    }

    func testDefaultLoaderSendsIOSDomainTokenWithBundledModel() throws {
        _ = try requireBundledKey2TextV4()
        for (variant, modelDir) in IOSKey2TextEngine.bundledModelDirectories {
            let converter = try IOSKey2TextEngine.defaultConverterLoader(modelDir, .cpuOnly)
            XCTAssertEqual(converter.domainPrefix, .ios)
            // The key tokenizers of v2p9a-30k and v4.2 declare `"ios": 101`.
            XCTAssertEqual(converter.domainTokenID, 101)
            let output = try converter.convert("ni hao")
            XCTAssertFalse(output.isEmpty, "\(variant) decode with <ios> returned empty output")
        }
    }
}
