//! The queue of sessions to attend to (#388), from `hatter next --json`: the
//! countdown beside the menu bar icon, the popover under it, and "next up" in
//! the tree. docs/next-json.md is the schema and the rules.
//!
//! One thread reads the queue; another counts down between reads, so a slow
//! hatter never stops the clock. A read costs one or two cmux calls, and
//! `next --json` starts a read of the hats over ssh when its own copy is old.
//! So the app reads when one of the queue's files changes (one `stat` each a
//! second), otherwise every [`EVERY`] seconds, always with `--no-refresh`:
//! keeping the copy fresh is the autosave timer's job, and
//! `prefs.next_queue` may have turned that off.
//!
//! The menu bar item is shared with the wake icon (wake.rs): that owns the
//! picture and the tooltip, this owns the title and its spoken label.
//!
//! The decisions are plain functions, tested without a tray or a hatter.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

use serde_json::{json, Value};
use tauri::{AppHandle, Emitter, Manager, Position, Rect, WebviewUrl, WebviewWindowBuilder};

#[cfg(target_os = "macos")]
use tauri::LogicalPosition;

use crate::traybar;

/// The `next --json` schema this app reads.
pub const SCHEMA: u64 = 1;
/// Seconds between reads when nothing changed: where the user is moves with
/// no file changing.
pub const EVERY: i64 = 30;
/// Seconds between looks at a locked screen: each one runs a program.
pub const LOCKED_EVERY: i64 = 10;
/// A read this old makes no claim, as docs/next-json.md has it.
pub const STALE: i64 = 180;
/// Slack in seconds at or under which a session is at "now" and at "soon"
/// (docs/next-json.md, `step`).
const NOW: i64 = 120;
const SOON: i64 = 300;
const TIMEOUT: Duration = Duration::from_secs(30);

/// Three pulses, half a second bright and half a second dim, then solid.
pub const PULSE_HALF: Duration = Duration::from_millis(500);
pub const PULSE_FOR: Duration = Duration::from_millis(3000);

/// A step from its slack as time goes on. Only hatter knows where
/// "heads-up" starts (it is a setting), so between reads a step moves to
/// "soon" and "now" and is otherwise left as hatter gave it.
fn step_at(given: &str, slack: i64) -> &str {
    if slack <= NOW {
        "now"
    } else if slack <= SOON {
        "soon"
    } else {
        given
    }
}

/// One entry `d` seconds on. None once its deadline is past: whether it was
/// lost or saved by a request is for the next read to say.
fn later(e: &Value, d: i64) -> Option<Value> {
    let mut e = e.clone();
    if let Some(left) = e["left"].as_i64() {
        if left - d <= 0 {
            return None;
        }
        e["left"] = json!(left - d);
        // The session the user is in has no slack: its step is from its time left.
        let slack = match e["slack"].as_i64() {
            Some(s) => {
                e["slack"] = json!(s - d);
                s - d
            }
            None => left - d,
        };
        if let Some(s) = e["step"].as_str() {
            e["step"] = json!(step_at(s, slack));
        }
    }
    Some(e)
}

/// The document as it stands at `now`, from the one read earlier: every time
/// moved on, every step brought up to date, and nothing claimed once the
/// read of the hats is over [`STALE`] old, or the clock went back.
pub fn at(doc: &Value, now: i64) -> Value {
    let made = doc["now"].as_i64().unwrap_or(now);
    let d = now - made;
    let fetched = doc["fetched"].as_i64();
    let stale = doc["stale"].as_bool().unwrap_or(true) || d < -5 || fetched.is_none_or(|f| now - f > STALE);
    let d = d.max(0);
    let mut out = doc.clone();
    out["now"] = json!(now);
    out["age"] = json!(fetched.map(|f| (now - f).max(0)));
    out["stale"] = json!(stale);
    for k in ["queue", "give_up", "short", "let_go"] {
        let list: Vec<Value> = match (&doc[k], stale) {
            (Value::Array(a), false) => a.iter().filter_map(|e| later(e, d)).collect(),
            _ => vec![],
        };
        out[k] = json!(list);
    }
    if stale {
        out["lost"] = json!([]);
        out["current"] = Value::Null;
        out["counts"] = Value::Null;
    } else {
        out["current"] = if doc["current"].is_object() { later(&doc["current"], d).unwrap_or(Value::Null) } else { Value::Null };
    }
    out
}

/// How the title is drawn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Look {
    Plain,
    Amber,
    AmberBlock,
    RedBlock,
}

/// What stands beside the menu bar icon. An empty text shows the icon alone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bar {
    pub look: Look,
    pub text: String,
    /// The same in words, for a screen reader.
    pub label: String,
}

/// A time left: minutes, and seconds too in the last ten minutes.
pub fn clock(s: i64) -> String {
    let s = s.max(0);
    if s < 600 {
        format!("{}:{:02}", s / 60, s % 60)
    } else if s < 3600 {
        format!("{}m", s / 60)
    } else {
        format!("{}h{:02}m", s / 3600, s % 3600 / 60)
    }
}

fn spoken(s: i64) -> String {
    let m = (s.max(0) + 30) / 60;
    match m {
        0 => "under a minute".into(),
        1 => "1 minute".into(),
        _ => format!("{m} minutes"),
    }
}

/// Tokens as hatter writes them: 142k, 1.2M.
pub fn tokens(n: i64) -> String {
    if n < 1000 {
        n.to_string()
    } else if n < 999_500 {
        format!("{}k", (n + 500) / 1000)
    } else {
        let tenths = (n + 50_000) / 100_000;
        if tenths % 10 == 0 { format!("{}M", tenths / 10) } else { format!("{}.{}M", tenths / 10, tenths % 10) }
    }
}

/// A session's name for the menu bar: its tab, else its workspace, cut short.
fn name(e: &Value) -> String {
    let full = [&e["tab"], &e["workspace"]]
        .iter()
        .find_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()))
        .unwrap_or("a session")
        .to_string();
    if full.chars().count() > 18 {
        full.chars().take(17).collect::<String>().trim_end().to_string() + "…"
    } else {
        full
    }
}

/// What the deadline takes, in short words and in spoken ones.
fn loss(e: &Value) -> (String, String) {
    if e["loss"] == "context" {
        ("loses context".into(), "it loses its context".into())
    } else {
        let t = tokens(e["recache_tokens"].as_i64().or(e["ctx"].as_i64()).unwrap_or(0));
        (format!("re-caches {t}"), format!("it re-caches {t} tokens"))
    }
}

/// Whether hatter gave `e` up only because less than one visit is left: it
/// is no longer queued, but going there now may still save it.
fn last_visit(e: &Value) -> bool {
    e["under_visit"] == true || e["slack"].as_i64().is_some_and(|s| s < 0)
}

/// The session to go to: one on its last visit, else the head of the queue.
/// So a session at "GO" stays there until its deadline, though hatter moves
/// it from `queue` to `give_up` on the way. One just left with Next (`held`)
/// waits behind the queue, as it did while queued.
pub fn head(doc: &Value) -> Option<&Value> {
    if doc["stale"] != false {
        return None;
    }
    let last = |held: bool| {
        let all = doc["give_up"].as_array().into_iter().flatten();
        all.filter(|e| last_visit(e) && (e["held"] == true) == held).min_by_key(|e| e["left"].as_i64())
    };
    last(false).or(doc["queue"].get(0)).or_else(|| last(true)).or(doc["give_up"].get(0))
}

/// The menu bar for a document already brought to now ([`at`]).
pub fn bar(doc: &Value) -> Bar {
    let hidden = |label: &str| Bar { look: Look::Plain, text: String::new(), label: label.into() };
    if doc["stale"] != false {
        return hidden("hatter");
    }
    if let Some(e) = head(doc) {
        let (n, left) = (name(e), e["left"].as_i64().unwrap_or(0));
        let (short, words) = loss(e);
        // Each step differs in its words too, never only in its colour.
        let (look, text, lead) = match e["step"].as_str() {
            Some("now") => (Look::RedBlock, format!("GO  {n}  {} · {short}", clock(left)), "go now to"),
            Some("soon") => {
                let mark = if e["loss"] == "context" { "▲ " } else { "" };
                (Look::AmberBlock, format!("soon  {n}  {} · {mark}{}", clock(left), tokens(e["ctx"].as_i64().unwrap_or(0))), "soon:")
            }
            Some("heads-up") => (Look::Amber, format!("heads-up  {n} {}", clock(left)), "heads-up:"),
            _ => (Look::Plain, format!("{n} {}", clock(left)), "next:"),
        };
        return Bar { look, text, label: format!("hatter, {lead} {n}, {} left, then {words}", spoken(left)) };
    }
    let count = |k: &str| doc["counts"][k].as_i64().unwrap_or(0);
    let (warm, working) = (count("warm"), count("working"));
    if warm == 0 && working == 0 {
        return hidden("hatter, no warm session");
    }
    let tail = if working > 0 { format!(" · {working} working") } else { String::new() };
    Bar {
        look: Look::Plain,
        text: format!("all warm{tail}"),
        label: format!("hatter, all warm, nothing due{}", if working > 0 { format!(", {working} working") } else { String::new() }),
    }
}

/// How urgent a step is.
fn rank(step: &str) -> u8 {
    match step {
        "heads-up" => 1,
        "soon" => 2,
        "now" => 3,
        _ => 0,
    }
}

/// Which steps have been said. Each session's step is said once as it
/// rises, however often the head of the queue changes places; a session that
/// drops back to calm, or leaves the queue, starts over.
#[derive(Default)]
pub struct Said(HashMap<String, u8>);

impl Said {
    /// The step the head has newly risen to, if it has.
    pub fn rise(&mut self, doc: &Value) -> Option<String> {
        if doc["stale"] != false {
            return None;
        }
        let mut list = ["queue", "give_up"].iter().flat_map(|k| doc[*k].as_array().into_iter().flatten()).collect::<Vec<_>>();
        list.retain(|e| e["session_id"].is_string());
        self.0.retain(|sid, _| list.iter().any(|e| e["session_id"] == sid.as_str() && rank(e["step"].as_str().unwrap_or("")) > 0));
        let head = head(doc)?;
        let (sid, step) = (head["session_id"].as_str()?, head["step"].as_str()?);
        let r = rank(step);
        if r <= self.0.get(sid).copied().unwrap_or(0) {
            return None;
        }
        self.0.insert(sid.to_string(), r);
        Some(step.to_string())
    }
}

/// Whether the red block is in the dim half of a pulse, `since` it began.
pub fn pulse_dim(since: Duration) -> bool {
    since < PULSE_FOR && (since.as_millis() / PULSE_HALF.as_millis()) % 2 == 1
}

/// When each of the queue's files last changed.
pub type Marks = [Option<SystemTime>; 4];

/// When to read.
#[derive(Default)]
pub struct Pace {
    last: Option<(Marks, i64)>,
    /// When the screen was last found locked.
    locked: Option<i64>,
}

impl Pace {
    /// Whether to read now: a file changed or [`EVERY`] has gone by, hatter
    /// has a copy not yet stale, and the screen is not locked. `locked` is
    /// asked only when a read is otherwise due, and once found locked not
    /// again for [`LOCKED_EVERY`].
    pub fn due(&mut self, marks: &Marks, now: i64, locked: impl FnOnce() -> bool) -> bool {
        let Some(copy) = marks[0].and_then(epoch) else { return false };
        let new = self.last.as_ref().is_none_or(|(m, _)| m != marks);
        let time = self.last.as_ref().is_none_or(|(_, t)| now - t >= EVERY || now < *t);
        if !new && (!time || now - copy > STALE) {
            return false;
        }
        if self.locked.is_some_and(|t| (0..LOCKED_EVERY).contains(&(now - t))) {
            return false;
        }
        if locked() {
            self.locked = Some(now);
            return false;
        }
        self.locked = None;
        self.last = Some((*marks, now));
        true
    }
}

fn epoch(t: SystemTime) -> Option<i64> {
    t.duration_since(SystemTime::UNIX_EPOCH).ok().map(|d| d.as_secs() as i64)
}

pub fn clock_now() -> i64 {
    epoch(SystemTime::now()).unwrap_or(0)
}

/// Where hatter keeps the queue: QUEUE_DIR in bin/hatter, run with this
/// process's environment.
fn dir() -> Option<PathBuf> {
    let state = std::env::var_os("XDG_STATE_HOME")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| Some(Path::new(&std::env::var_os("HOME")?).join(".local/state")))?;
    Some(state.join("hatter/queue"))
}

fn marks(dir: &Path) -> Marks {
    ["snapshot.json", "passed", "let-go", "back"].map(|f| std::fs::metadata(dir.join(f)).and_then(|m| m.modified()).ok())
}

/// The last document read, and how many there have been.
#[derive(Default)]
pub struct Queue {
    doc: Mutex<Option<Value>>,
    reads: AtomicU64,
    /// When the popover last hid itself, for a click on the icon that hid it.
    hidden: Mutex<Option<Instant>>,
}

impl Queue {
    fn get(&self) -> Option<Value> {
        self.doc.lock().expect("queue lock").clone()
    }
}

/// The queue as it stands now, or null before the first read.
#[tauri::command]
pub fn queue(q: tauri::State<'_, Queue>) -> Value {
    q.get().map_or(Value::Null, |d| at(&d, clock_now()))
}

/// Close the popover.
#[tauri::command]
pub fn queue_close(app: AppHandle) {
    hide(&app);
}

/// Hide the popover, and tell its page: a question it had open must not be
/// there, half answered, the next time.
fn hide(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("queue") {
        let _ = w.hide();
        let _ = app.emit_to("queue", "queue_hidden", ());
    }
}

/// Bring the main window forward, from the popover.
#[tauri::command]
pub fn open_main(app: AppHandle) {
    queue_close(app.clone());
    crate::show_main(&app);
}

/// Start both threads.
pub fn watch(app: &AppHandle) {
    let a = app.clone();
    std::thread::spawn(move || read_loop(a));
    let a = app.clone();
    std::thread::spawn(move || tick_loop(a));
}

fn read_loop(app: AppHandle) {
    let Some(dir) = dir() else { return };
    let mut pace = Pace::default();
    loop {
        if pace.due(&marks(&dir), clock_now(), crate::panels::screen_locked) {
            let r = crate::locate().and_then(|(bin, path)| crate::run_doc(&bin, &path, &["next", "--json", "--no-refresh"], SCHEMA, TIMEOUT));
            let q = app.state::<Queue>();
            match r {
                Ok(doc) => {
                    *q.doc.lock().expect("queue lock") = Some(doc);
                    q.reads.fetch_add(1, Ordering::SeqCst);
                }
                // The last document counts on, and goes stale by itself.
                Err(e) => eprintln!("hatter queue: {e}"),
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn tick_loop(app: AppHandle) {
    let mut said = Said::default();
    let mut shown: Option<(Bar, traybar::Phase)> = None;
    let mut sent: Option<(u64, String)> = None;
    let mut pulse: Option<Instant> = None;
    loop {
        let q = app.state::<Queue>();
        let doc = q.get().map_or_else(|| json!({"stale": true, "fetched": null}), |d| at(&d, clock_now()));
        let b = bar(&doc);
        if let Some(step) = said.rise(&doc) {
            if step == "now" {
                pulse = Some(Instant::now());
            }
            announce(&app, &b.label);
        }
        if b.look != Look::RedBlock {
            pulse = None;
        }
        let phase = if traybar::reduce_motion() {
            traybar::Phase::Outlined
        } else if pulse.is_some_and(|p| pulse_dim(p.elapsed())) {
            traybar::Phase::Dim
        } else {
            traybar::Phase::Solid
        };
        // Only the red block has phases; the rest never redraw for one.
        let phase = if b.look == Look::RedBlock { phase } else { traybar::Phase::Solid };
        if shown.as_ref() != Some(&(b.clone(), phase)) && traybar::show(&app, &b, phase) {
            shown = Some((b, phase));
        }
        // The pages count seconds themselves: they are told of a new read
        // and of a change of step.
        let state = (q.reads.load(Ordering::SeqCst), steps(&doc));
        if sent.as_ref() != Some(&state) {
            let _ = app.emit("queue", &doc);
            sent = Some(state);
        }
        let pulsing = pulse.is_some_and(|p| p.elapsed() < PULSE_FOR + PULSE_HALF);
        std::thread::sleep(if pulsing { PULSE_HALF / 4 } else { Duration::from_millis(500) });
    }
}

/// Who is in the document and at which step, for telling a change.
fn steps(doc: &Value) -> String {
    let mut out = doc["stale"].to_string();
    for k in ["queue", "give_up", "short", "let_go"] {
        for e in doc[k].as_array().into_iter().flatten() {
            out += &format!("|{k}:{}:{}", e["session_id"], e["step"]);
        }
    }
    out + &format!("|{}", doc["current"]["step"])
}

/// Say a step once, in one window: the popover when it is open, else the
/// main window. With neither, the menu bar item's label carries it. The
/// event names its window: a page hears events meant for another one too.
fn announce(app: &AppHandle, text: &str) {
    for label in ["queue", "main"] {
        if let Some(w) = app.get_webview_window(label) {
            if w.is_visible().unwrap_or(false) {
                let _ = app.emit_to(label, "queue_step", json!({"to": label, "text": text}));
                return;
            }
        }
    }
}

const WIDTH: f64 = 400.0;
const HEIGHT: f64 = 460.0;

/// A rectangle from its top left corner.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Area {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Area {
    fn has(&self, x: f64, y: f64) -> bool {
        x >= self.x && x < self.x + self.w && y >= self.y && y < self.y + self.h
    }
}

/// The icon and the screen to open on, all in points: the screen the mouse
/// is on, since the click was there. macOS shows the icon on every screen's
/// bar but has one place for it; on another screen the mouse stands for it.
pub fn icon_on(icon: Option<Area>, mouse: (f64, f64), screens: &[Area]) -> Option<(Area, Area)> {
    let on = |x: f64, y: f64| screens.iter().find(|s| s.has(x, y)).copied();
    let of_icon = icon.and_then(|i| on(i.x + i.w / 2.0, i.y + i.h / 2.0));
    let screen = on(mouse.0, mouse.1).or(of_icon).or(screens.first().copied())?;
    let icon = match icon {
        Some(i) if of_icon == Some(screen) => i,
        _ => Area { x: mouse.0, y: screen.y, w: 0.0, h: icon.map_or(24.0, |i| i.h) },
    };
    Some((icon, screen))
}

/// The popover's top left corner: centred on the icon and kept on its
/// screen, under a menu bar at the top or above a taskbar at the bottom.
/// `unit` is how many of the areas' units make a point.
pub fn place(icon: Area, screen: Area, unit: f64) -> (f64, f64) {
    let (w, h, margin, gap) = (WIDTH * unit, HEIGHT * unit, 8.0 * unit, 4.0 * unit);
    let x = (icon.x + icon.w / 2.0 - w / 2.0).min(screen.x + screen.w - w - margin).max(screen.x + margin);
    let y = if icon.y < screen.y + screen.h / 2.0 { icon.y + icon.h + gap } else { icon.y - h - gap };
    (x, y)
}

/// Where a click on the icon opens the popover. Main thread only.
#[cfg(target_os = "macos")]
fn spot(app: &AppHandle, _: Rect) -> Option<Position> {
    let (x, y) = traybar::anchor(app).map(|(icon, screen)| place(icon, screen, 1.0))?;
    Some(LogicalPosition::new(x, y).into())
}

/// Elsewhere every number is in pixels already.
#[cfg(not(target_os = "macos"))]
fn spot(app: &AppHandle, rect: Rect) -> Option<Position> {
    let (at, size) = (rect.position.to_physical::<f64>(1.0), rect.size.to_physical::<f64>(1.0));
    let m = app.monitor_from_point(at.x, at.y).ok().flatten().or_else(|| app.primary_monitor().ok().flatten())?;
    let screen = Area { x: m.position().x as f64, y: m.position().y as f64, w: m.size().width as f64, h: m.size().height as f64 };
    let (x, y) = place(Area { x: at.x, y: at.y, w: size.width, h: size.height }, screen, m.scale_factor());
    Some(tauri::PhysicalPosition::new(x, y).into())
}

/// The popover lost the keyboard: it goes, as a menu would.
pub fn blurred(app: &AppHandle) {
    if app.get_webview_window("queue").is_some() {
        hide(app);
        *app.state::<Queue>().hidden.lock().expect("queue lock") = Some(Instant::now());
    }
}

/// A click on the menu bar icon: the popover opens under it, or closes. The
/// click that closes it takes the keyboard from it first, so one that hid a
/// moment ago stays hidden. Built on a thread of its own, as the Settings
/// window is.
pub fn toggle(app: &AppHandle, rect: Rect) {
    let just_hid = app.state::<Queue>().hidden.lock().expect("queue lock").take().is_some_and(|t| t.elapsed() < Duration::from_millis(400));
    if let Some(w) = app.get_webview_window("queue") {
        if just_hid || w.is_visible().unwrap_or(false) {
            hide(app);
            return;
        }
    }
    let spot = spot(app, rect);
    let app = app.clone();
    std::thread::spawn(move || {
        let w = match app.get_webview_window("queue") {
            Some(w) => w,
            None => match WebviewWindowBuilder::new(&app, "queue", WebviewUrl::App("queue.html".into()))
                .title("hatter: next sessions")
                .inner_size(WIDTH, HEIGHT)
                .decorations(false)
                .resizable(false)
                .always_on_top(true)
                .skip_taskbar(true)
                .visible(false)
                .theme(crate::theme_now(&app))
                .build()
            {
                Ok(w) => w,
                Err(e) => return eprintln!("hatter queue window: {e}"),
            },
        };
        if let Some(p) = spot {
            let _ = w.set_position(p);
        }
        let _ = w.show();
        let _ = w.set_focus();
        if let Some(d) = app.state::<Queue>().get() {
            let _ = app.emit_to("queue", "queue", at(&d, clock_now()));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn e(sid: &str, left: i64, slack: i64, step: &str) -> Value {
        json!({"session_id": sid, "hat": "dev", "group": "Web app", "workspace": "webapp-docs", "tab": sid,
               "left": left, "slack": slack, "step": step, "loss": "context", "ctx": 231_000, "recache_tokens": 231_000})
    }
    fn doc(queue: Vec<Value>) -> Value {
        json!({"schema": 1, "now": 1000, "fetched": 990, "age": 10, "stale": false, "queue": queue,
               "give_up": [], "lost": [], "short": [], "let_go": [], "current": null,
               "counts": {"working": 0, "warm": 1, "cold": 0}})
    }

    #[test]
    fn time_moves_on_and_steps_with_it() {
        let d = doc(vec![e("a", 700, 400, "heads-up"), e("b", 60, 50, "now")]);
        let l = at(&d, 1070);
        assert_eq!(l["queue"].as_array().unwrap().len(), 1, "b's deadline passed: no claim about it");
        assert_eq!((l["queue"][0]["left"].as_i64(), l["queue"][0]["slack"].as_i64()), (Some(630), Some(330)));
        assert_eq!(l["queue"][0]["step"], "heads-up");
        assert_eq!(at(&d, 1100)["queue"][0]["step"], "soon", "slack 300");
        assert_eq!(at(&d, 1099)["queue"][0]["step"], "heads-up", "slack 301");
        let long = doc(vec![e("a", 1000, 200, "soon")]);
        assert_eq!(at(&long, 1080)["queue"][0]["step"], "now", "slack 120");
        assert_eq!(at(&long, 1079)["queue"][0]["step"], "soon", "slack 121");
    }

    #[test]
    fn calm_stays_calm_until_hatter_says_heads_up() {
        let d = doc(vec![e("a", 2000, 1810, "calm")]);
        assert_eq!(at(&d, 1100)["queue"][0]["step"], "calm");
    }

    #[test]
    fn an_old_read_claims_nothing() {
        let d = doc(vec![e("a", 2000, 1900, "calm")]);
        let ok = at(&d, 990 + STALE);
        assert_eq!((ok["stale"].as_bool(), ok["queue"].as_array().unwrap().len()), (Some(false), 1));
        let old = at(&d, 991 + STALE);
        assert_eq!((old["stale"].as_bool(), old["queue"].as_array().unwrap().len()), (Some(true), 0));
        assert_eq!(old["counts"], Value::Null);
        assert_eq!(bar(&old).text, "", "the icon alone");
        assert_eq!(at(&d, 900)["stale"], true, "the clock went back");
        let mut never = d.clone();
        never["fetched"] = Value::Null;
        assert_eq!(at(&never, 1000)["stale"], true);
    }

    #[test]
    fn the_session_you_are_in_steps_by_its_time_left() {
        let mut d = doc(vec![]);
        d["current"] = e("me", 330, 0, "heads-up");
        d["current"]["slack"] = Value::Null;
        assert_eq!(at(&d, 1000)["current"]["step"], "heads-up");
        assert_eq!(at(&d, 1030)["current"]["step"], "soon");
        assert_eq!(at(&d, 1400)["current"], Value::Null);
        d["current"]["step"] = Value::Null;
        d["current"]["left"] = Value::Null;
        assert_eq!(at(&d, 1030)["current"]["step"], Value::Null, "a cold one claims no step");
    }

    #[test]
    fn the_bar_at_each_step() {
        let b = |left, slack, step| bar(&doc(vec![e("guide", left, slack, step)]));
        assert_eq!((b(2580, 2400, "calm").look, b(2580, 2400, "calm").text), (Look::Plain, "guide 43m".into()));
        assert_eq!((b(1500, 1320, "heads-up").look, b(1500, 1320, "heads-up").text), (Look::Amber, "heads-up  guide 25m".into()));
        assert_eq!((b(460, 280, "soon").look, b(460, 280, "soon").text), (Look::AmberBlock, "soon  guide  7:40 · ▲ 231k".into()));
        assert_eq!((b(250, 70, "now").look, b(250, 70, "now").text), (Look::RedBlock, "GO  guide  4:10 · loses context".into()));
        assert_eq!(b(250, 70, "now").label, "hatter, go now to guide, 4 minutes left, then it loses its context");
        let mut money = e("guide", 460, 280, "soon");
        money["loss"] = json!("money");
        assert_eq!(bar(&doc(vec![money.clone()])).text, "soon  guide  7:40 · 231k", "no mark when only money is lost");
        money["step"] = json!("now");
        assert_eq!(bar(&doc(vec![money])).text, "GO  guide  7:40 · re-caches 231k");
    }

    #[test]
    fn nothing_due_says_so_only_when_something_is_warm() {
        let mut d = doc(vec![]);
        assert_eq!(bar(&d).text, "all warm");
        d["counts"] = json!({"working": 2, "warm": 3, "cold": 1});
        assert_eq!(bar(&d).text, "all warm · 2 working");
        d["counts"] = json!({"working": 0, "warm": 0, "cold": 4});
        assert_eq!(bar(&d).text, "", "all cold is not all warm");
    }

    #[test]
    fn every_step_differs_in_words() {
        for f in [|b: &Bar| b.text.clone(), |b: &Bar| b.label.clone()] {
            let mut seen: Vec<String> =
                ["calm", "heads-up", "soon", "now"].iter().map(|s| f(&bar(&doc(vec![e("guide", 1500, 1300, s)])))).collect();
            seen.sort();
            seen.dedup();
            assert_eq!(seen.len(), 4, "{seen:?}");
        }
    }

    fn under(sid: &str, left: i64) -> Value {
        let mut x = e(sid, left, left - 180, "now");
        x["under_visit"] = json!(true);
        x
    }

    #[test]
    fn go_counts_on_through_the_last_visit() {
        let queued = bar(&doc(vec![e("guide", 181, 1, "now")]));
        let mut d = doc(vec![]);
        d["give_up"] = json!([under("guide", 179)]);
        let after = bar(&d);
        assert_eq!((queued.look, queued.text.as_str()), (Look::RedBlock, "GO  guide  3:01 · loses context"));
        assert_eq!((after.look, after.text.as_str()), (Look::RedBlock, "GO  guide  2:59 · loses context"));
        assert!(after.label.starts_with("hatter, go now to guide"));
        // With others queued behind it too, whatever their step.
        d["queue"] = json!([e("notes", 300, 120, "now")]);
        d["give_up"] = json!([under("guide", 150)]);
        assert_eq!(bar(&at(&d, 1100)).text, "GO  guide  0:50 · loses context");
        assert_eq!(bar(&at(&d, 1150)).text, "GO  notes  2:30 · loses context", "past its deadline the next one shows");
    }

    #[test]
    fn one_given_up_for_the_others_or_just_left_does_not_go_first() {
        let mut d = doc(vec![e("notes", 400, 220, "soon")]);
        d["give_up"] = json!([e("cheap", 390, 210, "soon")]);
        assert_eq!(head(&d).unwrap()["session_id"], "notes");
        let mut left = under("just left", 100);
        left["held"] = json!(true);
        d["give_up"] = json!([left]);
        assert_eq!(head(&d).unwrap()["session_id"], "notes");
        d["queue"] = json!([]);
        assert_eq!(head(&d).unwrap()["session_id"], "just left", "nothing else to go to");
        d["stale"] = json!(true);
        assert_eq!(head(&d), None);
    }

    #[test]
    fn moving_to_the_last_visit_is_not_said_again() {
        let mut s = Said::default();
        assert_eq!(s.rise(&doc(vec![e("a", 200, 20, "now")])).as_deref(), Some("now"));
        let mut d = doc(vec![]);
        d["give_up"] = json!([under("a", 170)]);
        assert_eq!(s.rise(&d), None);
        d["give_up"] = json!([under("b", 170)]);
        assert_eq!(s.rise(&d).as_deref(), Some("now"), "one first seen there is said");
    }

    #[test]
    fn a_long_name_is_cut_and_a_missing_one_falls_back() {
        let mut x = e("a", 2580, 2400, "calm");
        x["tab"] = json!("a very long tab name indeed");
        assert_eq!(bar(&doc(vec![x.clone()])).text, "a very long tab n… 43m");
        x["tab"] = json!("");
        assert_eq!(bar(&doc(vec![x])).text, "webapp-docs 43m");
    }

    #[test]
    fn a_step_is_said_once_as_it_rises() {
        let mut s = Said::default();
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "calm")])), None);
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "soon")])).as_deref(), Some("soon"));
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "soon")])), None, "once");
        // Another takes the front, then this one comes back.
        assert_eq!(s.rise(&doc(vec![e("b", 1, 1, "soon"), e("a", 1, 1, "soon")])).as_deref(), Some("soon"));
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "soon"), e("b", 1, 1, "soon")])), None, "not again");
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "now")])).as_deref(), Some("now"));
        // Answered and back in the queue later: it starts over.
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "calm")])), None);
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "now")])).as_deref(), Some("now"), "a skipped step still says");
        // A stale read in between forgets nothing.
        let mut old = doc(vec![]);
        old["stale"] = json!(true);
        assert_eq!(s.rise(&old), None);
        assert_eq!(s.rise(&doc(vec![e("a", 1, 1, "now")])), None);
    }

    #[test]
    fn three_pulses_then_solid() {
        let dim: Vec<bool> = (0..8).map(|i| pulse_dim(PULSE_HALF * i)).collect();
        assert_eq!(dim, [false, true, false, true, false, true, false, false]);
    }

    #[test]
    fn reads_on_a_change_or_in_time() {
        let t = |s: u64| Some(SystemTime::UNIX_EPOCH + Duration::from_secs(s));
        let m: Marks = [t(1000), None, None, t(900)];
        let mut p = Pace::default();
        assert!(!p.due(&[None; 4], 1000, || false), "no copy yet");
        assert!(p.due(&m, 1001, || false), "the first read");
        assert!(!p.due(&m, 1010, || panic!("not asked when nothing is due")), "nothing changed");
        assert!(p.due(&m, 1031, || false), "in time");
        // A let-go or a move changes no snapshot: read it, however old the copy.
        assert!(p.due(&[t(1000), None, t(1100), t(900)], 1100, || false), "let go");
        assert!(p.due(&[t(1000), t(1110), t(1100), t(1110)], 1110, || false), "Next");
        let back = [t(1000), t(1110), t(1100), None];
        assert!(p.due(&back, 1120, || false), "Back removes its record");
        assert!(!p.due(&back, 1000 + STALE + 1, || false), "a stale copy is not read again and again");
    }

    #[test]
    fn a_locked_screen_is_not_asked_about_every_second() {
        let m: Marks = [Some(SystemTime::UNIX_EPOCH + Duration::from_secs(1000)), None, None, None];
        let (mut p, asked) = (Pace::default(), std::cell::Cell::new(0));
        for now in 1000..1060 {
            assert!(!p.due(&m, now, || { asked.set(asked.get() + 1); true }));
        }
        assert_eq!(asked.get(), 60 / LOCKED_EVERY);
        assert!(p.due(&m, 1060, || false), "unlocked: read soon after");
    }

    #[test]
    fn the_countdown_never_writes_the_shared_tooltip() {
        assert!(!include_str!("traybar.rs").contains("set_tooltip"), "wake.rs and the keys own it, on every system");
    }

    #[test]
    fn times_and_tokens_read_as_hatters() {
        assert_eq!([clock(0), clock(65), clock(599), clock(600), clock(3599), clock(3660)], ["0:00", "1:05", "9:59", "10m", "59m", "1h01m"]);
        assert_eq!([tokens(900), tokens(142_000), tokens(999_600), tokens(1_240_000)], ["900", "142k", "1M", "1.2M"]);
    }

    const A: Area = Area { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 };
    const B: Area = Area { x: 1440.0, y: -100.0, w: 1920.0, h: 1080.0 };
    fn icon(x: f64, y: f64) -> Area {
        Area { x, y, w: 40.0, h: 24.0 }
    }

    #[test]
    fn the_popover_stays_on_the_screen() {
        assert_eq!(place(icon(500.0, 0.0), A, 1.0), (320.0, 28.0));
        assert_eq!(place(icon(1400.0, 0.0), A, 1.0), (1032.0, 28.0), "the right edge");
        assert_eq!(place(icon(1450.0, -100.0), B, 1.0), (1448.0, -72.0), "the second screen's left edge");
        assert_eq!(place(icon(500.0, 870.0), A, 1.0), (320.0, 406.0), "above a taskbar");
        let px = Area { x: 0.0, y: 0.0, w: 2880.0, h: 1800.0 };
        assert_eq!(place(Area { x: 1000.0, y: 0.0, w: 80.0, h: 48.0 }, px, 2.0), (640.0, 56.0), "in pixels at twice the scale");
    }

    #[test]
    fn it_opens_on_the_screen_that_was_clicked() {
        let i = icon(1200.0, 0.0);
        assert_eq!(icon_on(Some(i), (1210.0, 5.0), &[A, B]), Some((i, A)));
        let (at, on) = icon_on(Some(i), (2000.0, -95.0), &[A, B]).unwrap();
        assert_eq!((at.x, at.y, on), (2000.0, -100.0, B), "the icon's one place is on the other screen");
        assert_eq!(icon_on(Some(i), (-50.0, 5.0), &[A, B]), Some((i, A)), "the mouse on no screen");
        assert_eq!(icon_on(None, (5.0, 5.0), &[]), None);
    }
}
