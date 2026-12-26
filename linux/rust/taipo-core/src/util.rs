//! Small helpers without extra crates.

use crate::platform::{self, LocalTime};

/// `time.strftime("%Y-%m-%dT%H:%M:%S")` in local time.
pub fn local_timestamp() -> String {
    platform::local_time().map(|t| timestamp(&t)).unwrap_or_default()
}

fn timestamp(t: &LocalTime) -> String {
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}", t.year, t.month, t.day, t.hour, t.minute, t.second)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timestamp_pads_every_field() {
        let t = LocalTime { year: 2026, month: 1, day: 2, hour: 3, minute: 4, second: 5 };
        assert_eq!(timestamp(&t), "2026-01-02T03:04:05");
        let t = LocalTime { year: 2026, month: 12, day: 24, hour: 23, minute: 59, second: 58 };
        assert_eq!(timestamp(&t), "2026-12-24T23:59:58");
    }
}
