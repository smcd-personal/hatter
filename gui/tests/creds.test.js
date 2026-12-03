// Tests for ui/creds.js, the Credentials tab, run with plain node:
//   node gui/tests/creds.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/creds.js"), "utf8");

const LIST = {
  schema: 1, generated: 1767268800, cswap: true,
  logins: [
    { agent: "claude", letter: "a", slot: "1", email: "pat@example.com", org: "o1", role: "personal", label: null,
      windows: { five_hour: { state: "none", left: null, resets_in: null },
                 seven_day: { state: "ok", left: 70, resets_in: 172800 } },
      health: "ok", active: true, best: true, hats: ["dev"] },
    { agent: "claude", letter: "b", slot: "2", email: "tess@example.com", org: "o2", role: "team", label: "Example Team",
      windows: { five_hour: { state: "spent", left: 0, resets_in: 3600 },
                 seven_day: { state: "low", left: 40, resets_in: 86400 } },
      health: "spent", active: false, best: false, hats: [] },
    { agent: "codex", letter: "c", slot: "kim", email: "kim@example.com", org: "ws", role: "personal", label: "plus",
      windows: { five_hour: { state: "on_hat", left: null, resets_in: null },
                 seven_day: { state: "on_hat", left: null, resets_in: null } },
      health: "unknown", active: false, best: false, hats: ["dev"] },
  ],
  hats: [
    { name: "dev", ssh: "u@dev.example.com", claude: { email: "pat@example.com" }, codex: { email: "kim@example.com", home: "kim" } },
    { name: "ops", ssh: "u@ops.example.com", claude: { email: "tess@example.com" }, codex: null },
    { name: "down", ssh: "u@down.example.com", claude: null, codex: null },
  ],
};
const STATUS = {
  schema: 1, generated: 1767268800,
  hats: [
    { name: "dev", reachable: true, why: null, claude: { state: "ok", email: "pat@example.com", expires_in: 3000 },
      codex: { state: "stale", email: "kim@example.com", expires_in: -5 } },
    { name: "ops", reachable: true, why: null, claude: { state: "dead", email: "tess@example.com", expires_in: -60 },
      codex: { state: "old", email: null, expires_in: null } },
    { name: "down", reachable: false, why: "connection refused", claude: null, codex: null },
  ],
};

async function load() {
  const calls = [];
  const pending = [];
  const document = makeDocument();
  // No setTimeout: the tab must never poll.
  const ctx = {
    window: { __TAURI__: { core: { invoke(cmd) {
      calls.push(cmd);
      return new Promise((res, rej) => pending.push({ cmd, res, rej }));
    } } } },
    document, Object, Promise, Math, Date, console, String, Number,
  };
  vm.runInNewContext(src, ctx);
  const settle = () => new Promise(r => setImmediate(r));
  const answer = (cmd, doc) => { const i = pending.findIndex(p => p.cmd === cmd); pending.splice(i, 1)[0].res(doc); };
  const fail = (cmd, e) => { const i = pending.findIndex(p => p.cmd === cmd); pending.splice(i, 1)[0].rej(e); };
  const host = document.getElementById("creds");
  return { api: ctx.window.HatterCreds, calls, pending, answer, fail, settle, host };
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("showing the tab reads the logins and checks the hats once", async () => {
  const t = await load();
  t.api.show();
  assert.deepStrictEqual([...t.calls], ["creds", "creds_status"]);
  t.answer("creds", LIST); t.answer("creds_status", STATUS); await t.settle();
  t.api.show();
  assert.deepStrictEqual([...t.calls], ["creds", "creds_status", "creds"], "the hats are checked again only on Refresh");
  t.answer("creds", LIST); await t.settle();
  t.api.refresh();
  assert.deepStrictEqual([...t.calls].slice(3), ["creds", "creds_status"]);
});

test("each login says its health and windows in words", async () => {
  const t = await load();
  t.api.show();
  t.answer("creds", LIST); t.answer("creds_status", STATUS); await t.settle();
  const text = t.host.textContent;
  for (const w of ["pat@example.com", "ok", "next", "active here", "70%", "resets in 2d", "none",
                   "spent", "0%", "low", "40%", "Example Team", "on no hat",
                   "Codex (kim)", "on a hat, not read here", "unknown"]) {
    assert.ok(text.includes(w), "missing " + JSON.stringify(w));
  }
  const bars = t.host.querySelectorAll("span");
  const labels = [...bars].map(b => b.getAttribute("aria-label")).filter(Boolean);
  assert.ok(labels.includes("7d window: 70% left, ok"), labels.join(" | "));
});

test("each hat's token state is in words", async () => {
  const t = await load();
  t.api.show();
  t.answer("creds", LIST); t.answer("creds_status", STATUS); await t.settle();
  const text = t.host.textContent;
  for (const w of ["token ok", "for 50m", "refreshes on next run", "dead: push again",
                   "hat-creds too old: provision", "unreachable", "connection refused", "nothing pushed"]) {
    assert.ok(text.includes(w), "missing " + JSON.stringify(w));
  }
});

test("before the hats answer, the tokens say they are being checked", async () => {
  const t = await load();
  t.api.show();
  t.answer("creds", LIST); await t.settle();
  assert.ok(t.host.textContent.includes("checking…"));
});

test("a failure to read is said, and a later read clears it", async () => {
  const t = await load();
  t.api.show();
  t.fail("creds", "hatter creds list --json exited with 1"); t.answer("creds_status", STATUS); await t.settle();
  assert.match(t.host.textContent, /Could not read the logins: hatter creds list --json exited with 1/);
  t.api.refresh();
  t.answer("creds", LIST); t.answer("creds_status", STATUS); await t.settle();
  assert.ok(!t.host.textContent.includes("Could not read"));
});

test("a failure to read the logins and one to check the hats both stay", async () => {
  const t = await load();
  t.api.show();
  t.fail("creds_status", "timed out"); await t.settle();
  t.answer("creds", LIST); await t.settle();
  assert.match(t.host.textContent, /Could not check the hats: timed out/, "the logins' good read kept the hats' error");
});

test("status marks are hidden from screen readers; the words carry it", async () => {
  const t = await load();
  t.api.show();
  t.answer("creds", LIST); t.answer("creds_status", STATUS); await t.settle();
  const marks = [...t.host.querySelectorAll("span")].filter(s => s.className === "mark");
  assert.ok(marks.length > 0 && marks.every(m => m.getAttribute("aria-hidden") === "true"));
});

(async () => {
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); }
    catch (e) { console.error("FAIL " + name + "\n" + (e.stack || e)); process.exitCode = 1; }
  }
})();
