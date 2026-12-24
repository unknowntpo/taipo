#[cfg(feature = "apple-modules")]
use std::{collections::BTreeMap, env, fmt::Write, fs, path::PathBuf};

#[cfg(not(feature = "apple-modules"))]
fn main() {}

#[cfg(feature = "apple-modules")]
fn main() {
    use unicode_normalization::UnicodeNormalization;
    let source = "../../../Sources/TaipoCore/Resources/zh.tsv";
    println!("cargo:rerun-if-changed={source}");
    let data = fs::read_to_string(source).expect("read bundled Zhuyin lexicon");
    let mut total = 0.0_f64;
    let mut syllables = BTreeMap::<&str, Vec<(char, f32)>>::new();
    for line in data.lines() {
        let mut fields = line.split('\t');
        let keys = fields.next().unwrap();
        let text = fields.next().unwrap();
        let count: u64 = fields.next().unwrap().parse().unwrap();
        let weight = count as f64 + 1.0;
        total += weight;
        let mut chars = text.chars();
        let (Some(ch), None) = (chars.next(), chars.next()) else { continue };
        if keys.len() <= 4 && keys.bytes().position(is_tone) == keys.len().checked_sub(1) {
            syllables.entry(keys).or_default().push((ch, weight.ln() as f32));
        }
    }
    let offset = -(total.ln() as f32);
    let mut readings = BTreeMap::<char, Vec<(usize, f32)>>::new();
    let mut output = String::from("static SYLLABLES: &[(&str, &[(char, f32)])] = &[\n");
    for (index, (keys, mut entries)) in syllables.into_iter().enumerate() {
        entries.iter_mut().for_each(|(_, score)| *score += offset);
        entries.sort_by(|a, b| b.1.total_cmp(&a.1));
        writeln!(output, "({keys:?}, &[").unwrap();
        for (ch, score) in entries {
            writeln!(output, "({ch:?}, {score:?}),").unwrap();
            let mut canonical = std::iter::once(ch).nfc();
            let scalar = canonical.next().expect("a scalar normalizes to nonempty text");
            assert!(canonical.next().is_none(), "{ch} normalizes to multiple scalars");
            readings.entry(scalar).or_default().push((index, score));
        }
        output.push_str("]),\n");
    }
    output.push_str("];\nstatic READINGS: &[(char, &[u16])] = &[\n");
    for (ch, mut entries) in readings {
        entries.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
        let indices: Vec<_> = entries.iter().map(|&(index, _)| index).collect();
        writeln!(output, "({ch:?}, &{indices:?}),").unwrap();
    }
    output.push_str("];\n");
    fs::write(PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("zhuyin.rs"), output).unwrap();
}

#[cfg(feature = "apple-modules")]
fn is_tone(byte: u8) -> bool {
    b" 3467".contains(&byte)
}
