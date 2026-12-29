//! The app's settings: what they are, which values each may take, and the
//! file they are kept in. The page sends a whole settings object; nothing in
//! it is used until every field has been checked here. See docs/gui.md.

use std::path::Path;

use serde_json::{json, Map, Value};
use tauri_plugin_global_shortcut::Shortcut;

/// The filters a setting may turn on at start. The same keys as the page's
/// "Show only" boxes (gui/ui/app.js, FILTERS).
pub const FILTER_KEYS: &[&str] = &["needs", "working", "idle", "snoozed", "asleep", "shell"];

pub const THEMES: &[&str] = &["system", "light", "dark"];
pub const SORTS: &[&str] = &["activity", "name"];
pub const EXPANDS: &[&str] = &["auto", "all", "none"];

/// The shortest and longest wait between refreshes, in seconds. The page
/// still waits longer when hatter is slow.
pub const REFRESH_MIN: u64 = 5;
pub const REFRESH_MAX: u64 = 600;

/// The system-wide keys: each names a hatter command, and the arguments it
/// runs are fixed here, never taken from the settings. More keys are more
/// rows. Each key works whichever app is in front.
pub const KEY_ACTIONS: &[(&str, &[&str])] = &[("next", &["next"]), ("back", &["back"])];

/// The keys at first: Option-Command on macOS, taking two of cmux's own keys
/// on purpose (docs/gui.md says which), and Control-Alt-Shift elsewhere,
/// since Windows keeps the Windows key's for itself.
pub fn default_keys() -> Vec<(String, String)> {
    default_keys_on(cfg!(target_os = "macos"))
}

/// The default keys on macOS or elsewhere, so a test on either sees both.
fn default_keys_on(mac: bool) -> Vec<(String, String)> {
    let m = if mac { "Alt+Cmd" } else { "Ctrl+Alt+Shift" };
    vec![("next".into(), format!("{m}+N")), ("back".into(), format!("{m}+B"))]
}

/// A key as typed: empty is off; anything else must be a key the system
/// can register.
pub fn parse_key(s: &str) -> Result<Option<Shortcut>, String> {
    if s.trim().is_empty() {
        return Ok(None);
    }
    s.parse::<Shortcut>()
        .map(Some)
        .map_err(|e| format!("{s:?} is not a key hatter can use ({e}); write it like {}", default_keys()[0].1))
}

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    pub refresh_seconds: u64,
    pub theme: String,
    pub sort: String,
    pub expand: String,
    pub filters: Vec<String>,
    pub close_to_tray: bool,
    /// (action, key) for each of KEY_ACTIONS, in that order; "" is off.
    pub keys: Vec<(String, String)>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            refresh_seconds: REFRESH_MIN,
            theme: "system".into(),
            sort: "activity".into(),
            expand: "auto".into(),
            filters: Vec::new(),
            close_to_tray: true,
            keys: default_keys(),
        }
    }
}

impl Settings {
    pub fn to_json(&self) -> Value {
        json!({
            "refresh_seconds": self.refresh_seconds,
            "theme": self.theme,
            "sort": self.sort,
            "expand": self.expand,
            "filters": self.filters,
            "close_to_tray": self.close_to_tray,
            "keys": self.keys.iter().map(|(a, k)| (a.clone(), Value::String(k.clone())))
                .collect::<Map<String, Value>>(),
        })
    }
}

fn one_of(m: &Map<String, Value>, key: &str, allowed: &[&str], into: &mut String) -> Result<(), String> {
    match m.get(key) {
        None => Ok(()),
        Some(Value::String(s)) if allowed.contains(&s.as_str()) => {
            *into = s.clone();
            Ok(())
        }
        Some(v) => Err(format!("{key} must be one of {}, not {v}", allowed.join(", "))),
    }
}

/// Check a settings object from the page or the file. Every key must be
/// known and every value allowed; a key left out keeps its default. Nothing
/// is half-applied: any bad field refuses the whole object.
pub fn parse(v: &Value) -> Result<Settings, String> {
    let m = v.as_object().ok_or("settings must be an object")?;
    let known = [
        "refresh_seconds",
        "theme",
        "sort",
        "expand",
        "filters",
        "close_to_tray",
        "keys",
    ];
    if let Some(k) = m.keys().find(|k| !known.contains(&k.as_str())) {
        return Err(format!("unknown setting: {k:?}"));
    }
    let mut s = Settings::default();
    if let Some(r) = m.get("refresh_seconds") {
        match r.as_u64() {
            Some(n) if (REFRESH_MIN..=REFRESH_MAX).contains(&n) => s.refresh_seconds = n,
            _ => {
                return Err(format!(
                    "refresh_seconds must be a whole number from {REFRESH_MIN} to {REFRESH_MAX}, not {r}"
                ))
            }
        }
    }
    one_of(m, "theme", THEMES, &mut s.theme)?;
    one_of(m, "sort", SORTS, &mut s.sort)?;
    one_of(m, "expand", EXPANDS, &mut s.expand)?;
    if let Some(f) = m.get("filters") {
        let arr = f.as_array().ok_or("filters must be a list")?;
        for x in arr {
            match x.as_str() {
                Some(k) if FILTER_KEYS.contains(&k) => {
                    if !s.filters.iter().any(|y| y == k) {
                        s.filters.push(k.to_string());
                    }
                }
                _ => {
                    return Err(format!(
                        "filters may hold only {}, not {x}",
                        FILTER_KEYS.join(", ")
                    ))
                }
            }
        }
    }
    if let Some(c) = m.get("close_to_tray") {
        s.close_to_tray = c.as_bool().ok_or("close_to_tray must be true or false")?;
    }
    if let Some(k) = m.get("keys") {
        let km = k.as_object().ok_or("keys must be an object")?;
        if let Some(a) = km.keys().find(|a| !KEY_ACTIONS.iter().any(|(x, _)| x == a)) {
            return Err(format!("unknown key action: {a:?}"));
        }
        let mut seen: Vec<(Shortcut, String)> = Vec::new();
        for (action, key) in s.keys.iter_mut() {
            if let Some(v) = km.get(action.as_str()) {
                *key = v.as_str().ok_or(format!("keys.{action} must be text"))?.trim().to_string();
            }
            if let Some(sc) = parse_key(key)? {
                if let Some((_, other)) = seen.iter().find(|(x, _)| *x == sc) {
                    return Err(format!("{key} is the key for both {other} and {action}"));
                }
                seen.push((sc, action.clone()));
            }
        }
    }
    Ok(s)
}

/// Read the settings file. A missing file is the defaults. A file that is not
/// valid is also the defaults, with the reason, so one bad edit by hand
/// can't stop the app from starting.
pub fn load(file: &Path) -> (Settings, Option<String>) {
    let text = match std::fs::read_to_string(file) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return (Settings::default(), None),
        Err(e) => return (Settings::default(), Some(format!("could not read settings: {e}"))),
    };
    match serde_json::from_str::<Value>(&text)
        .map_err(|e| e.to_string())
        .and_then(|v| parse(&v))
    {
        Ok(s) => (s, None),
        Err(e) => (
            Settings::default(),
            Some(format!("settings file ignored, using defaults: {e}")),
        ),
    }
}

/// Write the settings file whole: to a temporary file beside it, then a
/// rename, so a crash mid-write leaves the old file and never half a new one.
pub fn save(file: &Path, s: &Settings) -> Result<(), String> {
    let dir = file.parent().ok_or("the settings file has no directory")?;
    std::fs::create_dir_all(dir).map_err(|e| format!("could not make {}: {e}", dir.display()))?;
    let tmp = file.with_extension("json.tmp");
    let text = serde_json::to_string_pretty(&s.to_json()).expect("settings serialise");
    std::fs::write(&tmp, text + "\n").map_err(|e| format!("could not write settings: {e}"))?;
    std::fs::rename(&tmp, file).map_err(|e| format!("could not save settings: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_empty_object_is_the_defaults() {
        assert_eq!(parse(&json!({})).unwrap(), Settings::default());
    }

    #[test]
    fn a_full_object_is_taken_whole() {
        let s = parse(&json!({
            "refresh_seconds": 30, "theme": "dark", "sort": "name", "expand": "all",
            "filters": ["needs", "working", "needs"], "close_to_tray": false
        }))
        .unwrap();
        assert_eq!(s.refresh_seconds, 30);
        assert_eq!(s.theme, "dark");
        assert_eq!(s.sort, "name");
        assert_eq!(s.expand, "all");
        assert_eq!(s.filters, vec!["needs", "working"], "a repeat is kept once");
        assert!(!s.close_to_tray);
        assert_eq!(parse(&s.to_json()).unwrap(), s, "to_json reads back the same");
    }

    #[test]
    fn keys_are_taken_checked_and_kept() {
        let s = parse(&json!({"keys": {"next": " Ctrl+Shift+F9 ", "back": ""}})).unwrap();
        assert_eq!(s.keys, vec![("next".into(), "Ctrl+Shift+F9".into()), ("back".into(), "".into())],
                   "trimmed; empty is off");
        assert_eq!(parse(&s.to_json()).unwrap(), s, "to_json reads back the same");
        let s = parse(&json!({"keys": {"back": "Alt+F1"}})).unwrap();
        assert_eq!(s.keys[0], default_keys()[0], "a key left out keeps its default");
        for bad in [
            json!({"keys": {"next": "Ctrl+Nonsense"}}),
            json!({"keys": {"next": 5}}),
            json!({"keys": {"open": "Ctrl+Alt+O"}}),
            json!({"keys": ["Ctrl+N"]}),
            json!({"keys": {"next": "Ctrl+Alt+F2", "back": "Alt+Ctrl+F2"}}),
        ] {
            assert!(parse(&bad).is_err(), "{bad} was taken");
        }
    }

    #[test]
    fn the_default_keys_on_each_system() {
        for (mac, next, back) in [(true, "Alt+Cmd+N", "Alt+Cmd+B"), (false, "Ctrl+Alt+Shift+N", "Ctrl+Alt+Shift+B")] {
            let keys = default_keys_on(mac);
            assert_eq!(keys, vec![("next".into(), next.into()), ("back".into(), back.into())], "mac: {mac}");
            for (a, k) in &keys {
                assert!(parse_key(k).unwrap().is_some(), "{a}: {k}");
            }
            assert_eq!(keys.len(), KEY_ACTIONS.len());
        }
        assert_eq!(default_keys(), default_keys_on(cfg!(target_os = "macos")));
    }

    #[test]
    fn a_refused_key_shows_this_systems_default_as_the_example() {
        let e = parse_key("Ctrl+Nonsense").unwrap_err();
        assert!(e.ends_with(&format!("write it like {}", default_keys()[0].1)), "{e}");
    }

    #[test]
    fn an_unknown_key_is_refused() {
        let e = parse(&json!({"hatter_bin": "/tmp/x"})).unwrap_err();
        assert!(e.contains("unknown setting"), "{e}");
    }

    #[test]
    fn bad_values_are_refused() {
        for bad in [
            json!({"refresh_seconds": 4}),
            json!({"refresh_seconds": 601}),
            json!({"refresh_seconds": 7.5}),
            json!({"refresh_seconds": "10"}),
            json!({"theme": "blue"}),
            json!({"sort": 1}),
            json!({"expand": "some"}),
            json!({"filters": "needs"}),
            json!({"filters": ["needs", "bogus"]}),
            json!({"close_to_tray": "yes"}),
            json!([]),
        ] {
            assert!(parse(&bad).is_err(), "{bad} was taken");
        }
    }

    #[test]
    fn the_limits_themselves_are_allowed() {
        assert_eq!(parse(&json!({"refresh_seconds": 5})).unwrap().refresh_seconds, 5);
        assert_eq!(parse(&json!({"refresh_seconds": 600})).unwrap().refresh_seconds, 600);
    }

    fn dir(test: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("hatter-gui-settings-{}-{test}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn save_then_load_round_trips() {
        let f = dir("round").join("settings.json");
        let s = Settings { theme: "light".into(), filters: vec!["idle".into()], ..Settings::default() };
        save(&f, &s).unwrap();
        assert_eq!(load(&f), (s, None));
        assert!(!f.with_extension("json.tmp").exists(), "the temporary file is gone");
    }

    #[test]
    fn a_missing_file_is_the_defaults_quietly() {
        assert_eq!(load(&dir("missing").join("settings.json")), (Settings::default(), None));
    }

    #[test]
    fn a_bad_file_is_the_defaults_with_a_reason() {
        let d = dir("bad");
        std::fs::create_dir_all(&d).unwrap();
        let f = d.join("settings.json");
        std::fs::write(&f, "{\"theme\": \"plaid\"}").unwrap();
        let (s, why) = load(&f);
        assert_eq!(s, Settings::default());
        assert!(why.unwrap().contains("theme"));
        std::fs::write(&f, "not json").unwrap();
        assert!(load(&f).1.is_some());
    }
}
