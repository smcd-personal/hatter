// Tests for the list layout (#417): ui/list.js and its part of ui/app.js,
// run with plain node:  node gui/tests/list.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const ui = f => fs.readFileSync(path.join(__dirname, "../ui", f), "utf8");
const fixture = JSON.parse(fs.readFileSync(
  path.join(__dirname, "../src-tauri/tests/fixtures/state.json"), "utf8"));
const G = fixture.generated;

const DEFAULTS = { refresh_seconds: 5, theme: "system", sort: "activity", expand: "auto",
                   filters: [], close_to_tray: true };

// A clock the test moves: Date.now() and new Date() read it.
function clock(start) {
  let now = start;
  class FakeDate extends Date {
    constructor(...a) { super(...(a.length ? a : [now])); }
    static now() { return now; }
  }
  return { Date: FakeDate, set(ms) { now = ms; }, add(ms) { now += ms; } };
}

// A localStorage that lasts across loads when passed in again.
function storage(init = {}) {
  const m = new Map(Object.entries(init));
  return { map: m, getItem: k => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)) };
}

async function load({ settings = {}, store = storage({ "hatter.layout": "list" }) } = {}) {
  const calls = [];
  const pending = [];
  const timers = new Map();
  let nextId = 1;
  const document = makeDocument();
  const time = clock(G * 1000);
  const ctx = {
    window: { __TAURI__: {
      core: { invoke(cmd, args) {
        calls.push([cmd, args]);
        if (cmd === "get_settings") {
          return Promise.resolve({ settings: Object.assign({}, DEFAULTS, settings), problem: null });
        }
        return new Promise((res, rej) => pending.push({ cmd, res, rej }));
      } },
      event: { listen() { return Promise.resolve(() => {}); } },
    },
    localStorage: store,
    HatterCreds: { show() {}, refresh() {} }, HatterHealth: { show() {}, refresh() {} } },
    document,
    Object, Math, Date: time.Date, Promise, Set, Map, console, Number, String,
    setTimeout(f, ms) { const id = nextId++; timers.set(id, { f, ms }); return id; },
    clearTimeout(id) { timers.delete(id); },
  };
  vm.createContext(ctx);
  vm.runInContext(ui("list.js"), ctx);
  vm.runInContext(ui("app.js"), ctx);
  const settle = () => new Promise(r => setImmediate(r));
  await settle();
  const answer = (doc = fixture) => pending.shift().res({ ms: 100, doc: JSON.parse(JSON.stringify(doc)) });
  const tree = document.getElementById("tree");
  const rows = () => [...tree.querySelectorAll("tr")].filter(r => r.classList.contains("row"));
  const titles = () => rows().map(r => r.children[4].children[0].textContent);
  const header = name => [...tree.querySelectorAll("button")].find(b => b.dataset.sort === name);
  const sortBy = name => tree.listeners.click({ target: header(name) });
  const cell = (title, i) => rows().find(r => r.children[4].children[0].textContent === title).children[i];
  const key = (k, target = document.activeElement) => tree.listeners.keydown({ key: k, target, preventDefault() {} });
  const tickers = () => [...timers.values()].filter(t => t.ms === 5000);
  return { ctx, calls, pending, timers, document, answer, settle, tree, rows, titles, sortBy, header, cell,
           key, time, store, L: ctx.window.HatterList };
}

const tests = [];
const test = (name, f) => tests.push([name, f]);
const json = x => JSON.stringify(x);

// --- the expiry number line -------------------------------------------------------
test("expiry: warm counts down, cold counts past zero, unknown is null", async () => {
  const t = await load();
  const c = (o) => Object.assign({ now: 1000, ttl: 3600 }, o);
  assert.strictEqual(t.L.expiry(c({ state: "warm", expires_in: 900, last_request: 1000 - 2700 })), 900);
  assert.strictEqual(t.L.expiry(c({ state: "cold", last_request: 1000 - 3600 - 240 })), -240,
    "4 minutes past expiry");
  assert.strictEqual(t.L.expiry(c({ state: "unknown", why: "stale", last_request: 900 })), null);
  assert.strictEqual(t.L.expiry(c({ state: "cold", last_request: null })), null, "nothing cached");
  assert.strictEqual(t.L.expiry(null), null);
});

test("expiry: a session compacted with no reply since counts from the compaction", async () => {
  const t = await load();
  // The compaction's own request renewed the expiry to 50 minutes ahead,
  // but the cache that mattered went at the compaction, 10 minutes ago.
  const compacted = { state: "cold", now: 1000, ttl: 3600, last_request: 1000 - 600,
                      compacted: { at: 1000 - 600, trigger: "auto" } };
  assert.strictEqual(t.L.expiry(compacted), -600);
  // Without a compaction record the expiry ahead is no claim: it is now.
  assert.strictEqual(t.L.expiry(Object.assign({}, compacted, { compacted: null })), 0);
});

test("expiry words: time left, then time since, and how urgent", async () => {
  const t = await load();
  assert.strictEqual(json(t.L.expiryWords(2880, {})), json(["48m left", "work", null]));
  assert.strictEqual(json(t.L.expiryWords(600, {})), json(["10m left", "warn", null]));
  assert.strictEqual(json(t.L.expiryWords(45, {})), json(["45s left", "attn", null]));
  assert.strictEqual(t.L.expiryWords(-20, {})[0], "expired just now");
  assert.strictEqual(t.L.expiryWords(-7200, {})[0], "expired 2h ago");
  assert.strictEqual(t.L.expiryWords(-5400, {})[0], "expired 1h30m ago");
  assert.strictEqual(json(t.L.expiryWords(null, { why: "stale" })), json(["unknown", "quiet", "stale"]));
});

// --- the table ------------------------------------------------------------------------
test("every tab of every hat is a row, sorted by expiry through zero", async () => {
  const t = await load();
  t.answer(); await t.settle();
  // Most time left first; past zero, the one that went cold most recently;
  // tabs with no cache data last, by latest activity, then hat.
  assert.deepStrictEqual(t.titles(),
    ["flaky tests", "guide", "auth refactor", "(untitled)", "upgrade deps", "journal", "notarize", "server"]);
  assert.strictEqual(t.cell("guide", 8).textContent, "48m leftcompacts in 43m");
  assert.strictEqual(t.cell("auth refactor", 8).textContent, "3m left");
  assert.strictEqual(t.cell("upgrade deps", 8).textContent, "expired 23h ago");
  const th = t.header("expiry").parent;
  assert.strictEqual(th.getAttribute("aria-sort"), "descending");
});

test("clicking a header sorts by it, and again reverses; empty values stay last", async () => {
  const t = await load();
  t.answer(); await t.settle();
  t.sortBy("expiry");
  assert.deepStrictEqual(t.titles().slice(0, 5),
    ["upgrade deps", "(untitled)", "auth refactor", "guide", "flaky tests"]);
  assert.deepStrictEqual(t.titles().slice(5), ["journal", "notarize", "server"], "no expiry: still last");
  t.sortBy("ctx");
  assert.strictEqual(t.titles()[0], "guide", "context sorts largest first");
  t.sortBy("hat");
  assert.strictEqual(t.titles()[0], "notarize", "hat sorts by name, build first");
  t.sortBy("hat");
  assert.strictEqual(t.titles()[t.titles().length - 1], "notarize", "and reversed");
  t.sortBy("status");
  assert.strictEqual(t.titles()[0], "auth refactor", "what needs you first");
  for (const k of t.L.KEYS) t.sortBy(k);   // every column sorts without throwing
});

test("the countdown moves between refreshes, through zero", async () => {
  const t = await load();
  t.answer(); await t.settle();
  assert.strictEqual(t.cell("auth refactor", 8).textContent, "3m left");
  const tick = [...t.timers.values()].find(x => x.ms === 5000);
  assert.ok(tick, "a countdown timer runs in the list");
  t.time.add(240 * 1000);
  tick.f();
  assert.strictEqual(t.cell("auth refactor", 8).textContent, "expired 1m ago");
  assert.strictEqual(t.cell("server", 8).textContent, "–", "no cache: no countdown");
});

test("double-click or Enter goes to the tab; a tab with nothing to go to says so", async () => {
  const t = await load();
  t.answer(); await t.settle();
  const row = t.rows().find(r => r.dataset.key === "dev|@2");
  t.tree.listeners.dblclick({ target: row.children[4].children[0] });
  assert.strictEqual(json(t.calls[t.calls.length - 1]), json(["goto", { hat: "dev", window: "@2" }]));
  t.pending.pop().res(null); await t.settle();
  t.tree.listeners.click({ target: t.rows().find(r => r.dataset.key === "dev|@3") });
  assert.strictEqual(t.document.activeElement.dataset.key, "dev|@3", "a click selects");
  t.key("Enter");
  assert.strictEqual(json(t.calls[t.calls.length - 1]), json(["goto", { hat: "dev", window: "@3" }]));
  t.pending.pop().res(null); await t.settle();
  const before = t.calls.length;
  const saved = t.rows().find(r => r.children[4].children[0].textContent === "notarize");
  t.tree.listeners.dblclick({ target: saved });
  assert.strictEqual(t.calls.length, before, "no goto for a saved tab");
  assert.match(t.document.getElementById("status").textContent, /no running tab to go to for notarize/);
});

test("arrow keys move one row, and one row takes Tab", async () => {
  const t = await load();
  t.answer(); await t.settle();
  assert.deepStrictEqual(t.rows().map(r => r.tabIndex).filter(i => i === 0).length, 1);
  t.rows()[0].focus();
  t.key("ArrowDown");
  assert.strictEqual(t.document.activeElement, t.rows()[1]);
  t.key("End");
  assert.strictEqual(t.document.activeElement, t.rows()[t.rows().length - 1]);
  assert.strictEqual(t.rows().filter(r => r.tabIndex === 0).length, 1);
});

test("the hat picker keeps one hat, and the filter counts follow it", async () => {
  const t = await load();
  t.answer(); await t.settle();
  const pick = t.document.getElementById("hat-pick");
  assert.deepStrictEqual([...pick.querySelectorAll("option")].map(o => o.value), ["", "build", "dev"]);
  pick.value = "build"; pick.listeners.change();
  assert.deepStrictEqual(t.titles(), ["notarize"]);
  assert.match(t.document.getElementById("filters").textContent, /Needs you0/);
  assert.strictEqual(t.store.map.get("hatter.hat"), "build");
  pick.value = ""; pick.listeners.change();
  assert.strictEqual(t.rows().length, 8);
  assert.match(t.document.getElementById("filters").textContent, /Needs you2/);
});

test("the hat picker narrows the tree too", async () => {
  const t = await load({ settings: { expand: "all" }, store: storage({ "hatter.hat": "dev" }) });
  t.answer(); await t.settle();
  const hats = [...t.tree.querySelectorAll("button")].filter(b => b.classList.contains("hat-toggle"));
  assert.deepStrictEqual(hats.map(b => b.dataset.hat), ["dev"]);
});

test("the Show only filters apply to the list", async () => {
  const t = await load({ settings: { filters: ["needs"] } });
  t.answer(); await t.settle();
  assert.deepStrictEqual(t.titles().sort(), ["auth refactor", "guide"]);
});

test("layout, sort and hat are remembered across a restart", async () => {
  const store = storage();
  let t = await load({ store });
  t.answer(); await t.settle();
  assert.strictEqual(t.rows().length, 0, "the tree at first");
  t.document.getElementById("layout-list").listeners.click();
  assert.strictEqual(t.rows().length, 8);
  t.sortBy("ctx");
  t = await load({ store });
  t.answer(); await t.settle();
  assert.strictEqual(t.titles()[0], "guide", "sorted by context again");
  assert.strictEqual(t.header("ctx").parent.getAttribute("aria-sort"), "descending");
  t.document.getElementById("layout-tree").listeners.click();
  assert.strictEqual(t.rows().length, 0);
  assert.strictEqual(t.timers.size, 1, "no countdown timer in the tree, only the refresh");
});

test("a remembered value the page does not know falls back", async () => {
  const t = await load({ store: storage({ "hatter.layout": "list", "hatter.sort": "bogus", "hatter.dir": "up" }) });
  t.answer(); await t.settle();
  assert.strictEqual(t.header("expiry").parent.getAttribute("aria-sort"), "descending");
});

test("with the pointer over the list, a refresh keeps the rows in place", async () => {
  const t = await load();
  t.answer(); await t.settle();
  const before = t.titles();
  t.tree.listeners.mouseenter();
  const doc = JSON.parse(JSON.stringify(fixture));
  // flaky tests now has the least time left of the warm ones.
  const dev = doc.hats.find(h => h.name === "dev");
  const flaky = dev.groups.concat([{ workspaces: dev.ungrouped }]).flatMap(g => g.workspaces)
    .flatMap(w => w.tabs).find(x => x.window_id === "@3");
  flaky.agent.cache.expires_in = 60;
  t.document.getElementById("refresh").listeners.click();
  t.answer(doc); await t.settle();
  assert.deepStrictEqual(t.titles(), before, "kept while the pointer is in");
  t.tree.listeners.mouseleave();
  assert.notDeepStrictEqual(t.titles(), before, "sorted again on leaving");
});

// --- review fixes ----------------------------------------------------------------------
test("a sort heading keeps focus when it sorts and across a refresh", async () => {
  const t = await load();
  t.answer(); await t.settle();
  t.header("ctx").focus();
  t.sortBy("ctx");
  assert.strictEqual(t.document.activeElement, t.header("ctx"), "focus on the new heading");
  t.document.getElementById("refresh").listeners.click();
  t.answer(); await t.settle();
  assert.strictEqual(t.document.activeElement, t.header("ctx"), "and after a refresh");
});

test("two saved tabs with one title are two rows with their own keys", async () => {
  const t = await load();
  const doc = JSON.parse(JSON.stringify(fixture));
  const ws = doc.hats.find(h => h.name === "build").groups[0].workspaces[0];
  ws.tabs.push(JSON.parse(JSON.stringify(ws.tabs[0])));
  t.answer(doc); await t.settle();
  const keys = t.rows().filter(r => r.dataset.title === "notarize").map(r => r.dataset.key);
  assert.strictEqual(keys.length, 2);
  assert.notStrictEqual(keys[0], keys[1]);
});

test("a tab with a comma in its title is named whole when it can't be gone to", async () => {
  const t = await load();
  const doc = JSON.parse(JSON.stringify(fixture));
  doc.hats.find(h => h.name === "build").groups[0].workspaces[0].tabs[0].title = "sign, then notarize";
  t.answer(doc); await t.settle();
  t.tree.listeners.dblclick({ target: t.rows().find(r => r.dataset.title === "sign, then notarize") });
  assert.match(t.document.getElementById("status").textContent, /for sign, then notarize\./);
});

test("the countdown counts from the start of the read, not its end", async () => {
  const t = await load();
  t.pending.shift().res({ ms: 30000, doc: JSON.parse(JSON.stringify(fixture)) }); await t.settle();
  assert.strictEqual(t.cell("auth refactor", 8).textContent, "2m left", "180s less the 30s read");
});

test("showing the window again moves the countdown before the read ends", async () => {
  const t = await load();
  t.answer(); await t.settle();
  t.document.hidden = true; t.document.listeners.visibilitychange();
  t.time.add(240 * 1000);
  t.document.hidden = false; t.document.listeners.visibilitychange();
  assert.strictEqual(t.cell("auth refactor", 8).textContent, "expired 1m ago");
});

(async () => {
  let failed = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n" + e.stack); }
  }
  console.log(failed ? failed + " failed" : "all passed");
  process.exitCode = failed ? 1 : 0;
})();
