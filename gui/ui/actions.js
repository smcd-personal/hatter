// Actions on the tree and on the Credentials tab (#215). Each choice names
// one action from the app's fixed list (gui/src-tauri/src/actions.rs) and
// the values for its holes; the app turns that into a hatter command, so the
// page never sends one. The dialog shows the command before it runs, then
// how it ended and what it printed. An action that removes something says
// exactly what goes, and runs only from a button that names it.
"use strict";

window.HatterActions = (function () {
  const invoke = window.__TAURI__.core.invoke;
  const dialog = document.getElementById("action-dialog");
  const title = document.getElementById("action-title");
  const body = document.getElementById("action-body");
  let onDone = () => {};
  let ran = false;
  let opener = null;
  // Each open, and each screen in it, is a new generation: an answer for an
  // older one (a run still going when the dialog was closed and another
  // opened) is not drawn over what shows now.
  let gen = 0;

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }

  function button(text, cls, f) {
    const b = el("button", cls || "button", text);
    b.type = "button";
    b.addEventListener("click", f);
    return b;
  }

  // --- what each thing offers --------------------------------------------------
  // A choice: { label, action, args (fixed), fields (asked), about }, and for
  // one that removes something, warn (what goes), go (the button, naming it)
  // and confirm (the holes the app wants repeated on the run, actions.rs).
  // A field: { hole, label, value, options: [[value, words]], hint, optional }.

  const UNASSIGNED = "Unassigned";

  const ORDER = { hole: "order", label: "Workspace order", value: "current",
    options: [["current", "keep the order cmux shows"], ["stored", "put back the saved order"]],
    hint: "Where a group's workspaces stand in a different order from the saved one." };

  function forHat(hat) {
    const h = { hat: hat.name };
    return [
      { label: "Restore", action: "hat.restore", args: h, fields: [ORDER],
        about: "Recreates this hat's missing sessions and tabs, reopens its window and re-mirrors." },
      { label: "New group…", action: "group.new", args: h,
        fields: [{ hole: "group", label: "Group name" }],
        about: "Makes the group and a workspace of the same name in it, and goes there in cmux." },
      { label: "Log in to Access", action: "hat.login", args: h,
        about: "Logs in to Cloudflare Access for the servers this hat reaches through it. A browser may open." },
      { label: "Sync every hat", action: "sync", args: {},
        about: "Records what cmux shows in the config." },
    ];
  }

  // hatter keeps each hat's Unassigned group itself: nothing is made in it,
  // moved to it or renamed, so it offers nothing.
  const managed = name => name === UNASSIGNED;

  function forGroup(hat, group) {
    if (managed(group.name)) return [];
    return [
      { label: "New workspace…", action: "workspace.new", args: { group: group.name, hat: hat.name },
        fields: [{ hole: "name", label: "Workspace name" }] },
      { label: "Rename group…", action: "group.rename", args: { group: group.name },
        fields: [{ hole: "name", label: "New name", value: group.name }] },
    ];
  }

  function forWorkspace(hat, ws) {
    const w = { session: ws.name, hat: hat.name };
    const groups = hat.groups.filter(g => !managed(g.name)).map(g => [g.name, g.name]);
    return [
      { label: "New tab…", action: "tab.new", args: w,
        fields: [{ hole: "name", label: "Tab name", optional: true, hint: "Leave empty for an unnamed tab." }] },
      { label: "Rename…", action: "workspace.rename", args: w,
        fields: [{ hole: "name", label: "New name", value: ws.name }] },
      groups.length ? { label: "Move to group…", action: "workspace.move", args: w,
        fields: [{ hole: "group", label: "Group", options: groups, value: groups[0][0] }] } : null,
      { label: "Repair", action: "workspace.repair", args: w,
        about: "Brings back a workspace that cmux shows blank after a tab was dragged." },
      { label: "Remove…", action: "workspace.remove", args: w,
        warn: "Ends the tmux session " + ws.name + " on " + hat.name +
          " and drops it from the config. Whatever runs in its tabs is killed.",
        go: "Remove " + ws.name, confirm: ["session"] },
    ].filter(Boolean);
  }

  function forTab(hat, ws, tab) {
    const name = tab.title || "untitled tab";
    if (tab.snoozed && tab.window_id) {
      return [{ label: "Wake now", action: "tab.unsnooze", args: { hat: hat.name, window: tab.window_id } }];
    }
    // A hibernated tab has no window and, in state --json, no session id:
    // it wakes by its workspace and name.
    if (tab.hibernated) {
      return tab.title ? [{ label: "Wake", action: "tab.wake", args: { session: ws.name, tab: tab.title, hat: hat.name } }] : [];
    }
    if (tab.index === null || tab.index === undefined) return [];
    const t = { session: ws.name, tab: String(tab.index), hat: hat.name };
    const out = [
      tab.pinned ? { label: "Unpin", action: "tab.unpin", args: t }
                 : { label: "Pin", action: "tab.pin", args: t,
                     about: "Only a named tab can be pinned. hatter brings a pinned tab back if it closes." },
      { label: "Rename…", action: "tab.rename", args: t,
        fields: [{ hole: "name", label: "New name", value: tab.title || "" }] },
      { label: "Snooze…", action: "tab.snooze", args: t,
        fields: [{ hole: "when", label: "Wake", value: "1h",
                   hint: "10m, 5h, 2d, tomorrow, fri 9am, Dec 1 14:00. A day or time needs your timezone, set once with hatter tz <zone> in a terminal." }] },
    ];
    if (tab.agent && tab.agent.session_id) {
      out.push({ label: "Hibernate", action: "tab.hibernate", args: t,
        about: "Stops the agent in " + name + " and closes the tab; Wake resumes the conversation." });
    }
    return out;
  }

  // The Credentials tab's hat row: push a login, clear one.
  function forCredsHat(hat, logins) {
    const opts = logins.map(l => [l.letter, l.letter + ". " + l.email + (l.agent === "codex" ? " (Codex)" : "")]);
    const out = [];
    if (opts.length) {
      out.push({ label: "Push a login…", action: "creds.push", args: { hat: hat.name },
        fields: [{ hole: "sel", label: "Login", options: opts, value: opts[0][0] }],
        about: "The login goes to the hat over ssh; it never passes through this window." });
    }
    for (const [agent, words] of [["claude", "Claude"], ["codex", "Codex"]]) {
      if (hat[agent]) {
        out.push({ label: "Clear the " + words + " login…", action: "creds.clear", args: { hat: hat.name, agent },
          warn: "Removes the " + words + " login (" + hat[agent].email + ") from " + hat.name +
            ". Its agents there stop working until a login is pushed again.",
          go: "Clear it from " + hat.name, confirm: ["hat", "agent"] });
      }
    }
    return out;
  }

  // --- the dialog -------------------------------------------------------------------
  function show(heading, parts) {
    gen++;
    title.textContent = heading;
    body.replaceChildren(...parts);
  }

  function open(heading, choices, done, from) {
    onDone = done || (() => {});
    ran = false;
    opener = from || null;
    // Open first: showModal moves focus into the dialog, and the menu then
    // puts it on its first choice rather than the close button.
    if (dialog.showModal && !dialog.open) dialog.showModal();
    menu(heading, choices);
  }

  function menu(heading, choices) {
    const list = el("div", "action-list");
    if (!choices.length) list.append(el("p", "note", "Nothing to do here."));
    choices.forEach(c => list.append(button(c.label, "button action-choice", () => form(heading, choices, c))));
    show(heading, [list]);
    const first = list.querySelectorAll("button").item(0);
    if (first && first.focus) first.focus();
  }

  function args(choice, inputs) {
    const a = Object.assign({}, choice.args);
    for (const [hole, input] of inputs) {
      const v = input.value.trim();
      if (v !== "") a[hole] = v;
    }
    return a;
  }

  function form(heading, choices, choice) {
    const parts = [];
    const inputs = [];
    if (choice.about) parts.push(el("p", "note", choice.about));
    for (const f of choice.fields || []) {
      const row = el("label", "action-field");
      row.append(el("span", "action-label", f.label + (f.optional ? " (optional)" : "")));
      let input;
      if (f.options) {
        input = el("select");
        f.options.forEach(([v, words]) => {
          const o = el("option", null, words);
          o.value = v;
          input.append(o);
        });
      } else {
        input = el("input");
        input.type = "text";
        input.setAttribute("spellcheck", "false");
      }
      input.value = f.value || "";
      input.name = f.hole;
      row.append(input);
      if (f.hint) row.append(el("span", "setting-help", f.hint));
      parts.push(row);
      inputs.push([f.hole, input]);
    }
    if (choice.warn) parts.push(el("p", "note warn", choice.warn));
    parts.push(el("div", "action-label", "Runs"));
    const cmd = el("pre", "command");
    cmd.setAttribute("aria-live", "polite");
    parts.push(cmd);
    const go = button(choice.go || choice.label.replace(/…$/, ""), "button primary" + (choice.warn ? " danger" : ""), run);
    const back = button("Back", "button", () => menu(heading, choices));
    const row = el("div", "action-buttons");
    row.append(back, el("span", "spacer"), go);
    parts.push(row);
    show(heading + ": " + choice.label.replace(/…$/, ""), parts);

    const screen = gen;
    // The command, from the app, as the values change; Run only while the
    // app would run it.
    let seq = 0;
    async function preview() {
      const mine = ++seq;
      try {
        const line = await invoke("plan_action", { action: choice.action, args: args(choice, inputs) });
        if (mine !== seq || screen !== gen) return;
        cmd.textContent = line;
        cmd.classList.remove("refused");
        go.disabled = false;
      } catch (e) {
        if (mine !== seq || screen !== gen) return;
        cmd.textContent = String(e);
        cmd.classList.add("refused");
        go.disabled = true;
      }
    }
    // The run, from the button that names what goes, is the confirmation.
    function withConfirm() {
      const a = args(choice, inputs);
      if (choice.confirm) a.confirm = choice.confirm.map(h => a[h]).join(" ");
      return a;
    }
    inputs.forEach(([, i]) => i.addEventListener("input", preview));
    inputs.forEach(([, i]) => i.addEventListener("change", preview));
    preview();
    const first = inputs.length ? inputs[0][1] : go;
    if (first.focus) first.focus();

    async function run() {
      go.disabled = true;
      back.disabled = true;
      inputs.forEach(([, i]) => { i.disabled = true; });
      const status = el("p", "note", "Running…");
      status.setAttribute("role", "status");
      body.append(status);
      // From here the tree may change, whatever comes back, or when.
      ran = true;
      let r;
      try {
        r = await invoke("run_action", { action: choice.action, args: withConfirm() });
      } catch (e) {
        if (screen !== gen) return;
        status.textContent = "Not run: " + e;
        status.className = "note warn";
        back.disabled = false;
        go.disabled = false;
        inputs.forEach(([, i]) => { i.disabled = false; });
        return;
      }
      if (screen !== gen) return;
      result(heading, choices, choice, r);
    }
  }

  function result(heading, choices, choice, r) {
    const parts = [];
    const ok = r.code === 0;
    const head = el("p", "action-result " + (ok ? "work" : "attn"),
      ok ? "Done." : (r.code === null ? "Stopped by a signal." : "Failed: exit status " + r.code + "."));
    head.setAttribute("role", "status");
    parts.push(head);
    parts.push(el("div", "action-label", "Ran"));
    parts.push(el("pre", "command", r.command));
    const out = (r.stdout || "") + (r.stderr ? (r.stdout ? "\n" : "") + r.stderr : "");
    parts.push(el("div", "action-label", "Output"));
    parts.push(el("pre", "output", out.trim() || "(nothing)"));
    const row = el("div", "action-buttons");
    row.append(button("More actions", "button", () => menu(heading, choices)), el("span", "spacer"),
      button("Close", "button primary", close));
    parts.push(row);
    show(heading + ": " + choice.label.replace(/…$/, ""), parts);
  }

  function close() {
    if (dialog.close) dialog.close();
  }

  // However the dialog closes (Close, Esc): refresh what an action changed,
  // and give focus back to the button that opened it.
  dialog.addEventListener("close", () => {
    gen++;
    if (ran) onDone();
    ran = false;
    if (opener && opener.focus) opener.focus();
  });
  document.getElementById("close-action").addEventListener("click", close);

  return { open, forHat, forGroup, forWorkspace, forTab, forCredsHat };
})();
