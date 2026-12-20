#!/usr/bin/env bash
# Measuring the queue (#390).
#
#   - queue_events: a deadline met (a request before it), one lost to a cold
#     cache and one compacted, one lost after being let go, a lost line not
#     counted twice, an idle compaction that was due and did not come (and one
#     that did, which is not a skip), nothing on the first read
#   - a refresh over a stub state writes the records
#   - visits: opened by Next, closed by the next Next from that session or by
#     Back, with whether a request was sent; one left by hand for another
#     session, one too short and one too long are dropped
#   - the visit length: the default until enough visits, then their median
#     (never under 30 seconds); the upper quartile judges overload
#   - the records stay bounded
#   - next --stats, and --days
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
has() { grep -qF -- "$2" <<<"$1" && echo y || { printf '  no %q in:\n%s\n' "$2" "$1" >&2; echo n; }; }

lib="$work/hatter-lib.sh"
sed '/^# -* main$/,$d' "$root/bin/hatter" > "$lib"
export HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/home/.local/state"
mkdir -p "$XDG_CONFIG_HOME/hatter"
printf '{"version":3,"hats":{},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
# shellcheck source=/dev/null
source "$lib"
set +e
have_cmux() { return 1; }
q="$QUEUE_DIR"; st="$QUEUE_STATS_DIR"
mkdir -p "$q"

# --- queue_events --------------------------------------------------------------
# E(id; deadline; last request; loss): an entry as a snapshot keeps it, read at 1000.
E='def E($s; $d; $lr; $loss): {session_id: $s, hat: "h", group: null, workspace: "w", tab: $s,
       status: "waiting", state: "warm", ttl: 3600, loss: $loss, ctx: 300000, recache_tokens: 250000,
       deadline: $d, last_request: $lr, compacted: null};'
ev() {  # <old entries> <new entries> <new lost> [old lost] [letgo] [fetched]: the events, compact
    jq -nr --argjson letgo "${5:-[]}" "$PS_JQ_LIB$QUEUE_JQ$E"'
        queue_events({fetched: 1000, entries: ('"$1"'), lost: ('"${4:-[]}"')}; ('"$2"'); ('"$3"'); '"${6:-1100}"')
        | map("\(.outcome):\(.session_id):\(.tokens)") | join(" ")'
}
out=$(ev '[E("a"; 2000; 500; "money")]' '[E("a"; 4000; 1050; "money")]' '[]')
expect "a request before the deadline: met" "$(is "$out" "met:a:300000")"
out=$(ev '[E("a"; 2000; 500; "money")]' '[E("a"; 2000; 500; "money")]' '[]')
expect "no request: nothing yet" "$(is "$out" "")"
out=$(ev '[E("a"; 2000; 500; "money")]' '[E("a"; 2003; 503; "money")]' '[]')
expect "the same request read 3 seconds later (clock shift): not met" "$(is "$out" "")"
out=$(ev '[E("a"; 1050; 500; "money")]' '[E("a"; null; 500; "money") | .state = "cold"]' '[E("a"; 1050; 500; "money")]')
expect "lost to a cold cache: recached, with the tokens written again" "$(is "$out" "recached:a:250000")"
out=$(ev '[E("a"; 1050; 500; "context")]' '[E("a"; null; 500; "context")]' '[E("a"; 1050; 500; "context")]')
expect "lost to compaction: compacted, with the context it had" "$(is "$out" "compacted:a:300000")"
out=$(ev '[E("a"; 1050; 500; "money")]' '[]' '[E("a"; 1050; 500; "money")]' '[E("a"; 1050; 500; "money")]')
expect "a lost line already counted is not counted again" "$(is "$out" "")"
out=$(ev '[E("a"; 1050; 500; "money")]' '[]' '[E("a"; 1050; 500; "money")]' '[]' '[{"session_id":"a","at":600}]')
expect "lost after being let go: let-go" "$(is "$out" "let-go:a:250000")"
out=$(ev '[E("a"; 1050; 500; "context")]' '[E("a"; 3800; 500; "money")]' '[]')
expect "idle compaction due 50 seconds ago: too soon to call a skip" "$(is "$out" "")"
out=$(ev '[E("a"; 950; 500; "context")]' '[E("a"; 3800; 502; "money")]' '[]')
expect "idle compaction due 2.5 minutes ago, none came, no request: a skip" "$(is "$out" "skip:a:300000")"
out=$(ev '[E("a"; 950; 500; "context")]' '[E("a"; 3800; 502; "money")]' '[]' '[]' '[]' 1300)
expect "  judged once: the next read does not count it again" "$(jq -nr --argjson letgo '[]' "$PS_JQ_LIB$QUEUE_JQ$E"'
        queue_events({fetched: 1100, entries: [E("a"; 950; 500; "context")]}; [E("a"; 3800; 502; "money")]; []; 1300) | length' | grep -qx 0 && echo y || echo n)"
out=$(jq -nr --argjson letgo '[]' "$PS_JQ_LIB$QUEUE_JQ$E"'
        queue_events({fetched: 1000, entries: [E("a"; 950; 500; "context")]}; [E("a"; 3800; 500; "money") | .status = "snoozed"]; []; 1100)[0]
        | "\(.status) \(.snoozed) \(.running)"')
expect "  a skip says what was known: status, snoozed, running" "$(is "$out" "snoozed true true")"
out=$(ev '[E("a"; 950; 500; "context")]' '[E("a"; null; 500; "context") | .compacted = 1049]' '[]')
expect "idle compaction that came: not a skip" "$(is "$out" "")"
out=$(jq -nc --argjson letgo '[]' "$PS_JQ_LIB$QUEUE_JQ$E"'queue_events({}; [E("a"; 2000; 500; "money")]; []; 1100) | length')
expect "first read: no events" "$(is "$out" 0)"

# --- a refresh writes the records -------------------------------------------------------
state_doc() {  # <last request offset> <deadline_in>
    jq -nc --argjson now "$(date +%s)" --argjson lr "$1" --argjson d "$2" '
        {hats: [{name: "h1", groups: [], ungrouped: [{name: "w1", tabs: [
            {title: "one", window_id: "@1", agent: {session_id: "s1", status: "waiting",
             cache: {now: $now, state: "warm", ttl: 3600, loss: "money", ctx: 100000, recache_tokens: 100000,
                     deadline_in: $d, last_request: ($now + $lr), compacted: null}}}]}]}]}'
}
cmd_state() { cat "$work/state.json"; }
state_doc -600 3000 > "$work/state.json"; queue_refresh
expect "first refresh: no records" "$(is "$(cat "$st/deadlines" 2>/dev/null)" "")"
state_doc 0 3600 > "$work/state.json"; queue_refresh
expect "a request since: a met line" "$(is "$(awk '{print $2, $3, $4}' "$st/deadlines")" "s1 met 100000")"

# --- visits ---------------------------------------------------------------------
now=$(date +%s)
snapwith() {  # <last request>: the snapshot's s1 made its last request then
    jq -c --argjson lr "$1" '.entries[0].last_request = $lr' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
}
rm -f "$st/visits"
printf 's1 %s\n' "$((now - 100))" > "$q/visit-open"
stats_visit_close s1
expect "a visit closed by Next from it: recorded, sent not known yet" \
    "$(is "$(awk '{print $2 - $1, $3, $4}' "$st/visits")" "100 s1 ?")"
expect "  and closed" "$(is "$([[ -e "$q/visit-open" ]] && echo open || echo closed)" closed)"
# A later read settles it: a request since it arrived, or not.
settle() {  # <last request>: a read, QUEUE_VISIT_SETTLE after the visit ended
    jq -c --argjson lr "$1" --argjson t "$((now + 20))" '.fetched = $t | .entries[0].last_request = $lr' \
        "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
    stats_events "$q/snapshot.json"
}
settle "$((now - 50))"
expect "  a later read with a request since it arrived: sent" "$(is "$(awk '{print $4}' "$st/visits")" 1)"
printf 's1 %s\n' "$((now - 100))" > "$q/visit-open"; stats_visit_close --back
settle "$((now - 500))"
expect "a short visit closed by Back, no request: recorded, not sent" "$(is "$(tail -n 1 "$st/visits" | awk '{print $4}')" 0)"
n=$(wc -l < "$st/visits")
printf 's1 %s\n' "$((now - 900))" > "$q/visit-open"; stats_visit_close --back
expect "a long one closed by Back (the user may have moved by hand): dropped" "$(is "$(wc -l < "$st/visits")" "$n")"
printf 's1 %s\n' "$((now - 100))" > "$q/visit-open"; stats_visit_close s9
expect "left by hand for another session: dropped" "$(is "$(wc -l < "$st/visits")" "$n")"
printf 's1 %s\n' "$((now - 100))" > "$q/visit-open"; stats_visit_close ""
expect "left from a tab that names no session: dropped" "$(is "$(wc -l < "$st/visits")" "$n")"
printf 's1 %s\n' "$now" > "$q/visit-open"; stats_visit_close s1
expect "too short: dropped" "$(is "$(wc -l < "$st/visits")" "$n")"
printf 's1 %s\n' "$((now - 4000))" > "$q/visit-open"; stats_visit_close s1
expect "too long: dropped" "$(is "$(wc -l < "$st/visits")" "$n")"
stats_visit_open s1
expect "Next opens a visit on the session it went to" "$(is "$(awk '{print $1}' "$q/visit-open")" s1)"
stats_visit_open ''
expect "  none when it does not know the session" "$(is "$([[ -e "$q/visit-open" ]] && echo open || echo none)" none)"

# --- the visit length ----------------------------------------------------------------
rm -f "$q/visit-seconds" "$st/visit-hi"
: > "$st/visits"
for i in 1 2 3 4 5 6 7 8 9; do stats_append visits "$((now - 1000)) $((now - 1000 + 60 * i)) s$i 1"; done
stats_visit_update
expect "under 10 visits: no measured length" "$(is "$([[ -e "$q/visit-seconds" ]] && echo set || echo unset)" unset)"
stats_append visits "$((now - 1000)) $((now - 1000 + 600)) s10 1"
stats_visit_update
expect "10 visits (60..600 s): the median, between the middle two" "$(is "$(cat "$q/visit-seconds")" 330)"
expect "  the upper quartile" "$(is "$(cat "$st/visit-hi")" 480)"
: > "$st/visits"
for i in 1 2 3 4 5 6 7 8 9 10; do stats_append visits "$((now - 100)) $((now - 90)) s$i 0"; done
stats_visit_update
expect "a median under 30 seconds counts as 30" "$(is "$(cat "$q/visit-seconds")" 30)"
queue_inputs
expect "queue_inputs reads both" "$(is "$visit $visit_hi" "30 30")"
echo 300 > "$q/visit-seconds"; echo 480 > "$st/visit-hi"
queue_inputs
expect "  the measured values" "$(is "$visit $visit_hi" "300 480")"
# Two sessions with 800 and 900 left: at 300 a visit both can be reached
# (800 - 300, 900 - 600); at 480 the second cannot (900 - 960).
P='def P($s; $l): {session_id: $s, hat: "h", group: null, workspace: "w", tab: "t", status: "waiting",
                   state: "warm", ttl: 3600, loss: "money", ctx: 100, recache_tokens: 100, left: $l, last_request: 0};'
ov() { jq -nc ${1:+--argjson visit_hi "$1"} "$PS_JQ_LIB$QUEUE_JQ$P"'[P("a"; 800), P("b"; 900)] | queue_plan(null; []; 300; true) | .overload'; }
expect "overload judged with the visit alone" "$(is "$(ov)" false)"
expect "overload judged with the upper quartile, so flagged early" "$(is "$(ov 480)" true)"

# --- bounded ------------------------------------------------------------------------
QUEUE_STATS_MAX=5
for i in 1 2 3 4 5 6 7 8; do stats_append deadlines "$now s$i met 1"; done
expect "a record is cut to its newest lines" "$(is "$(wc -l < "$st/deadlines" | tr -d ' ') $(head -n 1 "$st/deadlines" | awk '{print $2}')" "5 s4")"
QUEUE_STATS_MAX=2000

# --- next --stats -------------------------------------------------------------------
: > "$st/deadlines"; : > "$st/visits"; rm -f "$st/skips"
stats_append deadlines "$now a met 1000"
stats_append deadlines "$now b met 1000"
stats_append deadlines "$now c recached 1500000"
stats_append deadlines "$now d compacted 300000"
stats_append deadlines "$now e let-go 9"
stats_append deadlines "$((now - 10 * 86400)) old recached 999"
stats_append skips "$now f waiting false true 300000"
printf '%s s1 sent\n%s s1 kept\n%s s2 failed\n' "$now" "$now" "$now" > "$q/keep-warm.log"
stats_append visits "$((now - 200)) $((now - 100)) s1 1"
echo 180 > "$q/visit-seconds"
out=$( (cmd_next --stats) 2>&1)
expect "--stats: deadlines" "$(has "$out" "Last 7 days: 2 deadlines met, 2 lost (1 gone cold, 1.5M re-cached; 1 compacted), 1 let go.")"
expect "--stats: keep warm" "$(has "$out" "Keep warm: 1 sent, 1 kept, 0 not seen, 1 not sent.")"
expect "--stats: visits, the default length" "$(has "$out" "Visits: 1, 1 with a request sent. A visit counts 3m00s (the default until 10 visits are measured).")"
expect "--stats: skips" "$(has "$out" "Idle compactions due that did not come: 1")"
rm -f "$st/visits"
out=$( (cmd_next --stats) 2>&1)
expect "--stats with no visits yet: no error" "$(is "$(grep -c 'No such file' <<<"$out")" 0)"
out=$( (cmd_next --days 3) 2>&1)
expect "--days without --stats is refused" "$(has "$out" "--days goes with --stats")"
out=$( (cmd_next --stats --days 30) 2>&1)
expect "--stats --days 30 takes in older lines" "$(has "$out" "3 lost (2 gone cold")"
out=$( (cmd_next --stats --days x) 2>&1)
expect "--days must be a number" "$(has "$out" "--days takes a whole number")"

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
