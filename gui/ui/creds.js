// The Credentials tab: every login on this machine with its usage windows
// (`hatter creds list --json`), and each hat's token state (`hatter creds
// status --json`). Both documents are docs/creds-json.md. Neither holds a
// token. They are read when the tab is shown and on Refresh, never on a
// timer: the list asks each login's usage, and the status asks every hat
// over ssh.
"use strict";

window.HatterCreds = (function () {
  const invoke = window.__TAURI__.core.invoke;
  const host = document.getElementById("creds");

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }

  // Each state as a mark, a word and a colour class; the mark and the word
  // carry the meaning, as in the tree.
  const HEALTH = {
    ok: ["●", "ok", "work"],
    low: ["◐", "low", "wait"],
    spent: ["○", "spent", "attn"],
    unknown: ["?", "unknown", "quiet"],
  };
  const TOKEN = {
    ok: ["✓", "token ok", "work"],
    stale: ["↻", "refreshes on next run", "quiet"],
    dead: ["✗", "dead: push again", "attn"],
    none: ["–", "no login", "quiet"],
    api_key: ["k", "API key", "quiet"],
    unreadable: ["?", "unreadable", "attn"],
    no_answer: ["?", "no answer: provision", "attn"],
    old: ["!", "hat-creds too old: provision", "wait"],
  };

  function pill([mark, word, cls]) {
    const p = el("span", "pill " + cls);
    const m = el("span", "mark", mark);
    m.setAttribute("aria-hidden", "true");
    p.append(m, el("span", null, word));
    return p;
  }

  function dur(s) {
    if (s === null || s === undefined) return "";
    if (s < 60) return "now";
    if (s < 3600) return Math.round(s / 60) + "m";
    if (s < 86400) return Math.round(s / 3600) + "h";
    return Math.round(s / 86400) + "d";
  }

  // One usage window: a bar of what is left, the percent and the time to
  // reset, or the word for a window with no reading.
  function windowCell(name, w) {
    const c = el("div", "window");
    c.append(el("span", "window-name", name));
    if (w.left === null) {
      const words = { none: "none", unknown: "unknown", on_hat: "on a hat, not read here" };
      c.append(el("span", "muted", words[w.state] || w.state));
      return c;
    }
    const bar = el("span", "bar " + (HEALTH[w.state] || HEALTH.unknown)[2]);
    bar.setAttribute("role", "img");
    bar.setAttribute("aria-label", name + " window: " + w.left + "% left, " + w.state);
    const fill = el("span", "fill");
    fill.style.setProperty("width", Math.max(0, Math.min(100, w.left)) + "%");
    bar.append(fill);
    c.append(bar, el("span", "pct", w.left + "%"));
    // The level in a word when it is not ok, so the colour is never alone.
    if (w.state !== "ok") c.append(el("span", "level " + (HEALTH[w.state] || HEALTH.unknown)[2], w.state));
    if (w.resets_in !== null) c.append(el("span", "muted", "resets in " + dur(w.resets_in)));
    return c;
  }

  function loginRow(l) {
    const tr = el("tr");
    const td = el("th");
    td.setAttribute("scope", "row");
    const who = el("div", "login");
    td.append(who);
    who.append(el("span", "letter", l.letter));
    const name = el("div", "login-name");
    name.append(el("span", "email", l.email));
    const sub = [l.agent === "codex" ? "Codex (" + l.slot + ")" : "Claude", l.role, l.label].filter(Boolean);
    name.append(el("span", "muted", sub.join(" · ")));
    who.append(name);
    tr.append(td);
    const h = el("td");
    h.append(pill(HEALTH[l.health] || HEALTH.unknown));
    if (l.best) h.append(el("span", "tag", "next"));
    if (l.active) h.append(el("span", "tag", "active here"));
    tr.append(h);
    const w = el("td");
    const ws = el("div", "windows");
    ws.append(windowCell("5h", l.windows.five_hour), windowCell("7d", l.windows.seven_day));
    w.append(ws);
    tr.append(w);
    tr.append(el("td", "muted", l.hats.length ? l.hats.join(", ") : "on no hat"));
    return tr;
  }

  function table(heads, rows, label) {
    const t = el("table", "creds-table");
    t.setAttribute("aria-label", label);
    const thead = el("thead");
    const hr = el("tr");
    heads.forEach(h => hr.append(el("th", null, h)));
    thead.append(hr);
    const tbody = el("tbody");
    rows.forEach(r => tbody.append(r));
    t.append(thead, tbody);
    return t;
  }

  let list = null;      // the last creds list --json
  let status = null;    // the last creds status --json, or null until asked
  let checking = false;
  let listing = false;
  let listMsg = "";     // a failure to read the logins
  let statusMsg = "";   // a failure to check the hats

  function tokenCell(hatStatus, agent) {
    const td = el("td");
    if (!hatStatus) { td.append(el("span", "muted", checking ? "checking…" : "not checked")); return td; }
    if (!hatStatus.reachable) {
      td.append(pill(["✗", "unreachable", "attn"]));
      if (hatStatus.why) td.append(el("span", "muted", hatStatus.why));
      return td;
    }
    const s = hatStatus[agent];
    if (!s) { td.append(el("span", "muted", "–")); return td; }
    td.append(pill(TOKEN[s.state] || ["?", s.state, "quiet"]));
    if (s.state === "ok" && s.expires_in !== null) td.append(el("span", "muted", "for " + dur(s.expires_in)));
    // Which file the hat read (#367): it moves with CLAUDE_CONFIG_DIR.
    if (s.path) td.title = "Read from " + s.path;
    return td;
  }

  function hatRow(h) {
    const tr = el("tr");
    const name = el("th");
    name.setAttribute("scope", "row");
    const n = el("div", "login-name");
    n.append(el("span", "email", h.name));
    if (h.ssh) n.append(el("span", "muted mono", h.ssh));
    name.append(n);
    tr.append(name);
    const st = status && status.hats.find(x => x.name === h.name);
    const claude = el("td");
    claude.append(el("div", null, h.claude ? h.claude.email : "nothing pushed"));
    tr.append(claude);
    tr.append(tokenCell(st, "claude"));
    const codex = el("td");
    codex.append(el("div", null, h.codex ? h.codex.email + (h.codex.home ? " (" + h.codex.home + ")" : "") : "nothing pushed"));
    tr.append(codex);
    tr.append(tokenCell(st, "codex"));
    // Push or clear a login on this hat: actions.js, in its dialog.
    const act = el("td");
    if (window.HatterActions) {
      const b = el("button", "more icon-button");
      b.type = "button";
      b.setAttribute("aria-label", "Actions for the logins on " + h.name);
      b.title = "Actions";
      const dots = el("span", "dots", "⋯");
      dots.setAttribute("aria-hidden", "true");
      b.append(dots);
      b.addEventListener("click", () => window.HatterActions.open("Logins on " + h.name,
        window.HatterActions.forCredsHat(h, list.logins), refresh, b));
      act.append(b);
    }
    tr.append(act);
    return tr;
  }

  function render() {
    const parts = [];
    [listMsg, statusMsg].filter(Boolean).forEach(m => parts.push(el("p", "note warn", m)));
    if (!list) {
      parts.push(el("p", "note", listing ? "Reading the logins…" : "No logins read yet."));
      host.replaceChildren(...parts);
      return;
    }
    const logins = el("section", "card");
    const lh = el("div", "card-head");
    lh.append(el("h2", null, "Logins on this computer"));
    lh.append(el("span", "muted", list.logins.length + (list.logins.length === 1 ? " login" : " logins")));
    logins.append(lh);
    if (!list.cswap) logins.append(el("p", "note", "cswap is not installed, so no Claude logins are listed."));
    if (list.logins.length) {
      logins.append(table(["Login", "Health", "Usage left", "On hats"], list.logins.map(loginRow), "Logins"));
    } else {
      logins.append(el("p", "note", "No logins found."));
    }
    const hats = el("section", "card");
    const hh = el("div", "card-head");
    hh.append(el("h2", null, "Hats"));
    const check = el("button", "button", checking ? "Checking…" : "Check tokens");
    check.type = "button";
    check.id = "check-tokens";
    check.disabled = checking;
    check.addEventListener("click", checkHats);
    hh.append(el("span", "spacer"));
    if (status) hh.append(el("span", "muted", "checked " + new Date(status.generated * 1000).toLocaleTimeString()));
    hh.append(check);
    hats.append(hh);
    hats.append(table(["Hat", "Claude login", "Claude token", "Codex login", "Codex token", ""],
      list.hats.map(hatRow), "Hats and their logins"));
    parts.push(logins, hats);
    host.replaceChildren(...parts);
  }

  async function readList() {
    if (listing) return;
    listing = true;
    render();
    try {
      list = await invoke("creds");
      listMsg = "";
    } catch (e) {
      listMsg = "Could not read the logins: " + e;
    }
    listing = false;
    render();
  }

  async function checkHats() {
    if (checking) return;
    checking = true;
    render();
    try {
      status = await invoke("creds_status");
      statusMsg = "";
    } catch (e) {
      statusMsg = "Could not check the hats: " + e;
    }
    checking = false;
    render();
  }

  // Shown: read the list, and check the hats the first time.
  function show() {
    readList();
    if (!status) checkHats();
  }

  function refresh() {
    readList();
    checkHats();
  }

  return { show, refresh };
})();
