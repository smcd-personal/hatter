#!/usr/bin/env bash
# hatter next and hatter back (#385), end to end over a stub cmux and a stub
# state: no server, no cmux.
#
#   - next puts the head of the queue in front with one focus-panel call,
#     records where it left from, and marks the session it left as passed
#   - back returns there once, marking nothing; with nothing recorded it says
#     so and moves nothing; a closed tab falls back to its workspace
#   - an empty queue says so and moves nothing
#   - a stale snapshot is read again before the pick; a read that never
#     lands gives up after two
#   - a stale target (cmux no longer shows its tab) is read again and picked
#     afresh; one cmux never shows gives up without moving
#   - a client that cannot focus prints the target and records nothing
#   - armed, the calls made ahead are used, plain ones stand in when cmux has
#     restarted, and a run never told to go does nothing and holds no lock
#   - the passed file keeps one line a session, and drops old lines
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
export HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/home/.local/state"
mkdir -p "$XDG_CONFIG_HOME/hatter"
printf '{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"}},"groups":{},"prefs":{"next_urgent_minutes":15}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
# shellcheck source=/dev/null
source "$lib"
set +e
q="$XDG_STATE_HOME/hatter/queue"

# state_doc <state of s1> [state of s3] [state of s2]: three sessions waiting on the user.
# s1 (tab "one") and s2 ("two") share workspace w1; s3 ("three") is in w2.
# Deadlines: s1 1500s, s3 2400s, s2 3000s.
state_doc() {
    jq -nc --argjson now "$(date +%s)" --arg st1 "$1" --arg st3 "${2:-warm}" --arg st2 "${3:-warm}" '
        def tab($s; $t; $d; $st): {title: $t, window_id: "@\($s)", agent: {session_id: $s, status: "waiting",
            cache: {now: $now, state: $st, ttl: 3600, loss: "money", ctx: 100000, recache_tokens: 100000,
                    deadline_in: (if $st == "warm" then $d else null end), last_request: ($now - 600), compacted: null}}};
        {hats: [{name: "h1", groups: [{name: "G", workspaces: [
            {name: "w1", tabs: [tab("s1"; "one"; 1500; $st1), tab("s2"; "two"; 3000; $st2)]},
            {name: "w2", tabs: [tab("s3"; "three"; 2400; $st3)]}]}], ungrouped: []}]}'
}
cmd_state() { cat "$work/state.json"; }
fresh() { state_doc "$@" > "$work/state.json"; queue_refresh; }

# The stub cmux: the user is on tab "two" (s2) in w1. Every call is logged.
have_cmux() { return 0; }
calls="$work/calls"
fixture_tree='{"windows":[
  {"id":"WIN1","active":true,"workspaces":[
    {"id":"WS1","title":"w1","selected":true,"panes":[{"id":"P1","focused":true,"surfaces":[
        {"id":"SF-ONE","title":"one","selected_in_pane":false},
        {"id":"SF-TWO","title":"two","selected_in_pane":true}]}]},
    {"id":"WS2","title":"w2","selected":false,"panes":[{"id":"P2","focused":true,"surfaces":[
        {"id":"SF-THREE","title":"three","selected_in_pane":true}]}]}]}]}'
mkdir -p "$work/maps"
maps_all() {
    printf '%s' '{"panes":[{"window_id":"@s1","surface_id":"SF-ONE"},{"window_id":"@s2","surface_id":"SF-TWO"}]}' > "$work/maps/w1"
    printf '%s' '{"panes":[{"window_id":"@s3","surface_id":"SF-THREE"}]}' > "$work/maps/w2"
}
fail_panels=""
cmux() {
    local a=("$@")
    [[ "${a[0]}" != --id-format ]] || a=("${a[@]:2}")
    printf '%s\n' "${a[*]}" >> "$calls"
    case "${a[0]}" in
        tree) printf '%s' "$fixture_tree" ;;
        rpc) [[ "${a[1]}" == remote.tmux.pane_surfaces ]] || return 1
             [[ "$(jq -r .host <<<"${a[2]}")" == u@h1.example.com ]] || return 1
             cat "$work/maps/$(jq -r .session <<<"${a[2]}")" 2>/dev/null || return 1 ;;
        focus-panel) [[ " $fail_panels " != *" ${a[2]} "* ]] ;;
        select-workspace|focus-window) return 0 ;;
        *) return 1 ;;
    esac
}
# Time left moves on while a test runs: compare it as "Nm left".
mins() { sed -E 's/[0-9]+m left/Nm left/g'; }
moves() { grep -E '^(focus-panel|select-workspace|focus-window)' "$calls" 2>/dev/null | tr '\n' ';'; }
reset() { : > "$calls"; rm -f "$q/back" "$q/passed"; maps_all; fail_panels=""; }

# --- next goes, back returns -------------------------------------------------
fresh warm; reset
out=$(cmd_next 2>&1)
expect "next: one focus-panel call, to the head's tab" "$(is "$(moves)" "focus-panel --panel SF-ONE;")"
expect "next: says where it went" "$(is "$(head -n 1 <<<"$out" | mins)" "Next: h1 / G / w1 / one (waiting, Nm left, calm)")"
expect "next: records where it left from" "$(is "$(cat "$q/back")" "WIN1|WS1|P1|SF-TWO")"
expect "next: marks the session it left as passed" "$(is "$(awk '{print $1}' "$q/passed")" "s2")"
expect "next: the tree and the maps were asked for, nothing else" \
    "$(is "$(grep -c -v -E '^(tree|rpc remote.tmux.pane_surfaces|focus-panel)' "$calls")" "0")"
expect "next: one map for each queued workspace, none for anything else" \
    "$(is "$(grep '^rpc ' "$calls" | jq -Rr 'sub("^rpc remote.tmux.pane_surfaces "; "") | fromjson | "\(.host) \(.session)"' | sort | tr '\n' ',')" \
          "u@h1.example.com w1,u@h1.example.com w2,")"

: > "$calls"; cp "$q/passed" "$work/passed.before"
out=$(cmd_back)
expect "back: one focus-panel call, to the tab it left" "$(is "$(moves)" "focus-panel --panel SF-TWO;")"
expect "back: says so" "$(is "$out" "Back where you were.")"
expect "back: the record is used once" "$(is "$([[ -e "$q/back" ]] && echo kept || echo gone)" "gone")"
expect "back: marks nothing passed" "$(is "$(cmp -s "$q/passed" "$work/passed.before" && echo same || echo changed)" "same")"

: > "$calls"
out=$(cmd_back)
expect "back with nothing to go back to: says so" \
    "$(is "$out" "Nothing to go back to: hatter next has not moved you since the last back.")"
expect "back with nothing to go back to: moves nothing" "$(is "$(moves)" "")"

# The tab it left has closed: its workspace, then its window.
printf 'WIN1|WS1|P1|SF-GONE\n' > "$q/back"; : > "$calls"; fail_panels="SF-GONE"
cmd_back >/dev/null
expect "back: a closed tab falls back to its workspace" \
    "$(is "$(moves)" "focus-panel --panel SF-GONE;select-workspace --workspace WS1 --window WIN1;focus-window --window WIN1;")"

# cmux shows the terminal title, which an agent sets to its own text, not the
# tmux window name (#402). The user is on s1, the head, under such a title:
# found by its surface, left out, and marked passed when next leaves it.
fresh warm; reset
saved_tree="$fixture_tree"
fixture_tree=$(jq -c '(.windows[0].workspaces[0].panes[0].surfaces) |= map(.title = "* agent text \(.id)"
                         | .selected_in_pane = (.id == "SF-ONE"))' <<<"$fixture_tree")
cmd_next >/dev/null 2>&1
expect "here by surface: the session in front is left out, next goes on" "$(is "$(moves)" "focus-panel --panel SF-TWO;")"
expect "here by surface: the session left is marked passed" "$(is "$(awk '{print $1}' "$q/passed")" "s1")"
out=$(cmd_next --json 2>/dev/null)
expect "here by surface: --json names the current session" "$(is "$(jq -r '"\(.here.session_id) \(.current.session_id)"' <<<"$out")" "s1 s1")"
# Its workspace has no queued session: the map is asked for it alone.
fresh warm warm cold; reset
fixture_tree=$(jq -c '(.windows[0].workspaces[0].panes[0].surfaces) |= map(.title = "* agent text"
                         | .selected_in_pane = (.id == "SF-TWO"))' <<<"$saved_tree")
out=$(cmd_next --json 2>/dev/null)
expect "here by surface: found through a map fetched for it" "$(is "$(jq -r '.here.session_id' <<<"$out")" "s2")"
# A surface the map does not know: no session, as before.
fixture_tree=$(jq -c '(.windows[0].workspaces[0].panes[0].surfaces) |= map(.title = "* agent text" | .id = "SF-OTHER")' <<<"$saved_tree")
out=$(cmd_next --json 2>/dev/null)
expect "here by surface: an unknown surface names no session" "$(is "$(jq -r '"\(.here.session_id) \(.here.workspace)"' <<<"$out")" "null w1")"
# The pane map cannot be had: no session, as before, and next still goes.
rm -f "$work/maps/w1"
out=$(cmd_next --json 2>/dev/null)
expect "here by surface: no map, no session" "$(is "$(jq -r '"\(.here.session_id) \(.here.workspace)"' <<<"$out")" "null w1")"
expect "here by surface: no scratch file is left" "$(is "$(ls -A "$q" | grep -c '^\.here')" "0")"
maps_all
fixture_tree="$saved_tree"

# Where the user is cannot be told: the move is made, and an older record
# is not left to send back to the wrong place.
fresh warm; reset
printf 'OLD|OLD|OLD|OLD\n' > "$q/back"
saved_tree="$fixture_tree"
fixture_tree=$(jq -c '.windows[].active = false' <<<"$fixture_tree")
cmd_next >/dev/null 2>&1
fixture_tree="$saved_tree"
expect "focus unknown: still goes" "$(is "$(moves)" "focus-panel --panel SF-ONE;")"
expect "focus unknown: no older record kept for back" "$(is "$([[ -e "$q/back" ]] && echo kept || echo gone)" "gone")"
expect "focus unknown: nothing marked passed" "$(is "$([[ -e "$q/passed" ]] && echo written || echo none)" "none")"

# A head with no tmux window id: no tab to match, read again, then said so.
fresh warm; reset
jq -c '.entries |= map(if .session_id == "s1" then .window_id = null else . end)' "$q/snapshot.json" > "$work/s" \
    && mv "$work/s" "$q/snapshot.json"
cmd_state() { jq -c '.hats[].groups[].workspaces[].tabs |= map(if .agent.session_id == "s1" then .window_id = null else . end)' "$work/state.json"; }
out=$(cmd_next 2>&1); rc=$?
cmd_state() { cat "$work/state.json"; }
expect "a head with no window id: no error, no move" "$(is "$rc|$(moves)" "0|")"
expect "a head with no window id: says cmux does not show it" \
    "$(is "$(tail -n 1 <<<"$out")" "cmux does not show that tab. Open its workspace with: hatter new w1 --focus")"

# --- empty queue -------------------------------------------------------------
fresh cold cold cold; reset
out=$(cmd_next 2>&1)
expect "empty queue: says so" "$(is "$out" "Nothing to attend to: no warm session is waiting on you.")"
expect "empty queue: moves nothing, records nothing" \
    "$(is "$(moves)|$([[ -e "$q/back" || -e "$q/passed" ]] && echo written || echo none)" "|none")"

# --- a stale snapshot is read first ------------------------------------------
fresh warm; reset
jq -c '.fetched -= 400' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
before=$(jq -r .fetched "$q/snapshot.json")
out=$(cmd_next 2>&1)
expect "stale snapshot: said so" "$(is "$(grep -c '^Reading the hats first' <<<"$out")" "1")"
expect "stale snapshot: read again before the pick" "$(is "$(( $(jq -r .fetched "$q/snapshot.json") > before ))" "1")"
expect "stale snapshot: then goes" "$(is "$(moves)" "focus-panel --panel SF-ONE;")"

# A read that never lands: give up, rather than read for ever.
fresh warm; reset
jq -c '.fetched -= 400' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
# The real one is kept as real_queue_refresh, and put back after.
eval "real_$(declare -f queue_refresh)"
reads=0; queue_refresh() { reads=$((reads + 1)); echo "$reads" > "$work/reads"; }
out=$(cmd_next 2>/dev/null)
expect "a read that never lands: gives up after two" "$(is "$(cat "$work/reads")" "2")"
expect "a read that never lands: says so, moves nothing" \
    "$(is "$out|$(moves)" "Could not read the hats, and the queue is too old to go by: nothing to go to.|")"
queue_refresh() { real_queue_refresh "$@"; }

# --- a stale target ----------------------------------------------------------
# The snapshot still offers s1, but its tab has closed and it is cold now:
# cmux's map has no @s1. One read later, s3 is the head.
fresh warm; reset
state_doc cold > "$work/state.json"
printf '%s' '{"panes":[{"window_id":"@s2","surface_id":"SF-TWO"}]}' > "$work/maps/w1"
out=$(cmd_next 2>&1)
expect "stale target: read again and picked afresh" "$(is "$(moves)" "focus-panel --panel SF-THREE;")"
expect "stale target: said why it read again" "$(is "$(grep -c '^cmux does not show h1 / G / w1 / one' <<<"$out")" "1")"
expect "stale target: goes to the new head" "$(is "$(tail -n 1 <<<"$out" | mins)" "Next: h1 / G / w2 / three (waiting, Nm left, calm)")"

# cmux shows none of them, even after a read: give up without moving.
fresh warm; reset
rm -f "$work/maps/w1" "$work/maps/w2"
out=$(cmd_next 2>&1)
expect "a target cmux never shows: no move" "$(is "$(moves)|$([[ -e "$q/back" ]] && echo written || echo none)" "|none")"
expect "a target cmux never shows: says how to open it" \
    "$(is "$(tail -n 1 <<<"$out")" "cmux does not show that tab. Open its workspace with: hatter new w1 --focus")"

# --- a client that cannot focus ---------------------------------------------
fresh warm; reset
have_cmux() { return 1; }
out=$(cmd_next 2>&1)
expect "no focus support: prints the target" \
    "$(is "$(mins <<<"$out")" "Next: h1 / G / w1 / one (waiting, Nm left, calm)
This client cannot put a tab in front: go there by hand.")"
expect "no focus support: records nothing, asks cmux nothing" \
    "$(is "$(wc -l < "$calls" | tr -d ' ')|$([[ -e "$q/back" || -e "$q/passed" ]] && echo written || echo none)" "0|none")"
printf 'WIN1|WS1|P1|SF-TWO\n' > "$q/back"
expect "no focus support: back says so" "$(is "$(cmd_back)" "This client cannot put a tab in front.")"
have_cmux() { return 0; }

# --- the passed file -----------------------------------------------------------
now=$(date +%s)
printf 's2 %s\ns9 %s\nold %s\nnot a line\n' "$((now - 60))" "$((now - 30))" "$((now - 200000))" > "$q/passed"
queue_mark_passed s2
expect "passed: one line a session, old and broken lines dropped" \
    "$(is "$(awk '{print $1}' "$q/passed" | tr '\n' ' ')" "s9 s2 ")"
queue_mark_passed 'bad id;x'
expect "passed: an id that is not one is not written" "$(is "$(grep -c bad "$q/passed")" "0")"

# --- armed (#396) --------------------------------------------------------------
# Real processes this time: a stub cmux on PATH, whose rpc with "-" waits for
# its params to end, as the CLI does. Calls made ahead log as "armed", the
# rest as "plain". Each run is capped, so a call left waiting fails the test.
stub="$work/stub"; mkdir -p "$stub"
printf '%s' "$fixture_tree" | jq -c '.windows |= map(del(.active)) | .active = {window_id: "WIN1"}' > "$work/tree.rpc"
printf '%s' "$fixture_tree" > "$work/tree.cli"
cat > "$stub/cmux" <<'STUB'
#!/usr/bin/env bash
[[ "$1" != --id-format ]] || shift 2
how=plain; params=""; [[ "$1" != rpc ]] || params="${3:-}"
if [[ "$1" == rpc && "$params" == - ]]; then
    how=armed; params=$(cat)
    [[ ! -e "$STUB_DIR/gone" ]] || exit 1
fi
[[ "$1" == rpc ]] && what="$2" || what="$*"
echo "$how $what $params" >> "$STUB_DIR/calls"
case "$what" in
    system.tree) cat "$STUB_DIR/tree.rpc" ;;
    tree*) cat "$STUB_DIR/tree.cli" ;;
    remote.tmux.pane_surfaces) cat "$STUB_DIR/maps/$(jq -r .session <<<"$params")" ;;
    surface.focus|focus-panel*) echo '{"ok":true}' ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$stub/cmux"
armed() { # armed <what to send>: one real armed run
    printf "$1" | STUB_DIR="$work" PATH="$stub:$PATH" TMPDIR="$work/tmp" \
        perl -e 'alarm 20; exec @ARGV' /bin/bash "$root/bin/hatter" next --armed 2>&1
}
said() { cut -d' ' -f1,2 "$calls" 2>/dev/null | sort | uniq -c | awk '{print $2, $3, $1}' | tr '\n' ';'; }
moves_plain() { sed -n 's/^plain focus-panel --panel //p' "$calls" | tr -d ' '; }
# The stub says someone is there, whatever the machine the test runs on says.
printf '#!/bin/sh\necho "  \\"HIDIdleTime\\" = 1000000000"\n' > "$stub/ioreg"; chmod +x "$stub/ioreg"
mkdir -p "$work/tmp"

fresh warm; reset
out=$(armed 'go\n')
expect "armed: goes to the head" "$(is "$(head -n 1 <<<"$out" | mins)" "Next: h1 / G / w1 / one (waiting, Nm left, calm)")"
expect "armed: every call was made ahead, one map for the one workspace" \
    "$(is "$(said)" "armed remote.tmux.pane_surfaces 1;armed surface.focus 1;armed system.tree 1;")"
expect "armed: the focus call names the tab" "$(is "$(sed -n 's/^armed surface.focus //p' "$calls")" '{"surface_id":"SF-ONE"}')"
expect "armed: records where it left from" "$(is "$(cat "$q/back")" "WIN1|WS1|P1|SF-TWO")"
expect "armed: marks the session it left" "$(is "$(awk '{print $1}' "$q/passed")" "s2")"

# The user on s1 under a title of the agent's own, and the head in another
# workspace: both maps are used.
fresh warm warm cold; reset
jq -c '(.windows[0].workspaces[0].panes[0].surfaces) |= map(.title = "* agent" | .selected_in_pane = (.id == "SF-ONE"))' \
    "$work/tree.rpc" > "$work/t" && cp "$work/tree.rpc" "$work/tree.keep" && mv "$work/t" "$work/tree.rpc"
armed 'go\n' >/dev/null
expect "armed: two maps when the head is in another workspace" \
    "$(is "$(said)" "armed remote.tmux.pane_surfaces 2;armed surface.focus 1;armed system.tree 1;")"
expect "armed: and goes there" "$(is "$(sed -n 's/^armed surface.focus //p' "$calls")" '{"surface_id":"SF-THREE"}')"
mv "$work/tree.keep" "$work/tree.rpc"

# cmux restarted while armed: every armed call fails, and plain ones do it.
fresh warm; reset; : > "$work/gone"
out=$(armed 'go\n'); rm -f "$work/gone"
expect "armed, cmux restarted since: plain calls make the move" \
    "$(is "$(grep -c '^armed' "$calls")|$(moves_plain)" "0|SF-ONE")"

# A stale snapshot: the read in between must not keep the calls waiting.
fresh warm; reset
jq -c '.fetched -= 400' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
before=$(date +%s); armed 'go\n' >/dev/null; took=$(( $(date +%s) - before ))
expect "armed, stale snapshot: ends by itself" "$(is "$(( took < 18 ))" "1")"

# A copy old enough to refresh in the background, and a slow server: the move
# does not wait for the read. The read starts with the word, so a move that
# waits takes at least as long as the server.
fresh warm; reset
jq -c '.fetched -= 70' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
touch -t "$(date -r "$(( $(date +%s) - 70 ))" +%Y%m%d%H%M.%S 2>/dev/null || date -d '-70 seconds' +%Y%m%d%H%M.%S)" "$q/snapshot.json"
printf '#!/bin/sh\n[ "$1" = -G ] && exit 0\necho x >> "%s/ssh-ran"\nsleep 9\nexit 255\n' "$work" > "$stub/ssh"; chmod +x "$stub/ssh"
before=$(date +%s); armed 'go\n' >/dev/null; took=$(( $(date +%s) - before ))
expect "armed, a background read under way: the move does not wait for it" "$(is "$(( took < 7 ))" "1")"
expect "armed, a background read under way: still by calls made ahead" \
    "$(is "$(said)" "armed remote.tmux.pane_surfaces 1;armed surface.focus 1;armed system.tree 1;")"
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$work/ssh-ran" ]] && break; sleep 0.3; done
expect "armed, a background read under way: there was one" "$(is "$([[ -s "$work/ssh-ran" ]] && echo yes)" "yes")"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [[ -d "$q/.lock" ]] || break; sleep 1; done
rm -f "$stub/ssh"

# Never told to go: nothing happens, and the waiting calls are ended before
# their params are, or cmux would get a focus call with none.
fresh warm; reset
armed '' >/dev/null; armed 'stop\n' >/dev/null
expect "armed, never told to go: asks cmux nothing" "$(is "$(cat "$calls")" "")"
expect "armed, never told to go: records nothing" "$(is "$([[ -e "$q/back" || -e "$q/passed" ]] && echo written || echo none)" "none")"

# cmux hangs up on a call left waiting: they are renewed, and the move made
# after that still uses calls made ahead.
fresh warm; reset
out=$( { sleep 5; printf 'go\n'; } | STUB_DIR="$work" PATH="$stub:$PATH" TMPDIR="$work/tmp" HATTER_ARMED_RENEW=3 \
    perl -e 'alarm 20; exec @ARGV' /bin/bash "$root/bin/hatter" next --armed 2>&1)
expect "armed for longer than a renewal: still goes, by calls made ahead" \
    "$(is "$(said)" "armed remote.tmux.pane_surfaces 1;armed surface.focus 1;armed system.tree 1;")"

# Nobody at the machine: no calls are kept, and a move uses plain ones.
printf '#!/bin/sh\necho "  \\"HIDIdleTime\\" = 900000000000"\n' > "$stub/ioreg"; chmod +x "$stub/ioreg"
fresh warm; reset
armed 'go\n' >/dev/null
expect "armed with nobody there: plain calls make the move" "$(is "$(grep -c '^armed' "$calls")|$(moves_plain)" "0|SF-ONE")"
printf '#!/bin/sh\necho "  \\"HIDIdleTime\\" = 1000000000"\n' > "$stub/ioreg"

# While it waits it holds no lock: another hatter can write the config.
mkfifo "$work/hold"
armed_wait() { STUB_DIR="$work" PATH="$stub:$PATH" TMPDIR="$work/tmp" perl -e 'alarm 20; exec @ARGV' \
    /bin/bash "$root/bin/hatter" next --armed < "$work/hold" >/dev/null 2>&1; }
armed_wait & waiter=$!
exec 7> "$work/hold"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    ls "$work"/tmp/hatter-armed.*/focus >/dev/null 2>&1 && break; sleep 0.2
done
expect "armed and waiting: ready" "$(is "$(ls "$work"/tmp/hatter-armed.*/focus 2>/dev/null | wc -l | tr -d ' ')" "1")"
expect "armed and waiting: no config lock is held" "$(is "$(hatter_lock 1 >/dev/null 2>&1 && echo free || echo held)" "free")"
hatter_unlock
exec 7>&-; wait "$waiter" 2>/dev/null
left=0; for x in "$work"/tmp/hatter-armed.*; do [[ -e "$x" ]] && left=$((left + 1)); done
expect "armed: no scratch directory is left" "$(is "$left" "0")"
expect "armed: goes with nothing else" "$(is "$( (cmd_next --armed --refresh) 2>&1 )" "error: --armed goes alone")"

left=0; for x in "$q"/.go.*; do [[ -e "$x" ]] && left=$((left + 1)); done
expect "nothing left behind in the queue directory" "$(is "$left" "0")"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
