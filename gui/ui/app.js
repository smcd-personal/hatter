// Read-only view of `hatter state --json` (docs/state-json.md).
// Every string from the document goes in with textContent, never as HTML:
// tab titles and prompts are text anyone could have typed.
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

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined && text !== null) e.textContent = text;
  return e;
}

function when(epoch) {
  return epoch ? new Date(epoch * 1000).toLocaleString() : "unknown";
}

function tabRow(tab) {
  const li = el("li", "tab");
  const a = tab.agent;
  const st = (a && Object.hasOwn(STATUS, a.status)) ? STATUS[a.status] : ["·", a ? a.status : "saved", "quiet"];
  const badge = el("span", "badge " + st[2], st[0] + " " + st[1]);
  li.append(badge);
  li.append(el("span", "title", (tab.pinned ? "📌 " : "") + (tab.title || "(untitled)")));
  const bits = [];
  if (tab.snoozed) bits.push("wakes " + when(tab.snoozed.until));
  if (tab.hibernated) bits.push("hibernated since " + when(tab.hibernated.since));
  if (a && a.model !== "-") bits.push(a.model);
  if (a && a.ctx !== "-") bits.push(a.ctx + " ctx");
  if (a && a.idle !== "-") bits.push("idle " + a.idle);
  if (bits.length) li.append(el("span", "meta", bits.join(" · ")));
  if (a && a.last_prompt && a.last_prompt !== "-") {
    li.append(el("div", "prompt", a.last_prompt));
  }
  li.setAttribute("aria-label",
    (tab.title || "untitled tab") + ", " + st[1] + (tab.pinned ? ", pinned" : ""));
  return li;
}

function workspaceBlock(ws, live) {
  const li = el("li", "workspace");
  const head = el("div", "ws-head");
  head.append(el("span", "ws-name", ws.name));
  if (live) {
    const facts = [];
    facts.push(ws.running ? "running" : "not running");
    if (ws.mirrored) facts.push("mirrored");
    if (ws.clients) facts.push(ws.clients + (ws.clients === 1 ? " client" : " clients"));
    head.append(el("span", "meta", facts.join(" · ")));
  }
  li.append(head);
  const ul = el("ul", "tabs");
  ws.tabs.forEach(t => ul.append(tabRow(t)));
  if (!ws.tabs.length) ul.append(el("li", "empty", "no tabs"));
  li.append(ul);
  return li;
}

function groupBlock(name, workspaces, live, color) {
  const sec = el("section", "group");
  const h = el("h3", null, name);
  if (color) sec.style.setProperty("--group-color", color);
  sec.append(h);
  const ul = el("ul", "workspaces");
  workspaces.forEach(w => ul.append(workspaceBlock(w, live)));
  sec.append(ul);
  return sec;
}

function hatBlock(hat) {
  const sec = el("section", "hat" + (hat.live ? "" : " stale"));
  sec.setAttribute("aria-label", "hat " + hat.name);
  if (hat.color) sec.style.setProperty("--hat-color", hat.color);
  const h = el("h2");
  h.append(el("span", "hat-name", hat.name));
  h.append(el("span", "badge " + (hat.reachable ? "ok" : "attn"),
    hat.reachable ? "✓ reachable" : "✗ unreachable"));
  sec.append(h);
  if (hat.ssh) sec.append(el("p", "meta", hat.ssh));
  if (!hat.live) {
    sec.append(el("p", "note",
      "Showing the saved layout" + (hat.why ? " (" + hat.why + ")" : "") + ". It may be out of date."));
  }
  hat.groups.forEach(g => {
    if (g.workspaces.length) sec.append(groupBlock(g.name, g.workspaces, hat.live, g.color));
  });
  if (hat.ungrouped.length) sec.append(groupBlock("Not in a group", hat.ungrouped, hat.live, null));
  return sec;
}

const tree = document.getElementById("tree");
const statusLine = document.getElementById("status");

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
    tree.replaceChildren(...r.doc.hats.map(hatBlock));
    if (!r.doc.hats.length) tree.replaceChildren(el("p", "note", "No hats are configured."));
    statusLine.textContent = "Updated " + new Date().toLocaleTimeString() +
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
