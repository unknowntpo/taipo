//! Item #232 Phase 0: the Rust runner of the cross-platform golden contract
//! (`contracts/composition-golden/*.json`, schema in that directory's README.md). The Swift runner
//! (`Tests/TaipoIMETests/GoldenCompositionContractTests.swift`) reads the same files.
//!
//! The core is the synchronous test driver (`taipo_core_new_test`): the mock's `beam` answers the
//! Beam=4 request when the 150 ms pause timer fires (`flush`), `sync` answers the Greedy commit wait,
//! and `lexicon_zh` is the single-syllable homophone table. Each case gets its own XDG directories,
//! so the personal dictionary is a fresh temporary `user.json`.
//!
//! TAIPO_GOLDEN_MINE=<corpus.json> TAIPO_GOLDEN_TRACE=<out.jsonl> writes one JSON line per step
//! (differential miner input) instead of checking expectations.

use serde_json::{json, Map, Value};
use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use taipo_core::ffi::*;

fn contracts() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../contracts/composition-golden")
}

/// Files in the contract directory that are not active cases.
const SKIPPED: [&str; 1] = ["pending_divergences.json"];
const CASE_KEYS: [&str; 10] = ["id", "group", "description", "force", "control", "source", "config", "mock_model", "steps", "expect"];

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

fn xdg(dir: &Path, var: &str) -> PathBuf {
    let p = dir.join(var.to_lowercase());
    std::fs::create_dir_all(&p).unwrap();
    std::env::set_var(var, &p);
    p
}

/// Contract key name -> (X keysym name, printable char).
fn keysym(name: &str) -> (String, Option<char>) {
    match name {
        "Enter" => ("Return".into(), None),
        "Esc" => ("Escape".into(), None),
        "Backspace" => ("BackSpace".into(), None),
        "Up" | "Down" | "Left" | "Right" | "Tab" => (name.into(), None),
        "Space" | " " => ("space".into(), Some(' ')),
        "=" => ("equal".into(), Some('=')),
        "-" => ("minus".into(), Some('-')),
        _ => {
            let mut it = name.chars();
            let ch = it.next().unwrap_or_else(|| panic!("empty key"));
            assert!(it.next().is_none(), "unknown key {name}");
            (name.into(), Some(ch))
        }
    }
}

struct Driver {
    core: *mut taipo_core::core::Core,
    data: PathBuf,
    last: Option<bool>,
}

impl Driver {
    fn new(dir: &Path, mock: &Value, config: &Value) -> Driver {
        let _ = std::fs::remove_dir_all(dir);
        xdg(dir, "XDG_CONFIG_HOME");
        let data = xdg(dir, "XDG_DATA_HOME");
        xdg(dir, "XDG_STATE_HOME");
        xdg(dir, "XDG_RUNTIME_DIR");
        let opts = json!({"table": mock["beam"], "sync": mock["sync"], "lexicon_text": mock["lexicon_zh"]}).to_string();
        let core = taipo_core_new_test(c(&opts).as_ptr());
        if let Some(cfg) = config.as_object() {
            for (k, v) in cfg {
                assert!(["learning", "vim_mode"].contains(&k.as_str()), "unknown config key {k}");
                assert_eq!(taipo_core_set_config(core, c(k).as_ptr(), c(&v.to_string()).as_ptr()), 0, "config {k}");
            }
        }
        Driver { core, data, last: None }
    }

    fn press(&mut self, key: &str) {
        let (name, ch) = keysym(key);
        self.last = Some(taipo_core_key(self.core, c(&name).as_ptr(), ch.map(|x| x as u32).unwrap_or(0), 0, 0) != 0);
    }

    /// Returns the `expect` object of an expect step.
    fn run(&mut self, step: &Value) -> Option<Value> {
        let o = step.as_object().unwrap();
        assert_eq!(o.len(), 1, "step {step}");
        let (op, arg) = o.iter().next().unwrap();
        match op.as_str() {
            "type" => {
                for ch in arg.as_str().unwrap().chars() {
                    self.press(&ch.to_string());
                }
            }
            "key" => self.press(arg.as_str().unwrap()),
            "flush" => taipo_core_flush_timers(self.core),
            "select" => {
                let n = arg.as_u64().unwrap() as u32;
                taipo_core_select_candidate(self.core, n - 1);
            }
            "secure" => taipo_core_set_secure(self.core, arg.as_bool().unwrap() as i32),
            "seed" => taipo_core_record(self.core, c(arg["keys"].as_str().unwrap()).as_ptr(), c(arg["text"].as_str().unwrap()).as_ptr()),
            "expect" => return Some(arg.clone()),
            other => panic!("unknown step {other}"),
        }
        None
    }

    fn learned(&self, keys: &str) -> Option<String> {
        take(taipo_core_learned(self.core, c(keys).as_ptr()))
    }

    fn dict_entries(&self) -> Vec<Value> {
        std::fs::read_to_string(self.data.join("taipo/user.json"))
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).unwrap()["entries"].as_array().cloned())
            .unwrap_or_default()
    }

    /// Every personal-dictionary entry as `[keys, text]`, sorted.
    fn user_dict_rows(&self) -> Value {
        let mut rows: Vec<[String; 2]> = self
            .dict_entries()
            .iter()
            .map(|e| [e["keys"].as_str().unwrap().to_string(), e["text"].as_str().unwrap().to_string()])
            .collect();
        rows.sort();
        json!(rows)
    }

    /// Language-neutral observable state (same field names as the Swift runner's `observe`).
    fn observe(&self) -> Value {
        let st: Value = serde_json::from_str(&take(taipo_core_test_state(self.core)).unwrap()).unwrap();
        let composing = !st["keys"].as_str().unwrap().is_empty();
        let pre = if composing { st["pre"].as_str().unwrap().to_string() } else { String::new() };
        let focus = match st["focus"].as_array() {
            Some(f) if composing && f[0] != f[1] => {
                let (a, b) = (f[0].as_u64().unwrap() as usize, f[1].as_u64().unwrap() as usize);
                Value::from(pre.chars().skip(a).take(b - a).collect::<String>())
            }
            _ => Value::Null,
        };
        let entries = self.dict_entries();
        // Trace only: a repeated write to an existing entry raises its count, not the entry number.
        let uses: i64 = entries.iter().map(|e| e["count"].as_i64().unwrap_or(1)).sum();
        let commits: Vec<Value> = st["commits"].as_array().unwrap().iter().filter(|x| x != &&Value::from("")).cloned().collect();
        json!({
            "preedit": pre,
            "committed": commits,
            "candidates": if composing { st["items"].clone() } else { json!([]) },
            "candidate_window_visible": composing && st["visible"].as_bool().unwrap(),
            "focus_text": focus,
            "user_dict_entries": entries.len(),
            "user_dict_uses": uses,
            "handled": self.last,
        })
    }
}

impl Drop for Driver {
    fn drop(&mut self) {
        taipo_core_free(self.core);
    }
}

fn check(exp: &Value, d: &Driver) -> Vec<String> {
    let st = d.observe();
    let cands: Vec<&str> = st["candidates"].as_array().unwrap().iter().filter_map(|x| x.as_str()).collect();
    let mut fails = Vec::new();
    for (k, v) in exp.as_object().unwrap() {
        match k.as_str() {
            "preedit" | "committed" | "candidate_window_visible" | "focus_text" | "user_dict_entries" | "handled" => {
                if &st[k] != v {
                    fails.push(format!("{k}: expected {v}, got {}", st[k]));
                }
            }
            "user_dict_rows" => {
                let rows = d.user_dict_rows();
                if &rows != v {
                    fails.push(format!("user_dict_rows: expected {v}, got {rows}"));
                }
            }
            "candidates_contain" => {
                for t in v.as_array().unwrap() {
                    if !cands.contains(&t.as_str().unwrap()) {
                        fails.push(format!("candidates lack {t}: {cands:?}"));
                    }
                }
            }
            "candidates_not_contain" => {
                for t in v.as_array().unwrap() {
                    if cands.contains(&t.as_str().unwrap()) {
                        fails.push(format!("candidates contain {t}: {cands:?}"));
                    }
                }
            }
            "candidates_prefix" => {
                let want: Vec<&str> = v.as_array().unwrap().iter().map(|x| x.as_str().unwrap()).collect();
                if cands.iter().take(want.len()).copied().collect::<Vec<_>>() != want {
                    fails.push(format!("candidates prefix {want:?}, got {cands:?}"));
                }
            }
            "candidates_first" => {
                if cands.first().copied() != v.as_str() {
                    fails.push(format!("candidates_first {v}, got {cands:?}"));
                }
            }
            "recorded_entries" => {
                let entries: Vec<_> = d.dict_entries().iter()
                    .map(|entry| json!([entry["keys"], entry["text"], entry["count"]]))
                    .collect();
                if json!(entries) != *v {
                    fails.push(format!("recorded entries: expected {v}, got {entries:?}"));
                }
            }
            "learned" => {
                for (keys, text) in v.as_object().unwrap() {
                    let got = d.learned(keys).map(Value::from).unwrap_or(Value::Null);
                    if &got != text {
                        fails.push(format!("learned[{keys}]: expected {text}, got {got}"));
                    }
                }
            }
            other => fails.push(format!("unknown expectation {other}")),
        }
    }
    fails
}

fn load(p: &Path) -> Value {
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn mock(name: &str) -> Value {
    load(&contracts().join(format!("mock/{name}.json")))
}

/// Runs one case; `trace` receives (step index, observed state) after every step.
fn run_case(case: &Value, base: &Path, mut trace: impl FnMut(usize, Value)) -> Vec<String> {
    let id = case["id"].as_str().unwrap();
    for k in case.as_object().unwrap().keys() {
        assert!(CASE_KEYS.contains(&k.as_str()), "{id}: unknown case key {k}");
    }
    let m = mock(case["mock_model"].as_str().unwrap_or("default"));
    let mut d = Driver::new(&base.join(id), &m, &case["config"]);
    let mut steps = case["steps"].as_array().unwrap().clone();
    let mut expected = case.get("expect").cloned().unwrap_or(json!({}));
    // PD-35: Linux learns the picked character. The shared rows still describe
    // the shipped Swift behavior on this base branch.
    if matches!(id, "HOM-07" | "VIM-07") {
        assert_eq!(expected["learned"], json!({"su3cl3": "妳好"}), "{id}: review the Linux expectation");
        expected["learned"] = json!({"su3": null, "su3cl3": null});
        expected["recorded_entries"] = json!([["su3", "妳", 1]]);
    }
    steps.push(json!({"expect": expected}));
    let mut fails = Vec::new();
    for (i, step) in steps.iter().enumerate() {
        if let Some(exp) = d.run(step) {
            fails.extend(check(&exp, &d).into_iter().map(|f| format!("{id} step {i}: {f}")));
        }
        trace(i, d.observe());
    }
    fails
}

fn cases() -> Vec<Value> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(contracts())
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "json") && !SKIPPED.contains(&p.file_name().unwrap().to_str().unwrap()))
        .collect();
    files.sort();
    files.iter().flat_map(|f| load(f)["cases"].as_array().unwrap().clone()).collect()
}

/// One test function: the XDG variables are process-wide.
#[test]
fn golden_contracts() {
    std::env::remove_var("TAIPO_LOG_TEXT");
    let base = std::env::temp_dir().join(format!("taipo-golden-{}", std::process::id()));
    if let (Ok(corpus), Ok(out)) = (std::env::var("TAIPO_GOLDEN_MINE"), std::env::var("TAIPO_GOLDEN_TRACE")) {
        let mut lines = Vec::new();
        for case in load(Path::new(&corpus))["cases"].as_array().unwrap() {
            let id = case["id"].as_str().unwrap().to_string();
            let mut obj = case.as_object().unwrap().clone();
            obj.insert("expect".into(), Value::Object(Map::new()));
            run_case(&Value::Object(obj), &base, |i, st| lines.push(json!({"id": id, "step": i, "state": st}).to_string()));
        }
        std::fs::write(out, lines.join("\n") + "\n").unwrap();
        let _ = std::fs::remove_dir_all(&base);
        return;
    }
    let all = cases();
    let mut ids: Vec<&str> = all.iter().map(|c| c["id"].as_str().unwrap()).collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), all.len(), "duplicate case id");
    assert!(all.len() >= 35, "only {} golden cases", all.len());
    let mut fails: Vec<String> = all.iter().flat_map(|c| run_case(c, &base, |_, _| {})).collect();
    // The recorded Rust output of the Spec 036 Behavior 17 differences is what the core does.
    let pending = load(&contracts().join("pending_divergences.json"));
    let recorded: Vec<&Value> =
        pending["divergences"].as_array().unwrap().iter().filter(|p| p["mock_model"] == "keep-after-pick").collect();
    let recorded_ids: Vec<&str> = recorded.iter().map(|p| p["id"].as_str().unwrap()).collect();
    assert_eq!(recorded_ids, ["PD-33", "PD-34", "PD-35", "PD-36"]);
    for pd in recorded {
        let case = json!({"id": pd["id"], "mock_model": pd["mock_model"], "steps": pd["steps"], "expect": pd["rust_0.2.1"]});
        fails.extend(run_case(&case, &base, |_, _| {}));
    }
    let _ = std::fs::remove_dir_all(&base);
    assert!(fails.is_empty(), "{} failures:\n{}", fails.len(), fails.join("\n"));
}
