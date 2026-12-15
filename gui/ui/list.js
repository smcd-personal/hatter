// The Hats view's list layout (#417): every tab one row, in sortable
// columns, across every hat or one. The page (app.js) owns what is shown and
// when; this file turns `hatter state --json` into rows, sorts them, and
// draws the table. Every string from the document goes in with textContent.
"use strict";

(function () {
  // Status order for sorting: what needs you first, a saved tab last.
  const STATUS_ORDER = ["approval", "question", "waiting", "working", "idle", "snoozed", "asleep", "shell"];

  // A context size as `hatter ps` writes it ("142k", "1.2M") in tokens.
  function ctxTokens(a) {
    if (!a) return null;
    if (a.cache && typeof a.cache.ctx === "number") return a.cache.ctx;
    const m = /^([\d.]+)([kM]?)$/.exec(a.ctx || "");
    if (!m) return null;
    return Math.round(parseFloat(m[1]) * (m[2] === "M" ? 1e6 : m[2] === "k" ? 1e3 : 1));
  }

  // Seconds from the document's `now` to the prompt cache's expiry: positive
  // while warm, and past zero, how long ago it went cold. One number line,
  // so a session that just went cold sorts next to the ones about to.
  // A session compacted with no reply since lost its cache at the
  // compaction, though the compaction's own request renewed the expiry
  // (docs/state-json.md, Cache): it counts from the compaction. Null when
  // nothing is known.
  function expiry(cache) {
    if (!cache || typeof cache.now !== "number") return null;
    if (cache.state === "unknown") return null;
    if (cache.state === "warm" && typeof cache.expires_in === "number") return cache.expires_in;
    if (typeof cache.last_request !== "number" || typeof cache.ttl !== "number") return null;
    const rel = cache.last_request + cache.ttl - cache.now;
    if (cache.state === "cold" && rel > 0) {
      const at = cache.compacted && cache.compacted.at;
      return typeof at === "number" ? Math.min(0, at - cache.now) : 0;
    }
    return rel;
  }

  // Seconds until idle compaction, when Claude Code will compact first.
  function compacts(cache) {
    return cache && cache.state === "warm" && cache.idle_compacts && typeof cache.idle_compacts_in === "number"
      ? cache.idle_compacts_in : null;
  }

  function span(secs) {
    if (secs < 60) return secs + "s";
    if (secs < 3600) return Math.floor(secs / 60) + "m";
    if (secs < 86400) {
      const m = Math.floor((secs % 3600) / 60);
      return Math.floor(secs / 3600) + "h" + (m ? (m < 10 ? "0" : "") + m + "m" : "");
    }
    return Math.floor(secs / 86400) + "d";
  }

  // The words for an expiry: "12m left", "expired 3m ago", and how urgent
  // it is, as a class for colour that only repeats the words.
  function expiryWords(rel, cache) {
    if (rel === null) {
      const why = cache && cache.why ? cache.why : cache ? "unknown" : "no cache";
      return [cache ? "unknown" : "–", "quiet", why];
    }
    if (rel > 0) return [span(rel) + " left", rel < 300 ? "attn" : rel < 900 ? "warn" : "work", null];
    if (rel > -60) return ["expired just now", "quiet", null];
    return ["expired " + span(-rel) + " ago", "quiet", null];
  }

  // Every tab of the document as a row, in the document's order. `keep`
  // says whether a tab passes the filters; `hat` keeps one hat ("" is all).
  function rows(doc, keep, hat) {
    const out = [];
    for (const h of doc.hats) {
      if (hat && h.name !== hat) continue;
      const places = h.groups.map(g => [g.unassigned ? "" : g.name, g.workspaces])
        .concat([["", h.ungrouped]]);
      for (const [group, wss] of places) {
        for (const ws of wss) {
          ws.tabs.forEach((tab, i) => {
            if (!keep(tab)) return;
            const a = tab.agent;
            const cache = a && a.cache ? a.cache : null;
            out.push({
              hat: h, ws, tab, group,
              // A tab with no window (saved, hibernated) is known by its
              // place: two may share a title.
              key: h.name + "|" + (tab.window_id || ws.name + "/" + i + "/" + (tab.title || "")),
              status: a ? a.status : null,
              model: a && a.model !== "-" ? a.model : "",
              ctx: ctxTokens(a),
              ctxText: a && a.ctx !== "-" ? a.ctx : "",
              active: typeof tab.active === "number" ? tab.active : null,
              cache,
              expiry: expiry(cache),
              compacts: compacts(cache),
            });
          });
        }
      }
    }
    return out;
  }

  const text = (a, b) => a.localeCompare(b, undefined, { sensitivity: "base", numeric: true });
  const statusRank = r => { const i = STATUS_ORDER.indexOf(r.status); return i < 0 ? STATUS_ORDER.length : i; };

  // Columns: key, heading, the value to sort by (null sorts last either
  // way), and the direction a first click sorts in.
  const COLUMNS = [
    ["status", "Status", statusRank, "asc"],
    ["hat", "Hat", r => r.hat.name, "asc"],
    ["group", "Group", r => r.group || null, "asc"],
    ["workspace", "Workspace", r => r.ws.name, "asc"],
    ["tab", "Tab", r => r.tab.title || null, "asc"],
    ["model", "Model", r => r.model || null, "asc"],
    ["ctx", "Context", r => r.ctx, "desc"],
    ["active", "Last active", r => r.active, "desc"],
    ["expiry", "Expires", r => r.expiry, "desc"],
  ];
  const KEYS = COLUMNS.map(c => c[0]);

  function cmp(x, y) {
    return typeof x === "number" && typeof y === "number" ? x - y : text(String(x), String(y));
  }

  // Sorted by one column; ties by latest activity, then place. A row with
  // no value for the column goes last in either direction.
  function sorted(list, key, dir) {
    const col = COLUMNS.find(c => c[0] === key) || COLUMNS[COLUMNS.length - 1];
    const val = col[2];
    const sign = dir === "asc" ? 1 : -1;
    const tie = (a, b) => (b.active || 0) - (a.active || 0) ||
      text(a.hat.name, b.hat.name) || text(a.ws.name, b.ws.name) || text(a.tab.title || "", b.tab.title || "");
    return list.map(r => [r, val(r)]).sort(([a, x], [b, y]) => {
      const xn = x === null || x === undefined, yn = y === null || y === undefined;
      if (xn !== yn) return xn ? 1 : -1;
      return (xn ? 0 : sign * cmp(x, y)) || tie(a, b);
    }).map(([r]) => r);
  }

  window.HatterList = { rows, sorted, expiry, compacts, expiryWords, span, ctxTokens, COLUMNS, KEYS };
})();
