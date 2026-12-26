//! Frozen JSON contract (linux/tests/fixtures/*.json) through the C ABI. The same files drive the
//! Python composer and the ctypes harness (linux/tests/contract.py); this is the Rust-side runner.

use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use taipo_core::ffi::*;

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures")
}

fn load(name: &str) -> Value {
    serde_json::from_str(&std::fs::read_to_string(fixtures().join(name)).unwrap()).unwrap()
}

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

const MODS: [(&str, u32); 4] = [("shift", 1), ("ctrl", 4), ("alt", 8), ("super", 64)];

struct Case {
    core: *mut taipo_core::core::Core,
}

impl Case {
    fn key(&self, name: &str, ch: Option<char>, mods: &[Value], release: bool) -> bool {
        let m = mods.iter().filter_map(|x| x.as_str()).map(|x| MODS.iter().find(|p| p.0 == x).unwrap().1).fold(0, |a, b| a | b);
        taipo_core_key(self.core, c(name).as_ptr(), ch.map(|x| x as u32).unwrap_or(0), m, release as i32) != 0
    }
    fn state(&self) -> Value {
        serde_json::from_str(&take(taipo_core_test_state(self.core)).unwrap()).unwrap()
    }
    fn learned(&self, keys: &str) -> Option<String> {
        take(taipo_core_learned(self.core, c(keys).as_ptr()))
    }
}

fn xdg(dir: &Path, var: &str) -> PathBuf {
    let p = dir.join(var.to_lowercase());
    std::fs::create_dir_all(&p).unwrap();
    std::env::set_var(var, &p);
    p
}

/// The mode of a file must be `want` ("0600"). Windows has no mode bits: there the file only has to exist.
fn check_mode(p: &Path, want: &str, at: &str) {
    let meta = std::fs::metadata(p).unwrap();
    #[cfg(unix)]
    assert_eq!(format!("{:04o}", std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o7777), want, "{at}");
    #[cfg(windows)]
    assert!(meta.is_file(), "{at} ({want})");
}

fn check(case: &Case, exp: &Value, last: Option<bool>, name: &str, data: &Path, state: &Path) {
    let st = case.state();
    let dict = data.join("taipo/user.json");
    let log = state.join("taipo/commits.jsonl");
    let last_log = || -> Value { serde_json::from_str(std::fs::read_to_string(&log).unwrap().lines().last().unwrap()).unwrap() };
    for (k, v) in exp.as_object().unwrap() {
        let at = format!("{name}: {k} expected {v} state {st}");
        match k.as_str() {
            "commits" | "pre" | "items" | "cursor" | "english" | "keys" | "aux" | "recording" | "model_calls" | "timers"
            | "voice_started" | "voice_cancelled" | "visible" | "focus" => assert_eq!(&st[k], v, "{at}"),
            "items_prefix" => {
                let n = v.as_array().unwrap().len();
                assert_eq!(&st["items"].as_array().unwrap()[..n.min(st["items"].as_array().unwrap().len())], v.as_array().unwrap().as_slice(), "{at}")
            }
            "items_contains" => assert!(v.as_array().unwrap().iter().all(|x| st["items"].as_array().unwrap().contains(x)), "{at}"),
            "items_len" => assert_eq!(st["items"].as_array().unwrap().len() as u64, v.as_u64().unwrap(), "{at}"),
            "cursor_item" => assert_eq!(&st["items"][st["cursor"].as_u64().unwrap() as usize], v, "{at}"),
            "aux_contains" => assert!(st["aux"].as_str().unwrap().contains(v.as_str().unwrap()), "{at}"),
            "handled" => assert_eq!(last, v.as_bool(), "{at}"),
            "learned" => {
                for (kk, vv) in v.as_object().unwrap() {
                    assert_eq!(case.learned(kk).map(Value::from).unwrap_or(Value::Null), *vv, "{at} [{kk}]");
                }
            }
            "dict_entries" => {
                let mut entries: Vec<Value> = if dict.exists() {
                    let payload: Value = serde_json::from_str(&std::fs::read_to_string(&dict).unwrap()).unwrap();
                    payload["entries"].as_array().unwrap().iter().map(|entry| json!([entry["keys"], entry["text"]])).collect()
                } else {
                    Vec::new()
                };
                entries.sort_by_cached_key(Value::to_string);
                assert_eq!(entries, *v.as_array().unwrap(), "{at}");
            }
            "dict_len" => {
                let n = std::fs::read_to_string(&dict).ok().map(|t| serde_json::from_str::<Value>(&t).unwrap()["entries"].as_array().unwrap().len()).unwrap_or(0);
                assert_eq!(n as u64, v.as_u64().unwrap(), "{at}")
            }
            "dict_mode" => check_mode(&dict, v.as_str().unwrap(), &at),
            "dict_exists" => assert_eq!(dict.exists(), v.as_bool().unwrap(), "{at}"),
            "log_exists" => assert_eq!(log.exists(), v.as_bool().unwrap(), "{at}"),
            "log_last_has_text" => {
                let r = last_log();
                assert_eq!(r.get("text").is_some() || r.get("keys").is_some(), v.as_bool().unwrap(), "{at}")
            }
            "log_last_n_keys" => assert_eq!(last_log()["n_keys"], *v, "{at}"),
            "log_mode" => check_mode(&log, v.as_str().unwrap(), &at),
            "log_absent" => {
                let body = std::fs::read_to_string(&log).unwrap_or_default();
                for t in v.as_array().unwrap() {
                    assert!(!body.contains(t.as_str().unwrap()), "{at}: {t} in the log");
                }
            }
            other => panic!("unknown expectation {other}"),
        }
    }
}

#[test]
fn composer_cases() {
    let spec = load("composer_cases.json");
    let env = &spec["env"];
    let opts = json!({"table": env["table"], "sync": env["sync"], "lexicon_text": env["lexicon"]}).to_string();
    std::env::remove_var("TAIPO_LOG_TEXT");
    let base = std::env::temp_dir().join(format!("taipo-contract-{}", std::process::id()));
    let mut n = 0;
    for case in spec["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        if let Some(impls) = case.get("impls").and_then(|x| x.as_array()) {
            if !impls.iter().any(|x| x == "rust") {
                continue;
            }
        }
        let dir = base.join(name);
        let _ = std::fs::remove_dir_all(&dir);
        xdg(&dir, "XDG_CONFIG_HOME");
        let data = xdg(&dir, "XDG_DATA_HOME");
        let state = xdg(&dir, "XDG_STATE_HOME");
        xdg(&dir, "XDG_RUNTIME_DIR");
        let cs = Case { core: taipo_core_new_test(c(&opts).as_ptr()) };
        let mut last = None;
        for step in case["steps"].as_array().unwrap() {
            let s = step.as_array().unwrap();
            match s[0].as_str().unwrap() {
                "type" => {
                    for ch in s[1].as_str().unwrap().chars() {
                        let name = if ch == ' ' { "space".to_string() } else { ch.to_string() };
                        last = Some(cs.key(&name, Some(ch), &[], false));
                    }
                }
                "key" => {
                    let ch = s.get(2).and_then(|x| x.as_str()).and_then(|x| x.chars().next());
                    let mods = s.get(3).and_then(|x| x.as_array()).cloned().unwrap_or_default();
                    let rel = s.get(4).and_then(|x| x.as_bool()).unwrap_or(false);
                    last = Some(cs.key(s[1].as_str().unwrap(), ch, &mods, rel));
                }
                "flush" => taipo_core_flush_timers(cs.core),
                #[cfg(unix)]
                "chmod_log" => {
                    let mode = u32::from_str_radix(s[1].as_str().unwrap(), 8).unwrap();
                    std::fs::set_permissions(state.join("taipo/commits.jsonl"), std::os::unix::fs::PermissionsExt::from_mode(mode)).unwrap();
                }
                #[cfg(windows)]
                "chmod_log" => {}
                "env" => match s[2].as_str() {
                    Some(val) => std::env::set_var(s[1].as_str().unwrap(), val),
                    None => std::env::remove_var(s[1].as_str().unwrap()),
                },
                "select" => last = Some(taipo_core_select_candidate(cs.core, s[1].as_u64().unwrap() as u32) != 0),
                "secure" => taipo_core_set_secure(cs.core, s[1].as_bool().unwrap() as i32),
                "record" => taipo_core_record(cs.core, c(s[1].as_str().unwrap()).as_ptr(), c(s[2].as_str().unwrap()).as_ptr()),
                "reset_dict" => taipo_core_reset_dict(cs.core),
                "set" => assert_eq!(taipo_core_set_config(cs.core, c(s[1].as_str().unwrap()).as_ptr(), c(&s[2].to_string()).as_ptr()), 0, "{name}"),
                "voice" => taipo_core_test_voice(cs.core, c(&s[1].to_string()).as_ptr()),
                "mark" => taipo_core_test_mark(cs.core),
                "inject" => taipo_core_test_inject(
                    cs.core,
                    (s[1].as_str() == Some("marked")) as i32,
                    c(s[2].as_str().unwrap()).as_ptr(),
                    c(&s[3].to_string()).as_ptr(),
                ),
                "expect" => check(&cs, &s[1], last, name, &data, &state),
                other => panic!("unknown step {other}"),
            }
        }
        taipo_core_free(cs.core);
        n += 1;
    }
    let _ = std::fs::remove_dir_all(&base);
    assert!(n >= 40, "only {n} cases");
}

#[test]
fn guards_and_text() {
    let g = &load("guards.json")["cases"];
    let f: [(&str, extern "C" fn(*const c_char) -> i32); 3] =
        [("protected_digits", taipo_guard_protected_digits), ("verbatim_first", taipo_guard_verbatim_first), ("bare_ascii", taipo_guard_bare_ascii)];
    for (name, fun) in f {
        for (s, want) in g[name].as_object().unwrap() {
            assert_eq!(fun(c(s).as_ptr()) != 0, want.as_bool().unwrap(), "{name} {s:?}");
        }
    }
    for row in g["short_learnable"].as_array().unwrap() {
        let r = row.as_array().unwrap();
        let got = taipo_guard_short_learnable(c(r[0].as_str().unwrap()).as_ptr(), c(r[1].as_str().unwrap()).as_ptr()) != 0;
        assert_eq!(got, r[2].as_bool().unwrap(), "{row}");
    }

    let t = &load("k2t_text.json")["cases"];
    for (s, want) in t["strip_redundant_tone_spaces"].as_object().unwrap() {
        assert_eq!(take(taipo_text_strip_tone_spaces(c(s).as_ptr())).unwrap(), want.as_str().unwrap(), "{s:?}");
    }
    for row in t["output_filter"].as_array().unwrap() {
        let r = row.as_array().unwrap();
        let got = take(taipo_text_output_filter(c(r[0].as_str().unwrap()).as_ptr(), c(r[1].as_str().unwrap()).as_ptr())).unwrap();
        assert_eq!(got, r[2].as_str().unwrap(), "{row}");
    }
    for (s, want) in t["collapse_inter_cjk_spaces"].as_object().unwrap() {
        assert_eq!(take(taipo_text_collapse_cjk_spaces(c(s).as_ptr())).unwrap(), want.as_str().unwrap(), "{s:?}");
    }
    for (s, want) in t["tone1_syllable"].as_object().unwrap() {
        assert_eq!(taipo_text_tone1_syllable(c(s).as_ptr()) != 0, want.as_bool().unwrap(), "{s:?}");
    }
    for row in t["rerank"].as_array().unwrap() {
        let r = row.as_array().unwrap();
        let got: Vec<(String, f64)> = serde_json::from_str(&take(taipo_text_rerank(c(&r[0].to_string()).as_ptr(), c(r[1].as_str().unwrap()).as_ptr())).unwrap()).unwrap();
        let want: Vec<(String, f64)> = serde_json::from_value(r[2].clone()).unwrap();
        assert_eq!(got.iter().map(|x| &x.0).collect::<Vec<_>>(), want.iter().map(|x| &x.0).collect::<Vec<_>>(), "{row}");
        assert!(got.iter().zip(&want).all(|(a, b)| (a.1 - b.1).abs() < 1e-9));
    }
}

/// Golden parity vs the Mac CoreML v4.2 outputs. Runs only when TAIPO_K2T_PACK points at a pack
/// (packs are build artifacts, never in git). Gate: <= 2/42 Top-1 mismatches.
#[test]
fn k2t_golden_parity() {
    let Ok(pack) = std::env::var("TAIPO_K2T_PACK") else {
        eprintln!("skip: TAIPO_K2T_PACK not set");
        return;
    };
    let g = load("k2t_golden_v42.json");
    let m = taipo_k2t_open(c(&pack).as_ptr(), 2);
    assert!(!m.is_null());
    let (mut b1, mut b4) = (0, 0);
    for (k, want) in g.as_object().unwrap() {
        let g1: Vec<String> = serde_json::from_str(&take(taipo_k2t_convert(m, c(k).as_ptr(), 1)).unwrap()).unwrap();
        let g4: Vec<String> = serde_json::from_str(&take(taipo_k2t_convert(m, c(k).as_ptr(), 4)).unwrap()).unwrap();
        b1 += (g1.first().map(String::as_str).unwrap_or("") != want["b1"].as_str().unwrap()) as usize;
        b4 += (g4.first() != want["b4"].as_array().unwrap().first().and_then(|v| v.as_str()).map(String::from).as_ref()) as usize;
    }
    taipo_k2t_close(m);
    eprintln!("golden: greedy mismatches {b1}/42, beam4 top-1 mismatches {b4}/42");
    assert!(b1 <= 2 && b4 <= 2, "greedy {b1}, beam4 {b4}");
}
