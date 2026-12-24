import Foundation
import TaipoIME
import TaipoRustCore
import XCTest

final class RustSpatialPipelineTests: XCTestCase {
    func testRZ1AsymmetricTwoZoneSnapshotMatchesSwift() throws {
        let pipeline = try XCTUnwrap(RustSpatialPipeline(snapshot: Data("{}".utf8)))
        let keys = [
            KeyGeometry(char: "a", frame: PanelRect(x: 190, y: 0, width: 20, height: 40)),
            KeyGeometry(char: "b", frame: PanelRect(x: 210, y: 0, width: 20, height: 40)),
            KeyGeometry(char: "c", frame: PanelRect(x: 190, y: 40, width: 20, height: 40)),
            KeyGeometry(char: "d", frame: PanelRect(x: 210, y: 40, width: 20, height: 40)),
        ]
        XCTAssertTrue(pipeline.setLayout(keys.map {
            .init(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height)
        }, gridWidth: 420))

        let snapshot: RustSpatialPipeline.TwoZoneSnapshot = (left: (-0.25, 0.13, 4), right: (0.21, -0.18, 8))
        let swift = TouchOffsetCalibrator(snapshot: .init(
            leftDx: -0.25, leftDy: 0.13, rightDx: 0.21, rightDy: -0.18, leftCount: 4, rightCount: 8
        ))
        for (x, y) in [(209.0, 17.0), (211.0, 28.0)] {
            let point = swift.compensatedPoint(x: x, y: y, keyboardWidth: 420, unitKeyWidth: 20, keyHeight: 40)
            let geometric = try XCTUnwrap(InvisibleTouchResolver.geometricKey(atX: point.x, y: point.y, keys: keys))
            let raw = try XCTUnwrap(InvisibleTouchResolver.geometricKey(atX: x, y: y, keys: keys))
            XCTAssertNotEqual(geometric.char, raw.char)
            let expected = try XCTUnwrap(SpatialTouchNormalizer.computeTopKSoftKeys(
                x: point.x, y: point.y, keys: keys, unitKeyWidth: 20, keyHeight: 40
            ))
            let tap = try XCTUnwrap(pipeline.resolve(x: x, y: y, calibrated: false, twoZone: snapshot,
                                                     softKeys: true, secure: false))
            XCTAssertEqual(keys[tap.index].char, geometric.char)
            XCTAssertEqual(tap.candidates.map { keys[$0.index].char }, expected.candidates.map(\.key))
            for (actual, expected) in zip(tap.candidates, expected.candidates) {
                XCTAssertEqual(actual.probability, expected.probability, accuracy: 1e-6)
            }
        }
    }
}
