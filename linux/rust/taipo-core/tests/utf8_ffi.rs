//! Non-ASCII input through the C ABI (audit 7817da1 P1-7). `taipo_core_*` calls run inside the FFI
//! guard, which hides a panic behind a default value; the pure `taipo_guard_*` rules have no unwind
//! guard, so a panic there aborts the host. A panic hook counts panics: every call must run without one.

use std::ffi::{c_char, CStr, CString};
use std::sync::atomic::{AtomicUsize, Ordering};
use taipo_core::ffi::*;

static PANICS: AtomicUsize = AtomicUsize::new(0);

fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}

fn free(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    taipo_string_free(p);
    Some(s)
}

const INPUTS: &[&str] = &[
    "中文", "w中文", "ww中", "www中文", "www.中文.tw", "中www.", "1中2", "12中", "中12", "ji3中", "中ji3", "- 中文",
    "中文 中文", "a@中.tw", "/中文", "/a中", "中://x", "é1", "1é", "ㄅㄆ3", "😀12", "12😀34", "ㄦ", "e2中", "ér",
];

#[test]
fn pure_rules_never_panic_on_non_ascii() {
    let prev = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |i| {
        PANICS.fetch_add(1, Ordering::SeqCst);
        prev(i);
    }));
    for s in INPUTS {
        let k = c(s);
        taipo_guard_protected_digits(k.as_ptr());
        taipo_guard_verbatim_first(k.as_ptr());
        taipo_guard_bare_ascii(k.as_ptr());
        taipo_text_tone1_syllable(k.as_ptr());
        free(taipo_text_strip_tone_spaces(k.as_ptr()));
        free(taipo_text_collapse_cjk_spaces(k.as_ptr()));
        for t in INPUTS {
            let t = c(t);
            taipo_guard_short_learnable(k.as_ptr(), t.as_ptr());
            free(taipo_text_output_filter(t.as_ptr(), k.as_ptr()));
        }
        let cands = c(&serde_json::to_string(&INPUTS).unwrap());
        free(taipo_text_rerank(cands.as_ptr(), k.as_ptr()));
        assert_eq!(PANICS.load(Ordering::SeqCst), 0, "panic on {s:?}");
    }
    // A test core gets the same input as keys.
    let core = taipo_core_new_test(c("{}").as_ptr());
    for s in INPUTS {
        for ch in s.chars() {
            taipo_core_key(core, c(&ch.to_string()).as_ptr(), ch as u32, 0, 0);
        }
        taipo_core_flush_timers(core);
        taipo_core_key(core, c("Return").as_ptr(), 0, 0, 0);
        free(taipo_core_pop_commit(core));
        taipo_core_reset(core);
    }
    taipo_core_free(core);
    assert_eq!(PANICS.load(Ordering::SeqCst), 0);
}
