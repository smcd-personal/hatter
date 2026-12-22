//! A `hatter next` started before its key is pressed (#396). Most of what a
//! press used to wait for was cmux letting each call in, so hatter makes its
//! calls ahead (`hatter next --armed`) and waits for the word "go" on stdin.
//! The app only holds the process: it never sees cmux's socket password.

use std::ffi::OsString;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

use crate::{answer, finish, start, stop};

/// A waiting run is replaced once it is this old, so that it never holds
/// connections from long before.
const MAX_AGE: Duration = Duration::from_secs(600);

struct Waiting {
    child: Child,
    bin: PathBuf,
    /// The binary's time when this run started: an install changes it, and
    /// the run would still be the old hatter.
    built: Option<SystemTime>,
    since: Instant,
}

#[derive(Default)]
pub struct Armed(Mutex<Option<Waiting>>);

fn built(bin: &Path) -> Option<SystemTime> {
    std::fs::metadata(bin).and_then(|m| m.modified()).ok()
}

impl Waiting {
    fn good(&mut self, bin: &Path, max_age: Duration) -> bool {
        matches!(self.child.try_wait(), Ok(None))
            && self.bin == bin
            && self.built == built(bin)
            && self.since.elapsed() < max_age
    }
}

/// How long a run told to give up may take before it is killed.
const GIVE_UP: Duration = Duration::from_secs(2);

/// End a waiting run. Its stdin ending tells it to end its cmux calls and
/// clean up; killed outright it would leave its scratch directory.
fn end(mut w: Waiting) {
    drop(w.child.stdin.take());
    let since = Instant::now();
    while since.elapsed() < GIVE_UP {
        if !matches!(w.child.try_wait(), Ok(None)) {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    stop(&mut w.child);
}

impl Armed {
    /// Make sure one is waiting, replacing one that ended, is old, or is of
    /// a hatter since replaced. One that cannot start is not an error: the
    /// key then runs a plain `hatter next`.
    pub fn keep(&self, bin: &Path, path: &OsString) {
        self.keep_under(bin, path, MAX_AGE);
    }

    fn keep_under(&self, bin: &Path, path: &OsString, max_age: Duration) {
        let mut slot = self.0.lock().expect("armed lock");
        if slot.as_mut().is_some_and(|w| w.good(bin, max_age)) {
            return;
        }
        if let Some(old) = slot.take() {
            end(old);
        }
        *slot = start(bin, path, &["next", "--armed"], Stdio::piped()).ok().map(|child| Waiting {
            child,
            bin: bin.to_path_buf(),
            built: built(bin),
            since: Instant::now(),
        });
    }

    /// Tell the waiting run to go, and wait for what it says. None when there
    /// is none to tell, and then nothing has moved; once told, its answer is
    /// the answer, since a second run could move twice.
    pub fn go(&self, timeout: Duration) -> Option<Result<Vec<u8>, String>> {
        let mut w = self.0.lock().expect("armed lock").take()?;
        let told = w.good(&w.bin.clone(), MAX_AGE)
            && w.child.stdin.as_mut().is_some_and(|i| i.write_all(b"go\n").is_ok());
        if !told {
            end(w);
            return None;
        }
        drop(w.child.stdin.take());
        Some(finish(w.child, "hatter next", timeout).and_then(|r| answer("hatter next", r)))
    }

    /// End the waiting run, and what it started.
    pub fn drop_it(&self) {
        if let Some(w) = self.0.lock().expect("armed lock").take() {
            end(w);
        }
    }

    #[cfg(test)]
    fn pid(&self) -> Option<u32> {
        self.0.lock().unwrap().as_ref().map(|w| w.child.id())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    const T: Duration = Duration::from_secs(20);

    /// A stand-in hatter: it logs its arguments, waits for the word, and
    /// says what it was told.
    fn fake(test: &str, body: &str) -> (PathBuf, OsString) {
        let dir = std::env::temp_dir().join(format!("hatter-armed-{}-{test}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let bin = dir.join("hatter");
        std::fs::write(&bin, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        (bin, OsString::from("/usr/bin:/bin"))
    }
    const WAITS: &str = r#"read w; echo "$* told $w""#;

    #[test]
    fn a_press_tells_the_waiting_run_and_returns_what_it_said() {
        let (bin, path) = fake("go", WAITS);
        let a = Armed::default();
        a.keep(&bin, &path);
        assert_eq!(a.go(T), Some(Ok(b"next --armed told go\n".to_vec())));
        // One run makes one move.
        assert_eq!(a.go(T), None);
    }

    #[test]
    fn with_none_waiting_the_caller_runs_its_own() {
        assert_eq!(Armed::default().go(T), None);
        let (bin, path) = fake("dead", "exit 0");
        let a = Armed::default();
        a.keep(&bin, &path);
        std::thread::sleep(Duration::from_millis(500));
        assert_eq!(a.go(T), None);
    }

    #[test]
    fn a_run_that_was_told_and_failed_is_reported_not_repeated() {
        let (bin, path) = fake("fails", "read w; echo no >&2; exit 3");
        let a = Armed::default();
        a.keep(&bin, &path);
        assert_eq!(a.go(T), Some(Err("hatter next exited with 3: no".to_string())));
    }

    #[test]
    fn one_let_go_is_told_by_its_stdin_ending_and_a_stuck_one_is_killed() {
        let (bin, path) = fake("end", r#"read w; echo "ended $w" > "$(dirname "$0")/said""#);
        let a = Armed::default();
        a.keep(&bin, &path);
        a.drop_it();
        let said = std::fs::read_to_string(bin.with_file_name("said")).unwrap();
        assert_eq!(said, "ended \n");
        let (bin, path) = fake("stuck", "sleep 60");
        a.keep(&bin, &path);
        let t = Instant::now();
        a.drop_it();
        assert!(t.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn a_good_one_is_kept_and_an_old_dead_or_replaced_one_is_not() {
        let (bin, path) = fake("keep", WAITS);
        let a = Armed::default();
        a.keep(&bin, &path);
        let first = a.pid();
        a.keep(&bin, &path);
        assert_eq!(a.pid(), first);
        a.keep_under(&bin, &path, Duration::ZERO);
        let second = a.pid();
        assert_ne!(second, first);
        // An install puts a new file in its place.
        let f = std::fs::File::options().write(true).open(&bin).unwrap();
        f.set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
        drop(f);
        a.keep(&bin, &path);
        assert_ne!(a.pid(), second);
        a.drop_it();
        assert_eq!(a.pid(), None);
    }
}
