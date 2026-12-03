//! The hatter desktop app. The page asks for data through a fixed list of
//! commands; each one runs `hatter` with arguments fixed here, never text the
//! page sent. See docs/gui.md.

use std::ffi::OsString;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Manager, WindowEvent};

/// The `state --json` schema this app understands (docs/state-json.md).
const SCHEMA: u64 = 1;

/// How long `hatter state --json` may take. hatter gives each server 30
/// seconds, but only when `perl` is present, and nothing caps a hang before
/// it reaches a server.
const STATE_TIMEOUT: Duration = Duration::from_secs(90);

/// How long going to a tab may take: one ssh to the hat, then cmux.
const GOTO_TIMEOUT: Duration = Duration::from_secs(30);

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

/// Run `hatter <args>` and return its stdout. A run that takes longer than
/// `timeout` is killed and reported; a non-zero exit is reported with the
/// start of its stderr.
pub fn run_hatter(
    bin: &Path,
    path: &OsString,
    args: &[&str],
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let what = format!("hatter {}", args.join(" "));
    let mut child = Command::new(bin)
        .args(args)
        .env("PATH", path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("could not run {}: {e}", bin.display()))?;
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
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!(
                    "{what} gave no answer in {}s, so it was stopped",
                    timeout.as_secs()
                ));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(e) => return Err(format!("lost track of hatter: {e}")),
        }
    };
    let stdout = out_reader.join().unwrap_or_default();
    let stderr = err_reader.join().unwrap_or_default();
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

/// Run `hatter state --json` and return the document.
pub fn run_state(bin: &Path, path: &OsString, timeout: Duration) -> Result<Value, String> {
    let stdout = run_hatter(bin, path, &["state", "--json"], timeout)?;
    let doc: Value = serde_json::from_slice(&stdout)
        .map_err(|e| format!("hatter state --json printed something that is not JSON: {e}"))?;
    match doc.get("schema").and_then(Value::as_u64) {
        Some(SCHEMA) => Ok(doc),
        Some(n) => Err(format!(
            "hatter state --json is schema {n}; this app reads schema {SCHEMA}. Update the app."
        )),
        None => Err("hatter state --json has no schema number".to_string()),
    }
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
    tauri::async_runtime::spawn_blocking(|| {
        let (bin, path) = locate()?;
        let start = Instant::now();
        let doc = run_state(&bin, &path, STATE_TIMEOUT)?;
        Ok(json!({ "ms": start.elapsed().as_millis() as u64, "doc": doc }))
    })
    .await
    .map_err(|e| format!("the state task failed: {e}"))?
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

fn toggle_main(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        if w.is_visible().unwrap_or(false) {
            let _ = w.hide();
        } else {
            let _ = w.show();
            let _ = w.set_focus();
        }
    }
}

pub fn run() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![state, goto])
        .setup(|app| {
            let show = MenuItem::with_id(app, "show", "Show hatter", true, None::<&str>)?;
            let quit = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&show, &quit])?;
            let mut tray = TrayIconBuilder::with_id("main")
                .tooltip("hatter")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "show" => toggle_main(app),
                    "quit" => app.exit(0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } = event
                    {
                        toggle_main(tray.app_handle());
                    }
                });
            if let Some(icon) = app.default_window_icon() {
                tray = tray.icon(icon.clone());
            }
            tray.build(app)?;
            Ok(())
        })
        .on_window_event(|window, event| {
            // Closing the window hides it; the tray icon brings it back.
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = window.hide();
            }
        })
        .run(tauri::generate_context!())
        .expect("error while running the hatter app");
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
    fn goto_runs_ps_window_go() {
        let (bin, path) = fake_hatter(
            "goto",
            r#"[ "$*" = "ps dev --window @13 --go" ] || { echo "args: $*" >&2; exit 9; }"#,
        );
        run_goto(&bin, &path, "dev", "@13", T).unwrap();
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
