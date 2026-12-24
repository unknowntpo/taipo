use serde::Deserialize;
use std::{hint::black_box, time::Instant};
use taipo_core::{
    hsb::{Calibrator, Config, KeyLayout, Rect, Snapshot},
    spatial_pipeline::{resolve, Calibration, TwoZoneSnapshot},
    zhuyin_lexicon::{homophones, readings, syllable_characters, syllable_ends, syllables},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Layout {
    width: f64,
    frames: Vec<[f64; 4]>,
    snapshot: String,
    two_zone: TwoZoneSnapshot,
    taps: Vec<Tap>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Tap {
    x: f64,
    y: f64,
    secure: bool,
    uses_calibration: bool,
    #[serde(default)]
    uses_two_zone: bool,
    wants_soft_keys: bool,
    key: usize,
    indices: Vec<usize>,
    probabilities: Vec<f32>,
}

fn golden() -> Vec<Layout> {
    serde_json::from_str(include_str!("../../../../contracts/hsb-golden/spatial-pipeline.json")).unwrap()
}

impl Layout {
    fn layout(&self) -> KeyLayout {
        let frames = self.frames.iter().map(|&[x, y, width, height]| Rect { x, y, width, height }).collect::<Vec<_>>();
        KeyLayout::new(&frames, self.width).unwrap()
    }

    fn calibration(&self) -> Calibrator {
        let config = Config::default();
        Calibrator::new(Snapshot::decode(&self.snapshot, &config), config)
    }
}

#[test]
fn rz1_calibration_and_top_three_match_swift() {
    let mut max_error = 0.0_f32;
    let mut count = 0;
    for golden in golden() {
        let layout = golden.layout();
        let calibration = golden.calibration();
        for tap in golden.taps {
            let model = if tap.uses_two_zone {
                Calibration::TwoZone(golden.two_zone)
            } else if tap.uses_calibration {
                Calibration::Hierarchical(&calibration)
            } else {
                Calibration::None
            };
            let result = resolve(tap.x, tap.y, &layout, model, tap.wants_soft_keys, tap.secure).unwrap();
            assert_eq!(result.index, tap.key, "{}, {}", tap.x, tap.y);
            assert_eq!(
                result.soft_keys.iter().map(|&(key, _)| key).collect::<Vec<_>>(),
                tap.indices,
                "{}, {}", tap.x, tap.y
            );
            assert_eq!(result.soft_keys.len(), tap.probabilities.len());
            for ((_, got), expected) in result.soft_keys.iter().zip(tap.probabilities) {
                let error = (got - expected).abs();
                assert!(error < 1e-6, "{}, {}: {got} vs {expected}", tap.x, tap.y);
                max_error = max_error.max(error);
            }
            count += 1;
        }
    }
    println!("{count} Swift taps, max absolute probability error {max_error}");
}

#[test]
fn rz2_secure_input_never_records_observations() {
    let golden = golden().remove(0);
    let layout = golden.layout();
    let mut calibration = golden.calibration();
    let before = calibration.snapshot().clone();
    let observation = calibration.observation(18.0, 22.0, 0, &layout, false).unwrap();
    calibration.record_tap(Some(observation.clone()), false);
    assert!(calibration.observation(18.0, 22.0, 0, &layout, true).is_none());
    assert!(!calibration.record_tap(Some(observation), true));
    assert!(calibration.pending_tap().is_none());
    assert_eq!(calibration.snapshot(), &before);
    let secure = resolve(18.0, 22.0, &layout, Calibration::Hierarchical(&calibration), true, true).unwrap();
    let raw = resolve(18.0, 22.0, &layout, Calibration::None, false, false).unwrap();
    assert_eq!(secure, raw);
}

#[test]
fn rz3_bundled_homophones_and_readings_match_swift() {
    let mut readings_count = 0;
    for line in include_str!("../../../../contracts/hsb-golden/zhuyin-readings.tsv").lines() {
        let mut fields = line.split('\t');
        let character = fields.next().unwrap().chars().next().unwrap();
        assert!(readings(character).eq(fields.map(|keys| keys.replace('_', " "))), "{character}");
        readings_count += 1;
    }
    let mut exact_count = 0;
    let mut candidates = 0;
    for line in include_str!("../../../../contracts/hsb-golden/zhuyin-exact.tsv").lines() {
        let (keys, expected) = line.split_once('\t').unwrap();
        assert!(homophones(keys).map(|(ch, _)| ch).eq(expected.chars()), "{keys:?}");
        exact_count += 1;
        candidates += expected.chars().count();
    }
    let mut expected_weights = include_str!("../../../../contracts/hsb-golden/zhuyin-homophones.tsv").lines();
    for (keys, weight) in syllables() {
        let mut fields = expected_weights.next().unwrap().split('\t');
        assert_eq!(Some(keys), fields.next());
        assert_eq!(syllable_characters(keys), fields.next().unwrap());
        assert!((weight - fields.next().unwrap().parse::<f64>().unwrap()).abs() < 1e-9);
    }
    assert_eq!(expected_weights.next(), None);
    assert_eq!(syllable_ends("ji3g4hk"), vec![3, 5, 7]);
    assert_eq!(syllable_ends("10 5j/4"), vec![3, 7]);
    assert_eq!(syllable_ends("ji6g7hk"), vec![3, 5, 7]);
    assert_eq!((readings_count, exact_count, candidates), (13_159, 1_361, 14_381));
    assert_eq!(syllable_ends(""), Vec::<usize>::new());
    println!("{readings_count} character reading lists, {exact_count} exact homophone lists");
}

#[test]
#[ignore = "explicit release timing run on Morefine"]
fn rz1_morefine_latency() {
    const ROUNDS: usize = 100_000;
    let golden = golden().remove(0);
    let layout = golden.layout();
    let calibration = golden.calibration();
    for i in 0..10_000 {
        let tap = &golden.taps[i % golden.taps.len()];
        black_box(resolve(tap.x, tap.y, &layout, Calibration::Hierarchical(&calibration), true, false));
    }
    let mut times = Vec::with_capacity(ROUNDS);
    for i in 0..ROUNDS {
        let tap = &golden.taps[i % golden.taps.len()];
        let start = Instant::now();
        black_box(resolve(tap.x, tap.y, &layout, Calibration::Hierarchical(&calibration), true, false));
        times.push(start.elapsed());
    }
    times.sort_unstable();
    let p99 = times[ROUNDS * 99 / 100 - 1];
    println!("{ROUNDS} taps, p99 = {:.3} µs", p99.as_secs_f64() * 1_000_000.0);
    assert!(p99 <= std::time::Duration::from_micros(200));
}
