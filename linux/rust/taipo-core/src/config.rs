//! Settings shared with taipo-settings (`~/.config/taipo/config.json`). Same keys, defaults and
//! normalization as `linux/src/taipo_linux/config.py`.

use serde_json::Value;
use std::path::Path;

#[derive(Clone, Debug, PartialEq)]
pub struct Config {
    pub variant: String,
    pub orientation: String,
    pub page_size: usize,
    pub shift_toggles_english: bool,
    pub learning: bool,
    pub voice_enabled: bool,
    pub voice_hotkey: String,
    pub voice_hold_ms: u64,
    pub voice_provider: String,
    /// Review / selection mode keys h/l/j/k and Tab (macOS 「改字模式啟用 Vim 鍵位」). Off by default.
    pub vim_mode: bool,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            variant: "int8_lmfp32".into(),
            orientation: "vertical".into(),
            page_size: 9,
            shift_toggles_english: true,
            learning: true,
            voice_enabled: false,
            voice_hotkey: "Shift_R".into(),
            voice_hold_ms: 350,
            voice_provider: "auto".into(),
            vim_mode: false,
        }
    }
}

impl Config {
    pub fn horizontal(&self) -> bool {
        self.orientation == "horizontal"
    }

    /// Apply one key from JSON; invalid values are ignored (the default stays).
    pub fn set(&mut self, key: &str, v: &Value) -> bool {
        match key {
            "variant" => match v.as_str() {
                Some(s @ ("int8_lmfp32" | "int8")) => self.variant = s.into(),
                _ => return false,
            },
            "orientation" => match v.as_str() {
                Some(s @ ("vertical" | "horizontal")) => self.orientation = s.into(),
                _ => return false,
            },
            "page_size" => match v.as_u64() {
                Some(n @ 1..=9) if v.is_u64() => self.page_size = n as usize,
                _ => return false,
            },
            "shift_toggles_english" | "learning" | "voice_enabled" | "vim_mode" => match v.as_bool() {
                Some(b) => match key {
                    "shift_toggles_english" => self.shift_toggles_english = b,
                    "learning" => self.learning = b,
                    "vim_mode" => self.vim_mode = b,
                    _ => self.voice_enabled = b,
                },
                None => return false,
            },
            "voice_hotkey" => match v.as_str() {
                Some(s @ ("Shift_R" | "Control_R" | "Alt_R")) => self.voice_hotkey = s.into(),
                _ => return false,
            },
            "voice_hold_ms" => match v.as_u64() {
                Some(n @ 150..=2000) => self.voice_hold_ms = n,
                _ => return false,
            },
            "voice_provider" => match v.as_str() {
                Some(s @ ("auto" | "cpu" | "cuda")) => self.voice_provider = s.into(),
                _ => return false,
            },
            _ => return false,
        }
        true
    }

    pub fn load(path: &Path) -> Config {
        let mut c = Config::default();
        if let Ok(text) = std::fs::read_to_string(path) {
            if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(&text) {
                for (k, v) in m.iter() {
                    c.set(k, v);
                }
            }
        }
        c
    }
}

/// Re-reads the file only when its mtime or size changed.
pub struct Watcher {
    pub path: std::path::PathBuf,
    stamp: Option<(std::time::SystemTime, u64)>,
}

impl Watcher {
    pub fn new(path: std::path::PathBuf) -> Self {
        Watcher { path, stamp: None }
    }
    pub fn poll(&mut self) -> Option<Config> {
        let st = std::fs::metadata(&self.path).ok().and_then(|m| Some((m.modified().ok()?, m.len())));
        if self.stamp.is_some() && st == self.stamp {
            return None;
        }
        self.stamp = st;
        Some(Config::load(&self.path))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Same rules as config.py: JSON true/false and floats are not integers; damaged files give defaults.
    #[test]
    fn rejects_bool_and_float_as_int_like_config_py() {
        let d = Config::default();
        for bad in [json!(true), json!(false), json!(5.0), json!("5"), json!(0), json!(10)] {
            let mut c = Config::default();
            assert!(!c.set("page_size", &bad), "{bad}");
            assert_eq!(c.page_size, d.page_size);
        }
        for bad in [json!(true), json!(400.0)] {
            let mut c = Config::default();
            assert!(!c.set("voice_hold_ms", &bad), "{bad}");
            assert_eq!(c.voice_hold_ms, d.voice_hold_ms);
        }
        let mut c = Config::default();
        assert!(c.set("page_size", &json!(5)) && c.page_size == 5);
        assert!(!c.set("learning", &json!(0)) && c.learning);
        assert!(!d.vim_mode, "Vim keys are off by default");
        assert!(!c.set("vim_mode", &json!(1)) && !c.vim_mode);
        assert!(c.set("vim_mode", &json!(true)) && c.vim_mode);
    }

    #[test]
    fn damaged_file_gives_defaults() {
        let dir = std::env::temp_dir().join(format!("taipo-config-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("config.json");
        for raw in [&b"{"[..], b"{\"page_size\": 5", b"\xff\xfe{}", b"[1, 2]", b"null", b""] {
            std::fs::write(&f, raw).unwrap();
            assert_eq!(Config::load(&f), Config::default());
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
