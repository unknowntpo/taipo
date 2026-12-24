// Spec 079 CP7: compiled ONLY into the no-Rust CI overlay (`scripts/ci-ios-sim/project.yml`) for TaipoIOSUnitTests.
// Proves the public CompositionCore v2 Swift surface compiles and cleanly degrades without Rust linked, with zero
// dynamic `isLinked` skipping. Excluded from the Rust-linked overlay via `sources:REPLACE`.
import Foundation
import TaipoCore
import TaipoRustCore
import XCTest

final class NoRustCompositionSurfaceTests: XCTestCase {
    func testNoRustSurfaceCompilesAndDegradesCleanly() throws {
        XCTAssertFalse(TaipoRustCoreInfo.isLinked)
        XCTAssertNil(TaipoRustCoreInfo.rustVersion)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-norust-\(UUID().uuidString).json")
        let provider = PersonalMemoryProvider.rust(isEnabled: { true }, isSecureInput: { false })
        XCTAssertNil(provider.openGuarded(url: url))

        // Construct public and nested types from outside `TaipoRustCore`.
        let settings = RustCompositionSettings(segmentPrefix: true, learning: true)
        let keyProb = RustCompositionKeyProb(ch: "a", prob: 0.9)
        let touch = RustCompositionTouch(x: 10, y: 20, keyProbs: [keyProb])
        let candidate = RustCompositionCandidate(text: "好", kind: .sentence)
        let replyRow = RustCompositionReplyRow(text: "好", margins: [0.5])
        let hint = RustCompositionHint(keys: "cl3", text: "好")
        let sendWait = RustCompositionSendWait(token: 1, kind: .confirm)
        let snapshot = RustCandidatePressSnapshot(revision: 1, text: candidate.text, kind: candidate.kind)
        let event = RustCompositionEvent.key(ch: "c", touch: touch)
        let passKey = RustCompositionPassKey.flick(.left)
        let clockReading = PersonalMemoryClockReading.finite(1_700_000_000)

        XCTAssertEqual(settings.segmentPrefix, true)
        XCTAssertEqual(replyRow.margins, [0.5])
        XCTAssertEqual(hint.keys, "cl3")
        XCTAssertEqual(sendWait.kind, .confirm)
        XCTAssertEqual(snapshot.kind, .sentence)
        XCTAssertEqual(event, .key(ch: "c", touch: touch))
        XCTAssertEqual(passKey, .flick(.left))
        XCTAssertEqual(clockReading, .finite(1_700_000_000))

        let core1 = RustCompositionCoreFactory.make(
            settings: settings,
            memoryHandle: nil,
            applier: .replaceAfterDecode
        )
        XCTAssertNil(core1)

        let core2 = try RustCompositionCoreFactory.makeWithTsv(
            settings: settings,
            zhTsv: "cl3\t好\t100\n",
            memoryHandle: nil,
            applier: .hintBeforeDecode
        )
        XCTAssertNil(core2)
    }
}
