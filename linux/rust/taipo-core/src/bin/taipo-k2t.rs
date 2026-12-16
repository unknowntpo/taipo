//! taipo-k2t: run the pure-Rust Key2Text directly.
//!   taipo-k2t convert <pack> <keys> [beam=4] [threads=2]
//!   taipo-k2t golden  <pack> <k2t_golden_v42.json> [rounds=3] [threads=2]
//! `golden` prints one JSON line in the same shape as tools/parity_bench.py, plus peak VmHWM.

use std::time::Instant;
use taipo_core::k2t::Model;

fn vm(field: &str) -> f64 {
    std::fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| s.lines().find(|l| l.starts_with(field)).and_then(|l| l.split_whitespace().nth(1)).and_then(|v| v.parse::<f64>().ok()))
        .map(|kb| kb / 1024.0)
        .unwrap_or(-1.0)
}

fn q(xs: &mut [f64], p: f64) -> f64 {
    xs.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let i = ((p * (xs.len() - 1) as f64).round() as usize).min(xs.len() - 1);
    (xs[i] * 10.0).round() / 10.0
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let usage = || -> ! {
        eprintln!("usage: taipo-k2t convert <pack> <keys> [beam] [threads] | golden <pack> <golden.json> [rounds] [threads]");
        std::process::exit(2)
    };
    if a.len() < 4 {
        usage();
    }
    let threads: usize = a.get(5).and_then(|x| x.parse().ok()).unwrap_or(2);
    let t0 = Instant::now();
    let m = Model::open(std::path::Path::new(&a[2]), threads, "mac").unwrap_or_else(|e| {
        eprintln!("taipo-k2t: {e}");
        std::process::exit(1)
    });
    let load_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let none = || false;
    match a[1].as_str() {
        "convert" => {
            let beam: usize = a.get(4).and_then(|x| x.parse().ok()).unwrap_or(4);
            let t = Instant::now();
            let r = m.convert_topk(&a[3], beam, &none);
            let ms = t.elapsed().as_secs_f64() * 1000.0;
            match r {
                Ok(c) => println!("{}", serde_json::json!({"keys": a[3], "beam": beam, "cands": c, "ms": ms})),
                Err(e) => println!("{}", serde_json::json!({"keys": a[3], "error": e.to_string()})),
            }
        }
        "profile" => {
            // encoder vs decoder time for each key in a golden file, slowest Beam=4 first
            let g: serde_json::Map<String, serde_json::Value> =
                serde_json::from_str(&std::fs::read_to_string(&a[3]).expect("golden file")).expect("golden json");
            let mut rows = Vec::new();
            for k in g.keys() {
                let ids = m.encode_keys(k).unwrap_or_default();
                let t = Instant::now();
                for _ in 0..5 {
                    let _ = m.encode(&ids);
                }
                let enc = t.elapsed().as_secs_f64() * 200.0;
                let t = Instant::now();
                let b1 = m.greedy_ids(k, &none).map(|v| v.len()).unwrap_or(0);
                let g1 = t.elapsed().as_secs_f64() * 1000.0;
                let t = Instant::now();
                let _ = m.beam_ids(k, 4, 1.2, &none);
                let b4 = t.elapsed().as_secs_f64() * 1000.0;
                rows.push((b4, g1, enc, ids.len(), b1, k.clone()));
            }
            rows.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap());
            for r in rows.iter().take(8) {
                println!("beam4 {:6.1} ms  greedy {:6.1} ms  encoder {:5.1} ms  L={:3} out_tokens={:3}  {:?}", r.0, r.1, r.2, r.3, r.4, r.5);
            }
        }
        "golden" => {
            let g: serde_json::Map<String, serde_json::Value> =
                serde_json::from_str(&std::fs::read_to_string(&a[3]).expect("golden file")).expect("golden json");
            let rounds: usize = a.get(4).and_then(|x| x.parse().ok()).unwrap_or(3);
            for k in g.keys().take(3) {
                let _ = m.convert(k, &none);
            }
            let (mut b1, mut b4) = (Vec::new(), Vec::new());
            let (mut b1_bad, mut b4_top1_bad, mut b4_list) = (Vec::new(), Vec::new(), 0);
            for r in 0..rounds {
                for (k, want) in &g {
                    let t = Instant::now();
                    let out = m.convert(k, &none).unwrap_or_default();
                    b1.push(t.elapsed().as_secs_f64() * 1000.0);
                    let t = Instant::now();
                    let c4: Vec<String> = m.convert_topk(k, 4, &none).unwrap_or_default().into_iter().map(|x| x.0).collect();
                    b4.push(t.elapsed().as_secs_f64() * 1000.0);
                    if r == 0 {
                        let wb1 = want["b1"].as_str().unwrap_or("");
                        let wb4: Vec<String> = want["b4"].as_array().map(|v| v.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
                        if out != wb1 {
                            b1_bad.push(serde_json::json!([k, wb1, out]));
                        }
                        if c4.first() != wb4.first() {
                            b4_top1_bad.push(serde_json::json!([k, wb4.first(), c4.first()]));
                        }
                        if c4 != wb4 {
                            b4_list += 1;
                        }
                    }
                }
            }
            println!(
                "{}",
                serde_json::json!({
                    "engine": "taipo-core", "quant": m.quant, "simd": m.simd(), "threads": m.threads(), "n": g.len(), "rounds": rounds,
                    "load_ms": (load_ms * 10.0).round() / 10.0,
                    "greedy_p50_ms": q(&mut b1, 0.5), "greedy_p95_ms": q(&mut b1, 0.95),
                    "beam4_p50_ms": q(&mut b4, 0.5), "beam4_p95_ms": q(&mut b4, 0.95),
                    "greedy_mismatch": b1_bad.len(), "beam4_top1_mismatch": b4_top1_bad.len(), "beam4_list_diff": b4_list,
                    "vm_hwm_mb": vm("VmHWM:"), "vm_rss_mb": vm("VmRSS:"),
                })
            );
            for x in b1_bad {
                println!("GREEDY DIFF {x}");
            }
            for x in b4_top1_bad {
                println!("B4 TOP1 DIFF {x}");
            }
        }
        _ => usage(),
    }
}
