# The hatter desktop app

An early desktop app that shows every hat, group, workspace and tab, and what
each tab's agent is doing, and takes you to any running tab. Other actions are
[#215](https://github.com/smcd-personal/hatter/issues/215). The plan is in
[#205](https://github.com/smcd-personal/hatter/issues/205).

![The app showing two example hats](gui.png)

## Build and run

You need Rust (`rustup`) and the Tauri CLI (`cargo install tauri-cli --locked`).

```sh
cd gui/src-tauri
cargo tauri build --bundles app       # macOS: target/release/bundle/macos/hatter.app
cargo tauri dev                       # run without bundling
cargo test                            # the Rust tests
node ../tests/page.test.js            # the page: tree, filters, keys, refresh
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
Each tab's status has a word and a mark as well as a colour, and each hat says
how many of its tabs need you. A hat whose server does not answer shows its
saved layout, marked as possibly out of date, with the reason.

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

**Keyboard.** Tab moves between the controls and the tabs you can go to. On a
tab, Up and Down move to the previous and next, Home and End to the first and
last, and Enter or Space goes there. The tab that has focus keeps it when the
tree refreshes. Each tab is labelled for screen readers with its name, status,
workspace and hat. Only messages about going to a tab and errors are
announced, not each refresh.

One run of hatter at a time. The next starts at least 5 seconds after the last
one ended, and later when hatter is slow: the app spends no more than a fifth
of its time running hatter. The Refresh button asks at once; pressed during a
run, it gets one more run when that one ends. A run that takes more than 90
seconds is stopped and reported. Nothing runs while the window is hidden, and
showing it refreshes, since each run reaches every hat over ssh.

Closing the window hides it. The tray or menu bar icon shows it again, and its
menu has Quit.

## How the page reaches hatter

- The page is plain HTML, CSS and JavaScript in `gui/ui`, with no build step
  and nothing loaded from the network. Its Content Security Policy allows only
  the app's own files.
- The page calls a fixed list of commands in `gui/src-tauri/src/lib.rs`. Each
  runs `hatter` with arguments written there:
  - `state` runs `hatter state --json`.
  - `goto` runs `hatter ps <hat> --window <id> --go`. The two values come from
    the page, so they are checked first: a hat name that is not empty, does
    not start with `-` and has no control characters, and a window id of `@`
    and digits. Anything else is refused without running hatter. Each is
    passed as one argument, never through a shell.
- Nothing listens on a port, so no other program or web page can drive it.
- The window is granted none of Tauri's own permissions
  (`gui/src-tauri/capabilities/default.json`), only the app's commands.
- The app refuses a state document whose `schema` it does not know, rather than
  drawing a tree it may misread.
