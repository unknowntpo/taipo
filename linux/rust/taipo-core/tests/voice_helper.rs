//! Live voice path (service.rs VoiceHelper) against stub `bin/taipo-voice-helper` scripts:
//! spawn on first start, JSON lines with request ids both ways, one {"id":N,"text":...} per stop,
//! cancelled ids never delivered, and an empty text when the helper dies while a stop waits.
// The live service (service.rs) is Unix only.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use taipo_core::composer::{Voice, VoiceStart};
use taipo_core::service::{Event, Inbox, Service};

fn stub(root: &Path, script: &str) {
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let exe = bin.join("taipo-voice-helper");
    std::fs::write(&exe, script).unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn wait_text(inbox: &Inbox) -> Option<String> {
    let t0 = Instant::now();
    while t0.elapsed() < Duration::from_secs(5) {
        while let Some(ev) = inbox.pop() {
            if let Event::VoiceText { text, .. } = ev {
                return Some(text);
            }
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    None
}

#[test]
fn voice_helper_round_trip_and_eof() {
    let base = std::env::temp_dir().join(format!("taipo-voice-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    for v in ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"] {
        let d = base.join(v.to_lowercase());
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var(v, &d);
    }
    std::env::remove_var("TAIPO_K2T_PACK");
    let cfg = base.join("xdg_config_home/taipo");
    std::fs::create_dir_all(&cfg).unwrap();
    std::fs::write(cfg.join("config.json"), r#"{"voice_enabled": true}"#).unwrap();

    // 1. Replies with one text line per stop and logs every command it receives.
    let a = base.join("a");
    let log = base.join("cmds.log");
    stub(
        &a,
        &format!(
            "#!/bin/sh\nwhile IFS= read -r l; do echo \"$l\" >> '{}'; id=$(printf '%s' \"$l\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p'); case \"$l\" in *stop*) echo \"{{\\\"id\\\":$id,\\\"text\\\":\\\"你好\\\"}}\";; esac; done\n",
            log.display()
        ),
    );
    let svc = Service::new(&a, 1).unwrap();
    let inbox = Arc::new(Inbox::default());
    let mut v = svc.voice(inbox.clone());
    assert_eq!(v.start(), VoiceStart::Started(1), "first start spawns the helper");
    assert_eq!(v.stop(1), None, "the text arrives later as an event");
    assert_eq!(wait_text(&inbox).as_deref(), Some("你好"));
    assert_eq!(v.start(), VoiceStart::Started(2));
    v.cancel(2);
    assert_eq!(v.stop(2), Some(String::new()), "a cancelled id cannot be stopped");
    assert_eq!(v.start(), VoiceStart::Started(3));
    assert_eq!(v.stop(3), None);
    assert_eq!(wait_text(&inbox).as_deref(), Some("你好"));
    let cmds = std::fs::read_to_string(&log).unwrap();
    assert_eq!(
        cmds.lines().collect::<Vec<_>>(),
        [
            r#"{"cmd":"start","id":1}"#,
            r#"{"cmd":"stop","id":1}"#,
            r#"{"cmd":"start","id":2}"#,
            r#"{"cmd":"cancel","id":2}"#,
            r#"{"cmd":"start","id":3}"#,
            r#"{"cmd":"stop","id":3}"#
        ]
    );

    // 2. Dies on stop without a reply: the waiting stop still gets "" so the aux line clears.
    let b = base.join("b");
    stub(&b, "#!/bin/sh\nwhile IFS= read -r l; do case \"$l\" in *stop*) exit 1;; esac; done\n");
    let svc_b = Service::new(&b, 1).unwrap();
    let inbox_b = Arc::new(Inbox::default());
    let mut vb = svc_b.voice(inbox_b.clone());
    assert_eq!(vb.start(), VoiceStart::Started(1));
    assert_eq!(vb.stop(1), None);
    assert_eq!(wait_text(&inbox_b).as_deref(), Some(""));

    // 3. No helper installed: start fails and stop returns "" at once.
    let c = base.join("c");
    std::fs::create_dir_all(&c).unwrap();
    let svc_c = Service::new(&c, 1).unwrap();
    let mut vc = svc_c.voice(Arc::new(Inbox::default()));
    assert_eq!(vc.start(), VoiceStart::Unavailable);
    assert_eq!(vc.stop(1), Some(String::new()));
    let _ = std::fs::remove_dir_all(&base);
}
