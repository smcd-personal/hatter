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
//   ?warmth=all           the tree with a tab in every size band (#388)
//   ?step=<step>          the head of the queue at that step: calm, heads-up,
//                         soon or now; or empty, stale, overload
//   ?keep=1               the popover with its keep-warm question open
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

  // The queue with its head at a step, or in one of its other states.
  const STEPS = { calm: [2580, 2400], "heads-up": [1500, 1320], soon: [460, 280], now: [250, 70] };
  function queueDoc() {
    const d = JSON.parse(JSON.stringify(F.next));
    const step = q.get("step");
    if (!step) return d;
    if (STEPS[step]) {
      Object.assign(d.queue[0], { left: STEPS[step][0], slack: STEPS[step][1], step });
    } else if (step === "empty") {
      d.queue = []; d.short = [];
    } else if (step === "stale") {
      Object.assign(d, { stale: true, queue: [], short: [], counts: null, age: 400 });
    } else if (step === "last-visit") {
      d.give_up = [Object.assign({}, d.queue[0], { left: 130, slack: -50, step: "now", under_visit: true,
        why: "less than a visit left: only going now can save it" })];
      d.queue = [d.queue[1]]; d.overload = true;
      d.current = Object.assign({}, d.queue[0], { session_id: "00000000-0000-0000-0000-000000000009", tab: "changelog", left: 290, slack: null, step: "soon" });
    } else if (step === "overload") {
      const e = Object.assign({}, d.queue[1], { left: 390, slack: 210, step: "soon", under_visit: false,
        why: "cannot be reached with the others in time; least to lose" });
      Object.assign(d, { overload: true, give_up: [e], queue: [Object.assign({}, d.queue[0], { left: 400, slack: 220, step: "soon" })],
        lost: [Object.assign({}, d.short[0], { left: null, slack: null, step: "lost",
          why: "cache gone cold: the next prompt writes 142k again" })], short: [] });
    } else {
      banner("no step " + step);
    }
    return d;
  }

  // Every band and a cold tab, on the fixture's own tabs.
  if (q.get("warmth") === "all") {
    const want = { "@2": ["limit", 351000, 220, "money"], "@3": ["heavy", 171000, 2100, "money"] };
    F.state.hats.flatMap(h => h.groups.flatMap(g => g.workspaces)).flatMap(w => w.tabs).forEach(t => {
      const w = want[t.window_id];
      if (!w) return;
      Object.assign(t.agent.cache, { state: "warm", band: w[0], ctx: w[1], recache_tokens: w[1], ttl: 3600,
        deadline_in: w[2], expires_in: w[2], loss: w[3] });
      t.agent.ctx = w[1] / 1000 + "k";
    });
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
    queue: () => queueDoc(),
    queue_close: () => { recorded.push(["queue_close"]); return null; },
    open_main: () => { recorded.push(["open_main"]); return null; },
    goto: args => { recorded.push(["goto", args]); return null; },
    plan_action: args => actionLine(args.action, args.args),
    run_action: args => {
      recorded.push(["run_action", args]);
      // hatter's own words for the first step of keeping a session warm.
      const stdout = args.action !== "queue.keep-warm" ? "" :
        "Keep warm: dev / Web app / webapp-docs / guide, 43m left.\n" +
        "  Cost: one warm read of 231k (cached input), and a short reply.\n" +
        "  Not doing it: when it goes cold, its next prompt writes 231k to the cache again.\n" +
        "To send it, run again within 2 minutes: hatter next --keep-warm " + args.args.sid + " --yes\n";
      return { command: actionLine(args.action, args.args), code: 0, stdout, stderr: "" };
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
    // Chrome lays out no window under 500 wide: hold the popover at its own.
    if (document.body.classList.contains("queue-window")) document.body.style.setProperty("width", "400px");
    if (q.get("keep") === "1") {
      const b = [...document.getElementById("q-body").querySelectorAll("button")]
        .find(x => x.textContent === "Keep warm…");
      if (b) b.click(); else banner("no Keep warm button");
    }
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
