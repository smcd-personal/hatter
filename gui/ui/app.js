// The live tree from `hatter state --json` (docs/state-json.md), with status
// filters and a jump to any running tab. Every string from the document goes
// in with textContent, never as HTML: tab titles and prompts are text anyone
// could have typed.
"use strict";

const invoke = window.__TAURI__.core.invoke;

// Status words and marks come from docs/state-json.md, Agent.status.
// The mark and the word carry the meaning; colour only repeats it.
const STATUS = {
  approval: ["!", "needs approval", "attn"],
  question: ["?", "has a question", "attn"],
  waiting:  ["●", "waiting", "wait"],
  working:  ["…", "working", "work"],
  idle:     ["○", "idle", "quiet"],
  snoozed:  ["z", "snoozed", "quiet"],
  asleep:   ["Z", "asleep", "quiet"],
  shell:    ["$", "shell", "quiet"],
};

// The filters, as `hatter ps --status` has them: "needs" is the three that
// are waiting on you.
const FILTERS = [
  ["needs", "Needs you", ["approval", "question", "waiting"]],
  ["working", "Working", ["working"]],
  ["idle", "Idle", ["idle"]],
  ["snoozed", "Snoozed", ["snoozed"]],
  ["asleep", "Asleep", ["asleep"]],
  ["shell", "Shell", ["shell"]],
];

function statusOf(tab) {
  return tab.agent && Object.hasOwn(STATUS, tab.agent.status) ? tab.agent.status : null;
}

// Whether a tab passes the filters: every tab when none is on, else a tab
// whose status one of them names. A saved tab has no status.
function tabMatches(tab, on) {
  if (!on.size) return true;
  const s = statusOf(tab);
  return s !== null && FILTERS.some(([key, , ss]) => on.has(key) && ss.includes(s));
}

// A tab can be gone to when its hat answered and tmux has it open.
function canGo(hat, tab) {
  return hat.live && !!tab.window_id && !tab.snoozed && !tab.hibernated;
}

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = text;
  return e;
}

function when(epoch) {
  return epoch ? new Date(epoch * 1000).toLocaleString() : "unknown";
}

function tabRow(hat, ws, tab) {
  const li = el("li", "tab");
  const a = tab.agent;
  const s = statusOf(tab);
  const st = s ? STATUS[s] : ["·", a ? a.status : "saved", "quiet"];
  li.append(el("span", "badge " + st[2], st[0] + " " + st[1]));
  const title = (tab.pinned ? "📌 " : "") + (tab.title || "(untitled)");
  const label = (tab.title || "untitled tab") + ", " + st[1] + (tab.pinned ? ", pinned" : "") +
    ", in " + ws.name + " on " + hat.name;
  if (canGo(hat, tab)) {
    const b = el("button", "go title", title);
    b.type = "button";
    b.dataset.key = hat.name + "|" + tab.window_id;
    b.dataset.hat = hat.name;
    b.dataset.window = tab.window_id;
    b.setAttribute("aria-label", "Go to " + label);
    li.append(b);
  } else {
    const t = el("span", "title", title);
    t.setAttribute("aria-label", label);
    li.append(t);
  }
  const bits = [];
  if (tab.snoozed) bits.push("wakes " + when(tab.snoozed.until));
  if (tab.hibernated) bits.push("hibernated since " + when(tab.hibernated.since));
  if (a && a.model !== "-") bits.push(a.model);
  if (a && a.ctx !== "-") bits.push(a.ctx + " ctx");
  if (a && a.idle !== "-") bits.push("idle " + a.idle);
  if (bits.length) li.append(el("span", "meta", bits.join(" · ")));
  if (a && a.last_prompt && a.last_prompt !== "-") li.append(el("div", "prompt", a.last_prompt));
  return li;
}

function workspaceBlock(hat, ws, on) {
  const tabs = ws.tabs.filter(t => tabMatches(t, on));
  if (on.size && !tabs.length) return null;
  const li = el("li", "workspace");
  const head = el("div", "ws-head");
  head.append(el("span", "ws-name", ws.name));
  if (hat.live) {
    const facts = [ws.running ? "running" : "not running"];
    if (ws.mirrored) facts.push("mirrored");
    if (ws.clients) facts.push(ws.clients + (ws.clients === 1 ? " client" : " clients"));
    head.append(el("span", "meta", facts.join(" · ")));
  }
  li.append(head);
  const ul = el("ul", "tabs");
  tabs.forEach(t => ul.append(tabRow(hat, ws, t)));
  if (!tabs.length) ul.append(el("li", "empty", "no tabs"));
  li.append(ul);
  return li;
}

function groupBlock(hat, name, workspaces, color, on) {
  const items = workspaces.map(w => workspaceBlock(hat, w, on)).filter(Boolean);
  if (!items.length) return null;
  const sec = el("section", "group");
  if (color) sec.style.setProperty("--group-color", color);
  sec.append(el("h3", null, name));
  const ul = el("ul", "workspaces");
  items.forEach(i => ul.append(i));
  sec.append(ul);
  return sec;
}

function allTabs(hat) {
  return hat.groups.flatMap(g => g.workspaces).concat(hat.ungrouped).flatMap(w => w.tabs);
}

function hatBlock(hat, on) {
  const sec = el("section", "hat" + (hat.live ? "" : " stale"));
  sec.setAttribute("aria-label", "hat " + hat.name);
  if (hat.color) sec.style.setProperty("--hat-color", hat.color);
  const h = el("h2");
  h.append(el("span", "hat-name", hat.name));
  h.append(el("span", "badge " + (hat.reachable ? "ok" : "attn"),
    hat.reachable ? "✓ reachable" : "✗ unreachable"));
  const needs = allTabs(hat).filter(t => ["approval", "question", "waiting"].includes(statusOf(t))).length;
  if (needs) h.append(el("span", "badge attn", "! " + needs + " need" + (needs === 1 ? "s" : "") + " you"));
  sec.append(h);
  if (hat.ssh) sec.append(el("p", "meta", hat.ssh));
  if (!hat.live) {
    sec.append(el("p", "note",
      "Showing the saved layout" + (hat.why ? " (" + hat.why + ")" : "") + ". It may be out of date."));
  }
  const blocks = hat.groups.map(g => groupBlock(hat, g.name, g.workspaces, g.color, on))
    .concat([groupBlock(hat, "Not in a group", hat.ungrouped, null, on)])
    .filter(Boolean);
  if (!blocks.length) sec.append(el("p", "note", on.size ? "No tabs match the filters." : "No workspaces."));
  blocks.forEach(b => sec.append(b));
  return sec;
}

// --- filters ------------------------------------------------------------------
const on = new Set();
const counts = {};
const filterBox = document.getElementById("filters");
FILTERS.forEach(([key, name]) => {
  const label = el("label", "filter");
  const box = el("input");
  box.type = "checkbox";
  box.value = key;
  box.addEventListener("change", () => {
    if (box.checked) on.add(key); else on.delete(key);
    render();
  });
  counts[key] = el("span", "count");
  label.append(box, " " + name + " ", counts[key]);
  filterBox.append(label);
});

function updateCounts(doc) {
  const tabs = doc.hats.flatMap(allTabs);
  FILTERS.forEach(([key, , ss]) => {
    counts[key].textContent = "(" + tabs.filter(t => ss.includes(statusOf(t))).length + ")";
  });
}

// --- the tree, keeping focus across refreshes --------------------------------
const tree = document.getElementById("tree");
const statusLine = document.getElementById("status");
const updated = document.getElementById("updated");
let doc = null;

function render() {
  if (!doc) return;
  const focused = document.activeElement && document.activeElement.dataset
    ? document.activeElement.dataset.key : undefined;
  if (!doc.hats.length) {
    tree.replaceChildren(el("p", "note", "No hats are configured."));
  } else {
    tree.replaceChildren(...doc.hats.map(h => hatBlock(h, on)));
  }
  if (focused) {
    const again = [...tree.querySelectorAll("button.go")].find(b => b.dataset.key === focused);
    if (again) again.focus({ preventScroll: true });
  }
}

// Up and down move between tabs that can be gone to; Home and End go to the
// first and last.
tree.addEventListener("keydown", e => {
  if (!e.target.classList || !e.target.classList.contains("go")) return;
  const all = [...tree.querySelectorAll("button.go")];
  const i = all.indexOf(e.target);
  let j = null;
  if (e.key === "ArrowDown") j = Math.min(i + 1, all.length - 1);
  else if (e.key === "ArrowUp") j = Math.max(i - 1, 0);
  else if (e.key === "Home") j = 0;
  else if (e.key === "End") j = all.length - 1;
  if (j === null) return;
  e.preventDefault();
  all[j].focus();
});

tree.addEventListener("click", async e => {
  const b = e.target.closest && e.target.closest("button.go");
  if (!b) return;
  statusLine.textContent = "Going to " + b.textContent + " on " + b.dataset.hat + "…";
  try {
    await invoke("goto", { hat: b.dataset.hat, window: b.dataset.window });
    statusLine.textContent = "Went to " + b.textContent + " on " + b.dataset.hat + ".";
  } catch (err) {
    statusLine.textContent = "Could not go there: " + err;
  }
});

// --- refresh -------------------------------------------------------------------
// One run of hatter at a time. A refresh asked for while one is running
// waits for it, then runs once more. No runs while the window is hidden:
// each run reaches every hat over ssh.
let timer = null;
let running = false;
let again = false;

function schedule(ms) {
  clearTimeout(timer);
  timer = document.hidden ? null : setTimeout(refresh, ms);
}

async function refresh() {
  clearTimeout(timer);
  timer = null;
  if (running) { again = true; return; }
  running = true;
  let wait = 5000;
  try {
    const r = await invoke("state");
    doc = r.doc;
    updateCounts(doc);
    render();
    updated.textContent = "Updated " + new Date().toLocaleTimeString() +
      " · hatter took " + (r.ms / 1000).toFixed(1) + "s";
    // Never spend more than a fifth of the time running hatter.
    wait = Math.max(5000, r.ms * 5);
  } catch (e) {
    statusLine.textContent = "Could not read hatter: " + e;
    wait = 15000;
  }
  running = false;
  if (again) { again = false; refresh(); } else { schedule(wait); }
}

document.getElementById("refresh").addEventListener("click", refresh);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) { clearTimeout(timer); timer = null; } else { refresh(); }
});
refresh();
