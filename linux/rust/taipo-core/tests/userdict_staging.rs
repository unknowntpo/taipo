//! Personal dictionary saves through an exclusive new temp file (audit 7817da1 P1-6): a link planted at the old
//! predictable staging name is never written through. Windows lets only some users create symlinks, so there only
//! a hard link is planted. It has no mode bits either.

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use taipo_core::userdict::UserDict;

#[cfg(unix)]
#[test]
fn save_never_writes_through_a_planted_symlink() {
    save_with_a_planted_link("sym", |victim, planted| std::os::unix::fs::symlink(victim, planted));
}

#[test]
fn save_never_writes_through_a_planted_hard_link() {
    save_with_a_planted_link("hard", |victim, planted| std::fs::hard_link(victim, planted));
}

fn save_with_a_planted_link(name: &str, plant: fn(&Path, &Path) -> std::io::Result<()>) {
    let base = std::env::temp_dir().join(format!("taipo-ud-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let dir = base.join("taipo");
    std::fs::create_dir_all(&dir).unwrap();
    let victim = base.join("victim.txt");
    std::fs::write(&victim, "keep me").unwrap();
    // The old code staged at .user.json.<pid>.tmp with create + truncate.
    let planted = dir.join(format!(".user.json.{}.tmp", std::process::id()));
    plant(&victim, &planted).unwrap();
    let path = dir.join("user.json");
    let mut ud = UserDict::open(path.clone());
    ud.record("su3cl3", "你好").unwrap();
    ud.record("ji3", "我").unwrap(); // replaces the file
    assert_eq!(std::fs::read_to_string(&victim).unwrap(), "keep me");
    assert_eq!(std::fs::read_to_string(&planted).unwrap(), "keep me", "the planted name stays");
    std::fs::write(&victim, "changed").unwrap();
    assert_eq!(std::fs::read_to_string(&planted).unwrap(), "changed", "and is still a link to the same file");
    let meta = std::fs::symlink_metadata(&path).unwrap();
    assert!(meta.file_type().is_file(), "user.json is a regular file");
    #[cfg(unix)]
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    let body = std::fs::read_to_string(&path).unwrap();
    assert!(body.contains("你好") && body.contains("我"));
    // No staging file is left behind.
    let left: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).filter(|n| n.ends_with(".tmp")).collect();
    assert_eq!(left, [planted.file_name().unwrap().to_str().unwrap()]);
    let _ = std::fs::remove_dir_all(&base);
}
