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

function load() {
  const calls = [];
  const pending = [];
  const timers = new Map();
  let nextId = 1;
  const document = makeDocument();
  const ctx = {
    window: { __TAURI__: { core: { invoke(cmd, args) {
      calls.push([cmd, args]);
      return new Promise((res, rej) => pending.push({ cmd, res, rej }));
    } } } },
    document,
    Object, Math, Date, Promise, Set, console,
    setTimeout(f) { const id = nextId++; timers.set(id, f); return id; },
    clearTimeout(id) { timers.delete(id); },
  };
  vm.runInNewContext(src, ctx);
  const states = () => calls.filter(c => c[0] === "state").length;
  const answer = (doc = { schema: 1, hats: [] }) => pending.shift().res({ ms: 100, doc });
  const settle = () => new Promise(r => setImmediate(r));
  const tree = document.getElementById("tree");
  const goButtons = () => tree.querySelectorAll("button.go");
  const click = id => document.getElementById("refresh").listeners.click();
  return { ctx, calls, states, timers, document, answer, settle, tree, goButtons, click, pending };
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

// --- the refresh loop ------------------------------------------------------------
test("clicks during a run give one more run and leave one timer", async () => {
  const t = load();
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
  const t = load();
  t.answer(); await t.settle();
  assert.strictEqual(t.timers.size, 1);
  t.click();
  assert.strictEqual(t.states(), 2);
  assert.strictEqual(t.timers.size, 0);
  t.answer(); await t.settle();
  assert.strictEqual(t.timers.size, 1);
});

test("no timer while hidden, and showing refreshes", async () => {
  const t = load();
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
  const t = load();
  t.answer(fixture); await t.settle();
  const keys = t.goButtons().map(b => b.dataset.key);
  // dev's running tabs: not the snoozed @9, the hibernated journal, or
  // anything on the unreachable build hat.
  assert.deepStrictEqual(keys.sort(), ["dev|@1", "dev|@2", "dev|@3", "dev|@4", "dev|@7"]);
  const b = t.goButtons().find(b => b.dataset.key === "dev|@2");
  assert.match(b.getAttribute("aria-label"), /^Go to auth refactor, needs approval, in webapp-api on dev$/);
});

test("status is in words, not only colour", async () => {
  const t = load();
  t.answer(fixture); await t.settle();
  const text = t.tree.textContent;
  for (const w of ["needs approval", "working", "waiting", "snoozed", "asleep", "shell", "idle", "saved", "unreachable"]) {
    assert.ok(text.includes(w), "missing the word " + w);
  }
  assert.ok(text.includes("Showing the saved layout (connection refused)"), "a stale hat is marked");
  assert.ok(text.includes("2 need you"), "the hat counts what needs you (approval and waiting)");
});

test("filters keep only matching tabs, and none on shows every tab", async () => {
  const t = load();
  t.answer(fixture); await t.settle();
  const boxes = t.document.getElementById("filters").querySelectorAll("input");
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
  assert.match(counts, /Needs you \(2\)/);
  assert.match(counts, /Asleep \(1\)/);
});

test("focus stays on the same tab across a refresh", async () => {
  const t = load();
  t.answer(fixture); await t.settle();
  t.goButtons().find(b => b.dataset.key === "dev|@3").focus();
  t.click();
  t.answer(JSON.parse(JSON.stringify(fixture))); await t.settle();
  const f = t.document.activeElement;
  assert.ok(f && f.dataset.key === "dev|@3", "focus moved to " + (f && f.dataset.key));
  assert.ok(t.goButtons().includes(f), "focus is on the new tree, not a removed node");
});

test("arrow keys move between tabs that can be gone to", async () => {
  const t = load();
  t.answer(fixture); await t.settle();
  const all = t.goButtons();
  all[0].focus();
  const key = k => t.tree.listeners.keydown({ key: k, target: t.document.activeElement, preventDefault() {} });
  key("ArrowDown");
  assert.strictEqual(t.document.activeElement, all[1]);
  key("End");
  assert.strictEqual(t.document.activeElement, all[all.length - 1]);
  key("ArrowDown");
  assert.strictEqual(t.document.activeElement, all[all.length - 1], "stays on the last");
  key("Home");
  assert.strictEqual(t.document.activeElement, all[0]);
});

test("clicking a tab asks for goto with its hat and window", async () => {
  const t = load();
  t.answer(fixture); await t.settle();
  const b = t.goButtons().find(b => b.dataset.key === "dev|@2");
  t.tree.listeners.click({ target: b });
  const last = t.calls[t.calls.length - 1];
  // Compared as JSON: objects made inside the VM have its prototypes.
  assert.strictEqual(JSON.stringify(last), JSON.stringify(["goto", { hat: "dev", window: "@2" }]));
  t.pending.pop().rej("no tabs on dev match"); await t.settle();
  assert.match(t.document.getElementById("status").textContent, /Could not go there: no tabs on dev match/);
});

(async () => {
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); }
    catch (e) { console.error("FAIL " + name + "\n" + (e.stack || e)); process.exitCode = 1; }
  }
})();
