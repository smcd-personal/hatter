// Tests for the page's refresh loop in ui/app.js, run with plain node:
//   node gui/tests/refresh.test.js
// app.js runs in a VM with a stub invoke, stub timers and a minimal DOM.
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");

const src = fs.readFileSync(path.join(__dirname, "../ui/app.js"), "utf8");

function load({ hidden = false } = {}) {
  const calls = { invoke: 0 };
  const pending = [];            // unresolved invoke promises
  const timers = new Map();      // id -> fn
  let nextId = 1;
  const listeners = {};
  const node = () => ({
    className: "", textContent: "", style: { setProperty() {} },
    append() {}, replaceChildren() {}, setAttribute() {},
    addEventListener(t, f) { listeners["el:" + t] = f; },
  });
  const document = {
    hidden,
    createElement: node,
    getElementById: () => node(),
    addEventListener(t, f) { listeners[t] = f; },
  };
  const ctx = {
    window: { __TAURI__: { core: { invoke() {
      calls.invoke++;
      return new Promise(res => pending.push(res));
    } } } },
    document,
    Object, Math, Date, Promise, console,
    setTimeout(f) { const id = nextId++; timers.set(id, f); return id; },
    clearTimeout(id) { timers.delete(id); },
  };
  vm.runInNewContext(src, ctx);
  const answer = () => pending.shift()({ ms: 100, doc: { schema: 1, hats: [] } });
  const settle = () => new Promise(r => setImmediate(r));
  return { calls, timers, listeners, document, answer, settle };
}

(async () => {
  // Clicks while a run is in flight give one more run, not a run each,
  // and leave exactly one timer.
  {
    const t = load();
    assert.strictEqual(t.calls.invoke, 1, "loads once");
    t.listeners["el:click"](); t.listeners["el:click"](); t.listeners["el:click"]();
    assert.strictEqual(t.calls.invoke, 1, "clicks during a run wait");
    t.answer(); await t.settle();
    assert.strictEqual(t.calls.invoke, 2, "one more run after the first ends");
    t.answer(); await t.settle();
    assert.strictEqual(t.calls.invoke, 2);
    assert.strictEqual(t.timers.size, 1, "one timer pending");
  }
  // A click with no run in flight starts one at once and keeps one timer.
  {
    const t = load();
    t.answer(); await t.settle();
    assert.strictEqual(t.timers.size, 1);
    t.listeners["el:click"]();
    assert.strictEqual(t.calls.invoke, 2);
    assert.strictEqual(t.timers.size, 0, "the waiting timer is cleared");
    t.answer(); await t.settle();
    assert.strictEqual(t.timers.size, 1);
  }
  // Hidden: no timer after a run, and showing the window refreshes.
  {
    const t = load();
    t.document.hidden = true;
    t.listeners.visibilitychange();
    assert.strictEqual(t.timers.size, 0, "hiding clears the timer");
    t.answer(); await t.settle();
    assert.strictEqual(t.timers.size, 0, "no timer while hidden");
    t.document.hidden = false;
    t.listeners.visibilitychange();
    assert.strictEqual(t.calls.invoke, 2, "showing refreshes");
    t.answer(); await t.settle();
    assert.strictEqual(t.timers.size, 1);
  }
  console.log("refresh tests: ok");
})().catch(e => { console.error(e); process.exit(1); });
