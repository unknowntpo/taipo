import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
import Testing
import TaipoCore
import TaipoIME

@Suite struct RustSpatialZhuyinGoldenTests {
    struct Tap: Codable, Equatable {
        let x: Double
        let y: Double
        let secure: Bool
        let usesCalibration: Bool
        let usesTwoZone: Bool?
        let wantsSoftKeys: Bool
        let key: Int
        let indices: [Int]
        let probabilities: [Float]
    }

    struct Layout: Codable, Equatable {
        let width: Double
        let frames: [[Double]]
        let snapshot: String
        let twoZone: TouchOffsetCalibrator.Snapshot
        let taps: [Tap]
    }

    private static var contract: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contracts/hsb-golden")
    }

    private static var regenerate: Bool {
        ProcessInfo.processInfo.environment["TAIPO_REGENERATE_SPATIAL_GOLDEN"] == "1"
    }

    @Test("RZ1: Swift calibration, geometric key and soft keys match the checked-in parity vectors")
    func RZ1SpatialGolden() throws {
        let vectors = try [
            Self.layout(rows: [11, 10, 10, 10], dx: 32, gap: 4),
            Self.layout(rows: [10, 10, 9, 7], dx: 35, gap: 5),
        ]
        let url = Self.contract.appendingPathComponent("spatial-pipeline.json")
        if Self.regenerate {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try (encoder.encode(vectors) + Data([10])).write(to: url)
        } else {
            let reference = try JSONDecoder().decode([Layout].self, from: Data(contentsOf: url))
            #expect(reference == vectors)
        }
    }

    @Test("RZ2: password input cannot stage observations or return soft keys")
    func RZ2SecureInput() throws {
        let vectors = try Self.layout(rows: [11, 10, 10, 10], dx: 32, gap: 4)
        #expect(vectors.taps.contains { $0.secure })
        #expect(vectors.taps.filter(\.secure).allSatisfy { $0.indices.isEmpty })
        let rect = PanelRect(x: 0, y: 0, width: 32, height: 43)
        let layout = HSBKeyLayout(keys: [KeyGeometry(char: "a", frame: rect)], gridWidth: 32)
        var calibrator = HierarchicalSpatialCalibrator()
        let tap = try #require(calibrator.observation(rawX: 18, rawY: 22, keyIndex: 0, layout: layout, isSecureInput: false))
        calibrator.recordTap(tap, isSecureInput: false)
        #expect(calibrator.observation(rawX: 18, rawY: 22, keyIndex: 0, layout: layout, isSecureInput: true) == nil)
        let recorded = calibrator.recordTap(tap, isSecureInput: true)
        #expect(!recorded)
        #expect(calibrator.pendingTap == nil)
        #expect(calibrator.snapshot == .empty)
    }

    @Test("RZ3: the bundled Swift lexicon matches the reverse-reading and homophone fixtures")
    func RZ3LexiconGolden() throws {
        let lexicon = try Lexicon.bundled()
        let readings = lexicon.singleCharacterReadings()
        let rows = readings.keys.sorted().map { character in
            let keys = readings[character, default: []].map { $0.replacingOccurrences(of: " ", with: "_") }
            return "\(character)\t\(keys.joined(separator: "\t"))\n"
        }.joined()
        let url = Self.contract.appendingPathComponent("zhuyin-readings.tsv")
        let syllables = lexicon.singleCharacterSyllables()
        let forward = syllables.map { "\($0.keys)\t\(String($0.characters))\t\($0.logWeight)\n" }.joined()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let decoder = try Decoder(lexicon: lexicon, userDictionaryURL: root.appendingPathComponent("empty.json"))
        let exact = Set(readings.values.flatMap { $0 }).sorted().map { keys in
            let candidates = decoder.exactChineseEntries(forKeys: keys, limit: .max)
            return keys + "\t" + candidates.map(\.text).joined() + "\n"
        }.joined()
        let exactURL = Self.contract.appendingPathComponent("zhuyin-exact.tsv")
        let forwardURL = Self.contract.appendingPathComponent("zhuyin-homophones.tsv")
        if Self.regenerate {
            try Data(rows.utf8).write(to: url)
            try Data(forward.utf8).write(to: forwardURL)
            try Data(exact.utf8).write(to: exactURL)
        } else {
            #expect(try String(contentsOf: url, encoding: .utf8) == rows)
            #expect(try String(contentsOf: exactURL, encoding: .utf8) == exact)
            let expected = try String(contentsOf: forwardURL, encoding: .utf8).split(separator: "\n")
            #expect(expected.count == syllables.count)
            for (row, syllable) in zip(expected, syllables) {
                let fields = row.split(separator: "\t")
                #expect(fields.count == 3)
                #expect(fields[0] == syllable.keys)
                #expect(fields[1] == String(syllable.characters))
                #expect(abs((Double(fields[2]) ?? .infinity) - syllable.logWeight) < 1e-9)
            }
        }
    }

    @Test("RZ3: the bundled source matches the independent full-table baseline")
    func RZ3LexiconBaseline() throws {
        let source = Self.contract.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TaipoCore/Resources/zh.tsv")
        let data = try Data(contentsOf: source)
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "d51106487d5cc03c4d7cebea7f4776f358890e62299fa53bb4c4af287614db6e")
        #endif
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.split(separator: "\t") }
        let singles = rows.filter { $0[1].unicodeScalars.count == 1 }
        #expect(singles.count == 14_383)
        #expect(Set(singles.map { $0[0] }).count == 1_361)
        #expect(Set(singles.flatMap { $0[1].unicodeScalars }).count == 13_161)
        #expect(Set(singles.map { String($0[1]) }).count == 13_159)
    }

    private static func layout(rows: [Int], dx: Double, gap: Double) throws -> Layout {
        let width = 420.0
        var keys: [KeyGeometry] = []
        for (row, count) in rows.enumerated() {
            let inset = Double(rows[0] - count) * (dx + gap) / 2
            for column in 0..<count {
                let label = Character(UnicodeScalar(65 + keys.count)!)
                let frame = PanelRect(x: inset + Double(column) * (dx + gap), y: Double(row) * 48,
                                      width: dx, height: 43)
                keys.append(KeyGeometry(char: label, frame: frame))
            }
        }
        let layout = HSBKeyLayout(keys: keys, gridWidth: width)
        var calibrator = HierarchicalSpatialCalibrator()
        for i in 0..<80 {
            let index = (i * 11 + 3) % keys.count
            let frame = keys[index].frame
            let observation = try #require(calibrator.observation(
                rawX: frame.midX + (index.isMultiple(of: 2) ? -4 : 7),
                rawY: frame.midY + 5, keyIndex: index, layout: layout, isSecureInput: false
            ))
            let recorded = calibrator.observe(observation, isSecureInput: false)
            #expect(recorded)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshot = String(decoding: try encoder.encode(calibrator.snapshot), as: UTF8.self)
        let twoZone = TouchOffsetCalibrator(snapshot: .init(
            leftDx: -0.25, leftDy: 0.13, rightDx: 0.21, rightDy: -0.18, leftCount: 3, rightCount: 15
        ))
        var taps: [Tap] = []
        // The row gap ties edge distances at x=30 but the stagger gives different center distances.
        // The distant tap makes some soft-key probabilities underflow.
        let points = [(dx / 2, 21.5), (dx + gap / 2, 21.5), (-10, -10), (430, 168),
                      (97.25, 49.75), (212.4, 112.8), (111.2, 66.33), (387.19, 85.75),
                      (30, 45.5), (-10_000, 21.5), (210, 68), (209, 68), (170, 68), ((210.0).nextDown, 68)]
        for (x, y) in points {
            for (secure, calibrated, softKeys, usesTwoZone) in [(false, false, true, false),
                (false, true, true, false), (false, true, false, false), (true, true, true, false),
                (false, false, true, true), (true, false, true, true)] {
                let point: (x: Double, y: Double)
                if usesTwoZone {
                    point = twoZone.compensatedPoint(x: x, y: y, keyboardWidth: width, unitKeyWidth: dx,
                                                     keyHeight: 43, isSecureInput: secure)
                } else if calibrated {
                    point = calibrator.compensatedPoint(x: x, y: y, layout: layout, isSecureInput: secure)
                } else {
                    point = (x, y)
                }
                let geometric = try #require(InvisibleTouchResolver.geometricKey(atX: point.x, y: point.y, keys: keys))
                let keyIndex = try #require(keys.firstIndex(of: geometric))
                let soft = softKeys && !secure
                    ? SpatialTouchNormalizer.computeTopKSoftKeys(x: point.x, y: point.y, keys: keys,
                                                                 unitKeyWidth: dx, keyHeight: 43)?.candidates ?? []
                    : []
                let indices = try soft.map { candidate in
                    try #require(keys.firstIndex { $0.char == candidate.key })
                }
                taps.append(Tap(x: x, y: y, secure: secure, usesCalibration: calibrated,
                                usesTwoZone: usesTwoZone ? true : nil, wantsSoftKeys: softKeys,
                                key: keyIndex, indices: indices, probabilities: soft.map(\.probability)))
            }
        }
        return Layout(width: width, frames: keys.map { [$0.frame.x, $0.frame.y, $0.frame.width, $0.frame.height] },
                      snapshot: snapshot, twoZone: twoZone.snapshot, taps: taps)
    }
}
