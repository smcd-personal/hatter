#!/usr/bin/env bash
# The queue hatter next reads (#384).
#
#   - queue_plan, the order: plain deadline order; the tie-break (context
#     before money, then the larger); nearness allowed and refused at the
#     urgent line (15 minutes in these tests), and its ranks (workspace, group, hat, compared within
#     one hat); a passed-over session at the back, back in front when its
#     slack runs short, and still behind after a request (round robin); one
#     short session holding only its own place, not the whole queue; the hold
#     after Next (a short session just left waits its turn, sets no baseline,
#     and the pref); overload,
#     where dropping the cheapest session overall would not make the rest
#     reachable, and where more than one must go; the exact boundary of each
#     step; a 5 minute cache session kept out, and queued with quiet off;
#     sessions that are not candidates; the current session, kept out of the
#     queue with its own step; a session blocked on a dialog ahead of the
#     rest under the room test, never when held, never for a turn that ended
#     by asking (#434)
#   - queue_lost: compacted, gone cold, saved by a request, still running,
#     unknown, closed
#   - queue_entries: a state document flattened, times moved to this clock
#   - end to end, no server: queue_refresh over a stub state, and next
#     --json / --list over the snapshot, including a stale one, the passed
#     file and the visit length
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
printf '{"version":3,"hats":{},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
# shellcheck source=/dev/null
source "$lib"
set +e
have_cmux() { return 1; }

# E(id; left): a warm session waiting on the user on hat h1, group g1, in a
# workspace of its own, 100K in context, losing money at its deadline.
E='def E($s; $l): {session_id: $s, hat: "h1", group: "g1", workspace: "w-\($s)", tab: "t",
                   status: "waiting", state: "warm", ttl: 3600, loss: "money", ctx: 100000,
                   recache_tokens: 100000, left: $l, last_request: 0};'
# plan <entries> [here] [passed] [visit] [quiet]: the plan, compact.
# The tests below name 15 minutes, set with URGENT=900; the default is 30 (#419).
plan() {
    jq -nc --argjson urgent "${URGENT:-900}" --argjson now "${NOW:-null}" --argjson hold "${HOLD:-300}" "$PS_JQ_LIB$QUEUE_JQ$E"'('"$1"') | queue_plan('"${2:-null}"'; '"${3:-[]}"'; '"${4:-180}"'; '"${5:-true}"')'
}
order() { jq -r '[.queue[].session_id] | join(" ")' <<<"$1"; }
why() { jq -r --arg s "$2" '.queue[] | select(.session_id == $s) | .why' <<<"$1"; }

# --- the urgent line is a setting (#419) -----------------------------------
# The default is 30 minutes: far at 1500 left, behind n, keeps 1500 - 360 = 1140
# of slack, which is under 30 minutes (so n does not go first) and over 15.
unset_plan() { jq -nc "$PS_JQ_LIB$QUEUE_JQ$E"'('"$1"') | queue_plan('"$2"'; []; 180; true)'; }
here='{hat: "h1", group: "g1", workspace: "w-n"}'
out=$(unset_plan '[E("far"; 1500), E("n"; 9000)]' "$here")
expect "default urgent line 30 minutes: deadline order holds at 19 minutes of slack" "$(is "$(order "$out")" "far n")"
out=$(URGENT=900 plan '[E("far"; 1500), E("n"; 9000)]' "$here")
expect "urgent line set to 15 minutes: the same queue lets n go first" "$(is "$(order "$out")" "n far")"
out=$(URGENT=2700 plan '[E("far"; 2500), E("n"; 9000)]' "$here")
expect "urgent line set to 45 minutes: 2500 left keeps nearness refused" "$(is "$(order "$out")" "far n")"
stepu() { jq -r '.queue[0].step' <<<"$(unset_plan "[E(\"a\"; $1)]" null)"; }
expect "default: heads-up at 30 minutes of slack" "$(is "$(stepu 1980) $(stepu 1981)" "heads-up calm")"
for v in '' 'null' '{}' '"x"' 0 721 -5 2.5 '"45"' 45; do
    printf '{"version":3,"hats":{},"groups":{},"prefs":{"next_urgent_minutes":%s}}\n' "${v:-null}" | sed 's/:null}}/:null}}/' > "$XDG_CONFIG_HOME/hatter/config.json"
    case "$v" in 45|'"45"') want=2700 ;; *) want=1800 ;; esac
    expect "pref next_urgent_minutes=${v:-unset} gives $want seconds" "$(is "$(queue_urgent)" "$want")"
done
printf '{"version":3,"hats":{},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
expect "no pref: 30 minutes" "$(is "$(queue_urgent)" 1800)"
# The hold after Next is a setting too (#426).
for v in 'null' '{}' '"x"' 0 721 -5 2.5 '"10"' 10; do
    printf '{"version":3,"hats":{},"groups":{},"prefs":{"next_pass_hold_minutes":%s}}\n' "$v" > "$XDG_CONFIG_HOME/hatter/config.json"
    case "$v" in 10|'"10"') want=600 ;; *) want=300 ;; esac
    expect "pref next_pass_hold_minutes=$v gives $want seconds" "$(is "$(queue_hold)" "$want")"
done
printf '{"version":3,"hats":{},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
expect "no hold pref: 5 minutes" "$(is "$(queue_hold)" 300)"

# --- order -----------------------------------------------------------------
out=$(plan '[E("a"; 3000), E("b"; 1000), E("c"; 2000)]')
expect "earliest deadline first" "$(is "$(order "$out")" "b c a")"
expect "slack: time left less the visits ahead and one for itself" \
    "$(is "$(jq -r '[.queue[].slack] | join(" ")' <<<"$out")" "820 1640 2460")"
expect "positions count from 1" "$(is "$(jq -r '[.queue[].position] | join(" ")' <<<"$out")" "1 2 3")"

out=$(plan '[E("m"; 1000), E("c"; 1000) + {loss: "context"}]')
expect "tie: context loss before money" "$(is "$(order "$out")" "c m")"
out=$(plan '[E("s"; 1000), E("l"; 1000) + {ctx: 300000}]')
expect "tie, same loss: the larger first" "$(is "$(order "$out")" "l s")"

# Nearness. "n" shares the workspace the user is in.
here='{hat: "h1", group: "g1", workspace: "w-n"}'
out=$(plan '[E("far"; 2000), E("n"; 3000)]' "$here")
expect "nearness allowed: every slack stays over 15 minutes" "$(is "$(order "$out")" "n far")"
expect "nearness says why" "$(is "$(why "$out" n)" "same workspace")"
# far behind n has 1260 - 360 = 900 of slack: not over 15 minutes.
out=$(plan '[E("far"; 1260), E("n"; 3000)]' "$here")
expect "nearness refused at exactly 15 minutes of slack" "$(is "$(order "$out")" "far n")"
expect "refused nearness says why" "$(is "$(why "$out" far)" "earliest deadline: a preferred one would leave too little slack")"
out=$(plan '[E("far"; 1261), E("n"; 3000)]' "$here")
expect "nearness allowed one second over the line" "$(is "$(order "$out")" "n far")"
out=$(plan '[E("far"; 900), E("n"; 3000)]' "$here")
expect "nearness refused when deadline order itself is tight" "$(is "$(order "$out")" "far n")"

here='{hat: "h1", group: "g1", workspace: "w-z"}'
out=$(plan '[E("x"; 2000) + {hat: "h2", group: "g1", workspace: "w-z"},
             E("hat"; 2500) + {group: "g2"}, E("grp"; 3000), E("ws"; 3500) + {workspace: "w-z"}]' "$here")
expect "near ranks: workspace, group, hat; another hat with the same names is not near" \
    "$(is "$(order "$out")" "ws grp hat x")"
expect "ranks say why" "$(is "$(jq -r '[.queue[].why] | join(", ")' <<<"$out")" \
    "same workspace, same group, same hat, earliest deadline")"

# Passed over.
passed='[{session_id: "p", at: 10}]'
passed2='[{session_id: "a", at: 10}]'
out=$(plan '[E("p"; 2000), E("q"; 3000)]' null "$passed")
expect "passed over goes to the back" "$(is "$(order "$out")" "q p")"
expect "passed over says why" "$(is "$(why "$out" p)" "passed over: its turn, left longest ago")"
expect "passed over is marked" "$(is "$(jq -r '.queue[] | select(.session_id == "p") | .passed' <<<"$out")" "true")"
out=$(plan '[E("p"; 1260), E("q"; 3000)]' null "$passed")
expect "passed over returns to the front when its slack runs short" "$(is "$(order "$out")" "p q")"
expect "and the queue says so" "$(is "$(why "$out" p)" "passed over, back in front: its time is short")"
# Round robin (#405): answering a session before moving on is a visit; its
# requests since do not bring it back ahead of the sessions not visited.
out=$(plan '[E("p"; 2000) + {last_request: 20}, E("q"; 3000)]' null "$passed")
expect "a request since it was left keeps it behind" "$(is "$(order "$out") $(jq -r '.queue[1].passed' <<<"$out")" "q p true")"
out=$(plan '[E("p"; 2000), E("r"; 2500), E("q"; 3000)]' null '[{session_id: "r", at: 10}, {session_id: "p", at: 20}]')
expect "never left first, then the one left longest ago" "$(is "$(order "$out")" "q r p")"
out=$(plan '[E("p"; 1250), E("r"; 3000), E("q"; 3200)]' null '[{session_id: "r", at: 10}, {session_id: "p", at: 20}]')
expect "the slack guard still wins over the turn" "$(is "$(order "$out") / $(why "$out" p)" "p q r / passed over, back in front: its time is short")"
out=$(plan '[E("p"; 2000), E("q"; 3000)]' '{session_id: null, hat: "h1", group: "g1", workspace: "w-p"}' "$passed")
expect "left beats near: a nearer session left with Next waits" "$(is "$(order "$out")" "q p")"
# A short session does not put the whole queue in deadline order (#415).
# With 10 minute visits, t behind a and c has 2600 - 1800 = 800 of slack:
# under 15 minutes. From b, a was left with Next; a and c have room.
here2='{session_id: "b", hat: "h2", group: "g2", workspace: "w-b"}'
tight='[E("a"; 2400), E("b"; 2450), E("c"; 2500), E("t"; 2600)]'
out=$(plan "$tight" "$here2" "$passed2" 600)
expect "tight tail: the session just left waits, no bounce back to it" "$(is "$(order "$out")" "c a t")"
expect "c first is round robin; a is then too short to go behind t" "$(is "$(why "$out" c) / $(why "$out" a)" "its turn: earlier ones were left with Next / passed over, back in front: its time is short")"
expect "the tight one keeps its place" "$(is "$(jq -r '.queue[2].slack' <<<"$out")" "800")"
out=$(plan "$tight" "$here2" '[]' 600)
expect "tight tail, nothing left with Next: deadline order" "$(is "$(order "$out")" "a c t")"
out=$(plan '[E("a"; 1400), E("b"; 2450), E("c"; 2500), E("t"; 2600)]' "$here2" "$passed2" 600)
expect "the one left is short itself: it comes back first" "$(is "$(order "$out") / $(why "$out" a)" "a c t / passed over, back in front: its time is short")"
# Its why names the reason it was placed: u, never left, cannot go first;
# p, left longest ago, goes in its turn (not "time is short"); x, left last,
# then takes the earliest deadline because u behind it would leave x short.
out=$(plan '[E("x"; 2200), E("p"; 2500), E("u"; 3100)]' null '[{session_id: "p", at: 10}, {session_id: "x", at: 30}]' 600)
expect "why: turn and time told apart" "$(is "$(order "$out") / $(why "$out" p) / $(why "$out" x)" \
    "p x u / passed over: its turn, left longest ago / passed over, back in front: its time is short")"

# The hold after Next (#426). a and b are both short (under 15 minutes of
# slack in any order); r has room. Without the hold, a left with Next takes
# the front back on its time, and Next from b goes straight back to a.
short2='[E("a"; 1000), E("b"; 1100), E("r"; 5000)]'
out=$(NOW=1030 plan "$short2" '{session_id: "b", hat: "h2"}' '[{session_id: "a", at: 1000}]')
expect "hold: a short session just left waits behind one with room" "$(is "$(order "$out")" "r a")"
expect "hold: it says so, and is marked held" \
    "$(is "$(why "$out" a) / $(jq -r '.queue[1].held' <<<"$out")" "passed over just now: held back 5m after Next / true")"
out=$(NOW=1300 plan "$short2" '{session_id: "b", hat: "h2"}' '[{session_id: "a", at: 1000}]')
expect "hold over at exactly 5 minutes: back in front on its time" \
    "$(is "$(order "$out") / $(why "$out" a) / $(jq -r '.queue[0].held' <<<"$out")" "a r / passed over, back in front: its time is short / false")"
out=$(NOW=1299 plan "$short2" '{session_id: "b", hat: "h2"}' '[{session_id: "a", at: 1000}]')
expect "hold: one second before it ends, still held" "$(is "$(order "$out")" "r a")"
out=$(NOW=1030 plan "$short2" '{session_id: "b", hat: "h2"}' '[]')
expect "hold: nothing left with Next, deadline order" "$(is "$(order "$out")" "a r")"
out=$(NOW=1030 HOLD=60 plan "$short2" '{session_id: "b", hat: "h2"}' '[{session_id: "a", at: 1000}]')
expect "hold: a shorter hold, still running at 30 seconds" "$(is "$(order "$out") / $(why "$out" a)" "r a / passed over just now: held back 1m after Next")"
out=$(NOW=1070 HOLD=60 plan "$short2" '{session_id: "b", hat: "h2"}' '[{session_id: "a", at: 1000}]')
expect "hold: a shorter hold, over at 70 seconds" "$(is "$(order "$out")" "a r")"
# Both short ones left in turn: the one with room comes next, then the one
# left longest ago, never a switch between the two.
out=$(NOW=1030 plan "$short2" null '[{session_id: "a", at: 1000}, {session_id: "b", at: 1020}]')
expect "hold: two short sessions left in turn do not take the front" "$(is "$(order "$out")" "r a b")"
# Held ones among themselves go by their turn, not their deadlines: b was
# left first, so it comes before a although a is due sooner.
out=$(NOW=1030 plan "$short2" null '[{session_id: "b", at: 1000}, {session_id: "a", at: 1020}]')
expect "hold: held sessions go in turn, whatever their deadlines" "$(is "$(order "$out")" "r b a")"
# A short session not left keeps its claim: r is nearer, but b behind it
# would have 740 of slack, under the line and less than its 920 first.
here3='{hat: "h1", group: "g1", workspace: "w-r"}'
out=$(NOW=1030 plan "$short2" "$here3" '[{session_id: "a", at: 1000}]')
expect "hold: an unheld short session still takes its deadline place" "$(is "$(order "$out")" "b r a")"
# The held one is not in the way when the room test is worked out: with a
# at the back, b behind r keeps 1400 - 360 = 1040, over the line, so r goes
# first. Counting a ahead of b would leave it 860 and refuse r.
out=$(NOW=1030 plan '[E("a"; 1000), E("b"; 1400), E("r"; 5000)]' "$here3" '[{session_id: "a", at: 1000}]')
expect "hold: a held session sets no baseline for the others" "$(is "$(order "$out")" "r b a")"

# Overload. a and b cannot both be reached; c, the cheapest overall, can.
out=$(plan '[E("a"; 240), E("b"; 240) + {ctx: 200000, recache_tokens: 200000}, E("c"; 3600) + {ctx: 1000, recache_tokens: 1000}]')
expect "overload: the least valuable of the unreachable goes, not the cheapest overall" \
    "$(is "$(order "$out") / $(jq -r '[.give_up[].session_id] | join(" ")' <<<"$out")" "b c / a")"
expect "overload is flagged and says why" \
    "$(is "$(jq -r '"\(.overload) \(.give_up[0].why)"' <<<"$out")" "true cannot be reached with the others in time; least to lose")"
out=$(plan '[E("a"; 240) + {loss: "context"}, E("b"; 240) + {ctx: 200000, recache_tokens: 200000}]')
expect "overload: context weighs three times money" \
    "$(is "$(order "$out") / $(jq -r '[.give_up[].session_id] | join(" ")' <<<"$out")" "a / b")"
out=$(plan '[E("a"; 200), E("b"; 200) + {ctx: 300000, recache_tokens: 300000},
             E("c"; 200) + {ctx: 200000, recache_tokens: 200000}]')
expect "overload names every session to give up" \
    "$(is "$(order "$out") / $(jq -r '[.give_up[].session_id] | sort | join(" ")' <<<"$out")" "b / a c")"
out=$(plan '[E("a"; 3000), E("b"; 1000)]')
expect "no overload when all can be reached" "$(is "$(jq -r '"\(.overload) \(.give_up | length)"' <<<"$out")" "false 0")"

# Under a visit left (#388): given up even alone, but marked, since going
# there now can still save it. One given up for the others' sake is not.
under() { jq -r '[.give_up[] | "\(.session_id) \(.under_visit) \(.why)"] | join(", ")' <<<"$1"; }
expect "under a visit left, alone: given up and marked" \
    "$(is "$(under "$(plan '[E("a"; 179)]')")" "a true less than a visit left: only going now can save it")"
expect "a whole visit left, alone: queued" "$(is "$(order "$(plan '[E("a"; 180)]')")" "a")"
expect "given up for the others: not marked" \
    "$(is "$(under "$(plan '[E("a"; 240), E("b"; 240) + {recache_tokens: 200000}]')")" "a false cannot be reached with the others in time; least to lose")"

# Steps, from slack (time left less 180 for a lone session).
# A session with less than a visit left cannot be reached: it is to give up.
step() { jq -r '(.queue[0].step // .give_up[0].step // .lost[0].step)' <<<"$(plan "[E(\"a\"; $1)]")"; }
for c in "1081 calm" "1080 heads-up" "481 heads-up" "480 soon" "301 soon" "300 now" "1 now" "0 lost" "-5 lost"; do
    expect "step at time left ${c% *}: ${c#* }" "$(is "$(step "${c% *}")" "${c#* }")"
done
out=$(plan '[E("a"; 0), E("b"; 1000)]')
expect "a lost session leaves the queue with one line" \
    "$(is "$(order "$out") / $(jq -r '.lost[] | "\(.session_id): \(.why)"' <<<"$out")" \
          "b / a: cache gone cold: the next prompt writes 100k again")"
out=$(plan '[E("a"; 0) + {loss: "context", ctx: 412000}]')
expect "a lost context says so" "$(is "$(jq -r '.lost[0].why' <<<"$out")" "context compacted at 412k")"

# Short caches.
out=$(plan '[E("s"; 200) + {ttl: 300}, E("b"; 1000)]')
expect "a 5 minute cache stays out of the queue" "$(is "$(order "$out")" "b")"
expect "and is shown with its countdown, its step from its time left" "$(is "$(jq -r '.short[] | "\(.session_id) \(.left) \(.step)"' <<<"$out")" "s 200 soon")"
out=$(plan '[E("s"; 200) + {ttl: 300}, E("b"; 1000)]' null '[]' 180 false)
expect "quiet off: a 5 minute cache is queued" "$(is "$(order "$out") $(jq -r '.short | length' <<<"$out")" "s b 0")"

out=$(plan '[E("s"; -5) + {ttl: 300}]')
expect "quiet: a 5 minute cache past its deadline raises no lost line" "$(is "$(jq -r '"\(.lost | length) \(.short | length)"' <<<"$out")" "0 0")"

# Not candidates.
out=$(plan '[E("w"; 900) + {status: "working"}, E("c"; null) + {state: "cold"}, E("u"; 900) + {state: "unknown"},
             E("z"; 900) + {status: "snoozed"}, E("n"; null), E("q"; 900) + {status: "question"},
             E("ap"; 1000) + {status: "approval"}]')
expect "working, cold, unknown, snoozed and no-deadline sessions are not candidates" "$(is "$(order "$out")" "q ap")"

# The current session.
out=$(plan '[E("a"; 250), E("b"; 1000)]' '{session_id: "a", hat: "h1", group: "g1", workspace: "w-a"}')
expect "the current session is not in the queue" "$(is "$(order "$out")" "b")"
expect "the current session has its own step, from its time left" \
    "$(is "$(jq -r '"\(.current.session_id) \(.current.step)"' <<<"$out")" "a soon")"
out=$(plan '[E("a"; 250) + {status: "working"}]' '{session_id: "a"}')
expect "a working current session still has its step" "$(is "$(jq -r '.current.step' <<<"$out")" "soon")"

# --- queue_lost ------------------------------------------------------------
# One old candidate, deadline 1000, last request 0; the new entries, at 1100.
lost() {
    jq -nc "$PS_JQ_LIB$QUEUE_JQ$E"'
        [E("x"; null) + {deadline: 1000}] as $old
        | ('"$1"') | queue_lost($old; '"${2:-1100}"'; true) | map("\(.session_id) \(.loss)") | join(",")'
}
expect "lost: compacted after its last request" "$(is "$(lost '[E("x"; null) + {compacted: 1001, last_request: 1001}]')" '"x context"')"
expect "lost: compacted a little before the deadline, now cold" "$(is "$(lost '[E("x"; null) + {state: "cold", compacted: 950}]' 960)" '"x context"')"
expect "not yet: cold before the deadline with no compaction" "$(is "$(lost '[E("x"; null) + {state: "cold"}]' 960)" '""')"
expect "lost: gone cold" "$(is "$(lost '[E("x"; null) + {state: "cold"}]')" '"x money"')"
expect "lost: a request only after the deadline" "$(is "$(lost '[E("x"; null) + {last_request: 1050}]')" '"x money"')"
expect "saved: a request before the deadline" "$(is "$(lost '[E("x"; null) + {last_request: 500}]')" '""')"
expect "not yet: the deadline is still ahead" "$(is "$(lost '[E("x"; null) + {state: "cold"}]' 900)" '""')"
expect "no claim: the new state is unknown" "$(is "$(lost '[E("x"; null) + {state: "unknown"}]')" '""')"
expect "no claim: the tab is gone" "$(is "$(lost '[]')" '""')"

# --- blocked on a dialog (#434) --------------------------------------------
# A session stopped mid-turn on a dialog goes ahead of the rest under the
# same room test: one short on time keeps its place, and a held one gets no
# preference. A turn that ended by asking is not blocked.
B='+ {status: "approval", blocked: true}'
out=$(plan "[E(\"a\"; 3000), E(\"k\"; 5000) $B]")
expect "blocked: goes ahead of an earlier deadline with room" "$(is "$(order "$out") / $(why "$out" k)" "k a / blocked: waiting for your approval")"
out=$(plan '[E("a"; 3000), E("k"; 5000) + {status: "question", blocked: true}]')
expect "blocked: a question dialog says it waits for an answer" "$(is "$(why "$out" k)" "blocked: waiting for your answer")"
out=$(plan "[E(\"s\"; 1200), E(\"k\"; 5000) $B]")
expect "blocked: a session short on time keeps its place ahead" "$(is "$(order "$out")" "s k")"
out=$(plan "[E(\"s\"; 1200), E(\"a\"; 3000), E(\"k\"; 5000) $B]")
expect "blocked: after the short one, before the one with room" "$(is "$(order "$out")" "s k a")"
out=$(plan "[E(\"u\"; 3000), E(\"k\"; 4000) $B]" null '[{session_id: "k", at: 10}]')
expect "blocked: ahead of round robin once the hold is over" "$(is "$(order "$out")" "k u")"
out=$(NOW=1030 plan "[E(\"u\"; 3000), E(\"k\"; 4000) $B]" null '[{session_id: "k", at: 1000}]')
expect "blocked: a held one gets no preference" "$(is "$(order "$out") / $(why "$out" k)" "u k / passed over just now: held back 5m after Next")"
out=$(plan '[E("a"; 3000), E("q"; 5000) + {status: "question", blocked: false}]')
expect "blocked: a turn that ended by asking keeps deadline order" "$(is "$(order "$out")" "a q")"
out=$(plan "[E(\"a\"; 3000), E(\"k\"; 5000) $B]")
expect "blocked: marked on the entry" "$(is "$(jq -c '[.queue[].blocked]' <<<"$out")" '[true,null]')"

# --- queue_entries ---------------------------------------------------------
doc='{"hats":[{"name":"h1","groups":[{"name":"G","workspaces":[{"name":"w","tabs":[
  {"title":"t","window_id":"@1","agent":{"session_id":"s","status":"approval","blocked":true,"cache":{"now":1000,"state":"warm",
   "ttl":3600,"loss":"money","ctx":5,"recache_tokens":5,"deadline_in":600,"last_request":900,"compacted":null}}},
  {"title":"sh","window_id":"@2","agent":null}]}]}],
  "ungrouped":[{"name":"u","tabs":[{"title":"x","window_id":"@3","agent":{"session_id":"v","status":"working",
   "cache":{"now":1000,"state":"cold","ttl":3600,"loss":null,"ctx":5,"recache_tokens":5,"deadline_in":null,
   "last_request":100,"compacted":{"at":200,"trigger":"auto"}}}}]}]}]}'
out=$(jq -c "$PS_JQ_LIB$QUEUE_JQ"'queue_entries(1100)' <<<"$doc")
expect "entries: one per agent tab, grouped and not" \
    "$(is "$(jq -r 'map("\(.session_id) \(.group) \(.workspace) \(.tab) \(.window_id)") | join(", ")' <<<"$out")" "s G w t @1, v null u x @3")"
expect "entries: blocked carried, false when absent" \
    "$(is "$(jq -c 'map(.blocked)' <<<"$out")" '[true,false]')"
expect "entries: times moved to this clock" \
    "$(is "$(jq -r 'map("\(.deadline) \(.last_request) \(.compacted)") | join(", ")' <<<"$out")" "1700 1000 null, null 200 300")"

# --- end to end, no server --------------------------------------------------
now=$(date +%s)
q="$XDG_STATE_HOME/hatter/queue"
# These sessions' times are set for a 15 minute urgent line, so set the pref
# (#419); the first check below runs it as set, and one at the end, as unset.
printf '{"version":3,"hats":{},"groups":{},"prefs":{"next_urgent_minutes":15}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
# state <deadline_in for s1> <state for s1>: a state document with three
# sessions, as the server clock has it now.
state_doc() {
    jq -nc --argjson now "$(date +%s)" --argjson d "$1" --arg st "$2" '
        def tab($s; $t; $d; $st; $ctx): {title: $t, window_id: "@\($s)", agent: {session_id: $s, status: "waiting",
            cache: {now: $now, state: $st, ttl: 3600, loss: "money", ctx: $ctx, recache_tokens: $ctx,
                    deadline_in: (if $st == "warm" then $d else null end), last_request: ($now - 600), compacted: null}}};
        {hats: [{name: "h1", groups: [{name: "G", workspaces: [
            {name: "w1", tabs: [tab("s1"; "one"; $d; $st; 100000), tab("s2"; "two"; 3000; "warm"; 100000)]},
            {name: "w2", tabs: [tab("s3"; "three"; 2400; "warm"; 100000)]}]}], ungrouped: []}]}'
}
cmd_state() { cat "$work/state.json"; }
state_doc 1500 warm > "$work/state.json"
queue_refresh
expect "refresh writes the snapshot" "$(is "$(jq -r '.entries | map(.session_id) | join(" ")' "$q/snapshot.json")" "s1 s2 s3")"
expect "refresh leaves no lock" "$(is "$([[ -e "$q/.lock" ]] && echo left || echo gone)" "gone")"

out=$(cmd_next --json --here s2)
expect "next --json: the pref moves the line (s1 has about 1300 of slack: calm at 15, heads-up at 30)" \
    "$(is "$(jq -r '.queue[0].step' <<<"$out")" "calm")"
printf '{"version":3,"hats":{},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
out=$(cmd_next --json --here s2)
expect "next --json: with no pref the same session is heads-up" "$(is "$(jq -r '.queue[0].step' <<<"$out")" "heads-up")"
printf '{"version":3,"hats":{},"groups":{},"prefs":{"next_urgent_minutes":15}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
out=$(cmd_next --json --here s2)
expect "next --json: deadline order, the current session kept out" "$(is "$(order "$out")" "s1 s3")"
expect "next --json: here filled in from the session id" \
    "$(is "$(jq -r '"\(.here.hat) \(.here.workspace) \(.current.session_id) \(.stale) \(.visit)"' <<<"$out")" "h1 w1 s2 false 180")"
expect "next --json: entries carry where they are" \
    "$(is "$(jq -r '.queue[0] | "\(.hat) \(.group) \(.workspace) \(.tab) \(.status) \(.step)"' <<<"$out")" "h1 G w1 one waiting calm")"

printf '%s %s\n' s1 "$now" > "$q/passed"
out=$(cmd_next --json --here s2)
expect "next: the passed file puts a session at the back" "$(is "$(order "$out")" "s3 s1")"
expect "next --json: a session just left is held" "$(is "$(jq -r '[.queue[] | "\(.session_id)=\(.held)"] | join(" ")' <<<"$out")" "s3=false s1=true")"
printf '%s %s\n' s1 "$((now - 600))" > "$q/passed"
out=$(cmd_next --json --here s2)
expect "next --json: one left 10 minutes ago is no longer held" "$(is "$(jq -r '.queue[] | select(.session_id == "s1") | .held' <<<"$out")" "false")"
rm -f "$q/passed"

echo 0600 > "$q/visit-seconds"
out=$(cmd_next --json --here s2)
expect "next: the measured visit length is used" "$(is "$(jq -r '"\(.visit) \(.queue[0].slack <= 1500 - 600)"' <<<"$out")" "600 true")"
echo 08 > "$q/visit-seconds"
out=$(cmd_next --json --here s2 2>&1)
expect "next: a visit length under 30 seconds is not taken" "$(is "$(jq -r .visit <<<"$out")" "180")"
rm -f "$q/visit-seconds"

out=$(cmd_next --list --here s2)
expect "next --list: one line per session" "$(is "$(grep -c '^  [0-9]\. ' <<<"$out")" "2")"
grep -q '^  1\. CALM  h1 / G / w1 / one  *waiting, ' <<<"$out" && r=y || r=n
expect "next --list: step, where and status" "$r"

# The deadline passes and the session goes cold: the refresh records the loss.
jq -c '.entries |= map(.deadline -= 2000)' "$q/snapshot.json" > "$work/s" \
    && mv "$work/s" "$q/snapshot.json"
out=$(cmd_next --json --here s2)
expect "past its deadline but not yet confirmed: no lost line, not queued" \
    "$(is "$(jq -r '.lost | length' <<<"$out") $(order "$out")" "0 s3")"
state_doc 0 cold > "$work/state.json"
queue_refresh
out=$(cmd_next --json --here s2)
expect "a session lost since the last read has one line" \
    "$(is "$(jq -r '.lost | map("\(.session_id): \(.why)") | join(", ")' <<<"$out")" "s1: cache gone cold: the next prompt writes 100k again")"
expect "and is no longer queued" "$(is "$(order "$out")" "s3")"
expect "counts: every session read, by status and cache state (#388)" \
    "$(is "$(jq -c .counts <<<"$out")" "$(jq -c '[.entries[]] | {working: (map(select(.status == "working")) | length), warm: (map(select(.state == "warm")) | length), cold: (map(select(.state == "cold")) | length)}' "$q/snapshot.json")")"
expect "counts: the cold one is counted, and a warm one" "$(is "$(jq -r '"\(.counts.cold) \(.counts.warm > 0)"' <<<"$out")" "1 true")"

jq -c --argjson f "$((now - 200))" '.fetched = $f' "$q/snapshot.json" > "$work/s" && mv "$work/s" "$q/snapshot.json"
out=$(cmd_next --json --here s2)
expect "a stale snapshot counts nothing" "$(is "$(jq -r .counts <<<"$out")" "null")"
expect "a stale snapshot offers nothing" "$(is "$(jq -r '"\(.stale) \(.queue | length) \(.lost | length)"' <<<"$out")" "true 0 0")"
out=$(cmd_next --list --here s2)
grep -q '^The queue is stale' <<<"$out" && r=y || r=n
expect "next --list says it is stale" "$r"

# Where the user is, from cmux: a tab name two tabs share names no session.
have_cmux() { return 0; }
cmux_json() { printf '%s' "$cmux_tree"; }
cmux_tree='{"windows":[{"id":"win","active":true,"workspaces":[{"id":"ws1","title":"w1","selected":true,
  "panes":[{"id":"pane","focused":true,"surfaces":[{"id":"sf0","title":"one","selected_in_pane":false},
                                                  {"id":"sf1","title":"two","selected_in_pane":true}]}]}]}]}'
expect "here: the focused tab, matched by workspace and tab name" \
    "$(is "$(queue_here "$q/snapshot.json" | jq -r '"\(.session_id) \(.hat) \(.group) \(.workspace)"')" "s2 h1 G w1")"
jq -c '.entries += [.entries[1] | .session_id = "s9"]' "$q/snapshot.json" > "$work/s"
expect "here: a tab name two tabs share names no session" \
    "$(is "$(queue_here "$work/s" | jq -r '"\(.session_id) \(.workspace)"')" "null w1")"
have_cmux() { return 1; }

# --refresh waits for a refresh already running, then reads afresh.
before=$(jq -r .fetched "$q/snapshot.json")
mkdir "$q/.lock"; echo 1 > "$q/.lock/pid"
( sleep 2; rm -rf "$q/.lock" ) &
sleep 1
cmd_next --json --refresh >/dev/null
expect "--refresh waits out a held lock and reads" "$(is "$(( $(jq -r .fetched "$q/snapshot.json") > before ))" "1")"

echo 'not json' > "$q/snapshot.json"
queue_refresh
expect "a corrupt snapshot is replaced, not kept" "$(is "$(jq -r '.entries | length' "$q/snapshot.json")" "3")"

# --no-refresh (#388): an old copy is gone by and starts no read; without it
# the same copy starts one in the background.
queue_refresh() { : > "$work/read"; }
touch -t 202001010000 "$q/snapshot.json"
rm -f "$work/read"; cmd_next --json --no-refresh >/dev/null; sleep 1
expect "--no-refresh starts no read of an old copy" "$([[ ! -e "$work/read" ]] && echo y || echo n)"
cmd_next --json >/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -e "$work/read" ]] && break; sleep 0.3; done
expect "without it an old copy starts one" "$([[ -e "$work/read" ]] && echo y || echo n)"
for a in "" "--json --refresh" "--let-go s2"; do
    # shellcheck disable=SC2086
    ( cmd_next --no-refresh $a ) >/dev/null 2>&1 && r=n || r=y
    expect "--no-refresh is refused with '$a'" "$r"
done

# No snapshot: said so, with the read left to the background (stubbed here).
queue_refresh() { :; }
rm -f "$q/snapshot.json"
out=$(cmd_next --list)
grep -q '^No queue yet' <<<"$out" && r=y || r=n
expect "next --list with no snapshot says so" "$r"

out=$( (cmd_next --bogus) 2>&1 ) && r=n || r=y
expect "next refuses an argument it does not know" "$r"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
