// The settings form, the same in the Settings window and in the main
// window's settings dialog. Each change sends the whole settings object to
// the app, which checks every field before it keeps any (src/settings.rs).
// A change made in one window shows in the other through the "settings"
// event.
"use strict";

(function () {
  const T = window.__TAURI__;
  const invoke = T.core.invoke;
  const host = document.getElementById("settings-form");
  if (!host) return;

  const mac = /Mac/.test((window.navigator && window.navigator.userAgent) || "");

  // The keys and values are src/settings.rs's; the words are for people.
  const REFRESH = [[5, "5 seconds"], [10, "10 seconds"], [30, "30 seconds"], [60, "1 minute"],
                   [120, "2 minutes"], [300, "5 minutes"], [600, "10 minutes"]];
  const THEMES = [["system", "System"], ["light", "Light"], ["dark", "Dark"]];
  const SORTS = [["activity", "Latest activity first"], ["name", "Name"]];
  const EXPANDS = [["auto", "Open if there is only one hat"],
                   ["all", "All open"], ["none", "All closed"]];
  // The system-wide keys, by action (src/settings.rs, KEY_ACTIONS).
  const KEYS = [["next", "Go to the next session"], ["back", "Go back"]];
  const FILTERS = [["needs", "Needs you"], ["working", "Working"], ["idle", "Idle"],
                   ["snoozed", "Snoozed"], ["asleep", "Asleep"], ["shell", "Shell"]];

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }

  let current = null;     // the settings the app last confirmed
  const inputs = {};      // name -> the inputs for it

  // One row: a label column and a control column, as macOS settings lay out.
  function row(label, control, help) {
    const r = el("div", "setting");
    r.append(el("div", "setting-label", label));
    const c = el("div", "setting-control");
    c.append(control);
    if (help) c.append(el("p", "setting-help", help));
    r.append(c);
    return r;
  }

  function radios(name, label, options, across) {
    const fs = el("fieldset", across ? "choices across" : "choices");
    fs.append(el("legend", "visually-hidden", label));
    inputs[name] = [];
    options.forEach(([value, words]) => {
      const l = el("label", "choice");
      const i = el("input");
      i.type = "radio";
      i.name = "setting-" + name;
      i.value = value;
      i.addEventListener("change", save);
      inputs[name].push(i);
      l.append(i, " " + words);
      fs.append(l);
    });
    return row(label, fs);
  }

  function build() {
    const sel = el("select");
    sel.id = "setting-refresh";
    sel.setAttribute("aria-label", "Refresh every");
    REFRESH.forEach(([s, words]) => {
      const o = el("option", null, words);
      o.value = String(s);
      sel.append(o);
    });
    sel.addEventListener("change", save);
    inputs.refresh = [sel];

    const filters = el("fieldset", "choices grid");
    filters.append(el("legend", "visually-hidden", "Filters on at start"));
    inputs.filters = [];
    FILTERS.forEach(([key, words]) => {
      const l = el("label", "choice");
      const i = el("input");
      i.type = "checkbox";
      i.value = key;
      i.addEventListener("change", save);
      inputs.filters.push(i);
      l.append(i, " " + words);
      filters.append(l);
    });

    const tray = el("label", "choice");
    const t = el("input");
    t.type = "checkbox";
    t.addEventListener("change", save);
    inputs.tray = [t];
    tray.append(t, mac ? " Keep hatter in the menu bar" : " Keep hatter in the tray");

    const keys = el("div", "choices keys");
    inputs.keys = [];
    KEYS.forEach(([action, words]) => {
      const l = el("label", "choice key");
      const i = el("input");
      i.type = "text";
      i.name = "key-" + action;
      i.value = "";
      i.setAttribute("spellcheck", "false");
      i.setAttribute("placeholder", "off");
      i.addEventListener("change", save);
      inputs.keys.push(i);
      l.append(words + " ", i);
      keys.append(l);
    });

    const msg = el("p", "settings-msg");
    msg.id = "settings-msg";
    msg.setAttribute("role", "status");
    inputs.msg = msg;

    host.replaceChildren(
      el("h3", "settings-section", "General"),
      row("Refresh every", sel, "hatter asks each hat over ssh, so a busy or slow hat may take longer."),
      radios("theme", "Appearance", THEMES, true),
      el("h3", "settings-section", "Hats"),
      radios("sort", "Order hats by", SORTS, true),
      radios("expand", "At start", EXPANDS),
      row("Filters on at start", filters),
      el("h3", "settings-section", "Window"),
      row("On close", tray, "Off: closing the window quits hatter."),
      el("h3", "settings-section", "Keys"),
      row("Anywhere", keys, "These work whichever app is in front. Write a key like " +
          (mac ? "Ctrl+Alt+Cmd+N" : "Ctrl+Alt+Shift+N") + "; leave it empty to turn it off."),
      msg);
  }

  function show(s) {
    current = s;
    const sel = inputs.refresh[0];
    // A value set by hand in the file that the list does not have is shown
    // as it is, so the form never sends a value the app did not give it.
    if (![...sel.querySelectorAll("option")].some(o => o.value === String(s.refresh_seconds))) {
      const o = el("option", "custom", s.refresh_seconds + " seconds");
      o.value = String(s.refresh_seconds);
      sel.append(o);
    }
    sel.value = String(s.refresh_seconds);
    ["theme", "sort", "expand"].forEach(n => inputs[n].forEach(i => { i.checked = i.value === s[n]; }));
    inputs.filters.forEach(i => { i.checked = s.filters.includes(i.value); });
    inputs.tray[0].checked = !!s.close_to_tray;
    inputs.keys.forEach(i => { i.value = (s.keys || {})[i.name.slice(4)] || ""; });
  }

  function read() {
    const pick = n => (inputs[n].find(i => i.checked) || {}).value || current[n];
    return {
      refresh_seconds: Number(inputs.refresh[0].value) || current.refresh_seconds,
      theme: pick("theme"),
      sort: pick("sort"),
      expand: pick("expand"),
      filters: inputs.filters.filter(i => i.checked).map(i => i.value),
      close_to_tray: inputs.tray[0].checked,
      keys: Object.fromEntries(inputs.keys.map(i => [i.name.slice(4), i.value.trim()])),
    };
  }

  // Only the newest save's answer is shown: an older one arriving late would
  // put back a choice the person has since changed.
  let seq = 0;
  async function save() {
    if (!current) return;
    const mine = ++seq;
    try {
      const s = await invoke("set_settings", { settings: read() });
      if (mine !== seq) return;
      show(s);
      inputs.msg.textContent = "Saved.";
    } catch (e) {
      if (mine !== seq) return;
      // Back to what the app holds, so the form never shows a setting that
      // is not in force.
      show(current);
      inputs.msg.textContent = "Not saved: " + e;
    }
  }

  build();
  invoke("get_settings").then(r => {
    show(r.settings);
    if (r.problem) inputs.msg.textContent = r.problem;
  }, e => { inputs.msg.textContent = "Could not read the settings: " + e; });
  if (T.event) T.event.listen("settings", e => { show(e.payload); });
})();
