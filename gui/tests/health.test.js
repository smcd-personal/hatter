// Tests for ui/health.js, the Health tab (#216), run with plain node:
//   node gui/tests/health.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/health.js"), "utf8");
const G = 1767268800;

const HEALTHY = {
  schema: 1, generated: G,
  timer: { installed: true, interval: 60, last_run: G - 30, stale: false },
  watcher: { installed: true, running: true, pid: 77, last_event: G - 5, last_action: null },
  sync: { state: "ok", at: G - 30, error: null },
  backup: null,
  snapshots: { count: 3, keep: 8 },
  problems: [],
};
const BROKEN = Object.assign({}, HEALTHY, {
  timer: { installed: true, interval: 60, last_run: G - 1200, stale: true },
  watcher: { installed: true, running: false, pid: null, last_event: G - 9000, last_action: null },
  problems: [
    { id: "timer.stale", what: "The autosave timer has not run for 20 minutes.", fix: "hatter autosave install" },
    { id: "watcher.stopped", what: "The watcher is installed but not running.", fix: "hatter autosave install" },
  ],
});
const ROWS = {
  schema: 1, generated: G,
  rows: [
    { time: "2026-01-01T11:50:00Z", ts: G - 600, source: "watch", kind: "closed", outcome: "running",
      hat: "dev", workspace: "webapp-api", reason: "'webapp-api' closed in cmux while its tmux session still runs" },
  ],
};

async function load() {
  const calls = [];
  const pending = [];
  const document = makeDocument();
  // No setTimeout: the tab must never poll.
  const ctx = {
    window: { __TAURI__: { core: { invoke(cmd, args) {
      calls.push([cmd, args]);
      return new Promise((res, rej) => pending.push({ cmd, res, rej }));
    } } } },
    document, Object, Promise, Math, Date, console, String, Number, JSON,
  };
  vm.runInNewContext(src, ctx);
  const settle = () => new Promise(r => setImmediate(r));
  const take = cmd => { const i = pending.findIndex(p => p.cmd === cmd); assert(i >= 0, "no pending " + cmd); return pending.splice(i, 1)[0]; };
  const answer = async (cmd, doc) => { take(cmd).res(doc); await settle(); };
  const fail = async (cmd, e) => { take(cmd).rej(e); await settle(); };
  const text = () => document.getElementById("health").textContent;
  return { H: ctx.window.HatterHealth, window: ctx.window, calls, pending, answer, fail, text, document };
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("shown: asks for health and the history, everything hatter did in the last day", async () => {
  const t = await load();
  t.H.show();
  const cmds = t.calls.map(c => c[0]);
  assert.deepStrictEqual(cmds.sort(), ["health", "history"]);
  const f = t.calls.find(c => c[0] === "history")[1].filters;
  assert.strictEqual(f.kind, "watch,autosave");
  assert.strictEqual(f.since, "1d");
  assert(!("hat" in f) && !("workspace" in f) && !("tab" in f), "no scope: " + JSON.stringify(f));
  assert(typeof f.limit === "number");
});

test("a stopped watcher and a stale timer are problems, each with the command that fixes it", async () => {
  const t = await load();
  t.H.show();
  await t.answer("health", BROKEN);
  const s = t.text();
  assert(s.includes("stopped"), s);
  assert(s.includes("stale"), s);
  assert(s.includes("The autosave timer has not run for 20 minutes."), s);
  assert(s.includes("The watcher is installed but not running."), s);
  assert.strictEqual((s.match(/Fix: hatter autosave install/g) || []).length, 2, s);
});

test("a paste guard that was too late is marked for attention, one in time is not", async () => {
  for (const [outcome, mark] of [["late", "!"], ["ok", "✓"]]) {
    const t = await load();
    t.H.show();
    await t.answer("health", HEALTHY);
    await t.answer("history", { schema: 1, generated: G, rows: [
      { time: "x", ts: G - 60, source: "watch", kind: "paste", outcome, workspace: "webapp-api", reason: "paste guard" }] });
    assert(t.text().includes(mark + outcome), t.text());
  }
});

test("healthy: both running, and it says there are no problems", async () => {
  const t = await load();
  t.H.show();
  await t.answer("health", HEALTHY);
  const s = t.text();
  assert(/Watcher.*running/.test(s) && /Autosave timer.*running/.test(s), s);
  assert(s.includes("No problems"), s);
  assert(!s.includes("Fix:"), s);
});

test("an empty history says nothing happened, and does not look like a failure", async () => {
  const t = await load();
  t.H.show({ hat: "dev", workspace: "webapp-api" });
  await t.answer("history", { schema: 1, generated: G, rows: [] });
  const s = t.text();
  assert(s.includes("Nothing happened for hat dev, workspace webapp-api in the last day."), s);
  assert(!/Could not/.test(s), s);
});

test("a history that cannot be read says so, and is not taken for an empty one", async () => {
  const t = await load();
  t.H.show();
  await t.fail("history", "hatter history exited with 1: no such option");
  const s = t.text();
  assert(s.includes("Could not read the history: hatter history exited with 1"), s);
  assert(!s.includes("Nothing happened"), s);
});

test("a row's link scopes the history to its hat, workspace and tab", async () => {
  const t = await load();
  t.H.show({ hat: "dev", workspace: "webapp-api", tab: "server" });
  const f = t.calls.find(c => c[0] === "history")[1].filters;
  assert.strictEqual(f.hat, "dev");
  assert.strictEqual(f.workspace, "webapp-api");
  assert.strictEqual(f.tab, "server");
  await t.answer("history", ROWS);
  assert(t.text().includes("webapp-api"), t.text());
  assert(t.text().includes("Show every hat"), "a way back to everything");
});

test("cmux events are their own choice, not mixed into everything hatter did", async () => {
  const t = await load();
  t.H.show();
  await t.answer("history", ROWS);
  const sel = [...t.document.getElementById("health").querySelectorAll("select")].find(x => x.dataset.filter === "kind");
  assert(sel, "a kind select");
  sel.value = "cmux";
  sel.listeners.change();
  const last = t.calls.filter(c => c[0] === "history").pop()[1].filters;
  assert.strictEqual(last.kind, "cmux");
});

test("an answer to an older filter is not drawn over a newer one", async () => {
  const t = await load();
  t.H.show({ hat: "dev" });
  t.H.show({ hat: "ops" });
  const first = t.pending.find(p => p.cmd === "history");
  first.res({ schema: 1, generated: G, rows: [{ time: "x", ts: G, source: "watch", kind: "closed", hat: "dev", workspace: "STALE-ROW" }] });
  await new Promise(r => setImmediate(r));
  assert(!t.text().includes("STALE-ROW"), t.text());
});

test("a redraw keeps the filter inputs, and what is half typed in them", async () => {
  const t = await load();
  t.H.show();
  const find = () => [...t.document.getElementById("health").querySelectorAll("input")].find(x => x.dataset.filter === "workspace");
  const before = find();
  before.value = "webapp-a";            // typed, not yet committed
  await t.answer("health", HEALTHY);    // an answer redraws the tab
  await t.answer("history", ROWS);
  const after = find();
  assert.strictEqual(after, before, "the same input, not a new one");
  assert.strictEqual(after.value, "webapp-a");
  const calls = t.calls.filter(c => c[0] === "history").length;
  after.listeners.change();
  assert.strictEqual(t.calls.filter(c => c[0] === "history").length, calls + 1, "committing it reads again");
  assert.strictEqual(t.calls.filter(c => c[0] === "history").pop()[1].filters.workspace, "webapp-a");
});

test("Show every hat appears only with a scope, and clears it", async () => {
  const t = await load();
  t.H.show({ hat: "dev", tab: "-zsh" });
  const f = t.calls.find(c => c[0] === "history")[1].filters;
  assert.strictEqual(f.tab, "-zsh", "a tab named like an option is still its name");
  await t.answer("history", ROWS);
  const btn = [...t.document.getElementById("health").querySelectorAll("button")].find(b => b.textContent === "Show every hat");
  assert(btn && !btn.hidden, "shown with a scope");
  btn.listeners.click();
  assert(btn.hidden, "hidden once cleared");
  const last = t.calls.filter(c => c[0] === "history").pop()[1].filters;
  assert(!("hat" in last) && !("tab" in last), JSON.stringify(last));
});

test("a close still waiting for a decision links to its event panel; others do not", async () => {
  const t = await load();
  const opened = [];
  t.window.HatterPanels = { ids: async () => new Set(["watch-1-2-3-4-5"]), open: id => opened.push(id) };
  t.H.show();
  const row = (id, ws) => ({ time: "x", ts: G - 60, id, source: "watch", kind: "closed", outcome: "running",
    hat: "dev", workspace: ws, reason: "'" + ws + "' closed in cmux while its tmux session still runs" });
  await t.answer("history", { schema: 1, generated: G, rows: [row("watch-1-2-3-4-5", "webapp-docs"), row("watch-9-9-9-9-9", "webapp-api")] });
  const links = [...t.document.getElementById("health").querySelectorAll("button.panel-link")];
  assert.strictEqual(links.length, 1, "one link, for the open event");
  assert.match(links[0].getAttribute("aria-label"), /webapp-docs/);
  links[0].click();
  assert.deepStrictEqual(opened, ["watch-1-2-3-4-5"]);
});

test("an event list that cannot be read links nothing, and the rows still show", async () => {
  const t = await load();
  t.window.HatterPanels = { ids: async () => { throw new Error("no hatter"); }, open() {} };
  t.H.show();
  await t.answer("history", ROWS);
  assert(t.text().includes("webapp-api"), t.text());
  assert.strictEqual(t.document.getElementById("health").querySelectorAll("button.panel-link").length, 0);
});

(async () => {
  let failed = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.message); }
  }
  if (failed) { console.log(failed + " failed"); process.exit(1); }
})();
