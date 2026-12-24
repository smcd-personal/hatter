# `hatter state --json`

One JSON document with every hat, group, workspace and tab, and the status of
each tab. It is for programs: a GUI, a picker, a script. People have
`hatter list`, `hatter ps` and the rack.

```sh
hatter state --json              # every hat
hatter state --json --hat dev    # one hat
```

The command exits 0 whether or not each hat's server answers. A server that is
down shows up as `reachable: false`. A server that takes the connection and
then hangs is given a set time, and then counts as down. `hatter --help` says
how long, and how to change it with `HATTER_SERVER_TIMEOUT`; anything but a
whole number, 0 included, leaves it as it was. The cap uses `perl`, which
macOS and most Linux systems have. Without `perl` there is no cap. Every
server is asked at once, so the whole run takes about as long as the slowest
server.

This page is the only description of the schema. `hatter ps --json` uses the
same [agent fields](#agent).

## Versioning

`schema` is a whole number. It goes up when a field is removed or renamed,
or when a value changes meaning. Adding a field does not change it, so
ignore fields you don't know about.

## Document

```json
{
  "schema": 1,
  "generated": 1767268800,
  "hats": [ <hat>, ... ]
}
```

| Field | Type | Meaning |
|---|---|---|
| `schema` | number | The schema version, 1 for this page |
| `generated` | number | When the document was made, in epoch seconds by this machine's clock |
| `hats` | array | One [hat](#hat) per configured hat, sorted by name. With `--hat`, just that one |

## Hat

| Field | Type | Meaning |
|---|---|---|
| `name` | string | The hat's name |
| `ssh` | string or null | Its ssh destination, `user@host` |
| `color` | string or null | Its colour from the config |
| `reachable` | boolean | The server answered over ssh |
| `why` | string or null | Why the hat is not `live`: why ssh failed (`connection refused`, `timed out`, `no answer in 30s`, ...), what the server reported (`tmux is not running`), or that the hat has no usable ssh destination. Null when `live` |
| `live` | boolean | The tree below comes from the server. When false, it is the **saved layout** from the config, and the live-only fields below are null |
| `groups` | array | The hat's [groups](#group): its Unassigned group first, as cmux shows it, then the rest in the order the config keeps them |
| `ungrouped` | array | [Workspaces](#workspace) running on the server that no group records. Always empty when `live` is false |

## Group

| Field | Type | Meaning |
|---|---|---|
| `key` | string | The group's key in the config. Unique across all hats |
| `name` | string | The name shown, which is the key unless the group has its own name |
| `color` | string or null | The group's colour |
| `icon` | string or null | The group's icon |
| `unassigned` | boolean | True for the group hatter keeps for workspaces nobody placed |
| `workspaces` | array | Its [workspaces](#workspace), in saved order |

## Workspace

A workspace is a tmux session.

| Field | Type | Meaning |
|---|---|---|
| `name` | string | The tmux session's name |
| `running` | boolean or null | The session exists on the server. Null when the hat is not `live` |
| `mirrored` | boolean or null | A client is mirroring it in control mode, the way cmux does. Null when not `live` |
| `clients` | number or null | Clients attached to it, mirrors included. Null when not `live` |
| `tabs` | array | Its [tabs](#tab) |

When the hat is `live`, `tabs` lists the windows that are running, in index
order, then the snoozed tabs that came from this workspace, then the
hibernated ones. A saved tab that is not running is not listed. When the hat
is not `live`, `tabs` lists the saved tabs.

A workspace that the config records in more than one of a hat's groups is
listed once, in the last of them, the group `hatter ps` shows. A snoozed tab
with no record of its own workspace stays in the snooze box, which appears in
`ungrouped` as a workspace named `hatter-snooze`.

## Tab

A tab is a tmux window.

| Field | Type | Meaning |
|---|---|---|
| `index` | number or null | The window's index in its session. Null for a snoozed, hibernated or saved tab |
| `window_id` | string or null | The tmux window id, such as `@12`. A snoozed tab still has one. Null for a hibernated or saved tab |
| `title` | string | The window's name. Empty when it has none |
| `pinned` | boolean | The tab is pinned |
| `snoozed` | object or null | `{"until": <epoch seconds or null>}` when the tab is snoozed. `until` is null when only the tab's record says it is snoozed |
| `hibernated` | object or null | `{"since": <epoch seconds or null>}` when the session is hibernated and has no window. A hibernated session wakes only when you wake it, so it has no wake time |
| `active` | number or null | When the agent last said anything, or you did: the last message in its transcript, in epoch seconds. The same moment `agent.idle` counts from. Null for a shell tab, a saved tab, or when nothing is known |
| `agent` | object or null | The [agent fields](#agent). Null for a saved tab |

## Agent

These are the status fields of a tab. They appear as `agent` in `hatter state --json`
and in each row of `hatter ps --json`, with the same values. A `ps --json`
row also has `hat`, `group`, `workspace`, `tab` (the title, with `* ` in
front when pinned) and `window_id`.

Every value is a string, except `blocked` and `cache`. A value that is not known is `-`,
except `session_id`, which is empty.

| Field | Meaning |
|---|---|
| `status` | `approval` or `question`: the agent is asking you something. Nothing clears either when you answer, so hatter records when it was set, and once the agent moves past it (a tool call opened after it, or with none open, any line after it) it no longer stands (#434). A Codex tab's flag always stands. `waiting`: its turn ended. `working`: a tool call has no result yet, or the transcript moved in the last 30 seconds. `idle`: waiting for an hour or more. `snoozed`, `asleep`: a snoozed tab, a hibernated session. `shell`: no agent runs in the tab |
| `blocked` | True while the agent is stopped mid-turn on a dialog: status `approval` or `question` with a tool call still open, as a permission prompt, AskUserQuestion or an MCP elicitation leaves it. False for a turn that ended by asking, for every other status, and for Codex tabs, whose transcripts hatter does not read |
| `model` | The model of the last turn, shortened: `opus-5.5`. `codex` for a Codex tab with nothing more known |
| `ctx` | Context in use: the last turn's whole input, cached or not, such as `142k` or `1.2M` |
| `idle` | Time since you or the agent last said anything, such as `5m`, `2h30m` or `3d` |
| `age` | Time since the session's first message, across resumes |
| `cwd` | The working directory, with the home directory shown as `~` |
| `last_prompt` | The last thing you typed, cut to 300 characters |
| `session_id` | The Claude session id. Empty when no agent runs |
| `cache` | The session's [prompt cache](#cache): an object, or null for a shell tab and a Codex tab |

## Cache

How long a Claude session's prompt cache has before it goes cold, or before
Claude Code compacts the session while it sits idle, and what is lost then.
It comes from Claude Code's status line input, which `hatter provision` taps
with `hat-statusline` (see `hatter help provision`). A session that has not
run the status line since, or a status line set in a project's settings,
shows `unknown`.

Numbers are whole numbers or null. Every time is epoch seconds by the
hat's own clock, and every `*_in` is seconds from `now`, also the hat's
clock: count down from when you read the document, and the clocks of
different machines never need to agree.

| Field | Meaning |
|---|---|
| `state` | `warm`: cached, with a deadline. `cold`: past expiry, nothing cached, or compacted with no reply since (the compaction's own request renews the expiry, but the next prompt starts from the summary and reuses none of that cache); no deadline. `unknown`: no claim, and no deadline |
| `why` | Why `unknown`: `no status line data` (hat-statusline has not run for this session: the hat is not provisioned, the session has not drawn its status line since, or a project or local settings file sets a status line of its own, which provision warns about), `no cache data` (the session has had no response, or Claude Code is older than 2.1.251), or `stale` (the transcript has a reply from the agent more than 2 minutes newer than the status line's last run, so a request went unrecorded; a prompt or a long tool call alone does not count). Null otherwise |
| `now` | The hat's clock when the document was made |
| `observed` | When the status line last ran. An old value is fine: an idle session's status line does not run, and what it recorded still holds |
| `age` | `now - observed` |
| `ttl` | The cache lifetime in force: 3600 or 300 |
| `last_request` | When the cache was last written or read: its expiry less `ttl` |
| `expires_in` | Seconds until the cache goes cold. Null unless `warm` |
| `idle_compacts` | Claude Code will compact the session at `idle_compacts_in`: the turn has ended (status `waiting`, never `approval` or `question`), the agent runs, the cache lives an hour, context is at least the idle threshold, and auto-compaction and idle compaction are on. False once that moment passes with no compaction seen: the deadline is then the expiry again |
| `idle_compacts_in` | Seconds until idle compaction, 55 minutes after `last_request`. Null unless `idle_compacts` |
| `deadline_in` | The earlier of `idle_compacts_in` and `expires_in`. Null unless `warm` |
| `loss` | What is lost at the deadline: `context` (compacted) or `money` (the next prompt writes `recache_tokens` to the cache again). Null unless `warm` |
| `recache_tokens` | Tokens the next prompt writes again if the cache is cold by then |
| `ctx` | Context in use, in tokens: from the status line, else from the transcript |
| `window` | The auto-compact window this session runs with. Read from the session itself on Claude Code 2.1.336 and later, so a session resumed past 400K shows its 1M window |
| `limit` | Where the session compacts by size: `window` less 33K (about 367K on 400K, 967K on 1M). With auto-compaction off, the model's window, where it stops instead |
| `band` | `light` (under 150K), `heavy` (150K up to the idle threshold), `idle` (at least the idle threshold, with idle compaction on), `limit` (within 30K of `limit`) |
| `compacted` | `{"at": <epoch>, "trigger": "auto", "manual" or null}`: the last compaction the transcript records. Null when it records none. A compaction is never inferred from the clock |

The idle threshold is 200K, or `CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS` (at
least 100K) in the environment Claude Code runs with. `idleCompaction` and
`autoCompactEnabled` are read from the user settings file Claude Code reads
on the hat; `DISABLE_AUTO_COMPACT` and `DISABLE_COMPACT` from Claude Code's
environment.
