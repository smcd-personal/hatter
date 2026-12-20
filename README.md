# hatter

<p align="center">
  <img src="banner.svg" alt="A wizard hat with terminal boxes inside it - bash, claude, codex, tmux, ssh, cmux and git - and two more hats behind it." width="640">
</p>

Which hat are you wearing right now?

`hatter` keeps a persistent, multi-machine terminal workspace that survives
losing the client, the network, or the whole laptop. Your work lives in tmux
sessions on servers you already own; the terminal on your desk is a disposable
projection of them, rebuilt from a single config file.

```
hatter
```

<p align="center">
  <img src="rack.svg" alt="The hatter rack: three hats - dev, ops and personal - each with its ssh destination, whether its tmux server is up, and the Claude login it holds, with its health (ok, low or spent); below them six logins with 5h and 7d capacity bars, percentages and reset times, and the hats holding each." width="900">
</p>


## The model

Four nouns, and one of them is the idea:

| Term | Meaning |
|---|---|
| **hat** | a login: one `user@host`, one ssh connection, one tmux server, one terminal window. "I'm wearing my work hat." |
| **group** | a project or area inside one hat |
| **workspace** | a tmux session, named as you type it (`hatter help new`) |
| **tab** | a tmux window inside that session |

No workspace runs outside a group: a running session that no group records
goes into its hat's **Unassigned** group, which hatter manages itself and
removes once it is empty (`hatter help group`).

The config records which hat owns each workspace, and so which window and ssh
connection it lands in. A name like `dev-parser` also says it, which is how a
session the config does not record finds its hat.

**The server is the source of truth. The client is disposable.** Everything real
runs in remote tmux. `hatter sync` records the live layout, in the order cmux
shows it (`hatter help sync`), into `~/.config/hatter/config.json`;
`hatter restore` rebuilds the client from it.
Reboot your laptop, reinstall the OS, switch machines: clone the config and
restore. Closing a workspace in the client does not forget it: sync keeps any
session still running on its server, and `hatter rm` ends one for good
(`hatter help sync` has the details).

## What it does

- **Persistence on both ends.** Each hat's server rebuilds its windows after a
  reboot, each agent resuming its own conversation, with tmux-resurrect
  snapshots as a fallback; the config covers the client side. Restored tabs start at the size cmux last used rather than tmux's
  80x24, and `hatter restore` resizes any still stuck there
  (`hatter help resize`).
- **Logging out cannot destroy a tab.** Every pane runs its login shell in a
  loop, so a stray ctrl-D hands back a fresh prompt. Two deliberate ways out:
  `bye`, or `exit 99`.
- **Credentials stay on your machine.** Claude Code logins live in your
  OS keychain, Codex logins in one `~/.codex-<name>` home each, and either is
  pushed to a hat over ssh when that server needs one.
  Nothing is written to disk on either side, and no shell server is ever asked
  to log in. One login can sit on as many hats as you like (`creds push a
  --all` puts it on every one), while a hat holds exactly one at a time,
  because Claude Code reads a single credentials file. Above, `dev` and `ops`
  draw on the same pool of five work logins while `personal` keeps its own;
  the `->` column says which hats hold what right now.
- **Autosave and backup.** Rolling snapshots of the config plus one frozen
  checkpoint per 8 hours; `hatter backup` is a real git commit to a remote you
  control, and `hatter sync` offers to take one when it is done.
- **The hat rack.** `hatter` on its own opens an interactive walk down
  hat › group › workspace › tab, naming each level as you go, so the
  vocabulary is learned by looking around.
- **Plain text when you need it.** Colour can be turned off with `NO_COLOR`,
  and the symbols a screen reader would read out one by one with plain mode;
  `hatter help plain` says how.

## Status

Working bash implementation, in daily use, macOS client. `bin/hatter` is that
tool. The plan for what comes next (a typed port, a client-adapter interface so
it is not tied to one terminal, Windows and Linux clients) is in
[EPIC.md](EPIC.md) and [issues/](issues/).

Client support today is [cmux](https://cmux.com) for the full layout, and
[WezTerm](https://wezterm.org) on Windows, macOS and Linux for reaching any hat
through a picker - a plugin in [plugin/](plugin/init.lua) that needs no bash, so
Windows works without WSL. `hatter attach` does the same from any terminal,
Termux on Android included. The
adapter interface (issue 2) is what will let `restore` and `sync` drive WezTerm,
wmux and a headless mode too.

## Requirements

- A client machine with `ssh`, `jq`, and a supported terminal
- One or more servers reachable over ssh, running `tmux`
- Optional: [claude-swap](https://pypi.org/project/claude-swap/) for the
  credential features

## Install

Three guides, depending on which terminal you have:

- **[macOS with cmux](docs/install-cmux-macos.md)**: the full-feature path.
  cmux is the only client hatter drives end-to-end today, and it is macOS-only.
- **[Windows, macOS or Linux with WezTerm](docs/install-wezterm.md)**:
  installing WezTerm, ssh and your config, then a picker that opens any
  workspace on any hat. On Windows it needs no WSL. `restore` and `sync` for
  WezTerm are [#4](https://github.com/smcd-personal/hatter/issues/4).
- **[Android, in Termux](docs/install-android.md)**: one installer, then
  `hatter` opens a picker of your hats and their workspaces. Home-screen
  shortcuts, a tmux-friendly key row, and mosh if you want it.

A desktop app that shows every hat at a glance is in progress: see
[docs/gui.md](docs/gui.md).

The short version, once your terminal is sorted:

```sh
git clone https://github.com/smcd-personal/hatter
install -m 755 hatter/bin/hatter ~/.local/bin/hatter
hatter/tools/manpage.py -o ~/.local/share/man/man1/hatter.1   # man hatter

hatter hat add dev --ssh you@shell.work.com
hatter provision dev
hatter atlas --group "Atlas"
```

`hatter update` keeps it current later: it pulls main and reinstalls.

Restoring on a new machine is a clone and one command:

```sh
git clone <your-config-remote> ~/.config/hatter
hatter restore
```

`hatter --help` explains every command; `hatter help <command>` goes deeper.
`man hatter` has the command list and this README in one page.

## Contributing

Pull requests are welcome. Small fixes can go straight to a PR; for anything
bigger, open an issue first. The contribution that matters most is a new
client adapter; see [CONTRIBUTING.md](CONTRIBUTING.md). Report security
problems privately, as described in [SECURITY.md](SECURITY.md).

## Licence

MIT. See [LICENSE](LICENSE).
