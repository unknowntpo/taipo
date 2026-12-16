//! Dot-product kernels. Weights: int8 per-row, q4 per-32-group, or f32. Activations: f32, quantized
//! per row to int8 for the int8/q4 paths. AVX2 is detected at runtime; the scalar path is the
//! reference (and what runs on the arm64 dev Mac).

use super::pack::{Kind, Mat};
use super::pool::Pool;

/// Activation rows (n × cols) with a lazily built int8 copy.
pub struct Act<'a> {
    pub x: &'a [f32],
    pub n: usize,
    pub cols: usize,
    q: Vec<i8>,
    u: Vec<u8>, // q + 128, for vpdpbusd (u8 × i8)
    s: Vec<f32>,
}

impl<'a> Act<'a> {
    pub fn new(x: &'a [f32], cols: usize) -> Self {
        Act { x, n: x.len() / cols, cols, q: Vec::new(), u: Vec::new(), s: Vec::new() }
    }
    fn ensure_q(&mut self) {
        if !self.q.is_empty() {
            return;
        }
        self.q = vec![0; self.x.len()];
        self.s = vec![0.0; self.n];
        for r in 0..self.n {
            let row = &self.x[r * self.cols..(r + 1) * self.cols];
            let m = row.iter().fold(0f32, |m, v| m.max(v.abs()));
            let s = if m > 0.0 { m / 127.0 } else { 1.0 };
            let inv = 1.0 / s;
            for (q, v) in self.q[r * self.cols..(r + 1) * self.cols].iter_mut().zip(row) {
                *q = (v * inv).round().clamp(-127.0, 127.0) as i8;
            }
            self.s[r] = s;
        }
        if has_vnni() {
            self.u = self.q.iter().map(|&v| (v as u8) ^ 0x80).collect();
        }
    }
}

/// out[n][rows] = act[n][cols] · W[rows][cols]ᵀ (+ nothing). Rows are split across the pool.
pub fn matmul(pool: &Pool, w: &Mat, act: &mut Act, out: &mut [f32]) {
    assert_eq!(act.cols, w.cols);
    assert_eq!(out.len(), act.n * w.rows);
    if w.kind != Kind::F32 {
        act.ensure_q();
    }
    let a = &*act;
    let rows = w.rows;
    let out_ptr = SendPtr(out.as_mut_ptr());
    let avx2 = has_avx2();
    #[cfg(target_arch = "x86_64")]
    if w.kind == Kind::I8 && has_vnni() && a.cols % 32 == 0 {
        hit(VNNI);
        pool.run(rows, &|r0: usize, r1: usize| {
            let op = &out_ptr;
            unsafe { x86::rows_i8_vnni(a, w, r0, r1, op.0) }
        });
        return;
    }
    pool.run(rows, &|r0: usize, r1: usize| {
        let op = &out_ptr;
        for r in r0..r1 {
            for i in 0..a.n {
                let v = match w.kind {
                    Kind::F32 => dot_f32(&a.x[i * a.cols..(i + 1) * a.cols], w.f32_row(r), avx2),
                    Kind::I8 => {
                        dot_i8(&a.q[i * a.cols..(i + 1) * a.cols], w.i8_row(r), avx2) as f32 * a.s[i] * w.row_scales(r)[0]
                    }
                    Kind::Q4 => dot_q4(&a.q[i * a.cols..(i + 1) * a.cols], w.q4_row(r), w.row_scales(r), avx2) * a.s[i],
                };
                // SAFETY: each (i, r) cell is written by exactly one worker (rows are disjoint).
                unsafe { *op.0.add(i * rows + r) = v };
            }
        }
    });
}

// Test builds count the kernel branch each call really took; the two kernel tests print the counts as
// `branch_hits: scalar=N avx2=N vnni=N` for scripts/ci_matrix.py simd (Spec 019 G40). Release builds
// compile hit() to nothing.
const SCALAR: usize = 0;
#[cfg(target_arch = "x86_64")]
const AVX2: usize = 1;
#[cfg(target_arch = "x86_64")]
const VNNI: usize = 2;
#[cfg(test)]
static HITS: [std::sync::atomic::AtomicU64; 3] =
    [std::sync::atomic::AtomicU64::new(0), std::sync::atomic::AtomicU64::new(0), std::sync::atomic::AtomicU64::new(0)];

#[inline(always)]
fn hit(_branch: usize) {
    #[cfg(test)]
    HITS[_branch].fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

struct SendPtr(*mut f32);
unsafe impl Sync for SendPtr {}
unsafe impl Send for SendPtr {}

pub fn has_vnni() -> bool {
    #[cfg(target_arch = "x86_64")]
    {
        use std::sync::OnceLock;
        static F: OnceLock<bool> = OnceLock::new();
        *F.get_or_init(|| has_avx2() && std::env::var("TAIPO_K2T_NO_VNNI").is_err() && is_x86_feature_detected!("avxvnni"))
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        false
    }
}

pub fn has_avx2() -> bool {
    #[cfg(target_arch = "x86_64")]
    {
        use std::sync::OnceLock;
        static F: OnceLock<bool> = OnceLock::new();
        *F.get_or_init(|| {
            std::env::var("TAIPO_K2T_SCALAR").is_err() && is_x86_feature_detected!("avx2") && is_x86_feature_detected!("fma")
        })
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        false
    }
}

#[inline]
pub fn dot_f32(a: &[f32], b: &[f32], avx2: bool) -> f32 {
    #[cfg(target_arch = "x86_64")]
    if avx2 {
        hit(AVX2);
        return unsafe { x86::dot_f32(a, b) };
    }
    let _ = avx2;
    hit(SCALAR);
    let mut acc = [0f32; 8];
    let n8 = a.len() / 8 * 8;
    for i in (0..n8).step_by(8) {
        for j in 0..8 {
            acc[j] += a[i + j] * b[i + j];
        }
    }
    let mut s: f32 = acc.iter().sum();
    for i in n8..a.len() {
        s += a[i] * b[i];
    }
    s
}

#[inline]
pub fn dot_i8(a: &[i8], b: &[i8], avx2: bool) -> i32 {
    #[cfg(target_arch = "x86_64")]
    if avx2 && a.len() % 32 == 0 {
        hit(AVX2);
        return unsafe { x86::dot_i8(a, b) };
    }
    let _ = avx2;
    hit(SCALAR);
    a.iter().zip(b).map(|(&x, &y)| x as i32 * y as i32).sum()
}

#[inline]
pub fn dot_q4(a: &[i8], q: &[u8], scales: &[f32], avx2: bool) -> f32 {
    #[cfg(target_arch = "x86_64")]
    if avx2 {
        hit(AVX2);
        return unsafe { x86::dot_q4(a, q, scales) };
    }
    let _ = avx2;
    hit(SCALAR);
    let mut s = 0f32;
    for (g, sc) in scales.iter().enumerate() {
        let mut acc = 0i32;
        for j in 0..16 {
            let b = q[g * 16 + j];
            acc += a[g * 32 + j] as i32 * ((b & 15) as i32 - 8);
            acc += a[g * 32 + j + 16] as i32 * ((b >> 4) as i32 - 8);
        }
        s += acc as f32 * sc;
    }
    s
}

#[cfg(target_arch = "x86_64")]
mod x86 {
    use super::super::pack::Mat;
    use super::Act;
    use std::arch::x86_64::*;

    /// Rows r0..r1 of out[i][r] = Σ q_i·w_r · s_i · ws_r, via vpdpbusd on u = q + 128:
    /// Σ u·w = Σ q·w + 128·Σ w. Four activation rows share each weight load.
    #[target_feature(enable = "avx2,fma,avxvnni")]
    pub unsafe fn rows_i8_vnni(a: &Act, w: &Mat, r0: usize, r1: usize, out: *mut f32) {
        let (n, cols, ld) = (a.n, a.cols, w.rows);
        let u = a.u.as_ptr();
        for r in r0..r1 {
            let wr = w.i8_row(r).as_ptr();
            let ws = w.row_scales(r)[0];
            let corr = 128 * w.rowsum[r];
            let mut i = 0;
            while i + 4 <= n {
                let (mut c0, mut c1, mut c2, mut c3) = (_mm256_setzero_si256(), _mm256_setzero_si256(), _mm256_setzero_si256(), _mm256_setzero_si256());
                let (p0, p1, p2, p3) = (u.add(i * cols), u.add((i + 1) * cols), u.add((i + 2) * cols), u.add((i + 3) * cols));
                let mut c = 0;
                while c < cols {
                    let wv = _mm256_loadu_si256(wr.add(c) as *const __m256i);
                    c0 = _mm256_dpbusd_avx_epi32(c0, _mm256_loadu_si256(p0.add(c) as *const __m256i), wv);
                    c1 = _mm256_dpbusd_avx_epi32(c1, _mm256_loadu_si256(p1.add(c) as *const __m256i), wv);
                    c2 = _mm256_dpbusd_avx_epi32(c2, _mm256_loadu_si256(p2.add(c) as *const __m256i), wv);
                    c3 = _mm256_dpbusd_avx_epi32(c3, _mm256_loadu_si256(p3.add(c) as *const __m256i), wv);
                    c += 32;
                }
                for (j, acc) in [c0, c1, c2, c3].into_iter().enumerate() {
                    *out.add((i + j) * ld + r) = (hsum_epi32(acc) - corr) as f32 * a.s[i + j] * ws;
                }
                i += 4;
            }
            while i < n {
                let p = u.add(i * cols);
                let mut acc = _mm256_setzero_si256();
                let mut c = 0;
                while c < cols {
                    acc = _mm256_dpbusd_avx_epi32(acc, _mm256_loadu_si256(p.add(c) as *const __m256i), _mm256_loadu_si256(wr.add(c) as *const __m256i));
                    c += 32;
                }
                *out.add(i * ld + r) = (hsum_epi32(acc) - corr) as f32 * a.s[i] * ws;
                i += 1;
            }
        }
    }

    #[target_feature(enable = "avx2,fma")]
    unsafe fn hsum_ps(v: __m256) -> f32 {
        let lo = _mm256_castps256_ps128(v);
        let hi = _mm256_extractf128_ps(v, 1);
        let s = _mm_add_ps(lo, hi);
        let s = _mm_add_ps(s, _mm_movehl_ps(s, s));
        let s = _mm_add_ss(s, _mm_shuffle_ps(s, s, 1));
        _mm_cvtss_f32(s)
    }

    #[target_feature(enable = "avx2,fma")]
    pub unsafe fn dot_f32(a: &[f32], b: &[f32]) -> f32 {
        let n = a.len();
        let (mut a0, mut a1) = (_mm256_setzero_ps(), _mm256_setzero_ps());
        let mut i = 0;
        while i + 16 <= n {
            a0 = _mm256_fmadd_ps(_mm256_loadu_ps(a.as_ptr().add(i)), _mm256_loadu_ps(b.as_ptr().add(i)), a0);
            a1 = _mm256_fmadd_ps(_mm256_loadu_ps(a.as_ptr().add(i + 8)), _mm256_loadu_ps(b.as_ptr().add(i + 8)), a1);
            i += 16;
        }
        while i + 8 <= n {
            a0 = _mm256_fmadd_ps(_mm256_loadu_ps(a.as_ptr().add(i)), _mm256_loadu_ps(b.as_ptr().add(i)), a0);
            i += 8;
        }
        let mut s = hsum_ps(_mm256_add_ps(a0, a1));
        while i < n {
            s += a[i] * b[i];
            i += 1;
        }
        s
    }

    /// Σ a·b for 32 int8 lanes as 8 × i32 (a, b in [-127, 127], so maddubs cannot saturate).
    #[target_feature(enable = "avx2,fma")]
    #[inline]
    unsafe fn madd32(a: __m256i, b: __m256i) -> __m256i {
        let ax = _mm256_sign_epi8(a, a);
        let sb = _mm256_sign_epi8(b, a);
        _mm256_madd_epi16(_mm256_maddubs_epi16(ax, sb), _mm256_set1_epi16(1))
    }

    #[target_feature(enable = "avx2,fma")]
    unsafe fn hsum_epi32(v: __m256i) -> i32 {
        let s = _mm_add_epi32(_mm256_castsi256_si128(v), _mm256_extracti128_si256(v, 1));
        let s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0b01_00_11_10));
        let s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0b10_11_00_01));
        _mm_cvtsi128_si32(s)
    }

    #[target_feature(enable = "avx2,fma")]
    pub unsafe fn dot_i8(a: &[i8], b: &[i8]) -> i32 {
        let (mut s0, mut s1) = (_mm256_setzero_si256(), _mm256_setzero_si256());
        let n = a.len();
        let mut i = 0;
        while i + 64 <= n {
            let x0 = _mm256_loadu_si256(a.as_ptr().add(i) as *const __m256i);
            let y0 = _mm256_loadu_si256(b.as_ptr().add(i) as *const __m256i);
            let x1 = _mm256_loadu_si256(a.as_ptr().add(i + 32) as *const __m256i);
            let y1 = _mm256_loadu_si256(b.as_ptr().add(i + 32) as *const __m256i);
            s0 = _mm256_add_epi32(s0, madd32(x0, y0));
            s1 = _mm256_add_epi32(s1, madd32(x1, y1));
            i += 64;
        }
        while i + 32 <= n {
            let x0 = _mm256_loadu_si256(a.as_ptr().add(i) as *const __m256i);
            let y0 = _mm256_loadu_si256(b.as_ptr().add(i) as *const __m256i);
            s0 = _mm256_add_epi32(s0, madd32(x0, y0));
            i += 32;
        }
        hsum_epi32(_mm256_add_epi32(s0, s1))
    }

    #[target_feature(enable = "avx2,fma")]
    pub unsafe fn dot_q4(a: &[i8], q: &[u8], scales: &[f32]) -> f32 {
        let mask = _mm256_set1_epi8(15);
        let eight = _mm256_set1_epi8(8);
        let mut acc = _mm256_setzero_ps();
        for (g, &sc) in scales.iter().enumerate() {
            let raw = _mm_loadu_si128(q.as_ptr().add(g * 16) as *const __m128i);
            let both = _mm256_set_m128i(_mm_srli_epi16(raw, 4), raw);
            let w = _mm256_sub_epi8(_mm256_and_si256(both, mask), eight);
            let x = _mm256_loadu_si256(a.as_ptr().add(g * 32) as *const __m256i);
            let d = _mm256_cvtepi32_ps(madd32(x, w));
            acc = _mm256_fmadd_ps(d, _mm256_set1_ps(sc), acc);
        }
        hsum_ps(acc)
    }
}

// ---------------------------------------------------------------- elementwise
pub fn rms_norm(x: &[f32], w: &[f32], out: &mut [f32]) {
    let d = w.len();
    for (xr, or) in x.chunks(d).zip(out.chunks_mut(d)) {
        let ms = xr.iter().map(|v| v * v).sum::<f32>() / d as f32;
        let inv = 1.0 / (ms + 1e-6).sqrt();
        for ((o, v), g) in or.iter_mut().zip(xr).zip(w) {
            *o = v * inv * g;
        }
    }
}

/// tanh as a 13/6 rational polynomial (same form and coefficients as Eigen's float ptanh; max
/// error ≈ 1 ulp on the clamped range). libm tanhf was ~25% of encoder time on the N150.
#[inline(always)]
fn tanh_fast(x: f32) -> f32 {
    let x = x.clamp(-7.905_311, 7.905_311);
    let x2 = x * x;
    let p = x2 * -2.760_768_5e-16 + 2.000_188e-13;
    let p = x2 * p + -8.604_672e-11;
    let p = x2 * p + 5.122_297e-8;
    let p = x2 * p + 1.485_722_4e-5;
    let p = x2 * p + 6.372_619_3e-4;
    let p = x2 * p + 4.893_524_6e-3;
    let p = x * p;
    let q = x2 * 1.198_258_4e-6 + 1.185_347_1e-4;
    let q = x2 * q + 2.268_434_6e-3;
    let q = x2 * q + 4.893_525e-3;
    p / q
}

pub fn gelu_tanh(x: &mut [f32]) {
    for v in x {
        let u = *v;
        *v = 0.5 * u * (1.0 + tanh_fast(0.797_884_6_f32 * (u + 0.044715 * u * u * u)));
    }
}

pub fn softmax(x: &mut [f32]) {
    let m = x.iter().fold(f32::NEG_INFINITY, |m, &v| m.max(v));
    let mut s = 0.0;
    for v in x.iter_mut() {
        *v = (*v - m).exp();
        s += *v;
    }
    for v in x.iter_mut() {
        *v /= s;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering::Relaxed;

    fn hits() -> [u64; 3] {
        [0, 1, 2].map(|b| HITS[b].load(Relaxed))
    }

    /// The line scripts/ci_matrix.py simd reads (seen with `cargo test -- --show-output`).
    fn print_branch_hits(before: [u64; 3]) {
        let d = hits().iter().zip(before).map(|(a, b)| a - b).collect::<Vec<_>>();
        println!("branch_hits: scalar={} avx2={} vnni={}", d[0], d[1], d[2]);
    }

    /// The int8 matmul (VNNI on the N150, sign-trick AVX2 or scalar elsewhere) against a plain
    /// f64 reference built from the same quantized values, for n = 1, 4 and 5 activation rows.
    #[test]
    fn matmul_i8_matches_reference() {
        let before = hits();
        let (rows, cols) = (70usize, 384usize);
        let q: Vec<i8> = (0..rows * cols).map(|i| ((i * 7919 % 255) as i32 - 127) as i8).collect();
        let sc: Vec<f32> = (0..rows).map(|r| 0.001 + r as f32 * 1e-5).collect();
        let pool = Pool::new(2);
        for n in [1usize, 4, 5] {
            let x: Vec<f32> = (0..n * cols).map(|i| ((i as f32) * 0.37).sin()).collect();
            let w = Mat::test_i8(&q, &sc, rows, cols);
            let mut act = Act::new(&x, cols);
            let mut out = vec![0f32; n * rows];
            matmul(&pool, &w, &mut act, &mut out);
            for i in 0..n {
                for r in 0..rows {
                    let mut acc = 0i64;
                    for c in 0..cols {
                        acc += act.q[i * cols + c] as i64 * q[r * cols + c] as i64;
                    }
                    let want = acc as f64 * act.s[i] as f64 * sc[r] as f64;
                    assert!((out[i * rows + r] as f64 - want).abs() <= want.abs() * 1e-5 + 1e-6, "n={n} i={i} r={r}");
                }
            }
        }
        print_branch_hits(before);
    }

    #[test]
    fn tanh_fast_is_accurate() {
        let mut worst = 0f32;
        for i in -20000..=20000 {
            let x = i as f32 * 0.001;
            worst = worst.max((tanh_fast(x) - x.tanh()).abs());
        }
        assert!(worst < 2e-6, "{worst}");
    }

    #[test]
    fn simd_matches_scalar() {
        let before = hits();
        let a: Vec<i8> = (0..1536).map(|i| ((i * 37 % 255) as i32 - 127) as i8).collect();
        let b: Vec<i8> = (0..1536).map(|i| ((i * 91 % 255) as i32 - 127) as i8).collect();
        let want: i32 = a.iter().zip(&b).map(|(&x, &y)| x as i32 * y as i32).sum();
        assert_eq!(dot_i8(&a, &b, has_avx2()), want);
        let q: Vec<u8> = (0..768).map(|i| (i * 13 % 256) as u8).collect();
        let s: Vec<f32> = (0..48).map(|i| 0.01 + i as f32 * 0.001).collect();
        let r = dot_q4(&a, &q, &s, false);
        assert!((dot_q4(&a, &q, &s, has_avx2()) - r).abs() <= r.abs() * 1e-5 + 1e-3);
        let fa: Vec<f32> = (0..385).map(|i| (i as f32 * 0.37).sin()).collect();
        let fb: Vec<f32> = (0..385).map(|i| (i as f32 * 0.11).cos()).collect();
        let r = dot_f32(&fa, &fb, false);
        assert!((dot_f32(&fa, &fb, has_avx2()) - r).abs() < 1e-3);
        print_branch_hits(before);
    }
}
