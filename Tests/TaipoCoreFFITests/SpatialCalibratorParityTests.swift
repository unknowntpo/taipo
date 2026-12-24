// Item #232 Phase 1 (Spec 062): the Rust HSB calibrator through UniFFI replays contracts/hsb-golden/vectors.json,
// written by the Swift `HierarchicalSpatialCalibrator` (Spec 058) of the pinned ios-1p1-phase2 commit.
// Opt-in package only: scripts/build-taipo-core-xcframework.sh && swift test --package-path Packages/TaipoCoreFFI
import Foundation
import TaipoRustCore
import XCTest

final class SpatialCalibratorParityTests: XCTestCase {
    /// Spec 062 allows 1e-5; this suite uses 1e-9 (relative). The largest observed difference is about 5.7e-14:
    /// results agree to the last few bits, not bit for bit (the comparison also covers JSON number parsing).
    private let tolerance = 1e-9

    private struct MissingFixture: Error, CustomStringConvertible {
        let description: String
    }

    private static func repoFile(_ relative: String) throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir.deleteLastPathComponent()
        }
        // A missing golden file is a failure, never a skip.
        throw MissingFixture(description: "\(relative) not found above \(#filePath)")
    }

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: try Self.repoFile("contracts/hsb-golden/vectors.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func layouts(_ v: [String: Any]) throws -> [String: TaipoKeyLayout] {
        let raw = try XCTUnwrap(v["layouts"] as? [String: [String: Any]])
        return try raw.mapValues { l in
            let frames = try XCTUnwrap(l["frames"] as? [[Double]]).map { KeyRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
            return try TaipoKeyLayout(frames: frames, gridWidth: try XCTUnwrap(l["gridWidth"] as? Double))
        }
    }

    private func config(_ name: String) -> HsbConfig {
        name == "fourTierResearch" ? hsbFourTierResearchConfig() : hsbDefaultConfig()
    }

    /// Structural JSON equality with a numeric tolerance.
    private func assertSame(_ a: Any, _ b: Any, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        switch (a, b) {
        case let (x as NSNumber, y as NSNumber):
            XCTAssertEqual(x.doubleValue, y.doubleValue, accuracy: tolerance * (1 + max(abs(x.doubleValue), abs(y.doubleValue))), path, file: file, line: line)
        case let (x as [String: Any], y as [String: Any]):
            XCTAssertEqual(Set(x.keys), Set(y.keys), path, file: file, line: line)
            for (k, v) in x { if let w = y[k] { assertSame(v, w, "\(path).\(k)", file: file, line: line) } }
        case let (x as [Any], y as [Any]):
            XCTAssertEqual(x.count, y.count, path, file: file, line: line)
            for (i, (p, q)) in zip(x, y).enumerated() { assertSame(p, q, "\(path)[\(i)]", file: file, line: line) }
        default:
            XCTAssertEqual("\(a)", "\(b)", path, file: file, line: line)
        }
    }

    private func parse(_ s: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(s.utf8)) }

    func testUF5ScenariosMatchSwiftGoldenVectors() throws {
        // "UF5: Rust HSB through UniFFI matches the Swift HSB golden vectors (returns, pending tap, snapshots, decode, offsets)"
        let v = try vectors()
        let grids = try layouts(v)
        var checkpoints = 0, steps = 0, decodeProbes = 0, offsetProbes = 0
        let scenarios = try XCTUnwrap(v["scenarios"] as? [[String: Any]])
        XCTAssertEqual(scenarios.count, 3)
        for sc in scenarios {
            let name = sc["name"] as! String
            let c = TaipoSpatialCalibrator(config: config(sc["config"] as! String), snapshotJson: nil)
            for (i, step) in (sc["steps"] as! [[String: Any]]).enumerated() {
                let at = "\(name) step \(i)"
                steps += 1
                let layout = grids[step["layout"] as! String]!
                switch step["op"] as! String {
                case "tap":
                    let secure = step["secure"] as! Bool
                    let obs = c.observation(rawX: step["x"] as! Double, rawY: step["y"] as! Double,
                                            keyIndex: UInt32(step["index"] as! Int), layout: layout, isSecureInput: secure)
                    XCTAssertEqual(obs != nil, step["accepted"] as! Bool, at)
                    XCTAssertEqual(c.recordTap(observation: obs, isSecureInput: secure), step["returned"] as! Bool, at)
                case "backspace": c.cancelPendingTap()
                case "confirm": XCTAssertEqual(c.confirmPendingTap(isSecureInput: false), step["returned"] as! Bool, at)
                case "secureConfirm": XCTAssertEqual(c.confirmPendingTap(isSecureInput: true), step["returned"] as! Bool, at)
                case "reset": c.reset()
                default: XCTFail("unknown op \(at)")
                }
                XCTAssertEqual(c.hasPendingTap(), step["pending"] as! Bool, at)
                guard let snapshot = step["snapshot"] else { continue }
                checkpoints += 1
                assertSame(try parse(c.memorySnapshotJson()), snapshot, "\(at) snapshot")
                assertSame(try parse(c.persistedJson()), step["persisted"]!, "\(at) persisted")
                for p in step["probes"] as! [[String: Any]] {
                    let pl = grids[p["layout"] as! String]!
                    if p["kind"] as? String == "keyOffset" {
                        let o = try XCTUnwrap(c.keyOffset(layout: pl, index: UInt32(p["index"] as! Int)))
                        XCTAssertEqual(o.dx, p["dx"] as! Double, accuracy: tolerance, at)
                        XCTAssertEqual(o.dy, p["dy"] as! Double, accuracy: tolerance, at)
                        offsetProbes += 1
                        continue
                    }
                    let (x, y) = (p["x"] as! Double, p["y"] as! Double)
                    let hit = try XCTUnwrap(c.decode(x: x, y: y, layout: pl))
                    decodeProbes += 1
                    XCTAssertEqual(Int(hit.index), p["index"] as! Int, at)
                    XCTAssertEqual(hit.dxPt, p["dxPt"] as! Double, accuracy: tolerance, at)
                    XCTAssertEqual(hit.dyPt, p["dyPt"] as! Double, accuracy: tolerance, at)
                    let top = c.topCandidates(x: x, y: y, layout: pl, limit: 3)
                    XCTAssertEqual(top.count, 3)
                    XCTAssertEqual(top.first?.index, hit.index, "\(at) top-3 starts with decode")
                    let comp = c.compensatedPoint(x: x, y: y, layout: pl, isSecureInput: false)
                    XCTAssertEqual(comp.x, p["compX"] as! Double, accuracy: tolerance, at)
                    XCTAssertEqual(comp.y, p["compY"] as! Double, accuracy: tolerance, at)
                    let secure = c.compensatedPoint(x: x, y: y, layout: pl, isSecureInput: true)
                    XCTAssertEqual(secure, HsbPoint(x: x, y: y), "Secure Input never shifts")
                }
            }
        }
        // Exact sizes of the pinned vectors.json (Spec 062 UF5): a truncated file fails here.
        XCTAssertEqual(steps, 760)
        XCTAssertEqual(checkpoints, 19)
        XCTAssertEqual(decodeProbes, 19 * 6)
        XCTAssertGreaterThan(offsetProbes, 0)
    }

    func testUF5SnapshotDecodeAndMigrationMatchSwift() throws {
        // "UF5: Rust HSB snapshot decode, sanitize and two-zone migration match Swift"
        let v = try vectors()
        let decodeCases = try XCTUnwrap(v["decodeCases"] as? [[String: Any]])
        let migrateCases = try XCTUnwrap(v["migrateCases"] as? [[String: Any]])
        XCTAssertEqual(decodeCases.count, 12)
        XCTAssertEqual(migrateCases.count, 4)
        for case_ in decodeCases {
            let c = TaipoSpatialCalibrator(config: config(case_["config"] as! String), snapshotJson: case_["json"] as? String)
            assertSame(try parse(c.memorySnapshotJson()), case_["expected"]!, case_["json"] as! String)
        }
        for m in migrateCases {
            let json = hsbMigrateTwoZone(leftDx: (m["leftDx"] as? Double) ?? .nan, leftDy: m["leftDy"] as! Double,
                                         rightDx: m["rightDx"] as! Double, rightDy: m["rightDy"] as! Double,
                                         leftCount: Int64(m["leftCount"] as! Int), rightCount: Int64(m["rightCount"] as! Int),
                                         signature: m["signature"] as! String, config: hsbDefaultConfig())
            assertSame(try parse(json), m["expected"]!, "migrate \(m)")
        }
    }

    func testUF6PersistRoundTripAndAtomicReset() throws {
        // "UF6: persisted JSON reloads to the same offsets, reset clears state and staged tap in one call"
        let v = try vectors()
        let zh = try layouts(v)["zhuyin41"]!
        let c = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: nil)
        for i in 0..<200 {
            let idx = UInt32(i % 41)
            let r = KeyRectIndexCenter(zh, idx)
            XCTAssertTrue(c.observeTap(rawX: r.x + 4, rawY: r.y + 9, keyIndex: idx, layout: zh, isSecureInput: false))
        }
        // Secure Input: neither the full in-memory state nor the staged tap changes.
        let stateBefore = c.memorySnapshotJson()
        XCTAssertFalse(c.observeTap(rawX: 0, rawY: 0, keyIndex: 0, layout: zh, isSecureInput: true), "Secure Input never updates")
        XCTAssertFalse(c.observeTap(rawX: 25, rawY: 30, keyIndex: 0, layout: zh, isSecureInput: true))
        XCTAssertNil(c.observation(rawX: 25, rawY: 30, keyIndex: 0, layout: zh, isSecureInput: true))
        XCTAssertFalse(c.recordTap(observation: c.observation(rawX: 25, rawY: 30, keyIndex: 0, layout: zh, isSecureInput: false), isSecureInput: true))
        XCTAssertFalse(c.hasPendingTap(), "Secure Input drops the staged tap")
        XCTAssertEqual(c.memorySnapshotJson(), stateBefore)
        let disk = c.persistedJson()
        let reloaded = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: disk)
        XCTAssertEqual(reloaded.persistedJson(), disk, "a second pass is identical")
        // The reloaded in-memory state is exactly what was on disk.
        assertSame(try parse(reloaded.memorySnapshotJson()), try parse(disk), "reloaded state")
        // What the disk format guarantees, per cell: every zone and row cell on disk exists in memory, its weight is
        // the largest of 5/10/20/40 not above the memory weight, and its mean is within half a 1/32-key step.
        // Per-key offsets are not bounded by 1/32 key: bucketing the weight changes the shrinkage (the Swift golden
        // checkpoints themselves differ by up to about 0.105 key after a reload).
        let mem = try XCTUnwrap((try parse(c.memorySnapshotJson()) as? [String: Any])?["tables"] as? [String: [String: Any]])
        let dsk = try XCTUnwrap((try parse(disk) as? [String: Any])?["tables"] as? [String: [String: Any]])
        let sig = zh.signature()
        var cells = 0, dense = 0
        for tier in ["zones", "rows"] {
            let m = try XCTUnwrap(mem[sig]?[tier] as? [String: [String: Double]])
            let d = try XCTUnwrap(dsk[sig]?[tier] as? [String: [String: Double]])
            dense += m.values.filter { $0["weight"]! >= 5 }.count // sparse cells (weight < 5) are never written
            for (key, dc) in d {
                let mc = try XCTUnwrap(m[key], "\(tier) \(key) only on disk")
                let (dw, mw) = (dc["weight"]!, mc["weight"]!)
                XCTAssertEqual(dw, [5.0, 10, 20, 40].last { $0 <= mw }, "\(tier) \(key) weight bucket")
                for axis in ["sumDx", "sumDy"] {
                    XCTAssertEqual(dc[axis]! / dw, mc[axis]! / mw, accuracy: 1.0 / 64.0 + 1e-12, "\(tier) \(key) \(axis) mean")
                }
                cells += 1
            }
        }
        XCTAssertEqual(cells, dense, "every cell with weight >= 5 is persisted")
        XCTAssertGreaterThanOrEqual(cells, 8)
        XCTAssertEqual(zh.keyCount(), 41)
        let a = try XCTUnwrap(c.keyOffset(layout: zh, index: 12)), b = try XCTUnwrap(reloaded.keyOffset(layout: zh, index: 12))
        XCTAssertEqual(a.dx, b.dx, accuracy: 1.0 / 32.0)
        XCTAssertEqual(a.dy, b.dy, accuracy: 1.0 / 32.0)
        for idx in 0..<zh.keyCount() {
            XCTAssertNotEqual(try XCTUnwrap(reloaded.keyOffset(layout: zh, index: idx)).dy, 0, "key \(idx) has a learned offset")
        }
        XCTAssertNil(c.keyOffset(layout: zh, index: 41))
        _ = c.recordTap(observation: c.observation(rawX: 20, rawY: 22, keyIndex: 0, layout: zh, isSecureInput: false), isSecureInput: false)
        XCTAssertTrue(c.hasPendingTap())
        c.reset()
        XCTAssertFalse(c.hasPendingTap())
        XCTAssertEqual(try parse(c.memorySnapshotJson()) as? NSDictionary, ["tables": [:], "version": 2] as NSDictionary)
    }

    func testUF16NonFiniteLayoutsAreRejectedAndNonFiniteTapsDecodeToNothing() throws {
        // "UF16: NaN, infinite or non-positive layout values throw instead of aborting; NaN, infinite or 1e300 taps give nil and []"
        let ys: [Double] = [9, .nan, .nan, 7, 18, .nan, 23, 14, 12, 13, 6, .nan, .nan, 25, 31, 14, 27, .nan, 13, 7, 8]
        XCTAssertThrowsError(try TaipoKeyLayout(frames: ys.map { KeyRect(x: 0, y: $0, width: 1, height: 1) }, gridWidth: 1)) {
            guard case .InvalidArgument = $0 as? TaipoCoreError else { return XCTFail("\($0)") }
        }
        let ok = KeyRect(x: 0, y: 0, width: 1, height: 1)
        for bad in [Double.nan, .infinity, -.infinity] {
            for r in [KeyRect(x: bad, y: 0, width: 1, height: 1), KeyRect(x: 0, y: bad, width: 1, height: 1),
                      KeyRect(x: 0, y: 0, width: bad, height: 1), KeyRect(x: 0, y: 0, width: 1, height: bad)] {
                XCTAssertThrowsError(try TaipoKeyLayout(frames: [r], gridWidth: 1))
            }
            XCTAssertThrowsError(try TaipoKeyLayout(frames: [ok], gridWidth: bad))
        }
        XCTAssertThrowsError(try TaipoKeyLayout(frames: [KeyRect(x: 0, y: 0, width: 0, height: 1)], gridWidth: 1))
        XCTAssertThrowsError(try TaipoKeyLayout(frames: [ok], gridWidth: 0))
        XCTAssertThrowsError(try TaipoKeyLayout(frames: (0...256).map { KeyRect(x: 0, y: Double($0), width: 1, height: 1) }, gridWidth: 1))
        XCTAssertEqual(try TaipoKeyLayout(frames: (0..<256).map { KeyRect(x: 0, y: Double($0), width: 1, height: 1) }, gridWidth: 1).keyCount(), 256)

        let unit = try TaipoKeyLayout(frames: [ok], gridWidth: 1)
        let c = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: nil)
        for x in [Double.nan, .infinity, -.infinity, 1e300] {
            XCTAssertNil(c.decode(x: x, y: 0, layout: unit), "\(x)")
            XCTAssertEqual(c.topCandidates(x: x, y: 0, layout: unit, limit: 3), [], "\(x)")
            XCTAssertNil(c.decode(x: 0, y: x, layout: unit), "\(x)")
            XCTAssertEqual(c.topCandidates(x: 0, y: x, layout: unit, limit: 3), [], "\(x)")
        }
        XCTAssertEqual(c.topCandidates(x: 0.5, y: 0.5, layout: unit, limit: 3).map(\.index), [0])
    }

    private func KeyRectIndexCenter(_ layout: TaipoKeyLayout, _ index: UInt32) -> (x: Double, y: Double) {
        // The zhuyin41 grid: 38 x 45 pt keys, rows 1-3 inset 19 pt (see the generator).
        let slot = layout.slot(index: index)!
        let inset = slot.row == 0 ? 0.0 : 19.0
        return (inset + Double(slot.column) * 38 + 19, Double(slot.row) * 45 + 22.5)
    }
}
