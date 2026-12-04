//! Shot mode (#374): the real app draws its main window into a PNG and quits,
//! with the window never on screen.
//!
//! `HATTER_GUI_SHOT=<file.png>` turns it on, and `HATTER_GUI_SHOT_THEME`
//! (`light` or `dark`) picks the look. The window stays hidden, there is no
//! Dock or tray icon, and the picture comes from WebKit itself
//! (`takeSnapshotWithConfiguration:`), which draws a hidden or covered web
//! view. A capture of the window from outside can't: macOS stops drawing a
//! window it reports as hidden or covered, so it comes out blank.
//! `tools/gui-live-shot` runs it with a stand-in hatter; see docs/gui.md.

use std::path::PathBuf;
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::OnceLock;
use std::time::Duration;

use tauri::{AppHandle, Manager, Theme};

/// How long the page may take to get its first answer from hatter.
const READY_WAIT: Duration = Duration::from_secs(30);

/// After that answer, how long the page gets to draw it.
const SETTLE: Duration = Duration::from_millis(1000);

/// When the app quits no matter what, so a stuck run can't linger out of
/// sight.
const DEADLINE: Duration = Duration::from_secs(60);

/// What shot mode was asked for.
#[derive(Debug, PartialEq)]
pub struct Shot {
    pub out: PathBuf,
    pub theme: Option<Theme>,
}

/// Shot mode from the two variables, or None when it is off. A theme other
/// than light or dark is an error, so a typo can't pass for the system look.
pub fn parse(out: Option<std::ffi::OsString>, theme: Option<String>) -> Result<Option<Shot>, String> {
    let Some(out) = out.filter(|o| !o.is_empty()) else {
        return Ok(None);
    };
    let theme = match theme.as_deref() {
        None | Some("") => None,
        Some("light") => Some(Theme::Light),
        Some("dark") => Some(Theme::Dark),
        Some(other) => return Err(format!("HATTER_GUI_SHOT_THEME must be light or dark, not {other:?}")),
    };
    Ok(Some(Shot { out: PathBuf::from(out), theme }))
}

pub fn from_env() -> Result<Option<Shot>, String> {
    parse(std::env::var_os("HATTER_GUI_SHOT"), std::env::var("HATTER_GUI_SHOT_THEME").ok())
}

/// Told once the page's first `state` has its answer: Err when hatter
/// failed, so a picture of an error banner never passes for a good shot.
static READY: OnceLock<SyncSender<Result<(), String>>> = OnceLock::new();

/// Called by the `state` command when it has answered. Does nothing outside
/// shot mode.
pub fn state_answered<T>(r: &Result<T, String>) {
    if let Some(tx) = READY.get() {
        let _ = tx.try_send(r.as_ref().map(|_| ()).map_err(|e| e.clone()));
    }
}

fn ready_channel() -> Receiver<Result<(), String>> {
    let (tx, rx) = sync_channel(1);
    let _ = READY.set(tx);
    rx
}

/// Wait for the page, take the picture, quit: 0 when the PNG is written, 1
/// otherwise (hatter's state failed, or no picture), with the reason on
/// stderr. The page draws within SETTLE of its answer; nothing tells Rust
/// when it has.
pub fn start(app: &AppHandle, shot: Shot) {
    let rx = ready_channel();
    std::thread::spawn(|| {
        std::thread::sleep(DEADLINE);
        eprintln!("hatter shot: gave up after {}s", DEADLINE.as_secs());
        std::process::exit(1);
    });
    let app = app.clone();
    std::thread::spawn(move || {
        match rx.recv_timeout(READY_WAIT) {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                eprintln!("hatter shot: hatter's state failed: {e}");
                app.exit(1);
                return;
            }
            Err(_) => {
                eprintln!("hatter shot: the page never got hatter's state");
                app.exit(1);
                return;
            }
        }
        std::thread::sleep(SETTLE);
        let Some(w) = app.get_webview_window("main") else {
            eprintln!("hatter shot: no main window");
            app.exit(1);
            return;
        };
        let done = app.clone();
        snapshot(&w, shot.out, move |r| match r {
            Ok(()) => done.exit(0),
            Err(e) => {
                eprintln!("hatter shot: {e}");
                done.exit(1);
            }
        });
    });
}

/// The web view's own picture of the page, as a PNG at `out`.
#[cfg(target_os = "macos")]
fn snapshot(w: &tauri::WebviewWindow, out: PathBuf, done: impl FnOnce(Result<(), String>) + Send + 'static) {
    use std::cell::Cell;
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    let done = std::sync::Mutex::new(Some(done));
    let finish = move |r: Result<(), String>| {
        if let Some(f) = done.lock().ok().and_then(|mut d| d.take()) {
            f(r);
        }
    };
    let finish = std::sync::Arc::new(finish);
    let on_fail = finish.clone();
    let sent = w.with_webview(move |wv| unsafe {
        use objc2::runtime::AnyObject;
        use objc2::{class, msg_send};
        let view = wv.inner() as *mut AnyObject;
        let path = match CString::new(out.as_os_str().as_bytes()) {
            Ok(p) => p,
            Err(_) => return finish(Err("the PNG path has a NUL in it".into())),
        };
        let once = Cell::new(Some(finish));
        let block = block2::RcBlock::new(move |img: *mut AnyObject, _err: *mut AnyObject| {
            let Some(finish) = once.take() else { return };
            if img.is_null() {
                return finish(Err("WebKit gave no picture".into()));
            }
            // NSImage → TIFF → bitmap → PNG (NSBitmapImageFileTypePNG is 4).
            let tiff: *mut AnyObject = msg_send![img, TIFFRepresentation];
            let rep: *mut AnyObject = msg_send![class!(NSBitmapImageRep), imageRepWithData: tiff];
            if rep.is_null() {
                return finish(Err("the picture would not convert".into()));
            }
            let props: *mut AnyObject = msg_send![class!(NSDictionary), dictionary];
            let png: *mut AnyObject = msg_send![rep, representationUsingType: 4usize, properties: props];
            let ns: *mut AnyObject = msg_send![class!(NSString), stringWithUTF8String: path.as_ptr()];
            let ok: bool = !png.is_null() && msg_send![png, writeToFile: ns, atomically: true];
            finish(if ok { Ok(()) } else { Err(format!("could not write {}", out.display())) });
        });
        let nil: *mut AnyObject = std::ptr::null_mut();
        let _: () = msg_send![view, takeSnapshotWithConfiguration: nil, completionHandler: &*block];
    });
    if let Err(e) = sent {
        on_fail(Err(format!("could not reach the web view: {e}")));
    }
}

#[cfg(not(target_os = "macos"))]
fn snapshot(_: &tauri::WebviewWindow, _: PathBuf, done: impl FnOnce(Result<(), String>) + Send + 'static) {
    done(Err("shot mode is macOS only".into()));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn off_without_a_path() {
        assert_eq!(parse(None, Some("dark".into())), Ok(None));
        assert_eq!(parse(Some("".into()), None), Ok(None));
    }

    #[test]
    fn on_with_a_path_and_a_theme() {
        let s = parse(Some("/x/a.png".into()), Some("dark".into())).unwrap().unwrap();
        assert_eq!(s, Shot { out: "/x/a.png".into(), theme: Some(Theme::Dark) });
        let s = parse(Some("/x/a.png".into()), None).unwrap().unwrap();
        assert_eq!(s.theme, None);
    }

    #[test]
    fn a_wrong_theme_is_refused() {
        assert!(parse(Some("/x/a.png".into()), Some("Dark".into())).is_err());
    }
}
