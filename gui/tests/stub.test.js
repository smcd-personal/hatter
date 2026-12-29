// Tests for gui/shot/stub.js, the stand-in app tools/gui-shot draws the page
// with (#365). Run with plain node:  node gui/tests/stub.test.js
// The stub must answer every command the app defines and the page calls, or
// a shot would quietly show an error where the page should be.
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const read = p => fs.readFileSync(path.join(__dirname, p), "utf8");
const stubSrc = read("../shot/stub.js");
const fixtures = {
  state: JSON.parse(read("../src-tauri/tests/fixtures/state.json")),
  creds: JSON.parse(read("../src-tauri/tests/fixtures/creds-list.json")),
  creds_status: JSON.parse(read("../src-tauri/tests/fixtures/creds-status.json")),
  health: JSON.parse(read("../src-tauri/tests/fixtures/health.json")),
  history: JSON.parse(read("../src-tauri/tests/fixtures/history.json")),
  panels: JSON.parse(read("../src-tauri/tests/fixtures/panels.json")),
  next: JSON.parse(read("../src-tauri/tests/fixtures/next.json")),
  actions: actionTable(),
};

// docs/gui.md's Actions table, as tools/gui-shot reads it.
function actionTable() {
  const doc = read("../../docs/gui.md");
  const start = doc.indexOf("\n## Actions");
  assert(start >= 0, "docs/gui.md has an Actions section");
  let section = doc.slice(start + 1);
  const end = section.indexOf("\n## ", 1);
  if (end > 0) section = section.slice(0, end);
  const out = {};
  for (const m of section.matchAll(/^\| `([^`]+)` \| `([^`]+)` \|/gm)) out[m[1]] = m[2];
  return out;
}

// The commands the app defines: lib.rs's generate_handler! list.
function appCommands() {
  const m = read("../src-tauri/src/lib.rs").match(/generate_handler!\[([^\]]*)\]/);
  assert(m, "lib.rs has no generate_handler! list");
  return m[1].split(",").map(s => s.trim().split("::").pop()).filter(Boolean);
}

// The commands the page calls: every invoke("name") in gui/ui.
function pageCommands() {
  const dir = path.join(__dirname, "../ui");
  const out = new Set();
  for (const f of fs.readdirSync(dir).filter(f => f.endsWith(".js"))) {
    for (const m of fs.readFileSync(path.join(dir, f), "utf8").matchAll(/invoke\(\s*"([a-z_]+)"/g)) out.add(m[1]);
  }
  return [...out];
}

// The stub, then the page's scripts, in one context as the browser runs
// them, with the URL's query `search`. Returns the context once the page has
// drawn and the stub's load step has run.
async function page(search, before = () => {}) {
  const document = makeDocument();
  document.body = document.createElement("body");
  const loads = [];
  const rejected = [];
  const window = {
    __SHOT_FIXTURES__: JSON.parse(JSON.stringify(fixtures)),
    location: { search }, Date,
    addEventListener(t, f) { if (t === "load") loads.push(f); },
  };
  const ctx = {
    window, document, URLSearchParams,
    Object, Math, Date, Promise, Set, Map, console, Number, String, JSON,
    // Only the stub's own step after load (no delay); the refresh loop's next
    // read is never run, or the test would never end.
    setTimeout(f, ms) { if (!ms) setImmediate(f); return 0; },
    clearTimeout() {},
  };
  vm.createContext(ctx);
  vm.runInContext(stubSrc, ctx);
  // Note each refused command, then pass the refusal on as the app would.
  const invoke = window.__TAURI__.core.invoke;
  window.__TAURI__.core.invoke = (cmd, args) => invoke(cmd, args).catch(e => { rejected.push(cmd); throw e; });
  for (const f of ["creds.js", "health.js", "panels.js", "actions.js", "warmth.js", "app.js"]) vm.runInContext(read("../ui/" + f), ctx);
  const settle = async () => { for (let i = 0; i < 5; i++) await new Promise(r => setImmediate(r)); };
  await settle();
  before(document);
  loads.forEach(f => f());
  await settle();
  return { ctx, window, document, rejected };
}

// The stub alone, with the fixtures, a document and a Date to replace.
function bare() {
  const document = makeDocument();
  document.body = document.createElement("body");
  const ctx = {
    window: { __SHOT_FIXTURES__: JSON.parse(JSON.stringify(fixtures)), location: { search: "" },
              addEventListener() {}, Date },
    document, URLSearchParams,
  };
  vm.runInNewContext(stubSrc, ctx);
  return ctx;
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("the stub answers every command the app defines", () => {
  const ctx = bare();
  const answered = ctx.window.__SHOT__.commands;
  const missing = appCommands().filter(c => !answered.includes(c));
  assert.deepStrictEqual(missing, [], "add these to gui/shot/stub.js: " + missing.join(", "));
});

test("the stub answers every command the page calls", () => {
  const ctx = bare();
  const answered = ctx.window.__SHOT__.commands;
  const calls = pageCommands();
  assert(calls.includes("state") && calls.includes("creds"), "found the page's invoke calls");
  const missing = calls.filter(c => !answered.includes(c));
  assert.deepStrictEqual(missing, [], "add these to gui/shot/stub.js: " + missing.join(", "));
});

test("an unknown command is refused with its name, not answered", async () => {
  const ctx = bare();
  assert.strictEqual(ctx.document.body.children.length, 0, "no banner before");
  await assert.rejects(ctx.window.__TAURI__.core.invoke("no_such"), /no_such/);
  assert(ctx.document.body.textContent.includes("does not answer no_such"), "a banner says so");
});

test("the clock stands at the fixture's time; a given time is kept", () => {
  const ctx = bare();
  const D = ctx.window.Date;
  assert.strictEqual(D.now(), fixtures.state.generated * 1000);
  assert.strictEqual(new D().getTime(), fixtures.state.generated * 1000);
  assert.strictEqual(new D(5000).getTime(), 5000);
});

test("with no query the page draws the fixture's hats, closed, with no refusal", async () => {
  const p = await page("");
  assert.deepStrictEqual(p.rejected, []);
  const toggles = [...p.document.getElementById("tree").querySelectorAll("button.hat-toggle")];
  assert.strictEqual(toggles.length, fixtures.state.hats.length);
  assert(toggles.every(b => b.getAttribute("aria-expanded") === "false"), "more than one hat starts closed");
  assert(!p.document.body.classList.contains("mac"));
});

test("open=all opens every hat", async () => {
  const p = await page("?open=all");
  const toggles = [...p.document.getElementById("tree").querySelectorAll("button.hat-toggle")];
  assert(toggles.length > 1);
  assert(toggles.every(b => b.getAttribute("aria-expanded") === "true"));
});

test("filters= turns those filters on", async () => {
  const p = await page("?open=all&filters=needs,idle");
  const s = await p.window.__TAURI__.core.invoke("get_settings");
  assert.deepStrictEqual([...s.settings.filters], ["needs", "idle"]);
  const all = await page("?open=all");
  const tabs = d => d.document.getElementById("tree").querySelectorAll("button.go").length;
  assert(tabs(p) < tabs(all), "the filter hides some tabs");
});

test("view=creds shows the Credentials tab with the fixture's logins", async () => {
  const p = await page("?view=creds");
  assert.deepStrictEqual(p.rejected, []);
  assert.strictEqual(p.document.getElementById("tab-creds").getAttribute("aria-selected"), "true");
  const text = p.document.getElementById("creds").textContent;
  assert(text.includes(fixtures.creds.logins[0].email), "the first login is listed");
  assert(!/Could not/.test(text), "no read failed");
});

test("view=health shows the Health tab: the stale timer as a problem, and the history", async () => {
  const p = await page("?view=health");
  assert.deepStrictEqual(p.rejected, []);
  assert.strictEqual(p.document.getElementById("tab-health").getAttribute("aria-selected"), "true");
  const text = p.document.getElementById("health").textContent;
  assert(text.includes("hatter autosave install"), "the stale timer's fix is shown");
  assert(text.includes("webapp-api"), "the history is listed");
  assert(!/Could not/.test(text), "no read failed");
});

test("history= follows a row's history link to that workspace's rows only", async () => {
  const p = await page("?open=all&history=dev/webapp-api");
  assert.deepStrictEqual(p.rejected, []);
  assert.strictEqual(p.document.getElementById("tab-health").getAttribute("aria-selected"), "true");
  const text = p.document.getElementById("health").textContent;
  assert(text.includes("webapp-api") && !text.includes("journal"), "only webapp-api's rows: " + text.slice(0, 400));
});

test("dialog=settings opens the settings dialog; mac=1 makes the window-button room", async () => {
  let opened = 0;
  const p = await page("?dialog=settings&mac=1", d => {
    d.getElementById("settings-dialog").showModal = () => { opened++; };
  });
  assert.strictEqual(opened, 1, "the stub opened the dialog once");
  assert(p.document.body.classList.contains("mac"));
  let none = 0;
  await page("?mac=0", d => { d.getElementById("settings-dialog").showModal = () => { none++; }; });
  assert.strictEqual(none, 0, "no dialog unless asked");
});

test("plan_action shows an action's command from the docs table, as the app would", async () => {
  const inv = bare().window.__TAURI__.core.invoke;
  assert.strictEqual(await inv("plan_action", { action: "tab.snooze",
    args: { session: "webapp-api", tab: "1", when: "tomorrow 9am", hat: "dev" } }),
    "hatter snooze webapp-api 1 'tomorrow 9am' --hat dev");
  assert.strictEqual(await inv("plan_action", { action: "tab.new", args: { session: "s", hat: "dev" } }),
    "hatter tab s --hat dev", "an optional hole left out");
  await assert.rejects(inv("plan_action", { action: "tab.pin", args: { session: "s", hat: "dev" } }), /needs tab/);
  await assert.rejects(inv("plan_action", { action: "no.such", args: {} }), /no such action/);
});

test("more= opens a thing's actions, and choose= one of them", async () => {
  const p = await page("?open=all&more=auth%20refactor&choose=Snooze%E2%80%A6", d => {
    d.getElementById("action-dialog").showModal = () => {};
  });
  assert.deepStrictEqual(p.rejected, []);
  assert(!p.document.body.textContent.includes("no actions button"), p.document.body.textContent.slice(0, 200));
  assert.strictEqual(p.document.getElementById("action-title").textContent,
    "Actions for auth refactor in webapp-api: Snooze");
  assert(p.document.getElementById("action-body").textContent.includes("hatter snooze webapp-api"),
    "the command shows, from plan_action");
  const none = await page("?open=all&more=nothing%20called%20this");
  assert(none.document.body.textContent.includes("no actions button for nothing called this"));
});

test("goto and set_settings are recorded, not done", async () => {
  const ctx = bare();
  const inv = ctx.window.__TAURI__.core.invoke;
  await inv("goto", { hat: "dev", window: "@1" });
  const s = { refresh_seconds: 5 };
  assert.deepStrictEqual(await inv("set_settings", { settings: s }), s);
  assert.deepStrictEqual([...ctx.window.__SHOT__.recorded].map(r => r[0]), ["goto", "set_settings"]);
});

(async () => {
  let failed = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.message); }
  }
  console.log(tests.length - failed);
  if (failed) process.exit(1);
})();
