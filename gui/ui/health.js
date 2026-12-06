// The Health tab (#216): whether the watcher and the autosave timer are
// running and what each last did (`hatter autosave status --json`), each
// problem with the command that fixes it, and the history (`hatter history
// --json`), filtered to a hat, workspace or tab. Both documents are local:
// neither reaches a server. They are read when the tab is shown, on Refresh,
// and when a filter changes, never on a timer. docs/gui.md says what each
// field means.
"use strict";

window.HatterHealth = (function () {
  const invoke = window.__TAURI__.core.invoke;
  const host = document.getElementById("health");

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

  // How long ago an epoch was, against the document's own clock.
  function ago(then, now) {
    if (then === null || then === undefined) return "never";
    const s = Math.max(0, now - then);
    if (s < 60) return "just now";
    if (s < 3600) return Math.floor(s / 60) + "m ago";
    if (s < 86400) return Math.floor(s / 3600) + "h ago";
    return Math.floor(s / 86400) + "d ago";
  }

  function stamp(ts) {
    const d = new Date(ts * 1000);
    const p = n => String(n).padStart(2, "0");
    return d.getFullYear() + "-" + p(d.getMonth() + 1) + "-" + p(d.getDate()) + " " +
      p(d.getHours()) + ":" + p(d.getMinutes()) + ":" + p(d.getSeconds());
  }

  // What to show, as `hatter history` takes it. "" for kind is everything
  // hatter did; cmux's own events are a choice of their own, since there
  // are many of them.
  const KINDS = [
    ["", "Everything hatter did"],
    ["closed", "Closed workspaces"],
    ["reattach", "Reattaches"],
    ["adopt", "New local workspaces"],
    ["wake", "Wakes"],
    ["stream,gap,watch", "The watcher's stream"],
    ["sync,heal,snapshot,backup", "Autosave"],
    ["cmux", "cmux events"],
  ];
  const SINCE = [["1h", "the last hour"], ["1d", "the last day"], ["3d", "3 days"], ["14d", "14 days"], ["", "all kept"]];
  const LIMIT = 300;

  let filter = { hat: "", workspace: "", tab: "", kind: "", since: "1d" };
  let health = null, healthMsg = "", reading = false;
  let rows = null, rowsMsg = "", listing = false, more = false;

  function args() {
    const f = { limit: LIMIT + 1 };
    for (const k of ["hat", "workspace", "tab", "since"]) if (filter[k]) f[k] = filter[k];
    f.kind = filter.kind || "watch,autosave";
    return f;
  }

  // --- health -----------------------------------------------------------------
  function part(title, state, facts) {
    const c = el("div", "health-part");
    const h = el("div", "health-title");
    h.append(el("h3", null, title), pill(state));
    c.append(h);
    const dl = el("dl", "facts");
    facts.filter(Boolean).forEach(([k, v]) => { dl.append(el("dt", null, k), el("dd", null, v)); });
    c.append(dl);
    return c;
  }

  function healthCard() {
    const card = el("section", "card");
    card.setAttribute("aria-label", "Health");
    const head = el("div", "card-head");
    head.append(el("h2", null, "Health"));
    if (health) head.append(el("span", "muted", "checked " + new Date(health.generated * 1000).toLocaleTimeString()));
    card.append(head);
    if (healthMsg) card.append(el("p", "note warn pad", healthMsg));
    if (!health) {
      card.append(el("p", "note pad", reading ? "Checking…" : "Not checked yet."));
      return card;
    }
    const now = health.generated;
    const w = health.watcher, t = health.timer;
    const parts = el("div", "health-parts");
    const wState = !w.installed ? ["✗", "not installed", "attn"]
      : !w.running ? ["✗", "stopped", "attn"] : ["●", "running", "work"];
    const la = w.last_action;
    parts.append(part("Watcher", wState, [
      w.running && w.pid ? ["Process", "pid " + w.pid] : null,
      ["Last event", ago(w.last_event, now)],
      ["Last action", la ? ago(Date.parse(la.time) / 1000, now) + ": " + (la.reason || la.kind) : "none recorded"],
    ]));
    const tState = !t.installed ? ["✗", "not installed", "attn"]
      : t.stale ? ["!", "stale", "attn"] : ["●", "running", "work"];
    const s = health.sync, b = health.backup;
    parts.append(part("Autosave timer", tState, [
      ["Last run", ago(t.last_run, now) + " (every " + t.interval + "s)"],
      ["Last sync", s ? s.state + ", " + ago(s.at, now) + (s.error ? ": " + s.error : "") : "none recorded"],
      ["Auto backup", !b ? "none yet" : b.state === "off" ? "off" : b.state + ", " + ago(b.at, now) + (b.detail ? ": " + b.detail : "")],
      ["Snapshots", health.snapshots.count + " of " + health.snapshots.keep],
    ]));
    card.append(parts);
    if (health.problems.length) {
      const ul = el("ul", "problems");
      ul.setAttribute("aria-label", "Problems");
      health.problems.forEach(p => {
        const li = el("li", "problem");
        li.append(pill(["!", "problem", "attn"]), el("span", null, p.what));
        const fix = el("span", "fix");
        fix.append(el("span", "muted", "Fix: "), el("code", null, p.fix));
        li.append(fix);
        ul.append(li);
      });
      card.append(ul);
    } else {
      card.append(el("p", "note pad", "No problems: the watcher and the timer are both running."));
    }
    return card;
  }

  // --- history ----------------------------------------------------------------
  function field(label, key, placeholder) {
    const l = el("label", "hist-field");
    l.append(el("span", "muted", label));
    const i = el("input");
    i.type = "search";
    i.value = filter[key];
    i.placeholder = placeholder;
    i.dataset.filter = key;
    i.addEventListener("change", () => { filter[key] = i.value.trim(); readRows(); });
    l.append(i);
    return l;
  }

  function choose(label, key, options) {
    const l = el("label", "hist-field");
    l.append(el("span", "muted", label));
    const s = el("select");
    s.dataset.filter = key;
    options.forEach(([v, name]) => {
      const o = el("option", null, name);
      o.value = v;
      if (v === filter[key]) o.selected = true;
      s.append(o);
    });
    s.addEventListener("change", () => { filter[key] = s.value; readRows(); });
    l.append(s);
    return l;
  }

  function outcome(r) {
    const o = r.outcome;
    if (!o) return el("span", "muted", "–");
    const bad = ["failed", "gave_up", "running", "missing", "incomplete", "unchecked", "unknown", "gap"];
    const good = ["ok", "ready", "ended", "done", "kept"];
    return pill([bad.includes(o) ? "!" : good.includes(o) ? "✓" : "·", o.replace("_", " "),
      bad.includes(o) ? "attn" : good.includes(o) ? "work" : "quiet"]);
  }

  function rowOf(r) {
    const tr = el("tr");
    const t = el("td", "mono nowrap", stamp(r.ts));
    tr.append(t);
    tr.append(el("td", "nowrap", r.source + " · " + r.kind));
    const where = [r.hat, r.workspace || r.workspace_id, r.tab || r.surface_id].filter(Boolean).join(" / ");
    tr.append(el("td", "mono nowrap", where || "–"));
    const o = el("td");
    o.append(outcome(r));
    tr.append(o);
    tr.append(el("td", "what", r.reason || ""));
    return tr;
  }

  function historyCard() {
    const card = el("section", "card");
    card.setAttribute("aria-label", "History");
    const head = el("div", "card-head");
    head.append(el("h2", null, "History"));
    head.append(el("span", "spacer"));
    if (filter.hat || filter.workspace || filter.tab) {
      const clear = el("button", "button", "Show every hat");
      clear.type = "button";
      clear.addEventListener("click", () => { filter.hat = filter.workspace = filter.tab = ""; render(); readRows(); });
      head.append(clear);
    }
    card.append(head);
    const bar = el("div", "hist-filters");
    bar.append(field("Hat", "hat", "any"), field("Workspace", "workspace", "any"), field("Tab", "tab", "any"),
      choose("Show", "kind", KINDS), choose("From", "since", SINCE));
    card.append(bar);
    if (rowsMsg) {
      card.append(el("p", "note warn pad", rowsMsg));
      return card;
    }
    if (rows === null) {
      card.append(el("p", "note pad", listing ? "Reading the history…" : "Not read yet."));
      return card;
    }
    if (!rows.length) {
      // An empty answer is an answer: say so plainly, not as a failure.
      const scope = [filter.hat && "hat " + filter.hat, filter.workspace && "workspace " + filter.workspace,
        filter.tab && "tab " + filter.tab].filter(Boolean).join(", ");
      const span = (SINCE.find(s => s[0] === filter.since) || SINCE[SINCE.length - 1])[1];
      card.append(el("p", "note pad empty-history",
        "Nothing happened" + (scope ? " for " + scope : "") + " in " + span + "."));
      return card;
    }
    const t = el("table", "creds-table history");
    t.setAttribute("aria-label", "History, newest first");
    const thead = el("thead");
    const hr = el("tr");
    ["Time", "What", "Where", "Outcome", "Details"].forEach(h => hr.append(el("th", null, h)));
    thead.append(hr);
    const tbody = el("tbody");
    rows.forEach(r => tbody.append(rowOf(r)));
    t.append(thead, tbody);
    card.append(t);
    if (more) card.append(el("p", "note pad", "Showing the newest " + LIMIT + ". Narrow the filters to see older rows."));
    return card;
  }

  function render() {
    const keep = document.activeElement && document.activeElement.dataset ? document.activeElement.dataset.filter : null;
    host.replaceChildren(healthCard(), historyCard());
    if (keep) {
      const again = host.querySelector('[data-filter="' + keep + '"]');
      if (again) again.focus();
    }
  }

  async function readHealth() {
    if (reading) return;
    reading = true;
    render();
    try {
      health = await invoke("health");
      healthMsg = "";
    } catch (e) {
      healthMsg = "Could not check the watcher and timer: " + e;
    }
    reading = false;
    render();
  }

  let asked = 0;
  async function readRows() {
    const mine = ++asked;
    listing = true;
    render();
    try {
      const doc = await invoke("history", { filters: args() });
      if (mine !== asked) return;      // a newer filter has asked since
      more = doc.rows.length > LIMIT;
      rows = doc.rows.slice(0, LIMIT);
      rowsMsg = "";
    } catch (e) {
      if (mine !== asked) return;
      rows = null;
      rowsMsg = "Could not read the history: " + e;
    }
    listing = false;
    render();
  }

  // Shown, optionally for one hat, workspace or tab (a tree row's history
  // link): read both.
  function show(scope) {
    if (scope) {
      filter.hat = scope.hat || "";
      filter.workspace = scope.workspace || "";
      filter.tab = scope.tab || "";
    }
    readHealth();
    readRows();
  }

  function refresh() {
    readHealth();
    readRows();
  }

  return { show, refresh, filter: () => Object.assign({}, filter) };
})();
