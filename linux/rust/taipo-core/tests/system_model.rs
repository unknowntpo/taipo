//! Bundled typing model lookup (paths::k2t_pack): the user's own pack wins, then the bundled
//! `taipo-typing.tpk` (TAIPO_SYSTEM_MODEL_DIR, else <root>/../../share/taipo/models). One test
//! function, because it changes process-wide environment variables.

use std::fs;
use taipo_core::paths;

#[test]
fn bundled_model_is_found_when_no_user_pack_exists() {
    let t = std::env::temp_dir().join(format!("taipo-sysmodel-{}", std::process::id()));
    let _ = fs::remove_dir_all(&t);
    let root = t.join("usr/lib/taipo");
    let share = t.join("usr/share/taipo/models");
    let data = t.join("data");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&share).unwrap();
    std::env::remove_var("TAIPO_K2T_PACK");
    std::env::remove_var("TAIPO_SYSTEM_MODEL_DIR");
    std::env::set_var("XDG_DATA_HOME", &data);

    // Nothing anywhere (the real /usr/share copy is hidden by an empty override dir).
    std::env::set_var("TAIPO_SYSTEM_MODEL_DIR", t.join("empty"));
    assert_eq!(paths::k2t_pack(&root, "int8_lmfp32"), None);

    // Bundled copy next to the install root (/usr/lib/taipo -> /usr/share/taipo/models).
    std::env::remove_var("TAIPO_SYSTEM_MODEL_DIR");
    fs::write(share.join(paths::BUNDLED_PACK), b"TPK1").unwrap();
    let got = paths::k2t_pack(&root, "int8_lmfp32").unwrap();
    assert!(got.ends_with("share/taipo/models/taipo-typing.tpk"), "{got:?}");

    // TAIPO_SYSTEM_MODEL_DIR overrides the bundled location.
    let alt = t.join("alt");
    fs::create_dir_all(&alt).unwrap();
    fs::write(alt.join(paths::BUNDLED_PACK), b"TPK1").unwrap();
    std::env::set_var("TAIPO_SYSTEM_MODEL_DIR", &alt);
    assert_eq!(paths::k2t_pack(&root, "int8").unwrap(), alt.join(paths::BUNDLED_PACK));

    // A user pack in ~/.local/share/taipo/k2t/ wins over the bundled one, for any variant.
    fs::create_dir_all(data.join("taipo/k2t")).unwrap();
    fs::write(data.join("taipo/k2t/k2t-v42-int8.tpk"), b"TPK1").unwrap();
    assert_eq!(paths::k2t_pack(&root, "int8_lmfp32").unwrap(), data.join("taipo/k2t/k2t-v42-int8.tpk"));

    // Empty values count as unset (paths.py / setup_cli.py parity): no empty path to open.
    std::env::set_var("TAIPO_K2T_PACK", "");
    std::env::set_var("TAIPO_SYSTEM_MODEL_DIR", "");
    assert_eq!(paths::k2t_pack(&root, "int8").unwrap(), data.join("taipo/k2t/k2t-v42-int8.tpk"));
    fs::remove_file(data.join("taipo/k2t/k2t-v42-int8.tpk")).unwrap();
    let got = paths::k2t_pack(&root, "int8").unwrap();
    assert!(got.ends_with("share/taipo/models/taipo-typing.tpk"), "{got:?}");
    std::env::set_var("TAIPO_LEXICON", "");
    assert_ne!(paths::lexicon(&root), Some(std::path::PathBuf::new()));
    std::env::remove_var("TAIPO_LEXICON");
    fs::write(data.join("taipo/k2t/k2t-v42-int8.tpk"), b"TPK1").unwrap();
    std::env::set_var("TAIPO_SYSTEM_MODEL_DIR", &alt);

    // TAIPO_K2T_PACK wins over everything.
    std::env::set_var("TAIPO_K2T_PACK", "/x.tpk");
    assert_eq!(paths::k2t_pack(&root, "int8").unwrap(), std::path::PathBuf::from("/x.tpk"));
    std::env::remove_var("TAIPO_K2T_PACK");
    std::env::remove_var("TAIPO_SYSTEM_MODEL_DIR");
    fs::remove_dir_all(&t).unwrap();
}
