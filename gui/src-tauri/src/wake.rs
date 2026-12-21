//! The menu bar icon during a wake (#432). After the Mac wakes, the watcher
//! keeps a `wake` / `started` run record, then a `wake.done` one when
//! everything is back or it gives up. The app reads the end of
//! `autosave/history.jsonl` and shows:
//!
//! - recovering: yellow, with a spinner turning in the corner;
//! - done: a few green flashes, then green (red when not everything came
//!   back), for a minute after the `wake.done` record;
//! - otherwise the plain mark, which macOS tints to suit the bar.
//!
//! A `wake` with no `wake.done` stops counting as recovering after
//! [`STALE`], well past the watcher's own cap, so a watcher stopped mid-watch
//! cannot leave the icon spinning.
//!
//! The decisions and the drawing are plain functions, so they can be tested
//! without a tray or a watcher.

use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::time::{Duration, SystemTime};

use serde_json::Value;

/// How long a finished wake stays coloured.
pub const DONE_FOR: i64 = 60;
/// A `wake` this old with no `wake.done` is over, whatever happened to it.
pub const STALE: i64 = 600;
/// A record further ahead of the clock than this is from before the clock
/// went back, and over.
pub const AHEAD: i64 = 120;
/// How long the done flashes last, and each half of one.
pub const FLASH_FOR: Duration = Duration::from_millis(1500);
pub const FLASH_HALF: Duration = Duration::from_millis(250);
/// One spinner step; [`SPIN_STEPS`] make a turn.
pub const SPIN_TICK: Duration = Duration::from_millis(80);
pub const SPIN_STEPS: usize = 12;
/// How much of the history file's end is read.
pub const TAIL: u64 = 16 * 1024;

pub const YELLOW: [u8; 3] = [0xF5, 0xC2, 0x00];
pub const GREEN: [u8; 3] = [0x30, 0xC8, 0x50];
pub const RED: [u8; 3] = [0xFF, 0x3B, 0x30];

/// The last wake the watcher recorded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Wake {
    /// The record's time, in epoch seconds.
    pub at: i64,
    /// The record's id, so one `wake.done` flashes once.
    pub id: String,
    /// None while recovering; the `wake.done` outcome once over.
    pub outcome: Option<String>,
    /// The record's own sentence.
    pub reason: String,
}

/// What the icon shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Look {
    Plain,
    Recovering,
    /// Over: whether everything came back.
    Done { ok: bool },
}

/// "2026-01-02T03:04:05Z" in epoch seconds.
pub fn parse_time(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() != 20 || b[4] != b'-' || b[7] != b'-' || b[10] != b'T' || b[13] != b':' || b[16] != b':' || b[19] != b'Z' {
        return None;
    }
    let n = |r: std::ops::Range<usize>| -> Option<i64> {
        let t = s.get(r)?;
        if t.bytes().all(|c| c.is_ascii_digit()) { t.parse().ok() } else { None }
    };
    let (y, m, d) = (n(0..4)?, n(5..7)?, n(8..10)?);
    let (hh, mm, ss) = (n(11..13)?, n(14..16)?, n(17..19)?);
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || hh > 23 || mm > 59 || ss > 60 {
        return None;
    }
    // Days from the civil date (Howard Hinnant's algorithm).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + hh * 3600 + mm * 60 + ss)
}

/// The last watcher wake record in a run of history lines, if any. A cut
/// first line (the tail starts mid-line) or any line that is not a record is
/// passed over.
pub fn last_wake(text: &str) -> Option<Wake> {
    text.lines().rev().find_map(|line| {
        if !line.contains("\"wake") {
            return None;
        }
        let v: Value = serde_json::from_str(line).ok()?;
        if v["source"] != "watch" {
            return None;
        }
        let outcome = match (v["kind"].as_str()?, v["outcome"].as_str()?) {
            ("wake", "started") => None,
            ("wake.done", o) => Some(o.to_string()),
            _ => return None,
        };
        Some(Wake {
            at: parse_time(v["time"].as_str()?)?,
            id: v["id"].as_str().unwrap_or("").to_string(),
            outcome,
            reason: v["reason"].as_str().unwrap_or("").to_string(),
        })
    })
}

/// The last [`TAIL`] bytes of a file, or None when it cannot be read.
pub fn read_tail(path: &Path) -> Option<String> {
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    f.seek(SeekFrom::Start(len.saturating_sub(TAIL))).ok()?;
    let mut b = Vec::new();
    f.read_to_end(&mut b).ok()?;
    Some(String::from_utf8_lossy(&b).into_owned())
}

/// The last wake in the autosave directory's history. When the file has
/// just moved to history.1.jsonl and the new one holds no wake yet, the old
/// one is read; not when the new one is only longer than what is read, as
/// the old one's last wake is older still.
pub fn latest(autosave: &Path) -> Option<Wake> {
    let now = autosave.join("history.jsonl");
    if let Some(w) = read_tail(&now).and_then(|t| last_wake(&t)) {
        return Some(w);
    }
    if std::fs::metadata(&now).is_ok_and(|m| m.len() > TAIL) {
        return None;
    }
    read_tail(&autosave.join("history.1.jsonl")).and_then(|t| last_wake(&t))
}

/// What says the history changed: its size and modification time.
pub fn history_mark(autosave: &Path) -> Option<(u64, SystemTime)> {
    let m = std::fs::metadata(autosave.join("history.jsonl")).ok()?;
    Some((m.len(), m.modified().ok()?))
}

/// What a wake looks like at `now`. A record a little in the future counts
/// as just now; one more than [`AHEAD`] ahead is over, so a clock that went
/// back cannot keep the icon busy for longer than [`STALE`].
pub fn look(w: Option<&Wake>, now: i64) -> Look {
    let Some(w) = w else { return Look::Plain };
    if w.at - now > AHEAD {
        return Look::Plain;
    }
    let age = (now - w.at).max(0);
    match &w.outcome {
        None if age < STALE => Look::Recovering,
        Some(o) if age < DONE_FOR => Look::Done { ok: o == "ready" },
        _ => Look::Plain,
    }
}

/// The tooltip for a look.
pub fn tooltip(look: &Look, w: Option<&Wake>) -> String {
    match (look, w) {
        (Look::Plain, _) | (_, None) => "hatter".to_string(),
        (Look::Recovering, _) => "hatter: the Mac woke; bringing everything back".to_string(),
        (Look::Done { .. }, Some(w)) => format!("hatter: {}", w.reason),
    }
}

/// Whether the flashing done icon is in its bright half `since` it began.
/// After [`FLASH_FOR`] it stays bright.
pub fn flash_bright(since: Duration) -> bool {
    since >= FLASH_FOR || (since.as_millis() / FLASH_HALF.as_millis()).is_multiple_of(2)
}

/// The mark in one colour: every pixel takes `rgb`, keeps its own alpha
/// scaled by `alpha` (0 to 255).
pub fn tint(rgba: &[u8], rgb: [u8; 3], alpha: u8) -> Vec<u8> {
    let mut out = rgba.to_vec();
    for px in out.as_chunks_mut::<4>().0 {
        px[0] = rgb[0];
        px[1] = rgb[1];
        px[2] = rgb[2];
        px[3] = ((px[3] as u16 * alpha as u16) / 255) as u8;
    }
    out
}

/// Draw the spinner at `step` of [`SPIN_STEPS`] onto a `w` x `h` image, in
/// the top right corner, which the hat leaves empty: a faint ring and a
/// bright arc a third of it long, turning clockwise.
pub fn spinner(rgba: &mut [u8], w: usize, h: usize, rgb: [u8; 3], step: usize) {
    let s = w.min(h) as f64 / 44.0;
    let (cx, cy) = (w as f64 - 7.5 * s, 7.5 * s);
    let (ro, ri) = (6.0 * s, 3.6 * s);
    let start = (step % SPIN_STEPS) as f64 / SPIN_STEPS as f64 * std::f64::consts::TAU;
    let arc = std::f64::consts::TAU / 3.0;
    const SS: usize = 4;
    let x0 = (cx - ro).floor().max(0.0) as usize;
    let y0 = (cy - ro).floor().max(0.0) as usize;
    let x1 = ((cx + ro).ceil() as usize).min(w);
    let y1 = ((cy + ro).ceil() as usize).min(h);
    for y in y0..y1 {
        for x in x0..x1 {
            let (mut ring, mut lit) = (0usize, 0usize);
            for sy in 0..SS {
                for sx in 0..SS {
                    let dx = x as f64 + (sx as f64 + 0.5) / SS as f64 - cx;
                    let dy = y as f64 + (sy as f64 + 0.5) / SS as f64 - cy;
                    let r = (dx * dx + dy * dy).sqrt();
                    if r < ri || r > ro {
                        continue;
                    }
                    ring += 1;
                    // Clockwise from twelve o'clock, as the eye reads it.
                    let a = dx.atan2(-dy).rem_euclid(std::f64::consts::TAU);
                    if (a - start).rem_euclid(std::f64::consts::TAU) < arc {
                        lit += 1;
                    }
                }
            }
            if ring == 0 {
                continue;
            }
            let n = (SS * SS) as f64;
            let a = (lit as f64 + (ring - lit) as f64 * 0.3) / n;
            let i = (y * w + x) * 4;
            let under = rgba[i + 3] as f64 / 255.0;
            let out = a + under * (1.0 - a);
            for c in 0..3 {
                let top = rgb[c] as f64 * a;
                let bot = rgba[i + c] as f64 * under * (1.0 - a);
                rgba[i + c] = if out > 0.0 { ((top + bot) / out).round() as u8 } else { 0 };
            }
            rgba[i + 3] = (out * 255.0).round() as u8;
        }
    }
}

/// Every picture the icon needs, drawn once from the plain mark.
pub struct Frames {
    pub w: u32,
    pub h: u32,
    pub spin: Vec<Vec<u8>>,
    pub ok: Vec<u8>,
    pub ok_dim: Vec<u8>,
    pub bad: Vec<u8>,
    pub bad_dim: Vec<u8>,
}

impl Frames {
    pub fn new(rgba: &[u8], w: u32, h: u32) -> Frames {
        let yellow = tint(rgba, YELLOW, 255);
        let spin = (0..SPIN_STEPS)
            .map(|i| {
                let mut f = yellow.clone();
                spinner(&mut f, w as usize, h as usize, YELLOW, i);
                f
            })
            .collect();
        Frames {
            w,
            h,
            spin,
            ok: tint(rgba, GREEN, 255),
            ok_dim: tint(rgba, GREEN, 70),
            bad: tint(rgba, RED, 255),
            bad_dim: tint(rgba, RED, 70),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rec(time: &str, kind: &str, outcome: &str) -> String {
        format!(
            r#"{{"time":"{time}","id":"watch-{kind}-{outcome}","source":"watch","kind":"{kind}","outcome":"{outcome}","reason":"{kind} {outcome}"}}"#
        )
    }

    #[test]
    fn times_parse_to_epoch_seconds() {
        assert_eq!(parse_time("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(parse_time("2000-03-01T00:00:00Z"), Some(951_868_800));
        assert_eq!(parse_time("2026-12-20T22:57:11Z"), Some(1_797_807_431));
        assert_eq!(parse_time("2026-12-20 22:57:11"), None);
        assert_eq!(parse_time("2026-13-20T22:57:11Z"), None);
        assert_eq!(parse_time("2026-1x-20T22:57:11Z"), None);
    }

    #[test]
    fn the_last_wake_record_wins_and_others_are_passed_over() {
        let text = [
            "ted\",\"kind\":\"wake\"}".to_string(), // a cut first line
            rec("2026-12-20T22:00:00Z", "wake", "started"),
            rec("2026-12-20T22:01:00Z", "wake.done", "ready"),
            rec("2026-12-20T22:57:11Z", "wake", "started"),
            rec("2026-12-20T22:57:32Z", "stream.resumed", "ok"),
            r#"{"time":"2026-12-20T22:57:40Z","source":"autosave","kind":"wake","outcome":"started"}"#.to_string(),
        ]
        .join("\n");
        let w = last_wake(&text).unwrap();
        assert_eq!(w.at, 1_797_807_431);
        assert_eq!(w.outcome, None);
        assert_eq!(w.id, "watch-wake-started");

        let done = format!("{text}\n{}\n", rec("2026-12-20T22:58:06Z", "wake.done", "incomplete"));
        assert_eq!(last_wake(&done).unwrap().outcome.as_deref(), Some("incomplete"));
        assert_eq!(last_wake(&rec("2026-12-20T22:57:32Z", "stream.resumed", "ok")), None);
        assert_eq!(last_wake(""), None);
    }

    #[test]
    fn a_wake_spins_until_done_or_stale() {
        let w = Wake { at: 1000, id: "a".into(), outcome: None, reason: String::new() };
        assert_eq!(look(None, 1000), Look::Plain);
        assert_eq!(look(Some(&w), 1000), Look::Recovering);
        assert_eq!(look(Some(&w), 990), Look::Recovering, "a record a little ahead is now");
        assert_eq!(look(Some(&w), 1000 - AHEAD), Look::Recovering);
        assert_eq!(look(Some(&w), 1000 - AHEAD - 1), Look::Plain, "the clock went back");
        assert_eq!(look(Some(&w), 1000 + STALE - 1), Look::Recovering);
        assert_eq!(look(Some(&w), 1000 + STALE), Look::Plain);
    }

    #[test]
    fn a_done_wake_is_coloured_for_a_minute_by_outcome() {
        let mut w = Wake { at: 1000, id: "a".into(), outcome: Some("ready".into()), reason: "all back".into() };
        assert_eq!(look(Some(&w), 1000), Look::Done { ok: true });
        assert_eq!(look(Some(&w), 1000 + DONE_FOR - 1), Look::Done { ok: true });
        assert_eq!(look(Some(&w), 1000 + DONE_FOR), Look::Plain);
        assert_eq!(tooltip(&look(Some(&w), 1000), Some(&w)), "hatter: all back");
        for o in ["signin", "incomplete", "failed"] {
            w.outcome = Some(o.into());
            assert_eq!(look(Some(&w), 1000), Look::Done { ok: false }, "{o}");
        }
        assert_eq!(tooltip(&Look::Plain, Some(&w)), "hatter");
    }

    #[test]
    fn the_flash_alternates_then_holds() {
        assert!(flash_bright(Duration::ZERO));
        assert!(!flash_bright(FLASH_HALF));
        assert!(flash_bright(FLASH_HALF * 2));
        assert!(flash_bright(FLASH_FOR));
        assert!(flash_bright(FLASH_FOR + FLASH_HALF));
    }

    #[test]
    fn tint_keeps_the_shape_and_scales_alpha() {
        let px = [0, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 128];
        assert_eq!(tint(&px, GREEN, 255), [0x30, 0xC8, 0x50, 255, 0x30, 0xC8, 0x50, 0, 0x30, 0xC8, 0x50, 128]);
        assert_eq!(tint(&px, GREEN, 70)[3], 70);
        assert_eq!(tint(&px, GREEN, 70)[7], 0);
    }

    #[test]
    fn the_spinner_turns_in_the_corner() {
        let (w, h) = (44usize, 44usize);
        let blank = vec![0u8; w * h * 4];
        let alpha = |f: &[u8], x: usize, y: usize| f[(y * w + x) * 4 + 3];
        let draw = |step| {
            let mut f = blank.clone();
            spinner(&mut f, w, h, YELLOW, step);
            f
        };
        let (a, b) = (draw(0), draw(SPIN_STEPS / 2));
        // Only the top right corner is drawn on.
        for y in 0..h {
            for x in 0..w {
                if x < 29 || y > 15 {
                    assert_eq!(alpha(&a, x, y), 0, "({x},{y})");
                }
            }
        }
        // Step 0 lights just right of twelve o'clock; half a turn later,
        // just left of six, and twelve is only the faint ring.
        let (top, bottom) = ((37, 3), (35, 11));
        assert!(alpha(&a, top.0, top.1) > 200);
        assert!(alpha(&a, bottom.0, bottom.1) < 120);
        assert!(alpha(&b, bottom.0, bottom.1) > 200);
        assert!(alpha(&b, top.0, top.1) < 120);
        assert_eq!(draw(SPIN_STEPS), a, "a full turn comes back");
    }

    #[test]
    fn latest_reads_the_tail_and_falls_back_to_the_moved_file() {
        let dir = std::env::temp_dir().join(format!("hatter-wake-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        assert_eq!(latest(&dir), None);
        assert_eq!(history_mark(&dir), None);
        std::fs::write(dir.join("history.1.jsonl"), rec("2026-12-20T22:00:00Z", "wake", "started") + "\n").unwrap();
        // Just moved: a short new file with no wake yet.
        let pad = rec("2026-12-20T22:00:01Z", "snapshot", "ok") + "\n";
        std::fs::write(dir.join("history.jsonl"), pad.repeat(3)).unwrap();
        assert_eq!(latest(&dir).unwrap().outcome, None, "from history.1.jsonl");
        // A long history: the done is near the end, past the first TAIL bytes.
        let mut now = pad.repeat((TAIL as usize / pad.len()) + 10);
        now.push_str(&(rec("2026-12-20T22:01:00Z", "wake.done", "ready") + "\n"));
        now.push_str(&pad.repeat(3));
        std::fs::write(dir.join("history.jsonl"), &now).unwrap();
        assert_eq!(latest(&dir).unwrap().outcome.as_deref(), Some("ready"));
        assert_eq!(history_mark(&dir).unwrap().0, now.len() as u64);
        // A long new file with no wake in what is read: the moved file's
        // wake is older still, so none.
        std::fs::write(dir.join("history.jsonl"), pad.repeat((TAIL as usize / pad.len()) + 10)).unwrap();
        assert_eq!(latest(&dir), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn frames_cover_every_look() {
        // Opaque but for the top right corner, as the real mark.
        let mut rgba = [0u8, 0, 0, 255].repeat(44 * 44);
        for y in 0..16 {
            for x in 28..44 {
                rgba[(y * 44 + x) * 4 + 3] = 0;
            }
        }
        let f = Frames::new(&rgba, 44, 44);
        assert_eq!(f.spin.len(), SPIN_STEPS);
        assert_ne!(f.spin[0], f.spin[1]);
        assert_eq!(&f.ok[..4], &[0x30, 0xC8, 0x50, 255]);
        assert_eq!(f.bad_dim[3], 70);
    }
}
