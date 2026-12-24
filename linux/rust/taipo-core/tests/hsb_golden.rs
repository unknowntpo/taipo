//! Item #232 Phase 1 (Spec 062 UF5): the Rust HSB port replays contracts/hsb-golden/vectors.json, written by
//! the Swift `HierarchicalSpatialCalibrator` (scripts/taipo-core-ffi/gen-hsb-golden.sh), and must match every
//! return value, staged-tap state, in-memory snapshot, persisted snapshot, decode and key offset.

use serde_json::Value;
use std::path::Path;
use taipo_core::hsb::{raw_json, Calibrator, Config, KeyLayout, Rect, Snapshot};

fn vectors() -> Value {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../contracts/hsb-golden/vectors.json");
    serde_json::from_str(&std::fs::read_to_string(p).expect("vectors.json")).expect("valid json")
}

fn close(a: f64, b: f64) -> bool {
    (a - b).abs() <= 1e-9 * (1.0 + a.abs().max(b.abs()))
}

/// Structural equality with a numeric tolerance (Swift and serde print floats differently).
fn same(a: &Value, b: &Value, path: &str) -> Result<(), String> {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => {
            let (x, y) = (x.as_f64().unwrap(), y.as_f64().unwrap());
            if close(x, y) { Ok(()) } else { Err(format!("{path}: {x} != {y}")) }
        }
        (Value::Object(x), Value::Object(y)) => {
            let (kx, ky): (Vec<_>, Vec<_>) = (x.keys().collect(), y.keys().collect());
            if kx != ky {
                return Err(format!("{path}: keys {kx:?} != {ky:?}"));
            }
            x.iter().try_for_each(|(k, v)| same(v, &y[k], &format!("{path}.{k}")))
        }
        (Value::Array(x), Value::Array(y)) if x.len() == y.len() => {
            x.iter().zip(y).enumerate().try_for_each(|(i, (p, q))| same(p, q, &format!("{path}[{i}]")))
        }
        _ if a == b => Ok(()),
        _ => Err(format!("{path}: {a} != {b}")),
    }
}

fn config(name: &str) -> Config {
    match name {
        "default" => Config::default(),
        "fourTierResearch" => Config::four_tier_research(),
        other => panic!("unknown config {other}"),
    }
}

fn layout(v: &Value, name: &str) -> KeyLayout {
    let l = &v["layouts"][name];
    let frames: Vec<Rect> = l["frames"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| {
            let f: Vec<f64> = f.as_array().unwrap().iter().map(|x| x.as_f64().unwrap()).collect();
            Rect { x: f[0], y: f[1], width: f[2], height: f[3] }
        })
        .collect();
    KeyLayout::new(&frames, l["gridWidth"].as_f64().unwrap()).expect("golden layouts are valid")
}

fn f(v: &Value, k: &str) -> f64 {
    v[k].as_f64().unwrap_or_else(|| panic!("missing {k}"))
}

#[test]
fn hsb_scenarios_match_swift() {
    let v = vectors();
    let mut checkpoints = 0;
    for sc in v["scenarios"].as_array().unwrap() {
        let name = sc["name"].as_str().unwrap();
        let mut c = Calibrator::new(Snapshot::empty(), config(sc["config"].as_str().unwrap()));
        for (i, step) in sc["steps"].as_array().unwrap().iter().enumerate() {
            let at = format!("{name} step {i}");
            let l = layout(&v, step["layout"].as_str().unwrap());
            match step["op"].as_str().unwrap() {
                "tap" => {
                    let secure = step["secure"].as_bool().unwrap();
                    let obs = c.observation(f(step, "x"), f(step, "y"), step["index"].as_u64().unwrap() as usize, &l, secure);
                    assert_eq!(obs.is_some(), step["accepted"].as_bool().unwrap(), "{at} accepted");
                    assert_eq!(c.record_tap(obs, secure), step["returned"].as_bool().unwrap(), "{at} returned");
                }
                "backspace" => c.cancel_pending_tap(),
                "confirm" => assert_eq!(c.confirm_pending_tap(false), step["returned"].as_bool().unwrap(), "{at}"),
                "secureConfirm" => assert_eq!(c.confirm_pending_tap(true), step["returned"].as_bool().unwrap(), "{at}"),
                "reset" => c.reset(),
                op => panic!("unknown op {op}"),
            }
            assert_eq!(c.pending_tap().is_some(), step["pending"].as_bool().unwrap(), "{at} pending");
            if step.get("snapshot").is_none() {
                continue;
            }
            checkpoints += 1;
            let mem: Value = serde_json::from_str(&raw_json(c.snapshot())).unwrap();
            same(&mem, &step["snapshot"], &format!("{at} snapshot")).unwrap();
            let disk: Value = serde_json::from_str(&c.persisted_json()).unwrap();
            same(&disk, &step["persisted"], &format!("{at} persisted")).unwrap();
            for p in step["probes"].as_array().unwrap() {
                let pl = layout(&v, p["layout"].as_str().unwrap());
                if p.get("kind").and_then(Value::as_str) == Some("keyOffset") {
                    let key = pl.keys[p["index"].as_u64().unwrap() as usize];
                    let (dx, dy) = c.key_offset(&pl.signature, key.slot);
                    assert!(close(dx, f(p, "dx")) && close(dy, f(p, "dy")), "{at} keyOffset {p}");
                    continue;
                }
                let (x, y) = (f(p, "x"), f(p, "y"));
                let hit = c.decode(x, y, &pl).unwrap();
                assert_eq!(hit.index as u64, p["index"].as_u64().unwrap(), "{at} decode {p}");
                assert!(close(hit.dx_pt, f(p, "dxPt")) && close(hit.dy_pt, f(p, "dyPt")), "{at} decode offset {p}");
                assert_eq!(c.ranked(x, y, &pl, 3)[0].index, hit.index, "{at} top-3 starts with decode");
                let (cx, cy) = c.compensated_point(x, y, &pl, false);
                assert!(close(cx, f(p, "compX")) && close(cy, f(p, "compY")), "{at} compensated {p}");
            }
        }
    }
    assert!(checkpoints >= 15, "only {checkpoints} checkpoints");
}

#[test]
fn hsb_snapshot_decode_matches_swift() {
    let v = vectors();
    for case in v["decodeCases"].as_array().unwrap() {
        let s = Snapshot::decode(case["json"].as_str().unwrap(), &config(case["config"].as_str().unwrap()));
        let got: Value = serde_json::from_str(&raw_json(&s)).unwrap();
        same(&got, &case["expected"], case["json"].as_str().unwrap()).unwrap();
    }
}

#[test]
fn hsb_migrating_matches_swift() {
    let v = vectors();
    for case in v["migrateCases"].as_array().unwrap() {
        let ldx = case["leftDx"].as_f64().unwrap_or(f64::NAN);
        let s = Snapshot::migrating(
            ldx,
            f(case, "leftDy"),
            f(case, "rightDx"),
            f(case, "rightDy"),
            case["leftCount"].as_i64().unwrap(),
            case["rightCount"].as_i64().unwrap(),
            case["signature"].as_str().unwrap(),
            &Config::default(),
        );
        let got: Value = serde_json::from_str(&raw_json(&s)).unwrap();
        same(&got, &case["expected"], &format!("migrate {case}")).unwrap();
    }
}
