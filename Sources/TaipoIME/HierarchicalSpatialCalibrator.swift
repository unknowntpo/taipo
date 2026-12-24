import Foundation

/// Which touch-offset calibrator the keyboard uses (Spec 058 A/B switch).
///
/// `twoZone` is the shipped `TouchOffsetCalibrator` (control group). `hierarchical` is
/// `HierarchicalSpatialCalibrator`. Both keep separate persisted state, so switching never erases either.
public enum SpatialCalibrationVariant: String, Codable, CaseIterable, Equatable, Sendable {
    case twoZone
    case hierarchical
}

/// Position-only index of one key on a grid: row index (top = 0) and column index inside that row.
/// Holds ZERO characters.
public struct KeySlot: Hashable, Codable, Sendable {
    public let row: Int
    public let column: Int
    public let zone: ThumbZone

    public init(row: Int, column: Int, zone: ThumbZone) {
        self.row = row
        self.column = column
        self.zone = zone
    }
}

/// Numeric-only view of a key grid for `HierarchicalSpatialCalibrator` (Spec 058 SB1).
///
/// Rows come from distinct key `minY` values, columns from `minX` order inside a row, and the thumb zone
/// from the key CENTER (`midX < gridWidth / 2`), never from the raw touch.
public struct HSBKeyLayout: Equatable, Sendable {
    public struct Key: Equatable, Sendable {
        public let slot: KeySlot
        public let frame: PanelRect
    }

    /// Row key counts, e.g. `"11-10-10-10"` for the 41-key Zhuyin grid. Keeps grids' state apart.
    public let signature: String
    public let gridWidth: Double
    /// Same order as the `keys` array passed to `init`.
    public let keys: [Key]

    public init(keys geometry: [KeyGeometry], gridWidth: Double) {
        let rowTops = Array(Set(geometry.map { ($0.frame.minY * 2.0).rounded() / 2.0 })).sorted()
        var rowOf: [Int] = []
        rowOf.reserveCapacity(geometry.count)
        for g in geometry {
            let top = (g.frame.minY * 2.0).rounded() / 2.0
            rowOf.append(rowTops.firstIndex(of: top) ?? 0)
        }
        var columnOf = Array(repeating: 0, count: geometry.count)
        var counts: [Int] = []
        for row in rowTops.indices {
            let members = geometry.indices.filter { rowOf[$0] == row }
                .sorted { geometry[$0].frame.minX < geometry[$1].frame.minX }
            for (col, index) in members.enumerated() { columnOf[index] = col }
            counts.append(members.count)
        }
        self.signature = counts.map(String.init).joined(separator: "-")
        self.gridWidth = gridWidth
        self.keys = geometry.indices.map { i in
            let frame = geometry[i].frame
            let zone: ThumbZone = frame.midX < gridWidth * 0.5 ? .left : .right
            return Key(slot: KeySlot(row: rowOf[i], column: columnOf[i], zone: zone), frame: frame)
        }
    }

    /// Row key counts parsed from a signature such as `"11-10-10-10"`. `nil` unless it has 1...`maxRows`
    /// rows of 1...`maxKeysPerRow` keys written as plain decimals.
    public static func rowCounts(signature: String) -> [Int]? {
        let parts = signature.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...HierarchicalSpatialCalibrator.maxRows).contains(parts.count) else { return nil }
        var counts: [Int] = []
        for p in parts {
            guard let n = Int(p), String(n) == p, (1...HierarchicalSpatialCalibrator.maxKeysPerRow).contains(n) else {
                return nil
            }
            counts.append(n)
        }
        return counts
    }

    /// Index of the key whose center is within 0.5 pt of `(x, y)` (maps a resolved key center back to a slot).
    public func keyIndex(centerX x: Double, centerY y: Double) -> Int? {
        keys.firstIndex { abs($0.frame.midX - x) <= 0.5 && abs($0.frame.midY - y) <= 0.5 }
    }
}

/// Spec 058: Hierarchical Spatial Backoff (HSB) touch-offset calibrator.
///
/// Follows the backoff idea of Yin, Ouyang, Partridge & Zhai (UIST 2013): a fine estimate is shrunk toward a
/// coarser estimate when it has few samples. Tiers (all in key-size units):
/// - tier 0: `(0, 0)`
/// - tier 1 global: `μg = Wg / (Wg + kg) · mean_g`
/// - tier 1b thumb zone (left / right half): `μz = Wz / (Wz + kz) · mean_z + kz / (Wz + kz) · μg`
/// - tier 2 row × thumb zone: `μr = Wr / (Wr + kr) · mean_r + kr / (Wr + kr) · μz`
/// - tier 3 key (research only, `Config.perKeyTier`): `μk = Wk / (Wk + kk) · mean_k + kk / (Wk + kk) · μr`
///
/// The shipping candidate is the three-level model `global -> zone -> rowZone`. With `perKeyTier == false`
/// the key tier is neither computed nor written.
///
/// `W` is an exponentially decayed sample weight. Every accepted observation multiplies EVERY cell of its
/// grid by `0.5^(1 / halfLife)` of the cell's tier before the new sample is added (eager decay). State holds
/// no clock or sequence number, so it cannot overflow and the persisted JSON carries no per-cell timestamps.
///
/// Decoding shifts every key center by its own offset and picks the nearest shifted center, so the row
/// estimate is chosen by the intended key, not by the raw row the touch fell in.
///
/// Privacy & safety: state is numbers keyed by row indices and thumb zones only (no characters, no text,
/// no key entries on disk). Secure Input never shifts and never updates. Taps further than
/// `maxAcceptedDistance` key sizes (elliptical) from the confirmed key are ignored, also at the update
/// point. Every axis is clamped to `±maxOffsetClamp`.
public struct HierarchicalSpatialCalibrator: Equatable, Sendable {
    /// Largest accepted observation distance in key sizes any `Config` may use (validation bound).
    public static let maxObservationDistance = 2.0
    /// Most grids (`HSBKeyLayout.signature` values) one snapshot may hold.
    public static let maxTables = 8
    /// Largest number of rows / keys per row a grid signature may declare.
    public static let maxRows = 8
    public static let maxKeysPerRow = 20
    /// Smallest decayed weight a cell needs to be written to disk (Spec 058 SB25). Sparse cells stay in memory
    /// only: their fractional weights `0.5^(n / halfLife)` would reveal the exact order of the last few taps.
    public static let minPersistedWeight = 5.0
    /// Written weights are rounded DOWN to one of these buckets (Spec 058 SB25, SB29). The first one is
    /// `minPersistedWeight`. A bucket above the tier's `floor(weightCap)` is never used.
    public static let persistedWeightBuckets: [Double] = [5, 10, 20, 40]
    /// Written mean offsets are rounded to multiples of this step (key-size units, 1/32 key).
    public static let persistedMeanStep = 1.0 / 32.0

    public struct Config: Equatable, Sendable {
        /// Pseudo-count `k` of each tier (shrinkage strength toward the tier above).
        public let globalPriorStrength: Double
        public let zonePriorStrength: Double
        public let rowPriorStrength: Double
        public let keyPriorStrength: Double
        /// Half-life in accepted observations of each tier's decayed weight.
        public let globalHalfLife: Double
        public let zoneHalfLife: Double
        public let rowHalfLife: Double
        public let keyHalfLife: Double
        /// Research switch for the per-key tier. `false` (default): the key tier is never computed or written.
        public let perKeyTier: Bool
        /// Per-axis clamp of the final offset in key-size units.
        public let maxOffsetClamp: Double
        /// Elliptical outlier gate `sqrt(dx² + dy²) <= maxAcceptedDistance` in key-size units.
        public let maxAcceptedDistance: Double

        /// Shipping candidate: three levels, `k = (16, 10, 6)`, half-lives `(20, 20, 40)`.
        public static let `default` = Config()

        /// The c0e6dc0 four-level model, kept only for offline comparison.
        public static let fourTierResearch = Config(
            globalPriorStrength: 6, zonePriorStrength: 6, rowPriorStrength: 10, keyPriorStrength: 16,
            globalHalfLife: 20, zoneHalfLife: 20, rowHalfLife: 40, keyHalfLife: 150, perKeyTier: true)

        public init(
            globalPriorStrength: Double = 16.0,
            zonePriorStrength: Double = 10.0,
            rowPriorStrength: Double = 6.0,
            keyPriorStrength: Double = 16.0,
            globalHalfLife: Double = 20.0,
            zoneHalfLife: Double = 20.0,
            rowHalfLife: Double = 40.0,
            keyHalfLife: Double = 150.0,
            perKeyTier: Bool = false,
            maxOffsetClamp: Double = 0.40,
            maxAcceptedDistance: Double = 1.0
        ) {
            func positive(_ v: Double, _ fallback: Double) -> Double { v.isFinite && v > 0 ? v : fallback }
            self.globalPriorStrength = positive(globalPriorStrength, 16.0)
            self.zonePriorStrength = positive(zonePriorStrength, 10.0)
            self.rowPriorStrength = positive(rowPriorStrength, 6.0)
            self.keyPriorStrength = positive(keyPriorStrength, 16.0)
            self.globalHalfLife = positive(globalHalfLife, 20.0)
            self.zoneHalfLife = positive(zoneHalfLife, 20.0)
            self.rowHalfLife = positive(rowHalfLife, 40.0)
            self.keyHalfLife = positive(keyHalfLife, 150.0)
            self.perKeyTier = perKeyTier
            self.maxOffsetClamp = max(maxOffsetClamp.isFinite ? maxOffsetClamp : 0.40, 0.0)
            let d = maxAcceptedDistance.isFinite ? maxAcceptedDistance : 1.0
            self.maxAcceptedDistance = min(max(d, 0.0), HierarchicalSpatialCalibrator.maxObservationDistance)
        }

        /// Per-observation decay factor `0.5^(1 / halfLife)`.
        static func factor(_ halfLife: Double) -> Double { pow(0.5, 1.0 / halfLife) }

        /// Largest weight an eagerly decayed cell can reach: `1 / (1 - 0.5^(1 / halfLife))`.
        static func weightCap(_ halfLife: Double) -> Double {
            let f = factor(halfLife)
            return f < 1 ? 1.0 / (1.0 - f) : .greatestFiniteMagnitude
        }
    }

    /// Decayed sufficient statistics of one cell. No clock: decay is applied eagerly.
    public struct Cell: Codable, Equatable, Sendable {
        public var weight: Double
        public var sumDx: Double
        public var sumDy: Double

        public init(weight: Double = 0, sumDx: Double = 0, sumDy: Double = 0) {
            self.weight = weight
            self.sumDx = sumDx
            self.sumDy = sumDy
        }

        mutating func scale(_ f: Double) {
            weight *= f
            sumDx *= f
            sumDy *= f
        }

        /// Finite, non-negative weight at most `weightCap`, and vector length
        /// `hypot(sumDx, sumDy) <= weight · maxObservationDistance`: every sample is a vector of length at most
        /// `maxObservationDistance`, so a longer decayed sum is impossible. The bound is the static 2.0, not
        /// `Config.maxAcceptedDistance`, so a config change never drops a table, and a migrated two-zone
        /// offset (at most `0.25·√2` per sample) always fits.
        func isValid(weightCap: Double) -> Bool {
            guard weight.isFinite, sumDx.isFinite, sumDy.isFinite, weight >= 0 else { return false }
            let tol = 1e-9
            guard weight <= weightCap * (1 + tol) + tol else { return false }
            let bound = weight * HierarchicalSpatialCalibrator.maxObservationDistance * (1 + tol) + tol
            return hypot(sumDx, sumDy) <= bound
        }

        /// Write-path privacy summary (Spec 058 SB25, SB29): `nil` when the in-memory weight is below
        /// `minPersistedWeight`. Otherwise the weight is rounded DOWN to the largest bucket of
        /// `persistedWeightBuckets` that fits (never above `floor(weightCap)`), and the mean offset is rounded
        /// to `persistedMeanStep` per axis (toward zero when nearest rounding would leave the
        /// `maxObservationDistance` radius). The sums are `mean × weight`, so a second pass is bit-identical.
        public func persistable(weightCap: Double) -> Cell? {
            guard weight >= HierarchicalSpatialCalibrator.minPersistedWeight, weight.isFinite else { return nil }
            let limit = min(weight, weightCap.rounded(.down))
            guard let w = HierarchicalSpatialCalibrator.persistedWeightBuckets.last(where: { $0 <= limit }) else {
                return nil
            }
            let step = HierarchicalSpatialCalibrator.persistedMeanStep
            let mx = sumDx / weight, my = sumDy / weight
            var qx = (mx / step).rounded() * step, qy = (my / step).rounded() * step
            if hypot(qx, qy) > HierarchicalSpatialCalibrator.maxObservationDistance {
                qx = (mx / step).rounded(.towardZero) * step
                qy = (my / step).rounded(.towardZero) * step
            }
            return Cell(weight: w, sumDx: qx * w, sumDy: qy * w)
        }
    }

    /// State of one grid (one `HSBKeyLayout.signature`).
    public struct Table: Codable, Equatable, Sendable {
        public var global: Cell
        /// Key `"l"` / `"r"`.
        public var zones: [String: Cell]
        /// Key `"row,zone"` (zone `l`/`r`).
        public var rows: [String: Cell]
        /// Key `"row,column"`. Research tier: in memory only, never encoded or decoded.
        public var keys: [String: Cell]

        public init(
            global: Cell = Cell(),
            zones: [String: Cell] = [:],
            rows: [String: Cell] = [:],
            keys: [String: Cell] = [:]
        ) {
            self.global = global
            self.zones = zones
            self.rows = rows
            self.keys = keys
        }

        private enum CodingKeys: String, CodingKey { case global, zones, rows }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            global = try c.decode(Cell.self, forKey: .global)
            zones = try c.decode([String: Cell].self, forKey: .zones)
            rows = try c.decode([String: Cell].self, forKey: .rows)
            keys = [:]
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(global, forKey: .global)
            try c.encode(zones, forKey: .zones)
            try c.encode(rows, forKey: .rows)
        }
    }

    /// Versioned, numeric-only persisted state (Spec 058 SB5, SB21, SB22).
    public struct Snapshot: Codable, Equatable, Sendable {
        /// Version 2: no clocks and no key entries. Version 1 (c0e6dc0, never shipped) decodes to empty.
        public static let currentVersion = 2
        public var version: Int
        /// Keyed by `HSBKeyLayout.signature`.
        public var tables: [String: Table]

        public static let empty = Snapshot()

        public init(version: Int = Snapshot.currentVersion, tables: [String: Table] = [:]) {
            self.version = version
            self.tables = tables
        }

        /// The one validation path shared by `HierarchicalSpatialCalibrator.init`, `decode`, `migrating`
        /// and `encoded`. An unknown version or too many tables gives `.empty`. A table with an invalid
        /// signature, an unknown or out-of-range cell key, or any invalid cell (non-finite, negative weight,
        /// weight above the tier's decay cap, impossible sum) is dropped whole. Key cells survive only when
        /// `config.perKeyTier` is on.
        public func sanitized(config: Config = .default) -> Snapshot {
            guard version == Snapshot.currentVersion, tables.count <= HierarchicalSpatialCalibrator.maxTables else {
                return .empty
            }
            var clean = Snapshot()
            for (sig, table) in tables {
                if let t = Self.validTable(table, signature: sig, config: config) { clean.tables[sig] = t }
            }
            return clean
        }

        private static func validTable(_ t: Table, signature: String, config: Config) -> Table? {
            guard let counts = HSBKeyLayout.rowCounts(signature: signature) else { return nil }
            guard t.global.isValid(weightCap: Config.weightCap(config.globalHalfLife)) else { return nil }
            let zoneCap = Config.weightCap(config.zoneHalfLife)
            guard t.zones.count <= 2, t.zones.allSatisfy({ ($0.key == "l" || $0.key == "r") && $0.value.isValid(weightCap: zoneCap) }) else {
                return nil
            }
            let rowCap = Config.weightCap(config.rowHalfLife)
            guard t.rows.count <= 2 * counts.count, t.rows.allSatisfy({ k, v in
                guard let (row, zone) = parseRowKey(k) else { return false }
                return row < counts.count && !zone.isEmpty && v.isValid(weightCap: rowCap)
            }) else { return nil }
            var keys: [String: Cell] = [:]
            if config.perKeyTier {
                let keyCap = Config.weightCap(config.keyHalfLife)
                guard t.keys.allSatisfy({ k, v in
                    guard let (row, col) = parseKeyKey(k) else { return false }
                    return row < counts.count && col < counts[row] && v.isValid(weightCap: keyCap)
                }) else { return nil }
                keys = t.keys
            }
            return Table(global: t.global, zones: t.zones, rows: t.rows, keys: keys)
        }

        private static func parseRowKey(_ s: String) -> (Int, String)? {
            let p = s.split(separator: ",", omittingEmptySubsequences: false)
            guard p.count == 2, p[1] == "l" || p[1] == "r", let row = Int(p[0]), row >= 0,
                  String(row) == p[0] else { return nil }
            return (row, String(p[1]))
        }

        private static func parseKeyKey(_ s: String) -> (Int, Int)? {
            let p = s.split(separator: ",", omittingEmptySubsequences: false)
            guard p.count == 2, let row = Int(p[0]), let col = Int(p[1]), row >= 0, col >= 0,
                  String(row) == p[0], String(col) == p[1] else { return nil }
            return (row, col)
        }

        /// What `encoded` writes (Spec 058 SB25, SB29): `sanitized(config:)`, then every cell below
        /// `minPersistedWeight` dropped, every kept weight rounded down to a bucket and every kept mean
        /// quantized to 1/32 key (`Cell.persistable`), the global cell rebuilt from both quantized zones when
        /// both are kept, then `sanitized(config:)` again. A table with no kept cell is dropped. The in-memory
        /// state, `observe` and the offline benchmark never go through this; only disk does.
        public func persistable(config: Config = .default) -> Snapshot {
            let s = sanitized(config: config)
            let gCap = Config.weightCap(config.globalHalfLife)
            let zCap = Config.weightCap(config.zoneHalfLife)
            let rCap = Config.weightCap(config.rowHalfLife)
            var out = Snapshot()
            for (sig, t) in s.tables {
                let zones = t.zones.compactMapValues { $0.persistable(weightCap: zCap) }
                let rows = t.rows.compactMapValues { $0.persistable(weightCap: rCap) }
                let global: Cell?
                if let l = zones["l"], let r = zones["r"] {
                    // Both zones written: global is rebuilt from the two quantized zones (scaled down to
                    // `floor(cap)` when needed), never stored exactly. Its mean then only shows the bucket ratio.
                    let total = l.weight + r.weight
                    let f = min(1.0, gCap.rounded(.down) / total)
                    global = Cell(weight: total * f, sumDx: (l.sumDx + r.sumDx) * f, sumDy: (l.sumDy + r.sumDy) * f)
                } else {
                    global = t.global.persistable(weightCap: gCap)
                }
                guard global != nil || !zones.isEmpty || !rows.isEmpty else { continue }
                out.tables[sig] = Table(global: global ?? Cell(), zones: zones, rows: rows)
            }
            return out.sanitized(config: config)
        }

        /// Numeric-only JSON of `persistable(config:)`. Never contains key entries, clocks, characters, sparse
        /// cells, exact weights or exact means.
        public func encoded(config: Config = .default) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(persistable(config: config))
        }

        /// Decodes and sanitizes a v2 snapshot. Legacy two-zone JSON, v1 or unknown versions, corrupt
        /// data, and any value failing `sanitized(config:)` decode to `.empty` (or drop that table) without
        /// throwing.
        public static func decode(_ data: Data, config: Config = .default) -> Snapshot {
            guard let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return .empty }
            return snap.sanitized(config: config)
        }

        /// Seeds a fresh snapshot from a shipped two-zone `TouchOffsetCalibrator.Snapshot` (Spec 058 SB5):
        /// each zone's offset seeds tier 1b with weight `min(count, 10)`, and the count-weighted mean seeds
        /// tier 1. Rows start empty. The result goes through `sanitized(config:)`.
        public static func migrating(
            _ legacy: TouchOffsetCalibrator.Snapshot,
            layout: HSBKeyLayout,
            config: Config = .default
        ) -> Snapshot {
            let s = legacy.sanitized()
            let lw = Double(min(s.leftCount, 10))
            let rw = Double(min(s.rightCount, 10))
            var table = Table()
            if lw + rw > 0 {
                table.global = Cell(
                    weight: lw + rw,
                    sumDx: s.leftDx * lw + s.rightDx * rw,
                    sumDy: s.leftDy * lw + s.rightDy * rw
                )
            }
            if lw > 0 { table.zones[zoneKey(.left)] = Cell(weight: lw, sumDx: s.leftDx * lw, sumDy: s.leftDy * lw) }
            if rw > 0 { table.zones[zoneKey(.right)] = Cell(weight: rw, sumDx: s.rightDx * rw, sumDy: s.rightDy * rw) }
            return Snapshot(tables: [layout.signature: table]).sanitized(config: config)
        }
    }

    /// Numeric-only staged tap waiting for confirmation (next non-Backspace event) or cancellation.
    public struct Observation: Equatable, Sendable {
        public let signature: String
        public let slot: KeySlot
        /// Raw touch minus confirmed key center, in key-size units.
        public let relDx: Double
        public let relDy: Double
    }

    public let config: Config
    public private(set) var snapshot: Snapshot
    public private(set) var pendingTap: Observation?

    /// `snapshot` goes through `Snapshot.sanitized(config:)`, the same check `decode` uses.
    public init(snapshot: Snapshot = .empty, config: Config = .default) {
        self.config = config
        self.snapshot = snapshot.sanitized(config: config)
        self.pendingTap = nil
    }

    /// The only supported way to persist this calibrator: sanitized, sparse cells dropped, integer weights
    /// (Spec 058 SB22, SB25). Never `JSONEncoder` a raw `Snapshot`.
    public func persistedData() throws -> Data { try snapshot.encoded(config: config) }

    static func zoneKey(_ zone: ThumbZone) -> String { zone == .left ? "l" : "r" }
    static func rowKey(_ row: Int, _ zone: ThumbZone) -> String { "\(row),\(zone == .left ? "l" : "r")" }
    static func keyKey(_ slot: KeySlot) -> String { "\(slot.row),\(slot.column)" }

    // MARK: - Estimates

    @inline(__always)
    private static func shrink(_ cell: Cell?, strength k: Double, toward prior: (dx: Double, dy: Double))
        -> (dx: Double, dy: Double) {
        guard let cell, cell.weight > 1e-9 else { return prior }
        let w = cell.weight
        let a = w / (w + k)
        return (
            dx: a * (cell.sumDx / w) + (1 - a) * prior.dx,
            dy: a * (cell.sumDy / w) + (1 - a) * prior.dy
        )
    }

    /// Tier-1 estimate for a grid.
    public func globalOffset(signature: String) -> (dx: Double, dy: Double) {
        guard let table = snapshot.tables[signature] else { return (0, 0) }
        return Self.shrink(table.global, strength: config.globalPriorStrength, toward: (0, 0))
    }

    /// Tier-1b estimate for one thumb zone.
    public func zoneOffset(signature: String, zone: ThumbZone) -> (dx: Double, dy: Double) {
        let g = globalOffset(signature: signature)
        guard let table = snapshot.tables[signature] else { return g }
        return Self.shrink(table.zones[Self.zoneKey(zone)], strength: config.zonePriorStrength, toward: g)
    }

    /// Tier-2 estimate for one row × thumb zone.
    public func rowOffset(signature: String, row: Int, zone: ThumbZone) -> (dx: Double, dy: Double) {
        let z = zoneOffset(signature: signature, zone: zone)
        guard let table = snapshot.tables[signature] else { return z }
        return Self.shrink(table.rows[Self.rowKey(row, zone)], strength: config.rowPriorStrength, toward: z)
    }

    /// Final clamped offset (key-size units) applied to `slot`: the row × zone estimate, refined by the
    /// key tier only when `config.perKeyTier` is on.
    public func keyOffset(signature: String, slot: KeySlot) -> (dx: Double, dy: Double) {
        var k = rowOffset(signature: signature, row: slot.row, zone: slot.zone)
        if config.perKeyTier, let table = snapshot.tables[signature] {
            k = Self.shrink(table.keys[Self.keyKey(slot)], strength: config.keyPriorStrength, toward: k)
        }
        let limit = config.maxOffsetClamp
        return (dx: min(max(k.dx, -limit), limit), dy: min(max(k.dy, -limit), limit))
    }

    // MARK: - Decode

    /// Index (into `layout.keys`) of the key whose offset-shifted center is nearest to `(x, y)` in
    /// key-size-normalized distance, plus that key's offset in points. `nil` for an empty layout.
    public func decode(x: Double, y: Double, layout: HSBKeyLayout) -> (index: Int, dxPt: Double, dyPt: Double)? {
        var best: (index: Int, dxPt: Double, dyPt: Double)?
        var bestDist = Double.infinity
        for (i, key) in layout.keys.enumerated() {
            let w = key.frame.width, h = key.frame.height
            guard w > 0, h > 0 else { continue }
            let off = keyOffset(signature: layout.signature, slot: key.slot)
            let nx = (x - (key.frame.midX + off.dx * w)) / w
            let ny = (y - (key.frame.midY + off.dy * h)) / h
            let d = nx * nx + ny * ny
            if d < bestDist {
                bestDist = d
                best = (index: i, dxPt: off.dx * w, dyPt: off.dy * h)
            }
        }
        return best
    }

    /// Raw touch shifted by the decoded key's offset, for the existing geometric hit-test / soft-key path.
    /// Secure Input, non-finite input, or a cold grid returns `(x, y)` unchanged.
    public func compensatedPoint(
        x: Double,
        y: Double,
        layout: HSBKeyLayout,
        isSecureInput: Bool
    ) -> (x: Double, y: Double) {
        guard !isSecureInput, x.isFinite, y.isFinite,
              let hit = decode(x: x, y: y, layout: layout) else {
            return (x: x, y: y)
        }
        return (x: x - hit.dxPt, y: y - hit.dyPt)
    }

    // MARK: - Update

    /// Builds a numeric observation for a tap confirmed as `layout.keys[keyIndex]`.
    /// Returns `nil` for Secure Input, an invalid index, non-finite input, or an outlier.
    public func observation(
        rawX: Double,
        rawY: Double,
        keyIndex: Int,
        layout: HSBKeyLayout,
        isSecureInput: Bool
    ) -> Observation? {
        guard !isSecureInput, rawX.isFinite, rawY.isFinite, layout.keys.indices.contains(keyIndex) else {
            return nil
        }
        let key = layout.keys[keyIndex]
        let w = key.frame.width, h = key.frame.height
        guard w > 0, h > 0 else { return nil }
        let dx = (rawX - key.frame.midX) / w
        let dy = (rawY - key.frame.midY) / h
        guard (dx * dx + dy * dy).squareRoot() <= config.maxAcceptedDistance else { return nil }
        return Observation(signature: layout.signature, slot: key.slot, relDx: dx, relDy: dy)
    }

    /// Converts the shipped `TouchOffsetCalibrator.PendingTap` (resolved key center + raw point).
    public func observation(
        from tap: TouchOffsetCalibrator.PendingTap,
        layout: HSBKeyLayout,
        isSecureInput: Bool
    ) -> Observation? {
        guard let index = layout.keyIndex(centerX: tap.keyCenterX, centerY: tap.keyCenterY) else { return nil }
        return observation(rawX: tap.rawX, rawY: tap.rawY, keyIndex: index, layout: layout, isSecureInput: isSecureInput)
    }

    /// Adds one confirmed observation to every tier of its grid. Re-checks THIS calibrator's outlier gate
    /// and the slot against the grid signature, so an observation built by a laxer calibrator cannot slip
    /// in. Returns `true` iff the state changed.
    @discardableResult
    public mutating func observe(_ obs: Observation, isSecureInput: Bool) -> Bool {
        guard !isSecureInput, obs.relDx.isFinite, obs.relDy.isFinite,
              (obs.relDx * obs.relDx + obs.relDy * obs.relDy).squareRoot() <= config.maxAcceptedDistance,
              let counts = HSBKeyLayout.rowCounts(signature: obs.signature),
              obs.slot.row >= 0, obs.slot.row < counts.count,
              obs.slot.column >= 0, obs.slot.column < counts[obs.slot.row] else {
            return false
        }
        if snapshot.tables[obs.signature] == nil, snapshot.tables.count >= Self.maxTables { return false }
        var table = snapshot.tables[obs.signature] ?? Table()

        table.global.scale(Config.factor(config.globalHalfLife))
        let fz = Config.factor(config.zoneHalfLife)
        for k in table.zones.keys { table.zones[k]!.scale(fz) }
        let fr = Config.factor(config.rowHalfLife)
        for k in table.rows.keys { table.rows[k]!.scale(fr) }
        if config.perKeyTier {
            let fk = Config.factor(config.keyHalfLife)
            for k in table.keys.keys { table.keys[k]!.scale(fk) }
        } else {
            table.keys = [:]
        }

        func add(_ cell: inout Cell) {
            cell.weight += 1
            cell.sumDx += obs.relDx
            cell.sumDy += obs.relDy
        }
        add(&table.global)
        add(&table.zones[Self.zoneKey(obs.slot.zone), default: Cell()])
        add(&table.rows[Self.rowKey(obs.slot.row, obs.slot.zone), default: Cell()])
        if config.perKeyTier { add(&table.keys[Self.keyKey(obs.slot), default: Cell()]) }
        snapshot.tables[obs.signature] = table
        return true
    }

    /// Stages `obs` and confirms the previous staged tap. `nil` (outlier) still confirms the previous tap
    /// but stages nothing. Secure Input clears the stage and updates nothing.
    /// Returns `true` iff the confirmed previous tap changed the state.
    @discardableResult
    public mutating func recordTap(_ obs: Observation?, isSecureInput: Bool) -> Bool {
        if isSecureInput {
            pendingTap = nil
            return false
        }
        var updated = false
        if let prior = pendingTap { updated = observe(prior, isSecureInput: false) }
        pendingTap = obs
        return updated
    }

    /// Backspace: drop the staged tap so a corrected typo never enters the estimate.
    public mutating func cancelPendingTap() {
        pendingTap = nil
    }

    /// Space / Enter / candidate commit: confirm the staged tap. Returns `true` iff the state changed.
    @discardableResult
    public mutating func confirmPendingTap(isSecureInput: Bool) -> Bool {
        guard let tap = pendingTap else { return false }
        pendingTap = nil
        return isSecureInput ? false : observe(tap, isSecureInput: false)
    }

    public mutating func reset() {
        snapshot = .empty
        pendingTap = nil
    }

    /// Spec 058 SB30: adds every table of `seed` (sanitized) whose grid has no table yet, up to `maxTables`.
    /// Existing tables and in-memory learning are never replaced. Returns `true` iff a table was added.
    @discardableResult
    public mutating func addMissingTables(from seed: Snapshot) -> Bool {
        var added = false
        for (sig, table) in seed.sanitized(config: config).tables.sorted(by: { $0.key < $1.key })
        where snapshot.tables[sig] == nil && snapshot.tables.count < Self.maxTables {
            guard table.global.weight > 0 || !table.zones.isEmpty || !table.rows.isEmpty else { continue }
            snapshot.tables[sig] = table
            added = true
        }
        return added
    }
}

/// Spec 058 SB19: holds both calibrators for the Phase 2 A/B switch.
///
/// Both calibrators learn from every tap, so the one not selected stays warm. Only `variant` decides which
/// one shifts the touch point. Switching `variant` keeps both states.
///
/// Secure Input is ONE stored flag (`isSecureInput`), set by `setSecureInput(_:)` and read by every call,
/// so no call site can forget to pass it. Entering a secure field drops both staged taps at once.
public struct SwitchableSpatialCalibrator: Equatable, Sendable {
    /// Which calibrator changed state, so each side can schedule its own persistence.
    public struct Update: Equatable, Sendable {
        public var twoZone: Bool
        public var hierarchical: Bool
        public var any: Bool { twoZone || hierarchical }
        public init(twoZone: Bool, hierarchical: Bool) {
            self.twoZone = twoZone
            self.hierarchical = hierarchical
        }
        public static let none = Update(twoZone: false, hierarchical: false)
    }

    public var variant: SpatialCalibrationVariant
    public private(set) var isSecureInput: Bool
    public private(set) var twoZone: TouchOffsetCalibrator
    public private(set) var hierarchical: HierarchicalSpatialCalibrator

    public init(
        variant: SpatialCalibrationVariant,
        isSecureInput: Bool,
        twoZone: TouchOffsetCalibrator = TouchOffsetCalibrator(),
        hierarchical: HierarchicalSpatialCalibrator = HierarchicalSpatialCalibrator()
    ) {
        self.variant = variant
        self.isSecureInput = isSecureInput
        self.twoZone = twoZone
        self.hierarchical = hierarchical
        if isSecureInput { cancelPendingTap() }
    }

    /// The only place the Secure Input state changes. `true` drops both staged taps immediately.
    public mutating func setSecureInput(_ secure: Bool) {
        isSecureInput = secure
        if secure { cancelPendingTap() }
    }

    /// Touch point shifted by the selected calibrator. Secure Input returns `(x, y)` unchanged.
    public func compensatedPoint(
        x: Double,
        y: Double,
        layout: HSBKeyLayout,
        unitKeyWidth: Double,
        keyHeight: Double
    ) -> (x: Double, y: Double) {
        switch variant {
        case .twoZone:
            return twoZone.compensatedPoint(x: x, y: y, keyboardWidth: layout.gridWidth, unitKeyWidth: unitKeyWidth,
                                            keyHeight: keyHeight, isSecureInput: isSecureInput)
        case .hierarchical:
            return hierarchical.compensatedPoint(x: x, y: y, layout: layout, isSecureInput: isSecureInput)
        }
    }

    /// Stages the resolved tap in both calibrators (each confirms its previous staged tap).
    @discardableResult
    public mutating func recordTap(_ tap: TouchOffsetCalibrator.PendingTap, layout: HSBKeyLayout,
                                   includesHierarchical: Bool = true) -> Update {
        let a = twoZone.recordTap(tap, isSecureInput: isSecureInput)
        guard includesHierarchical else { return Update(twoZone: a, hierarchical: false) }
        let obs = hierarchical.observation(from: tap, layout: layout, isSecureInput: isSecureInput)
        let b = hierarchical.recordTap(obs, isSecureInput: isSecureInput)
        return Update(twoZone: a, hierarchical: b)
    }

    public mutating func cancelPendingTap() {
        twoZone.cancelPendingTap()
        hierarchical.cancelPendingTap()
    }

    @discardableResult
    public mutating func confirmPendingTap(includesHierarchical: Bool = true) -> Update {
        let a = twoZone.confirmPendingTap(isSecureInput: isSecureInput)
        let b = includesHierarchical && hierarchical.confirmPendingTap(isSecureInput: isSecureInput)
        return Update(twoZone: a, hierarchical: b)
    }

    /// Clears both calibrators' states and staged taps. Keeps `variant` and `isSecureInput`.
    public mutating func reset() {
        twoZone.reset()
        hierarchical.reset()
    }

    /// Spec 058 SB30: when `layout` has no hierarchical table yet, seeds one from the two-zone offsets with
    /// `Snapshot.migrating` (each zone at most 10 weights; rows start empty). Existing tables and in-memory
    /// learning are kept. Does nothing in Secure Input. Returns `true` iff a table was added.
    @discardableResult
    public mutating func seedHierarchicalFromTwoZoneIfMissing(layout: HSBKeyLayout) -> Bool {
        guard !isSecureInput, hierarchical.snapshot.tables[layout.signature] == nil else { return false }
        let seed = HierarchicalSpatialCalibrator.Snapshot.migrating(twoZone.snapshot, layout: layout,
                                                                   config: hierarchical.config)
        return hierarchical.addMissingTables(from: seed)
    }
}


/// Spec 058 SB31: process-wide, in-memory copy of the hierarchical calibrator's CONFIRMED statistics, so a
/// keyboard that is torn down and rebuilt in the same process keeps its sparse row × zone cells (they are
/// never written to disk, SB25).
///
/// - Holds only `HierarchicalSpatialCalibrator.Table` numbers (weights and sums). Never a staged tap, text,
///   characters, key entries or timestamps.
/// - Keyed by the reset generation (`gripCalibrationResetGeneration`) and, inside it, by grid signature.
///   A different generation, or `invalidate()`, drops everything.
/// - Bounded: at most `HierarchicalSpatialCalibrator.maxTables` grids.
/// - Also owns the batch counter of new confirmations since the last disk write, so a keyboard that closes
///   every few taps still reaches a write after `writeStride` confirmations. The counter is an integer, never
///   the (saturating) decayed weight.
public struct HierarchicalSpatialSessionCache: Equatable, Sendable {
    /// New confirmations between two `persistedData()` writes. Closing the keyboard never forces a write.
    public static let writeStride = 20

    public private(set) var generation: Int?
    public private(set) var tables: [String: HierarchicalSpatialCalibrator.Table] = [:]
    public private(set) var confirmationsSinceWrite = 0

    public init() {}

    /// Copies `calibrator`'s confirmed state (sanitized, key tier dropped unless the config keeps it) after
    /// `newConfirmations` confirmed taps. A new `generation` first drops the old state and counter.
    /// Returns `true` when a batch write is due.
    @discardableResult
    public mutating func record(
        _ calibrator: HierarchicalSpatialCalibrator,
        generation: Int,
        newConfirmations: Int
    ) -> Bool {
        if self.generation != generation {
            invalidate()
            self.generation = generation
        }
        var kept = calibrator.snapshot.sanitized(config: calibrator.config).tables
        if kept.count > HierarchicalSpatialCalibrator.maxTables {
            kept = Dictionary(uniqueKeysWithValues: kept.sorted { $0.key < $1.key }
                .prefix(HierarchicalSpatialCalibrator.maxTables).map { ($0.key, $0.value) })
        }
        tables = kept
        let n = max(newConfirmations, 0)
        confirmationsSinceWrite = confirmationsSinceWrite > Int.max - n ? Int.max : confirmationsSinceWrite + n
        return isWriteDue
    }

    public var isWriteDue: Bool { confirmationsSinceWrite >= Self.writeStride }

    /// Call after a successful `persistedData()` write.
    public mutating func markWritten() { confirmationsSinceWrite = 0 }

    /// The snapshot a rebuilt keyboard starts from: the cached tables of this `generation` win over `disk`
    /// (disk holds only the quantized summary of the same state); grids missing from the cache come from
    /// `disk`, up to `maxTables`. A different generation returns `disk` unchanged.
    public func restoredSnapshot(
        disk: HierarchicalSpatialCalibrator.Snapshot,
        generation: Int,
        config: HierarchicalSpatialCalibrator.Config = .default
    ) -> HierarchicalSpatialCalibrator.Snapshot {
        guard self.generation == generation, !tables.isEmpty else { return disk.sanitized(config: config) }
        var merged = HierarchicalSpatialCalibrator.Snapshot(tables: tables)
        for (sig, t) in disk.sanitized(config: config).tables.sorted(by: { $0.key < $1.key })
        where merged.tables[sig] == nil && merged.tables.count < HierarchicalSpatialCalibrator.maxTables {
            merged.tables[sig] = t
        }
        return merged.sanitized(config: config)
    }

    /// `reset()` of the calibrator, or a new reset generation: drop every table and the counter at once.
    public mutating func invalidate() {
        generation = nil
        tables = [:]
        confirmationsSinceWrite = 0
    }
}
