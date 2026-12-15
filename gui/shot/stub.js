// A stand-in for the desktop app, so tools/gui-shot can draw the page in a
// headless browser with no app and no window (#365). It defines
// window.__TAURI__ before the page's own scripts run, answers each command
// from the example fixtures that tools/gui-shot puts in
// window.__SHOT_FIXTURES__, and records the commands that would change
// something instead of doing them.
//
// The state to draw comes from the URL, not from keystrokes:
//   ?open=all|none        every hat open or closed (default: the app's auto)
//   ?filters=needs,idle   the "Show only" filters that are on
//   ?view=creds           the Credentials tab
//   ?view=health          the Health tab
//   ?history=hat[/ws[/tab]]  the Health tab, from that row's history link
//   ?dialog=settings      the settings dialog open over the page
//   ?panel=<id>           the event panel of that open event (#213)
//   ?more=<label>         the actions (⋯) of the thing whose button reads
//                         "Actions for <label>…", e.g. more=auth refactor
//   ?choose=<choice>      then that choice in its dialog, e.g. choose=Snooze…
//   ?layout=list         the list layout (#417); ?hat=<name> picks one hat,
//                         ?sort=<column> clicks that column's heading
//   ?mac=1                the toolbar's room for the macOS window buttons;
//                         without it there is none, even when the browser
//                         runs on a Mac, so a shot is the same everywhere
// The Settings window is settings.html, with this same stub.
//
// The clock stands still at the fixture's time, so "Updated" reads the same
// in every shot. A command the stub can't answer puts a red banner across
// the page, so a shot can't quietly show the page's own error instead.
//
// gui/tests/stub.test.js checks that every command the app defines is answered
// here, so a new command can't leave the shots drawing an error.
"use strict";

(function () {
  const F = window.__SHOT_FIXTURES__ || {};
  const q = new URLSearchParams(window.location.search);

  const settings = {
    // The app's defaults. A shot is taken within 3 seconds of page time
    // (tools/gui-shot's budget), before the first 5-second refresh.
    refresh_seconds: 5, theme: "system", sort: "activity", expand: "auto",
    filters: [], close_to_tray: true,
    keys: { next: "Ctrl+Alt+Cmd+N", back: "Ctrl+Alt+Cmd+B" },
  };
  if (q.get("open") === "all") settings.expand = "all";
  if (q.get("open") === "none") settings.expand = "none";
  if (q.get("filters")) settings.filters = q.get("filters").split(",").filter(Boolean);

  // new Date() and Date.now() at the fixture's time; a Date of a given
  // time is untouched.
  if (F.state && F.state.generated) {
    const fixed = F.state.generated * 1000;
    const Real = window.Date;
    class ShotDate extends Real {
      constructor(...a) { super(...(a.length ? a : [fixed])); }
      static now() { return fixed; }
    }
    window.Date = ShotDate;
  }

  function banner(text) {
    const b = document.createElement("div");
    b.textContent = text;
    b.setAttribute("style", "position:fixed;inset:0 0 auto 0;z-index:9999;padding:12px;" +
      "background:#d00;color:#fff;font:bold 16px sans-serif");
    (document.body || document.documentElement).append(b);
  }

  // An action's command, as the app would show it, from docs/gui.md's
  // Actions table (tools/gui-shot reads it; a Rust test holds it to the
  // app's list): <x> is a value, [x] one that may be left out.
  function actionLine(name, values) {
    const form = (F.actions || {})[name];
    if (!form) throw new Error("no such action: " + name);
    const v = values || {};
    const q = x => (/[\s'"$`\\]/.test(x) ? "'" + x.replace(/'/g, "'\\''") + "'" : x);
    return form.split(" ").map(w => {
      const m = /^([<\[])(\w+)[>\]]$/.exec(w);
      if (!m) return w;
      if (v[m[2]] === undefined || v[m[2]] === "") {
        if (m[1] === "[") return null;
        throw new Error("needs " + m[2]);
      }
      return q(String(v[m[2]]));
    }).filter(w => w !== null).join(" ");
  }

  const recorded = [];
  const COMMANDS = {
    state: () => ({ ms: 400, doc: F.state }),
    creds: () => F.creds,
    creds_status: () => F.creds_status,
    health: () => F.health,
    // The fixture's rows, filtered as hatter would by hat, workspace, tab
    // and kind (a kind, its start, or a source); --since and --limit are
    // left to the fixture, which is all one recent hour.
    history: args => {
      const f = args.filters || {};
      const kinds = f.kind ? String(f.kind).split(",") : null;
      const rows = (F.history.rows || []).filter(r =>
        (!f.hat || r.hat === f.hat) && (!f.workspace || r.workspace === f.workspace) &&
        (!f.tab || r.tab === f.tab) &&
        (!kinds || kinds.some(k => k === r.kind || k === r.source || r.kind.startsWith(k + "."))));
      return Object.assign({}, F.history, { rows });
    },
    panels: () => F.panels,
    panels_ready: () => null,
    get_settings: () => ({ settings: Object.assign({}, settings), problem: null }),
    set_settings: args => { recorded.push(["set_settings", args]); return args.settings; },
    goto: args => { recorded.push(["goto", args]); return null; },
    plan_action: args => actionLine(args.action, args.args),
    run_action: args => {
      recorded.push(["run_action", args]);
      return { command: actionLine(args.action, args.args), code: 0, stdout: "", stderr: "" };
    },
  };

  window.__TAURI__ = {
    core: {
      invoke(cmd, args) {
        const f = COMMANDS[cmd];
        if (!f) {
          const why = "the shot stub does not answer " + cmd;
          banner(why);
          return Promise.reject(why);
        }
        try {
          return Promise.resolve(f(args || {}));
        } catch (e) {
          return Promise.reject(e.message || String(e));
        }
      },
    },
    event: { listen() { return Promise.resolve(() => {}); } },
  };
  window.__SHOT__ = { commands: Object.keys(COMMANDS), recorded };

  // After the page's own scripts have run and drawn once: the same clicks a
  // person would make.
  function apply() {
    document.body.classList.toggle("mac", q.get("mac") === "1");
    if (q.get("view") === "creds" || q.get("view") === "health") {
      const tab = document.getElementById("tab-" + q.get("view"));
      if (tab) tab.click();
    }
    if (q.get("layout") === "list") {
      const b = document.getElementById("layout-list");
      if (b) b.click(); else banner("no list layout");
    }
    if (q.get("hat")) {
      const pick = document.getElementById("hat-pick");
      pick.value = q.get("hat");
      if (pick.value !== q.get("hat")) banner("no hat " + q.get("hat"));
      pick.dispatchEvent(new Event("change"));
    }
    if (q.get("sort")) {
      const b = [...document.getElementById("tree").querySelectorAll("button.sort")]
        .find(x => x.dataset.sort === q.get("sort"));
      if (b) b.click(); else banner("no column " + q.get("sort"));
    }
    const hist = q.get("history");
    if (hist) {
      const [hat, workspace, tab] = hist.split("/");
      const label = tab ? "History of " + tab + " in " + workspace : workspace ? "History of workspace " + workspace : "History of hat " + hat;
      const b = [...document.getElementById("tree").querySelectorAll("button.hist")]
        .find(x => x.getAttribute("aria-label") === label);
      if (b) b.click(); else banner("no history button: " + label);
    }
    const panel = q.get("panel");
    if (panel) {
      if (window.HatterPanels) window.HatterPanels.open(panel); else banner("no event panels");
    }
    if (q.get("dialog") === "settings") {
      const gear = document.getElementById("open-settings");
      if (gear) gear.click();
    }
    const more = q.get("more");
    if (more) {
      const want = "Actions for " + more;
      const b = [...document.getElementById("tree").querySelectorAll("button.more")]
        .find(x => (x.getAttribute("aria-label") || "").startsWith(want));
      if (!b) { banner("no actions button for " + more); return; }
      b.click();
      const choose = q.get("choose");
      if (choose) {
        const c = [...document.getElementById("action-body").querySelectorAll("button")]
          .find(x => x.textContent === choose);
        if (c) c.click(); else banner("no choice " + choose);
      }
    }
  }
  window.addEventListener("load", () => setTimeout(apply, 0));
})();
