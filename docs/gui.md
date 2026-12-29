# The hatter desktop app

An early desktop app that shows every hat, group, workspace and tab, and what
each tab's agent is doing, takes you to any running tab, and runs hatter's
everyday commands on them ([Actions](#actions)). A second view shows every
agent login and each hat's token state, and a third whether the watcher and
autosave timer are running and what they did ([Health and
history](#health-and-history)). The plan is in
[#205](https://github.com/smcd-personal/hatter/issues/205).

![The app showing two example hats, one open](gui.png)

## Install

On macOS, `hatter app install` puts the app in /Applications, and `hatter
update` keeps it current. CI builds it from main whenever `gui/` changes
(`.github/workflows/gui-release.yml`) and publishes it, ad-hoc signed, to the
repo's [gui-latest release](https://github.com/smcd-personal/hatter/releases/tag/gui-latest).
`hatter help app` has the details.

## Build and run

To build it yourself, you need Rust (`rustup`) and the Tauri CLI (`cargo install tauri-cli --locked`).

```sh
cd gui/src-tauri
cargo tauri build --bundles app       # macOS: target/release/bundle/macos/hatter.app
cargo tauri dev                       # run without bundling
cargo test                            # the Rust tests
node ../tests/page.test.js            # the page: tree, order, filters, keys, refresh
node ../tests/settings.test.js        # the settings form
node ../tests/creds.test.js           # the Credentials tab
node ../tests/stub.test.js            # the screenshot stub answers every command
node ../tests/actions.test.js         # the action dialog
node ../tests/health.test.js          # the Health tab
node ../tests/list.test.js            # the list layout
node ../tests/queue.test.js           # the queue popover, and warmth in the tree
```

The app runs the `hatter` on your machine. It looks on `PATH`, then in
`~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, because an app started
from Finder gets only the system directories. Set `HATTER_BIN` to the full path
of a `hatter` to use that one instead. The same directories, and the cmux CLI's
in `/Applications/cmux.app/Contents/Resources/bin`, are added to the `PATH`
hatter runs with, since it needs `jq`, `ssh`, `perl` and `cmux`. Going to a tab
from outside cmux needs cmux's control socket to take a password (Settings >
Automation), as the autosave timer does.

Windows builds in CI, but has no hatter to run yet:
[#164](https://github.com/smcd-personal/hatter/issues/164).

## What it shows

The tree from [`hatter state --json`](state-json.md), refreshed on its own.
Each tab's status has a word and a mark as well as a colour. A hat whose
server does not answer shows its saved layout, marked as possibly out of date,
with the reason.

**Order.** Hats come in order of their latest activity, newest first: the
newest `active` time of any of their tabs. Hats with no activity known come
last, and hats that tie are in name order. The Order setting can put them all
in name order instead.

**Open and closed.** Each hat is a row you can open to see its groups,
workspaces and tabs. A closed hat still shows how many of its tabs need you,
how many are working, how many tabs it has, whether it is reachable, and how
long ago it was last active. With one hat it starts open; with more, closed.
The At start setting can open or close them all instead. A hat you open or
close stays that way while the app runs.

**Filters.** The "Show only" boxes are the statuses of
`hatter ps --status` (see `hatter help ps`), with "Needs you" for approval, question
and waiting. With none ticked, every tab shows; with some, only tabs with one
of those statuses, and workspaces and groups left empty are hidden. Each box
shows how many tabs it would keep.

**Hat.** The Hat picker beside the filters shows all hats or one, in the
tree and the list alike. The filter counts follow it.

**Going to a tab.** A running tab's name is a button: it runs
`hatter ps <hat> --window <id> --go`, which focuses that tab in cmux. Snoozed
and hibernated tabs, and the saved layout of a hat that did not answer, have no
tab to go to, so they are not buttons. The result or the error appears under
the filters.

**Keyboard.** Tab moves between the controls, the hats and the tabs you can go
to. Up and Down move to the previous and next hat or tab, Home and End to the
first and last. On a hat, Right opens it, Left closes it, and Enter or Space
toggles it; on a tab, Enter or Space goes there and Left goes to its hat. The
hat or tab that has focus keeps it when the tree refreshes. Each tab is labelled for screen readers with its name, status,
workspace and hat. Only messages about going to a tab and errors are
announced, not each refresh.

**Warmth.** Under each Claude tab's facts are its size band, as a mark, a
word and a colour (light, heavy, compacts if idle, at the limit), and how
long its prompt cache has: a bar and the time left, amber under 15 minutes
and red under 5, with "then compacts" when Claude Code will compact it
before the cache expires. A cold session is grey and says what opening it
re-caches. A tab whose cache is not known shows neither. The numbers and the
bands are [`cache`](state-json.md#cache)'s; the countdown moves between
refreshes. "next up" marks the session at the head of
[the queue](#the-queue-in-the-menu-bar).

![The tree with a tab in each size band, and the next one marked](gui-warmth.png)

### The list

![The list: every tab in columns, sorted by when its cache expires](gui-list.png)

Tree and List, beside the Hat picker, switch the layout. The list shows
every tab of the hats shown as one row, with the Show only filters applied,
in columns: status, hat, group, workspace, tab, model, context, last active,
and Expires.

**Expires** is when the tab's prompt cache goes cold (`last_request` plus
`ttl` in its [`cache`](state-json.md#cache)): "48m left" while it is warm,
then "expired 3m ago" once it is not, counting on between refreshes. A
session Claude Code will compact while idle says when, under it. A session
compacted with no reply since lost its cache at the compaction, so it counts
from then. A tab with no cache data shows "–", or "unknown" with the reason
when you point at it. Sorting by it is one number line through zero: most
time left first, then the sessions that went cold most recently, then the
ones cold longest, so the sessions you were just using stay together.

**Sorting.** Each column heading is a button: it sorts by that column, and
again reverses. Expires, context and last active sort largest first, the
rest from A or the status that needs you most. A tab with nothing in that
column goes last either way, and ties go by latest activity. While the
pointer is over the list, its rows keep their places through a refresh, so a
row can't move under a double-click.

**Going to a tab from the list.** Double-click a row, or press Enter or
Space on it, to go to that tab in cmux, as the tree's tab buttons do. A
click selects a row. Up and Down, Home and End move between rows; the list
takes one Tab stop.

The layout, the hat picked and the list's sort are kept on this computer
(the window's own storage, not the settings file) and come back when the
app starts.

### Refreshing

One run of hatter at a time. The next starts the Refresh every setting (5
seconds unless you change it) after the last one ended, and later when hatter
is slow: the app spends no more than a fifth
of its time running hatter. The Refresh button asks at once; pressed during a
run, it gets one more run when that one ends. A run that takes more than 90
seconds is stopped and reported. Nothing runs while the window is hidden, and
showing it refreshes, since each run reaches every hat over ssh.

Closing the window hides it. Open hatter in the
[popover](#the-queue-in-the-menu-bar) under the tray or menu bar icon shows it
again, as does Show hatter in the icon's menu, which also has Settings and Quit. With Keep hatter in the menu bar (or tray) turned
off, closing the window quits instead.

### The queue in the menu bar

![The menu bar at each step](gui-tray.png)

Beside the menu bar icon is the session to go to next and how long it has,
from [`hatter next --json`](next-json.md), which defines the queue and the
steps:

| Step | Menu bar |
|---|---|
| calm | name and minutes, plain |
| heads-up | "heads-up", name and minutes, in amber |
| soon | "soon", name and time on an amber block, with the size too, and ▲ when the loss is context |
| now | "GO", name, time and what is lost, on a red block: three pulses, then solid |
| nothing due | "all warm", and how many sessions are working |
| less than one visit left | still "GO", to its deadline: hatter no longer queues it (`under_visit` in [next-json.md](next-json.md)), but going there now may still save it. Next passes it by, so go by its name in the popover |
| no warm session, or a stale queue | the icon alone |

With Reduce motion on, "now" is a solid red block with an outline and never
pulses. The item's spoken label says the same in words. When the step of the
session next up rises, the app's open window announces it, once for each step
of each session.

The icon itself and its tooltip stay with [the wake](#the-menu-bar-icon-after-a-wake)
and the keys; the countdown is the text beside it, so both can show at once.
Linux shows the text plain where the desktop has room for it; Windows has none
beside a tray icon, and there the popover alone shows the queue.

**The popover.** ![The popover: the queue, with Next, Back, Let go and Keep warm](gui-queue.png)
A click on the icon opens the queue under it: each session's step, place, time
left, size, what happens at its deadline and why it is where it is, then those
there is not enough time for too, those lost, those on a 5 minute cache and those let go.
A session's name goes to it. **Next** and **Back** are `hatter next` and
`hatter back`. **Let go** takes a session out of the queue until its next
request. **Keep warm…** first runs hatter without sending anything and shows
what it costs; only **Send it** types the prompt into the session, and hatter
itself refuses a send that no such first run came before. It is not offered
for a session with a question open or at its size limit. Every button is
reachable with Tab, Escape closes the question and then the popover, and
clicking elsewhere closes it too. Closing it drops an open Keep warm
question. It stays open when Next or Back could not put a tab in front, since
hatter then says what to do instead.

**How often it reads.** The countdown is the app's own, second by second.
The queue is read again when one of hatter's queue files changes (the
autosave timer's read each minute, a move with Next, a let-go), and every 30
seconds otherwise, since moving to another tab changes the order. A read
costs one or two cmux calls. The app always reads with `--no-refresh`, which
goes by hatter's copy and never asks a hat over ssh: that is the timer's
job, and off with `"prefs": {"next_queue": "off"}`. Past 3 minutes the queue
is stale and nothing is shown, nor read again until a file changes. Nothing
is read while the screen is locked.

### The menu bar icon after a wake

On macOS the menu bar icon shows the watcher bringing everything back after
the Mac wakes. It reads the watcher's `wake` and `wake.done` run records (see
`hatter history --kind wake`), so it needs the watcher running with
`wake_notify` on.

| The icon | When |
|---|---|
| Yellow, with a spinner in the corner | from the wake until the watcher's `wake.done` |
| A few green flashes, then green | everything is back (`ready`) |
| A few red flashes, then red | not everything came back (`signin`, `incomplete`, `failed`) |
| The plain mark | a minute after `wake.done`, and the rest of the time |

The tooltip says the same in words: the `wake.done` record's sentence once
it is over. A wake with no `wake.done` (the watcher stopped while watching)
stops spinning after 10 minutes.

## Credentials

![The Credentials tab](gui-creds.png)

The Credentials switch in the toolbar shows every agent login on this computer
and what each hat holds, from [`hatter creds --json`](creds-json.md).

- **Logins on this computer:** each Claude and Codex login with its letter,
  its health (the lowest of its usage windows: ok, low, spent or unknown),
  a bar for what is left of its 5-hour and 7-day windows with the time to
  each reset, and the hats holding it. "next" marks the one a bare
  `hatter creds push` would send; "active here" the one in use on this
  computer.
- **Hats:** the Claude and Codex login each hat was last given, and its token
  state on the hat: ok (and for how long), refreshes on next run (expired,
  but the agent renews it), dead (push it again), no login, or why the hat
  could not be asked.

The logins are read when the tab is shown and on Refresh. The hats are
checked the first time the tab is shown and on Refresh, every hat at once,
never on a timer: each check is an ssh to every hat. The tree is not read
while the Credentials tab shows. Each hat's ⋯ pushes a login to it or clears
one from it ([Actions](#actions)); the login goes from this computer to the
hat over ssh, as `hatter creds push` sends it, and never passes through the
window.

## Health and history

![The Health tab: a stale autosave timer, and the history](gui-health.png)

The Health switch in the toolbar shows whether hatter's two background jobs
are doing their work, and what they did.

- **Health**, from `hatter autosave status --json`: whether the watcher is
  running (and when it last heard from cmux and last acted), and whether the
  autosave timer is (and when it last ran, the last sync, auto backup and
  snapshots). Each problem is listed with the command that fixes it: a
  timer or watcher that is not installed, a watcher that is loaded but not
  running, a timer that has not run for 5 minutes (it runs every minute), a
  failed sync, a failed backup.
- **History**, from `hatter history --json`: what the watcher and the timer
  did, newest first, with each row's outcome and the log's own sentence for
  it. Filter it by hat, workspace and tab, by what it was (closes,
  reattaches, wakes, autosave, or cmux's own events, which are many and so
  are their own choice), and by how far back. At most 300 rows show; an
  empty history says that nothing happened, which is not a failure to read.
  The row format is in `hatter help autosave`.

Every hat, workspace and tab in the tree has a clock button that opens its
own history here. History is kept on this computer, so a hat whose server
does not answer has one too. Both are read when the tab is shown, on
Refresh and when a filter changes, never on a timer, and neither reaches a
server. The tree is not read while this tab shows.

### `autosave status --json`

```json
{ "schema": 1, "generated": 1767268800,
  "timer": { "installed": true, "interval": 60, "last_run": 1767268770, "stale": false },
  "watcher": { "installed": true, "running": true, "pid": 4242, "last_event": 1767268795,
               "last_action": { "time": "...", "kind": "reattach", "outcome": "ok", "workspace": "...", "reason": "..." } },
  "sync": { "state": "ok", "at": 1767268770, "error": null },
  "backup": { "state": "ok", "at": 1767182400, "detail": "last push 7 days ago" },
  "snapshots": { "count": 8, "keep": 8 },
  "problems": [ { "id": "timer.stale", "what": "...", "fix": "hatter autosave install" } ] }
```

Times are epoch seconds, or null when never. `sync` is null before the first
sync, `backup` before the first backup (`state` is `off` when auto backup is
off), and `last_action` before the watcher's first run record (see `hatter help autosave`).
Problem ids: `timer.missing`, `timer.stale`, `watcher.missing`,
`watcher.stopped`, `sync.failed`, `backup.failed`. `schema` goes up only when
a field is removed or changes meaning.

## Event panels

![An event panel: a workspace cmux closed while its session still runs](gui-panel.png)

A few events need a decision, not only a notification. The app shows each
as a panel over the window, with what happened, what is known about it,
and the choices. Each choice is one hatter command, shown with its result.

The first is a workspace cmux closed by itself while its tmux session still
runs, and that did not come back. The watcher reattaches such a workspace at
once (no one was at the window: it was not the workspace shown, or no cmux
window had the keyboard). It earns a panel only when that did not happen:
the watcher had already brought it back in the last half hour, or every try
to reattach it failed. A workspace closed by hand stays a notification, as
does every close when `"prefs": {"panels": "off"}`. The panel shows the
workspace, its hat and when it closed; whether anyone was at the window;
what its tmux session has done since (its tabs, and each agent's state and
last prompt, from the tree); and that workspace's hatter history of the last
day. Its choices are **Reattach** (`hatter panel reattach <id>`, as the
watcher would) and **Leave closed** (`hatter panel dismiss <id>`). When the
session has ended since, only **Done** is offered.

How the event reaches the app:

- The watcher writes it to `autosave/panels/<id>.json` (the id is its close's
  run record, so the history row and the panel are the same event) and asks
  macOS to open the app in the background (`open -g -b`, by bundle id;
  `"prefs": {"app_id": "..."}` names another). Only when that fails is the
  notification posted instead.
- The running app looks at that directory every 3 seconds, which costs one
  `stat`, and reads `hatter panel list --json` when it changes, and once at
  start for events kept while it was not running.
- A new event is shown once the screen is unlocked: the window comes
  forward and the panel opens. Each event is shown once per run of the app.
  Events wait their turn, oldest first.
- Closing a panel without a choice leaves its event open, for 7 days. The
  Health tab's history links each open event's row (**Decide…**) back to
  its panel, and `hatter panel list` lists them.

### `panel list --json`

```json
{ "schema": 1, "generated": 1767268800, "dir": "<config dir>/autosave/panels",
  "panels": [ { "id": "watch-1767267000-4242-1234-1", "kind": "closed", "hat": "dev",
                "workspace": "webapp-docs", "at": 1767267000, "person": false } ] }
```

Newest first. `at` is epoch seconds. `person` is whether someone at the
window made it happen (always false for `closed`). `kind` names the event;
a new kind is a new kind of panel. `schema` goes up only when a field is
removed or changes meaning.

## Actions

![Snoozing a tab: the wake time, and the command it will run](gui-actions.png)

Each hat, group, workspace and running tab in the tree has a ⋯ button, and
so does each hat on the Credentials tab. It lists what can be done there.
Choosing one shows the exact `hatter` command it will run, with any value
it needs (a name, a wake time) filled in as you type; the button runs it, and
the dialog then shows its exit status and everything it printed. The tree
refreshes when the dialog closes. Inside a hat shown from its saved layout
(its server is unreachable) only the hat's own actions are offered.

The app holds a fixed list of actions, each one `hatter` command with holes
for the values (`gui/src-tauri/src/actions.rs`). The page sends an action's
name and its values, never a command. Each value is checked first: it must
not be empty, start with `-` (hatter would read it as an option), or hold a
control character; a window id is `@` and digits; an order or agent is one of
its words. Each goes in as one argument, with no shell. Anything else is
refused, and hatter is not run. A test checks this table against the list.

`group.new` also makes a workspace in the group and goes to it in cmux:
`hatter help group` has the details.

| Action | Command | Asks first |
|---|---|---|
| `workspace.new` | `hatter new <name> --group <group> --hat <hat>` | |
| `workspace.move` | `hatter new <session> --group <group> --hat <hat>` | |
| `workspace.rename` | `hatter rename <session> <name> --hat <hat>` | |
| `workspace.repair` | `hatter repair <session> --hat <hat>` | |
| `workspace.remove` | `hatter rm <session> --hat <hat>` | yes |
| `tab.new` | `hatter tab <session> [name] --hat <hat>` | |
| `tab.rename` | `hatter tab rename <session> <tab> <name> --hat <hat>` | |
| `tab.pin` | `hatter tab pin <session> <tab> --hat <hat>` | |
| `tab.unpin` | `hatter tab unpin <session> <tab> --hat <hat>` | |
| `tab.snooze` | `hatter snooze <session> <tab> <when> --hat <hat>` | |
| `tab.unsnooze` | `hatter unsnooze --hat <hat> <window>` | |
| `tab.hibernate` | `hatter hibernate <session> <tab> --hat <hat>` | |
| `tab.wake` | `hatter wake <session> <tab> --hat <hat>` | |
| `group.new` | `hatter group add <group> --hat <hat>` | |
| `group.rename` | `hatter group rename <group> <name>` | |
| `hat.restore` | `hatter restore <hat> --order <order>` | |
| `hat.login` | `hatter login <hat>` | |
| `creds.push` | `hatter creds push <sel> <hat>` | |
| `creds.clear` | `hatter creds clear <hat> <agent>` | yes |
| `sync` | `hatter sync` | |
| `panel.reattach` | `hatter panel reattach <event>` | |
| `panel.dismiss` | `hatter panel dismiss <event>` | |
| `queue.next` | `hatter next` | |
| `queue.back` | `hatter back` | |
| `queue.let-go` | `hatter next --let-go <sid>` | |
| `queue.keep-warm` | `hatter next --keep-warm <sid>` | |
| `queue.keep-warm-send` | `hatter next --keep-warm <sid> --yes` | yes |

`<tab>` is the tab's index in its workspace; a hibernated tab, which has
none, is woken by its name. `[name]` may be left out. Restore works on a whole hat (hatter
restores a group by restoring its hat). Each hat's Unassigned group is
hatter's own, so it offers nothing and is never offered as a place to move
a workspace to (see `hatter help group`).

**Asks first:** the action removes something, or types into a session
(`queue.keep-warm-send`, which the popover offers only under the cost that
`queue.keep-warm` printed). For one that removes, the dialog says exactly what
goes (the session and its hat, or which login and its hat), and the button
that runs it names it ("Remove dev-atlas"). The app runs it only when the
request repeats what goes as `confirm` (the session; the hat and the agent; the session's id),
and the page adds that only from that button, so none can start from
any other path in the page by mistake. It is a guard against mistakes, not a
lock: the page is the app's own.

**Questions hatter asks at a terminal.** hatter runs here with no terminal,
so none of its questions can wait for an answer. Each one these actions can
meet is answered another way:

- `restore` asks whether to keep the workspace order cmux shows or put back
  the saved one: the dialog asks instead and passes `--order current` or
  `--order stored`. Its follow-up, whether to record a kept order, is the
  `sync` action.
- `snooze` to a day or time ("tomorrow 9am") asks for your timezone the
  first time: without a terminal it stops and says to set one, once, with
  `hatter tz <zone>` in a terminal. A duration ("2h") needs none.
- `new` asks for a group, and for an unknown hat's ssh destination: the
  dialog always passes `--group` and `--hat`, and only offers hats hatter
  already knows.
- `group add` asks which hat: the dialog always passes `--hat`.

So no command needed a new flag. Logging in to a hat's Access
(`hatter login`) may open a browser, as it does from a terminal.

## Settings

![The Settings window](gui-settings.png)

On macOS, hatter > Settings (Command-comma) opens the Settings window; on
Windows, the tray menu does. The gear in the toolbar opens the same settings
inside the main window. A change applies at once in every window.

| Setting | Choices | Default |
|---|---|---|
| Refresh every | 5 seconds to 10 minutes | 5 seconds |
| Appearance | System, Light, Dark | System |
| Order hats by | Latest activity first, Name | Latest activity first |
| At start | Open if there is only one hat, All open, All closed | Open if there is only one hat |
| Filters on at start | Any of the Show only filters | None |
| On close | Keep hatter in the menu bar (tray on Windows) | On |
| Keys: Go to the next session | A key, or empty for off | Ctrl+Option+Cmd+N on macOS, Ctrl+Alt+Shift+N on Windows |
| Keys: Go back | A key, or empty for off | Ctrl+Option+Cmd+B on macOS, Ctrl+Alt+Shift+B on Windows |

The keys work whichever app is in front: each runs `hatter next` or
`hatter back` (`hatter help next` says what they do), and what it said
shows in the menu bar icon's tooltip. The app itself never comes forward. A
key is written as modifiers and a key joined by `+`, such as
`Ctrl+Alt+Cmd+N` or `Shift+F9`; `Cmd` is the Command key and `Alt` the
Option key. A key another app already holds is refused, and the keys before
stay in force.

Next is started before it is asked for: while a key is set for it, the app
keeps one `hatter next --armed` waiting, which has already connected to cmux,
and a press only tells it to go. cmux hangs up after 30 seconds, so it
connects afresh every 20 while someone is at the machine. The app starts another after each press,
every 10 minutes, and when `hatter` is replaced; when none is waiting, a press
runs a plain `hatter next`. The cmux CLI does its own authentication, so
neither the app nor hatter ever holds cmux's socket password.

cmux has no key of its own for these. Its shortcuts bind cmux's own actions;
a custom `command` action (a nightly feature) runs in the focused terminal
or a new tab, which would type into the session in front or open a tab per
press. The app's keys work in cmux too.

They are kept as JSON in `settings.json` in the app's config directory
(`~/Library/Application Support/<bundle id>` on macOS, `%APPDATA%\<bundle
id>` on Windows). A file that can't be read, or holds a setting the app does
not know, is ignored: the app starts with the defaults and says why in the
settings and under the filters. Saving from the app writes a good file again.

## Screenshots

`tools/gui-shot --out DIR` draws the page with headless Chrome (or Edge, or
Chromium; `--browser PATH` picks one) and writes a light and a dark PNG of each
of these to `DIR`: hats closed, hats open, a filter on, the Credentials tab,
the list (and one hat's list, sorted by context), the Health tab, a workspace's history, an open event's history, an event panel, the settings dialog, the Settings window, a tab's actions and one action's
form, the tree with every size band, and the popover at each step. `--only NAME` takes just some,
`--scheme light` or `dark` just one look. No window opens and focus never
moves, so it can run while someone works at the machine.

It needs no app: `gui/shot/stub.js` stands in for it, answering each command
from the example fixtures in `gui/src-tauri/tests/fixtures`, and the URL picks
what to show (`?open=all`, `?filters=needs`, `?view=creds`, `?view=health`,
`?history=dev/webapp-api` for a row's history link,
`?panel=<id>` for an open event's panel,
`?layout=list`, `?hat=dev`, `?sort=ctx` for the list, `?dialog=settings`, `?more=auth%20refactor&choose=Snooze…` for the ⋯ of
the thing named and one of its choices, `?warmth=all` for every size band, `?step=now` (or another step,
`empty`, `stale`, `overload` or `last-visit`) for the queue, `?mac=1`). An action's command is
drawn from the Actions table below, as the app would show it. The clock stands at the fixtures' time, the
toolbar leaves no room for the macOS window buttons unless asked, and a
command the stub can't answer puts a red banner across the shot. CI runs it on macOS and keeps the shots as the
`gui-shots` artifact. The pictures in this doc are its light shots.

The shots are Chromium's drawing, which is what Windows uses (WebView2).
macOS draws the app with WebKit, so its fonts and form controls differ a
little.

`tools/gui-live-shot --out DIR` takes the real macOS app instead, also
without a window on screen: it writes `live-hats-light.png` and
`live-hats-dark.png` of the starting view, drawn by WebKit from what the Rust
side read from a stand-in hatter that answers from the same fixtures. It runs
the app in shot mode (`HATTER_GUI_SHOT=<file.png>`, with
`HATTER_GUI_SHOT_THEME=light` or `dark`): the window is never shown, there is
no Dock or tray icon, and once the page has hatter's state WebKit writes its
own picture of the page and the app quits. A capture of the window from
outside (`screencapture -l`) can't do this: macOS stops drawing a window that
is hidden or covered, so it comes out blank. `--app` takes a bundle (started
with `open -g`, so focus never moves; the default is the release bundle from
`cargo tauri build --bundles app`) or the bare binary (run directly, as CI
does). The stand-in fails the run if the app asks hatter for anything but
the three reads.

It also writes `tray-<step>-light.png` and `-dark.png`, the menu bar item at
each step: with `HATTER_GUI_TRAY_SHOT=<directory>` the app draws them with
AppKit, on a stand-in strip rather than in the menu bar, and quits.

What neither tool shows still needs the window in front: the title bar and
window buttons, the menus, the tray, the About panel, and clicks that go
through to hatter.

## The logo

The icon is the gold hat from the README banner. [`gui/logo`](../gui/logo)
holds the drawings and how every icon size is made from them. macOS shows a
black version in the menu bar, which it tints to suit the bar.

## How the page reaches hatter

- The page is plain HTML, CSS and JavaScript in `gui/ui`, with no build step
  and nothing loaded from the network. Its Content Security Policy allows only
  the app's own files.
- The page calls a fixed list of commands in `gui/src-tauri/src/lib.rs`. Each
  runs `hatter` with arguments written there:
  - `state` runs `hatter state --json`.
  - `goto` runs `hatter ps <hat> --window <id> --go`. The two values come
    from the page, so they are checked first: a hat name that is not empty,
    does not start with `-` and has no control characters, and a window id
    of `@` and digits. Anything else is refused without running hatter. Each
    is passed as one argument, never through a shell.
  - `creds` runs `hatter creds list --json` and `creds_status` runs
    `hatter creds status --json`. Neither takes anything from the page, and
    neither document holds a token.
  - `queue` gives the last `hatter next --json` the app read, brought up to
    now. It runs nothing, like `queue_close` and `open_main`, which only
    hide the popover and show the main window.
  - `get_settings` and `set_settings` read and keep the settings. They run
    nothing. `set_settings` takes a whole settings object and checks every
    field against the table above before it keeps any: an unknown key, a
    value of the wrong type or out of range, refuses the lot. There is no
    setting for which `hatter` to run; that stays `HATTER_BIN`, so the page
    can't change what program the app starts.
  - A key runs a command from a fixed list (`KEY_ACTIONS` in
    `gui/src-tauri/src/settings.rs`: `hatter next`, `hatter back`). The
    settings choose only which key, never what it runs. Keys are registered
    from Rust, so the page is granted none of the global-shortcut plugin's
    permissions.
- Nothing listens on a port, so no other program or web page can drive it.
- The windows are granted only three of Tauri's own permissions
  (`gui/src-tauri/capabilities/default.json`): to listen for the app's
  events (settings changed, Refresh from the menu, the queue moving on) and to drag the window by
  its toolbar. Everything else is the app's own commands.
- The app refuses a state or creds document whose `schema` it does not know, rather than
  drawing a tree it may misread.
