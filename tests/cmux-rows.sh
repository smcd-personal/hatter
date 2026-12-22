#!/usr/bin/env bash
# The queue's urgency on cmux's sidebar rows (#387), with no server and no cmux.
#
#   - rows_plan: soon is amber, now is red, calm and heads-up nothing; the most
#     urgent tab wins; a blink only on entering now, never with reduced motion;
#     a label alone when only the time moved; nothing when nothing did; a title
#     shown twice or recorded on two servers is left alone; a workspace with a
#     new id is followed by its title, one that has gone is forgotten
#   - rows_round, over a stub cmux that keeps colours and progress: the calls
#     for each step change and the clean-up, on a dropped step, a let-go, a
#     stale queue and the pref; a colour and progress from before come back; one
#     set meanwhile stays; a failed call is tried again; no call moves focus or
#     lacks a target, and a calm queue asks cmux nothing
#   - the watcher clears its rows when it is told to stop, and keeps the
#     record when it restarts for an update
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
export HATTER_ROWS_BLINK_SLEEP=0
mkdir -p "$XDG_CONFIG_HOME/hatter"
conf="$XDG_CONFIG_HOME/hatter/config.json"
base='{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"},"h2":{"ssh":"u@h2.example.com"}},
  "groups":{"g":{"name":"G","hat":"h1","sessions":{"w1":{},"w2":{}}}},"prefs":{}}'
printf '%s\n' "$base" > "$conf"
# shellcheck source=/dev/null
source "$lib"
set +e
q="$XDG_STATE_HOME/hatter/queue"; mkdir -p "$q"
A='#7A4E0E' R='#D92C2C'

# --- rows_plan ------------------------------------------------------------------
wss='[{"id":"WS1","title":"w1"},{"id":"WS2","title":"w2"}]'
# entry <workspace> <tab> <step> <left> [hat]
entry() { jq -nc --arg w "$1" --arg t "$2" --arg s "$3" --argjson l "$4" --arg h "${5:-h1}" \
    '{hat: $h, workspace: $w, tab: $t, step: $s, left: $l, ttl: 3600}'; }
docq() { printf '%s\n' "$@" | jq -sc '{queue: .}'; }
plan() { rows_plan "$1" "${2:-"{}"}" "${3:-$wss}" "${4:-$base}" "${5:-false}" "${6:-1000}"; }
short() { jq -r '[.op, .id, .color, .label, .value, .blink] | map(. // "-" | tostring) | join(" ")'; }

out=$(plan "$(docq "$(entry w1 one calm 3000)" "$(entry w2 two heads-up 900)")")
expect "plan: calm and heads-up show nothing" "$(is "$out" "")"
out=$(plan "$(docq "$(entry w1 one soon 290)")" | short)
expect "plan: soon is amber, in minutes, no blink" "$(is "$out" "paint WS1 $A soon · 4m · one 0.08 -")"
out=$(plan "$(docq "$(entry w1 one now 110)")" | short)
expect "plan: now is red, to 15 seconds, and blinks" "$(is "$out" "paint WS1 $R GO · 1:45 · one 0.03 true")"
out=$(plan "$(docq "$(entry w1 one now 110)")" '{}' "$wss" "$base" true | short)
expect "plan: reduced motion does not blink" "$(is "$out" "paint WS1 $R GO · 1:45 · one 0.03 -")"
out=$(plan "$(docq "$(entry w1 one soon 290)" "$(entry w1 two now 110)" "$(entry w2 three now 60)")" | short)
expect "plan: the most urgent tab wins, and several rows may be red" \
    "$(is "$out" "paint WS1 $R GO · 1:45 · two 0.03 true"$'\n'"paint WS2 $R GO · 1:00 · three 0.01 true")"
st='{"WS1":{"title":"w1","step":"now","label":"GO · 1:45 · one","done":true}}'
out=$(plan "$(docq "$(entry w1 one now 106)")" "$st")
expect "plan: nothing moved, nothing to do" "$(is "$out" "")"
out=$(plan "$(docq "$(entry w1 one now 104)")" "$st" | short)
expect "plan: only the label when only the time moved" "$(is "$out" "label WS1 - GO · 1:30 · one 0.02 -")"
out=$(plan "$(docq "$(entry w1 one now 104)")" "$(jq -c '.WS1.done = false' <<<"$st")" | short)
expect "plan: a paint cut short is finished, without a second blink" "$(is "$out" "paint WS1 $R GO · 1:30 · one 0.02 -")"
out=$(plan "$(docq "$(entry w1 one now 104)")" "$(jq -c '.WS1.step = "soon"' <<<"$st")" | short)
expect "plan: soon to now blinks" "$(is "$out" "paint WS1 $R GO · 1:30 · one 0.02 true")"
out=$(plan "$(docq "$(entry w1 one calm 3000)")" "$st" | short)
expect "plan: a dropped step clears" "$(is "$out" "clear WS1 - - - -")"
out=$(plan "$(docq "$(entry w1 one now 106)")" "$st" '[{"id":"NEW","title":"w1"},{"id":"WS2","title":"w2"}]' | jq -c .)
expect "plan: a new id for a painted workspace is followed" "$(is "$out" '{"op":"move","from":"WS1","id":"NEW"}')"
out=$(plan '{"queue":[]}' "$st" '[{"id":"NEW","title":"w1"}]' | jq -r '.op + " " + .id')
expect "plan: and cleared there when the step dropped" "$(is "$out" "move NEW"$'\n'"clear NEW")"
out=$(plan '{"queue":[]}' "$st" '[{"id":"WS2","title":"w2"}]' | jq -r '.op + " " + .id')
expect "plan: a workspace not shown is noted, not forgotten" "$(is "$out" "miss WS1")"
gone=$(jq -c '.WS1.missing = 1000' <<<"$st")
out=$(plan '{"queue":[]}' "$gone" '[{"id":"WS2","title":"w2"}]' "$base" false 5000)
expect "plan: and left on record" "$(is "$out" "")"
out=$(plan '{"queue":[]}' "$gone" '[{"id":"WS2","title":"w2"}]' "$base" false 90000 | jq -r '.op + " " + .id')
expect "plan: until it has been gone a day" "$(is "$out" "forget WS1")"
out=$(plan "$(jq -c '{queue: [], give_up: .queue}' <<<"$(docq "$(entry w1 one now 60)")")" | short)
expect "plan: a session given up on is still shown" "$(is "$out" "paint WS1 $R GO · 1:00 · one 0.01 true")"
front() { jq -nc --argjson e "$(entry w1 one "$1" "$2")" --arg s "$3" --argjson g "$4" --argjson t "${5:-3600}" \
    '{queue: [], current: ($e + {status: $s, let_go: $g, ttl: $t})}'; }
out=$(plan "$(front soon 250 waiting false)" "$st" | short)
expect "plan: a red row stays red while its session is in front" "$(is "$out" "label WS1 - GO · 4:00 · one 0.06 -")"
for c in "working false" "waiting true" "waiting false 300"; do
    # shellcheck disable=SC2086
    out=$(plan "$(front now 60 $c)")
    expect "plan: in front but $c: nothing" "$(is "$out" "")"
done
out=$(plan "$(docq "$(entry w1 one now 60)")" '{}' '[{"id":"WS1","title":"w1"},{"id":"WS3","title":"w1"}]')
expect "plan: a title cmux shows twice is left alone" "$(is "$out" "")"
two=$(jq -c '.groups.k = {name: "K", hat: "h2", sessions: {w1: {}}}' <<<"$base")
out=$(plan "$(docq "$(entry w1 one now 60)")" '{}' "$wss" "$two")
expect "plan: a title two servers record is left alone" "$(is "$out" "")"
out=$(plan "$(docq "$(entry w1 "a very long tab name that goes on" soon 290)")" | jq -r .label)
expect "plan: a long tab name is cut" "$(is "$out" "soon · 4m · a very long tab name th…")"

# --- rows_round over a stub cmux --------------------------------------------------
calls="$work/calls" cm="$work/cmux"; mkdir -p "$cm"
have_cmux() { return 0; }
mac_dark_wake() { return 1; }
still=1; rows_reduced_motion() { return "$still"; }
fail_on=""
fixture_tree='{"windows":[{"id":"WIN1","active":true,"workspaces":[
  {"id":"WS1","title":"w1","selected":false,"panes":[]},{"id":"WS2","title":"w2","selected":false,"panes":[]},
  {"id":"WS9","title":"notes","selected":true,"panes":[{"id":"P9","focused":true,"surfaces":[{"id":"SF9","title":"notes","selected_in_pane":true}]}]}]}]}'
cmux() {
    local a=("$@") ws="" label="" i
    [[ "${a[0]}" != --id-format ]] || a=("${a[@]:2}")
    printf '%s\n' "${a[*]}" >> "$calls"
    [[ -z "$fail_on" || "${a[*]}" != $fail_on* ]] || return 1
    for ((i = 0; i < ${#a[@]}; i++)); do
        [[ "${a[i]}" != --workspace ]] || ws=${a[i+1]}
        [[ "${a[i]}" != --label ]] || label=${a[i+1]}
    done
    case "${a[0]} ${a[1]:-}" in
        "tree --all") printf '%s' "$fixture_tree" ;;
        "sidebar-state "*) printf 'tab=%s\ncolor=%s\ncwd=/x\nprogress=%s\nstatus_count=0\n' "$ws" \
            "$(cat "$cm/$ws.color" 2>/dev/null || echo none)" "$(cat "$cm/$ws.progress" 2>/dev/null || echo none)" ;;
        "workspace-action set-color") printf '%s\n' "${a[2]}" > "$cm/$ws.color" ;;
        "workspace-action clear-color") rm -f "$cm/$ws.color" ;;
        "set-progress "*) printf '%.2f%s\n' "${a[1]}" "${label:+ $label}" > "$cm/$ws.progress" ;;
        "clear-progress "*) rm -f "$cm/$ws.progress" ;;
        *) return 1 ;;
    esac
}
# snap <seconds left for w1's session> [seconds left for w2's] [fetched ago]
snap() {
    jq -nc --argjson now "$(date +%s)" --argjson l1 "$1" --argjson l2 "${2:-3000}" --argjson ago "${3:-0}" '
        def e($s; $w; $t; $l): {session_id: $s, hat: "h1", group: "G", workspace: $w, tab: $t, window_id: "@1", status: "waiting",
            state: "warm", ttl: 3600, loss: "money", ctx: 1000, recache_tokens: 1000, deadline: ($now + $l), last_request: ($now - 60)};
        {fetched: ($now - $ago), entries: [e("s1"; "w1"; "one"; $l1), e("s2"; "w2"; "two"; $l2)], lost: []}' > "$q/snapshot.json"
}
echo 30 > "$q/visit-seconds"
round() { : > "$calls"; rows_round; }
changes() { grep -vE '^(tree|sidebar-state|rpc)' "$calls" | sed -E 's/[0-9]+:[0-9]{2}/T/; s/set-progress [0-9.]+/set-progress N/'; }
row() { printf '%s|%s' "$(cat "$cm/$1.color" 2>/dev/null)" "$(sed -E 's/^[0-9.]+ ?//; s/[0-9]+:[0-9]{2}/T/' "$cm/$1.progress" 2>/dev/null)"; }

snap 3000; round
expect "round: a calm queue asks cmux nothing" "$(is "$(cat "$calls")" "")"
# Left 290 with a 30 second visit: slack 260, soon.
snap 290; round
expect "round: soon paints amber and the countdown" "$(is "$(changes)" \
    "set-progress N --label soon · 4m · one --workspace WS1"$'\n'"workspace-action set-color $A --workspace WS1")"
round
expect "round: the same step again changes nothing" "$(is "$(changes)" "")"
snap 100; round
expect "round: now blinks three times, then stays red" "$(is "$(changes)" \
    "set-progress N --label GO · T · one --workspace WS1"$'\n'"$(for _ in 1 2 3; do
        echo "workspace-action set-color $R --workspace WS1"; echo "workspace-action set-color $A --workspace WS1"; done
        echo "workspace-action set-color $R --workspace WS1")")"
expect "round: only its own row changed" "$(is "$(row WS1) $(row WS2)" "$R|GO · T · one |")"
# At the default visit, 180 seconds, the queue has given it up by now.
rm "$q/visit-seconds"; snap 100; round
expect "round: still red with less than one visit left" "$(is "$(row WS1)" "$R|GO · T · one")"
echo 30 > "$q/visit-seconds"
snap 3000; round
expect "round: a request made in time clears the row" "$(is "$(changes)" \
    "workspace-action clear-color --workspace WS1"$'\n'"clear-progress --workspace WS1")"
expect "round: and nothing is left on record" "$(is "$(rows_state) $(row WS1)" "{} |")"

still=0; snap 100; round; still=1
expect "round: reduced motion goes straight to red" "$(is "$(grep -c set-color "$calls")" 1)"
queue_marks_put "$QUEUE_DIR/let-go" s1; round
expect "round: a session let go clears its row" "$(is "$(rows_state) $(row WS1)" "{} |")"
rm -f "$QUEUE_DIR/let-go"

snap 100; round; snap 100 3000 600; round
expect "round: a stale queue clears its rows" "$(is "$(rows_state) $(row WS1)" "{} |")"

echo '#1565C0' > "$cm/WS1.color"; echo '0.50 Building it' > "$cm/WS1.progress"
snap 290; round; snap 100; round
expect "round: painted over a colour of the user's" "$(is "$(row WS1)" "$R|GO · T · one")"
snap 3000; round
expect "round: which comes back, with its progress" "$(is "$(row WS1) $(cat "$cm/WS1.progress")" "#1565C0|Building it 0.50 Building it")"
snap 290; round; echo '#2E7D32' > "$cm/WS1.color"; snap 3000; round
expect "round: a colour set meanwhile stays" "$(is "$(row WS1)" "#2E7D32|Building it")"
snap 290; round; echo '#1565C0' > "$cm/WS1.color"; snap 100; round; snap 3000; round
expect "round: also when the step rose after it was set" "$(is "$(row WS1)" "#1565C0|Building it")"
rm -f "$cm"/WS1.*

snap 290; round; echo '0.70 Deploying' > "$cm/WS1.progress"; snap 230; round; snap 3000; round
expect "round: progress set meanwhile comes back" "$(is "$(cat "$cm/WS1.progress")" "0.70 Deploying")"
rm -f "$cm"/WS1.*

fail_on="workspace-action set-color"; snap 290; round; fail_on=""
expect "round: a colour that failed is on record as not done" "$(is "$(rows_state | jq -r .WS1.done)" false)"
round
expect "round: and is tried again" "$(is "$(row WS1) $(rows_state | jq -r .WS1.done)" "$A|soon · 4m · one true")"
fail_on="workspace-action clear-color"; snap 3000; round; fail_on=""
expect "round: a clear that failed stays on record" "$(is "$(rows_state | jq -r 'keys[]')" WS1)"
round
expect "round: and is tried again" "$(is "$(rows_state) $(row WS1)" "{} |")"
fail_on="sidebar-state"; snap 290; round; fail_on=""
expect "round: a row cmux will not describe is not painted" "$(is "$(changes)$(rows_state)" "{}")"

snap 290; round
jq -c '.prefs.next_rows = "off"' <<<"$base" > "$conf"; snap 100; round
expect "round: the pref off clears, and paints nothing" "$(is "$(rows_state) $(row WS1)" "{} |")"
round
expect "round: and then asks cmux nothing" "$(is "$(cat "$calls")" "")"
printf '%s\n' "$base" > "$conf"

# Every changing call names its workspace, and none makes hatter save focus.
snap 100 60; HATTER_FOCUS_FILE="$work/focus"; round; snap 3000; round
expect "round: no call moves focus or asks where it is" \
    "$(is "$(grep -cE '^(identify|focus|select|reorder)' "$calls") $([[ -e "$work/focus" ]] && echo saved)" "0 ")"
rm -f "$q/rows.json"

# --- reduced motion -----------------------------------------------------------------
unset -f rows_reduced_motion
eval "$(sed -n '/^rows_reduced_motion() {/,/^}/p' "$lib")"
sysmotion=0; defaults() { echo "$sysmotion"; }
mkdir -p "$HOME/.claude"
rows_reduced_motion && r=yes || r=no;            expect "motion: neither set" "$(is "$r" no)"
sysmotion=1; rows_reduced_motion && r=yes || r=no; expect "motion: the system's setting" "$(is "$r" yes)"
sysmotion=0; echo '{"prefersReducedMotion":true}' > "$HOME/.claude/settings.local.json"
rows_reduced_motion && r=yes || r=no;            expect "motion: Claude Code's setting" "$(is "$r" yes)"

# --- the watcher --------------------------------------------------------------------
# The real script, with a cmux on PATH whose event stream stays open.
mkdir -p "$work/bin"
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == --id-format ]] && shift 2
case "$1" in
    list-windows) echo '[]' ;;
    events) exec sleep 60 ;;
    sidebar-state) printf 'color=%s\nprogress=none\n' "$(cat "$STUB_COLOR" 2>/dev/null || echo none)" ;;
    workspace-action) echo "$2 $*" >> "$STUB_CALLS"; [[ "$2" != clear-color ]] || rm -f "$STUB_COLOR" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/cmux"
cp "$root/bin/hatter" "$work/bin/hatter-under-test"
export STUB_COLOR="$work/color" STUB_CALLS="$work/wcalls"
# watcher <TERM|update>: run it with a painted row on record, end it that way.
watcher() {
    echo "$A" > "$STUB_COLOR"; : > "$STUB_CALLS"
    echo '{"WS1":{"title":"w1","step":"soon","label":"soon · 4m · one","prior_color":null,"prior_progress":null,"done":true}}' > "$q/rows.json"
    # No round of its own: only the ending is looked at.
    PATH="$work/bin:$PATH" HATTER_ROWS_EVERY=9999999999 HATTER_BOOT_TIME=1 HATTER_WAKE_TIME=1 \
        /bin/bash "$work/bin/hatter-under-test" autosave watch >"$work/wout" 2>&1 </dev/null &
    local pid=$! i
    for ((i = 0; i < 100; i++)); do ls "${TMPDIR:-/tmp}"/hatter-watch.*/events >/dev/null 2>&1 && break; sleep 0.1; done
    sleep 1.5
    if [[ "$1" == TERM ]]; then kill -TERM "$pid"; else touch -t 203001010000 "$work/bin/hatter-under-test"; fi
    for ((i = 0; i < 100; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null; then echo "  the watcher did not end" >&2; kill -9 "$pid"; fi
    { wait "$pid"; } 2>/dev/null
}
export TMPDIR="$work"
watcher TERM
expect "watcher: told to stop, it clears its rows" "$(is "$(jq -c . "$q/rows.json") $(cat "$STUB_COLOR" 2>/dev/null)" "{} ")"
watcher update
expect "watcher: restarting for an update, it leaves them to the next one" \
    "$(is "$(jq -r 'keys[]' "$q/rows.json") $(cat "$STUB_CALLS")" "WS1 ")"

if [[ "$fails" -gt 0 ]]; then echo "$fails failed"; exit 1; fi
echo "all passed"
