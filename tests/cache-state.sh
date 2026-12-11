#!/usr/bin/env bash
# Prompt cache state in ps and state (#383).
#
#   - cache_facts, the rules: a 60 and a 5 minute cache; a session under and
#     over the idle threshold, and at it; a question pending (no idle
#     compaction); idle compaction past its moment and not seen (expiry
#     again); the 400K and 1M windows read from the session, and the
#     fallback before Claude Code 2.1.336; idle compaction or auto-compact
#     turned off by setting or variable; the idle threshold moved; a stale
#     record; a cold cache; no status line data; a compaction marker; shell
#     and Codex tabs carry none
#   - hat-statusline, as provision writes it: records the session, runs the
#     status line that was there on the same input and prints its output,
#     still runs it with bad input, prints nothing with none kept
#   - the wiring: wraps an existing status line keeping its other fields,
#     sets one where there was none, is a no-op the second time, and wraps
#     again a status line set since
#   - end to end against a stub ssh: state --json and ps --json carry it
#
# Needs bash and jq.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
is() { [[ "$1" == "$2" ]] && echo y || { printf '  got:  %q\n  want: %q\n' "$1" "$2" >&2; echo n; }; }

lib="$work/hatter-lib.sh"
sed '/^# -* main$/,$d' "$root/bin/hatter" > "$lib"
export HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config"
mkdir -p "$XDG_CONFIG_HOME/hatter"
# shellcheck source=/dev/null
source "$lib"
set +e

NOW=1767268800

# --- cache_facts -----------------------------------------------------------------
# facts <row overrides> <record overrides> [settings] [cache overrides]: the
# cache object for a waiting Claude tab whose last request was 10 minutes
# ago on a 1 hour cache, 120K in context of a 400K window (30%), as jq
# prints it, compact.
facts() {
    local r="${1:-}" o="${2:-}" s="${3:-}" c="${4:-}"
    jq -nc --argjson now "$NOW" --argjson r "${r:-null}" --argjson o "${o:-null}" \
        --argjson s "${s:-null}" --argjson c "${c:-null}" "$PS_JQ_LIB"'
        ($r // {}) as $r | ($o // {}) as $o | ($s // {}) as $s | ($c // {}) as $c
        |
        ({observed: ($now - 600), version: "2.1.337", ttl: "1h", expires_at: ($now - 600 + 3600),
          recache: 120000, ctx: 120000, model_window: 1000000, used_pct: 30,
          env: {idle_min: null, window: null, no_auto: null, no_compact: null}} + $o) as $rec
        | ({agent: "claude", sid: "s1", status: "waiting", last: ($now - 600), ctx: 99,
            cache: ({now: $now, set: $s, obs: (if $o == {"none": true} then null else $rec end),
                     compacted: null, trigger: ""} + $c)} + $r)
        | cache_facts'
}
f() { jq -r "$2" <<<"$1"; }   # f <facts> <jq>
pick='[.state, .why, .expires_in, .idle_compacts, .idle_compacts_in, .deadline_in, .loss, .band] | map(tostring) | join(" ")'

out=$(facts)
expect "60 min cache, light, waiting: money at expiry" "$(is "$(f "$out" "$pick")" "warm null 3000 false null 3000 money light")"
expect "times are the hat's: now, observed, age, last request" \
    "$(is "$(f "$out" '[.now, .observed, .age, .ttl, .last_request] | map(tostring) | join(" ")')" "$NOW $((NOW - 600)) 600 3600 $((NOW - 600))")"
expect "recache tokens and context come from the record" "$(is "$(f "$out" '[.recache_tokens, .ctx] | join(" ")')" "120000 120000")"

out=$(facts '{}' "{\"ttl\":\"5m\",\"expires_at\":$((NOW + 120)),\"ctx\":250000,\"used_pct\":63}")
expect "5 min cache: never idle-compacts, money at expiry" "$(is "$(f "$out" "$pick")" "warm null 120 false null 120 money idle")"
expect "5 min cache: ttl 300, last request from it" "$(is "$(f "$out" '[.ttl, .last_request] | join(" ")')" "300 $((NOW - 180))")"

big='{"ctx":250000,"used_pct":63,"recache":250000}'
out=$(facts '{}' "$big")
expect "over 200K, turn ended: context lost at 55 min" "$(is "$(f "$out" "$pick")" "warm null 3000 true 2700 2700 context idle")"
out=$(facts '{}' '{"ctx":200000,"used_pct":50}')
expect "exactly the idle threshold compacts" "$(is "$(f "$out" '.idle_compacts')" "true")"
out=$(facts '{}' '{"ctx":199999,"used_pct":50}')
expect "just under the threshold: heavy, money" "$(is "$(f "$out" '[.idle_compacts, .loss, .band] | map(tostring) | join(" ")')" "false money heavy")"
out=$(facts '{}' '{"ctx":149999,"used_pct":37}')
expect "under 150K is light" "$(is "$(f "$out" '.band')" "light")"
out=$(facts '{}' '{"ctx":150000,"used_pct":38}')
expect "150K is heavy" "$(is "$(f "$out" '.band')" "heavy")"

for st in question approval; do
    out=$(facts "{\"status\":\"$st\"}" "$big")
    expect "a pending $st never idle-compacts: money at expiry" "$(is "$(f "$out" "$pick")" "warm null 3000 false null 3000 money idle")"
done
out=$(facts '{"status":"working"}' "$big")
expect "a working turn does not idle-compact" "$(is "$(f "$out" '[.idle_compacts, .loss] | map(tostring) | join(" ")')" "false money")"
out=$(facts '{"agent":""}' "$big")
expect "no agent running: no idle compaction" "$(is "$(f "$out" '.idle_compacts')" "false")"

# 57 minutes since the last request, no compaction seen: expiry again.
out=$(facts "{\"last\":$((NOW - 3420))}" "{\"observed\":$((NOW - 3420)),\"expires_at\":$((NOW + 180)),\"ctx\":250000,\"used_pct\":63}")
expect "idle compaction passed unseen: money at expiry" "$(is "$(f "$out" "$pick")" "warm null 180 false null 180 money idle")"
# Exactly at the moment: passed.
out=$(facts "{\"last\":$((NOW - 3300))}" "{\"observed\":$((NOW - 3300)),\"expires_at\":$((NOW + 300)),\"ctx\":250000,\"used_pct\":63}")
expect "at 55 minutes exactly, idle compaction is past" "$(is "$(f "$out" '.idle_compacts')" "false")"

# Windows, from the session's own numbers.
out=$(facts '{}' '{"ctx":300000,"used_pct":75}')
expect "400K window: limit 367K, compacts if idle" "$(is "$(f "$out" '[.window, .limit, .band] | map(tostring) | join(" ")')" "400000 367000 idle")"
out=$(facts '{}' '{"ctx":340000,"used_pct":85}')
expect "400K window: within 30K of the limit" "$(is "$(f "$out" '.band')" "limit")"
out=$(facts '{}' '{"ctx":336999,"used_pct":84}')
expect "400K window: just outside 30K of the limit" "$(is "$(f "$out" '.band')" "idle")"
out=$(facts '{}' '{"ctx":500000,"used_pct":50}')
expect "1M window (a session resumed past 400K): limit 967K" "$(is "$(f "$out" '[.window, .limit, .band] | map(tostring) | join(" ")')" "1000000 967000 idle")"
out=$(facts '{}' '{"ctx":950000,"used_pct":95}')
expect "1M window: at the limit" "$(is "$(f "$out" '.band')" "limit")"
out=$(facts '{}' '{"ctx":300000,"used_pct":60}')
expect "a raised window matching no candidate: the estimate" "$(is "$(f "$out" '.window')" "500000")"
out=$(facts '{}' '{"version":"2.1.335","ctx":300000,"used_pct":30}')
expect "2.1.334 and 2.1.335: 400K on a 1M model" "$(is "$(f "$out" '.window')" "400000")"
out=$(facts '{}' '{"version":"2.1.320","ctx":300000,"used_pct":30,"env":{"window":"600000"}}')
expect "before 2.1.336: the configured window" "$(is "$(f "$out" '.window')" "600000")"
out=$(facts '{}' '{"version":"2.1.320"}' '{"window":800000}')
expect "before 2.1.336: the window from settings" "$(is "$(f "$out" '.window')" "800000")"
out=$(facts '{}' '{"version":"2.1.300","used_pct":12}')
expect "before 2.1.334: the model window" "$(is "$(f "$out" '.window')" "1000000")"

# Settings and variables.
out=$(facts '{}' "$big" '{"idle":false}')
expect "idleCompaction false: money, heavy not idle" "$(is "$(f "$out" '[.idle_compacts, .loss, .band] | map(tostring) | join(" ")')" "false money heavy")"
out=$(facts '{}' '{"ctx":250000,"used_pct":25}' '{"auto":false}')
expect "autoCompactEnabled false: no idle compaction, limit is the model window" \
    "$(is "$(f "$out" '[.idle_compacts, .window, .limit] | map(tostring) | join(" ")')" "false 1000000 1000000")"
out=$(facts '{}' '{"ctx":250000,"used_pct":25,"env":{"no_auto":"1"}}')
expect "DISABLE_AUTO_COMPACT: no idle compaction" "$(is "$(f "$out" '[.idle_compacts, .limit] | map(tostring) | join(" ")')" "false 1000000")"
out=$(facts '{}' '{"ctx":250000,"used_pct":63,"env":{"no_auto":"0"}}')
expect "DISABLE_AUTO_COMPACT=0 leaves it on" "$(is "$(f "$out" '.idle_compacts')" "true")"
out=$(facts '{}' '{"ctx":160000,"used_pct":40,"env":{"idle_min":"150000"}}')
expect "a lower idle threshold: 160K compacts" "$(is "$(f "$out" '[.idle_compacts, .band] | map(tostring) | join(" ")')" "true idle")"
out=$(facts '{}' '{"ctx":120000,"used_pct":30,"env":{"idle_min":"5000"}}')
expect "an idle threshold under 100K counts as 100K" "$(is "$(f "$out" '.idle_compacts')" "true")"
out=$(facts '{}' '{"version":"2.1.337-beta.1","ctx":250000,"used_pct":63}')
expect "a version with a suffix reads as its numbers" "$(is "$(f "$out" '[.idle_compacts, .window] | map(tostring) | join(" ")')" "true 400000")"
out=$(facts '{}' '{"version":"2.1.280","ctx":250000,"used_pct":25}')
expect "before 2.1.290 there is no idle compaction" "$(is "$(f "$out" '.idle_compacts')" "false")"

# Trust.
out=$(facts '{}' "$big" '{}' "{\"assistant\":$((NOW - 400))}")
expect "an assistant line 200s past the record: stale, no deadline" "$(is "$(f "$out" "$pick")" "unknown stale null false null null null idle")"
out=$(facts '{}' "$big" '{}' "{\"assistant\":$((NOW - 480))}")
expect "an assistant line 120s past the record: still trusted" "$(is "$(f "$out" '.state')" "warm")"
# A prompt, /context or a long tool call moves the transcript but runs no
# status line: not stale, and the deadline holds.
out=$(facts "{\"last\":$((NOW - 60))}" "$big" '{}' "{\"assistant\":$((NOW - 600))}")
expect "a user line past the record is not stale" "$(is "$(f "$out" '[.state, .deadline_in] | map(tostring) | join(" ")')" "warm 2700")"
out=$(facts "{\"last\":$((NOW - 7200))}" "{\"observed\":$((NOW - 7200)),\"expires_at\":$((NOW - 3600))}")
expect "past expiry: cold, no deadline" "$(is "$(f "$out" "$pick")" "cold null null false null null null light")"
out=$(facts '{}' '{"expires_at":null}')
expect "no cache tokens in the last response: cold" "$(is "$(f "$out" '.state')" "cold")"
out=$(facts '{}' '{"none":true}')
expect "no status line data: unknown, no deadline, transcript context" \
    "$(is "$(f "$out" "($pick)"' + " " + (.ctx | tostring) + " " + (.recache_tokens | tostring)')" "unknown no status line data null false null null null light 99 null")"
out=$(facts '{}' '{"ttl":null,"expires_at":null}')
expect "no prompt_cache in the input: unknown" "$(is "$(f "$out" '[.state, .why] | join(" ")')" "unknown no cache data")"
out=$(facts '{"cache":null}')
expect "no cache field at all: unknown" "$(is "$(f "$out" '[.state, .why] | join(" ")')" "unknown no status line data")"
out=$(facts '{}' '{}' '{}' "{\"compacted\":$((NOW - 900)),\"trigger\":\"auto\"}")
expect "a compaction marker is reported" "$(is "$(f "$out" '.compacted | "\(.at) \(.trigger)"')" "$((NOW - 900)) auto")"
# Compacted with no reply since (#400): the compaction's own request renewed
# the expiry and the status line reads 0 in context, but the cache is of no use
# to the next prompt. A reply after it makes the session warm again.
out=$(facts '{"ctx":210000}' '{"ctx":0,"used_pct":0,"recache":null}' '{}' "{\"compacted\":$((NOW - 560)),\"trigger\":\"auto\",\"assistant\":$((NOW - 6000))}")
expect "compacted after the last reply: cold, no deadline, no pre-compaction context" \
    "$(is "$(f "$out" '[.state, .deadline_in, .loss, .ctx, .recache_tokens] | map(tostring) | join(" ")')" "cold null null null null")"
out=$(facts '{"ctx":210000}' '{}' '{}' "{\"compacted\":$((NOW - 900)),\"trigger\":\"auto\",\"assistant\":$((NOW - 600))}")
expect "compacted before the last reply: warm as before" \
    "$(is "$(f "$out" '[.state, .deadline_in, .ctx] | map(tostring) | join(" ")')" "warm 3000 120000")"
out=$(facts '{}' '{}' '{}' "{\"compacted\":$((NOW - 600)),\"assistant\":$((NOW - 600))}")
expect "compacted the same second as the last reply: cold" "$(is "$(f "$out" '.state')" "cold")"
out=$(facts '{}' '{}' '{}' "{\"compacted\":$((NOW - 600)),\"assistant\":null}")
expect "compacted, no reply in the transcript at all: cold" "$(is "$(f "$out" '.state')" "cold")"
out=$(facts '{"ctx":210000}' '{"ctx":0,"used_pct":0}' '{}' "{\"assistant\":$((NOW - 600))}")
expect "no compaction: a record with 0 in context still falls back to the transcript" \
    "$(is "$(f "$out" '[.state, .ctx] | map(tostring) | join(" ")')" "warm 210000")"
expect "no marker, no compaction" "$(is "$(f "$(facts)" '.compacted')" "null")"
expect "a shell tab has none" "$(is "$(facts '{"status":"shell","agent":"","sid":""}')" "null")"
expect "a Codex tab has none" "$(is "$(facts '{"agent":"codex"}')" "null")"

# --- hat-statusline ----------------------------------------------------------------
extract() { sed -n "/<<'$1'\$/,/^$1\$/p" "$root/bin/hatter" | sed '1d;$d'; }
sl="$work/hat-statusline"
extract HATSTATUSLINE > "$sl"
chmod +x "$sl"
sh_home="$work/slhome"
st="$sh_home/.local/state/hatter"
mkdir -p "$st"
input=$(jq -nc --argjson e $((NOW + 3000)) '{session_id: "abc-123", version: "2.1.337",
    prompt_cache: {ttl: "1h", expires_at: $e, recache_tokens_if_cold: 45000},
    context_window: {total_input_tokens: 46000, context_window_size: 1000000, used_percentage: 12}}')
run_sl() { printf '%s' "$1" | env -i HOME="$sh_home" PATH="$PATH" HAT_NOW=$NOW CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS=150000 "$sl"; }

out=$(run_sl "$input")
expect "hat-statusline: no status line kept, prints nothing" "$(is "$out" "")"
rec=$(cat "$st/cache/abc-123.json" 2>/dev/null)
expect "hat-statusline: records the session" \
    "$(is "$(jq -r '[.observed, .ttl, .expires_at, .recache, .ctx, .model_window, .used_pct, .version, .env.idle_min, .env.window] | map(tostring) | join(" ")' <<<"$rec")" \
          "$NOW 1h $((NOW + 3000)) 45000 46000 1000000 12 2.1.337 150000 null")"
printf '%s' 'printf "mine:"; jq -r .session_id 2>/dev/null' > "$st/statusline-inner"
out=$(run_sl "$input")
expect "hat-statusline: runs the kept status line on the same input" "$(is "$out" "mine:abc-123")"
out=$(run_sl "not json")
expect "hat-statusline: bad input still runs the kept status line" "$(is "$out" "mine:")"
out=$(run_sl '{"session_id":"../x"}')
expect "hat-statusline: a session id that is not a name writes nothing" "$(is "$(ls "$st/cache" | tr '\n' ' ')" "abc-123.json ")"
# A kept command that is hat-statusline again runs once, not forever.
printf '%s' "$sl" > "$st/statusline-inner"
out=$(printf '%s' "$input" | env -i HOME="$sh_home" PATH="$PATH" perl -e 'alarm 10; exec @ARGV' "$sl"; echo "rc=$?")
expect "hat-statusline: a kept command that is itself ends at once" "$(is "$out" "rc=0")"
# XDG_STATE_HOME moves both the record and the kept command, as provision writes it.
xdg="$work/xdg"; mkdir -p "$xdg/hatter"
printf '%s' 'printf xdg' > "$xdg/hatter/statusline-inner"
out=$(printf '%s' "$input" | env -i HOME="$sh_home" XDG_STATE_HOME="$xdg" PATH="$PATH" "$sl")
expect "hat-statusline: XDG_STATE_HOME holds the kept command and the record" \
    "$(is "$out $(ls "$xdg/hatter/cache")" "xdg abc-123.json")"
nojq="$work/nojq"; mkdir -p "$nojq"
for c in sh cat date mkdir mv rm find printf tr; do p=$(command -v "$c") && ln -sf "$p" "$nojq/$c"; done
printf '%s' 'printf kept' > "$st/statusline-inner"
out=$(printf '%s' "$input" | env -i HOME="$sh_home" PATH="$nojq" "$sl")
expect "hat-statusline: without jq, the kept status line still runs" "$(is "$out" "kept")"

# --- the wiring ----------------------------------------------------------------------
wiring="$work/wiring.sh"
{ echo 'set -euo pipefail'; extract REMOTE_EOF | sed -n '/^# >>> hat-statusline wiring >>>$/,/^# <<< hat-statusline wiring <<<$/p'; } > "$wiring"
expect "the wiring block is where this test looks" "$(is "$(grep -c '^statusline_cmd=' "$wiring")" 1)"
wh="$work/wirehome"
mkdir -p "$wh/.claude"
wire() { HOME="$wh" claude_settings="$wh/.claude/settings.json" bash "$wiring" >/dev/null 2>&1; }
cat > "$wh/.claude/settings.json" <<'EOF'
{"model": "opus", "statusLine": {"type": "command", "command": "~/.claude/statusline.sh", "padding": 2, "refreshInterval": 5}}
EOF
wire
want_sl=$(jq -nc --arg c "$wh/.local/bin/hat-statusline" '{type: "command", command: $c, padding: 2, refreshInterval: 5}')
expect "wiring: the status line becomes hat-statusline, padding and refresh kept" \
    "$(is "$(jq -c '.statusLine' "$wh/.claude/settings.json")" "$want_sl")"
expect "wiring: the old command is kept" "$(is "$(cat "$wh/.local/state/hatter/statusline-inner")" "~/.claude/statusline.sh")"
expect "wiring: the rest of the settings stay" "$(is "$(jq -r .model "$wh/.claude/settings.json")" "opus")"
before=$(cat "$wh/.claude/settings.json")
wire
expect "wiring: a second run changes nothing" \
    "$(is "$(cat "$wh/.claude/settings.json")|$(cat "$wh/.local/state/hatter/statusline-inner")" "$before|~/.claude/statusline.sh")"
jq '.statusLine.command = "my-new-line"' "$wh/.claude/settings.json" > "$work/s" && cat "$work/s" > "$wh/.claude/settings.json"
wire
expect "wiring: a status line set since is wrapped again" \
    "$(is "$(jq -r .statusLine.command "$wh/.claude/settings.json") $(cat "$wh/.local/state/hatter/statusline-inner")" "$wh/.local/bin/hat-statusline my-new-line")"
printf '%s' 'kept-line' > "$wh/.local/state/hatter/statusline-inner"
jq '.statusLine.command = "~/.local/bin/hat-statusline"' "$wh/.claude/settings.json" > "$work/s" && cat "$work/s" > "$wh/.claude/settings.json"
wire
expect "wiring: another spelling of hat-statusline is pointed here, never kept" \
    "$(is "$(jq -r .statusLine.command "$wh/.claude/settings.json") $(cat "$wh/.local/state/hatter/statusline-inner")" "$wh/.local/bin/hat-statusline kept-line")"
# Home .claude files a session in the home directory reads as its project's,
# ranked above the user settings (#397). CLAUDE_CONFIG_DIR elsewhere.
oh="$work/overhome"
mkdir -p "$oh/.claude" "$oh/cfg"
owire() { HOME="$oh" claude_settings="$oh/cfg/settings.json" bash "$wiring" 2>"$work/owire.err" >/dev/null; }
echo '{"statusLine": {"type": "command", "command": "'"$oh"'/.claude/statusline.sh"}}' > "$oh/cfg/settings.json"
echo '{"permissions": {}, "statusLine": {"type": "command", "command": "~/.claude/statusline.sh", "padding": 0}}' > "$oh/.claude/settings.local.json"
echo '{"model": "opus"}' > "$oh/.claude/settings.json"
owire
expect "override: the user settings are wired, their command kept" \
    "$(is "$(jq -r .statusLine.command "$oh/cfg/settings.json") $(cat "$oh/.local/state/hatter/statusline-inner")" "$oh/.local/bin/hat-statusline $oh/.claude/statusline.sh")"
expect "override: a local file running the same command (as ~/) is wired, padding kept" \
    "$(is "$(jq -c .statusLine "$oh/.claude/settings.local.json")" "$(jq -nc --arg c "$oh/.local/bin/hat-statusline" '{type: "command", command: $c, padding: 0}')")"
expect "override: its other settings stay" "$(is "$(jq -c .permissions "$oh/.claude/settings.local.json")" "{}")"
expect "override: a home file with no status line gets none" "$(is "$(cat "$oh/.claude/settings.json")" '{"model": "opus"}')"
before=$(cat "$oh/.claude/settings.local.json")
owire
expect "override: a second run changes nothing" "$(is "$(cat "$oh/.claude/settings.local.json")" "$before")"
echo '{"statusLine": {"type": "command", "command": "other-line"}}' > "$oh/.claude/settings.local.json"
owire
expect "override: a different command is left alone" \
    "$(is "$(jq -r .statusLine.command "$oh/.claude/settings.local.json") $(cat "$oh/.local/state/hatter/statusline-inner")" "other-line $oh/.claude/statusline.sh")"
expect "override: and provision says so" "$(is "$(grep -c 'other-line' "$work/owire.err")" 1)"
echo '{"statusLine": {"type": "command", "command": "~/.local/bin/hat-statusline"}}' > "$oh/.claude/settings.local.json"
owire
expect "override: another spelling of hat-statusline is pointed here" \
    "$(is "$(jq -r .statusLine.command "$oh/.claude/settings.local.json")" "$oh/.local/bin/hat-statusline")"
# The user settings set none: the project file's command is the one kept.
rm -rf "${work:?}/overhome/.local"
echo '{"model": "opus"}' > "$oh/cfg/settings.json"
echo '{"statusLine": {"type": "command", "command": "proj-line"}}' > "$oh/.claude/settings.json"
rm -f "$oh/.claude/settings.local.json"
owire
expect "override: with none in the user settings, the project file's command is kept" \
    "$(is "$(jq -r .statusLine.command "$oh/.claude/settings.json") $(cat "$oh/.local/state/hatter/statusline-inner")" "$oh/.local/bin/hat-statusline proj-line")"
echo '{"statusLine": {"type": "command", "command": "$HOME/bin/my-hat-statusline-wrapper"}}' > "$oh/.claude/settings.json"
owire
expect "override: a wrapper whose name holds hat-statusline is not taken for it" \
    "$(is "$(jq -r .statusLine.command "$oh/.claude/settings.json")" '$HOME/bin/my-hat-statusline-wrapper')"
echo '{"statusLine": {"type": "command", "command": "$HOME/proj-line"}}' > "$oh/.claude/settings.json"
printf '%s' "$oh/proj-line" > "$oh/.local/state/hatter/statusline-inner"
owire
expect "override: \$HOME/ counts as the home directory" \
    "$(is "$(jq -r .statusLine.command "$oh/.claude/settings.json")" "$oh/.local/bin/hat-statusline")"
# No CLAUDE_CONFIG_DIR: the user file is ~/.claude/settings.json, wired once,
# and settings.local.json beside it is still a project file.
dh="$work/defhome"
mkdir -p "$dh/.claude"
echo '{"statusLine": {"type": "command", "command": "~/.claude/statusline.sh"}}' > "$dh/.claude/settings.json"
echo '{"statusLine": {"type": "command", "command": "~/.claude/statusline.sh"}}' > "$dh/.claude/settings.local.json"
HOME="$dh" claude_settings="$dh/.claude/settings.json" bash "$wiring" >"$work/dwire.out" 2>&1
expect "default config dir: both files wired, the user one once" \
    "$(is "$(jq -r .statusLine.command "$dh/.claude/settings.json" "$dh/.claude/settings.local.json" | tr '\n' ' ')$(grep -c 'wired into' "$work/dwire.out")" "$dh/.local/bin/hat-statusline $dh/.local/bin/hat-statusline 2")"
mkdir -p "$work/xdgw"
HOME="$wh" XDG_STATE_HOME="$work/xdgw" claude_settings="$wh/.claude/settings.json" bash "$wiring" >/dev/null 2>&1
jq '.statusLine.command = "xdg-line"' "$wh/.claude/settings.json" > "$work/s" && cat "$work/s" > "$wh/.claude/settings.json"
HOME="$wh" XDG_STATE_HOME="$work/xdgw" claude_settings="$wh/.claude/settings.json" bash "$wiring" >/dev/null 2>&1
expect "wiring: with XDG_STATE_HOME the command is kept where hat-statusline reads it" \
    "$(is "$(cat "$work/xdgw/hatter/statusline-inner")" "xdg-line")"
echo '{"model": "opus"}' > "$wh/.claude/settings.json"
wire
want_sl=$(jq -nc --arg c "$wh/.local/bin/hat-statusline" '{type: "command", command: $c}')
expect "wiring: no status line before, one now, nothing kept" \
    "$(is "$(jq -c .statusLine "$wh/.claude/settings.json")|$(cat "$wh/.local/state/hatter/statusline-inner")" "$want_sl|")"

# --- end to end: state --json and ps --json ---------------------------------------
hd="$work/hd"
claude="$work/claude"
panes="$hd/.local/state/hatter/panes"
cache="$hd/.local/state/hatter/cache"
proj="$claude/projects/-srv-a"
mkdir -p "$work/bin" "$work/remote" "$work/cfg/hatter" "$panes/closed" "$proj" "$cache"
cat > "$work/remote/tmux" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = -u ]; then shift; fi
case "$1" in
list-windows)
    printf 'dev-a\t1\t@11\twarm\t9.1\t101\t/srv/a\tclaude\tdone\t\t\n'
    printf 'dev-a\t2\t@12\tbare\t9.1\t102\t/srv/a\tclaude\tquestion\t\t\n'
    printf 'dev-a\t3\t@13\tsh\t9.1\t104\t/srv/a\tbash\t\t\t\n' ;;
list-sessions) printf 'S\tdev-a\n' ;;
list-clients) ;;
*) exit 1 ;;
esac
EOF
cat > "$work/remote/ps" <<'EOF'
#!/usr/bin/env bash
for p in 101 102; do
    printf '%s %s 01:00:00 bash\n' "$((p + 1000))" "$p"
    printf '%s %s 01:00:00 claude\n' "$((p + 2000))" "$((p + 1000))"
done
EOF
cat > "$work/bin/ssh" <<EOF
#!/usr/bin/env bash
[ "\$1" = -G ] && exit 0
cmd="\${@: -1}"
unset XDG_STATE_HOME
HOME="$hd" CLAUDE_CONFIG_DIR="$claude" HAT_NOW=$NOW PATH="$work/remote:\$PATH" sh -c "\$cmd"
EOF
chmod +x "$work/remote/tmux" "$work/remote/ps" "$work/bin/ssh"
cat > "$work/cfg/hatter/config.json" <<'EOF'
{"version":3, "hats":{"dev":{"ssh":"u@dev.example.com"}},
 "groups":{"Atlas":{"hat":"dev","sessions":{"dev-a":{}}}}}
EOF
echo '{"idleCompaction": false}' > "$claude/settings.json"
for w in 11:s1 12:s2; do
    jq -n --arg i "${w#*:}" '{kind: "claude", session_id: $i, cwd: "/srv/a"}' > "$panes/9.1-@${w%%:*}.json"
done
ts() { date -u -r "$1" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }
for s in s1 s2; do
    jq -nc --arg t "$(ts $((NOW - 600)))" '{type: "user", timestamp: $t, message: {role: "user", content: "go"}}' >> "$proj/$s.jsonl"
    jq -nc --arg t "$(ts $((NOW - 600)))" '{type: "assistant", timestamp: $t,
        message: {model: "claude-opus-5-5", usage: {input_tokens: 10, cache_read_input_tokens: 250000}, content: [{type: "text", text: "ok"}]}}' >> "$proj/$s.jsonl"
done
jq -nc --arg t "$(ts $((NOW - 1200)))" '{type: "system", subtype: "compact_boundary", timestamp: $t,
    compactMetadata: {trigger: "manual", preTokens: 300000}, content: "Conversation compacted"}' >> "$proj/s1.jsonl"
jq -nc --argjson n $NOW '{observed: ($n - 600), version: "2.1.337", ttl: "1h", expires_at: ($n + 3000),
    recache: 250010, ctx: 250010, model_window: 1000000, used_pct: 63, env: {}}' > "$cache/s1.json"

nocmux=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v cmux | paste -sd: -)
hatter_() {
    PATH="$work/bin:$nocmux" XDG_CONFIG_HOME="$work/cfg" NO_COLOR=1 HATTER_TTY=/dev/null \
        HATTER_SERVER_TIMEOUT=5 "$root/bin/hatter" "$@" </dev/null
}
doc=$(hatter_ state --json 2>"$work/err")
expect "state --json runs" "$(is "$? $(cat "$work/err")" "0 ")"
tabs='.hats[0].groups[] | .workspaces[] | select(.name == "dev-a") | .tabs'
got=$(jq -r "$tabs | .[0].agent.cache | [.state, .expires_in, .deadline_in, .loss, .idle_compacts, .band, .limit, .compacted.trigger] | map(tostring) | join(\" \")" <<<"$doc")
expect "state: a warm session, idleCompaction false read from the hat's settings" \
    "$(is "$got" "warm 3000 3000 money false heavy 367000 manual")"
got=$(jq -r "$tabs | .[1].agent.cache | [.state, .why, .deadline_in, .ctx, .now] | map(tostring) | join(\" \")" <<<"$doc")
expect "state: no status line data, the transcript's context, the hat's clock" \
    "$(is "$got" "unknown no status line data null 250010 $NOW")"
expect "state: a shell tab has no cache" "$(is "$(jq -r "$tabs | .[2].agent.cache" <<<"$doc")" "null")"
ps=$(hatter_ ps dev --json 2>/dev/null)
expect "ps --json carries the same cache" \
    "$(is "$(jq -cS '[.[] | .cache]' <<<"$ps")" "$(jq -cS "[$tabs | .[].agent.cache]" <<<"$doc")")"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "ok: cache-state"
