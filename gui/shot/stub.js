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
//   ?dialog=settings      the settings dialog open over the page
//   ?mac=1                the toolbar's room for the macOS window buttons
//
// gui/tests/stub.test.js checks that every command the app defines is answered
// here, so a new command can't leave the shots drawing an error.
"use strict";

(function () {
  const F = window.__SHOT_FIXTURES__ || {};
  const q = new URLSearchParams(window.location.search);

  const settings = {
    refresh_seconds: 600, theme: "system", sort: "activity", expand: "auto",
    filters: [], close_to_tray: true,
  };
  if (q.get("open") === "all") settings.expand = "all";
  if (q.get("open") === "none") settings.expand = "none";
  if (q.get("filters")) settings.filters = q.get("filters").split(",").filter(Boolean);

  const recorded = [];
  const COMMANDS = {
    state: () => ({ ms: 400, doc: F.state }),
    creds: () => F.creds,
    creds_status: () => F.creds_status,
    get_settings: () => ({ settings: Object.assign({}, settings), problem: null }),
    set_settings: args => { recorded.push(["set_settings", args]); return args.settings; },
    goto: args => { recorded.push(["goto", args]); return null; },
  };

  window.__TAURI__ = {
    core: {
      invoke(cmd, args) {
        const f = COMMANDS[cmd];
        if (!f) return Promise.reject("the shot stub does not answer " + cmd);
        return Promise.resolve(f(args || {}));
      },
    },
    event: { listen() { return Promise.resolve(() => {}); } },
  };
  window.__SHOT__ = { commands: Object.keys(COMMANDS), recorded };

  // After the page's own scripts have run and drawn once: the same clicks a
  // person would make.
  function apply() {
    document.body.classList.toggle("mac", q.get("mac") === "1");
    if (q.get("view") === "creds") {
      const tab = document.getElementById("tab-creds");
      if (tab) tab.click();
    }
    if (q.get("dialog") === "settings") {
      const gear = document.getElementById("open-settings");
      if (gear) gear.click();
    }
  }
  window.addEventListener("load", () => setTimeout(apply, 0));
})();
