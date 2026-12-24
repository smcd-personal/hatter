# `hatter creds --json`

Two JSON documents about agent logins, for programs such as the desktop app's
Credentials tab. People have `hatter creds` and `hatter creds status`.

```sh
hatter creds list --json          # the logins on this machine (also: hatter creds --json)
hatter creds status --json        # what each hat holds, asking every hat at once
hatter creds status --json dev    # one hat
```

Neither document holds a token or any part of one. `list --json` reads
usage the way `hatter creds` does: it may start a short `codex app-server`
for each Codex login not out on a hat, and caches the answer for two
minutes.

They carry what the text
commands print: who a login is, how much of its usage is left, and whether a
hat's copy is still good.

`schema` is a whole number, 1 for this page. It goes up when a field is
removed or renamed, or a value changes meaning. Adding a field does not change
it, so ignore fields you don't know about.

## `creds list --json`

```json
{ "schema": 1, "generated": 1767268800, "cswap": true,
  "logins": [ <login>, ... ], "hats": [ <hat>, ... ] }
```

| Field | Type | Meaning |
|---|---|---|
| `generated` | number | When the document was made, epoch seconds |
| `cswap` | boolean | cswap is installed. Without it there are no Claude logins |
| `logins` | array | Claude logins best first, as `hatter creds` ranks them, then Codex logins in home order |
| `hats` | array | Each enabled hat, in config order, and what it was last given |

### Login

| Field | Type | Meaning |
|---|---|---|
| `agent` | string | `claude` or `codex` |
| `letter` | string | The letter `hatter creds push` takes |
| `slot` | string | The cswap slot number, or the Codex home's name (`~/.codex-<name>`) |
| `email` | string | Who the login is |
| `org` | string or null | The Claude organisation id or the ChatGPT workspace id |
| `role` | string or null | `personal` or `team` |
| `label` | string or null | The organisation's name, or the Codex plan |
| `windows` | object | `five_hour` and `seven_day`, each a [window](#window) |
| `health` | string | The lowest window: `ok`, `low`, `spent`, or `unknown` when none is known |
| `active` | boolean | In use on this machine |
| `best` | boolean | The one bare `hatter creds push` would send |
| `hats` | array | Names of the hats holding it |

### Window

| Field | Type | Meaning |
|---|---|---|
| `state` | string | `ok` (half or more left), `low`, `spent` (none left), `none` (the plan has no such window), `unknown` (the reading failed), `on_hat` (a Codex login out on a hat, not read from here) |
| `left` | number or null | Percent of the window left, when known |
| `resets_in` | number or null | Seconds until it resets, when known |

### Hat (list)

| Field | Type | Meaning |
|---|---|---|
| `name`, `ssh` | string, string or null | The hat and its ssh destination |
| `claude` | object or null | `{email, org, pushed_at}`: the Claude login last pushed to it |
| `codex` | object or null | `{email, home, workspace, pushed_at}`: the Codex login last pushed to it |

These come from the config: what was pushed, not what the hat holds now. For
that, ask `creds status --json`.

## `creds status --json`

```json
{ "schema": 1, "generated": 1767268800, "hats": [ <hat status>, ... ] }
```

Every enabled hat is asked at once over ssh. A hat that takes the connection
and then hangs is cut off after the time `hatter --help` gives (never more
than 60 seconds here, whatever `HATTER_SERVER_TIMEOUT` says), so the whole run takes about as long as the slowest
hat. Naming a disabled hat is an error.

| Field | Type | Meaning |
|---|---|---|
| `name`, `ssh` | string, string or null | The hat and its ssh destination |
| `reachable` | boolean | The hat answered |
| `why` | string or null | Why not: what ssh said (`connection refused`, ...), `no answer in 30s`, `no ssh destination`, or `probe failed` when asking the hat went wrong on this side |
| `claude`, `codex` | object or null | The [token state](#token-state) of each. Null when not reachable |

### Token state

| Field | Type | Meaning |
|---|---|---|
| `state` | string | See below |
| `email` | string or null | Who the hat's copy is |
| `expires_in` | number or null | Seconds until the access token expires; negative once it has |
| `organization` | string or null | Claude only: the organisation's name |
| `path` | string or null | Claude only: the credentials file the hat's hat-creds read, with the home directory as `~`. It is in `$CLAUDE_CONFIG_DIR` when the hat's account sets that, or the hat's `claude_config_dir` in the config. Null from a hat-creds that predates it |

| `state` | Meaning |
|---|---|
| `ok` | A good token |
| `stale` | The access token has expired, and the agent will trade its refresh token for a new one on its next run. Nothing to do |
| `dead` | Claude: expired with no refresh token. Codex: no refresh token at all, since a Codex login can't renew without one even before it expires. Push it again |
| `none` | No login on the hat, or a credentials file with no Claude login in it (only MCP sign-ins, say) |
| `api_key` | An API key, not a login |
| `unreadable` | A credentials file hat-creds could not make sense of |
| `no_answer` | hat-creds did not answer: run `hatter provision <hat>` |
| `old` | Codex only: the hat's hat-creds predates Codex. Run `hatter provision <hat>` |
