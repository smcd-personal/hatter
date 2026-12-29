// The popover under the menu bar icon (#388): the queue from `hatter next
// --json`, brought up to date by the app (src/queue.rs), which also decides
// every step. This page counts the seconds between the app's events, and
// asks for actions by name from the app's fixed list (src/actions.rs).
"use strict";

(function () {
  const T = window.__TAURI__;
  const invoke = T.core.invoke;
  const W = window.HatterWarmth;
  const $ = id => document.getElementById(id);
  const body = $("q-body"), status = $("q-status"), confirm = $("q-confirm");
  let doc = null;
  let busy = "";       // what is running, in words, or nothing
  let shown = 0;       // goes up each time the popover hides
  const pulsed = {};   // session id: when its GO began, so a redraw doesn't start it over
  const PULSE = 3000;

  const STEPS = { calm: "calm", "heads-up": "heads-up", soon: "soon", now: "GO" };
  const NEEDS = { approval: "needs approval", question: "has a question", waiting: "waiting", idle: "idle" };

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }
  const nameOf = e => e.tab || e.workspace || "a session";
  const placeOf = e => [e.hat, e.group, e.workspace].filter(Boolean).join(" / ");
  const lossOf = e => e.loss === "context" ? "then Claude Code compacts it: context lost"
    : "then cold: the next prompt re-caches " + W.tokens(e.recache_tokens || e.ctx || 0);

  // Each button's key keeps focus on it when the list is drawn again.
  function button(text, name, key, f, cls) {
    const b = el("button", "button small" + (cls ? " " + cls : ""), text);
    b.type = "button";
    b.dataset.key = key;
    b.setAttribute("aria-label", name);
    waits(b);
    b.addEventListener("click", f);
    return b;
  }

  // While an action runs its buttons say they are unavailable but keep the
  // keyboard: a disabled button drops focus to the page.
  function waits(b) { b.setAttribute("aria-disabled", busy ? "true" : "false"); }
  function wait() {
    if (busy) status.textContent = "Wait for this to finish first: " + busy;
    return !!busy;
  }

  // A step as a word. GO pulses three times when it is first drawn, and a
  // redraw carries on where the pulses were.
  function step(e) {
    const p = el("span", "q-step", STEPS[e.step] || e.step);
    if (e.step === "now") {
      const at = pulsed[e.session_id] = pulsed[e.session_id] || Date.now();
      const on = Date.now() - at;
      if (on < PULSE) {
        p.classList.add("pulse");
        p.style.setProperty("animation-delay", "-" + on + "ms");
      }
    }
    return p;
  }

  // Given up only because less than one visit is left: going there now may
  // still save it (docs/next-json.md, under_visit).
  const lastVisit = e => e.under_visit === true || (typeof e.slack === "number" && e.slack < 0);

  function left(e) {
    const s = el("span", "q-left");
    s.dataset.left = String(e.left);
    return s;
  }

  function row(e, kind) {
    const steps = kind === "queue" || kind === "last";
    const li = el("li", "q-row step-" + (steps ? e.step : kind));
    const top = el("div", "q-top");
    const n = nameOf(e);
    if (steps) top.append(step(e));
    const go = button(n, "Go to " + n + " in " + placeOf(e), "go|" + e.session_id, () => goTo(e), "q-name");
    top.append(go, left(e));
    li.append(top);
    const facts = el("div", "q-facts");
    facts.append(el("span", null, placeOf(e)));
    if (NEEDS[e.status]) facts.append(el("span", null, NEEDS[e.status]));
    if (e.ctx) facts.append(el("span", null, W.tokens(e.ctx) + " context"));
    const b = W.band(e.band);
    if (b) facts.append(b);
    li.append(facts, el("div", "q-facts", lossOf(e)));
    if (e.why) li.append(el("div", "q-why", "Why here: " + e.why));
    const acts = el("div", "q-acts");
    if (kind !== "let_go") {
      acts.append(button("Let go", "Let go of " + n, "let|" + e.session_id,
        () => run("queue.let-go", { sid: e.session_id }, "Letting go of " + n + "…")));
    }
    // A question is answered, not kept warm; at the limit it protects nothing.
    if ((e.status === "waiting" || e.status === "idle") && e.band && e.band !== "limit") {
      acts.append(button("Keep warm…", "Keep " + n + " warm: shows the cost first", "keep|" + e.session_id, () => ask(e)));
    }
    if (acts.children.length) li.append(acts);
    return li;
  }

  function part(title, list, kind, note) {
    if (!list || !list.length) return null;
    const s = el("section", "q-part");
    s.append(el("h2", null, title));
    if (note) s.append(el("p", "note", note));
    const ul = el("ul");
    list.forEach(e => ul.append(row(e, kind)));
    s.append(ul);
    return s;
  }

  function empty() {
    if (!doc || doc.fetched === null || doc.fetched === undefined) return "No queue yet: hatter has not read the hats.";
    if (doc.stale) return "The last read of the hats is over 3 minutes old, so nothing is claimed. It comes back with the next read.";
    const n = (doc.counts && doc.counts.working) || 0;
    return "Nothing due: no warm session is waiting on you." + (n ? " " + n + " working." : "");
  }

  function render() {
    const focused = document.activeElement && document.activeElement.dataset ? document.activeElement.dataset.key : undefined;
    const d = doc || {};
    const parts = [];
    if (d.current && d.current.step) {
      const c = el("p", "q-current step-" + d.current.step);
      c.append(el("span", null, "This session, " + nameOf(d.current) + ": "), step(d.current), " ", left(d.current));
      parts.push(c);
    }
    const given = d.give_up || [];
    const last = given.filter(lastVisit).sort((a, b) => a.left - b.left);
    parts.push(part("Less than a visit left", last, "last", "Next passes these by. Go now, by name, and a prompt sent in time still saves it."));
    if (!(d.queue || []).length) { if (!last.length) parts.push(el("p", "note", empty())); }
    else parts.push(part("To visit, in order", d.queue, "queue"));
    parts.push(part("Not enough time for these too", given.filter(e => !lastVisit(e)), "give_up", "Not every deadline can be met; these are the least to lose."));
    if ((d.lost || []).length) {
      const s = el("section", "q-part");
      const ul = el("ul");
      s.append(el("h2", null, "Lost"));
      d.lost.forEach(e => ul.append(el("li", "q-facts", nameOf(e) + ": " + e.why)));
      s.append(ul);
      parts.push(s);
    }
    parts.push(part("On a 5 minute cache, not queued", d.short, "short"));
    parts.push(part("Let go", d.let_go, "let_go", "Back with their next request."));
    body.replaceChildren(...parts.filter(Boolean));
    tick();
    const live = [d.current, ...(d.queue || []), ...given].filter(e => e && e.step === "now").map(e => e.session_id);
    Object.keys(pulsed).forEach(k => { if (!live.includes(k)) delete pulsed[k]; });
    const next = $("q-next"), none = !(d.queue || []).length;
    const lost = none && document.activeElement === next;
    next.disabled = none;
    [next, $("q-back"), ...confirm.querySelectorAll("button")].forEach(waits);
    if (lost) body.focus({ preventScroll: true });
    // The question's buttons are not drawn again, so they keep the keyboard.
    if (focused && focused !== "send" && focused !== "cancel") home(focused);
  }

  // Put the keyboard on a button of the list by its key, or, with that
  // button gone, on the list itself: never on another session's button.
  function home(key) {
    const b = [...body.querySelectorAll("button")].find(x => x.dataset.key === key);
    (b || body).focus({ preventScroll: true });
  }

  function tick() {
    if (!doc) return;
    const on = Math.max(0, Math.floor(Date.now() / 1000) - doc.now);
    for (const s of body.querySelectorAll("span.q-left")) {
      const n = Number(s.dataset.left) - on;
      s.textContent = n > 0 ? W.clock(n) + " left" : "checking…";
    }
  }

  // Run one of the app's actions. What hatter said, or why not, is shown.
  async function run(action, args, words) {
    if (wait()) return null;
    busy = words;
    status.textContent = words;
    render();
    let r = null;
    try {
      r = await invoke("run_action", { action, args });
      const said = (r.code === 0 ? r.stdout : r.stderr || r.stdout || "").trim();
      status.textContent = said || (r.code === 0 ? "Done." : "Failed.");
    } catch (e) {
      status.textContent = "Not run: " + e;
    }
    busy = "";
    render();
    return r;
  }

  async function goTo(e) {
    if (wait()) return;
    status.textContent = "Going to " + nameOf(e) + "…";
    try {
      await invoke("goto", { hat: e.hat, window: e.window_id });
      status.textContent = "";
      invoke("queue_close");
    } catch (err) {
      status.textContent = "Could not go there: " + err;
    }
  }

  // Next and Back move focus to a tab: with that done the popover is in the
  // way. hatter exits 0 too when it only says where to go, on a second line,
  // or that there is nowhere: those words are for reading, so it stays.
  const MOVED = /^(Next: [^\n]*|Back where you were\.)$/;
  async function move(action, words) {
    const r = await run(action, {}, words);
    if (r && r.code === 0 && MOVED.test((r.stdout || "").trim())) invoke("queue_close");
  }

  let asked = null;    // the key of the button that opened the question
  function unask() {
    const inside = [...confirm.querySelectorAll("button")].includes(document.activeElement);
    confirm.hidden = true;
    confirm.replaceChildren();
    if (inside) home(asked);
  }

  function cancel() { unask(); status.textContent = "Nothing sent."; }

  // Keep warm, in two steps: hatter says what it costs and sends nothing;
  // only Send it, within two minutes, sends the prompt.
  async function ask(e) {
    if (wait()) return;
    unask();
    const n = nameOf(e), was = shown;
    const r = await run("queue.keep-warm", { sid: e.session_id }, "Reading what it costs to keep " + n + " warm…");
    // Closed meanwhile: a cost nobody saw asks nothing.
    if (was !== shown) { status.textContent = ""; return; }
    if (!r || r.code !== 0) return;
    asked = "keep|" + e.session_id;
    status.textContent = "";
    const cost = (r.stdout || "").split("\n").map(l => l.trim()).filter(l => l && !l.startsWith("To send it"));
    const p = el("div", "q-cost");
    cost.forEach(l => p.append(el("p", null, l)));
    p.append(el("p", null, "It types one short prompt into " + n + " and presses Enter."));
    const row = el("div", "q-acts");
    const send = button("Send it", "Send the keep-warm prompt to " + n, "send", async () => {
      if (wait()) return;
      unask();
      await run("queue.keep-warm-send", { sid: e.session_id, confirm: e.session_id }, "Sending to " + n + ", then waiting to see its request…");
    }, "primary");
    const no = button("Cancel", "Cancel: send nothing", "cancel", cancel);
    row.append(no, send);
    confirm.replaceChildren(p, row);
    confirm.hidden = false;
    // Cancel first: Enter on arrival sends nothing.
    no.focus();
  }

  $("q-next").addEventListener("click", () => move("queue.next", "Going to the next session…"));
  $("q-back").addEventListener("click", () => move("queue.back", "Going back…"));
  $("q-open").addEventListener("click", () => invoke("open_main"));
  document.addEventListener("keydown", e => {
    if (e.key !== "Escape") return;
    e.preventDefault();
    if (!confirm.hidden) cancel(); else invoke("queue_close");
  });

  function take(d) { doc = d; render(); }
  if (T.event) {
    T.event.listen("queue", e => take(e.payload));
    T.event.listen("queue_step", e => { if (e.payload.to === "queue") $("q-live").textContent = e.payload.text; });
    T.event.listen("queue_hidden", () => {
      shown++;
      unask();
      if (!busy) status.textContent = "";
      const n = $("q-next");
      (n.disabled ? body : n).focus();
    });
  }
  setInterval(tick, 1000);
  invoke("queue").then(take, e => { status.textContent = "Could not read the queue: " + e; });
  $("q-next").focus();
})();
