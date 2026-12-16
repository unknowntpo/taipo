//! TPK1 weight pack (written by `taipo-models k2t pack` / `linux/src/taipo_linux/k2t_pack.py`), read-only via memmap2.

use memmap2::Mmap;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io;
use std::path::Path;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    F32,
    I8,
    Q4,
}

/// A matrix stored as [rows = out, cols = in]. Slices point into the mmap; every Mat holds an Arc
/// to that mapping, so it can never outlive it. Pack::mat checked size and alignment, and every
/// row accessor checks `r < rows`.
#[derive(Clone)]
pub struct Mat {
    pub kind: Kind,
    pub rows: usize,
    pub cols: usize,
    data: *const u8,
    scale: *const f32,
    /// I8 only: Σ w per row, for the u8-activation (VNNI) correction term.
    pub rowsum: std::sync::Arc<[i32]>,
    _map: Option<Arc<Mmap>>,
}

// SAFETY: the pointers refer to an immutable read-only mapping kept alive by `_map`.
unsafe impl Send for Mat {}
unsafe impl Sync for Mat {}

impl Mat {
    pub fn f32_row(&self, r: usize) -> &[f32] {
        assert!(self.kind == Kind::F32 && r < self.rows, "f32_row {r} of {}", self.rows);
        unsafe { std::slice::from_raw_parts((self.data as *const f32).add(r * self.cols), self.cols) }
    }
    pub fn i8_row(&self, r: usize) -> &[i8] {
        assert!(self.kind == Kind::I8 && r < self.rows, "i8_row {r} of {}", self.rows);
        unsafe { std::slice::from_raw_parts((self.data as *const i8).add(r * self.cols), self.cols) }
    }
    pub fn q4_row(&self, r: usize) -> &[u8] {
        assert!(self.kind == Kind::Q4 && r < self.rows, "q4_row {r} of {}", self.rows);
        unsafe { std::slice::from_raw_parts(self.data.add(r * self.cols / 2), self.cols / 2) }
    }
    /// I8: one scale per row. Q4: cols/32 scales per row.
    pub fn row_scales(&self, r: usize) -> &[f32] {
        assert!(r < self.rows, "row_scales {r} of {}", self.rows);
        match self.kind {
            Kind::I8 => unsafe { std::slice::from_raw_parts(self.scale.add(r), 1) },
            Kind::Q4 => {
                let g = self.cols / 32;
                unsafe { std::slice::from_raw_parts(self.scale.add(r * g), g) }
            }
            Kind::F32 => &[],
        }
    }
    /// Test helper: an int8 matrix over caller-owned buffers (they must outlive the Mat).
    #[cfg(test)]
    pub fn test_i8(q: &[i8], s: &[f32], rows: usize, cols: usize) -> Mat {
        let mut m = Mat { kind: Kind::I8, rows, cols, data: q.as_ptr() as *const u8, scale: s.as_ptr(), rowsum: std::sync::Arc::from(Vec::new()), _map: None };
        assert!(q.len() >= rows * cols && s.len() >= rows);
        m.rowsum = (0..rows).map(|r| m.i8_row(r).iter().map(|&v| v as i32).sum()).collect::<Vec<i32>>().into();
        m
    }

    /// Row `r` dequantized into `out` (embedding lookup).
    pub fn row_to_f32(&self, r: usize, out: &mut [f32]) {
        match self.kind {
            Kind::F32 => out.copy_from_slice(self.f32_row(r)),
            Kind::I8 => {
                let s = self.row_scales(r)[0];
                for (o, &q) in out.iter_mut().zip(self.i8_row(r)) {
                    *o = q as f32 * s;
                }
            }
            Kind::Q4 => {
                let (q, s) = (self.q4_row(r), self.row_scales(r));
                for g in 0..self.cols / 32 {
                    for j in 0..16 {
                        let b = q[g * 16 + j];
                        out[g * 32 + j] = ((b & 15) as f32 - 8.0) * s[g];
                        out[g * 32 + j + 16] = ((b >> 4) as f32 - 8.0) * s[g];
                    }
                }
            }
        }
    }
}

struct Tensor {
    dtype: String,
    shape: Vec<usize>,
    /// Absolute byte range in the mapping, checked to lie inside it.
    start: usize,
    n: usize,
}

pub struct Pack {
    map: Arc<Mmap>,
    pub meta: Value,
    tensors: HashMap<String, Tensor>,
}

fn bad(msg: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg.into())
}

fn elem_size(dtype: &str) -> usize {
    match dtype {
        "f32" | "u32" | "i32" => 4,
        _ => 1,
    }
}

impl Pack {
    pub fn open(path: &Path) -> io::Result<Pack> {
        let f = File::open(path)?;
        // SAFETY: the pack is a build artifact nobody rewrites in place (the converter renames a temp file).
        let map = unsafe { Mmap::map(&f)? };
        Self::from_map(map)
    }

    /// Every header field is checked here, with checked arithmetic, before any typed access:
    /// the byte range of each tensor lies inside the file, 4-byte types are 4-byte aligned, and
    /// nbytes matches dtype × shape. A damaged pack is an Err, never a panic or a wild read.
    fn from_map(map: Mmap) -> io::Result<Pack> {
        if map.len() < 8 || &map[..4] != b"TPK1" || (map.as_ptr() as usize) % 64 != 0 {
            return Err(bad("not a TPK1 pack"));
        }
        let hl = u32::from_le_bytes(map[4..8].try_into().unwrap()) as usize;
        let end = 8usize.checked_add(hl).ok_or_else(|| bad("short header"))?;
        let meta: Value = serde_json::from_slice(map.get(8..end).ok_or_else(|| bad("short header"))?)
            .map_err(|e| bad(e.to_string()))?;
        let data_start = end.checked_add(63).ok_or_else(|| bad("short header"))? / 64 * 64;
        let mut tensors = HashMap::new();
        for (k, v) in meta["tensors"].as_object().ok_or_else(|| bad("no tensors"))? {
            let num = |f: &str| v[f].as_u64().and_then(|x| usize::try_from(x).ok()).ok_or_else(|| bad(format!("tensor {k}: bad {f}")));
            let dtype = v["dtype"].as_str().ok_or_else(|| bad(format!("tensor {k}: no dtype")))?.to_string();
            let shape = v["shape"]
                .as_array()
                .ok_or_else(|| bad(format!("tensor {k}: no shape")))?
                .iter()
                .map(|x| x.as_u64().and_then(|x| usize::try_from(x).ok()))
                .collect::<Option<Vec<usize>>>()
                .ok_or_else(|| bad(format!("tensor {k}: bad shape")))?;
            let (off, n) = (num("offset")?, num("nbytes")?);
            let start = data_start.checked_add(off).ok_or_else(|| bad(format!("tensor {k} out of range")))?;
            if start.checked_add(n).map_or(true, |e| e > map.len()) {
                return Err(bad(format!("tensor {k} out of range")));
            }
            let es = elem_size(&dtype);
            if start % es != 0 || n % es != 0 {
                return Err(bad(format!("tensor {k}: unaligned for {dtype}")));
            }
            let elems = shape.iter().try_fold(1usize, |a, &x| a.checked_mul(x)).ok_or_else(|| bad(format!("tensor {k}: shape overflow")))?;
            // q4 rows store two values per byte; its shape is in bytes, like u8/i8.
            if elems.checked_mul(es) != Some(n) {
                return Err(bad(format!("tensor {k}: nbytes {n} != {dtype} × {shape:?}")));
            }
            tensors.insert(k.clone(), Tensor { dtype, shape, start, n });
        }
        Ok(Pack { map: Arc::new(map), meta, tensors })
    }

    fn raw(&self, name: &str) -> io::Result<(&Tensor, *const u8)> {
        let t = self.tensors.get(name).ok_or_else(|| bad(format!("missing tensor {name}")))?;
        // SAFETY: start + n was checked against the mapping length in from_map.
        Ok((t, unsafe { self.map.as_ptr().add(t.start) }))
    }

    pub fn f32s(&self, name: &str) -> io::Result<&[f32]> {
        let (t, p) = self.raw(name)?;
        if t.dtype != "f32" {
            return Err(bad(format!("{name}: want f32, got {}", t.dtype)));
        }
        // SAFETY: in range, 4-byte aligned (mapping is page-aligned, start % 4 == 0) and n % 4 == 0.
        Ok(unsafe { std::slice::from_raw_parts(p as *const f32, t.n / 4) })
    }

    pub fn bytes(&self, name: &str) -> io::Result<&[u8]> {
        let (t, p) = self.raw(name)?;
        Ok(unsafe { std::slice::from_raw_parts(p, t.n) })
    }

    pub fn u32s(&self, name: &str) -> io::Result<&[u32]> {
        let (t, p) = self.raw(name)?;
        if t.dtype != "u32" {
            return Err(bad(format!("{name}: want u32")));
        }
        // SAFETY: as f32s.
        Ok(unsafe { std::slice::from_raw_parts(p as *const u32, t.n / 4) })
    }

    pub fn mat(&self, name: &str) -> io::Result<Mat> {
        let (t, p) = self.raw(name)?;
        let kind = match t.dtype.as_str() {
            "f32" => Kind::F32,
            "i8" => Kind::I8,
            "q4" => Kind::Q4,
            dt => return Err(bad(format!("{name}: not a matrix ({dt})"))),
        };
        if t.shape.len() != 2 {
            return Err(bad(format!("{name}: not 2-D")));
        }
        let rows = t.shape[0];
        let cols = if kind == Kind::Q4 { t.shape[1].checked_mul(2) } else { Some(t.shape[1]) }.ok_or_else(|| bad(format!("{name}: cols")))?;
        let want = match kind {
            Kind::F32 => rows.checked_mul(cols).and_then(|x| x.checked_mul(4)),
            Kind::I8 => rows.checked_mul(cols),
            Kind::Q4 => rows.checked_mul(cols / 2),
        };
        if want != Some(t.n) || rows == 0 || cols == 0 || (kind == Kind::Q4 && cols % 32 != 0) {
            return Err(bad(format!("{name}: size {} != {want:?}", t.n)));
        }
        let scale = if kind == Kind::F32 {
            std::ptr::null()
        } else {
            let s = self.f32s(&format!("{name}.scale"))?;
            let ns = if kind == Kind::I8 { rows } else { rows * (cols / 32) };
            if s.len() != ns {
                return Err(bad(format!("{name}.scale: {} != {ns}", s.len())));
            }
            s.as_ptr()
        };
        let mut m = Mat { kind, rows, cols, data: p, scale, rowsum: std::sync::Arc::from(Vec::new()), _map: Some(self.map.clone()) };
        if kind == Kind::I8 {
            m.rowsum = (0..rows).map(|r| m.i8_row(r).iter().map(|&v| v as i32).sum()).collect::<Vec<i32>>().into();
        }
        Ok(m)
    }

    /// Resident bytes are what the kernels touch; this is the mapped size.
    pub fn len(&self) -> usize {
        self.map.len()
    }
}
