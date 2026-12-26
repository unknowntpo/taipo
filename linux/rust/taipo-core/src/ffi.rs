//! C ABI (`include/taipo_core.h`). Every returned `char *` is owned by the caller and must be freed
//! with `taipo_string_free`. All `taipo_core_*` calls for one core must come from one thread (the
//! adapter's UI thread); the service fd may be watched from that same main loop.

use crate::composer::{Composer, CHANGED_COMMIT};
use crate::config::Config;
use crate::core::{Core, Driver, FakeBackend, FakeVoice, VoiceCounts};
use crate::k2t::Model;
use crate::lexicon::Homophones;
#[cfg(unix)]
use crate::service::Service;
use crate::userdict::UserDict;
use crate::{guards, paths, text};
use std::ffi::{c_char, CStr, CString};
use std::path::Path;
use std::sync::{Arc, Mutex};

fn s<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        return "";
    }
    // SAFETY: callers pass NUL-terminated strings (documented in the header).
    unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
}

fn out(v: impl Into<Vec<u8>>) -> *mut c_char {
    let mut b: Vec<u8> = v.into();
    b.retain(|&c| c != 0);
    CString::new(b).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

/// Never let a Rust panic cross into the adapter: Fcitx5 loads the core in-process, so an abort
/// would take the user's whole input daemon down. A panic logs and returns `dflt`.
fn guard<T>(dflt: T, f: impl FnOnce() -> T) -> T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|_| {
        eprintln!("taipo: internal error (recovered)");
        dflt
    })
}

fn core<'a>(c: *mut Core) -> Option<&'a mut Core> {
    // SAFETY: the handle came from taipo_core_new*/ and is used on one thread.
    unsafe { c.as_mut() }
}

#[no_mangle]
pub extern "C" fn taipo_string_free(p: *mut c_char) {
    if !p.is_null() {
        // SAFETY: produced by CString::into_raw in `out`.
        drop(unsafe { CString::from_raw(p) });
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char
}

// ---------------------------------------------------------------- service
#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_service_new(root: *const c_char, threads: i32) -> *mut Service {
    guard(std::ptr::null_mut(), || match Service::new(Path::new(s(root)), threads.max(0) as usize) {
        Ok(sv) => Box::into_raw(Box::new(sv)),
        Err(e) => {
            eprintln!("taipo: service: {e}");
            std::ptr::null_mut()
        }
    })
}

#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_service_free(sv: *mut Service) {
    if !sv.is_null() {
        let sv = unsafe { Box::from_raw(sv) };
        // Join the worker/timer threads and end + reap the voice helper. Cores still alive keep
        // their Arc to the shared state but get no more inference, timers or voice.
        guard((), || sv.shutdown());
        drop(sv);
    }
}

/// Readable when a timer, model result or voice text is waiting: call taipo_service_drain, then
/// taipo_core_dispatch on the focused core.
#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_service_fd(sv: *const Service) -> i32 {
    unsafe { sv.as_ref() }.map(|x| x.fd()).unwrap_or(-1)
}

#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_service_drain(sv: *const Service) {
    if let Some(x) = unsafe { sv.as_ref() } {
        x.drain();
    }
}

#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_service_model_loaded(sv: *const Service) -> i32 {
    unsafe { sv.as_ref() }.map(|x| x.model_loaded() as i32).unwrap_or(0)
}

// ---------------------------------------------------------------- core (live)
#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_core_new(sv: *const Service) -> *mut Core {
    guard(std::ptr::null_mut(), || match unsafe { sv.as_ref() } {
        Some(x) => Box::into_raw(Box::new(Core::live(x))),
        None => std::ptr::null_mut(),
    })
}

#[no_mangle]
pub extern "C" fn taipo_core_free(c: *mut Core) {
    if !c.is_null() {
        drop(unsafe { Box::from_raw(c) });
    }
}

#[cfg(unix)]
#[no_mangle]
pub extern "C" fn taipo_core_dispatch(c: *mut Core) -> u32 {
    guard(0, || {
        core(c).map(|x| {
            x.dispatch();
            x.composer.ui.changes
        }).unwrap_or(0)
    })
}

/// `name`: X keysym name ("Return", "a", "Shift_L"). `ch`: printable Unicode code point or 0.
/// `mods`: TAIPO_MOD_* bits. Returns 1 when the key was consumed.
#[no_mangle]
pub extern "C" fn taipo_core_key(c: *mut Core, name: *const c_char, ch: u32, mods: u32, release: i32) -> i32 {
    let Some(x) = core(c) else { return 0 };
    let ch = if ch == 0 { None } else { char::from_u32(ch) };
    guard(0, || x.key(s(name), ch, mods, release != 0) as i32)
}

#[no_mangle]
pub extern "C" fn taipo_core_set_secure(c: *mut Core, on: i32) {
    if let Some(x) = core(c) {
        guard((), || x.set_secure(on != 0));
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_is_secure(c: *mut Core) -> i32 {
    core(c).map(|x| x.composer.secure as i32).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn taipo_core_focus_in(c: *mut Core) {
    if let Some(x) = core(c) {
        guard((), || x.focus_in());
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_reset(c: *mut Core) {
    if let Some(x) = core(c) {
        guard((), || x.reset());
    }
}

/// Candidate `i` clicked in the panel: commit it (an explicit pick, so it may be learned).
#[no_mangle]
pub extern "C" fn taipo_core_select_candidate(c: *mut Core, i: u32) -> i32 {
    match core(c) {
        Some(x) => guard(0, || x.select(i as usize) as i32),
        None => 0,
    }
}

/// TAIPO_CHANGED_* bits accumulated since the last call; clears them.
#[no_mangle]
pub extern "C" fn taipo_core_take_changes(c: *mut Core) -> u32 {
    core(c).map(|x| std::mem::take(&mut x.composer.ui.changes)).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn taipo_core_preedit(c: *mut Core) -> *mut c_char {
    core(c).map(|x| out(x.composer.ui.preedit.clone())).unwrap_or(std::ptr::null_mut())
}

/// Review mode: the focused segment or character in the preedit, as char (code point) offsets
/// [*start, *end). Returns 1 and fills both when there is a focus, else 0 (pointers untouched).
#[no_mangle]
pub extern "C" fn taipo_core_preedit_focus(c: *mut Core, start: *mut u32, end: *mut u32) -> i32 {
    let Some((a, b)) = core(c).and_then(|x| x.composer.ui.focus) else { return 0 };
    if start.is_null() || end.is_null() {
        return 0;
    }
    // SAFETY: the adapter passes two valid u32 out-pointers.
    unsafe {
        *start = a as u32;
        *end = b as u32;
    }
    1
}

#[no_mangle]
pub extern "C" fn taipo_core_aux(c: *mut Core) -> *mut c_char {
    core(c).map(|x| out(x.composer.ui.aux.clone())).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn taipo_core_candidate_count(c: *mut Core) -> u32 {
    core(c).map(|x| x.composer.ui.items.len() as u32).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn taipo_core_candidate(c: *mut Core, i: u32) -> *mut c_char {
    core(c).and_then(|x| x.composer.ui.items.get(i as usize).cloned()).map(out).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn taipo_core_cursor(c: *mut Core) -> u32 {
    core(c).map(|x| x.composer.ui.cursor as u32).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn taipo_core_candidates_visible(c: *mut Core) -> i32 {
    core(c).map(|x| (x.composer.ui.visible && !x.composer.ui.items.is_empty()) as i32).unwrap_or(0)
}

/// Next text to commit, or NULL when none is queued.
#[no_mangle]
pub extern "C" fn taipo_core_pop_commit(c: *mut Core) -> *mut c_char {
    let Some(x) = core(c) else { return std::ptr::null_mut() };
    match x.composer.ui.commits.pop_front() {
        Some(t) => out(t),
        None => {
            x.composer.ui.changes &= !CHANGED_COMMIT;
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_page_size(c: *mut Core) -> u32 {
    core(c).map(|x| x.composer.cfg.page_size as u32).unwrap_or(9)
}

#[no_mangle]
pub extern "C" fn taipo_core_horizontal(c: *mut Core) -> i32 {
    core(c).map(|x| x.composer.cfg.horizontal() as i32).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn taipo_core_english(c: *mut Core) -> i32 {
    core(c).map(|x| x.composer.english as i32).unwrap_or(0)
}

// ---------------------------------------------------------------- core (test driver)
/// `opts` JSON: {"table": {keys: [cands]}, "sync": {keys: text}, "lexicon_text": "keys\ttext\tfreq\n..."}.
/// Synchronous fake model and timers (tests/fakes.py); dictionary and log use the XDG paths.
#[no_mangle]
pub extern "C" fn taipo_core_new_test(opts: *const c_char) -> *mut Core {
    let v: serde_json::Value = serde_json::from_str(s(opts)).unwrap_or_default();
    let mut be = FakeBackend::default();
    if let Some(t) = v["table"].as_object() {
        for (k, c) in t {
            be.table.insert(k.clone(), c.as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default());
        }
    }
    if let Some(t) = v["sync"].as_object() {
        for (k, c) in t {
            if let Some(c) = c.as_str() {
                be.sync.insert(k.clone(), c.to_string());
            }
        }
    }
    let hom = Arc::new(Homophones::parse(v["lexicon_text"].as_str().unwrap_or("")));
    let ud = Arc::new(Mutex::new(UserDict::open(paths::user_dict_file())));
    let composer = Composer::new(Config::default(), Some(ud), hom, Some(paths::log_file()));
    Box::into_raw(Box::new(Core {
        composer,
        driver: Driver::Fake(be),
        marked: 0,
        voice_counts: None,
        #[cfg(unix)]
        service: None,
        #[cfg(unix)]
        inbox: None,
    }))
}

#[no_mangle]
pub extern "C" fn taipo_core_flush_timers(c: *mut Core) {
    if let Some(x) = core(c) {
        x.flush_timers();
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_record(c: *mut Core, keys: *const c_char, txt: *const c_char) {
    if let Some(ud) = core(c).and_then(|x| x.composer.userdict.clone()) {
        let _ = ud.lock().unwrap_or_else(|e| e.into_inner()).record(s(keys), s(txt));
    }
}

/// Same as taipo-settings "clear learned words": empty the file, then let the core notice.
#[no_mangle]
pub extern "C" fn taipo_core_reset_dict(c: *mut Core) {
    let _ = UserDict::open(paths::user_dict_file()).clear();
    if let Some(ud) = core(c).and_then(|x| x.composer.userdict.clone()) {
        ud.lock().unwrap_or_else(|e| e.into_inner()).maybe_reload();
    }
}

/// Returns 0 when `key` accepted the JSON value.
#[no_mangle]
pub extern "C" fn taipo_core_set_config(c: *mut Core, key: *const c_char, json: *const c_char) -> i32 {
    let Some(x) = core(c) else { return -1 };
    let Ok(v) = serde_json::from_str::<serde_json::Value>(s(json)) else { return -1 };
    if x.composer.cfg.set(s(key), &v) {
        0
    } else {
        -1
    }
}

#[no_mangle]
pub extern "C" fn taipo_core_learned(c: *mut Core, keys: *const c_char) -> *mut c_char {
    let Some(ud) = core(c).and_then(|x| x.composer.userdict.clone()) else { return std::ptr::null_mut() };
    let mut d = ud.lock().unwrap_or_else(|e| e.into_inner());
    d.maybe_reload();
    d.best(s(keys)).map(|t| out(t.to_string())).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn taipo_core_test_voice(c: *mut Core, spec: *const c_char) {
    let Some(x) = core(c) else { return };
    let v: serde_json::Value = serde_json::from_str(s(spec)).unwrap_or_default();
    let counts = VoiceCounts::default();
    x.composer.voice = Some(Box::new(FakeVoice {
        text: v["text"].as_str().unwrap_or("").to_string(),
        ok: v["ok"].as_bool().unwrap_or(true),
        counts: counts.clone(),
    }));
    x.voice_counts = Some(counts);
}

#[no_mangle]
pub extern "C" fn taipo_core_test_mark(c: *mut Core) {
    if let Some(x) = core(c) {
        x.marked = x.composer.gen;
    }
}

/// Deliver a model result as if it came from the worker: `marked` = 1 uses the generation saved by
/// taipo_core_test_mark (a stale result), 0 the current one.
#[no_mangle]
pub extern "C" fn taipo_core_test_inject(c: *mut Core, marked: i32, keys: *const c_char, cands: *const c_char) {
    let Some(x) = core(c) else { return };
    let cands: Vec<String> = serde_json::from_str(s(cands)).unwrap_or_default();
    let gen = if marked != 0 { x.marked } else { x.composer.gen };
    x.composer.on_result(gen, s(keys), cands);
}

#[no_mangle]
pub extern "C" fn taipo_core_test_state(c: *mut Core) -> *mut c_char {
    core(c).map(|x| out(x.test_state().to_string())).unwrap_or(std::ptr::null_mut())
}

// ---------------------------------------------------------------- pure functions
fn b(v: bool) -> i32 {
    v as i32
}

#[no_mangle]
pub extern "C" fn taipo_guard_protected_digits(keys: *const c_char) -> i32 {
    b(guards::is_protected_digits(s(keys)))
}
#[no_mangle]
pub extern "C" fn taipo_guard_verbatim_first(keys: *const c_char) -> i32 {
    b(guards::is_verbatim_first(s(keys)))
}
#[no_mangle]
pub extern "C" fn taipo_guard_bare_ascii(t: *const c_char) -> i32 {
    b(guards::is_bare_single_token_ascii(s(t)))
}
#[no_mangle]
pub extern "C" fn taipo_guard_short_learnable(keys: *const c_char, t: *const c_char) -> i32 {
    b(guards::is_short_auto_learnable(s(keys), s(t)))
}
#[no_mangle]
pub extern "C" fn taipo_text_strip_tone_spaces(keys: *const c_char) -> *mut c_char {
    out(text::strip_redundant_tone_spaces(s(keys)))
}
#[no_mangle]
pub extern "C" fn taipo_text_output_filter(t: *const c_char, keys: *const c_char) -> *mut c_char {
    out(text::output_filter(s(t), s(keys)))
}
#[no_mangle]
pub extern "C" fn taipo_text_collapse_cjk_spaces(t: *const c_char) -> *mut c_char {
    out(text::collapse_inter_cjk_spaces(s(t)))
}
#[no_mangle]
pub extern "C" fn taipo_text_tone1_syllable(w: *const c_char) -> i32 {
    b(text::tone1_syllable(s(w)))
}
/// `cands` JSON [[text, score], ...] → JSON [[text, score], ...] after the keystroke-coverage rerank.
#[no_mangle]
pub extern "C" fn taipo_text_rerank(cands: *const c_char, keys: *const c_char) -> *mut c_char {
    let c: Vec<(String, f64)> = serde_json::from_str(s(cands)).unwrap_or_default();
    out(serde_json::to_string(&text::rerank_by_keystroke_coverage(c, s(keys))).unwrap_or_default())
}

// ---------------------------------------------------------------- Key2Text direct
#[no_mangle]
pub extern "C" fn taipo_k2t_open(pack: *const c_char, threads: i32) -> *mut Model {
    guard(std::ptr::null_mut(), || match Model::open(Path::new(s(pack)), threads.max(1) as usize, "mac") {
        Ok(m) => Box::into_raw(Box::new(m)),
        Err(e) => {
            eprintln!("taipo: k2t: {e}");
            std::ptr::null_mut()
        }
    })
}

/// The full open-time validation of a pack (k2t/pack.rs + Model::validate), as the engine runs it,
/// without keeping the model. NULL when the pack is usable, else the reason (taipo_string_free).
/// taipo-setup calls this before a pack may replace the installed one, and in `doctor`.
#[no_mangle]
pub extern "C" fn taipo_k2t_validate(pack: *const c_char) -> *mut c_char {
    let err = guard(Some("validator panicked".to_string()), || match Model::open(Path::new(s(pack)), 1, "mac") {
        Ok(_) => None,
        Err(e) => Some(e.to_string()),
    });
    err.map_or(std::ptr::null_mut(), out)
}

/// JSON array of candidate texts (Beam=`beam`; `beam` <= 1 is Greedy). NULL on a key error.
#[no_mangle]
pub extern "C" fn taipo_k2t_convert(m: *const Model, keys: *const c_char, beam: i32) -> *mut c_char {
    let Some(m) = (unsafe { m.as_ref() }) else { return std::ptr::null_mut() };
    guard(std::ptr::null_mut(), || match m.convert_topk(s(keys), beam.max(1) as usize, &|| false) {
        Ok(c) => out(serde_json::to_string(&c.into_iter().map(|x| x.0).collect::<Vec<_>>()).unwrap_or_default()),
        Err(_) => std::ptr::null_mut(),
    })
}

#[no_mangle]
pub extern "C" fn taipo_k2t_close(m: *mut Model) {
    if !m.is_null() {
        drop(unsafe { Box::from_raw(m) });
    }
}
