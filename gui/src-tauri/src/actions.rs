//! The actions the page may ask for (#215). Each one is a fixed `hatter`
//! command line with named holes; the page sends an action's name and the
//! values for its holes, never a command. A value is checked against its
//! hole's kind and goes in as one argument, with no shell, so it can't add an
//! option or a second command.
//!
//! docs/gui.md's Actions table lists the same commands; a test reads it, so
//! the two can't drift apart.

use serde_json::{Map, Value};
use std::time::Duration;

pub struct Action {
    /// What the page calls it: `tab.pin`.
    pub name: &'static str,
    /// The command after `hatter`. `{x}` is a value the page must give,
    /// `{x?}` one it may leave out, which drops the hole.
    pub argv: &'static str,
    /// For an action that removes something, or types into a session: the holes whose values, joined
    /// by spaces, the page must send again as `confirm` ("dev claude"). The
    /// preview needs no confirm; the run does, and the page adds it only from
    /// the button that names what goes, so a removal can't start from any
    /// other path in the page by mistake.
    pub confirm: Option<&'static str>,
    pub timeout: Duration,
}

const fn a(name: &'static str, argv: &'static str, confirm: Option<&'static str>, secs: u64) -> Action {
    Action { name, argv, confirm, timeout: Duration::from_secs(secs) }
}

pub const ACTIONS: &[Action] = &[
    a("workspace.new", "new {name} --group {group} --hat {hat}", None, 120),
    a("workspace.move", "new {session} --group {group} --hat {hat}", None, 120),
    a("workspace.rename", "rename {session} {name} --hat {hat}", None, 120),
    a("workspace.repair", "repair {session} --hat {hat}", None, 120),
    a("workspace.remove", "rm {session} --hat {hat}", Some("session"), 120),
    a("tab.new", "tab {session} {name?} --hat {hat}", None, 60),
    a("tab.rename", "tab rename {session} {tab} {name} --hat {hat}", None, 60),
    a("tab.pin", "tab pin {session} {tab} --hat {hat}", None, 60),
    a("tab.unpin", "tab unpin {session} {tab} --hat {hat}", None, 60),
    a("tab.snooze", "snooze {session} {tab} {when} --hat {hat}", None, 60),
    a("tab.unsnooze", "unsnooze --hat {hat} {window}", None, 60),
    a("tab.hibernate", "hibernate {session} {tab} --hat {hat}", None, 120),
    a("tab.wake", "wake {session} {tab} --hat {hat}", None, 120),
    a("group.new", "group add {group} --hat {hat}", None, 120),
    a("group.rename", "group rename {group} {name}", None, 60),
    a("hat.restore", "restore {hat} --order {order}", None, 600),
    a("hat.login", "login {hat}", None, 300),
    a("creds.push", "creds push {sel} {hat}", None, 120),
    a("creds.clear", "creds clear {hat} {agent}", Some("hat agent"), 120),
    a("sync", "sync", None, 300),
    a("panel.reattach", "panel reattach {event}", None, 180),
    a("panel.dismiss", "panel dismiss {event}", None, 30),
    // The queue (#388). Next may read the hats first, when the queue is old.
    a("queue.next", "next", None, 60),
    a("queue.back", "back", None, 30),
    a("queue.let-go", "next --let-go {sid}", None, 30),
    // Keeping warm types a prompt into the session, so it takes two runs:
    // the first sends nothing and says what it costs, and hatter sends only
    // when the second comes within two minutes of it. The second reads the
    // hats, sends, and waits up to 90 seconds to see the request.
    a("queue.keep-warm", "next --keep-warm {sid}", None, 120),
    a("queue.keep-warm-send", "next --keep-warm {sid} --yes", Some("sid"), 240),
];

pub fn find(name: &str) -> Option<&'static Action> {
    ACTIONS.iter().find(|a| a.name == name)
}

/// One value as one argument: something, not an option (a leading `-` would
/// be read as one, `--help` included), no control characters, not huge.
fn plain(v: &str) -> bool {
    !v.is_empty() && v.len() <= 256 && !v.starts_with('-') && !v.chars().any(char::is_control)
}

/// An event's id, as hatter makes it: a source, then four numbers, by `-`.
fn event_id(v: &str) -> bool {
    let parts: Vec<&str> = v.split('-').collect();
    v.len() <= 80
        && parts.len() == 5
        && !parts[0].is_empty()
        && parts[0].bytes().all(|b| b.is_ascii_lowercase())
        && parts[1..].iter().all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
}

/// A Claude session's id, with the characters hatter allows in one.
fn session_id(v: &str) -> bool {
    plain(v) && v.len() <= 80 && v.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// Whether `v` is a good value for the hole `hole`. Names, groups, tabs and
/// times are free text to hatter, which checks them itself; the rest have a
/// shape.
fn valid(hole: &str, v: &str) -> Result<(), String> {
    let ok = match hole {
        "window" => crate::valid_window(v),
        "order" => matches!(v, "current" | "stored"),
        "agent" => matches!(v, "claude" | "codex" | "all"),
        "when" => plain(v) && v.len() <= 64,
        "hat" | "session" | "group" | "name" | "tab" | "sel" => plain(v),
        "event" => event_id(v),
        "sid" => session_id(v),
        _ => return Err(format!("the action has an unknown hole {{{hole}}}")),
    };
    if ok {
        Ok(())
    } else {
        Err(format!("{hole}: {v:?} is not allowed here"))
    }
}

/// The holes in an argv template, each with whether it may be left out.
fn holes(argv: &str) -> Vec<(&str, bool)> {
    argv.split(' ')
        .filter_map(|w| w.strip_prefix('{').and_then(|w| w.strip_suffix('}')))
        .map(|h| match h.strip_suffix('?') {
            Some(h) => (h, true),
            None => (h, false),
        })
        .collect()
}

/// The `hatter` arguments for `name` with `args`, to run, or why not. Every
/// value must be a string for a hole the action has; a hole that isn't
/// optional must be filled; `confirm`, for an action that removes something,
/// must repeat what goes.
pub fn plan(name: &str, args: &Map<String, Value>) -> Result<Vec<String>, String> {
    build(name, args, true)
}

/// The same, to show before running: `confirm` is not asked for yet.
pub fn preview(name: &str, args: &Map<String, Value>) -> Result<Vec<String>, String> {
    build(name, args, false)
}

fn build(name: &str, args: &Map<String, Value>, run: bool) -> Result<Vec<String>, String> {
    let action = find(name).ok_or_else(|| format!("no such action: {name:?}"))?;
    let hs = holes(action.argv);
    let mut given: Vec<(&str, &str)> = Vec::new();
    for (k, v) in args {
        if k == "confirm" && action.confirm.is_some() {
            continue;
        }
        if !hs.iter().any(|(h, _)| h == k) {
            return Err(format!("{name} takes no {k:?}"));
        }
        let v = v.as_str().ok_or_else(|| format!("{k} must be text"))?;
        given.push((k.as_str(), v));
    }
    let value = |h: &str| given.iter().find(|(k, _)| *k == h).map(|(_, v)| *v);
    let mut out = Vec::new();
    for w in action.argv.split(' ') {
        match w.strip_prefix('{').and_then(|w| w.strip_suffix('}')) {
            None => out.push(w.to_string()),
            Some(h) => {
                let (h, optional) = match h.strip_suffix('?') {
                    Some(h) => (h, true),
                    None => (h, false),
                };
                match value(h) {
                    Some("") | None if optional => {}
                    None => return Err(format!("{name} needs {h}")),
                    Some(v) => {
                        valid(h, v)?;
                        out.push(v.to_string());
                    }
                }
            }
        }
    }
    if let (Some(hs), true) = (action.confirm, run) {
        let want: Vec<&str> = hs.split(' ').map(|h| value(h).unwrap_or_default()).collect();
        let want = want.join(" ");
        if args.get("confirm").and_then(Value::as_str) != Some(want.as_str()) {
            return Err(format!("{name} asks first: it runs only when confirm is {want:?}"));
        }
    }
    Ok(out)
}

/// The action's command as docs/gui.md writes it: `<x>` for a hole, `[x]`
/// for one that may be left out.
pub fn doc_form(action: &Action) -> String {
    let words: Vec<String> = action
        .argv
        .split(' ')
        .map(|w| match w.strip_prefix('{').and_then(|w| w.strip_suffix('}')) {
            None => w.to_string(),
            Some(h) => match h.strip_suffix('?') {
                Some(h) => format!("[{h}]"),
                None => format!("<{h}>"),
            },
        })
        .collect();
    format!("hatter {}", words.join(" "))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn args(v: Value) -> Map<String, Value> {
        v.as_object().unwrap().clone()
    }

    #[test]
    fn an_event_id_has_hatters_shape() {
        for ok in ["watch-1767268800-4242-1234-1", "panel-1-2-3-4"] {
            assert!(event_id(ok), "{ok}");
        }
        for bad in ["", "watch", "-1-2-3-4", "Watch-1-2-3-4", "watch-1-2-3", "watch-1-2-3-4-5", "watch-1-2-x-4", "watch-1-2--4", "../x-1-2-3-4"] {
            assert!(!event_id(bad), "{bad}");
        }
    }

    #[test]
    fn a_valid_action_gives_its_command() {
        let argv = plan("tab.pin", &args(json!({"session": "dev-atlas", "tab": "0", "hat": "dev"}))).unwrap();
        assert_eq!(argv, ["tab", "pin", "dev-atlas", "0", "--hat", "dev"]);
    }

    #[test]
    fn a_value_with_spaces_stays_one_argument() {
        let argv = plan("tab.snooze", &args(json!({"session": "s", "tab": "notes", "when": "tomorrow 9am", "hat": "dev"}))).unwrap();
        assert_eq!(argv, ["snooze", "s", "notes", "tomorrow 9am", "--hat", "dev"]);
    }

    #[test]
    fn an_unknown_action_is_refused() {
        let e = plan("tab.explode", &args(json!({}))).unwrap_err();
        assert!(e.contains("no such action"), "{e}");
    }

    #[test]
    fn a_bad_argument_is_refused() {
        // An option where a value goes: hatter would read it as one.
        for bad in ["--help", "-x", "", "a\nb"] {
            let e = plan("tab.pin", &args(json!({"session": bad, "tab": "0", "hat": "dev"}))).unwrap_err();
            assert!(e.contains("session") || e.contains("needs"), "{bad:?}: {e}");
        }
        let e = plan("hat.restore", &args(json!({"hat": "dev", "order": "ask"}))).unwrap_err();
        assert!(e.contains("order"), "{e}");
        let e = plan("tab.unsnooze", &args(json!({"hat": "dev", "window": "12"}))).unwrap_err();
        assert!(e.contains("window"), "{e}");
        let e = plan("tab.pin", &args(json!({"session": "s", "tab": 0, "hat": "dev"}))).unwrap_err();
        assert!(e.contains("text"), "{e}");
    }

    #[test]
    fn a_missing_or_extra_argument_is_refused() {
        let e = plan("tab.pin", &args(json!({"session": "s", "hat": "dev"}))).unwrap_err();
        assert!(e.contains("needs tab"), "{e}");
        let e = plan("sync", &args(json!({"extra": "--force"}))).unwrap_err();
        assert!(e.contains("takes no"), "{e}");
        // confirm is no hole of an action that removes nothing.
        let e = plan("tab.pin", &args(json!({"session": "s", "tab": "0", "hat": "dev", "confirm": "s"}))).unwrap_err();
        assert!(e.contains("takes no"), "{e}");
    }

    #[test]
    fn an_optional_hole_is_dropped_when_empty_and_kept_when_given() {
        let argv = plan("tab.new", &args(json!({"session": "s", "hat": "dev"}))).unwrap();
        assert_eq!(argv, ["tab", "s", "--hat", "dev"]);
        let argv = plan("tab.new", &args(json!({"session": "s", "name": "", "hat": "dev"}))).unwrap();
        assert_eq!(argv, ["tab", "s", "--hat", "dev"]);
        let argv = plan("tab.new", &args(json!({"session": "s", "name": "notes", "hat": "dev"}))).unwrap();
        assert_eq!(argv, ["tab", "s", "notes", "--hat", "dev"]);
        // Given, it is checked like any other.
        assert!(plan("tab.new", &args(json!({"session": "s", "name": "-x", "hat": "dev"}))).is_err());
    }

    #[test]
    fn removing_runs_only_when_confirm_repeats_what_goes() {
        let base = json!({"session": "dev-atlas", "hat": "dev"});
        let e = plan("workspace.remove", &args(base.clone())).unwrap_err();
        assert!(e.contains("confirm"), "{e}");
        let mut wrong = base.clone();
        wrong["confirm"] = json!("dev-other");
        assert!(plan("workspace.remove", &args(wrong)).is_err());
        let mut right = base;
        right["confirm"] = json!("dev-atlas");
        assert_eq!(plan("workspace.remove", &args(right)).unwrap(), ["rm", "dev-atlas", "--hat", "dev"]);
        // A login is confirmed by hat and agent: a yes to clearing Claude is
        // no yes to clearing Codex.
        let e = plan("creds.clear", &args(json!({"hat": "dev", "agent": "codex", "confirm": "dev claude"}))).unwrap_err();
        assert!(e.contains("confirm"), "{e}");
        assert!(plan("creds.clear", &args(json!({"hat": "dev", "agent": "codex", "confirm": "dev"}))).is_err());
        assert_eq!(plan("creds.clear", &args(json!({"hat": "dev", "agent": "codex", "confirm": "dev codex"}))).unwrap(),
                   ["creds", "clear", "dev", "codex"]);
    }

    #[test]
    fn keeping_warm_takes_two_steps() {
        let a = json!({"sid": "0000-01"});
        assert_eq!(plan("queue.keep-warm", &args(a.clone())).unwrap(), ["next", "--keep-warm", "0000-01"], "the first never says --yes");
        assert!(plan("queue.keep-warm-send", &args(a)).unwrap_err().contains("confirm"));
        assert!(plan("queue.keep-warm-send", &args(json!({"sid": "0000-01", "confirm": "0000-02"}))).is_err());
        assert_eq!(plan("queue.keep-warm-send", &args(json!({"sid": "0000-01", "confirm": "0000-01"}))).unwrap(),
                   ["next", "--keep-warm", "0000-01", "--yes"]);
        for bad in ["--yes", "", "a b", "a/b"] {
            assert!(plan("queue.let-go", &args(json!({"sid": bad}))).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn the_preview_needs_no_confirm_and_the_run_does() {
        let a = args(json!({"session": "dev-atlas", "hat": "dev"}));
        assert_eq!(preview("workspace.remove", &a).unwrap(), ["rm", "dev-atlas", "--hat", "dev"]);
        assert!(plan("workspace.remove", &a).is_err());
        // The preview still checks every value.
        assert!(preview("workspace.remove", &args(json!({"session": "-x", "hat": "dev"}))).is_err());
    }

    #[test]
    fn every_hole_has_a_kind() {
        for a in ACTIONS {
            for (h, _) in holes(a.argv) {
                if let Err(e) = valid(h, "x") {
                    assert!(!e.contains("unknown hole"), "{}: {e}", a.name);
                }
            }
            if let Some(cs) = a.confirm {
                for c in cs.split(' ') {
                    assert!(holes(a.argv).iter().any(|(h, o)| *h == c && !o), "{}: confirm names a needed hole", a.name);
                }
            }
        }
    }

    #[test]
    fn names_are_unique() {
        for (i, a) in ACTIONS.iter().enumerate() {
            assert!(ACTIONS[i + 1..].iter().all(|b| b.name != a.name), "{} twice", a.name);
        }
    }

    /// docs/gui.md's Actions table is this list: the same names, the same
    /// commands, and the same actions asking first.
    #[test]
    fn the_docs_table_is_this_list() {
        let doc = include_str!("../../../docs/gui.md");
        let start = doc.find("\n## Actions").expect("docs/gui.md has an Actions section");
        let section = &doc[start + 1..];
        let section = &section[..section[1..].find("\n## ").map_or(section.len(), |i| i + 1)];
        let mut rows: Vec<(String, String, bool)> = section
            .lines()
            .filter(|l| l.starts_with("| `"))
            .map(|l| {
                let cells: Vec<&str> = l.trim_matches('|').split('|').map(str::trim).collect();
                assert_eq!(cells.len(), 3, "row {l:?}");
                (cells[0].trim_matches('`').to_string(), cells[1].trim_matches('`').to_string(), !cells[2].is_empty())
            })
            .collect();
        let mut want: Vec<(String, String, bool)> =
            ACTIONS.iter().map(|a| (a.name.to_string(), doc_form(a), a.confirm.is_some())).collect();
        rows.sort();
        want.sort();
        assert_eq!(rows, want);
    }
}
