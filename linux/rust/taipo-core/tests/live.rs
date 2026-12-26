//! Live driver (service.rs): real worker thread, timer thread and wake socket, through the C ABI.
//! No Key2Text pack, so the model rows are empty and the composer falls back to homophones and raw
//! keys, exactly as an install without the pack.
// The live service (service.rs) is Unix only.
#![cfg(unix)]

use std::ffi::{c_char, CStr, CString};
use std::io::Read;
use std::mem::ManuallyDrop;
use std::os::unix::io::FromRawFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};
use taipo_core::ffi::*;

fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}

fn take(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string();
    taipo_string_free(p);
    Some(s)
}

#[test]
fn live_service_without_pack() {
    let base = std::env::temp_dir().join(format!("taipo-live-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let root = base.join("root");
    std::fs::create_dir_all(root.join("data")).unwrap();
    std::fs::write(root.join("data/zh.tsv"), "ji3\t我\t900\nji3\t握\t50\nji3cl3\t我好\t3\n").unwrap();
    for v in ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"] {
        let d = base.join(v.to_lowercase());
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var(v, &d);
    }
    std::env::remove_var("TAIPO_K2T_PACK");
    std::env::remove_var("TAIPO_LEXICON");

    let sv = taipo_service_new(c(root.to_str().unwrap()).as_ptr(), 1);
    assert!(!sv.is_null());
    assert_eq!(taipo_service_model_loaded(sv), 0);
    let core = taipo_core_new(sv);
    let fd = taipo_service_fd(sv);
    assert!(fd >= 0);
    // SAFETY: borrow the service's nonblocking socket without taking ownership.
    let mut sock = ManuallyDrop::new(unsafe { UnixStream::from_raw_fd(fd) });

    let key = |name: &str, ch: char| taipo_core_key(core, c(name).as_ptr(), ch as u32, 0, 0);
    for ch in "ji3".chars() {
        assert_eq!(key(&ch.to_string(), ch), 1);
    }
    assert_eq!(take(taipo_core_preedit(core)).unwrap(), "ji3");

    // 150 ms pause timer → Beam request → result on the worker → wake byte → dispatch.
    let t0 = Instant::now();
    let mut woke = false;
    while taipo_core_candidate_count(core) == 0 {
        assert!(t0.elapsed() < Duration::from_secs(3), "no result after 3 s");
        std::thread::sleep(Duration::from_millis(10));
        let mut b = [0u8; 16];
        if matches!(sock.read(&mut b), Ok(n) if n > 0) {
            woke = true;
        }
        taipo_service_drain(sv);
        taipo_core_dispatch(core);
    }
    assert!(woke, "wake fd never became readable");
    assert!(t0.elapsed() >= Duration::from_millis(140), "pause timer fired early");
    let items: Vec<String> = (0..taipo_core_candidate_count(core)).map(|i| take(taipo_core_candidate(core, i)).unwrap()).collect();
    assert_eq!(items, ["我", "握", "ji3"]);
    assert_eq!(take(taipo_core_preedit(core)).unwrap(), "我");
    assert_eq!(key("Return", '\0'), 1);
    assert_eq!(take(taipo_core_pop_commit(core)).as_deref(), Some("我"));
    assert_eq!(taipo_core_pop_commit(core), std::ptr::null_mut());

    // Enter before the pause: Greedy commit-wait (≤ 200 ms) on the worker; no model → fail-open raw keys.
    for ch in "abc".chars() {
        key(&ch.to_string(), ch);
    }
    let t = Instant::now();
    assert_eq!(key("Return", '\0'), 1);
    assert!(t.elapsed() < Duration::from_millis(250));
    assert_eq!(take(taipo_core_pop_commit(core)).as_deref(), Some("abc"));

    // Red Line A on the live driver.
    taipo_core_set_secure(core, 1);
    assert_eq!(key("a", 'a'), 0);
    taipo_core_set_secure(core, 0);

    // Focus-in re-reads config.json (written by taipo-settings).
    assert_eq!(taipo_core_page_size(core), 9);
    let cfg = base.join("xdg_config_home/taipo");
    std::fs::create_dir_all(&cfg).unwrap();
    std::fs::write(cfg.join("config.json"), r#"{"page_size": 5, "orientation": "horizontal"}"#).unwrap();
    taipo_core_focus_in(core);
    assert_eq!(taipo_core_page_size(core), 5);
    assert_eq!(taipo_core_horizontal(core), 1);

    taipo_core_free(core);
    taipo_service_free(sv);
    let _ = std::fs::remove_dir_all(&base);
}
