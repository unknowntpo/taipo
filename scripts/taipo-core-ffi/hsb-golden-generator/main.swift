// Item #232 Phase 1 (Spec 062): writes contracts/hsb-golden/vectors.json from the Swift
// `HierarchicalSpatialCalibrator` (Spec 058) of the git ref given to scripts/taipo-core-ffi/gen-hsb-golden.sh.
// Compiled only inside that script's temporary package, against a detached worktree of the ref.
// Every input is written next to its expected output, so the Rust and Swift-FFI runners need no PRNG.
import Foundation
import TaipoIME

typealias HSB = HierarchicalSpatialCalibrator

/// SplitMix64: deterministic inputs for the generator only.
struct Rng {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func normal() -> Double {
        let u1 = max(unit(), 1e-12), u2 = unit()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

func grid(_ counts: [Int], insets: [Double], w: Double, h: Double) -> [KeyGeometry] {
    var out: [KeyGeometry] = []
    for (row, n) in counts.enumerated() {
        for c in 0..<n {
            out.append(KeyGeometry(char: "x", frame: PanelRect(x: insets[row] + Double(c) * w, y: Double(row) * h, width: w, height: h)))
        }
    }
    return out
}

let layouts: [String: (geo: [KeyGeometry], width: Double)] = [
    "zhuyin41": (grid([11, 10, 10, 10], insets: [0, 19, 19, 19], w: 38, h: 45), 420),
    "english26": (grid([10, 9, 7], insets: [0, 21, 63], w: 42, h: 54), 420),
]

func frames(_ g: [KeyGeometry]) -> [[Double]] { g.map { [$0.frame.x, $0.frame.y, $0.frame.width, $0.frame.height] } }

func json(_ data: Data) -> Any { try! JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
func rawSnapshot(_ c: HSB) -> Any {
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    return json(try! e.encode(c.snapshot))
}

func probes(_ c: HSB, layoutName: String, rng: inout Rng) -> [[String: Any]] {
    let (geo, width) = layouts[layoutName]!
    let layout = HSBKeyLayout(keys: geo, gridWidth: width)
    var out: [[String: Any]] = []
    for _ in 0..<6 {
        let k = geo[Int(rng.next() % UInt64(geo.count))].frame
        let x = k.midX + rng.normal() * 0.35 * k.width, y = k.midY + rng.normal() * 0.35 * k.height
        var row: [String: Any] = ["layout": layoutName, "x": x, "y": y]
        if let hit = c.decode(x: x, y: y, layout: layout) {
            row["index"] = hit.index; row["dxPt"] = hit.dxPt; row["dyPt"] = hit.dyPt
        }
        let p = c.compensatedPoint(x: x, y: y, layout: layout, isSecureInput: false)
        row["compX"] = p.x; row["compY"] = p.y
        out.append(row)
    }
    // Key offsets of the first key of every row in both zones (row × zone tier coverage).
    var offs: [[String: Any]] = []
    for (i, key) in layout.keys.enumerated() where key.slot.column == 0 || i == layout.keys.count - 1 {
        let o = c.keyOffset(signature: layout.signature, slot: key.slot)
        offs.append(["layout": layoutName, "index": i, "dx": o.dx, "dy": o.dy])
    }
    return out + offs.map { $0.merging(["kind": "keyOffset"]) { a, _ in a } }
}

struct Persona { let name: String; let rowDy: [Double]; let dx: Double; let sx: Double; let sy: Double }

func scenario(name: String, config: HSB.Config, configName: String, layoutNames: [String], persona: Persona, taps: Int, seed: UInt64) -> [String: Any] {
    var rng = Rng(s: seed)
    var c = HSB(config: config)
    var steps: [[String: Any]] = []
    for i in 0..<taps {
        let layoutName = layoutNames[i % layoutNames.count]
        let (geo, width) = layouts[layoutName]!
        let layout = HSBKeyLayout(keys: geo, gridWidth: width)
        let roll = rng.unit()
        var step: [String: Any] = ["layout": layoutName]
        if roll < 0.06 {
            c.cancelPendingTap(); step["op"] = "backspace"
        } else if roll < 0.10 {
            step["op"] = "confirm"; step["returned"] = c.confirmPendingTap(isSecureInput: false)
        } else if roll < 0.12 {
            step["op"] = "secureConfirm"; step["returned"] = c.confirmPendingTap(isSecureInput: true)
        } else if roll < 0.13 && i > taps / 2 && name.contains("reset") {
            c.reset(); step["op"] = "reset"
        } else {
            let index = Int(rng.next() % UInt64(geo.count))
            let key = layout.keys[index]
            let dy = persona.rowDy[min(key.slot.row, persona.rowDy.count - 1)]
            // 3% wild taps exercise the outlier gate.
            let wild = rng.unit() < 0.03 ? 1.6 : 0.0
            let x = key.frame.midX + (persona.dx + wild + rng.normal() * persona.sx) * key.frame.width
            let y = key.frame.midY + (dy + rng.normal() * persona.sy) * key.frame.height
            let secure = rng.unit() < 0.02
            let obs = c.observation(rawX: x, rawY: y, keyIndex: index, layout: layout, isSecureInput: secure)
            step["op"] = "tap"; step["x"] = x; step["y"] = y; step["index"] = index; step["secure"] = secure
            step["accepted"] = obs != nil
            step["returned"] = c.recordTap(obs, isSecureInput: secure)
        }
        step["pending"] = c.pendingTap != nil
        if (i + 1) % 40 == 0 || i == taps - 1 {
            step["snapshot"] = rawSnapshot(c)
            step["persisted"] = json(try! c.persistedData())
            step["probes"] = probes(c, layoutName: layoutName, rng: &rng)
        }
        steps.append(step)
    }
    return ["name": name, "config": configName, "steps": steps]
}

let personaA = Persona(name: "A", rowDy: [0.05, 0.24, 0.22, -0.10], dx: 0.04, sx: 0.17, sy: 0.17)
let personaB = Persona(name: "B", rowDy: [-0.02, 0.0, 0.03, 0.01], dx: -0.27, sx: 0.12, sy: 0.14)

var scenarios: [[String: Any]] = []
scenarios.append(scenario(name: "personaA-zhuyin-default", config: .default, configName: "default", layoutNames: ["zhuyin41"], persona: personaA, taps: 320, seed: 20_261_217))
scenarios.append(scenario(name: "personaB-two-grids-default", config: .default, configName: "default", layoutNames: ["zhuyin41", "english26"], persona: personaB, taps: 240, seed: 7))
scenarios.append(scenario(name: "personaA-four-tier-research-reset", config: .fourTierResearch, configName: "fourTierResearch", layoutNames: ["zhuyin41"], persona: personaA, taps: 200, seed: 99))

// Snapshot decode / sanitize cases: input JSON text -> sanitized raw snapshot.
let decodeInputs: [String] = [
    #"{"tables":{},"version":2}"#,
    #"{"tables":{},"version":1}"#,
    #"not json"#,
    #"{"tables":{"11-10-10-10":{"global":{"sumDx":1,"sumDy":0.5,"weight":6},"zones":{"l":{"sumDx":1,"sumDy":0.5,"weight":6}},"rows":{"1,l":{"sumDx":0.5,"sumDy":0.5,"weight":3}}}},"version":2}"#,
    #"{"tables":{"11-10-10-10":{"global":{"sumDx":1,"sumDy":0,"weight":6},"zones":{},"rows":{"4,l":{"sumDx":0,"sumDy":0,"weight":1}}}},"version":2}"#,
    #"{"tables":{"11-10-10-10":{"global":{"sumDx":13,"sumDy":0,"weight":6},"zones":{},"rows":{}}},"version":2}"#,
    #"{"tables":{"11-10-10-10":{"global":{"sumDx":0,"sumDy":0,"weight":31},"zones":{},"rows":{}}},"version":2}"#,
    #"{"tables":{"011-10":{"global":{"sumDx":0,"sumDy":0,"weight":1},"zones":{},"rows":{}}},"version":2}"#,
    #"{"tables":{"11-10":{"global":{"sumDx":0,"sumDy":0,"weight":1},"zones":{"x":{"sumDx":0,"sumDy":0,"weight":1}},"rows":{}}},"version":2}"#,
    #"{"tables":{"11-10":{"global":{"sumDx":0,"sumDy":0,"weight":1},"zones":{}}},"version":2}"#,
    #"{"tables":{"11-10":{"global":{"sumDx":0,"sumDy":0,"weight":1,"clock":9223372036854775807},"zones":{},"rows":{"+1,l":{"sumDx":0,"sumDy":0,"weight":1}}}},"version":2}"#,
    #"{"tables":{"11-10":{"global":{"sumDx":0.2,"sumDy":0,"weight":2},"zones":{},"rows":{"1,r":{"sumDx":0.2,"sumDy":0,"weight":2}}},"7":{"global":{"sumDx":0,"sumDy":0,"weight":1},"zones":{},"rows":{}}},"version":2}"#,
]
let decodeCases: [[String: Any]] = decodeInputs.map { input in
    let s = HSB.Snapshot.decode(Data(input.utf8))
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    return ["json": input, "config": "default", "expected": json(try! e.encode(s))]
}

let zh = HSBKeyLayout(keys: layouts["zhuyin41"]!.geo, gridWidth: 420)
let migrateInputs: [[Double]] = [[0.1, 0.2, -0.1, 0.05, 40, 3], [0.3, -0.4, 0, 0, 0, 12], [0, 0, 0, 0, 0, 0], [.nan, 0.1, 0.2, 0.2, 5, 5]]
let migrateCases: [[String: Any]] = migrateInputs.map { v in
    let legacy = TouchOffsetCalibrator.Snapshot(leftDx: v[0], leftDy: v[1], rightDx: v[2], rightDy: v[3], leftCount: Int(v[4]), rightCount: Int(v[5]))
    let s = HSB.Snapshot.migrating(legacy, layout: zh)
    let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
    return ["leftDx": v[0].isNaN ? "nan" : v[0] as Any, "leftDy": v[1], "rightDx": v[2], "rightDy": v[3],
            "leftCount": Int(v[4]), "rightCount": Int(v[5]), "signature": zh.signature, "expected": json(try! e.encode(s))]
}

let args = CommandLine.arguments
let doc: [String: Any] = [
    "schema": 1,
    "source": ["ref": args[2], "commit": args[3], "file": "Sources/TaipoIME/HierarchicalSpatialCalibrator.swift", "fileBlob": args[4]],
    "tolerance": 1e-9,
    "layouts": layouts.mapValues { ["gridWidth": $0.width, "frames": frames($0.geo)] },
    "scenarios": scenarios,
    "decodeCases": decodeCases,
    "migrateCases": migrateCases,
]
let data = try! JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])
try! data.write(to: URL(fileURLWithPath: args[1]))
print("wrote \(args[1]) (\(data.count) bytes)")
