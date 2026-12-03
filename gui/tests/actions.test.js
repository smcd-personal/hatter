// Tests for ui/actions.js, the action dialog (#215), run with plain node:
//   node gui/tests/actions.test.js
// actions.js runs in a VM with a stub invoke and the small fake DOM.
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const assert = require("assert");
const { makeDocument } = require("./fakedom");

const src = fs.readFileSync(path.join(__dirname, "../ui/actions.js"), "utf8");
const fixture = JSON.parse(fs.readFileSync(
  path.join(__dirname, "../src-tauri/tests/fixtures/state.json"), "utf8"));

// Load actions.js. plan_action answers with a line naming the action;
// run_action waits for the test to answer it.
function load(planFails = false) {
  const calls = [];
  const pending = [];
  const document = makeDocument();
  const dialog = document.getElementById("action-dialog");
  dialog.open = false;
  dialog.showModal = () => { dialog.open = true; };
  dialog.close = () => { dialog.open = false; dialog.listeners.close(); };
  const ctx = {
    window: { __TAURI__: { core: { invoke(cmd, args) {
      calls.push([cmd, JSON.parse(JSON.stringify(args))]);
      if (cmd === "plan_action") {
        return planFails ? Promise.reject("session: \"--x\" is not allowed here")
                         : Promise.resolve("hatter " + args.action);
      }
      return new Promise((res, rej) => pending.push({ cmd, res, rej }));
    } } } },
    document, Object, Promise, String, JSON, console,
  };
  vm.runInNewContext(src, ctx);
  const A = ctx.window.HatterActions;
  const settle = () => new Promise(r => setImmediate(r));
  const body = document.getElementById("action-body");
  const buttons = () => body.all().filter(e => e.tagName === "BUTTON");
  const press = text => {
    const b = buttons().find(b => b.textContent === text);
    assert(b, "a button " + JSON.stringify(text) + " among " + buttons().map(b => b.textContent).join(", "));
    b.listeners.click();
  };
  return { A, calls, pending, dialog, body, buttons, press, settle, document };
}

const dev = fixture.hats.find(h => h.name === "dev");
const allWs = h => h.groups.flatMap(g => g.workspaces).concat(h.ungrouped);
const tabWhere = f => {
  for (const ws of allWs(dev)) for (const t of ws.tabs) if (f(t)) return [ws, t];
  throw new Error("no such tab in the fixture");
};
const labels = cs => cs.map(c => c.label);
// Arrays and objects from the VM are another realm's: compare them as JSON.
const same = (a, b, m) => assert.deepStrictEqual(JSON.parse(JSON.stringify(a)), b, m);

const tests = [];
const test = (name, f) => tests.push([name, f]);

// --- what each thing offers ------------------------------------------------------
test("a running agent tab offers pin, rename, snooze and hibernate, by index", () => {
  const { A } = load();
  const [ws, tab] = tabWhere(t => t.index !== null && !t.pinned && t.agent && t.agent.session_id);
  const cs = A.forTab(dev, ws, tab);
  same(labels(cs), ["Pin", "Rename…", "Snooze…", "Hibernate"]);
  same(cs[0].args, { session: ws.name, tab: String(tab.index), hat: "dev" });
});

test("a pinned tab offers Unpin, not Pin", () => {
  const { A } = load();
  const [ws, tab] = tabWhere(t => t.index !== null);
  const pinned = Object.assign({}, tab, { pinned: true });
  assert.strictEqual(A.forTab(dev, ws, pinned)[0].action, "tab.unpin");
  assert.strictEqual(A.forTab(dev, ws, Object.assign({}, tab, { pinned: false }))[0].action, "tab.pin");
});

test("a snoozed tab wakes by its window id, a hibernated one by its workspace and name", () => {
  const { A } = load();
  const [ws, snz] = tabWhere(t => t.snoozed);
  const s = A.forTab(dev, ws, snz);
  same(labels(s), ["Wake now"]);
  same(s[0].args, { hat: "dev", window: snz.window_id });
  const [ws2, hib] = tabWhere(t => t.hibernated);
  const h = A.forTab(dev, ws2, hib);
  same(labels(h), ["Wake"]);
  same(h[0].args, { session: ws2.name, tab: hib.title, hat: "dev" });
  same(A.forTab(dev, ws2, Object.assign({}, hib, { title: "" })), [], "an untitled one can't be named");
});

test("a tab with no index and no other way back offers nothing", () => {
  const { A } = load();
  const [ws, tab] = tabWhere(t => t.index !== null);
  same(A.forTab(dev, ws, Object.assign({}, tab, { index: null })), []);
});

test("Remove names the session and hat, and confirms with the session", () => {
  const { A } = load();
  const ws = allWs(dev)[0];
  const rm = A.forWorkspace(dev, ws).find(c => c.action === "workspace.remove");
  assert(rm.warn.includes(ws.name) && rm.warn.includes("dev"), rm.warn);
  same(rm.confirm, ["session"]);
  assert.strictEqual(rm.go, "Remove " + ws.name);
});

test("Move to group offers the hat's groups; a hat with none has no Move", () => {
  const { A } = load();
  const ws = allWs(dev)[0];
  const mv = A.forWorkspace(dev, ws).find(c => c.action === "workspace.move");
  // Never to Unassigned, which hatter won't move a workspace into.
  same(mv.fields[0].options.map(o => o[0]), dev.groups.map(g => g.name).filter(n => n !== "Unassigned"));
  assert.notStrictEqual(mv.fields[0].value, "Unassigned");
  const onlyUnassigned = Object.assign({}, dev, { groups: [{ name: "Unassigned", workspaces: [] }] });
  assert(!A.forWorkspace(onlyUnassigned, ws).some(c => c.action === "workspace.move"));
  const bare = Object.assign({}, dev, { groups: [] });
  assert(!A.forWorkspace(bare, ws).some(c => c.action === "workspace.move"));
});

test("a creds hat offers a push of each login, and a clear only for what it holds", () => {
  const { A } = load();
  const logins = [{ letter: "a", email: "pat@example.com", agent: "claude" },
                  { letter: "b", email: "kim@example.com", agent: "codex" }];
  const both = A.forCredsHat({ name: "dev", claude: { email: "pat@example.com" }, codex: { email: "kim@example.com" } }, logins);
  same(labels(both), ["Push a login…", "Clear the Claude login…", "Clear the Codex login…"]);
  same(both[0].fields[0].options.map(o => o[0]), ["a", "b"]);
  same(both[1].confirm, ["hat", "agent"]);
  same(both[2].args, { hat: "dev", agent: "codex" });
  const none = A.forCredsHat({ name: "ops", claude: null, codex: null }, []);
  same(none, []);
});

test("a group offers a new workspace and a rename; hatter's own Unassigned offers nothing", () => {
  const { A } = load();
  same(labels(A.forGroup(dev, { name: "Web app" })), ["New workspace…", "Rename group…"]);
  same(A.forGroup(dev, { name: "Unassigned" }), []);
});

// --- the dialog ----------------------------------------------------------------------
test("a choice shows the app's command before it runs, then the result", async () => {
  const t = load();
  let done = 0;
  t.A.open("Actions for x", [{ label: "Repair", action: "workspace.repair", args: { session: "s", hat: "dev" } }],
    () => { done++; });
  assert(t.dialog.open);
  t.press("Repair");
  await t.settle();
  same(t.calls[0], ["plan_action", { action: "workspace.repair", args: { session: "s", hat: "dev" } }]);
  assert(t.body.textContent.includes("hatter workspace.repair"), "the command is shown");
  assert.strictEqual(t.calls.filter(c => c[0] === "run_action").length, 0, "nothing ran yet");
  t.press("Repair");
  same(t.calls.at(-1), ["run_action", { action: "workspace.repair", args: { session: "s", hat: "dev" } }]);
  t.pending.shift().res({ command: "hatter repair s --hat dev", code: 3, stdout: "", stderr: "not blank" });
  await t.settle();
  assert(t.body.textContent.includes("Failed: exit status 3."), t.body.textContent);
  assert(t.body.textContent.includes("not blank"));
  assert(t.body.textContent.includes("hatter repair s --hat dev"));
  t.press("Close");
  assert.strictEqual(done, 1, "the tree refreshes after an action ran");
});

test("the menu opens with focus on its first choice", () => {
  const t = load();
  // showModal moves focus into the dialog, as a browser does.
  t.dialog.showModal = () => { t.dialog.open = true; t.document.activeElement = t.document.getElementById("close-action"); };
  t.A.open("x", [{ label: "Pin", action: "tab.pin", args: {} }, { label: "Rename…", action: "tab.rename", args: {} }]);
  assert.strictEqual(t.document.activeElement && t.document.activeElement.textContent, "Pin");
});

test("closing without running anything refreshes nothing", async () => {
  const t = load();
  let done = 0;
  t.A.open("x", [{ label: "Pin", action: "tab.pin", args: {} }], () => { done++; });
  t.press("Pin");
  await t.settle();
  t.dialog.close();
  assert.strictEqual(done, 0);
});

test("a field's value goes in its hole; an empty optional one is left out", async () => {
  const t = load();
  t.A.open("x", [{ label: "New tab…", action: "tab.new", args: { session: "s", hat: "dev" },
    fields: [{ hole: "name", label: "Tab name", optional: true }] }]);
  t.press("New tab…");
  await t.settle();
  same(t.calls.at(-1)[1].args, { session: "s", hat: "dev" });
  const input = t.body.all().find(e => e.tagName === "INPUT");
  input.value = "  notes ";
  input.listeners.input();
  await t.settle();
  same(t.calls.at(-1)[1].args, { session: "s", hat: "dev", name: "notes" });
});

test("removing sends confirm as the session, from the button that names it", async () => {
  const t = load();
  const { A } = t;
  const ws = allWs(dev)[0];
  A.open("x", A.forWorkspace(dev, ws));
  t.press("Remove…");
  await t.settle();
  assert(t.body.textContent.includes("Ends the tmux session " + ws.name));
  // The preview asks without confirm; only the run carries it.
  same(t.calls.at(-1), ["plan_action", { action: "workspace.remove", args: { session: ws.name, hat: "dev" } }]);
  t.press("Remove " + ws.name);
  same(t.calls.at(-1), ["run_action",
    { action: "workspace.remove", args: { session: ws.name, hat: "dev", confirm: ws.name } }]);
});

test("clearing a login confirms its hat and agent", async () => {
  const t = load();
  const cs = t.A.forCredsHat({ name: "dev", claude: { email: "pat@example.com" }, codex: null }, []);
  t.A.open("x", cs);
  t.press("Clear the Claude login…");
  await t.settle();
  t.press("Clear it from dev");
  same(t.calls.at(-1), ["run_action", { action: "creds.clear", args: { hat: "dev", agent: "claude", confirm: "dev claude" } }]);
});

test("a run that ends after its dialog closed doesn't draw over the next one, and still refreshes", async () => {
  const t = load();
  let done = 0;
  t.A.open("first", [{ label: "Sync every hat", action: "sync", args: {} }], () => { done++; });
  t.press("Sync every hat");
  await t.settle();
  t.press("Sync every hat");
  t.dialog.close();
  assert.strictEqual(done, 1, "closing during a run refreshes: the run may change the tree");
  t.A.open("second", [{ label: "Pin", action: "tab.pin", args: {} }]);
  t.pending.shift().res({ command: "hatter sync", code: 0, stdout: "synced", stderr: "" });
  await t.settle();
  assert(!t.body.textContent.includes("synced"), "the old run's result is not drawn");
  assert(t.buttons().some(b => b.textContent === "Pin"), "the second dialog still shows");
});

test("a command the app refuses can't be run, and says why", async () => {
  const t = load(true);
  t.A.open("x", [{ label: "Pin", action: "tab.pin", args: { session: "--x" } }]);
  t.press("Pin");
  await t.settle();
  const go = t.buttons().find(b => b.textContent === "Pin");
  assert.strictEqual(go.disabled, true);
  assert(t.body.textContent.includes("is not allowed here"));
});

test("an action the app won't start says so and can go back", async () => {
  const t = load();
  t.A.open("x", [{ label: "Sync every hat", action: "sync", args: {} }]);
  t.press("Sync every hat");
  await t.settle();
  t.press("Sync every hat");
  t.pending.shift().rej("hatter was not found");
  await t.settle();
  assert(t.body.textContent.includes("Not run: hatter was not found"));
  assert.strictEqual(t.buttons().find(b => b.textContent === "Back").disabled, false);
  assert.strictEqual(t.buttons().find(b => b.textContent === "Sync every hat").disabled, false, "it can be tried again");
});

(async () => {
  let failed = 0;
  for (const [name, f] of tests) {
    try { await f(); console.log("ok   " + name); } catch (e) { failed++; console.log("FAIL " + name + "\n     " + e.stack); }
  }
  console.log(tests.length - failed);
  if (failed) process.exit(1);
})();
