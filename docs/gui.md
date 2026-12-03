# The hatter desktop app

An early desktop app that shows every hat, group, workspace and tab, and what
each tab's agent is doing, and takes you to any running tab. A second view
shows every agent login and each hat's token state. Other actions are
[#215](https://github.com/smcd-personal/hatter/issues/215). The plan is in
[#205](https://github.com/smcd-personal/hatter/issues/205).

![The app showing two example hats, one open](gui.png)

## Build and run

You need Rust (`rustup`) and the Tauri CLI (`cargo install tauri-cli --locked`).

```sh
cd gui/src-tauri
cargo tauri build --bundles app       # macOS: target/release/bundle/macos/hatter.app
cargo tauri dev                       # run without bundling
cargo test                            # the Rust tests
node ../tests/page.test.js            # the page: tree, order, filters, keys, refresh
node ../tests/settings.test.js        # the settings form
node ../tests/creds.test.js           # the Credentials tab
node ../tests/stub.test.js            # the screenshot stub answers every command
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

One run of hatter at a time. The next starts the Refresh every setting (5
seconds unless you change it) after the last one ended, and later when hatter
is slow: the app spends no more than a fifth
of its time running hatter. The Refresh button asks at once; pressed during a
run, it gets one more run when that one ends. A run that takes more than 90
seconds is stopped and reported. Nothing runs while the window is hidden, and
showing it refreshes, since each run reaches every hat over ssh.

Closing the window hides it. The tray or menu bar icon shows it again, and its
menu has Settings and Quit. With Keep hatter in the menu bar (or tray) turned
off, closing the window quits instead.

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
while the Credentials tab shows. Pushing and clearing logins are actions,
[#215](https://github.com/smcd-personal/hatter/issues/215).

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

They are kept as JSON in `settings.json` in the app's config directory
(`~/Library/Application Support/<bundle id>` on macOS, `%APPDATA%\<bundle
id>` on Windows). A file that can't be read, or holds a setting the app does
not know, is ignored: the app starts with the defaults and says why in the
settings and under the filters. Saving from the app writes a good file again.

## Screenshots

`tools/gui-shot --out DIR` draws the page with headless Chrome (or Edge, or
Chromium; `--browser PATH` picks one) and writes a light and a dark PNG of each
of these to `DIR`: hats closed, hats open, a filter on, the Credentials tab,
the settings dialog and the Settings window. `--only NAME` takes just some,
`--scheme light` or `dark` just one look. No window opens and focus never
moves, so it can run while someone works at the machine.

It needs no app: `gui/shot/stub.js` stands in for it, answering each command
from the example fixtures in `gui/src-tauri/tests/fixtures`, and the URL picks
what to show (`?open=all`, `?filters=needs`, `?view=creds`,
`?dialog=settings`, `?mac=1`). The clock stands at the fixtures' time, the
toolbar leaves no room for the macOS window buttons unless asked, and a
command the stub can't answer puts a red banner across the shot. CI runs it on macOS and keeps the shots as the
`gui-shots` artifact. The pictures in this doc are its light shots.

The shots are Chromium's drawing, which is what Windows uses (WebView2).
macOS draws the app with WebKit, so its fonts and form controls differ a
little. What only the real app shows still needs it: the title bar and window
buttons, the menus, the tray, the About panel, and anything that crosses into
Rust (a command, an event, a permission).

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
  - `get_settings` and `set_settings` read and keep the settings. They run
    nothing. `set_settings` takes a whole settings object and checks every
    field against the table above before it keeps any: an unknown key, a
    value of the wrong type or out of range, refuses the lot. There is no
    setting for which `hatter` to run; that stays `HATTER_BIN`, so the page
    can't change what program the app starts.
- Nothing listens on a port, so no other program or web page can drive it.
- The windows are granted only three of Tauri's own permissions
  (`gui/src-tauri/capabilities/default.json`): to listen for the app's
  events (settings changed, Refresh from the menu) and to drag the window by
  its toolbar. Everything else is the app's own commands.
- The app refuses a state or creds document whose `schema` it does not know, rather than
  drawing a tree it may misread.
