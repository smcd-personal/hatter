//! The hatter desktop app. The page asks for data through a fixed list of
//! commands; each one runs `hatter` with arguments fixed here, never text the
//! page sent. See docs/gui.md.

use std::ffi::OsString;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use serde_json::{json, Value};
use tauri::image::Image;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, Theme, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};

pub mod actions;
pub mod armed;
pub mod panels;
pub mod queue;
pub mod settings;
pub mod shot;
pub mod traybar;
pub mod wake;
use settings::Settings;

/// The `state --json` schema this app understands (docs/state-json.md).
const SCHEMA: u64 = 1;

/// How long `hatter state --json` may take. hatter gives each server 30
/// seconds, but only when `perl` is present, and nothing caps a hang before
/// it reaches a server.
const STATE_TIMEOUT: Duration = Duration::from_secs(90);

/// How long going to a tab may take: one ssh to the hat, then cmux.
const GOTO_TIMEOUT: Duration = Duration::from_secs(30);

/// How long a key's hatter run may take. Next goes to the queue it already
/// has, but a queue too old to go by is read again first, over ssh.
const KEY_TIMEOUT: Duration = Duration::from_secs(60);

/// The most of hatter's stderr shown to the page.
const STDERR_MAX: usize = 400;

/// Where hatter and its tools usually live. An app started from Finder gets
/// a PATH of only the system directories, which has none of these.
fn extra_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push(Path::new(&home).join(".local/bin"));
    }
    dirs.push(PathBuf::from("/opt/homebrew/bin"));
    dirs.push(PathBuf::from("/usr/local/bin"));
    // The cmux CLI lives inside its app bundle; going to a tab needs it.
    dirs.push(PathBuf::from(
        "/Applications/cmux.app/Contents/Resources/bin",
    ));
    dirs
}

/// The PATH to search and to give hatter: this process's PATH, then any of
/// `extra` it lacks. hatter needs jq, ssh and perl from the same places.
/// Empty and relative entries are dropped: they would be resolved against
/// whatever directory the app happens to start in.
pub fn child_path(current: Option<OsString>, extra: &[PathBuf]) -> Result<OsString, String> {
    let mut dirs: Vec<PathBuf> = current
        .map(|p| {
            std::env::split_paths(&p)
                .filter(|d| d.is_absolute())
                .collect()
        })
        .unwrap_or_default();
    for d in extra {
        if !dirs.contains(d) {
            dirs.push(d.clone());
        }
    }
    std::env::join_paths(dirs).map_err(|e| format!("could not build a PATH for hatter: {e}"))
}

/// Find the hatter to run: `HATTER_BIN` if set, else the first `hatter` on
/// `path`.
pub fn find_hatter(override_bin: Option<OsString>, path: &OsString) -> Result<PathBuf, String> {
    if let Some(bin) = override_bin.filter(|b| !b.is_empty()) {
        let bin = PathBuf::from(bin);
        return if bin.is_file() {
            Ok(bin)
        } else {
            Err(format!(
                "HATTER_BIN is {}, which is not a file",
                bin.display()
            ))
        };
    }
    std::env::split_paths(path)
        .filter(|d| d.is_absolute())
        .map(|d| d.join("hatter"))
        .find(|p| p.is_file())
        .ok_or_else(|| {
            "hatter was not found. Install it to ~/.local/bin, or set HATTER_BIN.".to_string()
        })
}

/// Run `hatter <args>` with no stdin, and return how it ended with its
/// stdout and stderr. A run that takes longer than `timeout` is killed and
/// reported.
fn capture(
    bin: &Path,
    path: &OsString,
    args: &[&str],
    timeout: Duration,
) -> Result<(ExitStatus, Vec<u8>, Vec<u8>), String> {
    let child = start(bin, path, args, Stdio::null())?;
    finish(child, &format!("hatter {}", args.join(" ")), timeout)
}

/// Start `hatter <args>` with both outputs piped, in its own process group.
fn start(bin: &Path, path: &OsString, args: &[&str], stdin: Stdio) -> Result<Child, String> {
    let mut cmd = Command::new(bin);
    cmd.args(args)
        .env("PATH", path)
        .stdin(stdin)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // Its own process group, so a run that is stopped takes what it started
    // with it: an ssh, a cloudflared login, the rest of a restore.
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    cmd.spawn()
        .map_err(|e| format!("could not run {}: {e}", bin.display()))
}

/// Kill a run and everything it started, and wait for it.
fn stop(child: &mut Child) {
    #[cfg(unix)]
    unsafe {
        // The group's id is the child's pid (process_group(0)).
        libc::killpg(child.id() as libc::pid_t, libc::SIGKILL);
    }
    let _ = child.kill();
    let _ = child.wait();
}

/// Wait for a run started with `start`, and return how it ended with its
/// stdout and stderr.
fn finish(
    mut child: Child,
    what: &str,
    timeout: Duration,
) -> Result<(ExitStatus, Vec<u8>, Vec<u8>), String> {
    // Read both pipes on their own threads, so a child that fills one pipe
    // can't stall while this thread waits on the clock.
    let mut out_pipe = child.stdout.take().expect("stdout is piped");
    let mut err_pipe = child.stderr.take().expect("stderr is piped");
    let out_reader = std::thread::spawn(move || {
        let mut v = Vec::new();
        let _ = out_pipe.read_to_end(&mut v);
        v
    });
    let err_reader = std::thread::spawn(move || {
        let mut v = Vec::new();
        let _ = err_pipe.read_to_end(&mut v);
        v
    });
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if start.elapsed() >= timeout => {
                stop(&mut child);
                return Err(format!(
                    "{what} gave no answer in {}s, so it was stopped",
                    timeout.as_secs()
                ));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(10)),
            Err(e) => return Err(format!("lost track of hatter: {e}")),
        }
    };
    let stdout = out_reader.join().unwrap_or_default();
    let stderr = err_reader.join().unwrap_or_default();
    Ok((status, stdout, stderr))
}

/// Run `hatter <args>` and return its stdout. A run that takes longer than
/// `timeout` is killed and reported; a non-zero exit is reported with the
/// start of its stderr.
pub fn run_hatter(
    bin: &Path,
    path: &OsString,
    args: &[&str],
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    answer(&format!("hatter {}", args.join(" ")), capture(bin, path, args, timeout)?)
}

/// A finished run's stdout, or its failure with the start of its stderr.
fn answer(what: &str, (status, stdout, stderr): (ExitStatus, Vec<u8>, Vec<u8>)) -> Result<Vec<u8>, String> {
    if !status.success() {
        let code = status
            .code()
            .map_or("a signal".to_string(), |c| c.to_string());
        let err = String::from_utf8_lossy(&stderr);
        let err = err.trim();
        let err: String = if err.chars().count() > STDERR_MAX {
            err.chars().take(STDERR_MAX).collect::<String>() + "…"
        } else {
            err.to_string()
        };
        return Err(if err.is_empty() {
            format!("{what} exited with {code}")
        } else {
            format!("{what} exited with {code}: {err}")
        });
    }
    Ok(stdout)
}

/// What an action shows the person: no more than this much of each stream.
const ACTION_OUTPUT_MAX: usize = 20_000;

fn clip(b: &[u8]) -> String {
    let s = String::from_utf8_lossy(b);
    // The end is what matters most: where it stopped and why.
    let n = s.chars().count();
    if n > ACTION_OUTPUT_MAX {
        "…".to_string() + &s.chars().skip(n - ACTION_OUTPUT_MAX).collect::<String>()
    } else {
        s.into_owned()
    }
}

/// The command line an action would run, as the page shows it: each
/// argument quoted when it has a space or a quote in it.
pub fn shown(argv: &[String]) -> String {
    let mut out = vec!["hatter".to_string()];
    for a in argv {
        if a.chars().any(|c| c.is_whitespace() || "'\"\\$`".contains(c)) {
            out.push(format!("'{}'", a.replace('\'', "'\\''")));
        } else {
            out.push(a.clone());
        }
    }
    out.join(" ")
}

/// Run one action (actions.rs) and report it whole, a failure included:
/// the command, its exit code (null when stopped by a signal), stdout and
/// stderr. Only a refused action or a run that could not start is an Err.
pub fn act(
    bin: &Path,
    path: &OsString,
    name: &str,
    args: &serde_json::Map<String, Value>,
) -> Result<Value, String> {
    let argv = actions::plan(name, args)?;
    let timeout = actions::find(name).expect("plan found it").timeout;
    let refs: Vec<&str> = argv.iter().map(String::as_str).collect();
    let (status, stdout, stderr) = capture(bin, path, &refs, timeout)?;
    Ok(json!({
        "command": shown(&argv),
        "code": status.code(),
        "stdout": clip(&stdout),
        "stderr": clip(&stderr),
    }))
}

/// Run `hatter <args>`, which prints one JSON document, and return it if its
/// `schema` is the one this app reads.
pub fn run_doc(
    bin: &Path,
    path: &OsString,
    args: &[&str],
    schema: u64,
    timeout: Duration,
) -> Result<Value, String> {
    let what = format!("hatter {}", args.join(" "));
    let stdout = run_hatter(bin, path, args, timeout)?;
    let doc: Value = serde_json::from_slice(&stdout)
        .map_err(|e| format!("{what} printed something that is not JSON: {e}"))?;
    match doc.get("schema").and_then(Value::as_u64) {
        Some(n) if n == schema => Ok(doc),
        Some(n) => Err(format!(
            "{what} is schema {n}; this app reads schema {schema}. Update the app."
        )),
        None => Err(format!("{what} has no schema number")),
    }
}

/// Run `hatter state --json` and return the document.
pub fn run_state(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    run_doc(bin, path, &["state", "--json"], SCHEMA, timeout)
}

/// The `creds --json` schemas this app reads (docs/creds-json.md).
const CREDS_SCHEMA: u64 = 1;

/// Reading the logins asks cswap and Codex for usage; Codex is given 15
/// seconds.
const CREDS_TIMEOUT: Duration = Duration::from_secs(60);

/// `hatter creds list --json`: the logins on this machine. No tokens.
pub fn run_creds(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    run_doc(bin, path, &["creds", "list", "--json"], CREDS_SCHEMA, timeout)
}

/// `hatter creds status --json`: each hat's token state, every hat at once.
pub fn run_creds_status(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    run_doc(bin, path, &["creds", "status", "--json"], CREDS_SCHEMA, timeout)
}

/// The `autosave status --json` and `history --json` schemas this app reads
/// (docs/gui.md, Health and history).
const HEALTH_SCHEMA: u64 = 1;
const HISTORY_SCHEMA: u64 = 1;

/// Neither reaches a server: health asks launchd, history reads local files.
const LOCAL_TIMEOUT: Duration = Duration::from_secs(30);

/// The `panel list --json` schema this app reads (docs/gui.md, Event panels).
const PANEL_SCHEMA: u64 = 1;

/// `hatter panel list --json`: the events waiting for a panel.
pub fn run_panels(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    run_doc(bin, path, &["panel", "list", "--json"], PANEL_SCHEMA, timeout)
}

/// Look at the events' directory every few seconds, for as long as the app
/// runs, and bring the window forward with each new event once the screen
/// is unlocked (panels.rs). The page opens the panels named in the
/// "panels" event. A hatter that fails is tried again at the next change.
fn watch_panels(app: AppHandle) {
    let mut w = panels::Watch::default();
    let mut dir: Option<PathBuf> = None;
    // An event named before the page listens would be marked shown and
    // never drawn: wait until the page says it listens (panels_ready).
    while !PAGE_LISTENS.load(std::sync::atomic::Ordering::SeqCst) {
        std::thread::sleep(Duration::from_millis(200));
    }
    loop {
        let mtime = dir.as_deref().and_then(panels::dir_mtime);
        let locked = w.wants(mtime) && panels::screen_locked();
        if w.tick(mtime, locked) {
            if let Ok(doc) = locate().and_then(|(bin, path)| run_panels(&bin, &path, LOCAL_TIMEOUT)) {
                if dir.is_none() {
                    dir = doc["dir"].as_str().map(PathBuf::from);
                }
                let fresh = w.fresh(&doc);
                if !fresh.is_empty() {
                    show_main(&app);
                    let _ = app.emit("panels", fresh);
                }
            }
        }
        std::thread::sleep(panels::TICK);
    }
}

/// The picture the menu bar icon shows (#432).
#[derive(Clone, Copy, PartialEq, Eq)]
enum Pic {
    Plain,
    Spin(usize),
    Done { ok: bool, bright: bool },
}

/// Keep the menu bar icon in step with the watcher's wake records: yellow
/// and spinning while it brings everything back, green (or red) for a
/// minute after, plain otherwise. See wake.rs.
fn watch_wake(app: AppHandle) {
    let Ok(base) = Image::from_bytes(include_bytes!("../icons/tray.png")) else { return };
    let (w, h) = (base.width(), base.height());
    let frames = wake::Frames::new(base.rgba(), w, h);
    // Where the history is: the panels directory's parent, the autosave
    // directory. Asked again until hatter answers.
    let autosave = loop {
        let dir = locate().and_then(|(bin, path)| run_panels(&bin, &path, LOCAL_TIMEOUT)).ok().and_then(|doc| {
            doc["dir"].as_str().and_then(|d| Path::new(d).parent().map(Path::to_path_buf))
        });
        if let Some(d) = dir {
            break d;
        }
        std::thread::sleep(Duration::from_secs(30));
    };
    let mut mark = None;
    let mut last: Option<wake::Wake> = None;
    let mut shown = Pic::Plain;
    let mut tip = String::from("hatter");
    let mut flash: Option<(String, Instant)> = None;
    let mut step = 0usize;
    loop {
        let m = wake::history_mark(&autosave);
        if m != mark {
            mark = m;
            last = wake::latest(&autosave);
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs() as i64);
        let look = wake::look(last.as_ref(), now);
        let (pic, pause) = match look {
            wake::Look::Plain => (Pic::Plain, Duration::from_secs(1)),
            wake::Look::Recovering => {
                step = (step + 1) % wake::SPIN_STEPS;
                (Pic::Spin(step), wake::SPIN_TICK)
            }
            wake::Look::Done { ok } => {
                let id = last.as_ref().map_or("", |l| l.id.as_str());
                if flash.as_ref().is_none_or(|(f, _)| f != id) {
                    flash = Some((id.to_string(), Instant::now()));
                }
                let since = flash.as_ref().map_or(wake::FLASH_FOR, |(_, at)| at.elapsed());
                let pause = if since < wake::FLASH_FOR { Duration::from_millis(50) } else { Duration::from_secs(1) };
                (Pic::Done { ok, bright: wake::flash_bright(since) }, pause)
            }
        };
        if let Some(tray) = app.tray_by_id("main") {
            if pic != shown {
                let rgba = match pic {
                    Pic::Plain => None,
                    Pic::Spin(i) => Some(&frames.spin[i]),
                    Pic::Done { ok: true, bright: true } => Some(&frames.ok),
                    Pic::Done { ok: true, bright: false } => Some(&frames.ok_dim),
                    Pic::Done { ok: false, bright: true } => Some(&frames.bad),
                    Pic::Done { ok: false, bright: false } => Some(&frames.bad_dim),
                };
                let r = match rgba {
                    None => tray.set_icon_templated(Some(base.clone())),
                    Some(px) => tray.set_icon(Some(Image::new_owned(px.clone(), w, h))),
                };
                if r.is_ok() {
                    shown = pic;
                }
            }
            let t = wake::tooltip(&look, last.as_ref());
            if t != tip {
                let _ = tray.set_tooltip(Some(&t));
                tip = t;
            }
        }
        std::thread::sleep(pause);
    }
}

/// `hatter autosave status --json`: are the timer and the watcher running,
/// when each last did something, and each problem with its fix.
pub fn run_health(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    run_doc(bin, path, &["autosave", "status", "--json"], HEALTH_SCHEMA, timeout)
}

/// A `--since` hatter reads: 30m, 2h, 3d, a date, or a date and a time.
pub fn valid_since(s: &str) -> bool {
    let b = s.as_bytes();
    let digits = |r: std::ops::Range<usize>| b.get(r.clone()).is_some_and(|x| x.iter().all(u8::is_ascii_digit));
    let rel = s.len() >= 2 && s.len() <= 6 && digits(0..s.len() - 1) && matches!(b[s.len() - 1], b'm' | b'h' | b'd');
    let date = s.len() >= 10 && digits(0..4) && b[4] == b'-' && digits(5..7) && b[7] == b'-' && digits(8..10);
    let time = match s.len() {
        10 => true,
        16 => b[10] == b' ' && digits(11..13) && b[13] == b':' && digits(14..16),
        19 => b[10] == b' ' && digits(11..13) && b[13] == b':' && digits(14..16) && b[16] == b':' && digits(17..19),
        _ => false,
    };
    rel || (date && time)
}

/// The arguments of `hatter history --json` for the page's filters. Each
/// filter is one argument after its option, checked first; a filter that is
/// not on this list, or a value that fails its check, refuses the lot.
pub fn history_args(filters: &serde_json::Map<String, Value>) -> Result<Vec<String>, String> {
    let mut argv = vec!["history".to_string(), "--json".to_string()];
    for (k, v) in filters {
        if v.is_null() {
            continue;
        }
        let opt = match k.as_str() {
            "hat" | "workspace" | "tab" | "kind" | "since" => format!("--{k}"),
            "limit" => {
                let n = v.as_u64().filter(|n| *n <= 100_000).ok_or_else(|| format!("not a limit: {v}"))?;
                argv.extend(["--limit".to_string(), n.to_string()]);
                continue;
            }
            _ => return Err(format!("not a history filter: {k:?}")),
        };
        let s = v.as_str().ok_or_else(|| format!("{k} is not text: {v}"))?;
        if s.is_empty() {
            continue;
        }
        // Each value follows its option, so one that starts with `-` (a
        // login shell's tab is "-zsh") is still a value, not an option.
        if s.len() > 256 || s.chars().any(char::is_control) {
            return Err(format!("not a {k}: {s:?}"));
        }
        if k == "since" && !valid_since(s) {
            return Err(format!("not a time hatter reads: {s:?} (try 30m, 2h, 3d or 2026-01-02)"));
        }
        argv.extend([opt, s.to_string()]);
    }
    Ok(argv)
}

/// `hatter history --json` with the page's filters: what the watcher and
/// autosave did, and the cmux events, newest first.
pub fn run_history(
    bin: &Path,
    path: &OsString,
    filters: &serde_json::Map<String, Value>,
    timeout: Duration,
) -> Result<Value, String> {
    let argv = history_args(filters)?;
    let refs: Vec<&str> = argv.iter().map(String::as_str).collect();
    run_doc(bin, path, &refs, HISTORY_SCHEMA, timeout)
}

/// A hat name the page may pass. hatter takes any name for a hat, so this
/// only refuses what could do harm as one argument: nothing, an option
/// (a leading `-`), or control characters.
pub fn valid_hat(hat: &str) -> bool {
    !hat.is_empty()
        && hat.len() <= 256
        && !hat.starts_with('-')
        && !hat.chars().any(char::is_control)
}

/// A tmux window id: `@` and digits, as state --json gives it.
pub fn valid_window(id: &str) -> bool {
    id.len() > 1
        && id.len() <= 12
        && id.starts_with('@')
        && id[1..].chars().all(|c| c.is_ascii_digit())
}

/// Go to one tab: `hatter ps <hat> --window <id> --go`.
pub fn run_goto(
    bin: &Path,
    path: &OsString,
    hat: &str,
    window: &str,
    timeout: Duration,
) -> Result<(), String> {
    if !valid_hat(hat) {
        return Err(format!("not a hat name: {hat:?}"));
    }
    if !valid_window(window) {
        return Err(format!("not a tmux window id: {window:?}"));
    }
    run_hatter(bin, path, &["ps", hat, "--window", window, "--go"], timeout).map(|_| ())
}

fn locate() -> Result<(PathBuf, OsString), String> {
    let path = child_path(std::env::var_os("PATH"), &extra_dirs())?;
    let bin = find_hatter(std::env::var_os("HATTER_BIN"), &path)?;
    Ok((bin, path))
}

/// The whole tree, and how long hatter took to make it.
#[tauri::command]
async fn state() -> Result<Value, String> {
    let r = tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        let start = Instant::now();
        let doc = run_state(&bin, &path, STATE_TIMEOUT)?;
        Ok(json!({ "ms": start.elapsed().as_millis() as u64, "doc": doc }))
    })
    .await
    .map_err(|e| format!("the state task failed: {e}"))?;
    shot::state_answered(&r);
    r
}

/// The logins, for the Credentials tab.
#[tauri::command]
async fn creds() -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        run_creds(&bin, &path, CREDS_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the creds task failed: {e}"))?
}

/// Each hat's token state, for the Credentials tab. Takes as long as the
/// slowest hat, so it gets the state timeout.
#[tauri::command]
async fn creds_status() -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        run_creds_status(&bin, &path, STATE_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the creds status task failed: {e}"))?
}

/// The timer's and the watcher's health, for the Health tab.
#[tauri::command]
async fn health() -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        run_health(&bin, &path, LOCAL_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the health task failed: {e}"))?
}

/// The history, filtered, for the Health tab.
#[tauri::command]
async fn history(filters: serde_json::Map<String, Value>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (bin, path) = locate()?;
        run_history(&bin, &path, &filters, LOCAL_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the history task failed: {e}"))?
}

/// Set once the main page listens for the "panels" event.
static PAGE_LISTENS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The page listens for the "panels" event now, so the watch may name events.
#[tauri::command]
fn panels_ready() {
    PAGE_LISTENS.store(true, std::sync::atomic::Ordering::SeqCst);
}

/// The events waiting for a panel, for the page.
#[tauri::command]
async fn panels() -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        run_panels(&bin, &path, LOCAL_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the panels task failed: {e}"))?
}

/// Go to a tab in the client, as `hatter find` would.
#[tauri::command]
async fn goto(hat: String, window: String) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (bin, path) = locate()?;
        run_goto(&bin, &path, &hat, &window, GOTO_TIMEOUT)
    })
    .await
    .map_err(|e| format!("the goto task failed: {e}"))?
}

/// The command an action would run, to show before running it.
#[tauri::command]
fn plan_action(action: String, args: serde_json::Map<String, Value>) -> Result<String, String> {
    actions::preview(&action, &args).map(|argv| shown(&argv))
}

/// Run an action from the page's fixed list, never a command it sends.
#[tauri::command]
async fn run_action(action: String, args: serde_json::Map<String, Value>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let (bin, path) = locate()?;
        act(&bin, &path, &action, &args)
    })
    .await
    .map_err(|e| format!("the action task failed: {e}"))?
}

/// The settings in force, and where they are kept.
struct Prefs {
    file: PathBuf,
    now: Mutex<Settings>,
    /// Why the file was not used at start, if it wasn't.
    problem: Mutex<Option<String>>,
}

/// The theme the settings ask for now, for a window about to be built.
fn theme_now(app: &AppHandle) -> Option<Theme> {
    theme_of(&app.state::<Prefs>().now.lock().expect("settings lock"))
}

fn theme_of(s: &Settings) -> Option<Theme> {
    match s.theme.as_str() {
        "light" => Some(Theme::Light),
        "dark" => Some(Theme::Dark),
        _ => None,
    }
}

/// Give every window the theme. The page follows the window's appearance
/// through `prefers-color-scheme`, so the page has no theme code of its own.
fn apply_theme(app: &AppHandle, s: &Settings) {
    for w in app.webview_windows().values() {
        let _ = w.set_theme(theme_of(s));
    }
}

/// The settings, and a problem reading the file if there was one.
#[tauri::command]
fn get_settings(app: AppHandle, prefs: tauri::State<'_, Prefs>) -> Value {
    let s = prefs.now.lock().expect("settings lock").clone();
    let problem = prefs.problem.lock().expect("settings lock").clone();
    let keys = app.state::<Keys>().problem.lock().expect("keys lock").clone();
    let problem = match (problem, keys) {
        (Some(a), Some(b)) => Some(format!("{a}; {b}")),
        (a, b) => a.or(b),
    };
    json!({ "settings": s.to_json(), "problem": problem })
}

/// The system-wide keys in force: each key with the action it runs.
#[derive(Default)]
struct Keys {
    bound: Mutex<Vec<(Shortcut, &'static str)>>,
    /// A key's run is under way: another press waits for none, it is dropped.
    busy: AtomicBool,
    /// The `hatter next` started ahead of the key (#396).
    next: armed::Armed,
    /// Why a key in the settings is not in force, if one isn't.
    problem: Mutex<Option<String>>,
}

/// The keys a settings object asks for, as (key, action).
fn wanted_keys(s: &Settings) -> Result<Vec<(Shortcut, &'static str)>, String> {
    let mut want = Vec::new();
    for (action, key) in &s.keys {
        let Some(&(name, _)) = settings::KEY_ACTIONS.iter().find(|(a, _)| a == action) else {
            continue;
        };
        if let Some(sc) = settings::parse_key(key)? {
            want.push((sc, name));
        }
    }
    Ok(want)
}

/// Are the settings' keys the ones in force?
fn keys_in_force(app: &AppHandle, s: &Settings) -> bool {
    match wanted_keys(s) {
        Ok(want) => *app.state::<Keys>().bound.lock().expect("keys lock") == want,
        Err(_) => false,
    }
}

/// Put the settings' keys in force in place of the ones before. A key
/// another program holds is refused, and then the keys before are put back,
/// so the settings never name a key that is not in force. No lock is held
/// while the plugin runs: it may wait on the main thread, where a key's
/// handler takes the lock.
fn bind_keys(app: &AppHandle, s: &Settings) -> Result<(), String> {
    let want = wanted_keys(s)?;
    let gs = app.global_shortcut();
    let keys = app.state::<Keys>();
    let old: Vec<(Shortcut, &'static str)> = keys.bound.lock().expect("keys lock").clone();
    let _ = gs.unregister_multiple(old.iter().map(|(k, _)| *k).collect::<Vec<_>>());
    for (i, (sc, name)) in want.iter().enumerate() {
        if let Err(e) = gs.register(*sc) {
            let _ = gs.unregister_multiple(want[..i].iter().map(|(k, _)| *k).collect::<Vec<_>>());
            let back: Vec<_> = old.iter().filter(|(k, _)| gs.register(*k).is_ok()).cloned().collect();
            *keys.bound.lock().expect("keys lock") = back;
            let key = s.keys.iter().find(|(a, _)| a == name).map_or("", |(_, k)| k.as_str());
            return Err(format!("could not use {key} for {name}: {e}. Another app may hold it."));
        }
    }
    *keys.bound.lock().expect("keys lock") = want;
    *keys.problem.lock().expect("keys lock") = None;
    // Off the main thread: starting a process here could hold up the window.
    let app = app.clone();
    std::thread::spawn(move || keep_armed(&app));
    Ok(())
}

/// Have a `hatter next` ready while a key is set for it, and none otherwise.
fn keep_armed(app: &AppHandle) {
    let keys = app.state::<Keys>();
    let wanted = keys.bound.lock().expect("keys lock").iter().any(|(_, a)| *a == "next");
    if !wanted {
        keys.next.drop_it();
    } else if let Ok((bin, path)) = locate() {
        keys.next.keep(&bin, &path);
    }
}

/// How often the waiting run is looked at.
const ARMED_CHECK: Duration = Duration::from_secs(20);

/// Keep it ready for as long as the app runs.
fn watch_armed(app: AppHandle) {
    loop {
        std::thread::sleep(ARMED_CHECK);
        keep_armed(&app);
    }
}

/// The arguments a key's action runs, from the fixed list.
pub fn key_args(action: &str) -> Option<&'static [&'static str]> {
    settings::KEY_ACTIONS.iter().find(|(a, _)| *a == action).map(|(_, args)| *args)
}

/// What a key's run said, in a line: the first line of its output, or why it
/// failed.
pub fn key_said(r: &Result<Vec<u8>, String>) -> String {
    match r {
        Ok(out) => String::from_utf8_lossy(out).lines().next().unwrap_or("").trim().to_string(),
        Err(e) => e.lines().next().unwrap_or("").to_string(),
    }
}

/// A key was pressed: run its hatter command off the main thread. What it
/// said goes in the menu bar icon's tooltip; the app never comes forward,
/// since a key moves focus to a tab, not to hatter.
fn on_key(app: &AppHandle, sc: &Shortcut) {
    let keys = app.state::<Keys>();
    let Some(action) = keys.bound.lock().expect("keys lock").iter().find(|(k, _)| k == sc).map(|(_, a)| *a)
    else {
        return;
    };
    let Some(args) = key_args(action) else { return };
    if keys.busy.swap(true, Ordering::SeqCst) {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        // Let go of busy however the run ends, a panic included.
        struct Done(AppHandle);
        impl Drop for Done {
            fn drop(&mut self) {
                self.0.state::<Keys>().busy.store(false, Ordering::SeqCst);
            }
        }
        let _done = Done(app.clone());
        let ready = if action == "next" { app.state::<Keys>().next.go(KEY_TIMEOUT) } else { None };
        let r = ready.unwrap_or_else(|| {
            locate().and_then(|(bin, path)| run_hatter(&bin, &path, args, KEY_TIMEOUT))
        });
        let said = key_said(&r);
        if let Err(e) = &r {
            eprintln!("hatter {action}: {e}");
        }
        if let Some(tray) = app.tray_by_id("main") {
            let _ = tray.set_tooltip(Some(if said.is_empty() { "hatter".to_string() } else { format!("hatter: {said}") }));
        }
        // The next press can come while this starts: it waits in the pipe.
        if action == "next" {
            keep_armed(&app);
        }
    });
}

/// Check, keep and apply a whole settings object, then tell every window.
#[tauri::command]
fn set_settings(app: AppHandle, prefs: tauri::State<'_, Prefs>, settings: Value) -> Result<Value, String> {
    let s = settings::parse(&settings)?;
    let before = prefs.now.lock().expect("settings lock").clone();
    if s.keys != before.keys {
        bind_keys(&app, &s)?;
    } else if !keys_in_force(&app, &s) {
        // Unchanged, but not in force (taken at start, say): try again. A
        // key still taken does not stop the rest of the change.
        if let Err(e) = bind_keys(&app, &s) {
            *app.state::<Keys>().problem.lock().expect("keys lock") = Some(e);
        }
    }
    if let Err(e) = settings::save(&prefs.file, &s) {
        if s.keys != before.keys {
            let _ = bind_keys(&app, &before);
        }
        return Err(e);
    }
    *prefs.now.lock().expect("settings lock") = s.clone();
    // The file now holds good settings, so its old problem is gone.
    *prefs.problem.lock().expect("settings lock") = None;
    apply_theme(&app, &s);
    let _ = app.emit("settings", s.to_json());
    Ok(s.to_json())
}

/// The Settings window: opened, or brought forward if it is open. Built on a
/// thread of its own: building a window from a menu or tray handler, which
/// runs on the main thread, can deadlock on Windows.
fn open_settings_window(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("settings") {
        let _ = w.show();
        let _ = w.set_focus();
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        let theme = theme_of(&app.state::<Prefs>().now.lock().expect("settings lock"));
        let _ = WebviewWindowBuilder::new(&app, "settings", WebviewUrl::App("settings.html".into()))
            .title("Settings")
            .inner_size(560.0, 720.0)
            .resizable(false)
            .minimizable(false)
            .maximizable(false)
            .theme(theme)
            .build();
    });
}

fn show_main(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.show();
        let _ = w.unminimize();
        let _ = w.set_focus();
    }
}

/// The macOS menu bar: the app menu with About and Settings (Command-comma),
/// Edit for the text fields, View with Refresh, and Window. Windows has no
/// menu bar; Settings is in the tray menu and on the page.
#[cfg(target_os = "macos")]
fn app_menu(app: &AppHandle) -> tauri::Result<Menu<tauri::Wry>> {
    use tauri::menu::{AboutMetadata, SubmenuBuilder};
    let about = AboutMetadata {
        name: Some("hatter".into()),
        version: Some(app.package_info().version.to_string()),
        comments: Some("A desktop window onto hatter".into()),
        icon: app.default_window_icon().cloned(),
        ..Default::default()
    };
    let settings = MenuItem::with_id(app, "settings", "Settings…", true, Some("CmdOrCtrl+,"))?;
    let refresh = MenuItem::with_id(app, "refresh", "Refresh", true, Some("CmdOrCtrl+R"))?;
    let app_sub = SubmenuBuilder::new(app, "hatter")
        .item(&PredefinedMenuItem::about(app, Some("About hatter"), Some(about))?)
        .separator()
        .item(&settings)
        .separator()
        .services()
        .separator()
        .hide()
        .hide_others()
        .show_all()
        .separator()
        .quit()
        .build()?;
    let edit = SubmenuBuilder::new(app, "Edit")
        .undo()
        .redo()
        .separator()
        .cut()
        .copy()
        .paste()
        .select_all()
        .build()?;
    let view = SubmenuBuilder::new(app, "View").item(&refresh).build()?;
    let window = SubmenuBuilder::new(app, "Window")
        .minimize()
        .maximize()
        .separator()
        .close_window()
        .build()?;
    Menu::with_items(app, &[&app_sub, &edit, &view, &window])
}

pub fn run() {
    tauri::Builder::default()
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, sc, event| {
                    if event.state() == ShortcutState::Pressed {
                        on_key(app, sc);
                    }
                })
                .build(),
        )
        .manage(Keys::default())
        .manage(queue::Queue::default())
        .invoke_handler(tauri::generate_handler![
            state,
            goto,
            get_settings,
            set_settings,
            creds,
            creds_status,
            health,
            history,
            panels,
            panels_ready,
            plan_action,
            run_action,
            queue::queue,
            queue::queue_close,
            queue::open_main
        ])
        .setup(|app| {
            // Pictures of the menu bar's steps, with nothing on screen (#388).
            #[cfg(target_os = "macos")]
            if let Some(dir) = std::env::var_os("HATTER_GUI_TRAY_SHOT").filter(|d| !d.is_empty()) {
                app.set_activation_policy(tauri::ActivationPolicy::Prohibited);
                std::process::exit(match traybar::shots(Path::new(&dir)) {
                    Ok(_) => 0,
                    Err(e) => {
                        eprintln!("hatter tray shot: {e}");
                        1
                    }
                });
            }
            let shot = shot::from_env().unwrap_or_else(|e| {
                eprintln!("hatter shot: {e}");
                std::process::exit(2);
            });
            let file = app.path().app_config_dir()?.join("settings.json");
            let (now, problem) = settings::load(&file);
            apply_theme(app.handle(), &now);
            app.manage(Prefs { file, now: Mutex::new(now), problem: Mutex::new(problem) });

            #[cfg(target_os = "macos")]
            {
                app.set_menu(app_menu(app.handle())?)?;
                app.on_menu_event(|app, event| match event.id.as_ref() {
                    "settings" => open_settings_window(app),
                    "refresh" => {
                        let _ = app.emit("refresh", ());
                    }
                    _ => {}
                });
            }

            // The main window starts hidden (tauri.conf.json): shown here,
            // or in shot mode never shown, with no Dock or tray icon.
            if let Some(shot) = shot {
                #[cfg(target_os = "macos")]
                app.set_activation_policy(tauri::ActivationPolicy::Accessory);
                if let (Some(theme), Some(w)) = (shot.theme, app.get_webview_window("main")) {
                    let _ = w.set_theme(Some(theme));
                }
                shot::start(app.handle(), shot);
                return Ok(());
            }
            if let Some(w) = app.get_webview_window("main") {
                w.show()?;
            }
            // The keys, after the shot mode return: a screenshot run binds none.
            {
                let prefs = app.state::<Prefs>();
                let now = prefs.now.lock().expect("settings lock").clone();
                if let Err(e) = bind_keys(app.handle(), &now) {
                    eprintln!("hatter keys: {e}");
                    *app.state::<Keys>().problem.lock().expect("keys lock") = Some(e);
                }
            }
            let handle = app.handle().clone();
            std::thread::spawn(move || watch_armed(handle));
            let handle = app.handle().clone();
            std::thread::spawn(move || watch_panels(handle));

            let show = MenuItem::with_id(app, "show", "Show hatter", true, None::<&str>)?;
            let prefs = MenuItem::with_id(app, "settings", "Settings…", true, None::<&str>)?;
            let sep = PredefinedMenuItem::separator(app)?;
            let quit = MenuItem::with_id(app, "quit", "Quit hatter", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show, &prefs, &sep, &quit])?;
            let mut tray = TrayIconBuilder::with_id("main")
                .tooltip("hatter")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "show" => show_main(app),
                    "settings" => open_settings_window(app),
                    "quit" => app.exit(0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        rect,
                        ..
                    } = event
                    {
                        queue::toggle(tray.app_handle(), rect);
                    }
                });
            // macOS draws the menu bar mark as a template, tinted to the bar;
            // Windows shows the full-colour icon in its tray.
            if cfg!(target_os = "macos") {
                tray = tray.icon_templated(Image::from_bytes(include_bytes!("../icons/tray.png"))?);
            } else if let Some(icon) = app.default_window_icon() {
                tray = tray.icon(icon.clone());
            }
            tray.build(app)?;
            queue::watch(app.handle());
            // Only macOS draws the plain mark as a template, which the
            // coloured ones stand in for.
            if cfg!(target_os = "macos") {
                let handle = app.handle().clone();
                std::thread::spawn(move || watch_wake(handle));
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            if window.label() == "queue" {
                if let WindowEvent::Focused(false) = event {
                    queue::blurred(window.app_handle());
                }
                return;
            }
            // Closing the main window hides it, unless the settings say to
            // quit; the tray icon brings it back. Other windows just close.
            if let WindowEvent::CloseRequested { api, .. } = event {
                if window.label() != "main" {
                    return;
                }
                let to_tray = window
                    .app_handle()
                    .state::<Prefs>()
                    .now
                    .lock()
                    .map(|s| s.close_to_tray)
                    .unwrap_or(true);
                if to_tray {
                    api.prevent_close();
                    let _ = window.hide();
                } else {
                    window.app_handle().exit(0);
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("error while running the hatter app")
        .run(|app, event| {
            if let tauri::RunEvent::Exit = event {
                app.state::<Keys>().next.drop_it();
            }
        });
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// A directory of its own for each test, holding a fake `hatter`.
    fn fake_hatter(test: &str, body: &str) -> (PathBuf, OsString) {
        let dir =
            std::env::temp_dir().join(format!("hatter-gui-test-{}-{test}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let bin = dir.join("hatter");
        std::fs::write(&bin, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path =
            child_path(Some(dir.clone().into_os_string()), &[PathBuf::from("/bin")]).unwrap();
        (bin, path)
    }

    const T: Duration = Duration::from_secs(10);

    fn fixture() -> String {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/state.json")
            .display()
            .to_string()
    }

    #[test]
    fn reads_the_panel_list_and_names_each_event_once() {
        let f = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/panels.json");
        let (bin, path) = fake_hatter(
            "panels",
            &format!(r#"[ "$*" = "panel list --json" ] || {{ echo "args: $*" >&2; exit 9; }}; cat '{}'"#, f.display()),
        );
        let doc = run_panels(&bin, &path, T).unwrap();
        let mut w = panels::Watch::default();
        assert_eq!(w.fresh(&doc), vec!["watch-1767267000-4242-1234-1"]);
        assert!(w.fresh(&doc).is_empty());
    }

    #[test]
    fn returns_the_document() {
        let (bin, path) = fake_hatter("ok", &format!("cat '{}'", fixture()));
        let doc = run_state(&bin, &path, T).unwrap();
        assert_eq!(doc["schema"], 1);
        assert_eq!(doc["hats"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn passes_state_json_as_its_arguments() {
        let (bin, path) = fake_hatter(
            "args",
            r#"[ "$*" = "state --json" ] || { echo "args: $*" >&2; exit 9; }; echo '{"schema":1,"hats":[]}'"#,
        );
        assert!(run_state(&bin, &path, T).is_ok());
    }

    #[test]
    fn reports_a_nonzero_exit_with_its_stderr() {
        let (bin, path) = fake_hatter("fail", "echo 'no config' >&2; exit 3");
        let err = run_state(&bin, &path, T).unwrap_err();
        assert!(err.contains("exited with 3"), "{err}");
        assert!(err.contains("no config"), "{err}");
    }

    #[test]
    fn stops_a_hatter_that_hangs() {
        let (bin, path) = fake_hatter("hang", "exec sleep 30");
        let start = Instant::now();
        let err = run_state(&bin, &path, Duration::from_millis(300)).unwrap_err();
        assert!(err.contains("no answer"), "{err}");
        assert!(
            start.elapsed() < Duration::from_secs(5),
            "took {:?}",
            start.elapsed()
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_stopped_run_takes_what_it_started_with_it() {
        let mark = std::env::temp_dir().join(format!("hatter-gui-test-{}-orphan-mark", std::process::id()));
        let _ = std::fs::remove_file(&mark);
        // The child starts a grandchild that would write the mark after the
        // timeout, then waits on it.
        let (bin, path) = fake_hatter(
            "orphan",
            &format!("(/bin/sleep 2; echo late > '{}') & wait", mark.display()),
        );
        let e = run_hatter(&bin, &path, &["x"], Duration::from_millis(300)).unwrap_err();
        assert!(e.contains("no answer"), "{e}");
        std::thread::sleep(Duration::from_millis(2500));
        assert!(!mark.exists(), "the grandchild outlived the stopped run");
    }

    #[test]
    fn a_quick_hatter_beats_the_clock() {
        let (bin, path) = fake_hatter("quick", r#"sleep 0.2; echo '{"schema":1,"hats":[]}'"#);
        assert!(run_state(&bin, &path, Duration::from_secs(5)).is_ok());
    }

    #[test]
    fn cuts_long_stderr() {
        let (bin, path) = fake_hatter(
            "long",
            "i=0; while [ $i -lt 500 ]; do printf xxxxxxxxxx >&2; i=$((i+1)); done; exit 1",
        );
        let err = run_state(&bin, &path, T).unwrap_err();
        assert!(err.len() < 600, "{} chars", err.len());
        assert!(err.ends_with('…'), "{err}");
    }

    #[test]
    fn short_stderr_is_whole() {
        let (bin, path) = fake_hatter("short", "echo 'bad hat' >&2; exit 1");
        assert!(run_state(&bin, &path, T).unwrap_err().ends_with("bad hat"));
    }

    #[test]
    fn hatter_gets_no_stdin() {
        let (bin, path) = fake_hatter(
            "stdin",
            r#"if read -r x; then exit 4; fi; echo '{"schema":1,"hats":[]}'"#,
        );
        assert!(run_state(&bin, &path, T).is_ok());
    }

    #[test]
    fn health_runs_autosave_status_json() {
        let (bin, path) = fake_hatter(
            "health",
            r#"[ "$*" = "autosave status --json" ] || { echo "args: $*" >&2; exit 9; }; echo '{"schema":1,"problems":[]}'"#,
        );
        assert_eq!(run_health(&bin, &path, T).unwrap()["problems"], json!([]));
    }

    #[test]
    fn history_passes_each_filter_as_one_argument() {
        let (bin, path) = fake_hatter(
            "history",
            // Pairs in any order, each value one argument.
            r#"[ "$1 $2" = "history --json" ] && [ $# = 14 ] || { echo "args ($#): $*" >&2; exit 9; }
               shift 2; seen=""
               while [ $# -gt 0 ]; do seen="$seen|$1=$2"; shift 2; done
               for want in "--hat=dev" "--workspace=web app" "--tab=-zsh" "--kind=closed" "--since=2026-01-02 10:05" "--limit=20"; do
                   case "$seen|" in *"|$want|"*) ;; *) echo "missing $want in $seen" >&2; exit 9 ;; esac
               done
               echo '{"schema":1,"rows":[]}'"#,
        );
        let f = obj(json!({"hat": "dev", "workspace": "web app", "tab": "-zsh", "kind": "closed",
                           "since": "2026-01-02 10:05", "limit": 20, "nothing": null}));
        assert_eq!(run_history(&bin, &path, &f, T).unwrap()["rows"], json!([]));
    }

    #[test]
    fn history_refuses_what_it_does_not_know_and_never_runs_hatter() {
        let (bin, path) = fake_hatter("history-refused", "touch \"$0.ran\"; echo '{\"schema\":1,\"rows\":[]}'");
        for f in [
            json!({"workspace": "a\nb"}),
            json!({"tab": "x".repeat(300)}),
            json!({"since": "yesterday"}),
            json!({"since": "1w"}),
            json!({"limit": -1}),
            json!({"limit": "5"}),
            json!({"kind": 3}),
            json!({"command": "rm"}),
        ] {
            assert!(run_history(&bin, &path, &obj(f.clone()), T).is_err(), "{f}");
        }
        assert!(!bin.with_extension("ran").exists() && !Path::new(&format!("{}.ran", bin.display())).exists());
    }

    #[test]
    fn since_takes_what_hatter_reads() {
        for ok in ["30m", "2h", "14d", "2026-01-02", "2026-01-02 10:05", "2026-01-02 10:05:09"] {
            assert!(valid_since(ok), "{ok}");
        }
        for bad in ["", "m", "2", "2w", "2026-1-2", "2026-01-02T10:05", "2026-01-02 10", "today"] {
            assert!(!valid_since(bad), "{bad}");
        }
    }

    #[test]
    fn the_wanted_keys_skip_one_turned_off() {
        let s = settings::parse(&json!({"keys": {"next": "Ctrl+Shift+F9", "back": ""}})).unwrap();
        let want = wanted_keys(&s).unwrap();
        assert_eq!(want.len(), 1);
        assert_eq!(want[0].1, "next");
        assert_eq!(want[0].0, "Ctrl+Shift+F9".parse::<Shortcut>().unwrap());
    }

    #[test]
    fn a_key_runs_only_its_fixed_command() {
        assert_eq!(key_args("next"), Some(&["next"][..]));
        assert_eq!(key_args("back"), Some(&["back"][..]));
        assert_eq!(key_args("rm"), None, "an action not in the list runs nothing");
    }

    #[test]
    fn a_key_says_its_first_line_or_why_it_failed() {
        assert_eq!(key_said(&Ok(b"Next: h / w / t (waiting, 9m left, calm)\n".to_vec())),
                   "Next: h / w / t (waiting, 9m left, calm)");
        assert_eq!(key_said(&Ok(Vec::new())), "");
        assert_eq!(key_said(&Err("hatter next exited with 1: boom\nmore".into())),
                   "hatter next exited with 1: boom");
    }

    #[test]
    fn next_runs_hatter_next() {
        let (bin, path) = fake_hatter("keynext", "printf '%s\\n' \"$*\"");
        let out = run_hatter(&bin, &path, key_args("next").unwrap(), Duration::from_secs(10)).unwrap();
        assert_eq!(String::from_utf8_lossy(&out).trim(), "next");
    }

    #[test]
    fn goto_runs_ps_window_go() {
        let (bin, path) = fake_hatter(
            "goto",
            r#"[ "$*" = "ps dev --window @13 --go" ] || { echo "args: $*" >&2; exit 9; }"#,
        );
        run_goto(&bin, &path, "dev", "@13", T).unwrap();
    }

    fn obj(v: Value) -> serde_json::Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[test]
    fn an_action_runs_its_command_and_reports_it_whole() {
        let (bin, path) = fake_hatter(
            "act-ok",
            r#"for a in "$@"; do printf '[%s]' "$a"; done; echo; echo warned >&2"#,
        );
        let r = act(&bin, &path, "tab.snooze",
            &obj(json!({"session": "dev-atlas", "tab": "notes", "when": "tomorrow 9am", "hat": "dev"}))).unwrap();
        assert_eq!(r["stdout"], "[snooze][dev-atlas][notes][tomorrow 9am][--hat][dev]\n");
        assert_eq!(r["stderr"], "warned\n");
        assert_eq!(r["code"], 0);
        assert_eq!(r["command"], "hatter snooze dev-atlas notes 'tomorrow 9am' --hat dev");
    }

    #[test]
    fn a_failing_action_is_reported_with_its_code_not_as_an_error() {
        let (bin, path) = fake_hatter("act-fail", "echo 'no such session' >&2; exit 3");
        let r = act(&bin, &path, "workspace.repair", &obj(json!({"session": "s", "hat": "dev"}))).unwrap();
        assert_eq!(r["code"], 3);
        assert_eq!(r["stderr"], "no such session\n");
    }

    #[test]
    fn a_refused_action_never_runs_hatter() {
        let ran = std::env::temp_dir().join(format!("hatter-gui-test-{}-act-ran", std::process::id()));
        let (bin, path) = fake_hatter("act-refused", &format!("echo > '{}'", ran.display()));
        let _ = std::fs::remove_file(&ran);
        for (name, args) in [
            ("no.such", json!({})),
            ("tab.pin", json!({"session": "--help", "tab": "0", "hat": "dev"})),
            ("workspace.remove", json!({"session": "s", "hat": "dev"})),
        ] {
            assert!(act(&bin, &path, name, &obj(args)).is_err(), "{name}");
        }
        assert!(!ran.exists(), "hatter ran for a refused action");
        act(&bin, &path, "sync", &obj(json!({}))).unwrap();
        assert!(ran.exists(), "the fake does mark a run");
    }

    #[test]
    fn long_output_keeps_its_end() {
        let (bin, path) = fake_hatter("act-long", "i=0; while [ $i -lt 3000 ]; do echo line$i; i=$((i+1)); done; echo last");
        let r = act(&bin, &path, "sync", &obj(json!({}))).unwrap();
        let out = r["stdout"].as_str().unwrap();
        assert!(out.starts_with('…') && out.ends_with("last\n"), "{}", &out[..40]);
        assert_eq!(out.chars().count(), ACTION_OUTPUT_MAX + 1);
    }

    #[test]
    fn shown_quotes_only_what_needs_it() {
        let v = |xs: &[&str]| xs.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert_eq!(shown(&v(&["tab", "pin", "s", "0"])), "hatter tab pin s 0");
        assert_eq!(shown(&v(&["group", "add", "My Project"])), "hatter group add 'My Project'");
        assert_eq!(shown(&v(&["tab", "it's"])), "hatter tab 'it'\\''s'");
    }

    #[test]
    fn goto_reports_hatter_failing() {
        let (bin, path) = fake_hatter("goto-fail", "echo 'no tabs on dev match' >&2; exit 1");
        let err = run_goto(&bin, &path, "dev", "@13", T).unwrap_err();
        assert!(err.contains("no tabs on dev match"), "{err}");
    }

    #[test]
    fn goto_refuses_what_is_not_a_hat_or_window() {
        // A fake that would show it ran: none of these may get that far.
        let (bin, path) = fake_hatter("goto-bad", "exit 0");
        for hat in ["", "-x", "--all", "a\nb", "a\u{1b}b", &"h".repeat(257)] {
            let err = run_goto(&bin, &path, hat, "@1", T).unwrap_err();
            assert!(err.contains("not a hat name"), "{hat:?}: {err}");
        }
        for w in ["", "@", "13", "@1x", "@1;rm", "@-1", "@1234567890123"] {
            let err = run_goto(&bin, &path, "dev", w, T).unwrap_err();
            assert!(err.contains("not a tmux window id"), "{w:?}: {err}");
        }
        // Any name hatter would take, spaces and accents included.
        for hat in ["dev-2.a_b", "my hat", "café", "a;b"] {
            assert!(valid_hat(hat), "{hat:?}");
        }
        assert!(valid_window("@0"));
    }

    #[test]
    fn creds_runs_creds_list_json() {
        let (bin, path) = fake_hatter(
            "creds",
            r#"[ "$*" = "creds list --json" ] || { echo "wrong args: $*" >&2; exit 2; }
echo '{"schema": 1, "logins": [], "hats": []}'"#,
        );
        assert_eq!(run_creds(&bin, &path, T).unwrap()["logins"], json!([]));
    }

    #[test]
    fn creds_status_runs_creds_status_json() {
        let (bin, path) = fake_hatter(
            "creds-status",
            r#"[ "$*" = "creds status --json" ] || { echo "wrong args: $*" >&2; exit 2; }
echo '{"schema": 1, "hats": [{"name": "dev"}]}'"#,
        );
        assert_eq!(run_creds_status(&bin, &path, T).unwrap()["hats"][0]["name"], "dev");
    }

    #[test]
    fn creds_refuses_an_unknown_schema() {
        let (bin, path) = fake_hatter("creds-schema", r#"echo '{"schema": 2}'"#);
        let e = run_creds(&bin, &path, T).unwrap_err();
        assert!(e.contains("hatter creds list --json is schema 2"), "{e}");
    }

    #[test]
    fn reports_output_that_is_not_json() {
        let (bin, path) = fake_hatter("notjson", "echo hello");
        assert!(run_state(&bin, &path, T).unwrap_err().contains("not JSON"));
    }

    #[test]
    fn refuses_an_unknown_schema() {
        let (bin, path) = fake_hatter("schema", r#"echo '{"schema":2,"hats":[]}'"#);
        assert!(run_state(&bin, &path, T).unwrap_err().contains("schema 2"));
    }

    #[test]
    fn finds_hatter_on_the_path() {
        let (bin, path) = fake_hatter("find", "true");
        assert_eq!(find_hatter(None, &path).unwrap(), bin);
    }

    #[test]
    fn hatter_bin_wins_over_the_path() {
        let (_, path) = fake_hatter("find-a", "true");
        let (other, _) = fake_hatter("find-b", "true");
        assert_eq!(
            find_hatter(Some(other.clone().into()), &path).unwrap(),
            other
        );
    }

    #[test]
    fn says_so_when_hatter_is_missing() {
        let empty =
            std::env::temp_dir().join(format!("hatter-gui-test-{}-empty", std::process::id()));
        std::fs::create_dir_all(&empty).unwrap();
        let err = find_hatter(None, &empty.into_os_string()).unwrap_err();
        assert!(err.contains("not found"), "{err}");
        let err = find_hatter(Some("/nonexistent/hatter".into()), &OsString::new()).unwrap_err();
        assert!(err.contains("HATTER_BIN"), "{err}");
    }

    #[test]
    fn empty_and_relative_path_entries_are_skipped() {
        let (_, path) = fake_hatter("rel", "true");
        let mut with_junk = OsString::from("::.:bin:");
        with_junk.push(&path);
        let p = child_path(Some(with_junk), &[]).unwrap();
        assert!(std::env::split_paths(&p).all(|d| d.is_absolute()), "{p:?}");
        assert!(find_hatter(None, &OsString::from(".:bin")).is_err());
    }

    #[test]
    fn child_path_adds_missing_dirs_once() {
        let p = child_path(Some("/usr/bin:/opt/homebrew/bin".into()), &extra_dirs()).unwrap();
        let dirs: Vec<PathBuf> = std::env::split_paths(&p).collect();
        assert_eq!(dirs[0], PathBuf::from("/usr/bin"));
        assert_eq!(
            dirs.iter()
                .filter(|d| *d == Path::new("/opt/homebrew/bin"))
                .count(),
            1
        );
        assert!(dirs.contains(&PathBuf::from("/usr/local/bin")));
    }
}
