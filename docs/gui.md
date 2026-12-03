# The hatter desktop app

An early desktop app that shows every hat, group, workspace and tab, and what
each tab's agent is doing. It is read-only for now. The plan is in
[#205](https://github.com/smcd-personal/hatter/issues/205).

## Build and run

You need Rust (`rustup`) and the Tauri CLI (`cargo install tauri-cli --locked`).

```sh
cd gui/src-tauri
cargo tauri build --bundles app       # macOS: target/release/bundle/macos/hatter.app
cargo tauri dev                       # run without bundling
cargo test                            # the Rust tests
```

The app runs the `hatter` on your machine. It looks on `PATH`, then in
`~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, because an app started
from Finder gets only the system directories. Set `HATTER_BIN` to the full path
of a `hatter` to use that one instead. The same directories are added to the
`PATH` hatter runs with, since it needs `jq`, `ssh` and `perl`.

Windows builds in CI, but has no hatter to run yet:
[#164](https://github.com/smcd-personal/hatter/issues/164).

## What it shows

The tree from [`hatter state --json`](state-json.md), refreshed on its own.
Each tab's status has a word and a mark as well as a colour. A hat whose server
does not answer shows its saved layout, marked as possibly out of date, with
the reason.

A refresh waits at least 5 seconds after the last one ended, and longer when
hatter is slow: the app spends no more than a fifth of its time running hatter.
The Refresh button asks at once.

Closing the window hides it. The tray or menu bar icon shows it again, and its
menu has Quit.

## How the page reaches hatter

- The page is plain HTML, CSS and JavaScript in `gui/ui`, with no build step
  and nothing loaded from the network. Its Content Security Policy allows only
  the app's own files.
- The page calls a fixed list of commands in `gui/src-tauri/src/lib.rs`. Each
  runs `hatter` with arguments written there, never text the page sent. Today
  there is one, `state`, which runs `hatter state --json`.
- Nothing listens on a port, so no other program or web page can drive it.
- The app refuses a state document whose `schema` it does not know, rather than
  drawing a tree it may misread.
