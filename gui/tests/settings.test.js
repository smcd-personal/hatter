// Tests for ui/settings.js, the settings form, run with plain node:
//   node gui/tests/settings.test.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/settings.js"), "utf8");
const DEFAULTS = { refresh_seconds: 5, theme: "system", sort: "activity", expand: "auto",
                   filters: [], close_to_tray: true,
                   keys: { next: "Alt+Cmd+N", back: "Alt+Cmd+B" } };

// set_settings answers with what `reply` returns for the object sent: the
// settings back, or a thrown refusal.
async function load(reply = s => s, problem = null, held = DEFAULTS, userAgent = "") {
  const calls = [];
  const events = {};
  const document = makeDocument();
  const ctx = {
    window: { navigator: { userAgent }, __TAURI__: {
      core: { invoke(cmd, args) {
        calls.push([cmd, args]);
        if (cmd === "get_settings") return Promise.resolve({ settings: held, problem });
        if (cmd === "set_settings") {
          try { return Promise.resolve(reply(JSON.parse(JSON.stringify(args.settings)))); }
          catch (e) { return Promise.reject(e.message); }
        }
        return Promise.reject("unexpected " + cmd);
      } },
      event: { listen(name, f) { events[name] = f; return Promise.resolve(() => {}); } },
    } },
    document, Object, Promise, Number, String, console,
  };
  vm.runInNewContext(src, ctx);
  const settle = () => new Promise(r => setImmediate(r));
  await settle();
  const form = document.getElementById("settings-form");
  const inputs = () => [...form.querySelectorAll("input")];
  const radio = (name, value) => inputs().find(i => i.name === "setting-" + name && i.value === value);
  const select = [...form.querySelectorAll("select")][0];
  const msg = [...form.querySelectorAll("p")].find(p => p.id === "settings-msg");
  const sent = () => calls.filter(c => c[0] === "set_settings").map(c => JSON.parse(JSON.stringify(c[1].settings)));
  return { form, inputs, radio, select, msg, sent, settle, events };
}

const tests = [];
const test = (name, f) => tests.push([name, f]);

test("the form shows the settings the app holds", async () => {
  const t = await load();
  assert.strictEqual(t.select.value, "5");
  assert.ok(t.radio("theme", "system").checked && !t.radio("theme", "dark").checked);
  assert.ok(t.radio("sort", "activity").checked);
  assert.ok(t.radio("expand", "auto").checked);
  const tray = t.inputs().find(i => i.type === "checkbox" && !i.value);
  assert.ok(tray.checked);
});

test("a change sends the whole settings object", async () => {
  const t = await load();
  t.radio("theme", "dark").checked = true;
  t.radio("theme", "system").checked = false;
  t.radio("theme", "dark").listeners.change();
  await t.settle();
  assert.strictEqual(JSON.stringify(t.sent()), JSON.stringify([Object.assign({}, DEFAULTS, { theme: "dark" })]));
  assert.strictEqual(t.msg.textContent, "Saved.");
  t.select.value = "60";
  t.select.listeners.change();
  const box = t.inputs().find(i => i.value === "needs");
  box.checked = true;
  box.listeners.change();
  await t.settle();
  const last = t.sent()[t.sent().length - 1];
  assert.strictEqual(last.refresh_seconds, 60, "a number, not the option's text");
  assert.deepStrictEqual(last.filters, ["needs"]);
});

test("a refused change puts the form back and says why", async () => {
  const t = await load(() => { throw new Error("theme must be one of system, light, dark"); });
  t.radio("theme", "light").checked = true;
  t.radio("theme", "system").checked = false;
  t.radio("theme", "light").listeners.change();
  await t.settle();
  assert.ok(t.radio("theme", "system").checked && !t.radio("theme", "light").checked,
    "the form shows what is in force");
  assert.match(t.msg.textContent, /^Not saved: theme must be one of/);
});

test("a change made in the other window shows here", async () => {
  const t = await load();
  t.events.settings({ payload: Object.assign({}, DEFAULTS, { sort: "name", close_to_tray: false }) });
  assert.ok(t.radio("sort", "name").checked && !t.radio("sort", "activity").checked);
  assert.ok(!t.inputs().find(i => i.type === "checkbox" && !i.value).checked);
});

test("the keys are shown, sent whole, and put back when refused", async () => {
  let refuse = false;
  const t = await load(s => { if (refuse) throw new Error("could not use Ctrl+F1 for next"); return s; });
  const key = a => t.inputs().find(i => i.name === "key-" + a);
  assert.strictEqual(key("next").value, "Alt+Cmd+N");
  assert.strictEqual(key("back").value, "Alt+Cmd+B");
  key("back").value = "  ";
  key("back").listeners.change();
  await t.settle();
  assert.deepStrictEqual(t.sent()[0].keys, { next: "Alt+Cmd+N", back: "" }, "empty is off, trimmed");
  refuse = true;
  key("next").value = "Ctrl+F1";
  key("next").listeners.change();
  await t.settle();
  assert.strictEqual(key("next").value, "Alt+Cmd+N", "the key in force is shown again");
  assert.match(t.msg.textContent, /^Not saved: could not use Ctrl\+F1/);
});

test("the example key is the system's own default", async () => {
  for (const [agent, example] of [["Macintosh; Intel Mac OS X", "Alt+Cmd+N"], ["Windows NT 10.0", "Ctrl+Alt+Shift+N"]]) {
    const t = await load(s => s, null, DEFAULTS, agent);
    assert.ok(t.form.textContent.includes("Write a key like " + example + ";"), agent);
  }
});

test("a settings file that could not be used is reported", async () => {
  const t = await load(s => s, "settings file ignored, using defaults: unknown setting");
  assert.match(t.msg.textContent, /settings file ignored/);
});

test("a refresh time set by hand that the list lacks is shown and kept", async () => {
  const t = await load(s => s, null, Object.assign({}, DEFAULTS, { refresh_seconds: 7 }));
  assert.strictEqual(t.select.value, "7");
  assert.ok([...t.select.querySelectorAll("option")].some(o => o.textContent === "7 seconds"));
  t.radio("sort", "name").checked = true;
  t.radio("sort", "activity").checked = false;
  t.radio("sort", "name").listeners.change();
  await t.settle();
  assert.strictEqual(t.sent()[0].refresh_seconds, 7, "another change does not lose it");
});

test("only the newest save's answer is shown", async () => {
  const replies = [];
  const t = await load(s => new Promise(r => replies.push(() => r(s))));
  const pick = (n, v, off) => { t.radio(n, v).checked = true; t.radio(n, off).checked = false; t.radio(n, v).listeners.change(); };
  pick("theme", "dark", "system");
  pick("theme", "light", "dark");
  replies[1](); await t.settle();
  replies[0](); await t.settle();
  assert.ok(t.radio("theme", "light").checked, "the late answer for dark did not win");
});

(async () => {
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); }
    catch (e) { console.error("FAIL " + name + "\n" + (e.stack || e)); process.exitCode = 1; }
  }
})();
