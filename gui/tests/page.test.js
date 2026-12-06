// Tests for ui/app.js, run with plain node:  node gui/tests/page.test.js
// app.js runs in a VM with a stub invoke, stub timers and a small fake DOM.
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/app.js"), "utf8");
const fixture = JSON.parse(fs.readFileSync(
  path.join(__dirname, "../src-tauri/tests/fixtures/state.json"), "utf8"));

const DEFAULTS = { refresh_seconds: 5, theme: "system", sort: "activity", expand: "auto",
                   filters: [], close_to_tray: true };

// Load app.js with stub Tauri calls. get_settings answers at once with
// `settings` (over the defaults; most tests open every hat); state and goto
// wait for the test to answer them.
async function load(settings = { expand: "all" }, win = {}) {
  const calls = [];
  const pending = [];
  const timers = new Map();
  const events = {};
  let nextId = 1;
  const document = makeDocument();
  const ctx = {
    window: { __TAURI__: {
      core: { invoke(cmd, args) {
        calls.push([cmd, args]);
        if (cmd === "get_settings") {
          return Promise.resolve({ settings: Object.assign({}, DEFAULTS, settings), problem: null });
        }
        return new Promise((res, rej) => pending.push({ cmd, res, rej }));
      } },
      event: { listen(name, f) { events[name] = f; return Promise.resolve(() => {}); } },
    },
    HatterCreds: { show() { calls.push(["creds.show"]); }, refresh() { calls.push(["creds.refresh"]); } },
    HatterHealth: { show(scope) { calls.push(["health.show", scope]); }, refresh() { calls.push(["health.refresh"]); } } },
    document,
    Object, Math, Date, Promise, Set, Map, console, Number, String,
    setTimeout(f, ms) { const id = nextId++; timers.set(id, { f, ms }); return id; },
    clearTimeout(id) { timers.delete(id); },
  };
  Object.assign(ctx.window, win);
  vm.runInNewContext(src, ctx);
  const settle = () => new Promise(r => setImmediate(r));
  await settle();
  const states = () => calls.filter(c => c[0] === "state").length;
  const answer = (doc = { schema: 1, hats: [] }) => pending.shift().res({ ms: 100, doc });
  const tree = document.getElementById("tree");
  const goButtons = () => [...tree.querySelectorAll("button.go")];
  const navs = () => [...tree.querySelectorAll("button.nav")];
  const toggles = () => [...tree.querySelectorAll("button.hat-toggle")];
  const click = () => document.getElementById("refresh").listeners.click();
  const fire = (name, payload) => events[name]({ payload });
  const key = k => tree.listeners.keydown({ key: k, target: document.activeElement, preventDefault() {} });
  return { ctx, calls, states, timers, document, answer, settle, tree, goButtons, navs, toggles,
           click, pending, fire, key };
}

const copy = x => JSON.parse(JSON.stringify(x));
const hatOrder = t => t.toggles().map(b => b.dataset.hat);

const tests = [];
const test = (name, f) => tests.push([name, f]);

// --- the refresh loop ------------------------------------------------------------
test("clicks during a run give one more run and leave one timer", async () => {
  const t = await load();
  assert.strictEqual(t.states(), 1);
  t.click(); t.click(); t.click();
  assert.strictEqual(t.states(), 1, "clicks during a run wait");
  t.answer(); await t.settle();
  assert.strictEqual(t.states(), 2, "one more run after the first ends");
  t.answer(); await t.settle();
  assert.strictEqual(t.states(), 2);
  assert.strictEqual(t.timers.size, 1);
});

test("a click with no run in flight starts one and keeps one timer", async () => {
  const t = await load();
  t.answer(); await t.settle();
  assert.strictEqual(t.timers.size, 1);
  t.click();
  assert.strictEqual(t.states(), 2);
  assert.strictEqual(t.timers.size, 0);
  t.answer(); await t.settle();
  assert.strictEqual(t.timers.size, 1);
});

test("no timer while hidden, and showing refreshes", async () => {
  const t = await load();
  t.document.hidden = true;
  t.document.listeners.visibilitychange();
  assert.strictEqual(t.timers.size, 0);
  t.answer(); await t.settle();
  assert.strictEqual(t.timers.size, 0);
  t.document.hidden = false;
  t.document.listeners.visibilitychange();
  assert.strictEqual(t.states(), 2);
});

// --- the tree --------------------------------------------------------------------
test("only running tabs on a live hat can be gone to", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const keys = t.goButtons().map(b => b.dataset.key);
  // dev's running tabs: not the snoozed @9, the hibernated journal, or
  // anything on the unreachable build hat.
  assert.deepStrictEqual(keys.sort(), ["dev|@1", "dev|@2", "dev|@3", "dev|@4", "dev|@7"]);
  const b = t.goButtons().find(b => b.dataset.key === "dev|@2");
  assert.match(b.getAttribute("aria-label"), /^Go to auth refactor, needs approval, in webapp-api on dev$/);
});

test("status is in words, not only colour", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const text = t.tree.textContent;
  for (const w of ["needs approval", "working", "waiting", "snoozed", "asleep", "shell", "idle", "saved", "unreachable"]) {
    assert.ok(text.includes(w), "missing the word " + w);
  }
  assert.ok(text.includes("Showing the saved layout (connection refused)"), "a stale hat is marked");
  assert.ok(text.includes("2 need you"), "the hat counts what needs you (approval and waiting)");
});

test("filters keep only matching tabs, and none on shows every tab", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const boxes = [...t.document.getElementById("filters").querySelectorAll("input")];
  const needs = boxes.find(b => b.value === "needs");
  const asleep = boxes.find(b => b.value === "asleep");
  const before = t.tree.textContent;
  needs.checked = true; needs.listeners.change();
  let text = t.tree.textContent;
  assert.ok(text.includes("auth refactor") && text.includes("guide"), "approval and waiting stay");
  assert.ok(!text.includes("flaky tests") && !text.includes("journal") && !text.includes("notarize"),
    "working, asleep and saved tabs go");
  assert.ok(text.includes("No tabs match the filters."), "the build hat says nothing matches");
  asleep.checked = true; asleep.listeners.change();
  assert.ok(t.tree.textContent.includes("journal"), "a second filter adds its tabs");
  needs.checked = false; needs.listeners.change();
  asleep.checked = false; asleep.listeners.change();
  assert.strictEqual(t.tree.textContent, before, "no filter on: the whole tree again");
  const counts = t.document.getElementById("filters").textContent;
  assert.match(counts, /Needs you2/);
  assert.match(counts, /Asleep1/);
});

test("focus stays on the same tab across a refresh", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  t.goButtons().find(b => b.dataset.key === "dev|@3").focus();
  t.click();
  t.answer(JSON.parse(JSON.stringify(fixture))); await t.settle();
  const f = t.document.activeElement;
  assert.ok(f && f.dataset.key === "dev|@3", "focus moved to " + (f && f.dataset.key));
  assert.ok(t.goButtons().includes(f), "focus is on the new tree, not a removed node");
});

test("arrow keys move between hats and the tabs that can be gone to", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const all = t.navs();
  const tabs = t.goButtons();
  tabs[0].focus();
  const i = all.indexOf(tabs[0]);
  t.key("ArrowDown");
  assert.strictEqual(t.document.activeElement, all[i + 1]);
  t.key("ArrowDown");
  t.key("ArrowUp");
  assert.strictEqual(t.document.activeElement, all[i + 1], "Up moves up one");
  t.key("Home");
  assert.strictEqual(t.document.activeElement, all[0], "Home is the first hat");
  t.key("ArrowUp");
  assert.strictEqual(t.document.activeElement, all[0], "stays on the first");
  t.key("End");
  assert.strictEqual(t.document.activeElement, all[all.length - 1]);
  t.key("ArrowDown");
  assert.strictEqual(t.document.activeElement, all[all.length - 1], "stays on the last");
  tabs[2].focus();
  t.key("ArrowLeft");
  assert.strictEqual(t.document.activeElement.dataset.key, "hat|dev", "Left on a tab goes to its hat");
});

test("clicking a tab asks for goto with its hat and window", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const b = t.goButtons().find(b => b.dataset.key === "dev|@2");
  t.tree.listeners.click({ target: b });
  const last = t.calls[t.calls.length - 1];
  // Compared as JSON: objects made inside the VM have its prototypes.
  assert.strictEqual(JSON.stringify(last), JSON.stringify(["goto", { hat: "dev", window: "@2" }]));
  t.pending.pop().rej("no tabs on dev match"); await t.settle();
  assert.match(t.document.getElementById("status").textContent, /Could not go there: no tabs on dev match/);
});

test("a tab that cannot be gone to is labelled on its list item", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const li = [...t.tree.querySelectorAll("li")].find(l => l.getAttribute("aria-label")
    && l.getAttribute("aria-label").startsWith("upgrade deps"));
  assert.ok(li, "no labelled list item for the snoozed tab");
  assert.strictEqual(li.getAttribute("aria-label"), "upgrade deps, snoozed, in webapp-api on dev");
});

test("focus moves to a neighbour when its tab goes, and never to nothing", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  t.goButtons().find(b => b.dataset.key === "dev|@3").focus();
  const gone = JSON.parse(JSON.stringify(fixture));
  const ws = gone.hats[1].groups[1].workspaces[0];
  ws.tabs = ws.tabs.filter(x => x.window_id !== "@3");
  t.click(); t.answer(gone); await t.settle();
  const f = t.document.activeElement;
  assert.ok(t.goButtons().includes(f), "focus is not on a tab of the new tree");
  assert.strictEqual(f.dataset.key, "dev|@4", "the tab now in its place");
  // dev's tabs all go: focus stays on a hat rather than nowhere.
  const stale = copy(fixture);
  stale.hats[1].live = false;
  t.click(); t.answer(stale); await t.settle();
  assert.ok(t.toggles().includes(t.document.activeElement), "focus is on a hat");
  // No hats at all: the tree itself.
  t.click(); t.answer({ schema: 1, hats: [] }); await t.settle();
  assert.strictEqual(t.document.activeElement, t.tree);
});

test("an error reading hatter clears once a read works, and a jump message stays", async () => {
  const t = await load();
  t.pending.shift().rej("exited with 1"); await t.settle();
  const status = t.document.getElementById("status");
  assert.match(status.textContent, /Could not read hatter/);
  t.click(); t.answer(fixture); await t.settle();
  assert.strictEqual(status.textContent, "", "the old error stayed after a good read");
  const b = t.goButtons().find(b => b.dataset.key === "dev|@1");
  t.tree.listeners.click({ target: b });
  t.pending.pop().res(null); await t.settle();
  assert.strictEqual(status.textContent, "Went to server on dev.", "a pinned tab is named without its pin");
  t.click(); t.answer(fixture); await t.settle();
  assert.strictEqual(status.textContent, "Went to server on dev.", "a good read cleared a jump message");
});


// --- order, and open and closed hats ----------------------------------------------
function threeHats() {
  const doc = copy(fixture);
  const ops = copy(doc.hats[1]);
  ops.name = "ops";
  // ops's newest tab is a minute old: newer than all of dev's but @3.
  ops.groups.forEach(g => g.workspaces.forEach(w => w.tabs.forEach(x => {
    x.active = x.active === null ? null : doc.generated - 60;
  })));
  doc.hats.push(ops);
  return doc;
}

test("hats are ordered by their newest activity, and a hat with none goes last", async () => {
  const t = await load();
  const doc = threeHats();
  t.answer(doc); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["dev", "ops", "build"], "dev has a tab active now");
  doc.hats[1].groups.forEach(g => g.workspaces.forEach(w => w.tabs.forEach(x => {
    if (x.active !== null) x.active = doc.generated - 3600;
  })));
  t.click(); t.answer(doc); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["ops", "dev", "build"], "ops is newer now");
});

test("hats with the same activity are ordered by name", async () => {
  const t = await load();
  const doc = threeHats();
  doc.hats.forEach(h => allTabsOf(h).forEach(x => { x.active = 5; }));
  t.answer(doc); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["build", "dev", "ops"]);
});

test("the name order setting keeps the document's order", async () => {
  const t = await load({ expand: "all", sort: "name" });
  t.answer(threeHats()); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["build", "dev", "ops"]);
  t.fire("settings", Object.assign({}, DEFAULTS, { sort: "activity" }));
  assert.deepStrictEqual(hatOrder(t), ["dev", "ops", "build"], "a settings change redraws at once");
});

test("while the pointer is over the tree a refresh keeps the hats where they are", async () => {
  const t = await load();
  const doc = threeHats();
  t.answer(doc); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["dev", "ops", "build"]);
  t.tree.listeners.mouseenter();
  const newer = copy(doc);
  allTabsOf(newer.hats[2]).forEach(x => { if (x.active !== null) x.active = newer.generated + 10; });
  t.click(); t.answer(newer); await t.settle();
  assert.deepStrictEqual(hatOrder(t), ["dev", "ops", "build"], "held while the pointer is in");
  t.tree.listeners.mouseleave();
  assert.deepStrictEqual(hatOrder(t), ["ops", "dev", "build"], "in order once it leaves");
});

function allTabsOf(h) {
  return h.groups.flatMap(g => g.workspaces).concat(h.ungrouped).flatMap(w => w.tabs);
}

test("one hat starts open; with more, each starts closed", async () => {
  const t = await load({});
  const one = copy(fixture);
  one.hats = [one.hats[1]];
  t.answer(one); await t.settle();
  assert.strictEqual(t.toggles()[0].getAttribute("aria-expanded"), "true");
  assert.ok(t.goButtons().length > 0, "the open hat shows its tabs");
  t.click(); t.answer(fixture); await t.settle();
  assert.deepStrictEqual(t.toggles().map(b => b.getAttribute("aria-expanded")), ["false", "false"]);
  assert.strictEqual(t.goButtons().length, 0, "closed hats show no tabs");
});

test("a closed hat still says what needs you, how many tabs, and when it was active", async () => {
  const t = await load({});
  t.answer(fixture); await t.settle();
  const dev = t.toggles().find(b => b.dataset.hat === "dev");
  const text = dev.textContent;
  assert.ok(text.includes("2 need you"), text);
  assert.ok(text.includes("1 working"), text);
  assert.ok(text.includes("7 tabs"), text);
  assert.ok(text.includes("active just now"), text);
  const build = t.toggles().find(b => b.dataset.hat === "build");
  assert.ok(build.textContent.includes("unreachable") && build.textContent.includes("no activity"));
});

test("what you open or close stays that way across refreshes", async () => {
  const t = await load({});
  t.answer(fixture); await t.settle();
  const dev = () => t.toggles().find(b => b.dataset.hat === "dev");
  t.tree.listeners.click({ target: dev() });
  assert.strictEqual(dev().getAttribute("aria-expanded"), "true");
  t.click(); t.answer(copy(fixture)); await t.settle();
  assert.strictEqual(dev().getAttribute("aria-expanded"), "true", "still open after a refresh");
  t.tree.listeners.click({ target: dev() });
  t.click(); t.answer(copy(fixture)); await t.settle();
  assert.strictEqual(dev().getAttribute("aria-expanded"), "false", "still closed after a refresh");
});

test("Right opens a hat and Left closes it, keeping focus on it", async () => {
  const t = await load({});
  t.answer(fixture); await t.settle();
  t.toggles().find(b => b.dataset.hat === "dev").focus();
  t.key("ArrowRight");
  let f = t.document.activeElement;
  assert.strictEqual(f.dataset.key, "hat|dev");
  assert.strictEqual(f.getAttribute("aria-expanded"), "true");
  t.key("ArrowLeft");
  f = t.document.activeElement;
  assert.strictEqual(f.getAttribute("aria-expanded"), "false");
});

test("the all-closed setting closes even a single hat", async () => {
  const t = await load({ expand: "none" });
  const one = copy(fixture);
  one.hats = [one.hats[1]];
  t.answer(one); await t.settle();
  assert.strictEqual(t.toggles()[0].getAttribute("aria-expanded"), "false");
});

// --- settings ------------------------------------------------------------------
test("filters named in the settings are on at start", async () => {
  const t = await load({ expand: "all", filters: ["asleep"] });
  t.answer(fixture); await t.settle();
  const boxes = [...t.document.getElementById("filters").querySelectorAll("input")];
  assert.ok(boxes.find(b => b.value === "asleep").checked);
  assert.ok(!boxes.find(b => b.value === "needs").checked);
  const text = t.tree.textContent;
  assert.ok(text.includes("journal") && !text.includes("auth refactor"), "only asleep tabs show");
});

test("the refresh setting sets the wait, and a slow hatter still waits longer", async () => {
  const t = await load({ expand: "all", refresh_seconds: 30 });
  t.answer(fixture); await t.settle();
  assert.deepStrictEqual([...t.timers.values()].map(x => x.ms), [30000]);
  t.fire("settings", Object.assign({}, DEFAULTS, { refresh_seconds: 10 }));
  assert.deepStrictEqual([...t.timers.values()].map(x => x.ms), [10000], "a change reschedules");
  t.click();
  t.pending.shift().res({ ms: 4000, doc: fixture }); await t.settle();
  assert.deepStrictEqual([...t.timers.values()].map(x => x.ms), [20000], "five times hatter's 4s");
});

test("the menu's Refresh runs hatter", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  t.fire("refresh", null);
  assert.strictEqual(t.states(), 2);
});

// --- the Health view -------------------------------------------------------------
test("a row's history button opens Health for that hat, workspace or tab, and stops the tree reads", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const hist = [...t.document.getElementById("tree").querySelectorAll("button.hist")];
  const by = label => hist.find(b => b.getAttribute("aria-label") === label);
  for (const [label, scope] of [
    ["History of hat dev", { hat: "dev" }],
    ["History of workspace webapp-api", { hat: "dev", workspace: "webapp-api" }],
    ["History of server in webapp-api", { hat: "dev", workspace: "webapp-api", tab: "server" }],
  ]) {
    const b = by(label);
    assert(b, "no button " + label + " in " + hist.map(x => x.getAttribute("aria-label")).join(", "));
    t.document.getElementById("tree").listeners.click({ target: { closest: sel => (sel === "button.hist" ? b : null) } });
    assert.deepStrictEqual(JSON.parse(JSON.stringify(t.calls.filter(c => c[0] === "health.show").pop()[1])), scope);
  }
  assert.strictEqual(t.document.getElementById("tab-health").getAttribute("aria-selected"), "true");
  assert.strictEqual(t.document.getElementById("health").hidden, false);
  assert.strictEqual(t.timers.size, 0, "no tree reads while Health shows");
  t.click();
  assert.ok(t.calls.some(c => c[0] === "health.refresh"), "Refresh reads Health");
});

test("a hat that does not answer still has its history button", async () => {
  const t = await load();
  const down = JSON.parse(JSON.stringify(fixture));
  down.hats.forEach(h => { h.reachable = false; h.live = false; });
  t.answer(down); await t.settle();
  const labels = [...t.document.getElementById("tree").querySelectorAll("button.hist")].map(b => b.getAttribute("aria-label"));
  assert(labels.includes("History of hat dev"), labels.join(", "));
});

// --- the Credentials view ------------------------------------------------------
test("the Credentials tab shows its view, stops reading the tree, and Refresh reads it", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  assert.strictEqual(t.timers.size, 1);
  const tab = t.document.getElementById("tab-creds");
  tab.listeners.click();
  assert.strictEqual(tab.getAttribute("aria-selected"), "true");
  assert.strictEqual(t.document.getElementById("tab-hats").getAttribute("aria-selected"), "false");
  assert.strictEqual(t.document.getElementById("creds").hidden, false);
  assert.strictEqual(t.document.getElementById("view-hats").hidden, true);
  assert.strictEqual(t.timers.size, 0, "no tree reads while the credentials show");
  assert.ok(t.calls.some(c => c[0] === "creds.show"));
  t.click();
  t.fire("refresh", null);
  assert.strictEqual(t.calls.filter(c => c[0] === "creds.refresh").length, 2, "the button and the menu");
  assert.strictEqual(t.states(), 1, "neither read the tree");
  t.document.getElementById("tab-hats").listeners.click();
  assert.strictEqual(t.states(), 2, "back on Hats, the tree is read at once");
});

test("Left and Right move between the two tabs", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  const hats = t.document.getElementById("tab-hats");
  hats.listeners.keydown({ key: "ArrowRight", preventDefault() {} });
  assert.strictEqual(t.document.activeElement, t.document.getElementById("tab-creds"));
  assert.strictEqual(hats.tabIndex, -1);
});

// --- actions (#215) -------------------------------------------------------------
test("each live hat, group, workspace and running tab gets an actions button; a stale hat only its own", async () => {
  const opened = [];
  const A = {
    forHat: h => [{ k: "hat", n: h.name }],
    forGroup: (h, g) => [{ k: "group", n: g.name }],
    forWorkspace: (h, w) => [{ k: "ws", n: w.name }],
    forTab: (h, w, t) => [{ k: "tab", n: t.title }],
    open: (heading, choices, done, from) => opened.push({ heading, choices, done, from }),
  };
  const t = await load({ expand: "all" }, { HatterActions: A });
  t.answer(fixture); await t.settle();
  const mores = t.tree.all().filter(e => e.tagName === "BUTTON" && e.classList.contains("more"));
  const labels = mores.map(b => b.getAttribute("aria-label"));
  // build is unreachable: its own button, nothing inside it.
  assert(labels.includes("Actions for hat build"));
  assert(labels.includes("Actions for hat dev"));
  const build = fixture.hats.find(h => h.name === "build");
  const buildNames = [].concat(...build.groups.map(g => g.workspaces.map(w => w.name)), build.ungrouped.map(w => w.name));
  assert(!labels.some(l => buildNames.some(n => l.endsWith(" " + n))), "nothing inside the stale hat");
  const dev = fixture.hats.find(h => h.name === "dev");
  // An empty group isn't drawn, so it has no button.
  dev.groups.filter(g => g.workspaces.length).forEach(g => assert(labels.includes("Actions for group " + g.name), g.name));
  assert(!labels.includes("Actions for group Not in a group"), "the ungrouped list is no group");
  const ws = dev.groups.find(g => g.workspaces.length).workspaces[0];
  assert(labels.includes("Actions for workspace " + ws.name));
  const tab = ws.tabs.find(x => x.title);
  const b = mores.find(m => m.getAttribute("aria-label") === "Actions for " + tab.title + " in " + ws.name);
  assert(b, "the tab has one");
  t.tree.listeners.click({ target: b });
  assert.strictEqual(opened.length, 1);
  assert.strictEqual(opened[0].heading, "Actions for " + tab.title + " in " + ws.name);
  assert.strictEqual(opened[0].choices[0].n, tab.title);
  assert.strictEqual(opened[0].from, b, "focus goes back to the button");
  assert.strictEqual(t.states(), 1);
  opened[0].done();
  assert.strictEqual(t.states(), 2, "a finished action refreshes the tree");
});

test("without actions.js the tree has no actions buttons", async () => {
  const t = await load();
  t.answer(fixture); await t.settle();
  assert(!t.tree.all().some(e => e.tagName === "BUTTON" && e.classList.contains("more")));
});

(async () => {
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); }
    catch (e) { console.error("FAIL " + name + "\n" + (e.stack || e)); process.exitCode = 1; }
  }
})();
