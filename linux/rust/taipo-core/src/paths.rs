//! XDG locations, identical to `linux/src/taipo_linux/paths.py`.

use std::env;
use std::path::{Path, PathBuf};

fn home() -> PathBuf {
    env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn xdg(var: &str, default: &str) -> PathBuf {
    match env::var_os(var) {
        Some(v) if Path::new(&v).is_absolute() => PathBuf::from(v),
        _ => home().join(default),
    }
}

pub fn config_file() -> PathBuf {
    xdg("XDG_CONFIG_HOME", ".config").join("taipo").join("config.json")
}
pub fn data_dir() -> PathBuf {
    xdg("XDG_DATA_HOME", ".local/share").join("taipo")
}
pub fn user_dict_file() -> PathBuf {
    data_dir().join("user.json")
}
pub fn log_file() -> PathBuf {
    xdg("XDG_STATE_HOME", ".local/state").join("taipo").join("commits.jsonl")
}
pub fn voice_model_dir() -> PathBuf {
    data_dir().join("models").join("qwen3-asr-0.6b-int8")
}

/// Key2Text weight pack for `variant` (config.json `variant`): TAIPO_K2T_PACK, then
/// <root>/models/k2t-v42-<variant>.tpk, then $XDG_DATA_HOME/taipo/k2t/k2t-v42-<variant>.tpk; when
/// that variant was not converted, the int8 pack (the native default: 42 MB peak, best parity).
pub fn k2t_pack(root: &Path, variant: &str) -> Option<PathBuf> {
    if let Some(p) = env::var_os("TAIPO_K2T_PACK") {
        return Some(PathBuf::from(p));
    }
    [variant, "int8"]
        .iter()
        .flat_map(|v| {
            let name = format!("k2t-v42-{v}.tpk");
            [root.join("models").join(&name), data_dir().join("k2t").join(name)]
        })
        .find(|p| p.is_file())
}

pub fn lexicon(root: &Path) -> Option<PathBuf> {
    if let Some(p) = env::var_os("TAIPO_LEXICON") {
        return Some(PathBuf::from(p));
    }
    [root.join("data").join("zh.tsv"), root.join("..").join("Sources/TaipoCore/Resources/zh.tsv")]
        .into_iter()
        .find(|p| p.is_file())
}
