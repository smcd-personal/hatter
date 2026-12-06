// Tests for ui/panels.js, the event panels (#213), run with plain node:
//   node gui/tests/panels.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/panels.js"), "utf8");
const G = 1767268800;
const A = "watch-1767267000-4242-1234-1";
const B = "watch-1767268000-4242-1234-2";

const ev = (id, ws, at) => ({ id, kind: "closed", hat: "dev", workspace: ws, at, person: false });
const LIST = { schema: 1, generated: G, dir: "/x", panels: [ev(B, "webapp-api", G - 800), ev(A, "webapp-docs", G - 1800)] };
const tab = (title, status, prompt) => ({ title, snoozed: null, hibernated: null,
  agent: status ? { status, idle: "12m", last_prompt: prompt } : null });
const STATE = { ms: 300, doc: { schema: 1, generated: G, hats: [
  { name: "dev", live: true, ungrouped: [], groups: [{ name: "webapp", workspaces: [
    { name: "webapp-docs", running: true, tabs: [tab("guide", "waiting", "tighten the install chapter"), tab("shell")] },
    { name: "webapp-api", running: false, tabs: [] },
  ] }] },
] } };
const HIST = { schema: 1, generated: G, rows: [
  { ts: G - 1800, source: "watch", kind: "closed", outcome: "running", hat: "dev", workspace: "webapp-docs",
    reason: "'webapp-docs' closed in cmux while its tmux session still runs" },
  { ts: G - 3600, source: "watch", kind: "reattach", outcome: "ok", hat: "dev", workspace: "webapp-docs",
    reason: "reattached it" },
] };

// panels.js against a stand-in app. Each command answers from `answers`
// (a value, or a function of the args; an Error rejects).
async function load(answers = {}) {
  const calls = [];
  const document = makeDocument();
  const dialog = document.getElementById("panel-dialog");
  dialog.open = false;
  dialog.showModal = () => { dialog.open = true; };
  dialog.close = () => { if (!dialog.open) return; dialog.open = false; if (dialog.listeners.close) dialog.listeners.close(); };
  let onPanels = null;
  const base = { panels: LIST, state: STATE, history: HIST, panels_ready: null,
    run_action: a => ({ command: "hatter " + a.action.replace(".", " ") + " " + a.args.event, code: 0, stdout: "", stderr: "" }) };
  const all = Object.assign(base, answers);
  const ctx = {
    window: { __TAURI__: {
      core: { invoke(cmd, args) {
        calls.push([cmd, args]);
        const a = all[cmd];
        if (a === undefined) return Promise.reject("no " + cmd);
        try {
          const v = typeof a === "function" ? a(args) : a;
          return v instanceof Error ? Promise.reject(v.message) : Promise.resolve(v);
        } catch (e) { return Promise.reject(e.message); }
      } },
      event: { listen(name, f) { if (name === "panels") onPanels = f; return Promise.resolve(() => {}); } },
    } },
    document, Object, Promise, Math, Date: fixedDate(), console, String, Number, JSON, Map, Set,
  };
  vm.runInNewContext(src, ctx);
  const settle = async () => { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); };
  const text = () => document.getElementById("panel-title").textContent + "\n" + document.getElementById("panel-body").textContent;
  const buttons = () => [...document.getElementById("panel-body").querySelectorAll("button")];
  const press = async label => {
    const b = buttons().find(x => x.textContent === label);
    assert(b, "no button " + label + " in: " + buttons().map(x => x.textContent));
    b.click();
    await settle();
  };
  const fire = async ids => { onPanels({ payload: ids }); await settle(); };
  return { P: ctx.window.HatterPanels, calls, dialog, text, buttons, press, fire, settle, listening: () => !!onPanels };
}

function fixedDate() {
  const D = function (...a) { return a.length ? new Date(...a) : new Date(G * 1000); };
  D.now = () => G * 1000;
  return D;
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("the app's panels event opens the dialog with what happened and what the session did since", async () => {
  const t = await load();
  assert(t.listening(), "listens for the app's panels event");
  await t.fire([A]);
  assert(t.dialog.open, "the dialog is open");
  const s = t.text();
  assert(s.includes("'webapp-docs' closed while its session still runs"), s);
  assert(s.includes("dev"), s);
  assert(s.includes("30m ago"), s);
  assert(s.includes("no one"), "says no one was at the window: " + s);
  assert(s.includes("still runs, with 2 tabs"), s);
  assert(s.includes("guide") && s.includes("waiting") && s.includes("tighten the install chapter"), s);
  assert(s.includes("reattached it"), "the timeline: " + s);
  assert.deepStrictEqual(t.buttons().map(b => b.textContent), ["Reattach", "Leave closed"]);
});

test("the timeline asks for that workspace's hatter rows of the last day", async () => {
  const t = await load();
  await t.fire([A]);
  const f = t.calls.find(c => c[0] === "history")[1].filters;
  assert.strictEqual(f.hat, "dev");
  assert.strictEqual(f.workspace, "webapp-docs");
  assert.strictEqual(f.since, "1d");
  assert(!/cmux/.test(f.kind), "not cmux's own focus events: " + f.kind);
});

test("Reattach runs the panel.reattach action for that event and shows its result", async () => {
  const t = await load();
  await t.fire([A]);
  await t.press("Reattach");
  const run = t.calls.filter(c => c[0] === "run_action");
  assert.strictEqual(run.length, 1);
  assert.deepStrictEqual(JSON.parse(JSON.stringify(run[0][1])), { action: "panel.reattach", args: { event: A } });
  const s = t.text();
  assert(s.includes("done"), s);
  assert(s.includes("hatter panel reattach " + A), s);
  assert.deepStrictEqual(t.buttons().map(b => b.textContent), ["Close"]);
  await t.press("Close");
  assert(!t.dialog.open, "closed");
});

test("Leave closed runs panel.dismiss; a failure shows its code and output", async () => {
  const t = await load({ run_action: a => ({ command: "hatter panel dismiss " + a.args.event, code: 1, stdout: "", stderr: "hatter: no open event" }) });
  await t.fire([A]);
  await t.press("Leave closed");
  assert.deepStrictEqual(JSON.parse(JSON.stringify(t.calls.find(c => c[0] === "run_action")[1])), { action: "panel.dismiss", args: { event: A } });
  const s = t.text();
  assert(s.includes("failed (1)"), s);
  assert(s.includes("no open event"), s);
});

test("a session that has ended since offers no Reattach, only Done", async () => {
  const t = await load();
  await t.fire([B]);
  const s = t.text();
  assert(s.includes("has ended since"), s);
  assert.deepStrictEqual(t.buttons().map(b => b.textContent), ["Done"]);
  await t.press("Done");
  assert.strictEqual(t.calls.find(c => c[0] === "run_action")[1].action, "panel.dismiss");
});

test("events wait their turn, oldest first as named, and an id is never queued twice", async () => {
  const t = await load();
  await t.fire([A, B, A]);
  assert(t.text().includes("webapp-docs"), t.text());
  t.P.open(A);
  t.P.open(B);
  await t.settle();
  t.dialog.close();
  await t.settle();
  assert(t.dialog.open, "the next event opens");
  assert(t.text().includes("webapp-api"), t.text());
  t.dialog.close();
  await t.settle();
  assert(!t.dialog.open, "nothing left: " + t.text());
  assert.strictEqual(t.calls.filter(c => c[0] === "history").length, 2, "each drawn once");
});

test("an event already dealt with says so and offers nothing", async () => {
  const t = await load({ panels: { schema: 1, generated: G, dir: "/x", panels: [] } });
  await t.fire([A]);
  assert(t.text().includes("dealt with already"), t.text());
  assert.deepStrictEqual(t.buttons(), []);
});

test("a tree that cannot be read is said, and the choices stay", async () => {
  const t = await load({ state: new Error("hatter timed out") });
  await t.fire([A]);
  const s = t.text();
  assert(s.includes("Could not read the tree: hatter timed out"), s);
  assert.deepStrictEqual(t.buttons().map(b => b.textContent), ["Reattach", "Leave closed"]);
});

test("a hat that did not answer says why the session's state is not known", async () => {
  const off = JSON.parse(JSON.stringify(STATE));
  off.doc.hats[0].live = false;
  off.doc.hats[0].why = "ssh to the server timed out";
  const t = await load({ state: off });
  await t.fire([A]);
  assert(t.text().includes("ssh to the server timed out, so what the session has done since is not known"), t.text());
});

test("a result that comes back after its panel closed is not drawn on the next event", async () => {
  let finish;
  const t = await load({ run_action: () => new Promise(r => { finish = r; }) });
  await t.fire([A, B]);
  await t.press("Reattach");
  t.dialog.close();                       // Escape while A's reattach runs
  // A's answer lands while B is still being drawn.
  finish({ command: "hatter panel reattach " + A, code: 0, stdout: "", stderr: "" });
  await t.settle();
  assert(t.text().includes("webapp-api"), "B is shown: " + t.text());
  assert.deepStrictEqual(t.buttons().map(b => b.textContent), ["Done"], "B keeps its own choice: " + t.text());
  assert(!t.text().includes("hatter panel reattach"), t.text());
});

test("a failure that comes back after its panel closed reopens that panel with it", async () => {
  let finish;
  const t = await load({ run_action: () => new Promise(r => { finish = r; }) });
  await t.fire([A]);
  await t.press("Reattach");
  t.dialog.close();
  await t.settle();
  assert(!t.dialog.open);
  finish({ command: "hatter panel reattach " + A, code: 1, stdout: "", stderr: "hatter: boom" });
  await t.settle();
  assert(t.dialog.open, "reopened");
  const s = t.text();
  assert(s.includes("webapp-docs") && s.includes("failed (1)") && s.includes("boom"), s);
});

test("the page tells the app it listens, only after the listener is in place", async () => {
  const t = await load();
  await t.settle();
  assert(t.listening());
  assert.strictEqual(t.calls.filter(c => c[0] === "panels_ready").length, 1);
});

test("ids() lists the events still open, for the Health tab's links", async () => {
  const t = await load();
  const ids = await t.P.ids();
  assert(ids.has(A) && ids.has(B) && ids.size === 2);
});

(async () => {
  let fails = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { fails++; console.log("FAIL " + name + "\n     " + (e.stack || e)); }
  }
  console.log(fails ? fails + " failed" : "all passed");
  process.exit(fails ? 1 : 0);
})();
