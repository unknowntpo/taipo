import Foundation
import TaipoIME
import Testing

private let width420: Double = 420.0
private let grid420: Double = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: width420)
private let keys420: [KeyGeometry] = GboardZhuyinGeometry.makeKeys(keyboardWidth: width420)
private let layout420 = HSBKeyLayout(keys: keys420, gridWidth: grid420)

private func index(_ ch: Character) -> Int { keys420.firstIndex { $0.char == ch }! }

/// Confirms `count` taps on `ch` offset by `(dxPt, dyPt)` from its center.
private func feed(_ c: inout HierarchicalSpatialCalibrator, _ ch: Character, dxPt: Double, dyPt: Double, count: Int) {
    let i = index(ch)
    let f = keys420[i].frame
    for _ in 0..<count {
        let obs = c.observation(rawX: f.midX + dxPt, rawY: f.midY + dyPt, keyIndex: i, layout: layout420, isSecureInput: false)!
        let updated = c.observe(obs, isSecureInput: false)
        #expect(updated)
    }
}

private typealias HSB = HierarchicalSpatialCalibrator
private let sig = layout420.signature
private let perKey = HSB.Config(perKeyTier: true)

private func json(_ c: HSB) throws -> String { String(decoding: try c.persistedData(), as: UTF8.self) }

@Test("SB1: 41-key Zhuyin layout maps to 4 rows (11-10-10-10) with zones from key centers and no characters")
func sb1LayoutSlots() throws {
    #expect(layout420.signature == "11-10-10-10")
    #expect(HSBKeyLayout.rowCounts(signature: "11-10-10-10") == [11, 10, 10, 10])
    #expect(layout420.keys.count == 41)
    #expect(layout420.keys[index("1")].slot == KeySlot(row: 0, column: 0, zone: .left))
    #expect(layout420.keys[index("d")].slot == KeySlot(row: 2, column: 2, zone: .left))
    #expect(layout420.keys[index("i")].slot == KeySlot(row: 1, column: 7, zone: .right))
    #expect(layout420.keys[index("/")].slot == KeySlot(row: 3, column: 9, zone: .right))
    // Row 2 `t` (center left of mid) and `y` (right of mid) split by key center.
    #expect(layout420.keys[index("t")].slot.zone == .left)
    #expect(layout420.keys[index("y")].slot.zone == .right)
    let english = HSBKeyLayout(keys: GboardEnglishGeometry.makeKeys(keyboardWidth: width420), gridWidth: grid420)
    #expect(english.signature == "10-9-7")
    // Persisted state carries no characters and no key entries.
    var c = HSB()
    feed(&c, "d", dxPt: -10, dyPt: 0, count: 6)   // ≥ 5 weight, so the cells are written (SB25)
    let text = try json(c)
    #expect(!text.contains("\"d\""))
    #expect(!text.contains("\"2,2\""))
    #expect(text.contains("\"2,l\""))
}

@Test("SB2: cold start shifts nothing; tier formulas match n/(n+k) shrinkage exactly")
func sb2TierFormulas() {
    var c = HSB()
    let f = keys420[index("j")].frame
    #expect(c.compensatedPoint(x: f.midX + 7, y: f.midY + 9, layout: layout420, isSecureInput: false) == (x: f.midX + 7, y: f.midY + 9))

    // Large half-lives so decay is negligible in this check. The research key tier is on to check its formula.
    let cfg = HSB.Config(globalHalfLife: 1e12, zoneHalfLife: 1e12, rowHalfLife: 1e12, keyHalfLife: 1e12, perKeyTier: true)
    c = HSB(config: cfg)
    let w = f.width, h = f.height
    feed(&c, "j", dxPt: 0.2 * w, dyPt: 0.3 * h, count: 4)
    let n = 4.0
    let g = n / (n + cfg.globalPriorStrength) * 0.3
    let z = n / (n + cfg.zonePriorStrength) * 0.3 + cfg.zonePriorStrength / (n + cfg.zonePriorStrength) * g
    let r = n / (n + cfg.rowPriorStrength) * 0.3 + cfg.rowPriorStrength / (n + cfg.rowPriorStrength) * z
    let k = n / (n + cfg.keyPriorStrength) * 0.3 + cfg.keyPriorStrength / (n + cfg.keyPriorStrength) * r
    let slot = layout420.keys[index("j")].slot
    #expect(abs(c.globalOffset(signature: sig).dy - g) < 1e-9)
    #expect(abs(c.zoneOffset(signature: sig, zone: slot.zone).dy - z) < 1e-9)
    #expect(abs(c.rowOffset(signature: sig, row: slot.row, zone: slot.zone).dy - r) < 1e-9)
    #expect(abs(c.keyOffset(signature: sig, slot: slot).dy - k) < 1e-9)

    // Shipping default: three levels, the final offset IS the row × zone estimate and no key cell is written.
    #expect(HSB.Config.default.perKeyTier == false)
    #expect(HSB.Config.default.globalPriorStrength == 16 && HSB.Config.default.zonePriorStrength == 10 && HSB.Config.default.rowPriorStrength == 6)
    #expect(HSB.Config.default.globalHalfLife == 20 && HSB.Config.default.zoneHalfLife == 20 && HSB.Config.default.rowHalfLife == 40)
    var d = HSB(config: HSB.Config(globalHalfLife: 1e12, zoneHalfLife: 1e12, rowHalfLife: 1e12))
    feed(&d, "j", dxPt: 0.2 * w, dyPt: 0.3 * h, count: 4)
    #expect(d.keyOffset(signature: sig, slot: slot) == d.rowOffset(signature: sig, row: slot.row, zone: slot.zone))
    #expect(d.snapshot.tables[sig]?.keys.isEmpty == true)
}

@Test("SB3: an unseen key backs off to its row × zone; an unseen row to its zone; an unseen zone to global")
func sb3Backoff() {
    for cfg in [HSB.Config.default, perKey] {
        var c = HSB(config: cfg)
        feed(&c, "s", dxPt: 0, dyPt: 10, count: 30)   // row 2, left
        let unseenSameRow = layout420.keys[index("f")].slot
        let rowLeft = c.rowOffset(signature: sig, row: 2, zone: .left)
        #expect(c.keyOffset(signature: sig, slot: unseenSameRow) == rowLeft)
        #expect(c.rowOffset(signature: sig, row: 1, zone: .left) == c.zoneOffset(signature: sig, zone: .left))
        let unseenZone = layout420.keys[index("p")].slot  // row 1, right: no data in the right zone
        #expect(c.zoneOffset(signature: sig, zone: unseenZone.zone) == c.globalOffset(signature: sig))
        #expect(c.rowOffset(signature: sig, row: unseenZone.row, zone: unseenZone.zone) == c.globalOffset(signature: sig))
        let own = c.keyOffset(signature: sig, slot: layout420.keys[index("s")].slot)
        if cfg.perKeyTier {
            // Research key tier: the tapped key is pulled further toward its own mean than the row is.
            #expect(own.dy > rowLeft.dy)
        } else {
            #expect(own == rowLeft)
        }
    }
}

@Test("SB4: rows with opposite offsets stay separate instead of cancelling (row 2 +10.8 pt, row 4 -4.3 pt)")
func sb4RowsDoNotCancel() {
    var c = HSB()
    for _ in 0..<40 {
        feed(&c, "w", dxPt: 0, dyPt: 10.8, count: 1)
        feed(&c, "x", dxPt: 0, dyPt: -4.3, count: 1)
    }
    let h = GboardZhuyinGeometry.keyHeight
    let row2 = c.rowOffset(signature: sig, row: 1, zone: .left).dy * h
    let row4 = c.rowOffset(signature: sig, row: 3, zone: .left).dy * h
    #expect(row2 > 8.0)
    #expect(row4 < -1.5)
    #expect(row2 - row4 > 10.0)
    // A two-zone calibrator fed the same taps averages them into one left-zone value.
    var legacy = TouchOffsetCalibrator()
    for _ in 0..<40 {
        for (ch, dy) in [("w", 10.8), ("x", -4.3)] as [(Character, Double)] {
            let f = keys420[index(ch)].frame
            legacy.observeConfirmedTap(rawX: f.midX, rawY: f.midY + dy, keyCenterX: f.midX, keyCenterY: f.midY,
                                       keyboardWidth: grid420, unitKeyWidth: f.width, keyHeight: f.height)
        }
    }
    #expect(abs(legacy.snapshot.leftDy * h - 3.25) < 1.0)
}

@Test("SB5: snapshot round-trips; legacy, v1, unknown-version and corrupt JSON decode to empty; legacy migrates")
func sb5Persistence() throws {
    var c = HSB()
    feed(&c, "d", dxPt: -10.2, dyPt: 0, count: 12)
    let data = try c.persistedData()
    // Disk holds the SB25/SB29 summary (bucketed weights, 1/32-key means); reading it back and writing again
    // is stable.
    let decoded = HSB.Snapshot.decode(data)
    #expect(decoded == c.snapshot.persistable())
    #expect(try HSB(snapshot: decoded).persistedData() == data)
    for (mem, disk) in [(c.snapshot.tables[sig]!.global, decoded.tables[sig]!.global),
                        (c.snapshot.tables[sig]!.rows["2,l"]!, decoded.tables[sig]!.rows["2,l"]!)] {
        #expect(HSB.persistedWeightBuckets.contains(disk.weight))
        let m = disk.sumDx / disk.weight
        #expect((m * 32).rounded() == m * 32)
        #expect(abs(m - mem.sumDx / mem.weight) <= HSB.persistedMeanStep / 2 + 1e-12)
    }
    // The research key tier lives in memory only: the round trip keeps every other written cell.
    var r = HSB(config: perKey)
    feed(&r, "d", dxPt: -10.2, dyPt: 0, count: 12)
    let expected = r.snapshot.persistable(config: perKey)
    #expect(expected.tables[sig]?.keys.isEmpty == true && expected.tables[sig]?.rows.isEmpty == false)
    #expect(HSB.Snapshot.decode(try r.persistedData(), config: perKey) == expected)

    let legacy = TouchOffsetCalibrator.Snapshot(leftDx: 0.05, leftDy: 0.2, rightDx: -0.1, rightDy: 0.1, leftCount: 30, rightCount: 4)
    let legacyData = try JSONEncoder().encode(legacy)
    #expect(HSB.Snapshot.decode(legacyData) == .empty)
    #expect(HSB.Snapshot.decode(Data("{\"version\":99,\"tables\":{}}".utf8)) == .empty)
    #expect(HSB.Snapshot.decode(Data("not json".utf8)) == .empty)
    // c0e6dc0 v1 format (per-cell clocks) is never read.
    let v1 = "{\"version\":1,\"tables\":{\"11-10-10-10\":{\"clock\":3,\"global\":{\"weight\":1,\"sumDx\":0.1,\"sumDy\":0,\"clock\":3},\"zones\":{},\"rows\":{},\"keys\":{}}}}"
    #expect(HSB.Snapshot.decode(Data(v1.utf8)) == .empty)

    let migrated = HSB(snapshot: .migrating(legacy, layout: layout420))
    let left = migrated.zoneOffset(signature: sig, zone: .left)
    let right = migrated.zoneOffset(signature: sig, zone: .right)
    #expect(left.dy > 0.04 && left.dy < 0.2)
    #expect(right.dx < 0 && right.dx > -0.1)
    // Rows inherit the migrated zone value until they have their own data.
    #expect(migrated.keyOffset(signature: sig, slot: layout420.keys[index("w")].slot) == left)
    // The right zone was seeded with weight 4 (< 5), so only the left zone and global are written.
    let migratedDisk = HSB.Snapshot.decode(try migrated.persistedData())
    #expect(migratedDisk == migrated.snapshot.persistable())
    #expect(migratedDisk.tables[sig]?.zones.keys.sorted() == ["l"])
}

@Test("SB6: Secure Input never shifts, never stages and never updates")
func sb6SecureInput() {
    var c = HSB()
    feed(&c, "k", dxPt: 8, dyPt: 8, count: 20)
    let before = c.snapshot
    let f = keys420[index("k")].frame
    #expect(c.compensatedPoint(x: f.midX + 8, y: f.midY + 8, layout: layout420, isSecureInput: true) == (x: f.midX + 8, y: f.midY + 8))
    #expect(c.observation(rawX: f.midX + 8, rawY: f.midY + 8, keyIndex: index("k"), layout: layout420, isSecureInput: true) == nil)
    c.recordTap(c.observation(rawX: f.midX, rawY: f.midY, keyIndex: index("k"), layout: layout420, isSecureInput: false), isSecureInput: false)
    #expect(c.recordTap(nil, isSecureInput: true) == false)
    #expect(c.pendingTap == nil)
    #expect(c.confirmPendingTap(isSecureInput: true) == false)
    let obs = c.observation(rawX: f.midX + 5, rawY: f.midY, keyIndex: index("k"), layout: layout420, isSecureInput: false)!
    #expect(c.observe(obs, isSecureInput: true) == false)
    c.recordTap(obs, isSecureInput: false)
    #expect(c.confirmPendingTap(isSecureInput: true) == false)
    #expect(c.snapshot == before)
}

@Test("SB7: elliptical outlier gate rejects a 50 pt tap; offsets stay within ±0.40 key sizes")
func sb7OutlierAndClamp() {
    for cfg in [HSB.Config.default, perKey] {
        var c = HSB(config: cfg)
        let i = index("g")
        let f = keys420[i].frame
        // ≈50 pt along the diagonal: |dx| <= 1 key width and |dy| <= 1 key height, but distance > 1.
        #expect(c.observation(rawX: f.midX + 33, rawY: f.midY + 37.5, keyIndex: i, layout: layout420, isSecureInput: false) == nil)
        #expect(c.observation(rawX: f.midX + 50, rawY: f.midY, keyIndex: i, layout: layout420, isSecureInput: false) == nil)
        // Accepted but extreme taps are clamped.
        feed(&c, "g", dxPt: 0.9 * f.width * 0.7, dyPt: 0.9 * f.height * 0.7, count: 200)
        let off = c.keyOffset(signature: sig, slot: layout420.keys[i].slot)
        #expect(off.dx <= 0.40 + 1e-12 && off.dy <= 0.40 + 1e-12)
        #expect(off.dx > 0.39 && off.dy > 0.39)
    }
}

@Test("SB8: Backspace cancels the staged tap; the next tap confirms the previous one")
func sb8PendingTap() {
    var c = HSB()
    let i = index("u")
    let f = keys420[i].frame
    func obs(_ dx: Double) -> HSB.Observation? {
        c.observation(rawX: f.midX + dx, rawY: f.midY, keyIndex: i, layout: layout420, isSecureInput: false)
    }
    c.recordTap(obs(9), isSecureInput: false)
    c.cancelPendingTap()
    #expect(c.recordTap(obs(0), isSecureInput: false) == false)
    #expect(c.snapshot == .empty)
    #expect(c.recordTap(obs(0), isSecureInput: false) == true)
    #expect(c.snapshot.tables[sig]?.global.weight == 1)
    #expect(c.confirmPendingTap(isSecureInput: false) == true)
    #expect(abs((c.snapshot.tables[sig]?.global.weight ?? 0) - (pow(0.5, 1.0 / 20.0) + 1)) < 1e-12)
    #expect(c.globalOffset(signature: sig) == (dx: 0, dy: 0))
    #expect(c.confirmPendingTap(isSecureInput: false) == false)
}

@Test("SB9: decayed weights halve per half-life, so a posture switch is not locked by old data")
func sb9Decay() {
    for cfg in [HSB.Config.default, perKey] {
        var c = HSB(config: cfg)
        feed(&c, "h", dxPt: 10, dyPt: 0, count: 100)
        let slot = layout420.keys[index("h")].slot
        let before = c.keyOffset(signature: sig, slot: slot).dx
        #expect(before > 0.25)
        // 120 taps of the opposite offset on the same key.
        feed(&c, "h", dxPt: -10, dyPt: 0, count: 120)
        let after = c.keyOffset(signature: sig, slot: slot).dx
        let row = c.rowOffset(signature: sig, row: slot.row, zone: slot.zone).dx
        #expect(after < 0)
        #expect(row < -0.1)
        let g = c.snapshot.tables[sig]!.global
        // Steady-state weight of a half-life-20 tier is about 1 / (1 - 0.5^(1/20)) ≈ 29.4.
        #expect(g.weight > 28 && g.weight < 30)
    }
}

@Test("SB10: the two-zone calibrator stays unchanged and its PendingTap converts into an HSB observation")
func sb10ABCoexist() {
    #expect(SpatialCalibrationVariant.allCases == [.twoZone, .hierarchical])
    let i = index("l")
    let f = keys420[i].frame
    let tap = TouchOffsetCalibrator.PendingTap(rawX: f.midX + 3, rawY: f.midY - 2, keyCenterX: f.midX, keyCenterY: f.midY,
                                               keyboardWidth: grid420, unitKeyWidth: f.width, keyHeight: f.height)
    var legacy = TouchOffsetCalibrator()
    var hsb = HSB()
    legacy.recordTap(tap)
    legacy.confirmPendingTap()
    let obs = hsb.observation(from: tap, layout: layout420, isSecureInput: false)
    #expect(obs?.slot == layout420.keys[i].slot)
    #expect(abs((obs?.relDx ?? 0) - 3 / f.width) < 1e-12)
    hsb.recordTap(obs, isSecureInput: false)
    let confirmed = hsb.confirmPendingTap(isSecureInput: false)
    #expect(confirmed)
    #expect(legacy.snapshot.rightCount == 1)
    #expect(hsb.snapshot.tables[sig]?.global.weight == 1)
}

@Test("SB19: SwitchableSpatialCalibrator trains both, applies only the selected one, owns the Secure Input flag, resets both")
func sb19Switchable() {
    var s = SwitchableSpatialCalibrator(variant: .twoZone, isSecureInput: false)
    let w = keys420[0].frame.width, h = keys420[0].frame.height
    func tap(_ ch: Character, dy: Double) -> TouchOffsetCalibrator.PendingTap {
        let f = keys420[index(ch)].frame
        return .init(rawX: f.midX, rawY: f.midY + dy, keyCenterX: f.midX, keyCenterY: f.midY,
                     keyboardWidth: grid420, unitKeyWidth: w, keyHeight: h)
    }
    // Row 2 biased down by 10 pt, row 4 up by 4 pt, alternating on left-half keys.
    #expect(s.recordTap(tap("w", dy: 10), layout: layout420) == .none)
    var updates = 0
    for n in 0..<120 {
        let u = s.recordTap(n.isMultiple(of: 2) ? tap("x", dy: -4) : tap("w", dy: 10), layout: layout420)
        #expect(u == SwitchableSpatialCalibrator.Update(twoZone: true, hierarchical: true))
        if u.any { updates += 1 }
    }
    #expect(s.confirmPendingTap() == SwitchableSpatialCalibrator.Update(twoZone: true, hierarchical: true))
    #expect(updates == 120)
    #expect(s.twoZone.snapshot.leftCount == 121)
    #expect(s.hierarchical.snapshot.tables[layout420.signature] != nil)

    let f = keys420[index("w")].frame
    let twoZonePoint = s.compensatedPoint(x: f.midX, y: f.midY + 10, layout: layout420, unitKeyWidth: w, keyHeight: h)
    s.variant = .hierarchical
    let hsbPoint = s.compensatedPoint(x: f.midX, y: f.midY + 10, layout: layout420, unitKeyWidth: w, keyHeight: h)
    // Two-zone removes only the averaged ~3 pt; HSB removes most of row 2's 10 pt.
    #expect(f.midY + 10 - twoZonePoint.y < 4.5)
    #expect(f.midY + 10 - hsbPoint.y > 7.0)
    #expect(s.twoZone.snapshot.leftCount == 121)

    // Entering a secure field drops BOTH staged taps at once; nothing shifts or updates until it is left.
    s.recordTap(tap("w", dy: 10), layout: layout420)
    #expect(s.twoZone.pendingTap != nil && s.hierarchical.pendingTap != nil)
    let frozen = s
    s.setSecureInput(true)
    #expect(s.twoZone.pendingTap == nil && s.hierarchical.pendingTap == nil)
    for variant in SpatialCalibrationVariant.allCases {
        s.variant = variant
        #expect(s.compensatedPoint(x: 1, y: 2, layout: layout420, unitKeyWidth: w, keyHeight: h) == (x: 1, y: 2))
    }
    #expect(s.recordTap(tap("w", dy: 10), layout: layout420) == .none)
    #expect(s.confirmPendingTap() == .none)
    #expect(s.twoZone.snapshot == frozen.twoZone.snapshot && s.hierarchical.snapshot == frozen.hierarchical.snapshot)
    // Leaving the field: the tap staged before entering never comes back.
    s.setSecureInput(false)
    #expect(s.confirmPendingTap() == .none)
    #expect(SwitchableSpatialCalibrator(variant: .twoZone, isSecureInput: true).isSecureInput)

    s.reset()
    #expect(s.twoZone.snapshot == .zero && s.hierarchical.snapshot == .empty)
    #expect(s.twoZone.pendingTap == nil && s.hierarchical.pendingTap == nil)
}

@Test("SB21: init(snapshot:) and JSON share one strict validation — NaN, Int.max/Int.min, version 99, bad indices, impossible sums")
func sb21SnapshotSanitation() throws {
    typealias Cell = HSB.Cell
    typealias Table = HSB.Table
    let good = Table(global: Cell(weight: 2, sumDx: 0.2, sumDy: 0.4), zones: ["l": Cell(weight: 1, sumDx: 0.1, sumDy: 0.2)],
                     rows: ["1,l": Cell(weight: 1, sumDx: 0.1, sumDy: 0.2)])
    #expect(HSB(snapshot: HSB.Snapshot(tables: [sig: good])).snapshot.tables[sig] == good)
    // SB26 vector bound: a sum on one axis up to weight · 2 is possible; the vector length decides.
    let edge = Table(global: Cell(weight: 1, sumDx: 2, sumDy: 0), zones: ["r": Cell(weight: 1, sumDx: 0, sumDy: -2)],
                     rows: ["3,r": Cell(weight: 1, sumDx: 1.4, sumDy: 1.4)])
    #expect(HSB(snapshot: HSB.Snapshot(tables: [sig: edge])).snapshot.tables[sig] == edge)
    // Two-zone migration at the ±0.25 per-axis clamp, any count, is still a valid table.
    for (dx, dy) in [(0.25, 0.25), (-0.25, 0.25), (0.25, -0.25), (-0.25, -0.25)] {
        let legacy = TouchOffsetCalibrator.Snapshot(leftDx: dx, leftDy: dy, rightDx: -dx, rightDy: -dy,
                                                     leftCount: Int.max, rightCount: 10)
        let m = HSB.Snapshot.migrating(legacy, layout: layout420)
        #expect(m.tables[sig]?.zones.count == 2, "\(dx), \(dy)")
        #expect(m.tables[sig]?.global.weight == 20)
    }

    // Direct construction: every bad value drops its table (or the whole snapshot) before any estimate.
    let bad: [Table] = [
        Table(global: Cell(weight: 1, sumDx: .nan)),
        Table(global: Cell(weight: 1, sumDx: .infinity)),
        Table(global: Cell(weight: -1)),
        Table(global: Cell(weight: 1, sumDx: 100)),                       // |sum| > weight · 2
        Table(global: Cell(weight: 1, sumDx: 2, sumDy: 2)),               // length 2.83 > weight · 2 (SB26)
        Table(global: Cell(weight: 1, sumDx: 1.5, sumDy: 1.5)),           // length 2.12 > weight · 2
        Table(global: Cell(weight: 2), rows: ["1,l": Cell(weight: 1, sumDx: -1.5, sumDy: 1.5)]),
        Table(global: Cell(weight: 1e6)),                                 // above the half-life-20 cap ≈ 29.4
        Table(global: Cell(weight: Double(Int.max))),
        Table(global: Cell(weight: Double(Int.min))),
        Table(global: Cell(weight: 1), rows: ["9,l": Cell(weight: 1)]),   // row 9 of a 4-row grid
        Table(global: Cell(weight: 1), rows: ["-1,l": Cell(weight: 1)]),
        Table(global: Cell(weight: 1), rows: ["1,x": Cell(weight: 1)]),
        Table(global: Cell(weight: 1), rows: ["01,l": Cell(weight: 1)]),
        Table(global: Cell(weight: 1), zones: ["m": Cell(weight: 1)]),
        Table(global: Cell(weight: 1), zones: ["l": Cell(weight: 1, sumDy: .nan)]),
    ]
    for t in bad {
        let c = HSB(snapshot: HSB.Snapshot(tables: [sig: t]))
        #expect(c.snapshot == .empty, "\(t)")
        let off = c.keyOffset(signature: sig, slot: layout420.keys[0].slot)
        #expect(off.dx == 0 && off.dy == 0)
        #expect(!(try json(c)).contains("\(sig)"))
    }
    #expect(HSB(snapshot: HSB.Snapshot(version: 99, tables: [sig: good])).snapshot == .empty)
    #expect(HSB(snapshot: HSB.Snapshot(version: 1, tables: [sig: good])).snapshot == .empty)
    for badSig in ["abc", "", "11--10", "+11-10", "0-10", "21-10", "1-1-1-1-1-1-1-1-1"] {
        #expect(HSB(snapshot: HSB.Snapshot(tables: [badSig: good])).snapshot == .empty, "\(badSig)")
    }
    // Too many grids: the whole snapshot is refused.
    let many = Dictionary(uniqueKeysWithValues: (1...9).map { ("\($0)-10", good) })
    #expect(HSB(snapshot: HSB.Snapshot(tables: many)).snapshot == .empty)
    // Key cells survive only with the research key tier, and only inside the grid.
    let withKeys = Table(global: Cell(weight: 1), keys: ["2,2": Cell(weight: 1)])
    #expect(HSB(snapshot: HSB.Snapshot(tables: [sig: withKeys])).snapshot.tables[sig]?.keys.isEmpty == true)
    #expect(HSB(snapshot: HSB.Snapshot(tables: [sig: withKeys]), config: perKey).snapshot.tables[sig]?.keys.count == 1)
    let keyOutOfGrid = Table(global: Cell(weight: 1), keys: ["1,10": Cell(weight: 1)])   // row 1 has 10 keys
    #expect(HSB(snapshot: HSB.Snapshot(tables: [sig: keyOutOfGrid]), config: perKey).snapshot == .empty)
    // Writing goes through the same check.
    let written = String(decoding: try HSB.Snapshot(tables: [sig: bad[0]]).encoded(), as: UTF8.self)
    #expect(written == "{\"tables\":{},\"version\":2}")

    // JSON: Int.max / Int.min clocks from an older writer are ignored, never stored, never overflow.
    let clocks = "{\"version\":2,\"tables\":{\"\(sig)\":{\"clock\":9223372036854775807,\"global\":{\"weight\":1,\"sumDx\":0.1,\"sumDy\":0,\"clock\":-9223372036854775808},\"zones\":{},\"rows\":{}}}}"
    var c = HSB(snapshot: HSB.Snapshot.decode(Data(clocks.utf8)))
    #expect(c.snapshot.tables[sig]?.global == Cell(weight: 1, sumDx: 0.1, sumDy: 0))
    feed(&c, "d", dxPt: 2, dyPt: 2, count: 3)
    #expect(c.snapshot.tables[sig]!.global.weight.isFinite)
    #expect(!(try json(c)).contains("clock"))
    for text in [
        "{\"version\":99,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":1,\"sumDx\":0,\"sumDy\":0},\"zones\":{},\"rows\":{}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":1,\"sumDx\":NaN,\"sumDy\":0},\"zones\":{},\"rows\":{}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":9223372036854775807,\"sumDx\":0,\"sumDy\":0},\"zones\":{},\"rows\":{}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":-9223372036854775808,\"sumDx\":0,\"sumDy\":0},\"zones\":{},\"rows\":{}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":1,\"sumDx\":100,\"sumDy\":0},\"zones\":{},\"rows\":{}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":1,\"sumDx\":0,\"sumDy\":0},\"zones\":{},\"rows\":{\"x,l\":{\"weight\":1,\"sumDx\":0,\"sumDy\":0}}}}}",
        "{\"version\":2,\"tables\":{\"\(sig)\":{\"global\":{\"weight\":1,\"sumDx\":0,\"sumDy\":0},\"zones\":{},\"rows\":{\"7,r\":{\"weight\":1,\"sumDx\":0,\"sumDy\":0}}}}}",
    ] {
        #expect(HSB.Snapshot.decode(Data(text.utf8)) == .empty, "\(text)")
    }

    // The update point re-checks THIS calibrator's outlier gate: a laxer calibrator's observation is refused.
    let lax = HSB(config: HSB.Config(maxAcceptedDistance: 5.0))
    #expect(lax.config.maxAcceptedDistance == HSB.maxObservationDistance)
    let f = keys420[index("g")].frame
    let far = lax.observation(rawX: f.midX + 50, rawY: f.midY, keyIndex: index("g"), layout: layout420, isSecureInput: false)!
    var strict = HSB()
    #expect(strict.observe(far, isSecureInput: false) == false)
    strict.recordTap(far, isSecureInput: false)
    #expect(strict.confirmPendingTap(isSecureInput: false) == false)
    #expect(strict.snapshot == .empty)
}

/// Every dictionary key in the persisted JSON.
private func allKeys(_ any: Any) -> [String] {
    if let d = any as? [String: Any] { return d.keys + d.values.flatMap(allKeys) }
    if let a = any as? [Any] { return a.flatMap(allKeys) }
    return []
}

@Test("SB22: persisted JSON has no clocks, no key entries and no characters; key identity and order inside a row × zone cannot be recovered")
func sb22Privacy() throws {
    // Three distinct keys in three row × zone cells, research key tier on: still nothing per key on disk.
    for cfg in [HSB.Config.default, perKey] {
        var c = HSB(config: cfg)
        feed(&c, "d", dxPt: -3, dyPt: 2, count: 1)
        feed(&c, "i", dxPt: 4, dyPt: 1, count: 1)
        feed(&c, "/", dxPt: 1, dyPt: -2, count: 1)
        let text = try json(c)
        #expect(!text.contains("clock") && !text.contains("keys"))
        let names = allKeys(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        let allowed: Set<String> = ["version", "tables", sig, "global", "zones", "rows", "weight", "sumDx", "sumDy", "l", "r"]
        for name in names where !allowed.contains(name) {
            let p = name.split(separator: ",")
            #expect(p.count == 2 && Int(p[0]) != nil && (p[1] == "l" || p[1] == "r"), "unexpected JSON key \(name)")
        }
    }
    // Same row × zone (row 3 left: s, d, f), same touch offset, different keys and different order:
    // the JSON is byte-identical, so neither the keys nor their order can be read back.
    func typed(_ order: [Character], each: Int = 2) throws -> String {
        var c = HSB()
        for ch in order { feed(&c, ch, dxPt: 2, dyPt: 3, count: each) }
        return try json(c)
    }
    #expect(try typed(["s", "d", "f"]) == typed(["f", "s", "d"]))
    #expect(try typed(["s", "d", "f"]) == typed(["a", "a", "g"]))
    #expect(try typed(["s", "d", "f"]).contains("\"2,l\""))
    // SB29: bucketed weights hide the order of two row × zone cells inside one bucket. Documented residual
    // (Spec 058): when the order moves a cell across a bucket edge (12 taps each: 8.9 vs 11.0 → 5 vs 10),
    // the written weights still show coarsely which cell was used more recently (8 coarse cells, not keys).
    #expect(try typed(["d", "i"], each: 10) == typed(["i", "d"], each: 10))
    #expect(try typed(["d", "i"], each: 12) != typed(["i", "d"], each: 12))
}

@Test("SB25: sparse cells are never written and written weights are buckets — the d, i, / order probe reads nothing")
func sb25SparseCellsNotPersisted() throws {
    // The independent audit's probe: one centered tap on d, i and / (three different row × zone cells).
    // In memory the weights are 0.9659 / 0.9828 / 1 and −40·log2(w) gives the order; on disk every order is
    // byte-identical and holds no cell at all.
    let probes: [[Character]] = [["d", "i", "/"], ["d", "/", "i"], ["i", "d", "/"], ["i", "/", "d"], ["/", "d", "i"], ["/", "i", "d"]]
    var outputs = Set<String>()
    for order in probes {
        var c = HSB()
        for ch in order { feed(&c, ch, dxPt: 0, dyPt: 0, count: 1) }
        #expect(c.snapshot.tables[sig]?.rows.count == 3)     // still learned in memory
        outputs.insert(try json(c))
    }
    #expect(outputs == ["{\"tables\":{},\"version\":2}"])

    // A warm grid (40 taps on w, row 1 left) plus the same probe: the sparse probe cells stay off disk and
    // the order of d, i, / is not visible in any written cell.
    var warmOutputs = Set<String>()
    for order in probes {
        var c = HSB()
        feed(&c, "w", dxPt: 0, dyPt: 0, count: 40)
        for ch in order { feed(&c, ch, dxPt: 0, dyPt: 0, count: 1) }
        let disk = HSB.Snapshot.decode(try c.persistedData()).tables[sig]!
        #expect(disk.rows.keys.sorted() == ["1,l"])
        for cell in [disk.global] + Array(disk.zones.values) + Array(disk.rows.values) {
            #expect(HSB.persistedWeightBuckets.contains(cell.weight) || cell.weight == cell.weight.rounded())
            #expect(cell.weight >= HSB.minPersistedWeight)
        }
        warmOutputs.insert(try json(c))
    }
    #expect(warmOutputs.count == 1)

    // Threshold: 5 taps on one key leave the row cell just below 5 (not written); 6 taps write bucket 5.
    var five = HSB(), six = HSB()
    feed(&five, "d", dxPt: 2, dyPt: 0, count: 5)
    feed(&six, "d", dxPt: 2, dyPt: 0, count: 6)
    #expect(five.snapshot.tables[sig]!.rows["2,l"]!.weight < 5)
    #expect(HSB.Snapshot.decode(try five.persistedData()) == .empty)
    #expect(HSB.Snapshot.decode(try six.persistedData()).tables[sig]?.rows["2,l"]?.weight == 5)

    // A weight at the decay cap uses the largest bucket at most floor(cap), so the table is still valid on read.
    var full = HSB()
    feed(&full, "d", dxPt: 2, dyPt: 1, count: 600)
    let disk = HSB.Snapshot.decode(try full.persistedData())
    #expect(disk.tables[sig]?.global.weight == 20)   // half-life 20 cap ≈ 29.36: bucket 40 never fits
    #expect(disk.tables[sig]?.rows["2,l"]?.weight == 40)   // half-life 40 cap ≈ 58.2
    #expect(try HSB(snapshot: disk).persistedData() == full.persistedData())

    // SB29 (closes the former residual two): global and zone share half-life 20, so in memory global = left +
    // right and W左/W全域 follows the last left/right taps. With both zones written, global is rebuilt from the
    // two quantized zones, so (m_g − m_r)/(m_l − m_r) only gives the bucket ratio, never the memory ratio.
    func history(alternating: Int, lastLeftFirst: Bool) throws -> (disk: Double, bucket: Double, memory: Double, json: String) {
        var c = HSB()
        for n in 0..<alternating {
            feed(&c, n.isMultiple(of: 2) ? "d" : "k", dxPt: n.isMultiple(of: 2) ? -6 : 5, dyPt: 0, count: 1)
        }
        for ch: Character in lastLeftFirst ? ["d", "k"] : ["k", "d"] {
            feed(&c, ch, dxPt: ch == "d" ? -6 : 5, dyPt: 0, count: 1)
        }
        let t = HSB.Snapshot.decode(try c.persistedData()).tables[sig]!
        func mean(_ x: HSB.Cell) -> Double { x.sumDx / x.weight }
        let ratio = (mean(t.global) - mean(t.zones["r"]!)) / (mean(t.zones["l"]!) - mean(t.zones["r"]!))
        let bucket = t.zones["l"]!.weight / (t.zones["l"]!.weight + t.zones["r"]!.weight)
        let m = c.snapshot.tables[sig]!
        return (ratio, bucket, m.zones["l"]!.weight / m.global.weight, try json(c))
    }
    for n in [30, 40, 60] {
        let a = try history(alternating: n, lastLeftFirst: true), b = try history(alternating: n, lastLeftFirst: false)
        #expect(abs(a.memory - b.memory) > 1e-3)                    // memory tells the two orders apart
        #expect(abs(a.disk - a.bucket) < 1e-12 && abs(b.disk - b.bucket) < 1e-12)
        #expect(abs(a.disk - a.memory) > 1e-3 && abs(b.disk - b.memory) > 1e-3)
        if n == 30 {
            // Documented residual: after 32 taps each zone weight sits at ≈ 10.0, a bucket edge, so the swap
            // moves the right zone between buckets 5 and 10. Only the bucket shows, not the ratio.
            #expect(a.json != b.json)
        } else {
            #expect(a.json == b.json)                               // inside one bucket: disk is identical
        }
    }
}

@Test("SB29: written weights round down to {5, 10, 20, 40}, means to 1/32 key inside the radius; global is rebuilt from both zones; a second write is bit-identical")
func sb29CoarseQuantization() throws {
    #expect(HSB.persistedWeightBuckets == [5, 10, 20, 40] && HSB.persistedMeanStep == 1.0 / 32.0)
    // Bucket edges per tier (cap: global/zone ≈ 29.36 → at most 20; row ≈ 58.2 → at most 40).
    for (w, expected) in [(4.99, nil), (5.0, 5.0), (9.99, 5.0), (10.0, 10.0), (39.9, 20.0), (58.0, 40.0)] as [(Double, Double?)] {
        let cell = HSB.Cell(weight: w, sumDx: 0.1 * w, sumDy: -0.05 * w)
        let rowCap = 1.0 / (1.0 - pow(0.5, 1.0 / 40.0))
        #expect(cell.persistable(weightCap: rowCap)?.weight == expected, "row weight \(w)")
    }
    let zoneCap = 1.0 / (1.0 - pow(0.5, 1.0 / 20.0))
    #expect(HSB.Cell(weight: 29, sumDx: 0, sumDy: 0).persistable(weightCap: zoneCap)?.weight == 20)
    // Means: nearest 1/32; a mean at the 2.0 radius never rounds outside it.
    let q = try #require(HSB.Cell(weight: 10, sumDx: 10 * 0.1, sumDy: 10 * -0.2).persistable(weightCap: zoneCap))
    #expect(q.sumDx / q.weight == 3.0 / 32.0 && q.sumDy / q.weight == -6.0 / 32.0)
    let edge = 2.0 / 2.0.squareRoot() - 1e-6                 // (1.414, 1.414): length just below 2
    let r = try #require(HSB.Cell(weight: 10, sumDx: 10 * edge, sumDy: 10 * edge).persistable(weightCap: zoneCap))
    #expect(hypot(r.sumDx, r.sumDy) <= r.weight * HSB.maxObservationDistance)
    #expect(r.sumDx / r.weight == 45.0 / 32.0)                // toward zero, not 45.25 / 32

    // Both zones written → global = quantized left + right, scaled down to floor(cap) = 29 when needed.
    var c = HSB()
    feed(&c, "d", dxPt: -6, dyPt: 2, count: 30)
    feed(&c, "k", dxPt: 5, dyPt: 3, count: 30)
    let disk = HSB.Snapshot.decode(try c.persistedData()).tables[sig]!
    let l = disk.zones["l"]!, rz = disk.zones["r"]!
    #expect(disk.global.weight <= 29 && disk.global.weight > 0)
    let f = disk.global.weight / (l.weight + rz.weight)
    #expect(abs(disk.global.sumDx - (l.sumDx + rz.sumDx) * f) < 1e-12)
    #expect(abs(disk.global.sumDy - (l.sumDy + rz.sumDy) * f) < 1e-12)
    for cell in Array(disk.zones.values) + Array(disk.rows.values) {
        #expect(HSB.persistedWeightBuckets.contains(cell.weight))
        #expect((cell.sumDx / cell.weight * 32).rounded() == cell.sumDx / cell.weight * 32)
        #expect((cell.sumDy / cell.weight * 32).rounded() == cell.sumDy / cell.weight * 32)
        #expect(hypot(cell.sumDx, cell.sumDy) <= cell.weight * HSB.maxObservationDistance)
    }
    let once = try c.persistedData()
    #expect(try HSB(snapshot: .decode(once)).persistedData() == once)
    // Two consecutive snapshots one tap apart inside the same buckets are byte-identical.
    var d = c
    feed(&d, "d", dxPt: -6, dyPt: 2, count: 1)
    #expect(try d.persistedData() == once)
}

@Test("SB30: the first hierarchical touch on a grid with no table seeds it from the two-zone offsets; existing tables and in-memory learning are kept")
func sb30MigrateOnFirstHierarchicalUse() throws {
    let legacy = TouchOffsetCalibrator.Snapshot(leftDx: 0.05, leftDy: 0.2, rightDx: -0.1, rightDy: 0.1, leftCount: 30, rightCount: 4)
    var s = SwitchableSpatialCalibrator(variant: .hierarchical, isSecureInput: false, twoZone: TouchOffsetCalibrator(snapshot: legacy))
    let seeded = s.seedHierarchicalFromTwoZoneIfMissing(layout: layout420)
    #expect(seeded)
    #expect(s.hierarchical.snapshot == HSB.Snapshot.migrating(legacy, layout: layout420))
    #expect(s.hierarchical.snapshot.tables[sig]?.zones["l"]?.weight == 10)
    #expect(s.hierarchical.snapshot.tables[sig]?.rows.isEmpty == true)
    let again = s.seedHierarchicalFromTwoZoneIfMissing(layout: layout420)
    #expect(!again)                                                             // only once per grid

    // A grid that already learned in memory is never overwritten.
    var learned = HSB()
    feed(&learned, "d", dxPt: -3, dyPt: 1, count: 2)
    var t = SwitchableSpatialCalibrator(variant: .hierarchical, isSecureInput: false,
                                        twoZone: TouchOffsetCalibrator(snapshot: legacy), hierarchical: learned)
    let overwrote = t.seedHierarchicalFromTwoZoneIfMissing(layout: layout420)
    #expect(!overwrote)
    #expect(t.hierarchical == learned)
    // Another grid (English) is seeded next to the existing table.
    let en = HSBKeyLayout(keys: GboardEnglishGeometry.makeKeys(keyboardWidth: width420),
                          gridWidth: GboardEnglishGeometry.usableWidth(forKeyboardWidth: width420))
    let seededEnglish = t.seedHierarchicalFromTwoZoneIfMissing(layout: en)
    #expect(seededEnglish)
    #expect(t.hierarchical.snapshot.tables[sig] == learned.snapshot.tables[sig])
    #expect(t.hierarchical.snapshot.tables[en.signature] != nil)

    // No two-zone data, or Secure Input → nothing added.
    var cold = SwitchableSpatialCalibrator(variant: .hierarchical, isSecureInput: false)
    let coldSeeded = cold.seedHierarchicalFromTwoZoneIfMissing(layout: layout420)
    #expect(!coldSeeded && cold.hierarchical.snapshot == .empty)
    var secure = SwitchableSpatialCalibrator(variant: .hierarchical, isSecureInput: true, twoZone: TouchOffsetCalibrator(snapshot: legacy))
    let secureSeeded = secure.seedHierarchicalFromTwoZoneIfMissing(layout: layout420)
    #expect(!secureSeeded && secure.hierarchical.snapshot == .empty)
}

@Test("SB31: the process cache keeps sparse cells across keyboard rebuilds, holds no staged tap, batches writes every 20 confirmations and drops on reset or a new generation")
func sb31SessionCache() throws {
    var cache = HierarchicalSpatialSessionCache()
    var c = HSB()
    // 3 sparse taps (never on disk) plus a staged tap.
    feed(&c, "d", dxPt: -3, dyPt: 2, count: 3)
    let staged = c.observation(rawX: keys420[index("i")].frame.midX, rawY: keys420[index("i")].frame.midY,
                               keyIndex: index("i"), layout: layout420, isSecureInput: false)
    c.recordTap(staged, isSecureInput: false)
    #expect(c.pendingTap != nil)
    let dueAfterThree = cache.record(c, generation: 4, newConfirmations: 3)
    #expect(!dueAfterThree)
    #expect(try c.persistedData() == Data("{\"tables\":{},\"version\":2}".utf8))
    // Rebuild: the sparse row cell is back, the staged tap is not.
    let rebuilt = HSB(snapshot: cache.restoredSnapshot(disk: .empty, generation: 4))
    #expect(rebuilt.snapshot == c.snapshot)
    #expect(rebuilt.pendingTap == nil)
    #expect(rebuilt.snapshot.tables[sig]?.rows["2,l"] != nil)

    // Batch: due only after 20 confirmations; markWritten restarts the count.
    for n in 4...20 {
        let due = cache.record(c, generation: 4, newConfirmations: 1)
        #expect(due == (n >= 20))
    }
    cache.markWritten()
    #expect(!cache.isWriteDue && cache.confirmationsSinceWrite == 0)

    // Cache wins over disk for its grids; disk fills grids the cache lacks.
    var other = HSB()
    let enKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: width420)
    let en = HSBKeyLayout(keys: enKeys, gridWidth: GboardEnglishGeometry.usableWidth(forKeyboardWidth: width420))
    for _ in 0..<12 {
        other.observe(other.observation(rawX: enKeys[0].frame.midX + 2, rawY: enKeys[0].frame.midY, keyIndex: 0,
                                        layout: en, isSecureInput: false)!, isSecureInput: false)
    }
    let disk = HSB.Snapshot.decode(try other.persistedData())
    let merged = cache.restoredSnapshot(disk: disk, generation: 4)
    #expect(merged.tables[sig] == c.snapshot.tables[sig] && merged.tables[en.signature] == disk.tables[en.signature])

    // Another generation: disk only; recording under it drops the old state and counter first.
    #expect(cache.restoredSnapshot(disk: disk, generation: 5) == disk)
    cache.record(c, generation: 4, newConfirmations: 7)
    cache.record(HSB(), generation: 5, newConfirmations: 1)
    #expect(cache.generation == 5 && cache.tables.isEmpty && cache.confirmationsSinceWrite == 1)
    cache.record(c, generation: 5, newConfirmations: 0)
    cache.invalidate()
    #expect(cache == HierarchicalSpatialSessionCache())
    #expect(cache.restoredSnapshot(disk: .empty, generation: 5) == .empty)
    // Saturating counter.
    cache.record(c, generation: 1, newConfirmations: Int.max)
    cache.record(c, generation: 1, newConfirmations: 5)
    #expect(cache.confirmationsSinceWrite == Int.max)
}
