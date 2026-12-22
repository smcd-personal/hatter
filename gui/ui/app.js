// The live tree from `hatter state --json` (docs/state-json.md): hats in
// order of their latest activity, each one opened or closed, with status
// filters and a jump to any running tab. Every string from the document goes
// in with textContent, never as HTML: tab titles and prompts are text anyone
// could have typed.
"use strict";

const T = window.__TAURI__;
const invoke = T.core.invoke;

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
const NEEDS = ["approval", "question", "waiting"];

// The filters, as `hatter ps --status` has them: "needs" is the three that
// are waiting on you.
const FILTERS = [
  ["needs", "Needs you", NEEDS],
  ["working", "Working", ["working"]],
  ["idle", "Idle", ["idle"]],
  ["snoozed", "Snoozed", ["snoozed"]],
  ["asleep", "Asleep", ["asleep"]],
  ["shell", "Shell", ["shell"]],
];

// macOS draws the window buttons inside the toolbar; the stylesheet makes room.
if (/Mac/.test((window.navigator && window.navigator.userAgent) || "")) document.body.classList.add("mac");

// Until the app answers: the defaults in src/settings.rs.
let settings = { refresh_seconds: 5, theme: "system", sort: "activity", expand: "auto",
                 filters: [], close_to_tray: true };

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

// How long ago, in the words `hatter ps` uses for idle.
function ago(secs) {
  if (secs < 60) return "just now";
  if (secs < 3600) return Math.floor(secs / 60) + "m ago";
  if (secs < 86400) return Math.floor(secs / 3600) + "h ago";
  return Math.floor(secs / 86400) + "d ago";
}

function allTabs(hat) {
  return hat.groups.flatMap(g => g.workspaces).concat(hat.ungrouped).flatMap(w => w.tabs);
}

// A hat's latest activity: the newest `active` of its tabs, or null.
function activity(hat) {
  let best = null;
  for (const t of allTabs(hat)) {
    if (typeof t.active === "number" && (best === null || t.active > best)) best = t.active;
  }
  return best;
}

// Hats newest activity first; hats with none after them; ties by name.
// "name" keeps the document's order, which is by name.
function byActivity(hats) {
  if (settings.sort !== "activity") return hats.slice();
  const name = (a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
  return hats.map(h => [h, activity(h)]).sort(([a, x], [b, y]) => {
    if (x === y) return name(a, b);
    if (x === null) return 1;
    if (y === null) return -1;
    return y - x;
  }).map(([h]) => h);
}

// While the pointer is over the tree the hats keep the order they had, so a
// refresh can't move another hat under a click. A hat that is new goes after
// them. Leaving the tree puts them in order again.
let pointerIn = false;
let shown = [];
function ordered(hats) {
  const fresh = byActivity(hats);
  if (!pointerIn || !shown.length) return (shown = fresh.map(h => h.name), fresh);
  const at = n => { const i = shown.indexOf(n); return i < 0 ? shown.length : i; };
  const kept = fresh.map((h, i) => [h, at(h.name), i]).sort((a, b) => a[1] - b[1] || a[2] - b[2]).map(x => x[0]);
  shown = kept.map(h => h.name);
  return kept;
}

// --- open and closed hats ----------------------------------------------------
// What the person opened or closed stays that way across refreshes. A hat
// nobody has touched follows the setting: with "auto", open when it is the
// only hat.
const opened = new Map();

function isOpen(hat, count) {
  if (opened.has(hat.name)) return opened.get(hat.name);
  if (settings.expand === "all") return true;
  if (settings.expand === "none") return false;
  return count === 1;
}

function statusPill(s, words, cls) {
  const p = el("span", "pill " + cls);
  const m = el("span", "mark", s);
  m.setAttribute("aria-hidden", "true");
  p.append(m, el("span", null, words));
  return p;
}

// The "⋯" button on a hat, group, workspace or tab: its actions, from
// actions.js, in a dialog. What each button acts on is kept here, by the
// button's data-act, and rebuilt with the tree.
const targets = new Map();
let nextTarget = 0;
function moreButton(what, choices) {
  const b = el("button", "more icon-button");
  b.type = "button";
  b.dataset.act = String(++nextTarget);
  b.setAttribute("aria-label", "Actions for " + what);
  b.title = "Actions";
  const dots = el("span", "dots", "⋯");
  dots.setAttribute("aria-hidden", "true");
  b.append(dots);
  targets.set(b.dataset.act, [what, choices]);
  return b;
}
const acts = () => window.HatterActions;

// The clock beside a hat, workspace or tab: its own history, on the Health
// tab. History is kept on this computer, so a hat that does not answer has
// one too.
function historyButton(what, scope) {
  const b = el("button", "hist icon-button");
  b.type = "button";
  b.setAttribute("aria-label", "History of " + what);
  b.title = "History";
  b.dataset.scope = JSON.stringify(scope);
  b.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="8"/><path d="M12 8v4l3 2"/></svg>';
  return b;
}
// Acting on a hat's tree needs its server: not for a saved layout.
const canAct = hat => hat.live && hat.reachable && acts();

// The queue, from the app (src/queue.rs): only its head matters here.
let queue = null;
function isNext(a) {
  const head = queue && !queue.stale && queue.queue && queue.queue[0];
  return !!(head && a && a.session_id && head.session_id === a.session_id);
}
const WARMTH = () => window.HatterWarmth;
const sinceRead = () => Math.max(0, Math.floor((Date.now() - fetchedAt) / 1000));

function tabRow(hat, ws, tab) {
  const li = el("li", "tab");
  const a = tab.agent;
  const next = isNext(a);
  const s = statusOf(tab);
  const st = s ? STATUS[s] : ["·", a ? a.status : "saved", "quiet"];
  li.append(statusPill(st[0], st[1], st[2]));
  const label = (tab.title || "untitled tab") + ", " + st[1] + (tab.pinned ? ", pinned" : "") +
    (next ? ", next up" : "") + ", in " + ws.name + " on " + hat.name;
  const name = el("span", "tab-name");
  if (canGo(hat, tab)) {
    const b = el("button", "go nav title", tab.title || "(untitled)");
    b.type = "button";
    b.dataset.key = hat.name + "|" + tab.window_id;
    b.dataset.hat = hat.name;
    b.dataset.window = tab.window_id;
    b.dataset.title = tab.title || "untitled tab";
    b.setAttribute("aria-label", "Go to " + label);
    name.append(b);
  } else {
    // A list item has a role, so a screen reader reads its label.
    li.setAttribute("aria-label", label);
    name.append(el("span", "title", tab.title || "(untitled)"));
  }
  if (tab.pinned) name.append(el("span", "tag", "pinned"));
  if (next) name.append(el("span", "tag next-up", "next up"));
  li.append(name);
  const bits = [];
  if (tab.snoozed) bits.push("wakes " + when(tab.snoozed.until));
  if (tab.hibernated) bits.push("hibernated since " + when(tab.hibernated.since));
  if (a && a.model !== "-") bits.push(a.model);
  if (a && a.ctx !== "-") bits.push(a.ctx + " ctx");
  if (a && a.idle !== "-") bits.push("idle " + a.idle);
  li.append(el("span", "meta", bits.join(" · ")));
  const tail = el("span", "row-buttons");
  if (tab.title) tail.append(historyButton((tab.title) + " in " + ws.name, { hat: hat.name, workspace: ws.name, tab: tab.title }));
  if (canAct(hat)) tail.append(moreButton((tab.title || "untitled tab") + " in " + ws.name, () => acts().forTab(hat, ws, tab)));
  li.append(tail);
  const warmth = a && WARMTH() ? WARMTH().tabWarmth(a.cache, sinceRead()) : null;
  const prompt = a && a.last_prompt && a.last_prompt !== "-";
  if (prompt) li.append(el("div", "prompt" + (warmth ? " short" : ""), a.last_prompt));
  if (warmth) {
    if (a.cache.state === "cold") li.classList.add("cold");
    li.append(warmth);
  }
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
  head.append(historyButton("workspace " + ws.name, { hat: hat.name, workspace: ws.name }));
  if (canAct(hat)) head.append(moreButton("workspace " + ws.name, () => acts().forWorkspace(hat, ws)));
  li.append(head);
  const ul = el("ul", "tabs");
  tabs.forEach(t => ul.append(tabRow(hat, ws, t)));
  if (!tabs.length) ul.append(el("li", "empty", "no tabs"));
  li.append(ul);
  return li;
}

function groupBlock(hat, group, name, workspaces, color, on) {
  const items = workspaces.map(w => workspaceBlock(hat, w, on)).filter(Boolean);
  if (!items.length) return null;
  const sec = el("section", "group");
  if (color) sec.style.setProperty("--group-color", color);
  const h3 = el("h3", "group-head");
  h3.append(el("span", null, name));
  if (group && group.name !== "Unassigned" && canAct(hat)) h3.append(moreButton("group " + name, () => acts().forGroup(hat, group)));
  sec.append(h3);
  const ul = el("ul", "workspaces");
  items.forEach(i => ul.append(i));
  sec.append(ul);
  return sec;
}

// What a closed hat says about itself: what needs you, what is working, and
// how many tabs there are, so a closed hat is still worth reading.
function summary(hat) {
  const tabs = allTabs(hat);
  const count = ss => tabs.filter(t => ss.includes(statusOf(t))).length;
  const out = el("span", "summary");
  const needs = count(NEEDS);
  const working = count(["working"]);
  if (needs) out.append(statusPill("!", needs + " need" + (needs === 1 ? "s" : "") + " you", "attn"));
  if (working) out.append(statusPill("…", working + " working", "work"));
  out.append(el("span", "count", tabs.length + (tabs.length === 1 ? " tab" : " tabs")));
  return out;
}

function hatBlock(hat, on, open, now) {
  const sec = el("section", "hat" + (hat.live ? "" : " stale") + (open ? " open" : ""));
  sec.setAttribute("aria-label", "hat " + hat.name);
  if (hat.color) sec.style.setProperty("--hat-color", hat.color);
  const head = el("h2", "hat-head");
  const toggle = el("button", "hat-toggle nav");
  toggle.type = "button";
  toggle.dataset.key = "hat|" + hat.name;
  toggle.dataset.hat = hat.name;
  toggle.setAttribute("aria-expanded", open ? "true" : "false");
  toggle.append(el("span", "chevron"), el("span", "dot"));
  const who = el("span", "who");
  who.append(el("span", "hat-name", hat.name));
  if (hat.ssh) who.append(el("span", "hat-ssh", hat.ssh));
  toggle.append(who);
  toggle.append(summary(hat));
  if (!hat.reachable) toggle.append(statusPill("✗", "unreachable", "attn"));
  const last = activity(hat);
  toggle.append(el("span", "ago", last === null ? "no activity" : "active " + ago(Math.max(0, now - last))));
  head.append(toggle);
  head.append(historyButton("hat " + hat.name, { hat: hat.name }));
  if (acts()) head.append(moreButton("hat " + hat.name, () => acts().forHat(hat)));
  sec.append(head);
  if (!open) return sec;
  const body = el("div", "hat-body");
  if (!hat.live) {
    body.append(el("p", "note warn",
      "Showing the saved layout" + (hat.why ? " (" + hat.why + ")" : "") + ". It may be out of date."));
  }
  const blocks = hat.groups.map(g => groupBlock(hat, g, g.name, g.workspaces, g.color, on))
    .concat([groupBlock(hat, null, "Not in a group", hat.ungrouped, null, on)])
    .filter(Boolean);
  if (!blocks.length) body.append(el("p", "note", on.size ? "No tabs match the filters." : "No workspaces."));
  blocks.forEach(b => body.append(b));
  sec.append(body);
  return sec;
}

// --- filters ------------------------------------------------------------------
const on = new Set();
const counts = {};
const boxes = {};
const filterBox = document.getElementById("filters");
FILTERS.forEach(([key, name]) => {
  const label = el("label", "chip");
  const box = el("input");
  box.type = "checkbox";
  box.value = key;
  box.addEventListener("change", () => {
    if (box.checked) on.add(key); else on.delete(key);
    render();
  });
  boxes[key] = box;
  counts[key] = el("span", "count");
  label.append(box, el("span", null, name), counts[key]);
  filterBox.append(label);
});

function setFilters(keys) {
  on.clear();
  FILTERS.forEach(([key]) => {
    boxes[key].checked = keys.includes(key);
    if (boxes[key].checked) on.add(key);
  });
}

// Counts follow the hat picker: they say what ticking a box would show.
function updateCounts() {
  const tabs = doc.hats.filter(h => !onlyHat || h.name === onlyHat).flatMap(allTabs);
  FILTERS.forEach(([key, , ss]) => {
    counts[key].textContent = String(tabs.filter(t => ss.includes(statusOf(t))).length);
  });
}

// --- the tree, keeping focus across refreshes --------------------------------
const tree = document.getElementById("tree");
const statusLine = document.getElementById("status");
const updated = document.getElementById("updated");
let doc = null;

const navs = () => [...tree.querySelectorAll("button.nav")];

// --- layout: the tree or the list (#417), and one hat or all ---------------------
// Remembered on this computer across restarts: the layout, the hat picked,
// and the list's sort. Not settings: they are what the window shows now.
const store = (() => { try { return window.localStorage || null; } catch (e) { return null; } })();
function remembered(key, ok, dflt) {
  try { const v = store && store.getItem("hatter." + key); return v !== null && v !== undefined && ok(v) ? v : dflt; }
  catch (e) { return dflt; }
}
function remember(key, v) { try { if (store) store.setItem("hatter." + key, v); } catch (e) { /* not kept */ } }

const LIST = () => window.HatterList;
let layout = remembered("layout", v => v === "tree" || v === "list", "tree");
let onlyHat = remembered("hat", v => typeof v === "string", "");
let sortKey = remembered("sort", v => !LIST() || LIST().KEYS.includes(v), "expiry");
let sortDir = remembered("dir", v => v === "asc" || v === "desc", "desc");
let fetchedAt = Date.now();   // when the document was read, for the countdown
let ticker = null;
let listShown = [];           // the row keys in the order last drawn

const hatPick = document.getElementById("hat-pick");
const layoutButtons = { tree: document.getElementById("layout-tree"), list: document.getElementById("layout-list") };

function setLayout(v) {
  layout = v;
  remember("layout", v);
  for (const k of Object.keys(layoutButtons)) layoutButtons[k].setAttribute("aria-pressed", k === v ? "true" : "false");
  listShown = [];
  render();
}
for (const k of Object.keys(layoutButtons)) layoutButtons[k].addEventListener("click", () => setLayout(k));
for (const k of Object.keys(layoutButtons)) layoutButtons[k].setAttribute("aria-pressed", k === layout ? "true" : "false");

// The picker lists every hat in the document, by name. A picked hat that
// is gone stays picked, and says so, rather than quietly showing all.
function updateHatPick() {
  const names = doc.hats.map(h => h.name).sort();
  if (onlyHat && !names.includes(onlyHat)) names.push(onlyHat);
  const want = [""].concat(names);
  const have = [...hatPick.querySelectorAll("option")].map(o => o.value);
  if (want.join("\n") !== have.join("\n")) {
    hatPick.replaceChildren(...want.map(n => {
      const o = el("option", null, n || "All hats");
      o.value = n;
      return o;
    }));
  }
  hatPick.value = onlyHat;
}
hatPick.addEventListener("change", () => {
  onlyHat = hatPick.value || "";
  remember("hat", onlyHat);
  listShown = [];
  render();
});

// The seconds a row's expiry stands at now: the document's figure, less
// the time since it was read.
function expiryNow(rel) {
  return rel - Math.floor((Date.now() - fetchedAt) / 1000);
}

function expiryCell(r) {
  const td = el("td", "exp");
  const words = el("span", "exp-words");
  if (r.expiry !== null) words.dataset.rel = String(r.expiry);
  if (r.compacts !== null) words.dataset.compacts = String(r.compacts);
  fillExpiry(words, r.cache);
  td.append(words);
  return td;
}

function fillExpiry(span, cache) {
  const L = LIST();
  const rel = span.dataset.rel === undefined ? null : expiryNow(Number(span.dataset.rel));
  const [words, cls, why] = L.expiryWords(rel, cache);
  span.className = "exp-words " + cls;
  span.textContent = words;
  if (why) span.title = why;
  if (span.dataset.compacts !== undefined) {
    const c = expiryNow(Number(span.dataset.compacts));
    if (c > 0) span.append(el("span", "exp-note", "compacts in " + L.span(c)));
  }
}

// Every few seconds the countdowns move; the rows and focus stay put.
function tick() {
  clearTimeout(ticker);
  ticker = null;
  if (view !== "hats" || document.hidden) return;
  if (layout !== "list") {
    // The tree's countdowns, when it has any.
    if (!WARMTH() || !tree.querySelectorAll("span.left").length) return;
    WARMTH().tick(tree, sinceRead());
    ticker = setTimeout(tick, 5000);
    return;
  }
  for (const s of tree.querySelectorAll("span.exp-words")) if (s.dataset.rel !== undefined) fillExpiry(s, null);
  ticker = setTimeout(tick, 5000);
}

function sortHeader(key, name) {
  const th = el("th");
  th.setAttribute("scope", "col");
  const b = el("button", "sort", name);
  b.type = "button";
  b.dataset.sort = key;
  if (key === sortKey) {
    th.setAttribute("aria-sort", sortDir === "asc" ? "ascending" : "descending");
    const m = el("span", "sort-mark", sortDir === "asc" ? "▲" : "▼");
    m.setAttribute("aria-hidden", "true");
    b.append(m);
  }
  th.append(b);
  return th;
}

function listRow(r, now) {
  const tr = el("tr", "row");
  const s = statusOf(r.tab);
  const st = s ? STATUS[s] : ["·", r.status || "saved", "quiet"];
  tr.dataset.key = r.key;
  tr.tabIndex = -1;
  const go = canGo(r.hat, r.tab);
  const title = r.tab.title || "untitled tab";
  tr.dataset.title = title;
  if (go) {
    tr.dataset.hat = r.hat.name;
    tr.dataset.window = r.tab.window_id;
    tr.classList.add("can-go");
  }
  // The cache's words are in their own cell, which the countdown updates;
  // a label would go stale between refreshes.
  tr.setAttribute("aria-label", title + ", " + st[1] + ", in " + r.ws.name + " on " + r.hat.name +
    (go ? "; double-click or Enter to go there" : ""));
  const pill = el("td");
  pill.append(statusPill(st[0], st[1], st[2]));
  const hat = el("td", "hat-cell");
  const dot = el("span", "dot");
  if (r.hat.color) dot.style.setProperty("--hat-color", r.hat.color);
  hat.append(dot, el("span", null, r.hat.name));
  const tab = el("td", "tab-cell");
  tab.append(el("span", "title", r.tab.title || "(untitled)"));
  if (r.tab.pinned) tab.append(el("span", "tag", "pinned"));
  tr.append(pill, hat, el("td", "muted", r.group), el("td", "mono", r.ws.name), tab,
    el("td", "muted", r.model), el("td", "num", r.ctxText),
    el("td", "num", r.active === null ? "" : ago(Math.max(0, now - r.active))), expiryCell(r));
  return tr;
}

// While the pointer is over the list its rows keep their places, as the
// tree's hats do, so a refresh can't move another row under a double-click.
// A new row goes last. Leaving the list, or a new sort, sorts again.
function listOrder(rows) {
  const fresh = LIST().sorted(rows, sortKey, sortDir);
  if (!pointerIn || !listShown.length) { listShown = fresh.map(r => r.key); return fresh; }
  const at = k => { const i = listShown.indexOf(k); return i < 0 ? listShown.length : i; };
  const kept = fresh.map((r, i) => [r, at(r.key), i]).sort((a, b) => a[1] - b[1] || a[2] - b[2]).map(x => x[0]);
  listShown = kept.map(r => r.key);
  return kept;
}

const listRows = () => [...tree.querySelectorAll("tr.row")];

function renderList() {
  const before = listRows();
  const active = document.activeElement;
  const focused = before.includes(active) ? active.dataset.key : undefined;
  const at = before.indexOf(active);
  const heading = active && active.tagName === "BUTTON" && active.classList.contains("sort")
    ? active.dataset.sort : undefined;
  const all = LIST().rows(doc, t => tabMatches(t, on), onlyHat);
  const now = doc.generated || Math.floor(Date.now() / 1000);
  if (!all.length) {
    tree.replaceChildren(el("p", "note", !doc.hats.length ? "No hats are configured." :
      on.size ? "No tabs match the filters." : onlyHat ? "No tabs on " + onlyHat + "." : "No tabs."));
  } else {
    const table = el("table", "list-table");
    table.setAttribute("aria-label", "Tabs" + (onlyHat ? " on " + onlyHat : " on every hat"));
    const head = el("tr");
    LIST().COLUMNS.forEach(([key, name]) => head.append(sortHeader(key, name)));
    const thead = el("thead");
    thead.append(head);
    const body = el("tbody");
    listOrder(all).forEach(r => body.append(listRow(r, now)));
    table.append(thead, body);
    tree.replaceChildren(table);
  }
  // One row takes Tab at a time: the one focused, or the first.
  const rows = listRows();
  const next = focused === undefined ? null :
    rows.find(r => r.dataset.key === focused) || rows[Math.min(at, rows.length - 1)] || null;
  (next || rows[0] || { }).tabIndex = 0;
  if (next) next.focus({ preventScroll: true });
  else if (focused !== undefined) tree.focus({ preventScroll: true });
  if (heading !== undefined) {
    const b = [...tree.querySelectorAll("button.sort")].find(x => x.dataset.sort === heading);
    if (b) b.focus({ preventScroll: true }); else tree.focus({ preventScroll: true });
  }
  tick();
}

function focusRow(row) {
  for (const r of listRows()) r.tabIndex = r === row ? 0 : -1;
  row.focus();
}

function goRow(row) {
  if (row.dataset.window) goTo(row.dataset.hat, row.dataset.window, row.dataset.title);
  else statusLine.textContent = "There is no running tab to go to for " + row.dataset.title + ".";
}

function sortBy(key) {
  const col = LIST().COLUMNS.find(c => c[0] === key);
  if (!col) return;
  if (key === sortKey) sortDir = sortDir === "asc" ? "desc" : "asc";
  else { sortKey = key; sortDir = col[3]; }
  remember("sort", sortKey);
  remember("dir", sortDir);
  listShown = [];
  render();
}

function render() {
  if (!doc) return;
  targets.clear();
  updateHatPick();
  updateCounts();
  if (layout === "list" && window.HatterList) { renderList(); return; }
  clearTimeout(ticker); ticker = null;
  const before = navs();
  const active = document.activeElement;
  const at = before.indexOf(active);
  const focused = at >= 0 ? active.dataset.key : undefined;
  const hats = doc.hats.filter(h => !onlyHat || h.name === onlyHat);
  if (!doc.hats.length) {
    tree.replaceChildren(el("p", "note", "No hats are configured."));
  } else if (!hats.length) {
    tree.replaceChildren(el("p", "note", "No hat is called " + onlyHat + "."));
  } else {
    const n = hats.length;
    const now = doc.generated || Math.floor(Date.now() / 1000);
    tree.replaceChildren(...ordered(hats).map(h => hatBlock(h, on, isOpen(h, n), now)));
  }
  tick();
  if (focused === undefined) return;
  // The same control if it is still there; else the one now in its place,
  // or the last; else the tree itself, so focus is never dropped.
  const now = navs();
  const next = now.find(b => b.dataset.key === focused) || now[Math.min(at, now.length - 1)];
  if (next) next.focus({ preventScroll: true }); else tree.focus({ preventScroll: true });
}

tree.addEventListener("mouseenter", () => { pointerIn = true; });
tree.addEventListener("mouseleave", () => { pointerIn = false; render(); });

function toggleHat(name, open) {
  opened.set(name, open);
  render();
}

// Up and down move between hats and the tabs that can be gone to; Home and
// End go to the first and last. On a hat, Right opens it and Left closes it,
// as in a tree; on a tab, Left goes up to its hat.
tree.addEventListener("keydown", e => {
  const t = e.target;
  if (t.classList && t.classList.contains("row")) { listKey(e, t); return; }
  if (!t.classList || !t.classList.contains("nav")) return;
  const all = navs();
  const i = all.indexOf(t);
  let j = null;
  if (e.key === "ArrowDown") j = Math.min(i + 1, all.length - 1);
  else if (e.key === "ArrowUp") j = Math.max(i - 1, 0);
  else if (e.key === "Home") j = 0;
  else if (e.key === "End") j = all.length - 1;
  else if (t.classList.contains("hat-toggle") && (e.key === "ArrowRight" || e.key === "ArrowLeft")) {
    e.preventDefault();
    const want = e.key === "ArrowRight";
    if ((t.getAttribute("aria-expanded") === "true") !== want) toggleHat(t.dataset.hat, want);
    return;
  } else if (e.key === "ArrowLeft") {
    const h = all.find(b => b.dataset.key === "hat|" + t.dataset.hat);
    if (h) { e.preventDefault(); h.focus(); }
    return;
  }
  if (j === null) return;
  e.preventDefault();
  all[j].focus();
});

// The list's rows: Up and Down, Home and End move; Enter or Space goes
// to the tab, as a double-click does.
function listKey(e, row) {
  const all = listRows();
  const i = all.indexOf(row);
  let j = null;
  if (e.key === "ArrowDown") j = Math.min(i + 1, all.length - 1);
  else if (e.key === "ArrowUp") j = Math.max(i - 1, 0);
  else if (e.key === "Home") j = 0;
  else if (e.key === "End") j = all.length - 1;
  else if (e.key === "Enter" || e.key === " ") { e.preventDefault(); goRow(row); return; }
  if (j === null) return;
  e.preventDefault();
  focusRow(all[j]);
}

tree.addEventListener("dblclick", e => {
  const row = e.target.closest && e.target.closest("tr.row");
  if (row) goRow(row);
});

tree.addEventListener("click", async e => {
  const sb = e.target.closest && e.target.closest("button.sort");
  if (sb) { sortBy(sb.dataset.sort); return; }
  const row = e.target.closest && e.target.closest("tr.row");
  if (row) { focusRow(row); return; }
  const hb = e.target.closest && e.target.closest("button.hist");
  if (hb) {
    showView("health", JSON.parse(hb.dataset.scope));
    return;
  }
  const m = e.target.closest && e.target.closest("button.more");
  if (m) {
    const t = targets.get(m.dataset.act);
    if (t) acts().open("Actions for " + t[0], t[1](), refreshView, m);
    return;
  }
  const h = e.target.closest && e.target.closest("button.hat-toggle");
  if (h) {
    toggleHat(h.dataset.hat, h.getAttribute("aria-expanded") !== "true");
    return;
  }
  const b = e.target.closest && e.target.closest("button.go");
  if (!b) return;
  goTo(b.dataset.hat, b.dataset.window, b.dataset.title);
});

async function goTo(hat, window, title) {
  const name = title + " on " + hat;
  readFailed = false;
  statusLine.textContent = "Going to " + name + "…";
  try {
    await invoke("goto", { hat, window });
    statusLine.textContent = "Went to " + name + ".";
  } catch (err) {
    statusLine.textContent = "Could not go there: " + err;
  }
}

// --- refresh -------------------------------------------------------------------
// One run of hatter at a time. A refresh asked for while one is running
// waits for it, then runs once more. No runs while the window is hidden:
// each run reaches every hat over ssh.
let timer = null;
let running = false;
let again = false;
let readFailed = false;   // the status line holds a failure to read hatter
let lastMs = 0;

// Which view shows: the hats, or the credentials. The tree is not read
// while the credentials show, since each read reaches every hat.
let view = "hats";

function schedule(ms) {
  clearTimeout(timer);
  timer = document.hidden || view !== "hats" ? null : setTimeout(refresh, ms);
}

// The wait after a run: the setting, and never less than five times what
// hatter took, so the app spends no more than a fifth of its time on it.
function nextWait() {
  return Math.max(settings.refresh_seconds * 1000, lastMs * 5);
}

async function refresh() {
  clearTimeout(timer);
  timer = null;
  if (running) { again = true; return; }
  running = true;
  let wait;
  try {
    const r = await invoke("state");
    doc = r.doc;
    lastMs = r.ms;
    // The hats' clocks were read during the run: count from its start, so
    // a countdown is never longer than the truth.
    fetchedAt = Date.now() - r.ms;
    render();
    updated.textContent = "Updated " + new Date().toLocaleTimeString() +
      " · hatter took " + (r.ms / 1000).toFixed(1) + "s";
    // A read that works again clears its old error, and nothing else.
    if (readFailed) { statusLine.textContent = ""; readFailed = false; }
    wait = nextWait();
  } catch (e) {
    statusLine.textContent = "Could not read hatter: " + e;
    readFailed = true;
    wait = Math.max(15000, nextWait());
  }
  running = false;
  if (again) { again = false; refresh(); } else { schedule(wait); }
}

function applySettings(s) {
  const changed = s.refresh_seconds !== settings.refresh_seconds;
  settings = s;
  render();
  if (changed && !running && timer !== null) schedule(nextWait());
}

// Refresh reads whichever view is showing.
function refreshView() {
  if (view === "creds") window.HatterCreds.refresh();
  else if (view === "health") window.HatterHealth.refresh();
  else refresh();
}

const tabs = { hats: document.getElementById("tab-hats"), creds: document.getElementById("tab-creds"),
               health: document.getElementById("tab-health") };
const panels = { hats: document.getElementById("view-hats"), creds: document.getElementById("creds"),
                 health: document.getElementById("health") };
const order = ["hats", "creds", "health"];

// scope: a hat, workspace or tab to show the history of (Health only).
function showView(v, scope) {
  if (v === view) {
    if (v === "health" && scope) window.HatterHealth.show(scope);
    return;
  }
  view = v;
  for (const k of Object.keys(tabs)) {
    tabs[k].setAttribute("aria-selected", k === v ? "true" : "false");
    tabs[k].tabIndex = k === v ? 0 : -1;
    panels[k].hidden = k !== v;
  }
  clearTimeout(ticker); ticker = null;
  if (v === "creds") {
    clearTimeout(timer); timer = null;
    window.HatterCreds.show();
  } else if (v === "health") {
    clearTimeout(timer); timer = null;
    window.HatterHealth.show(scope);
  } else {
    tick();
    refresh();
  }
}

tabs.hats.addEventListener("click", () => showView("hats"));
tabs.creds.addEventListener("click", () => showView("creds"));
tabs.health.addEventListener("click", () => showView("health"));
// Left and Right move between the tabs, as a tab list does, round the ends.
for (const k of Object.keys(tabs)) {
  tabs[k].addEventListener("keydown", e => {
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
    e.preventDefault();
    const i = order.indexOf(k) + (e.key === "ArrowRight" ? 1 : -1);
    const other = order[(i + order.length) % order.length];
    showView(other);
    tabs[other].focus();
  });
}

document.getElementById("refresh").addEventListener("click", refreshView);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) { clearTimeout(timer); timer = null; clearTimeout(ticker); ticker = null; }
  else if (view === "hats") { tick(); refresh(); }
});

// The settings dialog in this window; the Settings window has the same form.
const dialog = document.getElementById("settings-dialog");
document.getElementById("open-settings").addEventListener("click", () => {
  if (dialog.showModal) dialog.showModal();
});
document.getElementById("close-settings").addEventListener("click", () => {
  if (dialog.close) dialog.close();
});

if (T.event) {
  T.event.listen("settings", e => applySettings(e.payload));
  T.event.listen("refresh", () => refreshView());
  T.event.listen("queue", e => takeQueue(e.payload));
  T.event.listen("queue_step", e => { if (e.payload.to === "main") document.getElementById("queue-live").textContent = e.payload.text; });
}

// Drawn again only when another session is next up: the app sends the
// queue on every read of it.
function takeQueue(q) {
  const head = x => (x && !x.stale && x.queue && x.queue[0] ? x.queue[0].session_id : null);
  const moved = head(q) !== head(queue);
  queue = q;
  if (moved) render();
}

// Settings first, so the first tree is drawn with them; a failure to read
// them leaves the defaults.
invoke("get_settings").then(r => {
  settings = r.settings;
  setFilters(settings.filters);
  if (r.problem) statusLine.textContent = r.problem;
}, () => {}).then(refresh);
if (WARMTH()) invoke("queue").then(takeQueue, () => {});
