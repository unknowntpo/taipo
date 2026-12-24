//! Calibrate a point once, then resolve literal geometry and optional soft keys.

use crate::hsb::{Calibrator, KeyLayout, Rect};

#[derive(Debug, PartialEq)]
pub struct SpatialTap {
    pub index: usize,
    pub soft_keys: Vec<(usize, f32)>,
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TwoZoneSnapshot {
    pub left_dx: f64,
    pub left_dy: f64,
    pub left_count: u64,
    pub right_dx: f64,
    pub right_dy: f64,
    pub right_count: u64,
}

pub enum Calibration<'a> {
    None,
    Hierarchical(&'a Calibrator),
    TwoZone(TwoZoneSnapshot),
}

pub fn resolve(
    x: f64,
    y: f64,
    layout: &KeyLayout,
    calibration: Calibration<'_>,
    soft_keys: bool,
    secure: bool,
) -> Option<SpatialTap> {
    let first = layout.keys.first()?.frame;
    let (x, y) = match calibration {
        Calibration::Hierarchical(calibrator) => calibrator.compensated_point(x, y, layout, secure),
        Calibration::TwoZone(snapshot) if !secure && x.is_finite() && y.is_finite() => {
            // The keyboard passes the sanitized snapshot from the two-zone learner.
            let (dx, dy, count) = if x < layout.grid_width * 0.5 {
                (snapshot.left_dx, snapshot.left_dy, snapshot.left_count)
            } else {
                (snapshot.right_dx, snapshot.right_dy, snapshot.right_count)
            };
            let scale = (count as f64 / 10.0).min(1.0);
            (x - (dx * scale) * first.width, y - (dy * scale) * first.height)
        }
        _ => (x, y),
    };
    let index = geometric_index(x, y, layout);
    let soft_keys = if soft_keys && !secure {
        top_three(x, y, layout, first.width, first.height).unwrap_or_else(|| vec![(index, 1.0)])
    } else {
        Vec::new()
    };
    Some(SpatialTap { index, soft_keys })
}

fn geometric_index(x: f64, y: f64, layout: &KeyLayout) -> usize {
    let mut nearest = 0;
    let mut best_edge = f64::INFINITY;
    let mut best_center = f64::INFINITY;
    for (index, key) in layout.keys.iter().enumerate() {
        let f = key.frame;
        if x >= f.x && x <= f.x + f.width && y >= f.y && y <= f.y + f.height {
            return index;
        }
        let dx = edge_distance(x, f.x, f.width);
        let dy = edge_distance(y, f.y, f.height);
        let edge = dx * dx + dy * dy;
        let center = squared_distance(x, y, f, 1.0, 1.0);
        if edge < best_edge - 1e-9 || ((edge - best_edge).abs() <= 1e-9 && center < best_center) {
            nearest = index;
            best_edge = edge;
            best_center = center;
        }
    }
    nearest
}

fn edge_distance(point: f64, start: f64, size: f64) -> f64 {
    (start - point).max(point - (start + size)).max(0.0)
}

fn squared_distance(x: f64, y: f64, frame: Rect, inv_x: f64, inv_y: f64) -> f64 {
    let dx = (x - frame.mid_x()) * inv_x;
    let dy = (y - frame.mid_y()) * inv_y;
    dx * dx + dy * dy
}

fn top_three(x: f64, y: f64, layout: &KeyLayout, width: f64, height: f64) -> Option<Vec<(usize, f32)>> {
    if !x.is_finite() || !y.is_finite() {
        return None;
    }
    let inv_x = 1.0 / (0.35 * width).max(1e-6);
    let inv_y = 1.0 / (0.38 * height).max(1e-6);
    let count = layout.keys.len().min(3);
    let mut top = [(usize::MAX, f64::NEG_INFINITY); 3];
    for (index, key) in layout.keys.iter().enumerate() {
        let score = -0.5 * squared_distance(x, y, key.frame, inv_x, inv_y);
        if let Some(slot) = top.iter().position(|&(prior, ll)| prior == usize::MAX || score > ll) {
            top[slot..].rotate_right(1);
            top[slot] = (index, score);
        }
    }
    let max = top[0].1;
    if !max.is_finite() {
        return Some(vec![(top[0].0, 1.0)]);
    }
    let exps = top.map(|(_, score)| (score - max).exp());
    let sum: f64 = exps[..count].iter().sum();
    let mut candidates: Vec<_> = top[..count].iter().zip(exps)
        .map(|(&(index, _), e)| (index, (e / sum) as f32))
        .filter(|&(_, probability)| probability > 0.0)
        .collect();
    // Swift Key2TextSoftKey normalizes again after conversion to Float.
    let rounded_sum: f64 = candidates.iter().map(|&(_, p)| f64::from(p)).sum();
    for (_, probability) in &mut candidates {
        *probability = (f64::from(*probability) / rounded_sum) as f32;
    }
    Some(candidates)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_zone_bypasses_non_finite_coordinates() {
        let frames = [(160.0, 60.0), (200.0, 60.0), (160.0, 100.0), (200.0, 100.0)]
            .map(|(x, y)| Rect { x, y, width: 40.0, height: 40.0 });
        let layout = KeyLayout::new(&frames, 420.0).unwrap();
        let snapshot = TwoZoneSnapshot {
            left_dx: -0.25,
            left_dy: 0.13,
            left_count: 4,
            right_dx: 0.21,
            right_dy: -0.18,
            right_count: 8,
        };
        for (x, y) in [(200.0, f64::NAN), (f64::NAN, 100.0)] {
            let raw = resolve(x, y, &layout, Calibration::None, true, false).unwrap();
            let two_zone = resolve(x, y, &layout, Calibration::TwoZone(snapshot), true, false).unwrap();
            assert_eq!(two_zone, raw, "tap ({x}, {y})");
        }
    }
}
