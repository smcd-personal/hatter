# `hatter next --json`

The queue of Claude sessions to attend to before their prompt cache goes
cold or Claude Code compacts them, as one JSON document. People have
`hatter next --list`; `hatter help next` says how the queue is kept.

```sh
hatter next --json                  # the queue, from the tab cmux has focused
hatter next --json --here <id>      # as seen from that Claude session
hatter next --json --refresh        # read the hats first, and wait for it
hatter next --json --no-refresh     # go by the copy there is: never reaches a server
```

It is built from the [cache fields](state-json.md#cache) of
`hatter state --json`. This page is the only description of the queue's
schema and rules.

## Versioning

`schema` is a whole number. It goes up when a field is removed or renamed,
or when a value changes meaning. Adding a field does not change it.

## Document

| Field | Meaning |
|---|---|
| `schema` | 1 |
| `now` | When the queue was worked out, epoch seconds on this machine |
| `fetched` | When the hats were last read, or null before the first read |
| `age` | `now` less `fetched`: how far behind the queue may be |
| `stale` | True when that read is over 3 minutes old, or there is none. A stale queue offers nothing: `queue`, `give_up`, `lost` and `short` are empty |
| `visit` | Seconds one visit counts: 180 until 10 visits are measured, then their median (at least 30) |
| `counts` | Every Claude session in the last read, whether or not it is queued: `{working, warm, cold}`, by status and by cache state. A working session is usually warm too. Null when stale |
| `here` | Where the user is: `{session_id, hat, group, workspace}`, any of them null, or null when it is not known. The tab cmux has focused names the session by its tab name, else by its tmux window: cmux usually shows the title the agent set, not the window name |
| `current` | The session the user is in, as an [entry](#entry), or null. It is never in `queue`. Its `step` comes from its time left, not slack, and is null unless its cache is warm |
| `queue` | The sessions to attend to, in order. Each is an entry with `position`, from 1 |
| `overload` | True when not every deadline can be met |
| `give_up` | When overloaded: every session to give up so the rest can be reached. Each has `under_visit`: true when it has less than one visit left itself, so it is here whatever else is queued. Going there now may still save it: show it as urgent, not as too late |
| `lost` | Sessions whose deadline passed while they were waiting: one line each, kept 15 minutes |
| `short` | Sessions on a 5 minute cache, shown with their time left but not queued (quiet mode, the default; `"prefs": {"short_cache_quiet": "off"}` queues them) |
| `let_go` | Candidates let go with `hatter next --let-go`: not queued, not given up, never lost, until their next request (#389) |

## Entry

| Field | Meaning |
|---|---|
| `session_id` | The Claude session |
| `hat`, `group`, `workspace`, `tab` | Where it is. `group` is null for a workspace in no group |
| `window_id` | The tmux window, such as `@12` |
| `status` | `approval`, `question`, `waiting` or `idle`, as in `state --json` |
| `blocked` | Stopped mid-turn on a dialog, as `blocked` in `state --json` |
| `left` | Seconds to its deadline: the earlier of the cache's expiry and idle compaction. Null on a lost line |
| `slack` | Seconds before the user must go to it: `left`, less one visit for each session ahead of it in `queue`, less one for itself. Null for `current` and on a lost line |
| `step` | `calm` (slack over the urgent line), `heads-up` (the urgent line or less), `soon` (5 or less), `now` (2 or less), `lost` (deadline passed) |
| `loss` | What the deadline takes: `context` (compacted) or `money` (the next prompt writes `recache_tokens` again) |
| `ctx`, `recache_tokens`, `ttl` | Context in use, tokens re-cached if cold, and the cache lifetime (3600 or 300) |
| `passed` | Left with Next in the last two days, answered since or not: it waits behind the sessions not visited since (round robin) |
| `band` | The size band from [`state --json`](state-json.md#cache): `light`, `heavy`, `idle` or `limit`, or null |
| `let_go` | Let go and not back yet. In `let_go` always true; on `current`, whether the session you are in is let go |
| `held` | Left with Next within the hold (5 minutes, `prefs.next_pass_hold_minutes`): it has given up its deadline claim (#426) |
| `why` | A few words on why it is where it is |

## Rules

**Candidates.** A session is in the queue when its cache is warm, it has a
deadline, and it is waiting on the user (`approval`, `question`, `waiting`,
`idle`). Working, cold, snoozed and unknown (stale) sessions are not.

**Order.** Earliest deadline first. Ties go to context loss before money,
then to the larger session.

**Blocked, round robin and nearness.** The queue prefers, place by place, a
session blocked on a dialog (`blocked`, and not held: #434), then a session
never left with Next, then the one left longest ago (so a session you
answered and moved on from waits until the others have been visited;
sessions that start waiting keep going ahead of it until its slack runs
short), then one near the current tab: same workspace, then same group, then
same hat (workspace and group are compared only within one hat). A preferred
session is placed only if the order that results, with the rest in deadline
order, leaves every session either over the urgent line of slack or with no less
slack than plain deadline order gives it. The test is per session: one
session short on time keeps its place in deadline order, and round robin
still orders the others around it (#415). Otherwise the earliest deadline is
placed, and a passed-over session moves back to the front; its `why` says
so.

**The hold after Next.** For 5 minutes after the user leaves a session with
Next, it is held: it gives up its deadline claim and the room test skips it,
so it waits its turn behind every session not left since, however short its
time (#426). Without this, two short sessions left with Next would take the
front in turn and Next would switch between them. Once the hold ends, a short
session may move back to the front again, at most once per hold. A held
session can run out of time while it waits: leaving it with Next is taken as
the user's choice, and the hold is kept short for that reason.
`"prefs": {"next_pass_hold_minutes": 10}` sets it (whole minutes, 1 to 720;
anything else is 5).

**Overload.** Walking in deadline order, when a session cannot be reached
(its slack would go below 0), the least valuable session so far is given up.
Reach is judged with the longer of `visit` and the upper quartile of
measured visits, so a run of long visits flags overload before it happens.
Value is `ctx` for context loss, weighed three times, and `recache_tokens`
for money. A session with less than one visit left does not
fit a whole visit, so it is always given up, alone or not (`under_visit`),
and `hatter next` passes it by; a prompt sent there before its deadline
still saves it.

**Let go.** `hatter next --let-go` marks a session as not worth keeping. The
mark holds until the session makes a request after it was set, so answering
it or keeping it warm brings it back. Until then it is in `let_go`, and no
step, give-up or lost line is raised for it.

**Lost.** A session in the queue whose deadline passes is lost: compacted
after its last request, or with no request before its deadline. A request
before the deadline saved it. A compaction after its last request is a loss
even when it comes a little before the deadline, since Claude Code's idle
compaction timing is approximate; the session then reads cold and leaves the
queue with its lost line.

## Files

Under `~/.local/state/hatter/queue/` (`$XDG_STATE_HOME` when set):

| File | Written by | Holds |
|---|---|---|
| `snapshot.json` | the autosave timer, every minute; the watcher, 5 and 20 seconds after you leave a tab, workspace or window, or cmux, however you leave (#410); and `next` when its copy is over 50 seconds old (in the background) | the last read of the hats |
| `passed` | `hatter next` | `<session id> <epoch>` lines, one per session, the session it left and when; a line outlasts the session's requests, and lines over two days old are dropped |
| `back` | `hatter next` | where it left from, `<window>\|<workspace>\|<pane>\|<surface>` as cmux ids; `hatter back` goes there and removes it |
| `visit-seconds` | `hatter next` and `hatter back`, as a visit ends | one whole number of seconds, at least 30: the median of the last 50 visits, once there are 10 |
| `visit-open` | `hatter next` | `<session id> <epoch>`: the visit Next just started. The next Next from that session, or Back, ends it |
| `stats/visits` | the same | `<arrived> <left> <session id> <sent>` lines: one visit each, ended by the next Next from that session, or by Back. `sent` is 1 when the session made a request since it arrived, `?` until a later read says. Under 3 seconds, over 30 minutes, over 10 minutes when Back ends it, or left from another tab is not a visit |
| `stats/visit-hi` | the same | the upper quartile of those visits, in seconds |
| `stats/deadlines` | each read of the hats | `<epoch> <session id> <outcome> <tokens>` lines: `met` (a request before the deadline; tokens: the context kept), `recached` (cache gone cold; tokens written again), `compacted` (tokens: the context it had), `let-go` (lost after being let go) |
| `stats/skips` | each read of the hats | `<epoch> <session id> <status> <snoozed> <running> <tokens>`: an idle compaction that was due, with no compaction and no request seen, and what was known of the session then |
| `let-go` | `hatter next --let-go` | `<session id> <epoch>` lines: when each session was let go; lines over a week old are dropped |
| `keep-warm-pending` | `hatter next --keep-warm` without a terminal | `<session id> <epoch>`: the first step, which `--yes` within 2 minutes confirms |
| `keep-warm.log` | `hatter next --keep-warm` | `<epoch> <session id> <outcome>` lines, the last 500: `sent`, `kept` (its request was seen), `unseen` (none within 90 seconds) or `failed` (not sent) |
| `rows.json` | the watcher | the cmux sidebar rows it has coloured (`hatter help autosave`), by workspace id, each with the colour and progress the row had before; empty when none is |

**The urgent line** is 30 minutes. `"prefs": {"next_urgent_minutes": 45}` sets it, in whole minutes from 1 to 720; anything else is 30. It is where `heads-up` starts and where deadline order takes over from round robin and nearness.

The timer's and the watcher's reads are turned off with `"prefs": {"next_queue": "off"}`.

The files under `stats/` are each cut to their newest 2000 lines. They stay
on this machine and are never sent anywhere; `hatter next --stats` reads
them.
