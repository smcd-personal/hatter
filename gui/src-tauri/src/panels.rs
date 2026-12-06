//! Event panels (#206, #213). The watcher keeps each event that earns a panel
//! in a directory and asks macOS to open the app. The app looks at that
//! directory every few seconds, which costs one `stat`. When it changes, it
//! asks `hatter panel list --json`. Each event it has not shown yet is shown
//! once the screen is unlocked: the window comes forward and the page opens
//! the panel. An event is shown once per run of the app, however often the
//! directory changes. Its panel stays until one of its choices is made.
//!
//! The decisions are plain functions, so they can be tested without a
//! window, a watcher or a lock screen.

use std::collections::HashSet;
use std::time::SystemTime;

use serde_json::Value;

/// How often the directory is looked at.
pub const TICK: std::time::Duration = std::time::Duration::from_secs(3);

/// What the looking remembers between ticks.
#[derive(Default)]
pub struct Watch {
    /// The directory's last modification time seen, once seen.
    seen: Option<Option<SystemTime>>,
    /// The directory changed, and the list has not been read since.
    pending: bool,
    /// The events already shown in this run of the app.
    shown: HashSet<String>,
}

impl Watch {
    /// Whether a tick with this time would read, if the screen is unlocked:
    /// only then is the lock worth asking about.
    pub fn wants(&self, mtime: Option<SystemTime>) -> bool {
        self.pending || self.seen != Some(mtime)
    }

    /// One tick: whether to read the list now. A change while the screen is
    /// locked waits, queued, until the first tick it is not. The first tick
    /// always reads, so events kept while the app was not running are shown
    /// when it starts.
    pub fn tick(&mut self, mtime: Option<SystemTime>, locked: bool) -> bool {
        if self.seen != Some(mtime) {
            self.seen = Some(mtime);
            self.pending = true;
        }
        if self.pending && !locked {
            self.pending = false;
            return true;
        }
        false
    }

    /// The ids in `hatter panel list --json` not shown yet, oldest first, now
    /// marked shown. An event that closed is forgotten, so an id is never
    /// kept for longer than its event.
    pub fn fresh(&mut self, doc: &Value) -> Vec<String> {
        let mut open: Vec<(i64, String)> = doc["panels"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|p| Some((p["at"].as_i64().unwrap_or(0), p["id"].as_str()?.to_string())))
                    .collect()
            })
            .unwrap_or_default();
        open.sort();
        let ids: HashSet<String> = open.iter().map(|(_, id)| id.clone()).collect();
        self.shown.retain(|id| ids.contains(id));
        open.into_iter()
            .map(|(_, id)| id)
            .filter(|id| self.shown.insert(id.clone()))
            .collect()
    }
}

/// Whether `ioreg -n Root -d1 -a` says the console is locked: its
/// IOConsoleLocked key is `<true/>`. Anything else, unreadable included, is
/// not locked, so a panel is never held back for good by a reading that
/// failed.
pub fn locked_in(ioreg: &str) -> bool {
    match ioreg.find("<key>IOConsoleLocked</key>") {
        Some(i) => ioreg[i..]
            .split_once("</key>")
            .map(|(_, rest)| rest.trim_start().starts_with("<true/>"))
            .unwrap_or(false),
        None => false,
    }
}

/// Whether this Mac's screen is locked now.
pub fn screen_locked() -> bool {
    if !cfg!(target_os = "macos") {
        return false;
    }
    std::process::Command::new("/usr/sbin/ioreg")
        .args(["-n", "Root", "-d1", "-a"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .map(|o| locked_in(&String::from_utf8_lossy(&o.stdout)))
        .unwrap_or(false)
}

/// The directory's modification time, or None when it is not there yet.
pub fn dir_mtime(dir: &std::path::Path) -> Option<SystemTime> {
    std::fs::metadata(dir).and_then(|m| m.modified()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::time::Duration;

    fn t(s: u64) -> Option<SystemTime> {
        Some(SystemTime::UNIX_EPOCH + Duration::from_secs(s))
    }

    #[test]
    fn the_first_tick_reads_then_only_a_change_does() {
        let mut w = Watch::default();
        assert!(w.tick(t(1), false), "start: read what is kept");
        assert!(!w.tick(t(1), false), "no change, no read");
        assert!(w.tick(t(2), false), "a change reads");
        assert!(!w.tick(t(2), false));
    }

    #[test]
    fn a_change_while_locked_waits_for_the_unlock() {
        let mut w = Watch::default();
        assert!(w.tick(None, false));
        assert!(!w.tick(t(5), true), "locked: queued, not shown");
        assert!(!w.tick(t(5), true), "still locked");
        assert!(w.tick(t(5), false), "unlocked: shown now");
        assert!(!w.tick(t(5), false), "and only once");
    }

    #[test]
    fn the_directory_appearing_is_a_change() {
        let mut w = Watch::default();
        assert!(w.tick(None, false));
        assert!(w.tick(t(9), false));
    }

    fn doc(ids: &[(&str, i64)]) -> Value {
        json!({"schema": 1, "panels": ids.iter().map(|(id, at)| json!({"id": id, "at": at})).collect::<Vec<_>>()})
    }

    #[test]
    fn each_event_is_shown_once_oldest_first() {
        let mut w = Watch::default();
        assert_eq!(w.fresh(&doc(&[("watch-2", 20), ("watch-1", 10)])), vec!["watch-1", "watch-2"]);
        assert!(w.fresh(&doc(&[("watch-2", 20), ("watch-1", 10)])).is_empty(), "never twice");
        assert_eq!(w.fresh(&doc(&[("watch-1", 10), ("watch-3", 30)])), vec!["watch-3"]);
    }

    #[test]
    fn a_closed_event_is_forgotten() {
        let mut w = Watch::default();
        w.fresh(&doc(&[("watch-1", 10)]));
        w.fresh(&doc(&[]));
        assert!(w.shown.is_empty());
    }

    #[test]
    fn an_odd_document_shows_nothing() {
        let mut w = Watch::default();
        assert!(w.fresh(&json!({"schema": 1})).is_empty());
        assert!(w.fresh(&json!({"panels": [{"at": 1}]})).is_empty());
    }

    #[test]
    fn reads_the_lock_from_ioreg() {
        let on = "<dict>\n\t<key>IOConsoleLocked</key>\n\t<true/>\n\t<key>x</key>\n\t<false/>";
        let off = "<dict>\n\t<key>IOConsoleLocked</key>\n\t<false/>\n\t<key>y</key>\n\t<true/>";
        assert!(locked_in(on));
        assert!(!locked_in(off));
        assert!(!locked_in(""), "unreadable is not locked");
    }
}
