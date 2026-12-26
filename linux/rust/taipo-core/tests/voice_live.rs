//! Voice through the C ABI with the live service and a stub `bin/taipo-voice-helper`
//! (audit 7817da1 P0-2, P1-1, P2 shutdown). The stub speaks the protocol with or without request
//! ids, logs every command, and answers each stop only after the test creates a release file, so
//! the test controls when a "slow" transcript arrives.
//!
//! One #[test] on purpose: XDG_* and PATH are process-wide.
// The live service (service.rs) is Unix only.
#![cfg(unix)]

use std::ffi::{c_char, CStr, CString};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use taipo_core::core::Core;
use taipo_core::ffi::*;
use taipo_core::service::Service;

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

fn exe(path: &Path, script: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, script).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// Stub helper. Each stop with id N (or without an id) is answered by a background job once
/// `<dir>/release` exists, with text "甲" + N.
fn stub_root(base: &Path, name: &str) -> PathBuf {
    let root = base.join(name);
    std::fs::create_dir_all(root.join("data")).unwrap();
    std::fs::write(root.join("data/zh.tsv"), "ji3\t我\t900\n").unwrap();
    let d = root.display();
    exe(
        &root.join("bin/taipo-voice-helper"),
        &format!(
            r#"#!/bin/sh
echo $$ > '{d}/pid'
while IFS= read -r l; do
  echo "$l" >> '{d}/cmds.log'
  id=$(printf '%s' "$l" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$l" in
    *start*) if [ -f '{d}/pending' ]; then echo "{{\"id\":$id,\"error\":\"busy\"}}"; fi ;;
    *stop*) : > '{d}/pending'
            ( while [ ! -f '{d}/release' ]; do sleep 0.02; done
              rm -f '{d}/pending'
              if [ -n "$id" ]; then echo "{{\"id\":$id,\"text\":\"甲$id\"}}"; else echo '{{"text":"甲"}}'; fi ) & ;;
  esac
done
wait
"#
        ),
    );
    root
}

fn cmds(root: &Path) -> Vec<String> {
    std::fs::read_to_string(root.join("cmds.log")).unwrap_or_default().lines().map(str::to_string).collect()
}

fn starts(root: &Path) -> usize {
    cmds(root).iter().filter(|l| l.contains("start")).count()
}

fn write_cfg(base: &Path, json: &str) {
    let d = base.join("xdg_config_home/taipo");
    std::fs::create_dir_all(&d).unwrap();
    let f = d.join("config.json");
    std::fs::write(&f, json).unwrap();
    // The watcher compares mtimes; make every write visibly newer.
    let t = std::time::SystemTime::now() + Duration::from_secs(stamp());
    let _ = std::fs::File::options().write(true).open(&f).unwrap().set_modified(t);
}

fn stamp() -> u64 {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(1);
    N.fetch_add(1, Ordering::Relaxed)
}

/// Pump the service for `ms`, dispatching both cores.
fn pump(sv: *mut Service, cores: &[*mut Core], ms: u64) {
    let t0 = Instant::now();
    while t0.elapsed() < Duration::from_millis(ms) {
        taipo_service_drain(sv);
        for &k in cores {
            taipo_core_dispatch(k);
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn commits(core: *mut Core) -> Vec<String> {
    let mut v = vec![];
    while let Some(s) = take(taipo_core_pop_commit(core)) {
        v.push(s);
    }
    v
}

fn key(core: *mut Core, name: &str, release: bool) -> i32 {
    taipo_core_key(core, c(name).as_ptr(), 0, 0, release as i32)
}

fn wait_until(what: &str, f: impl Fn() -> bool) {
    let t0 = Instant::now();
    while !f() {
        assert!(t0.elapsed() < Duration::from_secs(5), "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks existence. A zombie also counts as alive here (not reaped).
    unsafe { libc_kill(pid, 0) == 0 }
}

extern "C" {
    #[link_name = "kill"]
    fn libc_kill(pid: i32, sig: i32) -> i32;
}

#[test]
fn voice_requests_are_bound_to_their_session() {
    let base = std::env::temp_dir().join(format!("taipo-voicelive-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    for v in ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"] {
        let d = base.join(v.to_lowercase());
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var(v, &d);
    }
    std::env::remove_var("TAIPO_K2T_PACK");
    std::env::remove_var("TAIPO_LEXICON");
    // Voice "available": verified model dir + a recorder on PATH.
    let vm = base.join("xdg_data_home/taipo/models/qwen3-asr-0.6b-int8");
    std::fs::create_dir_all(&vm).unwrap();
    std::fs::write(vm.join(".verified"), "").unwrap();
    exe(&base.join("path/pw-record"), "#!/bin/sh\nexit 0\n");
    std::env::set_var("PATH", format!("{}:{}", base.join("path").display(), std::env::var("PATH").unwrap()));
    write_cfg(&base, r#"{"voice_enabled": true, "voice_hold_ms": 150}"#);

    // ---- P0-2: stop A -> reset A -> start B -> release delayed reply A => B gets nothing.
    let r1 = stub_root(&base, "s1");
    let sv = taipo_service_new(c(r1.to_str().unwrap()).as_ptr(), 1);
    let a = taipo_core_new(sv);
    let b = taipo_core_new(sv);
    taipo_core_focus_in(a);
    taipo_core_focus_in(b);
    key(a, "Shift_R", false);
    pump(sv, &[a, b], 300);
    wait_until("start A", || starts(&r1) == 1);
    key(a, "Shift_R", true); // stop A: the reply is held back by the stub
    wait_until("stop A", || cmds(&r1).iter().any(|l| l.contains("stop")));
    taipo_core_reset(a); // e.g. focus-out of app A
    taipo_core_focus_in(b);
    key(b, "Shift_R", false);
    pump(sv, &[a, b], 300);
    std::fs::write(r1.join("release"), "").unwrap(); // the delayed transcript of A arrives now
    pump(sv, &[a, b], 400);
    assert_eq!(commits(b), Vec::<String>::new(), "reply for A must not be typed into B");
    assert_eq!(commits(a), Vec::<String>::new(), "A was reset before its reply");
    key(b, "Shift_R", true);
    pump(sv, &[a, b], 400);
    let got_b = commits(b);
    assert!(got_b.len() <= 1, "at most B's own transcript: {got_b:?}");

    // ---- shutdown: freeing the service ends and reaps the helper, even with cores still alive.
    let pid: i32 = std::fs::read_to_string(r1.join("pid")).unwrap().trim().parse().unwrap();
    assert!(alive(pid));
    taipo_service_free(sv);
    wait_until("helper reaped after taipo_service_free", || !alive(pid));
    taipo_core_free(a);
    taipo_core_free(b);

    // ---- P1-1: arm hold -> write voice=false -> focus-in -> fire timer => zero start.
    write_cfg(&base, r#"{"voice_enabled": true, "voice_hold_ms": 150}"#);
    let r2 = stub_root(&base, "s2");
    let sv2 = taipo_service_new(c(r2.to_str().unwrap()).as_ptr(), 1);
    let k = taipo_core_new(sv2);
    taipo_core_focus_in(k);
    key(k, "Shift_R", false); // hold armed
    write_cfg(&base, r#"{"voice_enabled": false, "voice_hold_ms": 150}"#);
    taipo_core_focus_in(k);
    pump(sv2, &[k], 400); // the hold timer fires
    assert_eq!(starts(&r2), 0, "voice turned off while the hold was armed");
    key(k, "Shift_R", true);

    // ---- P1-1 variant: no focus-in at all; the fresh config is read right before start.
    write_cfg(&base, r#"{"voice_enabled": true, "voice_hold_ms": 150}"#);
    taipo_core_focus_in(k);
    key(k, "Shift_R", false);
    write_cfg(&base, r#"{"voice_enabled": false, "voice_hold_ms": 150}"#);
    pump(sv2, &[k], 400);
    assert_eq!(starts(&r2), 0, "start re-checks voice_enabled from config.json");
    key(k, "Shift_R", true);

    // ---- audit 2fb331d P1-1: an OFF rewrite with the same size and the same mtime (no metadata
    // change at all) still stops the start: the final check reads the file, not the cache.
    let on = r#"{"voice_enabled": true , "voice_hold_ms": 150}"#;
    let off = r#"{"voice_enabled": false, "voice_hold_ms": 150}"#;
    assert_eq!(on.len(), off.len());
    write_cfg(&base, on);
    taipo_core_focus_in(k); // the watcher caches (mtime, size) of the ON file
    let f = base.join("xdg_config_home/taipo/config.json");
    let mtime = std::fs::metadata(&f).unwrap().modified().unwrap();
    key(k, "Shift_R", false);
    std::fs::write(&f, off).unwrap();
    std::fs::File::options().write(true).open(&f).unwrap().set_modified(mtime).unwrap();
    assert_eq!(std::fs::metadata(&f).unwrap().modified().unwrap(), mtime);
    pump(sv2, &[k], 1000); // long enough for a wrongly started helper to log its start
    assert_eq!(starts(&r2), 0, "same-size, same-mtime OFF rewrite");
    key(k, "Shift_R", true);
    taipo_core_free(k);
    taipo_service_free(sv2);

    // ---- busy: a second hold while the first stop still transcribes gets {"error":"busy"}. The
    // core shows that, stops recording, does not toggle English, and the first transcript still
    // commits into its own session.
    write_cfg(&base, r#"{"voice_enabled": true, "voice_hold_ms": 150}"#);
    let r3 = stub_root(&base, "s3");
    let sv3 = taipo_service_new(c(r3.to_str().unwrap()).as_ptr(), 1);
    let m = taipo_core_new(sv3);
    taipo_core_focus_in(m);
    key(m, "Shift_R", false);
    pump(sv3, &[m], 300);
    key(m, "Shift_R", true); // stop 1, transcript held back
    wait_until("stop 1", || cmds(&r3).iter().any(|l| l.contains("stop")));
    key(m, "Shift_R", false);
    pump(sv3, &[m], 400); // start 2 -> busy
    wait_until("start 2", || starts(&r3) == 2);
    pump(sv3, &[m], 100);
    let aux = take(taipo_core_aux(m)).unwrap_or_default();
    assert!(aux.contains("忙碌"), "busy shown: {aux:?}");
    key(m, "Shift_R", true);
    assert_eq!(taipo_core_english(m), 0, "a long hold is not a Shift tap");
    std::fs::write(r3.join("release"), "").unwrap();
    pump(sv3, &[m], 400);
    assert_eq!(commits(m), vec!["甲1".to_string()], "the first transcript still lands in its session");
    key(m, "Shift_R", false); // and voice works again
    pump(sv3, &[m], 300);
    key(m, "Shift_R", true);
    pump(sv3, &[m], 400);
    assert_eq!(commits(m), vec!["甲3".to_string()]);
    taipo_core_free(m);
    taipo_service_free(sv3);
    let _ = std::fs::remove_dir_all(&base);
}
