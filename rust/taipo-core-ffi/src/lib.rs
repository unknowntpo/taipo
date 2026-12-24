//! Taipo core UniFFI bindings (Item #232 Phase 1, Spec 062).
//!
//! Wraps two pure taipo-core leaf modules for Apple platforms:
//! - `TaipoUserDict`: Apple personal memory, `user.json` schema version 2 (`taipo_core::personal_memory`).
//! - `TaipoSpatialCalibrator` + `TaipoKeyLayout`: HSB touch calibration (`taipo_core::hsb`).
//!
//! Every fallible call returns `Result<_, TaipoCoreError>`; nothing here panics on bad input. The release
//! profile uses `panic = "abort"`, so a bug would abort instead of unwinding across the FFI boundary.
//! Errors never carry keys, text or JSON content (Spec 048 SL11, SL17).

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(test)]
use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, Mutex, MutexGuard};

use taipo_core::composition as comp;
use taipo_core::hsb;
use taipo_core::personal_memory as pm;

uniffi::setup_scaffolding!();

#[uniffi::export]
pub fn taipo_core_ffi_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum TaipoCoreError {
    #[error("io error: {kind}")]
    Io { kind: String },
    #[error("corrupt user dictionary json")]
    Corrupt,
    #[error("unsupported user dictionary version {version}")]
    UnsupportedVersion { version: i64 },
    #[error("invalid argument: {reason}")]
    InvalidArgument { reason: String },
    #[error("user dictionary file too large")]
    TooLarge,
    #[error("timestamp is not finite")]
    InvalidTimestamp,
    #[error("user dictionary write blocked: the file on disk is unreadable or newer; reload first")]
    WriteBlocked,
}

impl From<pm::MemoryError> for TaipoCoreError {
    fn from(e: pm::MemoryError) -> Self {
        match e {
            pm::MemoryError::Io { kind } => TaipoCoreError::Io { kind },
            pm::MemoryError::Corrupt => TaipoCoreError::Corrupt,
            pm::MemoryError::UnsupportedVersion { version } => TaipoCoreError::UnsupportedVersion { version },
            pm::MemoryError::TooLarge => TaipoCoreError::TooLarge,
            pm::MemoryError::InvalidTimestamp => TaipoCoreError::InvalidTimestamp,
            pm::MemoryError::WriteBlocked => TaipoCoreError::WriteBlocked,
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    // With panic = "abort" a mutex can never be poisoned; recover anyway instead of panicking.
    m.lock().unwrap_or_else(|e| e.into_inner())
}

// MARK: - Personal memory

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MemoryLanguage {
    Zh,
    En,
}

impl From<pm::Language> for MemoryLanguage {
    fn from(l: pm::Language) -> Self {
        match l {
            pm::Language::Zh => MemoryLanguage::Zh,
            pm::Language::En => MemoryLanguage::En,
        }
    }
}

impl From<MemoryLanguage> for pm::Language {
    fn from(l: MemoryLanguage) -> Self {
        match l {
            MemoryLanguage::Zh => pm::Language::Zh,
            MemoryLanguage::En => pm::Language::En,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MemoryOrigin {
    Auto,
    Manual,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MemoryEntry {
    pub id: String,
    pub keys: String,
    pub context_prefix: String,
    pub text: String,
    pub language: MemoryLanguage,
    pub origin: MemoryOrigin,
    pub count: i64,
    pub created_at: f64,
    pub last_used_at: f64,
    pub distinct_days: i64,
    pub last_used_day: i64,
}

impl From<pm::PersonalEntry> for MemoryEntry {
    fn from(e: pm::PersonalEntry) -> Self {
        MemoryEntry {
            id: e.id,
            keys: e.keys,
            context_prefix: e.context_prefix,
            text: e.text,
            language: e.language.into(),
            origin: e.origin.into(),
            count: e.count,
            created_at: e.created_at,
            last_used_at: e.last_used_at,
            distinct_days: e.distinct_days,
            last_used_day: e.last_used_day,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MemoryTombstone {
    pub id: String,
    pub keys: String,
    pub text: String,
    pub created_at: f64,
}

/// A word the bundled lexicon lacks (`UserDictionary.Word`), stored next to its entry.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MemoryWord {
    pub text: String,
    pub language: MemoryLanguage,
    pub keys: String,
    pub origin: MemoryOrigin,
    pub last_used_at: Option<f64>,
}

impl From<MemoryWord> for pm::NewWord {
    fn from(w: MemoryWord) -> Self {
        pm::NewWord { text: w.text, language: w.language.into(), keys: w.keys }
    }
}

impl From<pm::Origin> for MemoryOrigin {
    fn from(o: pm::Origin) -> Self {
        match o {
            pm::Origin::Auto => MemoryOrigin::Auto,
            pm::Origin::Manual => MemoryOrigin::Manual,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum RecordOutcome {
    Recorded { id: String },
    BlockedByTombstone,
}

/// Apple personal memory over one `user.json` (schema version 2). Thread-safe: every call takes a mutex.
#[derive(uniffi::Object)]
pub struct TaipoUserDict {
    inner: Arc<Mutex<pm::PersonalMemory>>,
}

#[uniffi::export]
impl TaipoUserDict {
    /// Loads `path`; a missing file is an empty dictionary. Corrupt JSON or an unknown version fails and
    /// leaves the file untouched.
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Arc<Self>, TaipoCoreError> {
        if path.is_empty() {
            return Err(TaipoCoreError::InvalidArgument { reason: "empty path".into() });
        }
        Ok(Arc::new(TaipoUserDict { inner: Arc::new(Mutex::new(pm::PersonalMemory::open(PathBuf::from(path))?)) }))
    }

    /// `open` with a fixed clock (seconds since 1970) set before loading, so a v1 migration is stamped with it.
    #[uniffi::constructor]
    pub fn open_with_clock(path: String, now: f64) -> Result<Arc<Self>, TaipoCoreError> {
        if path.is_empty() {
            return Err(TaipoCoreError::InvalidArgument { reason: "empty path".into() });
        }
        Ok(Arc::new(TaipoUserDict {
            inner: Arc::new(Mutex::new(pm::PersonalMemory::open_with_now(PathBuf::from(path), Some(now))?)),
        }))
    }

    /// Fixed clock in seconds since 1970 (`None` = system clock). For deterministic tests. NaN or infinity
    /// fails with `InvalidTimestamp` and leaves the clock unchanged.
    pub fn set_now(&self, now: Option<f64>) -> Result<(), TaipoCoreError> {
        Ok(lock(&self.inner).set_now(now)?)
    }

    /// Re-reads the file. On failure the handle keeps its state for reading, and every write fails with
    /// `WriteBlocked` until a later `reload` succeeds.
    pub fn reload(&self) -> Result<(), TaipoCoreError> {
        Ok(lock(&self.inner).reload()?)
    }

    pub fn is_write_blocked(&self) -> bool {
        lock(&self.inner).is_write_blocked()
    }

    /// Swift `UserDictionary.bestMatch(keys:precedingText:)`.
    pub fn best_match(&self, keys: String, preceding_text: String) -> Option<MemoryEntry> {
        lock(&self.inner).best_match(&keys, &preceding_text).map(Into::into)
    }

    /// Text of `best_match` only (the per-keystroke call: one string crosses the boundary).
    pub fn lookup_text(&self, keys: String, preceding_text: String) -> Option<String> {
        lock(&self.inner).best_match(&keys, &preceding_text).map(|e| e.text)
    }

    /// Every active entry for `keys`, best first.
    pub fn ranked_entries(&self, keys: String) -> Vec<MemoryEntry> {
        lock(&self.inner).ranked_entries(&keys).into_iter().map(Into::into).collect()
    }

    /// `new_word` is stored in `words`; its origin and time come from this call, not from the argument.
    #[uniffi::method(default(new_word = None))]
    pub fn record(
        &self,
        keys: String,
        text: String,
        preceding_text: String,
        persist: bool,
        new_word: Option<MemoryWord>,
    ) -> Result<RecordOutcome, TaipoCoreError> {
        let word = new_word.map(Into::into);
        Ok(match lock(&self.inner).record_with_word(&keys, &text, &preceding_text, None, word, persist)? {
            pm::RecordResult::Recorded { id } => RecordOutcome::Recorded { id },
            pm::RecordResult::BlockedByTombstone => RecordOutcome::BlockedByTombstone,
        })
    }

    #[uniffi::method(default(new_word = None))]
    pub fn add_manual_entry(
        &self,
        keys: String,
        context_prefix: String,
        text: String,
        language: MemoryLanguage,
        persist: bool,
        new_word: Option<MemoryWord>,
    ) -> Result<MemoryEntry, TaipoCoreError> {
        let word = new_word.map(Into::into);
        Ok(lock(&self.inner).add_manual_entry_with_word(&keys, &context_prefix, &text, language.into(), word, persist)?.into())
    }

    /// `tombstone_id` must be a UUID string (`None` = a new one).
    #[uniffi::method(default(tombstone_id = None))]
    pub fn forget(
        &self,
        entry_id: String,
        add_tombstone: bool,
        tombstone_id: Option<String>,
    ) -> Result<bool, TaipoCoreError> {
        if tombstone_id.as_deref().is_some_and(|t| !pm::is_valid_uuid(t)) {
            return Err(TaipoCoreError::InvalidArgument { reason: "tombstone id is not a UUID".into() });
        }
        Ok(lock(&self.inner).forget(&entry_id, add_tombstone, tombstone_id)?)
    }

    pub fn remove_tombstone(&self, tombstone_id: String) -> Result<bool, TaipoCoreError> {
        Ok(lock(&self.inner).remove_tombstone(&tombstone_id)?)
    }

    pub fn clear_auto_entries(&self) -> Result<(), TaipoCoreError> {
        Ok(lock(&self.inner).clear_auto_entries()?)
    }

    pub fn reset_all(&self) -> Result<(), TaipoCoreError> {
        Ok(lock(&self.inner).reset_all()?)
    }

    /// Merges changes another handle wrote since this one last loaded or saved, then writes atomically.
    pub fn save(&self) -> Result<(), TaipoCoreError> {
        Ok(lock(&self.inner).save()?)
    }

    pub fn entry_count(&self) -> u64 {
        lock(&self.inner).entry_count() as u64
    }

    pub fn auto_entry_count(&self) -> u64 {
        lock(&self.inner).auto_entry_count() as u64
    }

    pub fn list_entries(&self) -> Vec<MemoryEntry> {
        lock(&self.inner).list_entries().into_iter().map(Into::into).collect()
    }

    pub fn list_tombstones(&self) -> Vec<MemoryTombstone> {
        lock(&self.inner)
            .list_tombstones()
            .into_iter()
            .map(|t| MemoryTombstone { id: t.id, keys: t.keys, text: t.text, created_at: t.created_at })
            .collect()
    }

    pub fn list_words(&self) -> Vec<MemoryWord> {
        lock(&self.inner)
            .words()
            .iter()
            .map(|w| MemoryWord {
                text: w.text.clone(),
                language: w.language.into(),
                keys: w.keys.clone(),
                origin: w.origin.unwrap_or(pm::Origin::Auto).into(),
                last_used_at: w.last_used_at,
            })
            .collect()
    }

    /// The JSON `save` writes.
    pub fn export_json(&self) -> Result<String, TaipoCoreError> {
        Ok(lock(&self.inner).export_json()?)
    }
}

// MARK: - HSB touch calibration

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct KeyRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HsbZone {
    Left,
    Right,
}

impl From<hsb::ThumbZone> for HsbZone {
    fn from(z: hsb::ThumbZone) -> Self {
        match z {
            hsb::ThumbZone::Left => HsbZone::Left,
            hsb::ThumbZone::Right => HsbZone::Right,
        }
    }
}

impl From<HsbZone> for hsb::ThumbZone {
    fn from(z: HsbZone) -> Self {
        match z {
            HsbZone::Left => hsb::ThumbZone::Left,
            HsbZone::Right => hsb::ThumbZone::Right,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct HsbSlot {
    pub row: u32,
    pub column: u32,
    pub zone: HsbZone,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct HsbOffset {
    pub dx: f64,
    pub dy: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct HsbPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct HsbHit {
    /// Index into the frames the layout was built from.
    pub index: u32,
    pub dx_pt: f64,
    pub dy_pt: f64,
    /// Normalized squared distance to the key's offset-shifted center (key-size units).
    pub distance_sq: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HsbObservation {
    pub signature: String,
    pub slot: HsbSlot,
    pub rel_dx: f64,
    pub rel_dy: f64,
}

/// Swift `HierarchicalSpatialCalibrator.Config` fields; `hsb_default_config()` gives the shipping values.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct HsbConfig {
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

impl From<HsbConfig> for hsb::Config {
    fn from(c: HsbConfig) -> Self {
        hsb::Config::new(
            c.global_prior_strength,
            c.zone_prior_strength,
            c.row_prior_strength,
            c.key_prior_strength,
            c.global_half_life,
            c.zone_half_life,
            c.row_half_life,
            c.key_half_life,
            c.per_key_tier,
            c.max_offset_clamp,
            c.max_accepted_distance,
        )
    }
}

impl From<hsb::Config> for HsbConfig {
    fn from(c: hsb::Config) -> Self {
        HsbConfig {
            global_prior_strength: c.global_prior_strength,
            zone_prior_strength: c.zone_prior_strength,
            row_prior_strength: c.row_prior_strength,
            key_prior_strength: c.key_prior_strength,
            global_half_life: c.global_half_life,
            zone_half_life: c.zone_half_life,
            row_half_life: c.row_half_life,
            key_half_life: c.key_half_life,
            per_key_tier: c.per_key_tier,
            max_offset_clamp: c.max_offset_clamp,
            max_accepted_distance: c.max_accepted_distance,
        }
    }
}

#[uniffi::export]
pub fn hsb_default_config() -> HsbConfig {
    hsb::Config::default().into()
}

#[uniffi::export]
pub fn hsb_four_tier_research_config() -> HsbConfig {
    hsb::Config::four_tier_research().into()
}

/// Swift `Snapshot.migrating(_:layout:config:)` from the shipped two-zone calibrator values; returns the
/// sanitized snapshot as raw (unquantized) JSON for `TaipoSpatialCalibrator::add_missing_tables`.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn hsb_migrate_two_zone(
    left_dx: f64,
    left_dy: f64,
    right_dx: f64,
    right_dy: f64,
    left_count: i64,
    right_count: i64,
    signature: String,
    config: HsbConfig,
) -> String {
    let s = hsb::Snapshot::migrating(left_dx, left_dy, right_dx, right_dy, left_count, right_count, &signature, &config.into());
    hsb::raw_json(&s)
}

/// Numeric-only key grid (Swift `HSBKeyLayout`). Immutable; share one per keyboard geometry.
#[derive(uniffi::Object)]
pub struct TaipoKeyLayout {
    inner: hsb::KeyLayout,
}

#[uniffi::export]
impl TaipoKeyLayout {
    /// Fails with `InvalidArgument` for a NaN / infinite value, a non-positive size or grid width, or more
    /// than 256 keys.
    #[uniffi::constructor]
    pub fn new(frames: Vec<KeyRect>, grid_width: f64) -> Result<Arc<Self>, TaipoCoreError> {
        if frames.len() > hsb::MAX_LAYOUT_KEYS {
            return Err(TaipoCoreError::InvalidArgument { reason: hsb::LayoutError::TooManyKeys.to_string() });
        }
        let rects: Vec<hsb::Rect> =
            frames.iter().map(|f| hsb::Rect { x: f.x, y: f.y, width: f.width, height: f.height }).collect();
        let inner = hsb::KeyLayout::new(&rects, grid_width)
            .map_err(|e| TaipoCoreError::InvalidArgument { reason: e.to_string() })?;
        Ok(Arc::new(TaipoKeyLayout { inner }))
    }

    pub fn signature(&self) -> String {
        self.inner.signature.clone()
    }

    pub fn key_count(&self) -> u32 {
        self.inner.keys.len() as u32
    }

    pub fn slot(&self, index: u32) -> Option<HsbSlot> {
        self.inner.keys.get(index as usize).map(|k| HsbSlot {
            row: k.slot.row as u32,
            column: k.slot.column as u32,
            zone: k.slot.zone.into(),
        })
    }

    pub fn key_index(&self, center_x: f64, center_y: f64) -> Option<u32> {
        self.inner.key_index(center_x, center_y).map(|i| i as u32)
    }
}

fn to_obs(o: &HsbObservation) -> hsb::Observation {
    hsb::Observation {
        signature: o.signature.clone(),
        slot: hsb::KeySlot { row: o.slot.row as usize, column: o.slot.column as usize, zone: o.slot.zone.into() },
        rel_dx: o.rel_dx,
        rel_dy: o.rel_dy,
    }
}

fn from_obs(o: hsb::Observation) -> HsbObservation {
    HsbObservation {
        signature: o.signature,
        slot: HsbSlot { row: o.slot.row as u32, column: o.slot.column as u32, zone: o.slot.zone.into() },
        rel_dx: o.rel_dx,
        rel_dy: o.rel_dy,
    }
}

fn to_hit(h: hsb::DecodeHit) -> HsbHit {
    HsbHit { index: h.index as u32, dx_pt: h.dx_pt, dy_pt: h.dy_pt, distance_sq: h.distance_sq }
}

/// HSB touch calibrator (Swift `HierarchicalSpatialCalibrator`). Thread-safe: every call takes a mutex.
#[derive(uniffi::Object)]
pub struct TaipoSpatialCalibrator {
    inner: Mutex<hsb::Calibrator>,
}

#[uniffi::export]
impl TaipoSpatialCalibrator {
    /// `snapshot_json`: the persisted JSON (`persisted_json`) or `None`. Invalid JSON starts empty, like Swift.
    #[uniffi::constructor]
    pub fn new(config: HsbConfig, snapshot_json: Option<String>) -> Arc<Self> {
        let cfg: hsb::Config = config.into();
        let snap = snapshot_json.map(|s| hsb::Snapshot::decode(&s, &cfg)).unwrap_or_default();
        Arc::new(TaipoSpatialCalibrator { inner: Mutex::new(hsb::Calibrator::new(snap, cfg)) })
    }

    pub fn seed_two_zone(
        &self,
        layout: Arc<TaipoKeyLayout>,
        left: HsbOffset,
        right: HsbOffset,
        left_count: i64,
        right_count: i64,
    ) -> bool {
        let mut c = lock(&self.inner);
        let signature = &layout.inner.signature;
        if c.snapshot().tables.contains_key(signature) {
            return false;
        }
        let seed = hsb::Snapshot::migrating(left.dx, left.dy, right.dx, right.dy, left_count, right_count, signature, &c.config);
        c.add_missing_tables(&seed)
    }

    pub fn config(&self) -> HsbConfig {
        lock(&self.inner).config.into()
    }

    pub fn global_offset(&self, signature: String) -> HsbOffset {
        let (dx, dy) = lock(&self.inner).global_offset(&signature);
        HsbOffset { dx, dy }
    }

    pub fn zone_offset(&self, signature: String, zone: HsbZone) -> HsbOffset {
        let (dx, dy) = lock(&self.inner).zone_offset(&signature, zone.into());
        HsbOffset { dx, dy }
    }

    pub fn row_offset(&self, signature: String, row: u32, zone: HsbZone) -> HsbOffset {
        let (dx, dy) = lock(&self.inner).row_offset(&signature, row as usize, zone.into());
        HsbOffset { dx, dy }
    }

    /// Final clamped offset of `layout`'s key `index`; `None` for a bad index.
    pub fn key_offset(&self, layout: Arc<TaipoKeyLayout>, index: u32) -> Option<HsbOffset> {
        let key = layout.inner.keys.get(index as usize)?;
        let (dx, dy) = lock(&self.inner).key_offset(&layout.inner.signature, key.slot);
        Some(HsbOffset { dx, dy })
    }

    /// Nearest offset-shifted key (Swift `decode`).
    pub fn decode(&self, x: f64, y: f64, layout: Arc<TaipoKeyLayout>) -> Option<HsbHit> {
        lock(&self.inner).decode(x, y, &layout.inner).map(to_hit)
    }

    /// The `limit` nearest offset-shifted keys, nearest first (soft-key neighbors; first == `decode`). Empty
    /// for a NaN, infinite or huge tap, exactly when `decode` is `None`.
    pub fn top_candidates(&self, x: f64, y: f64, layout: Arc<TaipoKeyLayout>, limit: u32) -> Vec<HsbHit> {
        lock(&self.inner).ranked(x, y, &layout.inner, limit as usize).into_iter().map(to_hit).collect()
    }

    pub fn compensated_point(&self, x: f64, y: f64, layout: Arc<TaipoKeyLayout>, is_secure_input: bool) -> HsbPoint {
        let (x, y) = lock(&self.inner).compensated_point(x, y, &layout.inner, is_secure_input);
        HsbPoint { x, y }
    }

    pub fn observation(
        &self,
        raw_x: f64,
        raw_y: f64,
        key_index: u32,
        layout: Arc<TaipoKeyLayout>,
        is_secure_input: bool,
    ) -> Option<HsbObservation> {
        lock(&self.inner).observation(raw_x, raw_y, key_index as usize, &layout.inner, is_secure_input).map(from_obs)
    }

    pub fn observe(&self, observation: HsbObservation, is_secure_input: bool) -> bool {
        lock(&self.inner).observe(&to_obs(&observation), is_secure_input)
    }

    /// `observation` + `observe` in one call (one boundary crossing per confirmed tap).
    pub fn observe_tap(&self, raw_x: f64, raw_y: f64, key_index: u32, layout: Arc<TaipoKeyLayout>, is_secure_input: bool) -> bool {
        let mut c = lock(&self.inner);
        match c.observation(raw_x, raw_y, key_index as usize, &layout.inner, is_secure_input) {
            Some(o) => c.observe(&o, is_secure_input),
            None => false,
        }
    }

    pub fn record_tap(&self, observation: Option<HsbObservation>, is_secure_input: bool) -> bool {
        lock(&self.inner).record_tap(observation.as_ref().map(to_obs), is_secure_input)
    }

    pub fn cancel_pending_tap(&self) {
        lock(&self.inner).cancel_pending_tap();
    }

    pub fn confirm_pending_tap(&self, is_secure_input: bool) -> bool {
        lock(&self.inner).confirm_pending_tap(is_secure_input)
    }

    pub fn has_pending_tap(&self) -> bool {
        lock(&self.inner).pending_tap().is_some()
    }

    pub fn reset(&self) {
        lock(&self.inner).reset();
    }

    /// The only JSON to write to disk: sanitized, sparse cells dropped, bucketed weights, 1/32-key means.
    pub fn persisted_json(&self) -> String {
        lock(&self.inner).persisted_json()
    }

    /// In-memory statistics, unquantized. For parity tests and the same-process cache only; never write it to disk.
    pub fn memory_snapshot_json(&self) -> String {
        hsb::raw_json(lock(&self.inner).snapshot())
    }

    /// Spec 058 SB30: adds the tables of `seed_json` (raw snapshot JSON) whose grid has no table yet.
    pub fn add_missing_tables(&self, seed_json: String) -> bool {
        let mut c = lock(&self.inner);
        let seed = hsb::Snapshot::decode(&seed_json, &c.config);
        c.add_missing_tables(&seed)
    }
}

#[derive(uniffi::Record)]
pub struct SpatialCandidate {
    pub index: u32,
    pub probability: f32,
}

#[derive(uniffi::Record)]
pub struct SpatialTap {
    pub index: u32,
    pub candidates: Vec<SpatialCandidate>,
}

#[derive(uniffi::Record)]
pub struct SpatialTwoZoneSnapshot {
    pub left_dx: f64,
    pub left_dy: f64,
    pub left_count: u64,
    pub right_dx: f64,
    pub right_dy: f64,
    pub right_count: u64,
}

#[uniffi::export]
pub fn spatial_pipeline_resolve(
    x: f64,
    y: f64,
    layout: Arc<TaipoKeyLayout>,
    calibrator: Option<Arc<TaipoSpatialCalibrator>>,
    two_zone: Option<SpatialTwoZoneSnapshot>,
    soft_keys: bool,
    secure: bool,
) -> Option<SpatialTap> {
    let state = calibrator.as_ref().map(|c| lock(&c.inner));
    use taipo_core::spatial_pipeline::{resolve, Calibration, TwoZoneSnapshot};

    let calibration = match (state.as_deref(), two_zone) {
        (Some(state), _) => Calibration::Hierarchical(state),
        (_, Some(snapshot)) => Calibration::TwoZone(TwoZoneSnapshot {
            left_dx: snapshot.left_dx,
            left_dy: snapshot.left_dy,
            left_count: snapshot.left_count,
            right_dx: snapshot.right_dx,
            right_dy: snapshot.right_dy,
            right_count: snapshot.right_count,
        }),
        _ => Calibration::None,
    };
    let tap = resolve(x, y, &layout.inner, calibration, soft_keys, secure)?;
    Some(SpatialTap {
        index: tap.index as u32,
        candidates: tap.soft_keys.into_iter().map(|(index, probability)| SpatialCandidate {
            index: index as u32,
            probability,
        }).collect(),
    })
}

#[derive(uniffi::Record)]
pub struct ZhuyinEntry {
    pub text: String,
    pub logp: f32,
}

#[uniffi::export]
pub fn zhuyin_homophones(keys: String) -> Vec<ZhuyinEntry> {
    taipo_core::zhuyin_lexicon::homophones(&keys).map(|(ch, logp)| ZhuyinEntry {
        text: ch.to_string(),
        logp,
    }).collect()
}

#[uniffi::export]
pub fn zhuyin_readings(character: String) -> Vec<String> {
    let mut chars = character.chars();
    match (chars.next(), chars.next()) {
        (Some(ch), None) => taipo_core::zhuyin_lexicon::readings(ch).map(str::to_owned).collect(),
        _ => Vec::new(),
    }
}

#[uniffi::export]
pub fn zhuyin_syllable_ends(keys: String) -> Vec<u64> {
    taipo_core::zhuyin_lexicon::syllable_ends(&keys).into_iter().map(|end| end as u64).collect()
}

#[derive(uniffi::Record)]
pub struct ZhuyinSyllableWeight {
    pub keys: String,
    pub log_weight: f64,
}

#[uniffi::export]
pub fn zhuyin_syllable_weights() -> Vec<ZhuyinSyllableWeight> {
    taipo_core::zhuyin_lexicon::syllables().map(|(keys, log_weight)| ZhuyinSyllableWeight {
        keys: keys.to_owned(),
        log_weight,
    }).collect()
}

#[uniffi::export]
pub fn zhuyin_syllable_characters(keys: String) -> String {
    taipo_core::zhuyin_lexicon::syllable_characters(&keys)
}

// MARK: - CompositionCore v2 (Spec 079)

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionKeyProb {
    pub ch: String,
    pub prob: f32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionTouch {
    pub x: f32,
    pub y: f32,
    pub key_probs: Vec<CompositionKeyProb>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionDir {
    Left,
    Right,
    Up,
    Down,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionSide {
    Left,
    Right,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionCandidateKind {
    Sentence,
    CaseVariant,
    Homophone,
    Memory,
    Raw,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CompositionCandidate {
    pub text: String,
    pub kind: CompositionCandidateKind,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionReplyRow {
    pub text: String,
    pub margins: Option<Vec<f32>>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum CompositionEvent {
    Key { ch: String, touch: Option<CompositionTouch> },
    Backspace,
    Confirm,
    Cancel,
    Pause,
    DecodeReply { id: u64, rows: Vec<CompositionReplyRow> },
    DecodeFailed { id: u64 },
    TapSegment { revision: u64, text: String },
    TapHomophone { revision: u64, text: String },
    PickCharacter { revision: u64, index: u32, text: String },
    SendPicked { token: u64 },
    SendRejected { token: u64 },
    ChooseCandidate { revision: u64, text: String, kind: CompositionCandidateKind },
    Flick { dir: CompositionDir },
    Step { side: CompositionSide },
    SetSecure { enabled: bool },
    SetSegmentPrefix { enabled: bool },
    SetLearning { enabled: bool },
    SetContext { text: String },
    FieldLost,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionPassKey {
    Char { ch: String },
    Backspace,
    Confirm,
    Cancel,
    Flick { dir: CompositionDir },
    Step { side: CompositionSide },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionPurpose {
    Pause,
    Lock,
    Recompute,
    CommitWait,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CompositionHint {
    pub keys: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionDecodeRequest {
    pub id: u64,
    pub purpose: CompositionPurpose,
    pub keys: String,
    pub forced_prefix: Option<String>,
    pub beam: u8,
    pub hints: Vec<CompositionHint>,
    pub touches: Vec<Option<CompositionTouch>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionSendKind {
    EndOfDraft,
    Confirm,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct CompositionSendWait {
    pub token: u64,
    pub kind: CompositionSendKind,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum CompositionEffect {
    Commit { text: String },
    PassThrough { key: CompositionPassKey },
    Decode { request: CompositionDecodeRequest },
    CancelDecode { id: u64 },
    Learn { keys: String, text: String, context: String },
    SendReady { token: u64, kind: CompositionSendKind },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionGrainView {
    pub text: String,
    pub start: u32,
    pub end: u32,
    pub chosen: bool,
    pub locked: bool,
    pub margin: Option<f32>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionDisplayState {
    pub revision: u64,
    pub preedit: String,
    pub grains: Vec<CompositionGrainView>,
    pub locked: u32,
    pub caret: u32,
    pub framed: bool,
    pub suspicious: Vec<u32>,
    pub candidates: Vec<CompositionCandidate>,
    pub segments: Vec<String>,
    pub homophones: Vec<String>,
    pub consumed: bool,
    pub send_wait: Option<CompositionSendWait>,
    pub segment_prefix: bool,
    pub protected_digits: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CompositionStep {
    pub display: CompositionDisplayState,
    pub effects: Vec<CompositionEffect>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct CompositionSettings {
    pub segment_prefix: bool,
    pub learning: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CompositionMemoryMode {
    None,
    ReplaceAfterDecode,
    HintBeforeDecode,
}

fn to_u32(v: usize) -> u32 {
    u32::try_from(v).unwrap_or(u32::MAX)
}

fn printable_ascii_char(s: &str) -> Option<char> {
    let mut chars = s.chars();
    let c = chars.next()?;
    if chars.next().is_some() {
        return None;
    }
    if c.is_ascii() && (0x20..=0x7E).contains(&(c as u8)) {
        Some(c)
    } else {
        None
    }
}

fn sanitize_touch(t: CompositionTouch) -> Option<comp::Touch> {
    if !t.x.is_finite() || !t.y.is_finite() {
        return None;
    }
    let key_probs = t
        .key_probs
        .into_iter()
        .take(comp::MAX_TOUCH_KEY_PROBS)
        .filter_map(|kp| {
            let ch = printable_ascii_char(&kp.ch)?;
            if kp.prob.is_finite() && kp.prob > 0.0 {
                Some((ch, kp.prob))
            } else {
                None
            }
        })
        .collect();
    Some(comp::Touch { x: t.x, y: t.y, key_probs })
}

fn from_touch(t: comp::Touch) -> CompositionTouch {
    CompositionTouch {
        x: t.x,
        y: t.y,
        key_probs: t
            .key_probs
            .into_iter()
            .map(|(ch, prob)| CompositionKeyProb { ch: ch.to_string(), prob })
            .collect(),
    }
}

fn tail_scalars(s: &str, max_scalars: usize) -> String {
    let count = s.chars().count();
    if count <= max_scalars {
        return s.to_string();
    }
    s.chars().skip(count - max_scalars).collect()
}

fn convert_reply_row(row: CompositionReplyRow) -> Option<comp::ReplyRow> {
    if row.text.chars().count() > comp::MAX_ROW_SCALARS {
        return None;
    }
    let margins = match row.margins {
        None => None,
        Some(ms) => {
            if ms.len() > comp::MAX_ROW_SCALARS || ms.iter().any(|m| !m.is_finite()) {
                None
            } else {
                Some(ms)
            }
        }
    };
    Some(comp::ReplyRow { text: row.text, margins })
}

impl From<CompositionDir> for comp::Dir {
    fn from(d: CompositionDir) -> Self {
        match d {
            CompositionDir::Left => comp::Dir::Left,
            CompositionDir::Right => comp::Dir::Right,
            CompositionDir::Up => comp::Dir::Up,
            CompositionDir::Down => comp::Dir::Down,
        }
    }
}

impl From<comp::Dir> for CompositionDir {
    fn from(d: comp::Dir) -> Self {
        match d {
            comp::Dir::Left => CompositionDir::Left,
            comp::Dir::Right => CompositionDir::Right,
            comp::Dir::Up => CompositionDir::Up,
            comp::Dir::Down => CompositionDir::Down,
        }
    }
}

impl From<CompositionSide> for comp::Side {
    fn from(s: CompositionSide) -> Self {
        match s {
            CompositionSide::Left => comp::Side::Left,
            CompositionSide::Right => comp::Side::Right,
        }
    }
}

impl From<comp::Side> for CompositionSide {
    fn from(s: comp::Side) -> Self {
        match s {
            comp::Side::Left => CompositionSide::Left,
            comp::Side::Right => CompositionSide::Right,
        }
    }
}

impl From<CompositionCandidateKind> for comp::CandidateKind {
    fn from(k: CompositionCandidateKind) -> Self {
        match k {
            CompositionCandidateKind::Sentence => comp::CandidateKind::Sentence,
            CompositionCandidateKind::CaseVariant => comp::CandidateKind::CaseVariant,
            CompositionCandidateKind::Homophone => comp::CandidateKind::Homophone,
            CompositionCandidateKind::Memory => comp::CandidateKind::Memory,
            CompositionCandidateKind::Raw => comp::CandidateKind::Raw,
        }
    }
}

impl From<comp::CandidateKind> for CompositionCandidateKind {
    fn from(k: comp::CandidateKind) -> Self {
        match k {
            comp::CandidateKind::Sentence => CompositionCandidateKind::Sentence,
            comp::CandidateKind::CaseVariant => CompositionCandidateKind::CaseVariant,
            comp::CandidateKind::Homophone => CompositionCandidateKind::Homophone,
            comp::CandidateKind::Memory => CompositionCandidateKind::Memory,
            comp::CandidateKind::Raw => CompositionCandidateKind::Raw,
        }
    }
}

impl From<comp::Purpose> for CompositionPurpose {
    fn from(p: comp::Purpose) -> Self {
        match p {
            comp::Purpose::Pause => CompositionPurpose::Pause,
            comp::Purpose::Lock => CompositionPurpose::Lock,
            comp::Purpose::Recompute => CompositionPurpose::Recompute,
            comp::Purpose::CommitWait => CompositionPurpose::CommitWait,
        }
    }
}

impl From<comp::SendKind> for CompositionSendKind {
    fn from(k: comp::SendKind) -> Self {
        match k {
            comp::SendKind::EndOfDraft => CompositionSendKind::EndOfDraft,
            comp::SendKind::Confirm => CompositionSendKind::Confirm,
        }
    }
}

impl From<comp::SendWait> for CompositionSendWait {
    fn from(w: comp::SendWait) -> Self {
        CompositionSendWait { token: w.token, kind: w.kind.into() }
    }
}

impl From<comp::PassKey> for CompositionPassKey {
    fn from(k: comp::PassKey) -> Self {
        match k {
            comp::PassKey::Char(c) => CompositionPassKey::Char { ch: c.to_string() },
            comp::PassKey::Backspace => CompositionPassKey::Backspace,
            comp::PassKey::Confirm => CompositionPassKey::Confirm,
            comp::PassKey::Cancel => CompositionPassKey::Cancel,
            comp::PassKey::Flick(d) => CompositionPassKey::Flick { dir: d.into() },
            comp::PassKey::Step(s) => CompositionPassKey::Step { side: s.into() },
        }
    }
}

impl From<comp::Effect> for CompositionEffect {
    fn from(e: comp::Effect) -> Self {
        match e {
            comp::Effect::Commit(text) => CompositionEffect::Commit { text },
            comp::Effect::PassThrough(key) => CompositionEffect::PassThrough { key: key.into() },
            comp::Effect::Decode(r) => CompositionEffect::Decode {
                request: CompositionDecodeRequest {
                    id: r.id,
                    purpose: r.purpose.into(),
                    keys: r.keys,
                    forced_prefix: r.forced_prefix,
                    beam: r.beam,
                    hints: r
                        .hints
                        .into_iter()
                        .map(|h| CompositionHint { keys: h.keys, text: h.text })
                        .collect(),
                    touches: r.touches.into_iter().map(|t| t.map(from_touch)).collect(),
                },
            },
            comp::Effect::CancelDecode { id } => CompositionEffect::CancelDecode { id },
            comp::Effect::Learn { keys, text, context } => CompositionEffect::Learn { keys, text, context },
            comp::Effect::SendReady { token, kind } => CompositionEffect::SendReady { token, kind: kind.into() },
        }
    }
}

fn to_display(d: comp::DisplayState) -> CompositionDisplayState {
    CompositionDisplayState {
        revision: d.revision,
        preedit: d.preedit,
        grains: d
            .grains
            .into_iter()
            .map(|g| CompositionGrainView {
                text: g.text,
                start: to_u32(g.start),
                end: to_u32(g.end),
                chosen: g.chosen,
                locked: g.locked,
                margin: g.margin,
            })
            .collect(),
        locked: to_u32(d.locked),
        caret: to_u32(d.caret),
        framed: d.framed,
        suspicious: d.suspicious.into_iter().map(to_u32).collect(),
        candidates: d
            .candidates
            .into_iter()
            .map(|c| CompositionCandidate { text: c.text, kind: c.kind.into() })
            .collect(),
        segments: d.segments,
        homophones: d.homophones,
        consumed: d.consumed,
        send_wait: d.send_wait.map(Into::into),
        segment_prefix: d.segment_prefix,
        protected_digits: d.protected_digits,
    }
}

fn to_step(s: comp::Step) -> CompositionStep {
    CompositionStep {
        display: to_display(s.display),
        effects: s.effects.into_iter().map(Into::into).collect(),
    }
}

/// Shared read-only memory bridge with three-point revocation checks (pre-lock, post-lock, pre-return).
struct RevocableStore {
    inner: Arc<Mutex<pm::PersonalMemory>>,
    revoked: Arc<AtomicBool>,
    lookup_enabled: Arc<AtomicBool>,
    #[cfg(test)]
    before_lock_hook: Option<Arc<dyn Fn() + Send + Sync>>,
    #[cfg(test)]
    actual_inner_lookups: Arc<AtomicUsize>,
}

impl comp::MemoryStore for RevocableStore {
    fn lookup(&self, keys: &str, context: &str) -> Option<String> {
        // (1) Pre-lock fast check
        if self.revoked.load(Ordering::Acquire) || !self.lookup_enabled.load(Ordering::Acquire) {
            return None;
        }
        // Test-only synchronization hook strictly after check (1) and before acquiring `self.inner.lock()`
        #[cfg(test)]
        if let Some(hook) = &self.before_lock_hook {
            hook();
        }
        let guard = self.inner.lock().ok()?;
        // (2) Post-lock mandatory re-check: prevents reading stale memory after waiting behind a write lock
        if self.revoked.load(Ordering::Acquire) || !self.lookup_enabled.load(Ordering::Acquire) {
            return None;
        }
        // Test-only counter strictly after check (2) and right before `guard.lookup(...)`
        #[cfg(test)]
        self.actual_inner_lookups.fetch_add(1, Ordering::Relaxed);
        let text = comp::MemoryStore::lookup(&*guard, keys, context)?;
        if text.is_empty() || text.chars().count() > comp::MAX_ROW_SCALARS {
            return None;
        }
        // (3) Pre-return final revocation check
        if self.revoked.load(Ordering::Acquire) {
            return None;
        }
        Some(text)
    }

    fn learn(&mut self, _: &str, _: &str, _: &str) -> comp::LearnOutcome {
        comp::LearnOutcome::Refused
    }
}

struct LookupEnabledGuard {
    flag: Arc<AtomicBool>,
}

impl Drop for LookupEnabledGuard {
    fn drop(&mut self) {
        self.flag.store(true, Ordering::Release);
    }
}

/// UniFFI thread-safe wrapper around `CompositionCore` v2 (Spec 079).
#[derive(uniffi::Object)]
pub struct TaipoCompositionCore {
    core: Mutex<comp::CompositionCore>,
    has_memory: bool,
    memory_revoked: Arc<AtomicBool>,
    lookup_enabled: Arc<AtomicBool>,
}

impl TaipoCompositionCore {
    fn build(
        settings: CompositionSettings,
        lex: comp::LexiconSource,
        memory: Option<Arc<TaipoUserDict>>,
        applier: CompositionMemoryMode,
        #[cfg(test)] before_lock_hook: Option<Arc<dyn Fn() + Send + Sync>>,
        #[cfg(test)] actual_inner_lookups: Option<Arc<AtomicUsize>>,
    ) -> Arc<Self> {
        let has_memory = memory.is_some();
        let nfc = lex.is_bundled();
        let memory_revoked = Arc::new(AtomicBool::new(false));
        let lookup_enabled = Arc::new(AtomicBool::new(true));
        let effective_settings = comp::Settings {
            segment_prefix: settings.segment_prefix,
            learning: settings.learning && has_memory,
        };
        let boxed_applier: Box<dyn comp::MemoryApplier> = match (memory, applier) {
            (Some(dict), CompositionMemoryMode::ReplaceAfterDecode) => {
                let store = RevocableStore {
                    inner: Arc::clone(&dict.inner),
                    revoked: Arc::clone(&memory_revoked),
                    lookup_enabled: Arc::clone(&lookup_enabled),
                    #[cfg(test)]
                    before_lock_hook,
                    #[cfg(test)]
                    actual_inner_lookups: actual_inner_lookups.unwrap_or_else(|| Arc::new(AtomicUsize::new(0))),
                };
                let shared: comp::SharedStore = Arc::new(Mutex::new(store));
                Box::new(comp::ReplaceAfterDecodeWithPolicy::new(shared, nfc))
            }
            (Some(dict), CompositionMemoryMode::HintBeforeDecode) => {
                let store = RevocableStore {
                    inner: Arc::clone(&dict.inner),
                    revoked: Arc::clone(&memory_revoked),
                    lookup_enabled: Arc::clone(&lookup_enabled),
                    #[cfg(test)]
                    before_lock_hook,
                    #[cfg(test)]
                    actual_inner_lookups: actual_inner_lookups.unwrap_or_else(|| Arc::new(AtomicUsize::new(0))),
                };
                let shared: comp::SharedStore = Arc::new(Mutex::new(store));
                Box::new(comp::HintBeforeDecode(shared))
            }
            _ => Box::new(comp::NoMemory),
        };
        let core = comp::CompositionCore::with_lexicon(effective_settings, lex, boxed_applier);
        Arc::new(TaipoCompositionCore {
            core: Mutex::new(core),
            has_memory,
            memory_revoked,
            lookup_enabled,
        })
    }

    fn convert_event(&self, event: CompositionEvent, pending_id: Option<u64>) -> Option<comp::InputEvent> {
        match event {
            CompositionEvent::Key { ch, touch } => {
                let c = printable_ascii_char(&ch)?;
                Some(comp::InputEvent::Key { ch: c, touch: touch.and_then(sanitize_touch) })
            }
            CompositionEvent::Backspace => Some(comp::InputEvent::Backspace),
            CompositionEvent::Confirm => Some(comp::InputEvent::Confirm),
            CompositionEvent::Cancel => Some(comp::InputEvent::Cancel),
            CompositionEvent::Pause => Some(comp::InputEvent::Pause),
            CompositionEvent::DecodeReply { id, rows } => {
                if pending_id != Some(id) {
                    return None;
                }
                if rows.len() > comp::MAX_REPLY_ROWS {
                    return Some(comp::InputEvent::DecodeFailed { id });
                }
                let mut converted = Vec::with_capacity(rows.len());
                for row in rows {
                    match convert_reply_row(row) {
                        Some(r) => converted.push(r),
                        None => return Some(comp::InputEvent::DecodeFailed { id }),
                    }
                }
                Some(comp::InputEvent::DecodeReply { id, rows: converted })
            }
            CompositionEvent::DecodeFailed { id } => Some(comp::InputEvent::DecodeFailed { id }),
            CompositionEvent::TapSegment { revision, text } => {
                if text.len() > comp::MAX_TEXT_BYTES {
                    return None;
                }
                Some(comp::InputEvent::TapSegment { revision, text })
            }
            CompositionEvent::TapHomophone { revision, text } => {
                if text.len() > comp::MAX_TEXT_BYTES {
                    return None;
                }
                Some(comp::InputEvent::TapHomophone { revision, text })
            }
            CompositionEvent::PickCharacter { revision, index, text } => {
                if text.len() > comp::MAX_TEXT_BYTES {
                    return None;
                }
                let idx = usize::try_from(index).ok()?;
                Some(comp::InputEvent::PickCharacter { revision, index: idx, text })
            }
            CompositionEvent::SendPicked { token } => Some(comp::InputEvent::SendPicked { token }),
            CompositionEvent::SendRejected { token } => Some(comp::InputEvent::SendRejected { token }),
            CompositionEvent::ChooseCandidate { revision, text, kind } => {
                if text.len() > comp::MAX_TEXT_BYTES {
                    return None;
                }
                Some(comp::InputEvent::ChooseCandidate { revision, text, kind: kind.into() })
            }
            CompositionEvent::Flick { dir } => Some(comp::InputEvent::Flick(dir.into())),
            CompositionEvent::Step { side } => Some(comp::InputEvent::Step(side.into())),
            CompositionEvent::SetSecure { enabled } => Some(comp::InputEvent::SetSecure(enabled)),
            CompositionEvent::SetSegmentPrefix { enabled } => Some(comp::InputEvent::SetSegmentPrefix(enabled)),
            CompositionEvent::SetLearning { enabled } => {
                Some(comp::InputEvent::SetLearning(enabled && self.has_memory))
            }
            CompositionEvent::SetContext { text } => {
                if text.len() > comp::MAX_CONTEXT_BYTES {
                    return None;
                }
                Some(comp::InputEvent::SetContext(tail_scalars(&text, comp::CONTEXT_TAIL_SCALARS)))
            }
            CompositionEvent::FieldLost => Some(comp::InputEvent::FieldLost),
        }
    }
}

#[uniffi::export]
impl TaipoCompositionCore {
    #[uniffi::constructor]
    pub fn new(
        settings: CompositionSettings,
        memory: Option<Arc<TaipoUserDict>>,
        applier: CompositionMemoryMode,
    ) -> Arc<Self> {
        Self::build(
            settings,
            comp::LexiconSource::Bundled,
            memory,
            applier,
            #[cfg(test)]
            None,
            #[cfg(test)]
            None,
        )
    }

    #[uniffi::constructor]
    pub fn new_with_tsv(
        settings: CompositionSettings,
        zh_tsv: String,
        memory: Option<Arc<TaipoUserDict>>,
        applier: CompositionMemoryMode,
    ) -> Result<Arc<Self>, TaipoCoreError> {
        let lex = comp::Lexicon::parse_zh_checked(&zh_tsv)
            .map_err(|e| TaipoCoreError::InvalidArgument { reason: e.to_string() })?;
        Ok(Self::build(
            settings,
            comp::LexiconSource::Parsed(Arc::new(lex)),
            memory,
            applier,
            #[cfg(test)]
            None,
            #[cfg(test)]
            None,
        ))
    }

    pub fn handle_with_lookup(&self, event: CompositionEvent, allow_memory_lookup: bool) -> CompositionStep {
        let mut guard = lock(&self.core);
        self.lookup_enabled.store(allow_memory_lookup, Ordering::Release);
        let _restore = LookupEnabledGuard { flag: Arc::clone(&self.lookup_enabled) };
        let pending_id = guard.pending_id();
        match self.convert_event(event, pending_id) {
            Some(ev) => to_step(guard.handle(ev)),
            None => CompositionStep { display: to_display(guard.display()), effects: Vec::new() },
        }
    }

    pub fn handle(&self, event: CompositionEvent) -> CompositionStep {
        self.handle_with_lookup(event, true)
    }

    pub fn display(&self) -> CompositionDisplayState {
        to_display(lock(&self.core).display())
    }

    pub fn keys(&self) -> String {
        lock(&self.core).keys()
    }

    pub fn pending_id(&self) -> Option<u64> {
        lock(&self.core).pending_id()
    }

    pub fn ends_draft(&self, event: CompositionEvent) -> bool {
        let guard = lock(&self.core);
        let display = guard.display();
        let Some(core_ev) = self.convert_event(event, guard.pending_id()) else {
            return false;
        };
        comp::ends_draft(&display, &core_ev)
    }

    /// Lock-free permanent memory revocation: never acquires `self.core` or `TaipoUserDict.inner`.
    pub fn revoke_memory(&self) {
        self.memory_revoked.store(true, Ordering::Release);
    }
}

#[cfg(test)]
mod composition_ffi_tests {
    use super::*;
    use std::sync::mpsc;
    use std::thread;
    use std::time::Duration;

    fn temp_dict(tag: &str) -> (Arc<TaipoUserDict>, PathBuf) {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("taipo-ffi-comp-{tag}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("user.json");
        let dict = TaipoUserDict::open_with_clock(path.to_string_lossy().into_owned(), 1_700_000_000.0).unwrap();
        (dict, dir)
    }

    fn key_ev(ch: &str) -> CompositionEvent {
        CompositionEvent::Key { ch: ch.into(), touch: None }
    }

    fn decode_reqs(effects: &[CompositionEffect]) -> Vec<CompositionDecodeRequest> {
        effects
            .iter()
            .filter_map(|e| match e {
                CompositionEffect::Decode { request } => Some(request.clone()),
                _ => None,
            })
            .collect()
    }

    fn learn_count(effects: &[CompositionEffect]) -> usize {
        effects.iter().filter(|e| matches!(e, CompositionEffect::Learn { .. })).count()
    }

    #[test]
    fn ffi_weak_release_proof() {
        let (dict, dir) = temp_dict("weak");
        let weak: std::sync::Weak<Mutex<pm::PersonalMemory>> = Arc::downgrade(&dict.inner);
        let core = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: true },
            Some(dict.clone()),
            CompositionMemoryMode::ReplaceAfterDecode,
        );
        drop(dict);
        assert!(weak.upgrade().is_some(), "core must share the same Arc<Mutex<PersonalMemory>>");
        core.revoke_memory();
        drop(core);
        assert!(weak.upgrade().is_none(), "dropping last strong reference must release PersonalMemory");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn ffi_toctou_three_paths_revoked_and_unrevoked_controls() {
        // Path 1: C/core.rs:513 (HintBeforeDecode on Pause)
        for do_revoke in [true, false] {
            let (dict, dir) = temp_dict(if do_revoke { "toctou-513-rev" } else { "toctou-513-ctrl" });
            dict.add_manual_entry("fm06xu4".into(), "".into(), "權力".into(), MemoryLanguage::Zh, false, None)
                .unwrap();
            let (entered_tx, entered_rx) = mpsc::channel();
            let hook: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
                let _ = entered_tx.send(());
            });
            let counter = Arc::new(AtomicUsize::new(0));
            let core = TaipoCompositionCore::build(
                CompositionSettings { segment_prefix: false, learning: true },
                comp::LexiconSource::Bundled,
                Some(dict.clone()),
                CompositionMemoryMode::HintBeforeDecode,
                Some(hook),
                Some(counter.clone()),
            );
            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let hold = dict.inner.lock().unwrap();
            let core2 = core.clone();
            let handle = thread::spawn(move || core2.handle(CompositionEvent::Pause));
            entered_rx
                .recv_timeout(Duration::from_secs(5))
                .expect("timed out waiting for pre-lock notify");
            if do_revoke {
                core.revoke_memory();
            }
            drop(hold);
            let step = handle.join().unwrap();
            let req = decode_reqs(&step.effects).pop().expect("Pause decode");
            if do_revoke {
                assert!(req.hints.is_empty(), "revoked path :513 must emit empty hints");
                assert_eq!(counter.load(Ordering::SeqCst), 0, "revoked path :513 must have 0 actual inner lookups");
            } else {
                assert_eq!(req.hints.len(), 1, "un-revoked control :513 must emit hint");
                assert_eq!(req.hints[0].text, "權力");
                assert!(counter.load(Ordering::SeqCst) >= 1, "un-revoked control :513 must perform inner lookup");
            }
            let _ = std::fs::remove_dir_all(dir);
        }

        // Path 2: C/core.rs:708 (ReplaceAfterDecode on f == 0 DecodeReply)
        for do_revoke in [true, false] {
            let (dict, dir) = temp_dict(if do_revoke { "toctou-708-rev" } else { "toctou-708-ctrl" });
            dict.add_manual_entry("fm06xu4".into(), "".into(), "權力".into(), MemoryLanguage::Zh, false, None)
                .unwrap();
            let (entered_tx, entered_rx) = mpsc::channel();
            let hook: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
                let _ = entered_tx.send(());
            });
            let counter = Arc::new(AtomicUsize::new(0));
            let core = TaipoCompositionCore::build(
                CompositionSettings { segment_prefix: false, learning: true },
                comp::LexiconSource::Bundled,
                Some(dict.clone()),
                CompositionMemoryMode::ReplaceAfterDecode,
                Some(hook),
                Some(counter.clone()),
            );
            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            let hold = dict.inner.lock().unwrap();
            let core2 = core.clone();
            let handle = thread::spawn(move || {
                core2.handle(CompositionEvent::DecodeReply {
                    id: req.id,
                    rows: vec![CompositionReplyRow { text: "權利".into(), margins: None }],
                })
            });
            entered_rx
                .recv_timeout(Duration::from_secs(5))
                .expect("timed out waiting for pre-lock notify");
            if do_revoke {
                core.revoke_memory();
            }
            drop(hold);
            let step = handle.join().unwrap();
            if do_revoke {
                assert_eq!(step.display.preedit, "權利", "revoked path :708 must not rerank");
                assert_eq!(counter.load(Ordering::SeqCst), 0, "revoked path :708 must have 0 actual inner lookups");
            } else {
                assert_eq!(step.display.preedit, "權力", "un-revoked control :708 must rerank");
                assert!(counter.load(Ordering::SeqCst) >= 1, "un-revoked control :708 must perform inner lookup");
            }
            let _ = std::fs::remove_dir_all(dir);
        }

        // Path 3: C/core.rs:733-735 (ReplaceAfterDecode on fixed-prefix whole-sentence DecodeReply after failed Lock)
        for do_revoke in [true, false] {
            let (dict, dir) = temp_dict(if do_revoke { "toctou-733-rev" } else { "toctou-733-ctrl" });
            dict.add_manual_entry("ji3j4".into(), "".into(), "我\u{FA0C}".into(), MemoryLanguage::Zh, false, None)
                .unwrap();
            let armed = Arc::new(AtomicBool::new(false));
            let armed_hook = armed.clone();
            let (entered_tx, entered_rx) = mpsc::channel();
            let hook: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
                if armed_hook.load(Ordering::Acquire) {
                    let _ = entered_tx.send(());
                }
            });
            let counter = Arc::new(AtomicUsize::new(0));
            let core = TaipoCompositionCore::build(
                CompositionSettings { segment_prefix: true, learning: true },
                comp::LexiconSource::Bundled,
                Some(dict.clone()),
                CompositionMemoryMode::ReplaceAfterDecode,
                Some(hook),
                Some(counter.clone()),
            );
            for ch in ["j", "i", "3", "j", "4"] {
                core.handle(key_ev(ch));
            }
            // Initial Pause with lookup disabled so initial reply leaves "我誤"
            let r0 = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            let d0 = core
                .handle_with_lookup(
                    CompositionEvent::DecodeReply {
                        id: r0.id,
                        rows: vec![CompositionReplyRow { text: "我誤".into(), margins: None }],
                    },
                    false,
                )
                .display;
            assert_eq!(counter.load(Ordering::SeqCst), 0);
            let lock_step = core.handle(CompositionEvent::TapSegment { revision: d0.revision, text: "我".into() });
            let lock_req = decode_reqs(&lock_step.effects).pop().unwrap();
            core.handle(CompositionEvent::DecodeFailed { id: lock_req.id });
            let r1 = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            assert_eq!(r1.forced_prefix, None);

            armed.store(true, Ordering::Release);
            let hold = dict.inner.lock().unwrap();
            let core2 = core.clone();
            let handle = thread::spawn(move || {
                core2.handle(CompositionEvent::DecodeReply {
                    id: r1.id,
                    rows: vec![
                        CompositionReplyRow { text: "我誤".into(), margins: None },
                        CompositionReplyRow { text: "我\u{5140}".into(), margins: None },
                    ],
                })
            });
            entered_rx
                .recv_timeout(Duration::from_secs(5))
                .expect("timed out waiting for pre-lock notify");
            if do_revoke {
                core.revoke_memory();
            }
            drop(hold);
            let step = handle.join().unwrap();
            if do_revoke {
                assert_eq!(step.display.grains[1].text, "誤", "revoked path :733-735 must not rerank");
                assert_eq!(counter.load(Ordering::SeqCst), 0, "revoked path :733-735 must have 0 actual inner lookups");
            } else {
                assert_eq!(step.display.grains[1].text, "\u{5140}", "un-revoked control :733-735 must rerank");
                assert!(counter.load(Ordering::SeqCst) >= 1, "un-revoked control :733-735 must perform inner lookup");
            }
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn ffi_memory_modes_and_none_locks_learning_false() {
        // 1. memory == None across all 3 modes locks learning = false in normal AND secure states.
        for mode in [
            CompositionMemoryMode::None,
            CompositionMemoryMode::ReplaceAfterDecode,
            CompositionMemoryMode::HintBeforeDecode,
        ] {
            let core = TaipoCompositionCore::new(
                CompositionSettings { segment_prefix: false, learning: true },
                None,
                mode,
            );
            // Try enabling learning in normal state and in secure state
            core.handle(CompositionEvent::SetLearning { enabled: true });
            core.handle(CompositionEvent::SetSecure { enabled: true });
            core.handle(CompositionEvent::SetLearning { enabled: true });
            core.handle(CompositionEvent::SetSecure { enabled: false });
            for ch in ["j", "i", "3"] {
                core.handle(key_ev(ch));
            }
            let r = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            assert!(r.hints.is_empty());
            let d = core
                .handle(CompositionEvent::DecodeReply {
                    id: r.id,
                    rows: vec![
                        CompositionReplyRow { text: "我".into(), margins: None },
                        CompositionReplyRow { text: "握".into(), margins: None },
                    ],
                })
                .display;
            let chosen = core.handle(CompositionEvent::ChooseCandidate {
                revision: d.revision,
                text: "握".into(),
                kind: CompositionCandidateKind::Sentence,
            });
            assert_eq!(learn_count(&chosen.effects), 0, "memory == None must lock learning = false");
        }

        // 2. Some(dict) x 3 modes
        let (dict, dir) = temp_dict("modes");
        dict.add_manual_entry("fm06xu4".into(), "".into(), "權力".into(), MemoryLanguage::Zh, false, None)
            .unwrap();

        // None mode: no hints, no rerank, still emits Learn when learning == true
        {
            let core = TaipoCompositionCore::new(
                CompositionSettings { segment_prefix: false, learning: true },
                Some(dict.clone()),
                CompositionMemoryMode::None,
            );
            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            assert!(req.hints.is_empty());
            let d = core
                .handle(CompositionEvent::DecodeReply {
                    id: req.id,
                    rows: vec![
                        CompositionReplyRow { text: "權利".into(), margins: None },
                        CompositionReplyRow { text: "權力".into(), margins: None },
                    ],
                })
                .display;
            assert_eq!(d.preedit, "權利");
            let chosen = core.handle(CompositionEvent::ChooseCandidate {
                revision: d.revision,
                text: "權力".into(),
                kind: CompositionCandidateKind::Sentence,
            });
            assert_eq!(learn_count(&chosen.effects), 1);
        }

        // ReplaceAfterDecode: no hints, reranks
        {
            let core = TaipoCompositionCore::new(
                CompositionSettings { segment_prefix: false, learning: true },
                Some(dict.clone()),
                CompositionMemoryMode::ReplaceAfterDecode,
            );
            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            assert!(req.hints.is_empty());
            let d = core
                .handle(CompositionEvent::DecodeReply {
                    id: req.id,
                    rows: vec![CompositionReplyRow { text: "權利".into(), margins: None }],
                })
                .display;
            assert_eq!(d.preedit, "權力");
        }

        // HintBeforeDecode: emits hints, no rerank
        {
            let core = TaipoCompositionCore::new(
                CompositionSettings { segment_prefix: false, learning: true },
                Some(dict.clone()),
                CompositionMemoryMode::HintBeforeDecode,
            );
            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            assert_eq!(req.hints, vec![CompositionHint { keys: "fm06xu4".into(), text: "權力".into() }]);
            let d = core
                .handle(CompositionEvent::DecodeReply {
                    id: req.id,
                    rows: vec![CompositionReplyRow { text: "權利".into(), margins: None }],
                })
                .display;
            assert_eq!(d.preedit, "權利");
        }

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn ffi_live_shared_persist_false_visible_after_core_creation() {
        for use_tsv in [false, true] {
            let (dict, dir) = temp_dict(if use_tsv { "live-tsv" } else { "live-bundled" });
            let path = dir.join("user.json");
            let core = if use_tsv {
                TaipoCompositionCore::new_with_tsv(
                    CompositionSettings { segment_prefix: false, learning: true },
                    "fm06\t權\t10\nxu4\t力\t10\n".into(),
                    Some(dict.clone()),
                    CompositionMemoryMode::ReplaceAfterDecode,
                )
                .unwrap()
            } else {
                TaipoCompositionCore::new(
                    CompositionSettings { segment_prefix: false, learning: true },
                    Some(dict.clone()),
                    CompositionMemoryMode::ReplaceAfterDecode,
                )
            };
            // Write persist: false AFTER core creation -> file must NOT exist on disk, yet core sees it immediately!
            dict.record("fm06xu4".into(), "權力".into(), "".into(), false, None).unwrap();
            assert!(!path.exists(), "persist: false must not write to disk");

            for ch in ["f", "m", "0", "6", "x", "u", "4"] {
                core.handle(key_ev(ch));
            }
            let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
            let d = core
                .handle(CompositionEvent::DecodeReply {
                    id: req.id,
                    rows: vec![CompositionReplyRow { text: "權利".into(), margins: None }],
                })
                .display;
            assert_eq!(d.preedit, "權力", "live shared persist:false entry must be visible immediately");
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn ffi_margins_none_vs_empty_and_overlimit_commit_wait_and_stale_id() {
        // 1. margins: None vs Some([]) preserved; non-finite / >512 degraded to None
        assert_eq!(
            convert_reply_row(CompositionReplyRow { text: "我".into(), margins: None }).unwrap().margins,
            None
        );
        assert_eq!(
            convert_reply_row(CompositionReplyRow { text: "我".into(), margins: Some(vec![]) }).unwrap().margins,
            Some(vec![])
        );
        assert_eq!(
            convert_reply_row(CompositionReplyRow { text: "我".into(), margins: Some(vec![f32::NAN]) })
                .unwrap()
                .margins,
            None
        );
        assert_eq!(
            convert_reply_row(CompositionReplyRow { text: "我".into(), margins: Some(vec![0.25; 512]) })
                .unwrap()
                .margins,
            Some(vec![0.25; 512])
        );
        assert_eq!(
            convert_reply_row(CompositionReplyRow { text: "我".into(), margins: Some(vec![0.1; 513]) })
                .unwrap()
                .margins,
            None
        );

        // 1b. Exact 32-row reply positive control (guards `> MAX_REPLY_ROWS`)
        let core32 = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );
        for ch in ["j", "i", "3"] {
            core32.handle(key_ev(ch));
        }
        let req32 = decode_reqs(&core32.handle(CompositionEvent::Pause).effects).pop().unwrap();
        let rows32 = vec![CompositionReplyRow { text: "我".into(), margins: None }; comp::MAX_REPLY_ROWS];
        let d32 = core32.handle(CompositionEvent::DecodeReply { id: req32.id, rows: rows32 }).display;
        assert_eq!(d32.preedit, "我", "exact 32-row reply must be accepted");

        // 2. Direct handle 33-row & 513-scalar CommitWait settlement + stale id no-op
        for over_rows in [
            vec![CompositionReplyRow { text: "我".into(), margins: None }; 33],
            vec![CompositionReplyRow { text: "字".repeat(513), margins: None }],
            vec![CompositionReplyRow { text: "a".repeat(513), margins: None }],
        ] {
            let core = TaipoCompositionCore::new(
                CompositionSettings { segment_prefix: false, learning: false },
                None,
                CompositionMemoryMode::None,
            );
            core.handle(key_ev("j"));
            core.handle(key_ev("4"));
            let c_step = core.handle(CompositionEvent::Confirm);
            let req = decode_reqs(&c_step.effects).pop().expect("CommitWait");
            assert_eq!(req.purpose, CompositionPurpose::CommitWait);

            // Stale id with over-limit rows must be a complete no-op keeping pending_id
            let stale = core.handle(CompositionEvent::DecodeReply { id: req.id + 99, rows: over_rows.clone() });
            assert!(stale.effects.is_empty());
            assert_eq!(core.pending_id(), Some(req.id));

            // Matching id with over-limit rows settles CommitWait via DecodeFailed -> single SendReady(Confirm)
            let settled = core.handle(CompositionEvent::DecodeReply { id: req.id, rows: over_rows });
            assert_eq!(core.pending_id(), None);
            assert_eq!(
                settled.display.preedit, "j4",
                "over-limit reply must settle CommitWait via DecodeFailed without accepting rows"
            );
            let confirms = settled
                .effects
                .iter()
                .filter(|e| matches!(e, CompositionEffect::SendReady { kind: CompositionSendKind::Confirm, .. }))
                .count();
            assert_eq!(confirms, 1);
        }
    }

    #[test]
    fn ffi_poison_recovery_into_inner() {
        // 1. TaipoUserDict recovers via unwrap_or_else(|e| e.into_inner())
        let (dict, dir) = temp_dict("poison");
        dict.add_manual_entry("j4".into(), "".into(), "誤".into(), MemoryLanguage::Zh, false, None).unwrap();
        let dict_clone = dict.clone();
        let _ = thread::spawn(move || {
            let _g = dict_clone.inner.lock().unwrap();
            panic!("intentional dict poison");
        })
        .join();
        assert!(dict.inner.is_poisoned());
        assert_eq!(dict.entry_count(), 1);
        assert_eq!(dict.lookup_text("j4".into(), "".into()).as_deref(), Some("誤"));

        // 2. TaipoCompositionCore recovers via unwrap_or_else(|e| e.into_inner())
        let core = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );
        core.handle(key_ev("j"));
        let core_clone = core.clone();
        let _ = thread::spawn(move || {
            let _g = core_clone.core.lock().unwrap();
            panic!("intentional core poison");
        })
        .join();
        assert!(core.core.is_poisoned());
        assert_eq!(core.keys(), "j");
        assert_eq!(core.display().preedit, "j");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn ffi_handle_with_lookup_raii_and_input_bounds_and_ends_draft() {
        let (dict, dir) = temp_dict("raii-bounds");
        dict.add_manual_entry("fm06xu4".into(), "".into(), "權力".into(), MemoryLanguage::Zh, false, None)
            .unwrap();
        let core = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            Some(dict),
            CompositionMemoryMode::HintBeforeDecode,
        );
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            core.handle(key_ev(ch));
        }
        // Single-call lookup suppression via handle_with_lookup(..., false)
        let r_off = decode_reqs(&core.handle_with_lookup(CompositionEvent::Pause, false).effects).pop().unwrap();
        assert!(r_off.hints.is_empty());
        // Next call with handle(...) restores lookup_enabled == true
        let r_on = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
        assert_eq!(r_on.hints.len(), 1);
        // Permanent revoke_memory() cannot be overridden by subsequent handle_with_lookup(..., true)
        core.revoke_memory();
        let r_rev = decode_reqs(&core.handle_with_lookup(CompositionEvent::Pause, true).effects).pop().unwrap();
        assert!(r_rev.hints.is_empty());

        // Invalid Key.ch no-op, Touch non-finite degraded to None, 17 key_probs capped at 16
        let c2 = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );
        for bad_ch in ["", "ab", "\n", "\u{001F}", "我"] {
            let s = c2.handle(CompositionEvent::Key { ch: bad_ch.into(), touch: None });
            assert!(c2.keys().is_empty());
            assert!(s.effects.is_empty());
        }
        c2.handle(CompositionEvent::Key {
            ch: "j".into(),
            touch: Some(CompositionTouch { x: f32::NAN, y: 1.0, key_probs: vec![] }),
        });
        let probs17: Vec<CompositionKeyProb> = (0..17)
            .map(|i| CompositionKeyProb { ch: ((b'a' + i as u8) as char).to_string(), prob: 0.05 })
            .collect();
        c2.handle(CompositionEvent::Key {
            ch: "4".into(),
            touch: Some(CompositionTouch { x: 10.0, y: 20.0, key_probs: probs17 }),
        });
        let req2 = decode_reqs(&c2.handle(CompositionEvent::Pause).effects).pop().unwrap();
        assert_eq!(req2.touches.len(), 2);
        assert!(req2.touches[0].is_none(), "non-finite x/y degrades to None");
        assert_eq!(req2.touches[1].as_ref().unwrap().key_probs.len(), 16, "17 key_probs capped at 16");

        // ends_draft same-revision toggle and over-limit PickCharacter
        let d_off = c2
            .handle(CompositionEvent::DecodeReply {
                id: req2.id,
                rows: vec![CompositionReplyRow { text: "誤".into(), margins: None }],
            })
            .display;
        let pick_ok = CompositionEvent::PickCharacter { revision: d_off.revision, index: 0, text: "兀".into() };
        assert!(!c2.ends_draft(pick_ok.clone()));
        let d_on = c2.handle(CompositionEvent::SetSegmentPrefix { enabled: true }).display;
        assert_eq!(d_on.revision, d_off.revision);
        assert!(c2.ends_draft(pick_ok));
        assert!(!c2.ends_draft(CompositionEvent::PickCharacter {
            revision: d_on.revision,
            index: 0,
            text: "a".repeat(17),
        }));

        // SetContext > 65536B rejected; <= 65536B truncated to last 32 scalars
        let long_ctx = format!("{}{}", "前".repeat(50), "尾".repeat(32));
        c2.handle(CompositionEvent::SetContext { text: long_ctx });
        c2.handle(CompositionEvent::SetContext { text: "x".repeat(comp::MAX_CONTEXT_BYTES + 1) });

        // new_with_tsv rejects bad TSV with zero PII in error string
        let secret = "SECRET_TSV_999";
        let err = TaipoCompositionCore::new_with_tsv(
            CompositionSettings { segment_prefix: false, learning: false },
            format!("{secret}\t誤\t-5\n"),
            None,
            CompositionMemoryMode::None,
        )
        .err()
        .expect("must reject negative freq");
        assert!(!err.to_string().contains(secret));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn ffi_512_scalar_exact_boundary_positive_controls() {
        // 1. Exact 512-scalar reply positive control (guards `> MAX_ROW_SCALARS` in convert_reply_row).
        let ok_reply = "a".repeat(comp::MAX_ROW_SCALARS);
        let converted = convert_reply_row(CompositionReplyRow { text: ok_reply.clone(), margins: None })
            .expect("exact 512-scalar reply must be accepted");
        assert_eq!(converted.text, ok_reply);

        let core_reply = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );
        for ch in ["j", "i", "3"] {
            core_reply.handle(key_ev(ch));
        }
        let req = decode_reqs(&core_reply.handle(CompositionEvent::Pause).effects).pop().unwrap();
        let d = core_reply
            .handle(CompositionEvent::DecodeReply {
                id: req.id,
                rows: vec![CompositionReplyRow { text: ok_reply.clone(), margins: None }],
            })
            .display;
        assert_eq!(d.preedit, ok_reply, "exact 512-scalar reply preedit must be preserved");

        // 2. Exact 512-scalar manual memory positive control (guards `> MAX_ROW_SCALARS` in RevocableStore::lookup).
        let (dict, dir) = temp_dict("mem512-boundary");
        let ok_mem = "字".repeat(comp::MAX_ROW_SCALARS);
        dict.add_manual_entry("fm06xu4".into(), "".into(), ok_mem.clone(), MemoryLanguage::Zh, false, None).unwrap();
        let core_mem = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            Some(dict),
            CompositionMemoryMode::HintBeforeDecode,
        );
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            core_mem.handle(key_ev(ch));
        }
        let req_mem = decode_reqs(&core_mem.handle(CompositionEvent::Pause).effects).pop().unwrap();
        assert_eq!(req_mem.hints.len(), 1, "exact 512-scalar manual memory must be emitted as hint");
        assert_eq!(req_mem.hints[0].text, ok_mem);
        let _ = std::fs::remove_dir_all(dir);

        // 3. 513-scalar manual memory negative control (guards deletion of `> MAX_ROW_SCALARS` in RevocableStore::lookup).
        let (dict513, dir513) = temp_dict("mem513-boundary");
        dict513
            .add_manual_entry(
                "fm06xu4".into(),
                "".into(),
                "字".repeat(comp::MAX_ROW_SCALARS + 1),
                MemoryLanguage::Zh,
                false,
                None,
            )
            .unwrap();
        let core_mem513 = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            Some(dict513.clone()),
            CompositionMemoryMode::HintBeforeDecode,
        );
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            core_mem513.handle(key_ev(ch));
        }
        let req_mem513 = decode_reqs(&core_mem513.handle(CompositionEvent::Pause).effects).pop().unwrap();
        assert!(req_mem513.hints.is_empty(), "513-scalar manual memory must be skipped, not truncated");

        // Direct RevocableStore::lookup check ensures lib.rs's own MAX_ROW_SCALARS guard is independently tested.
        let direct_store = RevocableStore {
            inner: Arc::clone(&dict513.inner),
            revoked: Arc::new(AtomicBool::new(false)),
            lookup_enabled: Arc::new(AtomicBool::new(true)),
            before_lock_hook: None,
            actual_inner_lookups: Arc::new(AtomicUsize::new(0)),
        };
        assert_eq!(
            comp::MemoryStore::lookup(&direct_store, "fm06xu4", ""),
            None,
            "RevocableStore::lookup must reject 513-scalar memory entry directly"
        );
        let _ = std::fs::remove_dir_all(dir513);
    }

    #[test]
    fn ffi_set_context_65536_bound_and_choose_candidate_4096_bound() {
        // 1. SetContext exact 65,536B legal upper bound (tail 32 scalars) & 65,537B rejection via Learn.context.
        let (dict, dir) = temp_dict("ctx-65536");
        let core = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: true },
            Some(dict),
            CompositionMemoryMode::None,
        );
        for ch in ["f", "m", "0", "6", "x", "u", "4"] {
            core.handle(key_ev(ch));
        }
        let legal_ctx = format!("{}{}", "a".repeat(65_440), "尾".repeat(32));
        assert_eq!(legal_ctx.len(), comp::MAX_CONTEXT_BYTES);
        core.handle(CompositionEvent::SetContext { text: legal_ctx });
        let over_ctx = "x".repeat(comp::MAX_CONTEXT_BYTES + 1);
        assert_eq!(over_ctx.len(), comp::MAX_CONTEXT_BYTES + 1);
        core.handle(CompositionEvent::SetContext { text: over_ctx });
        let req = decode_reqs(&core.handle(CompositionEvent::Pause).effects).pop().unwrap();
        let d = core
            .handle(CompositionEvent::DecodeReply {
                id: req.id,
                rows: vec![
                    CompositionReplyRow { text: "權利".into(), margins: None },
                    CompositionReplyRow { text: "權力".into(), margins: None },
                ],
            })
            .display;
        let chosen = core.handle(CompositionEvent::ChooseCandidate {
            revision: d.revision,
            text: "權力".into(),
            kind: CompositionCandidateKind::Sentence,
        });
        let learned_contexts: Vec<String> = chosen
            .effects
            .into_iter()
            .filter_map(|e| match e {
                CompositionEffect::Learn { context, .. } => Some(context),
                _ => None,
            })
            .collect();
        assert_eq!(
            learned_contexts,
            vec!["尾".repeat(comp::CONTEXT_TAIL_SCALARS)],
            "SetContext must accept exact 65,536B (retaining last 32 scalars) and reject 65,537B"
        );
        let _ = std::fs::remove_dir_all(dir);

        // 2. ChooseCandidate exact 4,096B legal upper bound & 4,097B rejection.
        let core_cc = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );
        for ch in ["j", "i", "3"] {
            core_cc.handle(key_ev(ch));
        }
        let req_cc = decode_reqs(&core_cc.handle(CompositionEvent::Pause).effects).pop().unwrap();
        let d_cc = core_cc
            .handle(CompositionEvent::DecodeReply {
                id: req_cc.id,
                rows: vec![CompositionReplyRow { text: "我".into(), margins: None }],
            })
            .display;
        let over_cand = core_cc.handle(CompositionEvent::ChooseCandidate {
            revision: d_cc.revision,
            text: "a".repeat(comp::MAX_TEXT_BYTES + 1),
            kind: CompositionCandidateKind::Sentence,
        });
        assert!(over_cand.effects.is_empty(), "4,097B ChooseCandidate must be rejected");
        assert_eq!(over_cand.display.preedit, "我");
        assert_eq!(core_cc.keys(), "ji3");

        let ok_text = "a".repeat(comp::MAX_TEXT_BYTES);
        let ok_cand = core_cc.handle(CompositionEvent::ChooseCandidate {
            revision: d_cc.revision,
            text: ok_text.clone(),
            kind: CompositionCandidateKind::Sentence,
        });
        assert_eq!(
            ok_cand.effects,
            vec![CompositionEffect::Commit { text: ok_text }],
            "exact 4,096B ChooseCandidate must be accepted"
        );
    }

    #[test]
    fn ffi_convert_event_entry_guards_direct() {
        let c = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            None,
            CompositionMemoryMode::None,
        );

        // 1. PickCharacter: exact 4,096B legal upper bound & 4,097B rejection (ASCII + multi-byte UTF-8)
        assert_eq!(comp::MAX_TEXT_BYTES, 4096);
        let mb_ok = format!("{}字", "a".repeat(4093));
        assert_eq!(mb_ok.len(), comp::MAX_TEXT_BYTES);
        assert_eq!(mb_ok.chars().count(), 4094);
        let mb_over = format!("{}字", "a".repeat(4094));
        assert_eq!(mb_over.len(), comp::MAX_TEXT_BYTES + 1);
        assert_eq!(mb_over.chars().count(), 4095);
        let pick = |n| CompositionEvent::PickCharacter {
            revision: 0,
            index: 0,
            text: "a".repeat(n),
        };
        assert!(matches!(
            c.convert_event(pick(4096), None),
            Some(comp::InputEvent::PickCharacter { revision: 0, index: 0, text }) if text.len() == 4096
        ));
        assert!(c.convert_event(pick(4097), None).is_none());
        assert!(
            matches!(
                c.convert_event(
                    CompositionEvent::PickCharacter { revision: 0, index: 0, text: mb_ok.clone() },
                    None,
                ),
                Some(comp::InputEvent::PickCharacter { revision: 0, index: 0, text }) if text == mb_ok
            ),
            "pick UTF-8 exact 4,096B"
        );
        assert!(
            c.convert_event(
                CompositionEvent::PickCharacter { revision: 0, index: 0, text: mb_over.clone() },
                None,
            )
            .is_none(),
            "pick UTF-8"
        );

        // 2. TapSegment: exact 4,096B legal upper bound & 4,097B rejection (ASCII + multi-byte UTF-8)
        let tap_seg = |n| CompositionEvent::TapSegment {
            revision: 1,
            text: "a".repeat(n),
        };
        assert!(matches!(
            c.convert_event(tap_seg(4096), None),
            Some(comp::InputEvent::TapSegment { revision: 1, text }) if text.len() == 4096
        ));
        assert!(c.convert_event(tap_seg(4097), None).is_none());
        assert!(
            matches!(
                c.convert_event(CompositionEvent::TapSegment { revision: 1, text: mb_ok.clone() }, None),
                Some(comp::InputEvent::TapSegment { revision: 1, text }) if text == mb_ok
            ),
            "tap_seg UTF-8 exact 4,096B"
        );
        assert!(
            c.convert_event(CompositionEvent::TapSegment { revision: 1, text: mb_over.clone() }, None).is_none(),
            "tap_seg UTF-8"
        );

        // 3. TapHomophone: exact 4,096B legal upper bound & 4,097B rejection (ASCII + multi-byte UTF-8)
        let tap_homo = |n| CompositionEvent::TapHomophone {
            revision: 2,
            text: "a".repeat(n),
        };
        assert!(matches!(
            c.convert_event(tap_homo(4096), None),
            Some(comp::InputEvent::TapHomophone { revision: 2, text }) if text.len() == 4096
        ));
        assert!(c.convert_event(tap_homo(4097), None).is_none());
        assert!(
            matches!(
                c.convert_event(CompositionEvent::TapHomophone { revision: 2, text: mb_ok.clone() }, None),
                Some(comp::InputEvent::TapHomophone { revision: 2, text }) if text == mb_ok
            ),
            "tap_homo UTF-8 exact 4,096B"
        );
        assert!(
            c.convert_event(CompositionEvent::TapHomophone { revision: 2, text: mb_over.clone() }, None).is_none(),
            "tap_homo UTF-8"
        );

        // 4. ChooseCandidate: exact 4,096B legal upper bound & 4,097B rejection (ASCII + multi-byte UTF-8)
        let choose = |n| CompositionEvent::ChooseCandidate {
            revision: 3,
            text: "a".repeat(n),
            kind: CompositionCandidateKind::Sentence,
        };
        assert!(matches!(
            c.convert_event(choose(4096), None),
            Some(comp::InputEvent::ChooseCandidate { revision: 3, text, kind: comp::CandidateKind::Sentence })
                if text.len() == 4096
        ));
        assert!(c.convert_event(choose(4097), None).is_none());
        assert!(
            matches!(
                c.convert_event(
                    CompositionEvent::ChooseCandidate {
                        revision: 3,
                        text: mb_ok.clone(),
                        kind: CompositionCandidateKind::Sentence,
                    },
                    None,
                ),
                Some(comp::InputEvent::ChooseCandidate { revision: 3, text, kind: comp::CandidateKind::Sentence })
                    if text == mb_ok
            ),
            "choose UTF-8 exact 4,096B"
        );
        assert!(
            c.convert_event(
                CompositionEvent::ChooseCandidate {
                    revision: 3,
                    text: mb_over,
                    kind: CompositionCandidateKind::Sentence,
                },
                None,
            )
            .is_none(),
            "choose UTF-8"
        );

        // 5. SetContext: exact 65,536B legal upper bound & 65,537B rejection (ASCII + multi-byte UTF-8) + 32/33 scalar tail
        assert_eq!(comp::MAX_CONTEXT_BYTES, 65_536);
        assert_eq!(comp::CONTEXT_TAIL_SCALARS, 32);
        let exact_ctx = format!("{}{}", "a".repeat(65_440), "尾".repeat(32));
        assert_eq!(exact_ctx.len(), comp::MAX_CONTEXT_BYTES);
        assert!(matches!(
            c.convert_event(CompositionEvent::SetContext { text: exact_ctx }, None),
            Some(comp::InputEvent::SetContext(tail)) if tail == "尾".repeat(32)
        ));
        assert!(c
            .convert_event(CompositionEvent::SetContext { text: "x".repeat(comp::MAX_CONTEXT_BYTES + 1) }, None)
            .is_none());
        let mb_ctx_over = format!("{}字", "x".repeat(65_534));
        assert_eq!(mb_ctx_over.len(), comp::MAX_CONTEXT_BYTES + 1);
        assert_eq!(mb_ctx_over.chars().count(), 65_535);
        assert!(
            c.convert_event(CompositionEvent::SetContext { text: mb_ctx_over }, None).is_none(),
            "context UTF-8"
        );
        let s32 = "尾".repeat(comp::CONTEXT_TAIL_SCALARS);
        assert!(matches!(
            c.convert_event(CompositionEvent::SetContext { text: s32.clone() }, None),
            Some(comp::InputEvent::SetContext(tail)) if tail == s32
        ));
        assert!(matches!(
            c.convert_event(CompositionEvent::SetContext { text: format!("前{s32}") }, None),
            Some(comp::InputEvent::SetContext(tail)) if tail == s32
        ));

        // 6. DecodeReply: pending_id check, 32/33 row count, 512/513 scalars (ASCII & CJK), margins boundaries
        assert_eq!(comp::MAX_REPLY_ROWS, 32);
        assert_eq!(comp::MAX_ROW_SCALARS, 512);
        let ok_row = CompositionReplyRow { text: "我".into(), margins: None };
        assert!(c.convert_event(CompositionEvent::DecodeReply { id: 7, rows: vec![ok_row.clone()] }, None).is_none());
        assert!(c.convert_event(CompositionEvent::DecodeReply { id: 7, rows: vec![ok_row.clone()] }, Some(8)).is_none());
        assert!(matches!(
            c.convert_event(
                CompositionEvent::DecodeReply { id: 7, rows: vec![ok_row.clone(); comp::MAX_REPLY_ROWS] },
                Some(7),
            ),
            Some(comp::InputEvent::DecodeReply { id: 7, rows }) if rows.len() == comp::MAX_REPLY_ROWS
        ));
        assert!(matches!(
            c.convert_event(
                CompositionEvent::DecodeReply { id: 7, rows: vec![ok_row; comp::MAX_REPLY_ROWS + 1] },
                Some(7),
            ),
            Some(comp::InputEvent::DecodeFailed { id: 7 })
        ));
        for ch in ["a", "字"] {
            let ok_text = ch.repeat(comp::MAX_ROW_SCALARS);
            assert!(matches!(
                c.convert_event(
                    CompositionEvent::DecodeReply {
                        id: 7,
                        rows: vec![CompositionReplyRow { text: ok_text.clone(), margins: None }],
                    },
                    Some(7),
                ),
                Some(comp::InputEvent::DecodeReply { id: 7, rows }) if rows.len() == 1 && rows[0].text == ok_text
            ));
            let bad_text = ch.repeat(comp::MAX_ROW_SCALARS + 1);
            assert!(matches!(
                c.convert_event(
                    CompositionEvent::DecodeReply {
                        id: 7,
                        rows: vec![CompositionReplyRow { text: bad_text, margins: None }],
                    },
                    Some(7),
                ),
                Some(comp::InputEvent::DecodeFailed { id: 7 })
            ));
        }
        assert!(matches!(
            c.convert_event(
                CompositionEvent::DecodeReply {
                    id: 7,
                    rows: vec![CompositionReplyRow { text: "我".into(), margins: Some(vec![0.25; comp::MAX_ROW_SCALARS]) }],
                },
                Some(7),
            ),
            Some(comp::InputEvent::DecodeReply { id: 7, rows })
                if rows[0].margins.as_ref().map(Vec::len) == Some(comp::MAX_ROW_SCALARS)
        ));
        for bad_margins in [
            vec![0.25; comp::MAX_ROW_SCALARS + 1],
            vec![f32::NAN],
            vec![0.5, f32::NAN],
            vec![f32::NAN, 0.5],
            vec![f32::INFINITY],
            vec![f32::NEG_INFINITY],
        ] {
            assert!(
                convert_reply_row(CompositionReplyRow {
                    text: "我".into(),
                    margins: Some(bad_margins.clone()),
                })
                .unwrap()
                .margins
                .is_none(),
                "non-finite or over-limit margins must degrade to None"
            );
            assert!(matches!(
                c.convert_event(
                    CompositionEvent::DecodeReply {
                        id: 7,
                        rows: vec![CompositionReplyRow { text: "我".into(), margins: Some(bad_margins) }],
                    },
                    Some(7),
                ),
                Some(comp::InputEvent::DecodeReply { id: 7, rows }) if rows[0].margins.is_none()
            ));
        }

        // 7. Key: printable ASCII 0x20..=0x7E bounds & sanitize_touch (x/y finiteness, 16/17 cap, kp.ch & prob > 0)
        assert!(matches!(
            c.convert_event(CompositionEvent::Key { ch: " ".into(), touch: None }, None),
            Some(comp::InputEvent::Key { ch: ' ', touch: None })
        ));
        assert!(matches!(
            c.convert_event(CompositionEvent::Key { ch: "~".into(), touch: None }, None),
            Some(comp::InputEvent::Key { ch: '~', touch: None })
        ));
        for bad_ch in ["", "ab", "\u{001F}", "\u{007F}", "\n", "我", "\u{0141}"] {
            assert!(
                c.convert_event(CompositionEvent::Key { ch: bad_ch.into(), touch: None }, None).is_none(),
                "invalid Key.ch {bad_ch:?} must be rejected"
            );
        }
        for (x, y) in [
            (f32::NAN, 1.0),
            (f32::INFINITY, 1.0),
            (f32::NEG_INFINITY, 1.0),
            (1.0, f32::NAN),
            (1.0, f32::INFINITY),
            (1.0, f32::NEG_INFINITY),
        ] {
            assert!(matches!(
                c.convert_event(
                    CompositionEvent::Key {
                        ch: "a".into(),
                        touch: Some(CompositionTouch { x, y, key_probs: vec![] }),
                    },
                    None,
                ),
                Some(comp::InputEvent::Key { ch: 'a', touch: None })
            ));
        }
        assert_eq!(comp::MAX_TOUCH_KEY_PROBS, 16);
        let make_probs = |n: usize| -> Vec<CompositionKeyProb> {
            (0..n)
                .map(|i| CompositionKeyProb { ch: ((b'a' + i as u8) as char).to_string(), prob: 0.05 })
                .collect()
        };
        assert!(matches!(
            c.convert_event(
                CompositionEvent::Key {
                    ch: "a".into(),
                    touch: Some(CompositionTouch { x: 1.0, y: 2.0, key_probs: make_probs(comp::MAX_TOUCH_KEY_PROBS) }),
                },
                None,
            ),
            Some(comp::InputEvent::Key { ch: 'a', touch: Some(t) }) if t.key_probs.len() == comp::MAX_TOUCH_KEY_PROBS
        ));
        assert!(matches!(
            c.convert_event(
                CompositionEvent::Key {
                    ch: "a".into(),
                    touch: Some(CompositionTouch { x: 1.0, y: 2.0, key_probs: make_probs(comp::MAX_TOUCH_KEY_PROBS + 1) }),
                },
                None,
            ),
            Some(comp::InputEvent::Key { ch: 'a', touch: Some(t) }) if t.key_probs.len() == comp::MAX_TOUCH_KEY_PROBS
        ));
        let mixed_probs = vec![
            CompositionKeyProb { ch: " ".into(), prob: 0.01 },
            CompositionKeyProb { ch: "~".into(), prob: 0.02 },
            CompositionKeyProb { ch: "a".into(), prob: 0.0 },
            CompositionKeyProb { ch: "b".into(), prob: -0.1 },
            CompositionKeyProb { ch: "c".into(), prob: f32::NAN },
            CompositionKeyProb { ch: "d".into(), prob: f32::INFINITY },
            CompositionKeyProb { ch: "e".into(), prob: f32::NEG_INFINITY },
            CompositionKeyProb { ch: "\u{007F}".into(), prob: 0.5 },
            CompositionKeyProb { ch: "\u{001F}".into(), prob: 0.5 },
            CompositionKeyProb { ch: "ab".into(), prob: 0.5 },
            CompositionKeyProb { ch: "我".into(), prob: 0.5 },
            CompositionKeyProb { ch: "\u{0141}".into(), prob: 0.5 },
        ];
        assert!(matches!(
            c.convert_event(
                CompositionEvent::Key {
                    ch: "a".into(),
                    touch: Some(CompositionTouch { x: 1.0, y: 2.0, key_probs: mixed_probs }),
                },
                None,
            ),
            Some(comp::InputEvent::Key { ch: 'a', touch: Some(t) })
                if t.key_probs == vec![(' ', 0.01), ('~', 0.02)]
        ));

        // 8. SetLearning: gated on self.has_memory
        assert!(matches!(
            c.convert_event(CompositionEvent::SetLearning { enabled: true }, None),
            Some(comp::InputEvent::SetLearning(false))
        ));
        let (dict, dir) = temp_dict("convert-event-learning");
        let c_mem = TaipoCompositionCore::new(
            CompositionSettings { segment_prefix: false, learning: false },
            Some(dict),
            CompositionMemoryMode::None,
        );
        assert!(matches!(
            c_mem.convert_event(CompositionEvent::SetLearning { enabled: true }, None),
            Some(comp::InputEvent::SetLearning(true))
        ));
        assert!(matches!(
            c_mem.convert_event(CompositionEvent::SetLearning { enabled: false }, None),
            Some(comp::InputEvent::SetLearning(false))
        ));
        let _ = std::fs::remove_dir_all(dir);
    }
}

#[cfg(test)]
mod spatial_tests {
    use super::*;
    use taipo_core::spatial_pipeline::{resolve, Calibration, TwoZoneSnapshot};

    fn assert_tap_matches(actual: SpatialTap, expected: taipo_core::spatial_pipeline::SpatialTap) {
        assert_eq!(actual.index as usize, expected.index);
        let candidates: Vec<_> = actual.candidates.iter()
            .map(|candidate| (candidate.index as usize, candidate.probability))
            .collect();
        assert_eq!(candidates, expected.soft_keys);
    }

    #[test]
    fn spatial_resolve_maps_two_zone_snapshot_and_prioritizes_hierarchical() {
        let layout = TaipoKeyLayout::new(
            [(190.0, 0.0), (210.0, 0.0), (190.0, 40.0), (210.0, 40.0)]
                .map(|(x, y)| KeyRect { x, y, width: 20.0, height: 40.0 }).into(),
            420.0,
        ).unwrap();
        let snapshot = TwoZoneSnapshot {
            left_dx: -0.25, left_dy: 0.13, left_count: 4,
            right_dx: 0.21, right_dy: -0.18, right_count: 8,
        };
        let ffi_snapshot = || SpatialTwoZoneSnapshot {
            left_dx: -0.25, left_dy: 0.13, left_count: 4,
            right_dx: 0.21, right_dy: -0.18, right_count: 8,
        };
        let hierarchical = TaipoSpatialCalibrator::new(hsb_default_config(), None);
        let core_hierarchical = lock(&hierarchical.inner).clone();
        for (x, y) in [(209.0, 17.0), (211.0, 28.0)] {
            let raw = resolve(x, y, &layout.inner, Calibration::None, true, false).unwrap();
            let two_zone = resolve(x, y, &layout.inner, Calibration::TwoZone(snapshot), true, false).unwrap();
            let hierarchy = resolve(x, y, &layout.inner, Calibration::Hierarchical(&core_hierarchical), true, false).unwrap();
            assert_ne!(two_zone.index, raw.index, "two-zone calibration must change the key at ({x}, {y})");
            assert_ne!(two_zone.index, hierarchy.index, "the two calibrators must disagree at ({x}, {y})");
            assert_tap_matches(
                spatial_pipeline_resolve(x, y, layout.clone(), None, None, true, false).unwrap(),
                raw,
            );
            assert_tap_matches(
                spatial_pipeline_resolve(x, y, layout.clone(), None, Some(ffi_snapshot()), true, false).unwrap(),
                two_zone,
            );
            assert_tap_matches(
                spatial_pipeline_resolve(x, y, layout.clone(), Some(hierarchical.clone()), Some(ffi_snapshot()), true, false).unwrap(),
                hierarchy,
            );
        }
    }

    #[test]
    fn zhuyin_ffi_returns_homophones_and_readings() {
        assert!(zhuyin_homophones("su3".into()).iter().any(|entry| entry.text == "你" && entry.logp.is_finite()));
        assert!(zhuyin_readings("你".into()).iter().any(|keys| keys == "su3"));
    }
}
