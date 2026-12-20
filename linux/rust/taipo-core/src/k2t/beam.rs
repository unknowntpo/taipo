//! Candidate scoring and the Beam loop, independent of the network (Spec 070; the Swift side is `Key2TextArgmax` and
//! `decodeBeamIDs` in `Sources/TaipoKey2Text/Key2TextConverter.swift`).

use super::{BANNED, BOS, EOS};
use std::cmp::Ordering;

/// Descending; `0.0` equals `-0.0`. NaN sorts last, so this is a total order and the standard sort cannot panic.
fn desc(a: f64, b: f64) -> Ordering {
    b.partial_cmp(&a).unwrap_or_else(|| a.is_nan().cmp(&b.is_nan()))
}

pub fn norm_score(sum_lp: f64, length: usize, alpha: f64) -> f64 {
    if alpha == 0.0 {
        return sum_lp;
    }
    sum_lp / ((5.0 + length.max(1) as f64) / 6.0).powf(alpha)
}

/// The non-banned logits with their ids.
fn allowed(lg: &[f32]) -> impl Iterator<Item = (usize, f64)> + '_ {
    lg.iter().enumerate().filter(|(i, _)| !BANNED.contains(i)).map(|(i, &v)| (i, v as f64))
}

/// Greedy choice. Ties keep the lowest id; with no logit above -inf the sentence ends (`EOS`).
pub fn argmax_masked(lg: &[f32]) -> usize {
    let mut best = (f64::NEG_INFINITY, EOS as usize);
    for (i, v) in allowed(lg) {
        if v > best.0 {
            best = (v, i);
        }
    }
    best.1
}

/// Log-softmax over entries within 20 of the maximum; the `k` best by (-logit, id). Banned ids and NaN are
/// skipped. Empty when the maximum is not finite.
pub fn topk_logprob(lg: &[f32], k: usize) -> Vec<(u32, f64)> {
    let mut top: Vec<(f64, usize)> = Vec::with_capacity(k.min(lg.len()) + 1);
    for (i, v) in allowed(lg).filter(|(_, v)| !v.is_nan()) {
        if top.len() == k && !top.last().is_some_and(|t| v > t.0) {
            continue; // ties keep the lower id already in the list
        }
        let at = top.iter().position(|&(tv, _)| v > tv).unwrap_or(top.len());
        top.insert(at, (v, i));
        top.truncate(k);
    }
    let Some(m) = top.first().map(|t| t.0).filter(|m| m.is_finite()) else { return Vec::new() };
    let mut z = 0.0;
    for (_, v) in allowed(lg) {
        if v >= m - 20.0 {
            z += (v - m).exp();
        }
    }
    let logz = m + z.ln();
    top.into_iter().map(|(v, i)| (i as u32, v - logz)).collect()
}

/// An unfinished sentence. `parent` is its lane in the previous step.
pub struct Hyp {
    pub tokens: Vec<u32>,
    pub sum: f64,
    pub parent: usize,
}

impl Hyp {
    pub fn last_token(&self) -> u32 {
        self.tokens.last().copied().unwrap_or(BOS)
    }
}

struct Expansion {
    tokens: Vec<u32>,
    sum: f64,
    fin: bool,
    parent: usize,
}

fn sort_completed(c: &mut [(Vec<u32>, f64)]) {
    c.sort_by(|a, b| desc(a.1, b.1).then_with(|| a.0.cmp(&b.0)));
}

/// Beam search with length penalty `alpha`. `step(active, position)` returns `(id, log-prob)` pairs for each active
/// hypothesis, or an error that ends the search (cancellation). The result is sorted by score, then by tokens.
pub fn beam_search<E>(
    beam: usize,
    alpha: f64,
    cache_len: usize,
    mut step: impl FnMut(&[Hyp], usize) -> Result<Vec<Vec<(u32, f64)>>, E>,
) -> Result<Vec<(Vec<u32>, f64)>, E> {
    let mut completed: Vec<(Vec<u32>, f64)> = Vec::new();
    if beam == 0 {
        return Ok(completed);
    }
    let mut active = vec![Hyp { tokens: Vec::new(), sum: 0.0, parent: 0 }];
    for pos in 0..cache_len {
        let mut exps: Vec<Expansion> = Vec::new();
        for (parent, (h, top)) in active.iter().zip(step(&active, pos)?).enumerate() {
            for (tid, lp) in top {
                let mut tokens = h.tokens.clone();
                let fin = tid == EOS;
                if !fin {
                    tokens.push(tid);
                }
                exps.push(Expansion { tokens, sum: h.sum + lp, fin, parent });
            }
        }
        exps.sort_by(|a, b| desc(a.sum, b.sum).then_with(|| b.fin.cmp(&a.fin)).then_with(|| a.tokens.cmp(&b.tokens)));
        active = Vec::new();
        for (rank, e) in exps.into_iter().take(beam.saturating_mul(2)).enumerate() {
            if e.fin {
                // Only an ending that ranks inside the beam counts, so unlikely cut-offs never stop the search.
                if rank < beam {
                    let score = norm_score(e.sum, e.tokens.len() + 1, alpha);
                    completed.push((e.tokens, score));
                }
            } else if active.len() < beam {
                active.push(Hyp { tokens: e.tokens, sum: e.sum, parent: e.parent });
            }
        }
        if completed.len() >= beam {
            sort_completed(&mut completed);
            completed.truncate(beam);
        }
        let Some(best) = active.first() else { break };
        if completed.len() == beam && norm_score(best.sum, (best.tokens.len() + 1).max(pos + 2), alpha) <= completed[beam - 1].1 {
            break;
        }
    }
    if completed.len() < beam {
        for h in active {
            let score = norm_score(h.sum, h.tokens.len(), alpha);
            completed.push((h.tokens, score));
        }
    }
    sort_completed(&mut completed);
    Ok(completed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NAN: f32 = f32::NAN;
    const INF: f32 = f32::INFINITY;

    #[test]
    fn topk_ties_keep_lowest_id_and_mask_specials() {
        let mut lg = vec![0f32; 16];
        lg[0] = 9.0; // banned
        lg[5] = 3.0;
        lg[7] = 3.0;
        lg[2] = 2.0;
        let t = topk_logprob(&lg, 3);
        assert_eq!(t.iter().map(|x| x.0).collect::<Vec<_>>(), vec![5, 7, 2]);
        assert!(t[0].1 < 0.0);
        assert_eq!(argmax_masked(&lg), 5);
    }

    #[test]
    fn topk_survives_bad_logits() {
        assert!(topk_logprob(&[], 4).is_empty());
        assert!(topk_logprob(&[1.0; 8], 0).is_empty());
        assert!(topk_logprob(&[1.0, 1.0], 4).is_empty()); // banned ids only
        assert!(topk_logprob(&[-INF; 8], 4).is_empty());
        assert!(topk_logprob(&[NAN; 8], 4).is_empty());
        assert!(topk_logprob(&[0.0, 0.0, 0.0, 0.0, 0.0, INF], 4).is_empty());
        // A NaN before the best logit must not take a slot.
        let t = topk_logprob(&[0.0, 0.0, NAN, 0.0, 0.0, NAN, 1.0, -INF, 2.0], 2);
        assert_eq!(t.iter().map(|x| x.0).collect::<Vec<_>>(), vec![8, 6]);
        assert!(t.iter().all(|x| x.1.is_finite()));
        // k larger than the vocabulary never returns a banned id.
        assert_eq!(topk_logprob(&[5.0; 7], usize::MAX).iter().map(|x| x.0).collect::<Vec<_>>(), vec![2, 5, 6]);
    }

    #[test]
    fn argmax_ends_the_sentence_without_a_choice() {
        for lg in [vec![], vec![-INF; 8], vec![NAN; 8], vec![3.0, 3.0]] {
            assert_eq!(argmax_masked(&lg), EOS as usize);
        }
    }

    #[test]
    fn length_penalty_matches_python() {
        // _norm(-1.0, 3, 1.2) = -1 / ((5+3)/6)**1.2
        assert!((norm_score(-1.0, 3, 1.2) - (-1.0 / (8.0f64 / 6.0).powf(1.2))).abs() < 1e-15);
        assert_eq!(norm_score(-2.0, 0, 0.0), -2.0);
        assert_eq!(norm_score(-2.0, 0, 1.2), norm_score(-2.0, 1, 1.2));
        assert_eq!(norm_score(f64::NEG_INFINITY, 3, 1.2), f64::NEG_INFINITY);
        assert!(norm_score(f64::NAN, 3, 1.2).is_nan());
    }

    fn run(beam: usize, alpha: f64, len: usize, f: impl Fn(&Hyp, usize) -> Vec<(u32, f64)>) -> Vec<(Vec<u32>, f64)> {
        beam_search::<()>(beam, alpha, len, |a, p| Ok(a.iter().map(|h| f(h, p)).collect())).unwrap()
    }

    #[test]
    fn empty_beams_and_empty_steps() {
        assert!(run(0, 1.2, 8, |_, _| vec![(5, -1.0)]).is_empty());
        assert!(run(4, 1.2, 8, |_, _| vec![]).is_empty());
        assert_eq!(run(4, 1.2, 0, |_, _| vec![]), vec![(vec![], 0.0)]);
        assert!(beam_search::<&str>(4, 1.2, 8, |_, _| Err("cancelled")).is_err());
        // A step that answers for fewer lanes drops the others.
        assert_eq!(run(2, 0.0, 1, |_, _| vec![(5, -1.0), (6, -1.0)]), vec![(vec![5], -1.0), (vec![6], -1.0)]);
    }

    #[test]
    fn ties_order_by_tokens_and_zero_signs_are_equal() {
        let got = run(3, 0.0, 1, |_, _| vec![(9, 0.0), (7, -0.0), (8, 0.0)]);
        assert_eq!(got.iter().map(|x| x.0[0]).collect::<Vec<_>>(), vec![7, 8, 9]);
    }

    #[test]
    fn nan_and_infinite_scores_never_panic() {
        // 8 lanes x 16 entries: long enough for the standard sort to notice an inconsistent order.
        let bad = [f64::NAN, f64::NEG_INFINITY, f64::INFINITY, -1.0, -0.0, 0.0, -2.0];
        for alpha in [0.0, 1.2, -3.0, f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            let got = run(8, alpha, 6, |h, p| (0..16).map(|i| (i + 2, bad[(i as usize * 5 + p + h.tokens.len() * 3) % 7])).collect());
            assert!(!got.is_empty());
        }
        let got = run(2, 0.0, 1, |_, _| vec![(5, f64::NAN), (6, -3.0)]);
        assert_eq!(got[0].0, vec![6]);
    }
}
