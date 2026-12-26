//! The only place for OS differences in private files, the user.json lock and local time.
//! Unix: directories are 0700 and files 0600. Windows has no mode bits: a new file or directory gets the
//! inheritable access entries of the folder it is created in, whatever they are. Nothing here checks them, so a
//! Windows caller must choose a folder that only the user can read (one in the user's profile, for example).

use std::fs::{File, OpenOptions};
use std::path::Path;
use std::time::{Duration, Instant};

/// Longest wait for the user.json lock, from before its file is opened (see `lock_dir`).
pub(crate) const LOCK_TIMEOUT: Duration = Duration::from_secs(2);

/// The Windows lock file next to user.json (see `open_lock`). Unix never creates it.
#[cfg(any(windows, test))]
pub(crate) const LOCK_FILE: &str = ".user.json.lock";

/// Longest wait for another program (a virus scanner, a backup) to let go of a file. A save waits while it holds
/// the user.json lock, so this is well under `LOCK_TIMEOUT`.
#[cfg(any(windows, test))]
const BUSY_TIMEOUT: Duration = Duration::from_millis(500);

/// Creates `dir` and its parents. On Unix `dir` itself becomes 0700 (best effort).
pub(crate) fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

/// Open options whose new files are 0600 on Unix. The caller adds the access and create flags.
pub(crate) fn private_file_options() -> OpenOptions {
    #[allow(unused_mut)] // only Unix has a mode to set
    let mut options = OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options
}

/// Tightens a file that may have been created with a wider mode to 0600 (best effort; Unix only).
pub(crate) fn restrict_file(_file: &File) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = _file.set_permissions(std::fs::Permissions::from_mode(0o600));
    }
}

/// Advisory exclusive (`exclusive`) or shared lock on the directory holding user.json (flock semantics: one lock per
/// open file description, so two handles in one process exclude each other too). Released when the returned handle
/// drops or its process ends. Waits at most `LOCK_TIMEOUT` in all, then fails with `TimedOut`.
pub(crate) fn lock_dir(dir: &Path, exclusive: bool) -> std::io::Result<File> {
    lock_within(LOCK_TIMEOUT, exclusive, || open_lock(dir))
}

/// The time that `open` takes counts toward `limit`: on Windows it may have to wait as well (`retry_busy`).
fn lock_within(limit: Duration, exclusive: bool, open: impl FnOnce() -> std::io::Result<File>) -> std::io::Result<File> {
    use std::fs::TryLockError;
    let deadline = Instant::now() + limit;
    let f = open()?;
    loop {
        match if exclusive { f.try_lock() } else { f.try_lock_shared() } {
            Ok(()) => return Ok(f),
            Err(TryLockError::WouldBlock) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(1)),
            Err(TryLockError::WouldBlock) => return Err(std::io::ErrorKind::TimedOut.into()),
            Err(TryLockError::Error(e)) => return Err(e),
        }
    }
}

/// Opens what `lock_dir` locks: on Unix the directory itself, so no lock file is left in it.
#[cfg(unix)]
pub(crate) fn open_lock(dir: &Path) -> std::io::Result<File> {
    File::open(dir)
}

/// Opens what `lock_dir` locks: on Windows, where `File::open` refuses a directory, `LOCK_FILE`.
#[cfg(windows)]
pub(crate) fn open_lock(dir: &Path) -> std::io::Result<File> {
    retry_busy(|| open_lock_file(dir))
}

/// Opens `LOCK_FILE` in `dir` and creates it if needed; never creates `dir`. Only an open handle holds the lock:
/// the system releases it when the handle closes or its process ends. The content and the age of the file mean
/// nothing, so a file that a dead process left, or a damaged one, blocks nobody and needs no cleanup. It must stay:
/// after a delete, one handle could lock the old file and another one a new file of the same name. So on Windows
/// no handle lets others delete it. Also built for tests, so that Linux CI checks these rules.
#[cfg(any(windows, test))]
fn open_lock_file(dir: &Path) -> std::io::Result<File> {
    let path = dir.join(LOCK_FILE);
    let mut options = private_file_options();
    #[cfg(windows)]
    std::os::windows::fs::OpenOptionsExt::share_mode(&mut options, 0x1 | 0x2); // read and write, not delete
    // Read access is enough for a lock, and works when the file has become read-only.
    match options.read(true).open(&path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => options.write(true).create(true).open(&path),
        r => r,
    }
}

/// Runs one open, read or rename of a file that other programs may have open. Unix never refuses that, so it runs once.
#[cfg(unix)]
pub(crate) fn retry_busy<T>(mut op: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    op()
}

/// Runs one open, read or rename of a file that other programs may have open. Windows refuses it while one of them
/// does not share the file, so it is tried again for `BUSY_TIMEOUT`.
#[cfg(windows)]
pub(crate) fn retry_busy<T>(op: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    retry_for(BUSY_TIMEOUT, op)
}

/// Tries `op` again while it fails with `is_busy`, for `limit`; then returns the last error.
#[cfg(any(windows, test))]
fn retry_for<T>(limit: Duration, mut op: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    let deadline = Instant::now() + limit;
    loop {
        match op() {
            Err(e) if is_busy(&e) && Instant::now() < deadline => std::thread::sleep(Duration::from_millis(1)),
            r => return r,
        }
    }
}

/// Win32 errors that can go away when another program closes the file: ERROR_ACCESS_DENIED (also a rename over an
/// open file), ERROR_SHARING_VIOLATION and ERROR_DELETE_PENDING. A real lack of permission looks like the first one.
#[cfg(any(windows, test))]
fn is_busy(e: &std::io::Error) -> bool {
    matches!(e.raw_os_error(), Some(5 | 32 | 303))
}

/// Calendar fields as people write them: `month` and `day` start at 1, `year` is the full year.
#[derive(Debug, PartialEq)]
pub(crate) struct LocalTime {
    pub year: i32,
    pub month: i32,
    pub day: i32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
}

/// The C library's `struct tm`.
#[cfg(unix)]
#[repr(C)]
struct Tm {
    sec: i32,
    min: i32,
    hour: i32,
    mday: i32,
    mon: i32,
    year: i32,
    wday: i32,
    yday: i32,
    isdst: i32,
    gmtoff: i64,
    zone: *const u8,
}

#[cfg(unix)]
extern "C" {
    fn localtime_r(t: *const i64, out: *mut Tm) -> *mut Tm;
}

/// The local time now, or `None` when the C library cannot convert it.
#[cfg(unix)]
pub(crate) fn local_time() -> Option<LocalTime> {
    let t = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let mut tm = Tm { sec: 0, min: 0, hour: 0, mday: 0, mon: 0, year: 0, wday: 0, yday: 0, isdst: 0, gmtoff: 0, zone: std::ptr::null() };
    // SAFETY: localtime_r writes only into `tm`; both pointers are valid for the call.
    if unsafe { localtime_r(&t, &mut tm) }.is_null() {
        return None;
    }
    Some(LocalTime { year: tm.year + 1900, month: tm.mon + 1, day: tm.mday, hour: tm.hour, minute: tm.min, second: tm.sec })
}

/// Win32 `SYSTEMTIME`. Also built for tests, so that Linux CI checks the layout and the conversion.
#[cfg(any(windows, test))]
#[repr(C)]
#[derive(Default)]
struct SystemTime {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
}

#[cfg(any(windows, test))]
impl From<SystemTime> for LocalTime {
    fn from(t: SystemTime) -> LocalTime {
        LocalTime {
            year: t.year.into(),
            month: t.month.into(),
            day: t.day.into(),
            hour: t.hour.into(),
            minute: t.minute.into(),
            second: t.second.into(),
        }
    }
}

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    #[link_name = "GetLocalTime"]
    fn get_local_time(out: *mut SystemTime);
}

/// The local time now. `GetLocalTime` cannot fail; the `Option` is for Unix.
#[cfg(windows)]
pub(crate) fn local_time() -> Option<LocalTime> {
    let mut t = SystemTime::default();
    // SAFETY: GetLocalTime writes one SYSTEMTIME into `t`, which has the same layout.
    unsafe { get_local_time(&mut t) };
    Some(t.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn win32_systemtime_layout_and_conversion() {
        // Word order from the Win32 documentation: year, month, day of week, day, hour, minute, second, ms.
        let words: [u16; 8] = [2026, 12, 4, 24, 9, 5, 7, 890];
        // SAFETY: both types are eight u16 without padding (transmute checks the size).
        let t: SystemTime = unsafe { std::mem::transmute(words) };
        assert_eq!((t.day_of_week, t.milliseconds), (4, 890));
        assert_eq!(LocalTime::from(t), LocalTime { year: 2026, month: 12, day: 24, hour: 9, minute: 5, second: 7 });
    }

    #[test]
    fn local_time_fields_are_in_calendar_range() {
        let t = local_time().unwrap();
        assert!((2024..3000).contains(&t.year) && (1..=12).contains(&t.month) && (1..=31).contains(&t.day), "{t:?}");
        assert!((0..24).contains(&t.hour) && (0..60).contains(&t.minute) && (0..=60).contains(&t.second), "{t:?}");
    }

    #[test]
    fn retry_waits_only_for_a_busy_file_and_not_forever() {
        use std::io::{Error, ErrorKind};
        let long = Duration::from_secs(60);
        for code in [5, 32, 303] {
            let mut left = 3;
            let r = retry_for(long, || {
                left -= 1;
                if left > 0 { Err(Error::from_raw_os_error(code)) } else { Ok(left) }
            });
            assert_eq!((r.unwrap(), left), (0, 0), "{code}: tried again until it worked, then not once more");
        }
        // Other errors come back at once: 2 = not found, 33 = a locked range, 112 = disk full.
        for e in [Error::from_raw_os_error(2), Error::from_raw_os_error(33), Error::from_raw_os_error(112), ErrorKind::PermissionDenied.into()] {
            let (mut calls, want, mut e) = (0, e.kind(), Some(e));
            let r = retry_for(long, || -> std::io::Result<()> {
                calls += 1;
                Err(e.take().expect("tried only once"))
            });
            assert_eq!((r.unwrap_err().kind(), calls), (want, 1));
        }
        let (start, mut calls) = (Instant::now(), 0);
        let limit = Duration::from_millis(100);
        let r = retry_for(limit, || -> std::io::Result<()> {
            calls += 1;
            Err(Error::from_raw_os_error(32))
        });
        assert_eq!(r.unwrap_err().raw_os_error(), Some(32), "the caller gets the real error");
        assert!(calls > 1 && start.elapsed() >= limit && start.elapsed() < limit * 50, "{calls} calls, {:?}", start.elapsed());
    }

    #[test]
    fn a_slow_replace_does_not_make_a_waiter_time_out() {
        assert!(BUSY_TIMEOUT * 2 <= LOCK_TIMEOUT);
    }

    #[test]
    fn a_slow_open_and_a_held_lock_share_one_deadline() {
        let dir = std::env::temp_dir().join(format!("taipo-lockwait-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let held = open_lock_file(&dir).unwrap();
        held.try_lock().unwrap();
        // Another program refuses the file for most of the time; then a writer has the lock.
        let slow = LOCK_TIMEOUT * 3 / 4;
        for exclusive in [true, false] {
            let start = Instant::now();
            let r = lock_within(LOCK_TIMEOUT, exclusive, || {
                retry_for(LOCK_TIMEOUT, || if start.elapsed() < slow { Err(std::io::Error::from_raw_os_error(32)) } else { open_lock_file(&dir) })
            });
            assert_eq!(r.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
            let took = start.elapsed();
            // Two waits in a row would take `LOCK_TIMEOUT + slow`.
            assert!(took >= LOCK_TIMEOUT && took < LOCK_TIMEOUT + slow / 2, "{took:?}");
        }
        drop(held);
        lock_within(Duration::ZERO, true, || open_lock_file(&dir)).expect("a free lock needs no wait");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn windows_lock_file_excludes_and_a_left_over_one_blocks_nobody() {
        use std::fs::TryLockError::WouldBlock;
        let dir = std::env::temp_dir().join(format!("taipo-lockfile-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(open_lock_file(&dir).unwrap_err().kind(), std::io::ErrorKind::NotFound);
        assert!(!dir.exists(), "opening the lock creates no directory");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(LOCK_FILE);
        let writable = std::fs::metadata(&dir).unwrap().permissions();
        let set_readonly = |yes: bool| {
            let mut p = std::fs::metadata(&path).unwrap().permissions();
            if yes { p.set_readonly(true) } else { p = writable.clone() }
            std::fs::set_permissions(&path, p).unwrap();
        };
        // Not there yet, then damaged and read-only, as something else may have left it.
        for damaged in [false, true] {
            if damaged {
                std::fs::write(&path, b"pid 4294967295 \xff\x00").unwrap();
                set_readonly(true);
            }
            let (a, b) = (open_lock_file(&dir).unwrap(), open_lock_file(&dir).unwrap());
            a.try_lock().unwrap();
            assert!(matches!(b.try_lock(), Err(WouldBlock)) && matches!(b.try_lock_shared(), Err(WouldBlock)));
            drop(a);
            b.try_lock_shared().unwrap();
            let c = open_lock_file(&dir).unwrap();
            c.try_lock_shared().unwrap();
            drop(b);
            drop(c);
            assert!(path.exists(), "the lock file stays");
        }
        assert_eq!(std::fs::read(&path).unwrap(), b"pid 4294967295 \xff\x00", "never written to");
        set_readonly(false); // else Windows may not delete it below
        #[cfg(windows)]
        {
            let held = open_lock_file(&dir).unwrap();
            assert!(std::fs::rename(&path, dir.join("moved")).is_err(), "nobody can take the file away from a holder");
            drop(held);
            std::fs::rename(&path, dir.join("moved")).unwrap();
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unix_private_modes() {
        use std::os::unix::fs::PermissionsExt;
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        let root = std::env::temp_dir().join(format!("taipo-platform-{}", std::process::id()));
        let (dir, file) = (root.join("private"), root.join("private/f"));
        create_private_dir(&dir).unwrap();
        assert_eq!(mode(&dir), 0o700);
        let f = private_file_options().write(true).create_new(true).open(&file).unwrap();
        assert_eq!(mode(&file), 0o600);
        assert!(private_file_options().write(true).create_new(true).open(&file).is_err());
        f.set_permissions(std::fs::Permissions::from_mode(0o644)).unwrap();
        restrict_file(&f);
        assert_eq!(mode(&file), 0o600);
        std::fs::remove_dir_all(&root).unwrap();
    }
}
