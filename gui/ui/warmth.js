// How warm each session is, for the tree and the popover (#388): the size
// band by mark, word and colour, the time left as a bar and in words, and
// what opening a cold one costs. The numbers are `cache` in `hatter state
// --json` and the entries of `hatter next --json`; the bands and what they
// mean are in docs/state-json.md. Colour only repeats the words.
"use strict";

(function () {
  const BANDS = {
    light: ["·", "light", "Under 150k: cheap to lose."],
    heavy: ["▪", "heavy", "Costly to re-cache."],
    idle: ["▲", "compacts if idle", "Claude Code compacts it after 55 minutes idle."],
    limit: ["■", "at the limit", "Its next turns compact it whatever you do: finish the thought, or compact now."],
  };

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }

  // Tokens and times as hatter writes them.
  function tokens(n) {
    if (n < 1000) return String(n);
    if (n < 999500) return Math.round(n / 1000) + "k";
    return Math.round(n / 1e5) / 10 + "M";
  }
  function clock(s) {
    if (s < 600) return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
    if (s < 3600) return Math.floor(s / 60) + "m";
    const m = Math.floor((s % 3600) / 60);
    return Math.floor(s / 3600) + "h" + (m ? String(m).padStart(2, "0") + "m" : "");
  }

  function band(name) {
    if (!Object.hasOwn(BANDS, name || "")) return null;
    const [mark, words, why] = BANDS[name];
    const b = el("span", "band " + name);
    const m = el("span", "mark", mark);
    m.setAttribute("aria-hidden", "true");
    b.append(m, el("span", null, words));
    b.title = why;
    return b;
  }

  // A deadline `left` seconds off, of the `whole` it started with. The same
  // lines as the list's Expires column: red under 5 minutes, amber under 15.
  function urgency(left) { return left < 300 ? "attn" : left < 900 ? "warn" : "work"; }

  function fill(box, left) {
    const whole = Number(box.dataset.whole);
    const [bar, words] = box.children;
    box.classList.remove("attn", "warn", "work", "gone");
    if (left <= 0) {
      // Past it: compacted, gone cold or saved by a request. The next read says.
      box.classList.add("gone");
      words.textContent = "checking…";
      bar.children[0].style.setProperty("width", "0%");
      return;
    }
    box.classList.add(urgency(left));
    words.textContent = clock(left) + (box.dataset.loss === "context" ? ", then compacts" : " left");
    bar.children[0].style.setProperty("width", Math.max(2, Math.min(100, Math.round(100 * left / whole))) + "%");
  }

  // The warmth of one agent tab, or null when nothing is known.
  // `passed` is the seconds since the document was read.
  function tabWarmth(cache, passed) {
    if (!cache || (cache.state !== "warm" && cache.state !== "cold")) return null;
    const out = el("span", "warmth " + cache.state);
    const b = band(cache.band);
    if (b) out.append(b);
    if (cache.state === "cold") {
      const n = cache.recache_tokens || cache.ctx;
      out.append(el("span", "cold-words", "cold" + (n ? ": opening it re-caches " + tokens(n) : "")));
      return out;
    }
    if (typeof cache.deadline_in !== "number") return out;
    const box = el("span", "left");
    box.dataset.rel = String(cache.deadline_in);
    box.dataset.whole = String(cache.loss === "context" ? 3300 : cache.ttl || 3600);
    box.dataset.loss = cache.loss || "";
    const bar = el("span", "warm-bar");
    bar.setAttribute("aria-hidden", "true");
    bar.append(el("span", "warm-fill"));
    box.append(bar, el("span", "left-words"));
    fill(box, cache.deadline_in - passed);
    out.append(box);
    return out;
  }

  // Move every countdown under `root` on.
  function tick(root, passed) {
    for (const box of root.querySelectorAll("span.left")) fill(box, Number(box.dataset.rel) - passed);
  }

  window.HatterWarmth = { BANDS, band, tabWarmth, tick, tokens, clock, urgency };
})();
