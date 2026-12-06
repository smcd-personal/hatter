// Event panels (#206, #213): a dialog for an event that needs a decision,
// rather than only a notification. The first is a workspace cmux closed by
// itself while its tmux session still runs, and that did not come back.
// The app's watch (panels.rs) names each new event once, in a "panels"
// event, after the screen is unlocked; the Health tab's history opens one
// on request. The panel shows what happened, whether anyone was at the
// window, what the tmux session has done since (from `hatter state
// --json`), and the timeline (`hatter history --json`). Each choice runs one
// hatter command and shows its result. docs/gui.md, Event panels.
"use strict";

window.HatterPanels = (function () {
  const T = window.__TAURI__;
  const invoke = T.core.invoke;
  const dialog = document.getElementById("panel-dialog");
  const body = document.getElementById("panel-body");
  const title = document.getElementById("panel-title");

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }

  function pill([mark, word, cls]) {
    const p = el("span", "pill " + cls);
    const m = el("span", "mark", mark);
    m.setAttribute("aria-hidden", "true");
    p.append(m, el("span", null, word));
    return p;
  }

  function ago(s) {
    if (s < 60) return "just now";
    if (s < 3600) return Math.floor(s / 60) + "m ago";
    if (s < 86400) return Math.floor(s / 3600) + "h ago";
    return Math.floor(s / 86400) + "d ago";
  }

  function stamp(ts) {
    const d = new Date(ts * 1000);
    const p = n => String(n).padStart(2, "0");
    return p(d.getHours()) + ":" + p(d.getMinutes()) + ":" + p(d.getSeconds());
  }

  let events = new Map();   // id -> event, from the last panel list
  const queue = [];         // ids waiting for the dialog
  let current = null;       // the id the dialog shows
  let done = null;          // {id, r}: what a choice on event id did, shown until the dialog closes

  async function list() {
    const doc = await invoke("panels");
    events = new Map(doc.panels.map(p => [p.id, p]));
    return doc;
  }

  // The workspace in the tree, or why it is not known.
  function since(doc, ev) {
    const hat = doc && doc.hats.find(h => h.name === ev.hat);
    if (!hat) return { why: "hat " + ev.hat + " is not in hatter's config any more" };
    if (!hat.live) return { why: (hat.why || "its server did not answer") + ", so what the session has done since is not known" };
    const all = hat.groups.flatMap(g => g.workspaces).concat(hat.ungrouped || []);
    const ws = all.find(w => w.name === ev.workspace);
    if (!ws || !ws.running) return { ended: true };
    return { ws };
  }

  function tabLine(t) {
    const li = el("li", "panel-tab");
    const a = t.agent;
    const s = t.snoozed ? "snoozed" : t.hibernated ? "asleep" : a ? a.status : "shell";
    li.append(el("span", "title", t.title || "(untitled)"), el("span", "muted", s));
    const bits = [];
    if (a && a.idle && a.idle !== "-") bits.push("idle " + a.idle);
    if (a && a.last_prompt && a.last_prompt !== "-") bits.push(a.last_prompt);
    if (bits.length) li.append(el("span", "meta", bits.join(" · ")));
    return li;
  }

  // A part of the panel: its heading stays, what is under it is redrawn.
  function section(name, ...kids) {
    const s = el("section", "panel-part");
    const h = el("h3", null, name);
    s.append(h, ...kids);
    s.fill = (...xs) => s.replaceChildren(h, ...xs);
    return s;
  }

  async function draw(id) {
    const ev = events.get(id);
    if (!ev) {
      title.textContent = "Event";
      body.replaceChildren(el("p", "note", "This event has been dealt with already."));
      return;
    }
    title.textContent = "'" + ev.workspace + "' closed while its session still runs";
    const now = Math.floor(Date.now() / 1000);
    const facts = el("dl", "facts");
    const fact = (k, v) => facts.append(el("dt", null, k), el("dd", null, v));
    fact("Workspace", ev.workspace);
    fact("Hat", ev.hat);
    fact("Closed", new Date(ev.at * 1000).toLocaleString() + " (" + ago(Math.max(0, now - ev.at)) + ")");
    fact("By", ev.person ? "someone at the window" :
      "no one, as far as hatter can tell: cmux closed it when it was not the workspace shown, or no cmux window had the keyboard");
    const what = section("Since then", el("p", "note", "Looking…"));
    const when = section("Timeline", el("p", "note", "Reading the history…"));
    const choices = el("div", "panel-choices");
    body.replaceChildren(facts, what, when, choices);
    drawChoices(choices, ev, true);

    const [state, hist] = await Promise.allSettled([
      invoke("state"),
      invoke("history", { filters: { hat: ev.hat, workspace: ev.workspace, since: "1d", kind: "watch,autosave,panel", limit: 20 } }),
    ]);
    if (current !== id) return;
    if (state.status === "fulfilled") {
      const s = since(state.value.doc, ev);
      if (s.ws) {
        const ul = el("ul", "panel-tabs");
        s.ws.tabs.forEach(t => ul.append(tabLine(t)));
        what.fill(el("p", "note", "Its tmux session still runs, with " +
          s.ws.tabs.length + (s.ws.tabs.length === 1 ? " tab:" : " tabs:")), ul);
      } else if (s.ended) {
        what.fill(el("p", "note warn", "Its tmux session has ended since, so there is nothing to bring back."));
        drawChoices(choices, ev, false);
      } else {
        what.fill(el("p", "note", s.why + "."));
      }
    } else {
      what.fill(el("p", "note warn", "Could not read the tree: " + state.reason));
    }
    if (hist.status === "fulfilled") {
      const rows = hist.value.rows;
      if (!rows.length) {
        when.fill(el("p", "note", "Nothing else in the last day."));
      } else {
        const ul = el("ul", "panel-timeline");
        rows.slice().reverse().forEach(r => {
          const li = el("li");
          li.append(el("span", "mono", stamp(r.ts)), el("span", null, r.reason || r.kind));
          ul.append(li);
        });
        when.fill(ul);
      }
    } else {
      when.fill(el("p", "note warn", "Could not read the history: " + hist.reason));
    }
  }

  function drawChoices(box, ev, running) {
    box.replaceChildren();
    if (done && done.id === ev.id) {
      const r = done.r;
      const ok = r.code === 0;
      box.append(pill(ok ? ["✓", "done", "work"] : ["!", "failed (" + r.code + ")", "attn"]));
      box.append(el("code", "panel-cmd", r.command));
      const out = [r.stdout, r.stderr].filter(Boolean).join("\n").trim();
      if (out) box.append(el("pre", "panel-out", out));
      const close = el("button", "button", "Close");
      close.type = "button";
      close.addEventListener("click", closeDialog);
      box.append(close);
      return;
    }
    const choose = (label, action, cls) => {
      const b = el("button", cls, label);
      b.type = "button";
      b.addEventListener("click", () => run(ev, action, box));
      box.append(b);
    };
    if (running) choose("Reattach", "panel.reattach", "button primary");
    choose(running ? "Leave closed" : "Done", "panel.dismiss", "button");
  }

  // A choice's result belongs to its event. One that comes back after its
  // panel was closed is not drawn on the next: a failure reopens its own.
  async function run(ev, action, box) {
    box.querySelectorAll("button").forEach(b => { b.disabled = true; });
    let r;
    try {
      r = await invoke("run_action", { action, args: { event: ev.id } });
    } catch (e) {
      r = { command: action, code: -1, stdout: "", stderr: String(e) };
    }
    if (current === ev.id) {
      done = { id: ev.id, r };
      drawChoices(box, ev, true);
    } else if (r.code !== 0) {
      late.set(ev.id, r);
      open(ev.id);
    }
  }
  const late = new Map();   // id -> a failed result that came back after its panel closed

  async function next() {
    if (current !== null || !queue.length) return;
    current = queue.shift();
    done = late.has(current) ? { id: current, r: late.get(current) } : null;
    late.delete(current);
    if (dialog.showModal && !dialog.open) dialog.showModal();
    try {
      await list();
    } catch (e) {
      body.replaceChildren(el("p", "note warn", "Could not read the events: " + e));
      return;
    }
    await draw(current);
  }

  function closeDialog() {
    if (dialog.close && dialog.open) dialog.close();
  }

  // The dialog closing, by a choice's Close, its own button or Escape:
  // the next event, if any. One closed without a choice stays open in
  // hatter (hatter panel list) and in the Health tab's history.
  dialog.addEventListener("close", () => {
    current = null;
    if (window.HatterHealth) window.HatterHealth.refresh();
    next();
  });
  const x = document.getElementById("close-panel");
  if (x) x.addEventListener("click", closeDialog);

  function open(id) {
    if (id === current || queue.includes(id)) return;
    queue.push(id);
    next();
  }

  // Only once the page listens may the app name events, or one named
  // before would be marked shown and never drawn.
  if (T.event) {
    Promise.resolve(T.event.listen("panels", e => (e.payload || []).forEach(open)))
      .then(() => invoke("panels_ready"))
      .catch(() => {});
  }

  // The ids of the events still open, for the Health tab's links.
  async function ids() {
    await list();
    return new Set(events.keys());
  }

  return { open, ids };
})();
