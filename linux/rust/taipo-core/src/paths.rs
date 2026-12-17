//! XDG locations, identical to `linux/src/taipo_linux/paths.py`.

use std::env;
use std::path::{Path, PathBuf};

fn home() -> PathBuf {
    env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"))
}

/// A path from the environment; an empty value counts as unset (as in paths.py / setup_cli.py).
fn env_path(var: &str) -> Option<PathBuf> {
    env::var_os(var).filter(|v| !v.is_empty()).map(PathBuf::from)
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

/// File name of the typing model a package bundles (`/usr/share/taipo/models/taipo-typing.tpk`).
pub const BUNDLED_PACK: &str = "taipo-typing.tpk";
/// Where the .deb installs the bundled typing model.
pub const SYSTEM_MODEL_DIR: &str = "/usr/share/taipo/models";

/// The bundled typing model: TAIPO_SYSTEM_MODEL_DIR, else the share dir next to the install root
/// (`<root>/../../share/taipo/models`, so `/usr/lib/taipo` -> `/usr/share/taipo/models` and an
/// `install.sh --prefix DIR` unpack finds its own copy), else /usr/share/taipo/models.
pub fn system_pack(root: &Path) -> Option<PathBuf> {
    if let Some(d) = env_path("TAIPO_SYSTEM_MODEL_DIR") {
        let p = d.join(BUNDLED_PACK);
        return p.is_file().then_some(p);
    }
    [root.join("../../share/taipo/models").join(BUNDLED_PACK), Path::new(SYSTEM_MODEL_DIR).join(BUNDLED_PACK)]
        .into_iter()
        .find(|p| p.is_file())
}

/// Key2Text weight pack for `variant` (config.json `variant`): TAIPO_K2T_PACK, then the user's own
/// pack (<root>/models/k2t-v42-<variant>.tpk, then $XDG_DATA_HOME/taipo/k2t/k2t-v42-<variant>.tpk;
/// when that variant was not converted, the int8 pack), then the bundled model (`system_pack`).
pub fn k2t_pack(root: &Path, variant: &str) -> Option<PathBuf> {
    if let Some(p) = env_path("TAIPO_K2T_PACK") {
        return Some(p);
    }
    [variant, "int8"]
        .iter()
        .flat_map(|v| {
            let name = format!("k2t-v42-{v}.tpk");
            [root.join("models").join(&name), data_dir().join("k2t").join(name)]
        })
        .find(|p| p.is_file())
        .or_else(|| system_pack(root))
}

pub fn lexicon(root: &Path) -> Option<PathBuf> {
    if let Some(p) = env_path("TAIPO_LEXICON") {
        return Some(p);
    }
    [root.join("data").join("zh.tsv"), root.join("..").join("Sources/TaipoCore/Resources/zh.tsv")]
        .into_iter()
        .find(|p| p.is_file())
}
