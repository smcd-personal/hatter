// Tests for the queue popover (ui/queue.js) and the warmth it and the tree
// show (ui/warmth.js) (#388). Run with plain node:  node gui/tests/queue.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const read = p => fs.readFileSync(path.join(__dirname, p), "utf8");
const next = JSON.parse(read("../src-tauri/tests/fixtures/next.json"));
const state = JSON.parse(read("../src-tauri/tests/fixtures/state.json"));
const copy = x => JSON.parse(JSON.stringify(x));
const settle = async () => { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); };

// The page's scripts with a clock the test moves. `answers` maps a command to
// what it returns; run_action's is a function of its arguments.
async function load(scripts, answers) {
  const document = makeDocument();
  document.body = document.createElement("body");
  document.getElementById("q-confirm").hidden = true;
  const calls = [], events = {}, ticks = [];
  const clock = { now: next.now * 1000 };
  class TestDate extends Date { static now() { return clock.now; } }
  const window = { __TAURI__: {
    core: { invoke(cmd, args) {
      calls.push([cmd, args]);
      const a = answers[cmd];
      try { return Promise.resolve(typeof a === "function" ? a(args) : a); } catch (e) { return Promise.reject(e.message); }
    } },
    event: { listen(n, f) { events[n] = f; return Promise.resolve(() => {}); } },
  } };
  const ctx = { window, document, Date: TestDate, Object, Math, Promise, Set, Map, console, Number, String, JSON,
    setInterval(f) { ticks.push(f); return 1; }, setTimeout() { return 0; }, clearTimeout() {} };
  vm.createContext(ctx);
  scripts.forEach(f => vm.runInContext(read("../ui/" + f), ctx));
  await settle();
  const id = x => document.getElementById(x);
  const buttons = where => [...id(where).querySelectorAll("button")];
  const press = async (where, text) => {
    const b = buttons(where).find(x => x.textContent === text);
    assert(b, "a button that reads " + text);
    b.click(); await settle();
  };
  const actions = () => calls.filter(c => c[0] === "run_action").map(c => c[1]);
  return { window, document, id, buttons, press, calls, actions, events, ticks, clock };
}
const popover = (doc = next, run = () => ({ code: 0, stdout: "", stderr: "" })) =>
  load(["warmth.js", "queue.js"], { queue: copy(doc), run_action: run, goto: null, queue_close: null, open_main: null });
const COST = { code: 0, stdout: "Keep warm: guide, 43m left.\n  Cost: one warm read of 231k.\nTo send it, run again within 2 minutes: x --yes\n", stderr: "" };

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("each session shows place, time left, size, loss and why", async () => {
  const t = await popover();
  const text = t.id("q-body").textContent;
  for (const w of ["calm", "guide", "dev / Web app / webapp-docs", "43m left", "231k context", "compacts if idle",
                   "context lost", "Why here: earliest deadline", "re-caches 168k", "On a 5 minute cache"]) {
    assert(text.includes(w), "missing: " + w);
  }
});

test("the countdown moves without redrawing, and past the deadline claims nothing", async () => {
  const t = await popover();
  const first = t.id("q-body").querySelectorAll("span.q-left").item(0);
  t.clock.now += 61000; t.ticks.forEach(f => f());
  assert.strictEqual(first.textContent, "41m left");
  t.clock.now += 2600000; t.ticks.forEach(f => f());
  assert.strictEqual(first.textContent, "checking…");
});

test("at now the step is the word GO, not only a colour", async () => {
  const d = copy(next); d.queue[0].step = "now";
  const t = await popover(d);
  assert.strictEqual(t.id("q-body").querySelectorAll("span.q-step").item(0).textContent, "GO");
});

test("a stale queue and an empty one say so, and Next is off", async () => {
  const stale = await popover(Object.assign(copy(next), { stale: true, queue: [], short: [], counts: null }));
  assert(/nothing is claimed/.test(stale.id("q-body").textContent));
  assert.strictEqual(stale.id("q-next").disabled, true);
  const empty = await popover(Object.assign(copy(next), { queue: [], short: [] }));
  assert(/Nothing due.*1 working/.test(empty.id("q-body").textContent));
  assert.strictEqual((await popover()).id("q-next").disabled, false);
});

test("every button has a name that says which session", async () => {
  const t = await popover();
  for (const b of t.buttons("q-body")) assert(/guide|release notes|auth refactor/.test(b.getAttribute("aria-label")), b.textContent);
});

test("Next runs its action, and the popover closes only when it moved", async () => {
  const went = await popover(next, () => ({ code: 0, stdout: "Next: dev / guide\n", stderr: "" }));
  went.id("q-next").click(); await settle();
  assert.deepStrictEqual(copy(went.actions()), [{ action: "queue.next", args: {} }]);
  assert(went.calls.some(c => c[0] === "queue_close"));
  const stayed = await popover(next, () => ({ code: 0, stdout: "Nothing to attend to.\n", stderr: "" }));
  stayed.id("q-next").click(); await settle();
  assert(!stayed.calls.some(c => c[0] === "queue_close"));
  assert.strictEqual(stayed.id("q-status").textContent, "Nothing to attend to.");
});

test("Let go names the session by id", async () => {
  const t = await popover();
  await t.press("q-body", "Let go");
  assert.deepStrictEqual(copy(t.actions()), [{ action: "queue.let-go", args: { sid: next.queue[0].session_id } }]);
});

test("Keep warm shows the cost and sends nothing until Send it", async () => {
  const t = await popover(next, () => COST);
  await t.press("q-body", "Keep warm…");
  const sid = next.queue[0].session_id;
  assert.deepStrictEqual(copy(t.actions()), [{ action: "queue.keep-warm", args: { sid } }]);
  assert.strictEqual(t.id("q-confirm").hidden, false);
  assert(t.id("q-confirm").textContent.includes("Cost: one warm read of 231k."));
  assert(!t.id("q-confirm").textContent.includes("--yes"));
  assert.strictEqual(t.document.activeElement.textContent, "Cancel", "Enter on arrival sends nothing");
  await t.press("q-confirm", "Send it");
  assert.deepStrictEqual(copy(t.actions()[1]), { action: "queue.keep-warm-send", args: { sid, confirm: sid } });
  assert.strictEqual(t.id("q-confirm").hidden, true);
});

test("Cancel, Escape and a refusal from hatter each send nothing", async () => {
  const t = await popover(next, () => COST);
  await t.press("q-body", "Keep warm…"); await t.press("q-confirm", "Cancel");
  assert.strictEqual(t.id("q-confirm").hidden, true);
  await t.press("q-body", "Keep warm…");
  t.document.listeners.keydown({ key: "Escape", preventDefault() {} });
  assert.strictEqual(t.id("q-confirm").hidden, true);
  assert(!t.calls.some(c => c[0] === "queue_close"), "the first Escape leaves the question, not the popover");
  t.document.listeners.keydown({ key: "Escape", preventDefault() {} });
  assert(t.calls.some(c => c[0] === "queue_close"));
  assert(t.actions().every(a => a.action === "queue.keep-warm"));
  const no = await popover(next, () => ({ code: 1, stdout: "", stderr: "guide is working: it keeps itself warm" }));
  await no.press("q-body", "Keep warm…");
  assert.strictEqual(no.id("q-confirm").hidden, true);
  assert(no.id("q-status").textContent.includes("keeps itself warm"));
});

test("no Keep warm for a question, or at the size limit", async () => {
  const d = copy(next); d.queue[0].band = "limit";
  const t = await popover(d);
  assert(!t.buttons("q-body").some(b => b.textContent === "Keep warm…"));
});

test("focus stays on the same button when the queue is drawn again", async () => {
  const t = await popover();
  const b = t.buttons("q-body").find(x => x.dataset.key === "let|" + next.queue[1].session_id);
  b.focus();
  t.events.queue({ payload: copy(next) });
  assert.notStrictEqual(t.document.activeElement, b);
  assert.strictEqual(t.document.activeElement.dataset.key, b.dataset.key);
});

// --- the tree --------------------------------------------------------------------
const SETTINGS = { refresh_seconds: 5, theme: "system", sort: "activity", expand: "all", filters: [], close_to_tray: true };
const tree = (q = next) => load(["warmth.js", "app.js"], { get_settings: { settings: SETTINGS, problem: null },
  state: { ms: 0, doc: copy(state) }, queue: q === null ? null : copy(q) });
const rows = t => [...t.id("tree").querySelectorAll("li.tab")];
const row = (t, name) => rows(t).find(r => r.textContent.includes(name));

test("a tab shows its band in words and its time left; a cold one its cost", async () => {
  const t = await tree();
  assert(/compacts if idle.*43m, then compacts/.test(row(t, "guide").textContent));
  const cold = row(t, "upgrade deps");
  assert(cold.classList.contains("cold") && cold.textContent.includes("cold: opening it re-caches 30k"));
  assert(!row(t, "guide").classList.contains("cold"));
  assert.strictEqual(row(t, "server").querySelectorAll("span.warmth").length, 0, "a shell has no warmth");
});

test("next up is on the head of the queue only, in the label too, and follows it", async () => {
  const t = await tree();
  const marked = () => rows(t).filter(r => r.textContent.includes("next up")).map(r => r.querySelectorAll("button.go").item(0).dataset.title);
  assert.deepStrictEqual(marked(), ["guide"]);
  assert(row(t, "guide").querySelectorAll("button.go").item(0).getAttribute("aria-label").includes("next up"));
  const d = copy(next); d.queue[0].session_id = "00000000-0000-0000-0000-000000000001";
  t.events.queue({ payload: copy(d) });
  assert.deepStrictEqual(marked(), ["auth refactor"]);
  d.stale = true; t.events.queue({ payload: copy(d) });
  assert.deepStrictEqual(marked(), [], "a stale queue has no head");
  assert.strictEqual((await tree(null)).id("tree").textContent.includes("next up"), false, "nor one not read yet");
});

test("a step is said in the live region as the app sends it", async () => {
  const t = await tree();
  t.events.queue_step({ payload: "hatter, go now to guide" });
  assert.strictEqual(t.id("queue-live").textContent, "hatter, go now to guide");
});

test("an unknown band, state or cache draws nothing", async () => {
  const W = (await popover()).window.HatterWarmth;
  assert.strictEqual(W.band("constructor"), null);
  assert.strictEqual(W.tabWarmth(null, 0), null);
  assert.strictEqual(W.tabWarmth({ state: "unknown" }, 0), null);
});

(async () => {
  let failed = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.message); }
  }
  console.log(tests.length - failed);
  if (failed) process.exit(1);
})();
