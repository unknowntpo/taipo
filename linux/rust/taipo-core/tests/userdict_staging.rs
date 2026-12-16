//! Personal dictionary saves through an exclusive new temp file (audit 7817da1 P1-6): a symlink
//! planted at the old predictable staging name is never written through.

use std::os::unix::fs::PermissionsExt;
use taipo_core::userdict::UserDict;

#[test]
fn save_never_writes_through_a_planted_symlink() {
    let base = std::env::temp_dir().join(format!("taipo-ud-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let dir = base.join("taipo");
    std::fs::create_dir_all(&dir).unwrap();
    let victim = base.join("victim.txt");
    std::fs::write(&victim, "keep me").unwrap();
    // The old code staged at .user.json.<pid>.tmp with create + truncate.
    std::os::unix::fs::symlink(&victim, dir.join(format!(".user.json.{}.tmp", std::process::id()))).unwrap();
    let path = dir.join("user.json");
    let mut ud = UserDict::open(path.clone());
    ud.record("su3cl3", "你好").unwrap();
    assert_eq!(std::fs::read_to_string(&victim).unwrap(), "keep me");
    let meta = std::fs::symlink_metadata(&path).unwrap();
    assert!(meta.file_type().is_file(), "user.json is a regular file");
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    assert!(std::fs::read_to_string(&path).unwrap().contains("你好"));
    // No staging file is left behind.
    let left: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).filter(|n| n.ends_with(".tmp") && !n.starts_with(&format!(".user.json.{}.tmp", std::process::id()))).collect();
    assert!(left.is_empty(), "{left:?}");
    let _ = std::fs::remove_dir_all(&base);
}
