//! Hierarchical Spatial Backoff (HSB) touch-offset calibrator, a pure-Rust port of the Swift
//! `HierarchicalSpatialCalibrator` (Spec 058; source of truth: branch `ios-1p1-phase2`, commit
//! 765097b, `Sources/TaipoIME/HierarchicalSpatialCalibrator.swift`). Item #232 Phase 1 (Spec 062).
//!
//! Tiers, all in key-size units (`k` = pseudo-count, `W` = exponentially decayed weight):
//! - global `μg = Wg/(Wg+kg)·mean_g` (shrunk toward 0)
//! - zone   `μz = Wz/(Wz+kz)·mean_z + kz/(Wz+kz)·μg`
//! - row×zone `μr = Wr/(Wr+kr)·mean_r + kr/(Wr+kr)·μz`, then every axis clamped to ±maxOffsetClamp
//! - key (research only, `perKeyTier`) `μk = Wk/(Wk+kk)·mean_k + kk/(Wk+kk)·μr`
//!
//! State holds numbers keyed by row indices and thumb zones only: no characters, no clocks.
//! Swift rounding maps to Rust as: `.rounded()` = `round()` (half away from zero), `.down` = `floor()`,
//! `.towardZero` = `trunc()`.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const MAX_OBSERVATION_DISTANCE: f64 = 2.0;
pub const MAX_TABLES: usize = 8;
pub const MAX_ROWS: usize = 8;
pub const MAX_KEYS_PER_ROW: usize = 20;
pub const MIN_PERSISTED_WEIGHT: f64 = 5.0;
pub const PERSISTED_WEIGHT_BUCKETS: [f64; 4] = [5.0, 10.0, 20.0, 40.0];
pub const PERSISTED_MEAN_STEP: f64 = 1.0 / 32.0;
pub const SNAPSHOT_VERSION: i64 = 2;
/// Largest key grid `KeyLayout::new` accepts (Taipo grids have 26–41 keys); bounds the per-row scan.
pub const MAX_LAYOUT_KEYS: usize = 256;

/// Why `KeyLayout::new` rejected a grid. Carries no coordinates.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LayoutError {
    /// A coordinate, size or the grid width is NaN or infinite.
    NonFinite,
    /// A key width or height, or the grid width, is zero or negative.
    NonPositiveSize,
    /// More than `MAX_LAYOUT_KEYS` keys.
    TooManyKeys,
}

impl std::fmt::Display for LayoutError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            LayoutError::NonFinite => "key layout value is not finite",
            LayoutError::NonPositiveSize => "key layout size is not positive",
            LayoutError::TooManyKeys => "key layout has too many keys",
        })
    }
}

impl std::error::Error for LayoutError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ThumbZone {
    Left,
    Right,
}

impl ThumbZone {
    fn key(self) -> &'static str {
        match self {
            ThumbZone::Left => "l",
            ThumbZone::Right => "r",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct KeySlot {
    pub row: usize,
    pub column: usize,
    pub zone: ThumbZone,
}

/// Same fields as Swift `PanelRect`: origin plus size, in points.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn mid_x(&self) -> f64 {
        self.x + self.width / 2.0
    }
    pub fn mid_y(&self) -> f64 {
        self.y + self.height / 2.0
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LayoutKey {
    pub slot: KeySlot,
    pub frame: Rect,
}

/// Numeric-only view of a key grid (Swift `HSBKeyLayout`).
#[derive(Clone, Debug, PartialEq)]
pub struct KeyLayout {
    /// Row key counts, e.g. `"11-10-10-10"`.
    pub signature: String,
    pub grid_width: f64,
    /// Same order as the frames passed to `new`.
    pub keys: Vec<LayoutKey>,
}

impl KeyLayout {
    /// Rows from distinct `minY` (rounded to 0.5 pt), columns from `minX` order inside a row, and the
    /// thumb zone from the key center (`midX < gridWidth / 2`). Rejects non-finite values, non-positive sizes
    /// and more than `MAX_LAYOUT_KEYS` keys, so every later comparison is between finite numbers.
    pub fn new(frames: &[Rect], grid_width: f64) -> Result<KeyLayout, LayoutError> {
        if frames.len() > MAX_LAYOUT_KEYS {
            return Err(LayoutError::TooManyKeys);
        }
        let finite = |r: &Rect| {
            [r.x, r.y, r.width, r.height, r.mid_x(), r.mid_y(), r.y * 2.0].iter().all(|v| v.is_finite())
        };
        if !grid_width.is_finite() || !frames.iter().all(finite) {
            return Err(LayoutError::NonFinite);
        }
        if !(grid_width > 0.0) || !frames.iter().all(|r| r.width > 0.0 && r.height > 0.0) {
            return Err(LayoutError::NonPositiveSize);
        }
        let top = |r: &Rect| (r.y * 2.0).round() / 2.0;
        let mut row_tops: Vec<f64> = frames.iter().map(top).collect();
        row_tops.sort_by(f64::total_cmp);
        row_tops.dedup();
        let row_of: Vec<usize> =
            frames.iter().map(|r| row_tops.iter().position(|t| *t == top(r)).unwrap_or(0)).collect();
        let mut column_of = vec![0usize; frames.len()];
        let mut counts = Vec::with_capacity(row_tops.len());
        for row in 0..row_tops.len() {
            let mut members: Vec<usize> = (0..frames.len()).filter(|&i| row_of[i] == row).collect();
            members.sort_by(|&a, &b| frames[a].x.total_cmp(&frames[b].x));
            for (col, &i) in members.iter().enumerate() {
                column_of[i] = col;
            }
            counts.push(members.len());
        }
        let signature = counts.iter().map(|c| c.to_string()).collect::<Vec<_>>().join("-");
        let keys = frames
            .iter()
            .enumerate()
            .map(|(i, f)| {
                let zone = if f.mid_x() < grid_width * 0.5 { ThumbZone::Left } else { ThumbZone::Right };
                LayoutKey { slot: KeySlot { row: row_of[i], column: column_of[i], zone }, frame: *f }
            })
            .collect();
        Ok(KeyLayout { signature, grid_width, keys })
    }

    /// Row counts of a signature; `None` unless it has 1..=8 rows of 1..=20 keys written as plain decimals.
    pub fn row_counts(signature: &str) -> Option<Vec<usize>> {
        let parts: Vec<&str> = signature.split('-').collect();
        if parts.is_empty() || parts.len() > MAX_ROWS {
            return None;
        }
        let mut counts = Vec::with_capacity(parts.len());
        for p in parts {
            let n = parse_plain_uint(p)?;
            if !(1..=MAX_KEYS_PER_ROW).contains(&n) {
                return None;
            }
            counts.push(n);
        }
        Some(counts)
    }

    /// Index of the key whose center is within 0.5 pt of `(x, y)`.
    pub fn key_index(&self, center_x: f64, center_y: f64) -> Option<usize> {
        self.keys
            .iter()
            .position(|k| (k.frame.mid_x() - center_x).abs() <= 0.5 && (k.frame.mid_y() - center_y).abs() <= 0.5)
    }
}

/// Swift `Int(p)` + `String(n) == p`: plain decimal, no sign, no leading zeros.
fn parse_plain_uint(p: &str) -> Option<usize> {
    if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let n: usize = p.parse().ok()?;
    (n.to_string() == p).then_some(n)
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Config {
    pub global_prior_strength: f64,
    pub zone_prior_strength: f64,
    pub row_prior_strength: f64,
    pub key_prior_strength: f64,
    pub global_half_life: f64,
    pub zone_half_life: f64,
    pub row_half_life: f64,
    pub key_half_life: f64,
    pub per_key_tier: bool,
    pub max_offset_clamp: f64,
    pub max_accepted_distance: f64,
}

impl Default for Config {
    /// Shipping candidate: three levels, `k = (16, 10, 6)`, half-lives `(20, 20, 40)`.
    fn default() -> Self {
        Config::new(16.0, 10.0, 6.0, 16.0, 20.0, 20.0, 40.0, 150.0, false, 0.40, 1.0)
    }
}

impl Config {
    /// Same validation as the Swift initializer: non-finite or non-positive values fall back to the defaults.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        global_prior_strength: f64,
        zone_prior_strength: f64,
        row_prior_strength: f64,
        key_prior_strength: f64,
        global_half_life: f64,
        zone_half_life: f64,
        row_half_life: f64,
        key_half_life: f64,
        per_key_tier: bool,
        max_offset_clamp: f64,
        max_accepted_distance: f64,
    ) -> Config {
        fn positive(v: f64, fallback: f64) -> f64 {
            if v.is_finite() && v > 0.0 {
                v
            } else {
                fallback
            }
        }
        let d = if max_accepted_distance.is_finite() { max_accepted_distance } else { 1.0 };
        Config {
            global_prior_strength: positive(global_prior_strength, 16.0),
            zone_prior_strength: positive(zone_prior_strength, 10.0),
            row_prior_strength: positive(row_prior_strength, 6.0),
            key_prior_strength: positive(key_prior_strength, 16.0),
            global_half_life: positive(global_half_life, 20.0),
            zone_half_life: positive(zone_half_life, 20.0),
            row_half_life: positive(row_half_life, 40.0),
            key_half_life: positive(key_half_life, 150.0),
            per_key_tier,
            max_offset_clamp: (if max_offset_clamp.is_finite() { max_offset_clamp } else { 0.40 }).max(0.0),
            max_accepted_distance: d.max(0.0).min(MAX_OBSERVATION_DISTANCE),
        }
    }

    /// The c0e6dc0 four-level model, kept only for offline comparison.
    pub fn four_tier_research() -> Config {
        Config::new(6.0, 6.0, 10.0, 16.0, 20.0, 20.0, 40.0, 150.0, true, 0.40, 1.0)
    }

    /// Per-observation decay factor `0.5^(1 / halfLife)`.
    pub fn factor(half_life: f64) -> f64 {
        0.5f64.powf(1.0 / half_life)
    }

    /// Largest weight an eagerly decayed cell can reach: `1 / (1 - 0.5^(1 / halfLife))`.
    pub fn weight_cap(half_life: f64) -> f64 {
        let f = Config::factor(half_life);
        if f < 1.0 {
            1.0 / (1.0 - f)
        } else {
            f64::MAX
        }
    }
}

/// Decayed sufficient statistics of one cell. Fields are declared in sorted-key order so the JSON
/// matches Swift's `JSONEncoder` with `.sortedKeys` key for key.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Cell {
    #[serde(rename = "sumDx")]
    pub sum_dx: f64,
    #[serde(rename = "sumDy")]
    pub sum_dy: f64,
    pub weight: f64,
}

impl Cell {
    pub fn new(weight: f64, sum_dx: f64, sum_dy: f64) -> Cell {
        Cell { sum_dx, sum_dy, weight }
    }

    fn scale(&mut self, f: f64) {
        self.weight *= f;
        self.sum_dx *= f;
        self.sum_dy *= f;
    }

    pub fn is_valid(&self, weight_cap: f64) -> bool {
        if !(self.weight.is_finite() && self.sum_dx.is_finite() && self.sum_dy.is_finite() && self.weight >= 0.0) {
            return false;
        }
        let tol = 1e-9;
        if self.weight > weight_cap * (1.0 + tol) + tol {
            return false;
        }
        let bound = self.weight * MAX_OBSERVATION_DISTANCE * (1.0 + tol) + tol;
        self.sum_dx.hypot(self.sum_dy) <= bound
    }

    /// Write-path privacy summary (Spec 058 SB25, SB29).
    pub fn persistable(&self, weight_cap: f64) -> Option<Cell> {
        if !(self.weight >= MIN_PERSISTED_WEIGHT && self.weight.is_finite()) {
            return None;
        }
        let limit = self.weight.min(weight_cap.floor());
        let w = *PERSISTED_WEIGHT_BUCKETS.iter().rev().find(|&&b| b <= limit)?;
        let step = PERSISTED_MEAN_STEP;
        let (mx, my) = (self.sum_dx / self.weight, self.sum_dy / self.weight);
        let (mut qx, mut qy) = ((mx / step).round() * step, (my / step).round() * step);
        if qx.hypot(qy) > MAX_OBSERVATION_DISTANCE {
            qx = (mx / step).trunc() * step;
            qy = (my / step).trunc() * step;
        }
        Some(Cell::new(w, qx * w, qy * w))
    }
}

/// State of one grid. `keys` (research tier) lives in memory only and is never encoded or decoded.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Table {
    pub global: Cell,
    /// Key `"row,zone"` (zone `l`/`r`).
    pub rows: BTreeMap<String, Cell>,
    /// Key `"l"` / `"r"`.
    pub zones: BTreeMap<String, Cell>,
    #[serde(skip)]
    pub keys: BTreeMap<String, Cell>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    pub tables: BTreeMap<String, Table>,
    pub version: i64,
}

impl Default for Snapshot {
    fn default() -> Self {
        Snapshot { tables: BTreeMap::new(), version: SNAPSHOT_VERSION }
    }
}

fn parse_row_key(s: &str) -> Option<(usize, &str)> {
    let mut p = s.split(',');
    let (a, b) = (p.next()?, p.next()?);
    if p.next().is_some() || !(b == "l" || b == "r") {
        return None;
    }
    Some((parse_plain_uint(a)?, b))
}

fn parse_key_key(s: &str) -> Option<(usize, usize)> {
    let mut p = s.split(',');
    let (a, b) = (p.next()?, p.next()?);
    if p.next().is_some() {
        return None;
    }
    Some((parse_plain_uint(a)?, parse_plain_uint(b)?))
}

impl Snapshot {
    pub fn empty() -> Snapshot {
        Snapshot::default()
    }

    /// The one validation path (Swift `Snapshot.sanitized(config:)`).
    pub fn sanitized(&self, config: &Config) -> Snapshot {
        if self.version != SNAPSHOT_VERSION || self.tables.len() > MAX_TABLES {
            return Snapshot::empty();
        }
        let mut clean = Snapshot::empty();
        for (sig, t) in &self.tables {
            if let Some(t) = Snapshot::valid_table(t, sig, config) {
                clean.tables.insert(sig.clone(), t);
            }
        }
        clean
    }

    fn valid_table(t: &Table, signature: &str, config: &Config) -> Option<Table> {
        let counts = KeyLayout::row_counts(signature)?;
        if !t.global.is_valid(Config::weight_cap(config.global_half_life)) {
            return None;
        }
        let zone_cap = Config::weight_cap(config.zone_half_life);
        if t.zones.len() > 2 || !t.zones.iter().all(|(k, v)| (k == "l" || k == "r") && v.is_valid(zone_cap)) {
            return None;
        }
        let row_cap = Config::weight_cap(config.row_half_life);
        if t.rows.len() > 2 * counts.len()
            || !t.rows.iter().all(|(k, v)| match parse_row_key(k) {
                Some((row, zone)) => row < counts.len() && !zone.is_empty() && v.is_valid(row_cap),
                None => false,
            })
        {
            return None;
        }
        let mut keys = BTreeMap::new();
        if config.per_key_tier {
            let key_cap = Config::weight_cap(config.key_half_life);
            if !t.keys.iter().all(|(k, v)| match parse_key_key(k) {
                Some((row, col)) => row < counts.len() && col < counts[row] && v.is_valid(key_cap),
                None => false,
            }) {
                return None;
            }
            keys = t.keys.clone();
        }
        Some(Table { global: t.global, zones: t.zones.clone(), rows: t.rows.clone(), keys })
    }

    /// What `encoded` writes (Spec 058 SB25, SB29).
    pub fn persistable(&self, config: &Config) -> Snapshot {
        let s = self.sanitized(config);
        let g_cap = Config::weight_cap(config.global_half_life);
        let z_cap = Config::weight_cap(config.zone_half_life);
        let r_cap = Config::weight_cap(config.row_half_life);
        let mut out = Snapshot::empty();
        for (sig, t) in &s.tables {
            let zones: BTreeMap<String, Cell> =
                t.zones.iter().filter_map(|(k, v)| v.persistable(z_cap).map(|c| (k.clone(), c))).collect();
            let rows: BTreeMap<String, Cell> =
                t.rows.iter().filter_map(|(k, v)| v.persistable(r_cap).map(|c| (k.clone(), c))).collect();
            let global = match (zones.get("l"), zones.get("r")) {
                (Some(l), Some(r)) => {
                    let total = l.weight + r.weight;
                    let f = 1.0f64.min(g_cap.floor() / total);
                    Some(Cell::new(total * f, (l.sum_dx + r.sum_dx) * f, (l.sum_dy + r.sum_dy) * f))
                }
                _ => t.global.persistable(g_cap),
            };
            if global.is_none() && zones.is_empty() && rows.is_empty() {
                continue;
            }
            out.tables.insert(
                sig.clone(),
                Table { global: global.unwrap_or_default(), zones, rows, keys: BTreeMap::new() },
            );
        }
        out.sanitized(config)
    }

    /// Numeric-only JSON of `persistable(config)` (sorted keys, like Swift).
    pub fn encoded(&self, config: &Config) -> String {
        // Serializing plain f64 maps and structs cannot fail; non-finite values were dropped by `sanitized`.
        serde_json::to_string(&self.persistable(config)).unwrap_or_else(|_| "{\"tables\":{},\"version\":2}".into())
    }

    /// Decodes and sanitizes; corrupt JSON, other versions or invalid tables give empty / drop that table.
    pub fn decode(data: &str, config: &Config) -> Snapshot {
        match serde_json::from_str::<Snapshot>(data) {
            Ok(s) => s.sanitized(config),
            Err(_) => Snapshot::empty(),
        }
    }

    /// Seeds a fresh snapshot from a shipped two-zone `TouchOffsetCalibrator.Snapshot` (Spec 058 SB5).
    /// The legacy values are sanitized the Swift way first (clamp ±0.25, non-finite → 0, counts ≥ 0).
    #[allow(clippy::too_many_arguments)]
    pub fn migrating(
        left_dx: f64,
        left_dy: f64,
        right_dx: f64,
        right_dy: f64,
        left_count: i64,
        right_count: i64,
        signature: &str,
        config: &Config,
    ) -> Snapshot {
        let clean = |v: f64| if v.is_finite() { v.clamp(-0.25, 0.25) } else { 0.0 };
        let (ldx, ldy, rdx, rdy) = (clean(left_dx), clean(left_dy), clean(right_dx), clean(right_dy));
        let lw = left_count.clamp(0, 10) as f64;
        let rw = right_count.clamp(0, 10) as f64;
        let mut table = Table::default();
        if lw + rw > 0.0 {
            table.global = Cell::new(lw + rw, ldx * lw + rdx * rw, ldy * lw + rdy * rw);
        }
        if lw > 0.0 {
            table.zones.insert("l".into(), Cell::new(lw, ldx * lw, ldy * lw));
        }
        if rw > 0.0 {
            table.zones.insert("r".into(), Cell::new(rw, rdx * rw, rdy * rw));
        }
        let mut s = Snapshot::empty();
        s.tables.insert(signature.to_string(), table);
        s.sanitized(config)
    }
}

/// Raw (unquantized, unsanitized) JSON of a snapshot, sorted keys. For in-memory copies and parity tests
/// only; disk writes must use `Snapshot::encoded` / `Calibrator::persisted_json`.
pub fn raw_json(s: &Snapshot) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "{\"tables\":{},\"version\":2}".into())
}

/// Numeric-only staged tap: raw touch minus confirmed key center, in key-size units.
#[derive(Clone, Debug, PartialEq)]
pub struct Observation {
    pub signature: String,
    pub slot: KeySlot,
    pub rel_dx: f64,
    pub rel_dy: f64,
}

/// One decode result: index into `layout.keys`, that key's offset in points and its normalized squared distance.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DecodeHit {
    pub index: usize,
    pub dx_pt: f64,
    pub dy_pt: f64,
    pub distance_sq: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Calibrator {
    pub config: Config,
    snapshot: Snapshot,
    pending: Option<Observation>,
}

fn shrink(cell: Option<&Cell>, k: f64, prior: (f64, f64)) -> (f64, f64) {
    match cell {
        Some(c) if c.weight > 1e-9 => {
            let w = c.weight;
            let a = w / (w + k);
            (a * (c.sum_dx / w) + (1.0 - a) * prior.0, a * (c.sum_dy / w) + (1.0 - a) * prior.1)
        }
        _ => prior,
    }
}

fn row_key(row: usize, zone: ThumbZone) -> String {
    format!("{},{}", row, zone.key())
}

impl Calibrator {
    pub fn new(snapshot: Snapshot, config: Config) -> Calibrator {
        let snapshot = snapshot.sanitized(&config);
        Calibrator { config, snapshot, pending: None }
    }

    pub fn snapshot(&self) -> &Snapshot {
        &self.snapshot
    }

    pub fn pending_tap(&self) -> Option<&Observation> {
        self.pending.as_ref()
    }

    /// The only supported way to persist this calibrator (Spec 058 SB22, SB25).
    pub fn persisted_json(&self) -> String {
        self.snapshot.encoded(&self.config)
    }

    pub fn global_offset(&self, signature: &str) -> (f64, f64) {
        match self.snapshot.tables.get(signature) {
            Some(t) => shrink(Some(&t.global), self.config.global_prior_strength, (0.0, 0.0)),
            None => (0.0, 0.0),
        }
    }

    pub fn zone_offset(&self, signature: &str, zone: ThumbZone) -> (f64, f64) {
        let g = self.global_offset(signature);
        match self.snapshot.tables.get(signature) {
            Some(t) => shrink(t.zones.get(zone.key()), self.config.zone_prior_strength, g),
            None => g,
        }
    }

    pub fn row_offset(&self, signature: &str, row: usize, zone: ThumbZone) -> (f64, f64) {
        let z = self.zone_offset(signature, zone);
        match self.snapshot.tables.get(signature) {
            Some(t) => shrink(t.rows.get(&row_key(row, zone)), self.config.row_prior_strength, z),
            None => z,
        }
    }

    /// Final clamped offset (key-size units) applied to `slot`.
    pub fn key_offset(&self, signature: &str, slot: KeySlot) -> (f64, f64) {
        let mut k = self.row_offset(signature, slot.row, slot.zone);
        if self.config.per_key_tier {
            if let Some(t) = self.snapshot.tables.get(signature) {
                k = shrink(t.keys.get(&format!("{},{}", slot.row, slot.column)), self.config.key_prior_strength, k);
            }
        }
        let l = self.config.max_offset_clamp;
        (k.0.max(-l).min(l), k.1.max(-l).min(l))
    }

    /// Offset (key units) of every key in `layout`, computed once per distinct row × zone (the key tier, when on,
    /// is per key). Same values as calling `key_offset` per key; ~40x fewer map lookups on a 41-key grid.
    fn layout_offsets(&self, layout: &KeyLayout) -> Vec<(f64, f64)> {
        let mut cache: Vec<((usize, ThumbZone), (f64, f64))> = Vec::with_capacity(16);
        layout
            .keys
            .iter()
            .map(|key| {
                if self.config.per_key_tier {
                    return self.key_offset(&layout.signature, key.slot);
                }
                let id = (key.slot.row, key.slot.zone);
                if let Some((_, o)) = cache.iter().find(|(k, _)| *k == id) {
                    return *o;
                }
                let o = self.key_offset(&layout.signature, key.slot);
                cache.push((id, o));
                o
            })
            .collect()
    }

    /// Every valid key ranked by normalized squared distance from `(x, y)` to its offset-shifted center,
    /// nearest first; ties keep layout order (Swift `decode` keeps the first minimum). Returns at most `limit`.
    /// A non-finite distance (non-finite or huge tap coordinates) never ranks, so such a tap gives `[]`,
    /// exactly when `decode` gives `None`.
    pub fn ranked(&self, x: f64, y: f64, layout: &KeyLayout, limit: usize) -> Vec<DecodeHit> {
        let offsets = self.layout_offsets(layout);
        let mut hits: Vec<DecodeHit> = Vec::with_capacity(layout.keys.len());
        for (i, key) in layout.keys.iter().enumerate() {
            let (w, h) = (key.frame.width, key.frame.height);
            if !(w > 0.0 && h > 0.0) {
                continue;
            }
            let off = offsets[i];
            let nx = (x - (key.frame.mid_x() + off.0 * w)) / w;
            let ny = (y - (key.frame.mid_y() + off.1 * h)) / h;
            let d = nx * nx + ny * ny;
            if !d.is_finite() {
                continue;
            }
            hits.push(DecodeHit { index: i, dx_pt: off.0 * w, dy_pt: off.1 * h, distance_sq: d });
        }
        // Stable sort keeps layout order on ties; every distance is finite, `total_cmp` cannot panic.
        hits.sort_by(|a, b| a.distance_sq.total_cmp(&b.distance_sq));
        hits.truncate(limit);
        hits
    }

    /// Swift `decode(x:y:layout:)`: the key whose offset-shifted center is nearest; `None` when no distance is finite.
    pub fn decode(&self, x: f64, y: f64, layout: &KeyLayout) -> Option<DecodeHit> {
        // Swift keeps the first strict minimum (`d < bestDist`), so a NaN distance never wins.
        let offsets = self.layout_offsets(layout);
        let mut best: Option<DecodeHit> = None;
        let mut best_dist = f64::INFINITY;
        for (i, key) in layout.keys.iter().enumerate() {
            let (w, h) = (key.frame.width, key.frame.height);
            if !(w > 0.0 && h > 0.0) {
                continue;
            }
            let off = offsets[i];
            let nx = (x - (key.frame.mid_x() + off.0 * w)) / w;
            let ny = (y - (key.frame.mid_y() + off.1 * h)) / h;
            let d = nx * nx + ny * ny;
            if d.is_finite() && d < best_dist {
                best_dist = d;
                best = Some(DecodeHit { index: i, dx_pt: off.0 * w, dy_pt: off.1 * h, distance_sq: d });
            }
        }
        best
    }

    /// Raw touch shifted by the decoded key's offset. Secure Input, non-finite input or no hit → unchanged.
    pub fn compensated_point(&self, x: f64, y: f64, layout: &KeyLayout, is_secure_input: bool) -> (f64, f64) {
        if is_secure_input || !x.is_finite() || !y.is_finite() {
            return (x, y);
        }
        match self.decode(x, y, layout) {
            Some(hit) => (x - hit.dx_pt, y - hit.dy_pt),
            None => (x, y),
        }
    }

    /// Builds an observation for a tap confirmed as `layout.keys[key_index]`; `None` for Secure Input,
    /// a bad index, non-finite input or an outlier.
    pub fn observation(
        &self,
        raw_x: f64,
        raw_y: f64,
        key_index: usize,
        layout: &KeyLayout,
        is_secure_input: bool,
    ) -> Option<Observation> {
        if is_secure_input || !raw_x.is_finite() || !raw_y.is_finite() {
            return None;
        }
        let key = layout.keys.get(key_index)?;
        let (w, h) = (key.frame.width, key.frame.height);
        if !(w > 0.0 && h > 0.0) {
            return None;
        }
        let dx = (raw_x - key.frame.mid_x()) / w;
        let dy = (raw_y - key.frame.mid_y()) / h;
        if (dx * dx + dy * dy).sqrt() > self.config.max_accepted_distance {
            return None;
        }
        Some(Observation { signature: layout.signature.clone(), slot: key.slot, rel_dx: dx, rel_dy: dy })
    }

    /// Adds one confirmed observation to every tier of its grid. Returns `true` iff the state changed.
    pub fn observe(&mut self, obs: &Observation, is_secure_input: bool) -> bool {
        if is_secure_input
            || !obs.rel_dx.is_finite()
            || !obs.rel_dy.is_finite()
            || (obs.rel_dx * obs.rel_dx + obs.rel_dy * obs.rel_dy).sqrt() > self.config.max_accepted_distance
        {
            return false;
        }
        let Some(counts) = KeyLayout::row_counts(&obs.signature) else { return false };
        if obs.slot.row >= counts.len() || obs.slot.column >= counts[obs.slot.row] {
            return false;
        }
        if !self.snapshot.tables.contains_key(&obs.signature) && self.snapshot.tables.len() >= MAX_TABLES {
            return false;
        }
        let c = self.config;
        let table = self.snapshot.tables.entry(obs.signature.clone()).or_default();
        table.global.scale(Config::factor(c.global_half_life));
        let fz = Config::factor(c.zone_half_life);
        table.zones.values_mut().for_each(|v| v.scale(fz));
        let fr = Config::factor(c.row_half_life);
        table.rows.values_mut().for_each(|v| v.scale(fr));
        if c.per_key_tier {
            let fk = Config::factor(c.key_half_life);
            table.keys.values_mut().for_each(|v| v.scale(fk));
        } else {
            table.keys.clear();
        }
        let add = |cell: &mut Cell| {
            cell.weight += 1.0;
            cell.sum_dx += obs.rel_dx;
            cell.sum_dy += obs.rel_dy;
        };
        add(&mut table.global);
        add(table.zones.entry(obs.slot.zone.key().to_string()).or_default());
        add(table.rows.entry(row_key(obs.slot.row, obs.slot.zone)).or_default());
        if c.per_key_tier {
            add(table.keys.entry(format!("{},{}", obs.slot.row, obs.slot.column)).or_default());
        }
        true
    }

    /// Stages `obs` and confirms the previous staged tap. Returns `true` iff that confirmation changed state.
    pub fn record_tap(&mut self, obs: Option<Observation>, is_secure_input: bool) -> bool {
        if is_secure_input {
            self.pending = None;
            return false;
        }
        let updated = match self.pending.take() {
            Some(prior) => self.observe(&prior, false),
            None => false,
        };
        self.pending = obs;
        updated
    }

    /// Backspace: drop the staged tap.
    pub fn cancel_pending_tap(&mut self) {
        self.pending = None;
    }

    pub fn confirm_pending_tap(&mut self, is_secure_input: bool) -> bool {
        match self.pending.take() {
            Some(tap) if !is_secure_input => self.observe(&tap, false),
            _ => false,
        }
    }

    pub fn reset(&mut self) {
        self.snapshot = Snapshot::empty();
        self.pending = None;
    }

    /// Spec 058 SB30: adds every sanitized table of `seed` whose grid has no table yet, up to `MAX_TABLES`.
    pub fn add_missing_tables(&mut self, seed: &Snapshot) -> bool {
        let mut added = false;
        for (sig, table) in seed.sanitized(&self.config).tables {
            if self.snapshot.tables.contains_key(&sig) || self.snapshot.tables.len() >= MAX_TABLES {
                continue;
            }
            if !(table.global.weight > 0.0 || !table.zones.is_empty() || !table.rows.is_empty()) {
                continue;
            }
            self.snapshot.tables.insert(sig, table);
            added = true;
        }
        added
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 41-key Zhuyin-like grid: rows of 11-10-10-10 keys, 38 pt wide, 45 pt tall, 420 pt grid.
    pub(crate) fn zhuyin_frames() -> Vec<Rect> {
        let mut v = Vec::new();
        for (row, n) in [11usize, 10, 10, 10].iter().enumerate() {
            let inset = if row == 0 { 0.0 } else { 19.0 };
            for c in 0..*n {
                v.push(Rect { x: inset + c as f64 * 38.0, y: row as f64 * 45.0, width: 38.0, height: 45.0 });
            }
        }
        v
    }

    #[test]
    fn layout_signature_rows_columns_and_zones() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        assert_eq!(l.signature, "11-10-10-10");
        assert_eq!(l.keys[0].slot, KeySlot { row: 0, column: 0, zone: ThumbZone::Left });
        assert_eq!(l.keys[10].slot, KeySlot { row: 0, column: 10, zone: ThumbZone::Right });
        assert_eq!(l.keys[11].slot.row, 1);
        assert_eq!(l.key_index(19.0, 22.5), Some(0));
    }

    #[test]
    fn row_counts_rejects_non_plain_decimals() {
        assert_eq!(KeyLayout::row_counts("11-10"), Some(vec![11, 10]));
        for bad in ["", "01-10", "+1", "1--2", "21", "0", "1-2-3-4-5-6-7-8-9", "a"] {
            assert_eq!(KeyLayout::row_counts(bad), None, "{bad}");
        }
    }

    #[test]
    fn cold_start_is_identity_and_secure_input_never_updates() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        let mut c = Calibrator::new(Snapshot::empty(), Config::default());
        assert_eq!(c.compensated_point(100.0, 60.0, &l, false), (100.0, 60.0));
        let obs = c.observation(25.0, 30.0, 0, &l, false).unwrap();
        assert!(!c.observe(&obs, true));
        assert!(c.observation(25.0, 30.0, 0, &l, true).is_none());
        assert!(c.snapshot().tables.is_empty());
    }

    #[test]
    fn shrinkage_follows_the_three_tier_formula() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        let mut c = Calibrator::new(Snapshot::empty(), Config::default());
        // One observation on key 0 (row 0, left) with rel (0.2, 0.1).
        let obs = c.observation(19.0 + 0.2 * 38.0, 22.5 + 0.1 * 45.0, 0, &l, false).unwrap();
        assert!(c.observe(&obs, false));
        let g = (1.0 / 17.0 * 0.2, 1.0 / 17.0 * 0.1);
        let z = (1.0 / 11.0 * 0.2 + 10.0 / 11.0 * g.0, 1.0 / 11.0 * 0.1 + 10.0 / 11.0 * g.1);
        let r = (1.0 / 7.0 * 0.2 + 6.0 / 7.0 * z.0, 1.0 / 7.0 * 0.1 + 6.0 / 7.0 * z.1);
        let k = c.key_offset("11-10-10-10", l.keys[0].slot);
        assert!((k.0 - r.0).abs() < 1e-12 && (k.1 - r.1).abs() < 1e-12);
    }

    #[test]
    fn outliers_backspace_and_reset() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        let mut c = Calibrator::new(Snapshot::empty(), Config::default());
        assert!(c.observation(19.0 + 40.0, 22.5, 0, &l, false).is_none(), "1.05 key away is an outlier");
        let o = c.observation(20.0, 23.0, 0, &l, false);
        assert!(!c.record_tap(o, false));
        c.cancel_pending_tap();
        assert!(!c.confirm_pending_tap(false));
        let o = c.observation(20.0, 23.0, 0, &l, false);
        c.record_tap(o.clone(), false);
        assert!(c.record_tap(o, false));
        assert!(c.confirm_pending_tap(false));
        assert_eq!(c.snapshot().tables["11-10-10-10"].global.weight, 1.0 + 0.5f64.powf(1.0 / 20.0));
        c.reset();
        assert!(c.snapshot().tables.is_empty() && c.pending_tap().is_none());
    }

    #[test]
    fn persisted_json_drops_sparse_cells_and_quantizes() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        let mut c = Calibrator::new(Snapshot::empty(), Config::default());
        for _ in 0..3 {
            let o = c.observation(21.0, 24.0, 0, &l, false).unwrap();
            c.observe(&o, false);
        }
        assert_eq!(c.persisted_json(), "{\"tables\":{},\"version\":2}");
        for _ in 0..30 {
            let o = c.observation(21.0, 24.0, 0, &l, false).unwrap();
            c.observe(&o, false);
        }
        let s = Snapshot::decode(&c.persisted_json(), &c.config);
        let t = &s.tables["11-10-10-10"];
        assert_eq!(t.zones["l"].weight, 20.0);
        assert_eq!(t.rows["0,l"].weight, 20.0);
        let mean = t.rows["0,l"].sum_dx / 20.0;
        assert_eq!((mean / PERSISTED_MEAN_STEP).fract(), 0.0);
        // A second pass is bit-identical.
        assert_eq!(Calibrator::new(s.clone(), c.config).persisted_json(), c.persisted_json());
    }

    #[test]
    fn decode_rejects_invalid_tables_and_versions() {
        let cfg = Config::default();
        assert!(Snapshot::decode("{\"tables\":{},\"version\":1}", &cfg).tables.is_empty());
        assert!(Snapshot::decode("not json", &cfg).tables.is_empty());
        // Missing `rows` fails the whole decode, like Swift's synthesized Codable.
        let missing = r#"{"tables":{"11":{"global":{"sumDx":0,"sumDy":0,"weight":1},"zones":{}}},"version":2}"#;
        assert!(Snapshot::decode(missing, &cfg).tables.is_empty());
        let bad_sum = r#"{"tables":{"11":{"global":{"sumDx":9,"sumDy":0,"weight":1},"zones":{},"rows":{}}},"version":2}"#;
        assert!(Snapshot::decode(bad_sum, &cfg).tables.is_empty());
        let good = r#"{"tables":{"11":{"global":{"sumDx":0.5,"sumDy":0,"weight":1},"zones":{},"rows":{"0,l":{"sumDx":0.5,"sumDy":0,"weight":1}}}},"version":2}"#;
        assert_eq!(Snapshot::decode(good, &cfg).tables.len(), 1);
        let bad_row = good.replace("0,l", "1,l");
        assert!(Snapshot::decode(&bad_row, &cfg).tables.is_empty());
    }

    #[test]
    fn ranked_top_three_starts_with_decode() {
        let l = KeyLayout::new(&zhuyin_frames(), 420.0).unwrap();
        let c = Calibrator::new(Snapshot::empty(), Config::default());
        let top = c.ranked(40.0, 30.0, &l, 3);
        assert_eq!(top.len(), 3);
        assert_eq!(top[0].index, c.decode(40.0, 30.0, &l).unwrap().index);
        assert!(top[0].distance_sq <= top[1].distance_sq && top[1].distance_sq <= top[2].distance_sq);
    }

    #[test]
    fn migrating_seeds_zones_with_at_most_ten_weights() {
        let s = Snapshot::migrating(0.1, 0.2, -0.1, 0.9, 40, 3, "11-10-10-10", &Config::default());
        let t = &s.tables["11-10-10-10"];
        assert_eq!(t.zones["l"].weight, 10.0);
        assert_eq!(t.zones["r"], Cell::new(3.0, -0.30000000000000004, 0.75));
        assert_eq!(t.global.weight, 13.0);
        assert!(t.rows.is_empty());
    }

    // Regression tests from the Gate-2 audit (Spec 062 UF16).

    #[test]
    fn uf16_nan_rows_that_aborted_the_keyboard_are_rejected_without_panicking() {
        let ys = [9.0, f64::NAN, f64::NAN, 7.0, 18.0, f64::NAN, 23.0, 14.0, 12.0, 13.0, 6.0, f64::NAN, f64::NAN, 25.0, 31.0, 14.0, 27.0, f64::NAN, 13.0, 7.0, 8.0];
        let frames: Vec<Rect> = ys.iter().map(|&y| Rect { x: 0.0, y, width: 1.0, height: 1.0 }).collect();
        assert_eq!(KeyLayout::new(&frames, 1.0), Err(LayoutError::NonFinite));
    }

    #[test]
    fn uf16_layout_rejects_non_finite_non_positive_and_oversized_grids() {
        let ok = Rect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 };
        for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            for r in [Rect { x: bad, ..ok }, Rect { y: bad, ..ok }, Rect { width: bad, ..ok }, Rect { height: bad, ..ok }] {
                assert_eq!(KeyLayout::new(&[r], 1.0), Err(LayoutError::NonFinite));
            }
            assert_eq!(KeyLayout::new(&[ok], bad), Err(LayoutError::NonFinite));
        }
        // A finite origin whose center overflows is non-finite too.
        assert_eq!(KeyLayout::new(&[Rect { x: f64::MAX, width: f64::MAX, ..ok }], 1.0), Err(LayoutError::NonFinite));
        for r in [Rect { width: 0.0, ..ok }, Rect { height: -1.0, ..ok }] {
            assert_eq!(KeyLayout::new(&[r], 1.0), Err(LayoutError::NonPositiveSize));
        }
        assert_eq!(KeyLayout::new(&[ok], 0.0), Err(LayoutError::NonPositiveSize));
        let many: Vec<Rect> = (0..=MAX_LAYOUT_KEYS).map(|i| Rect { y: i as f64, ..ok }).collect();
        assert_eq!(KeyLayout::new(&many, 1.0), Err(LayoutError::TooManyKeys));
        assert!(KeyLayout::new(&many[..MAX_LAYOUT_KEYS], 1.0).is_ok());
    }

    #[test]
    fn uf16_non_finite_or_huge_taps_decode_to_nothing_in_decode_and_ranked() {
        let l = KeyLayout::new(&[Rect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 }], 1.0).unwrap();
        let c = Calibrator::new(Snapshot::empty(), Config::default());
        for x in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, 1e300] {
            assert_eq!(c.decode(x, 0.0, &l), None, "{x}");
            assert_eq!(c.ranked(x, 0.0, &l, 3), vec![], "{x}");
            assert_eq!(c.decode(0.0, x, &l), None, "{x}");
            assert_eq!(c.ranked(0.0, x, &l, 3), vec![], "{x}");
            let p = c.compensated_point(x, 0.0, &l, false);
            assert!(p.0.is_nan() && x.is_nan() || p.0 == x);
        }
        assert_eq!(c.ranked(0.5, 0.5, &l, 3).len(), 1);
    }
}
