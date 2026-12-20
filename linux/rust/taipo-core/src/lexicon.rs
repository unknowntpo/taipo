//! Single-syllable homophones from the public Zhuyin table (zh.tsv: keys<TAB>text<TAB>freq).
//! Only one-character rows are kept (~1.4k keys, ~14k rows).

use std::collections::HashMap;

const ZHUYIN_KEYS: &[u8] = b"1qaz2wsxedcrfv5tgbyhnujm8ik,9ol.0p;/-6347 ";
const TONE_KEYS: &[u8] = b"6347 ";

#[derive(Default)]
pub struct Homophones {
    table: HashMap<String, Vec<String>>,
}

impl Homophones {
    pub fn parse(text: &str) -> Self {
        Self::from_lines(text.lines().map(String::from))
    }

    /// Streams the file: only one-character rows are kept, so the 2.3 MB zh.tsv is never resident.
    pub fn load(path: &std::path::Path) -> Self {
        use std::io::BufRead;
        match std::fs::File::open(path) {
            Ok(f) => Self::from_lines(std::io::BufReader::new(f).lines().map_while(Result::ok)),
            Err(_) => Self::default(),
        }
    }

    fn from_lines(lines: impl Iterator<Item = String>) -> Self {
        let mut rows: HashMap<String, Vec<(i64, usize, String)>> = HashMap::new();
        for (i, line) in lines.enumerate() {
            let mut p = line.split('\t');
            let (Some(k), Some(t), Some(f), None) = (p.next(), p.next(), p.next(), p.next()) else { continue };
            if t.chars().count() != 1 {
                continue;
            }
            let Ok(freq) = f.trim_end_matches('\r').parse::<i64>() else { continue };
            rows.entry(k.to_string()).or_default().push((-freq, i, t.to_string()));
        }
        let mut table = HashMap::with_capacity(rows.len());
        for (k, mut v) in rows {
            v.sort();
            let mut seen: Vec<String> = Vec::with_capacity(v.len());
            for (_, _, t) in v {
                if !seen.contains(&t) {
                    seen.push(t);
                }
            }
            table.insert(k, seen);
        }
        Homophones { table }
    }

    pub fn is_empty(&self) -> bool {
        self.table.is_empty()
    }

    pub fn shape_ok(keys: &str) -> bool {
        let b = keys.as_bytes();
        if b.is_empty() || !b.iter().all(|c| ZHUYIN_KEYS.contains(c)) {
            return false;
        }
        let tones: Vec<usize> = b.iter().enumerate().filter(|(_, c)| TONE_KEYS.contains(c)).map(|(i, _)| i).collect();
        tones.len() <= 1 && tones.first().map_or(true, |&i| i == b.len() - 1)
    }

    pub fn lookup(&self, keys: &str) -> &[String] {
        if !Self::shape_ok(keys) {
            return &[];
        }
        self.table.get(keys).map(|v| v.as_slice()).unwrap_or(&[])
    }

    pub fn starts_toned_syllable(&self, keys: &str) -> bool {
        keys.len() <= 4 && self.table.keys().any(|k| {
            k.starts_with(keys) && k.as_bytes().last().is_some_and(|c| TONE_KEYS.contains(c))
        })
    }
}
