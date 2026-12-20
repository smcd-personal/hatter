#!/usr/bin/env bash
# Let go and keep warm (#389).
#
#   - queue_plan: a session let go leaves the queue for let_go, and a request
#     after the mark brings it back; the current session says whether it is
#     let go
#   - queue_doc: a let-go session raises no lost line
#   - next --let-go: writes the mark; --list shows it
#   - next --keep-warm: refused with a dialog open, while working, cold, and
#     at the size limit, with nothing sent; the two-step confirmation (first
#     run sends nothing, --yes alone and a stale first step are refused); a
#     prompt that is not sent (input box has text) and one whose request is
#     never seen, both logged and with the countdown left as it was; a request
#     seen, which also clears a let-go mark
#   - the input box check, on captures of an empty box, typed text, a
#     multi-line draft and no box
#
# Needs bash and jq. No server, no cmux: the state read and the send are stubs.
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
printf '{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"}},"groups":{}}\n' > "$XDG_CONFIG_HOME/hatter/config.json"
# shellcheck source=/dev/null
source "$lib"
set +e
have_cmux() { return 1; }
mkdir -p "$QUEUE_DIR"

# --- queue_plan ---------------------------------------------------------------
E='def E($s; $lr): {session_id: $s, hat: "h1", group: "g1", workspace: "w-\($s)", tab: "t",
                    status: "waiting", state: "warm", ttl: 3600, loss: "money", ctx: 100000,
                    recache_tokens: 100000, left: 2000, last_request: $lr};'
plan() {  # <entries> <letgo> [here]
    jq -nc --argjson letgo "$2" "$PS_JQ_LIB$QUEUE_JQ$E"'('"$1"') | queue_plan('"${3:-null}"'; []; 180; true)'
}
out=$(plan '[E("a"; 100), E("b"; 100)]' '[{"session_id":"a","at":200}]')
expect "let go: leaves the queue" "$(is "$(jq -r '[.queue[].session_id] | join(" ")' <<<"$out")" "b")"
expect "let go: listed in let_go" "$(is "$(jq -r '[.let_go[].session_id] | join(" ")' <<<"$out")" "a")"
out=$(plan '[E("a"; 300), E("b"; 100)]' '[{"session_id":"a","at":200}]')
expect "a request after the mark brings it back" "$(is "$(jq -r '[.queue[].session_id] | sort | join(" ")' <<<"$out")" "a b")"
expect "  and it is no longer in let_go" "$(is "$(jq -r '.let_go | length' <<<"$out")" 0)"
out=$(plan '[E("a"; 100)]' '[{"session_id":"a","at":200}]' '{session_id: "a", hat: "h1"}')
expect "current session says it is let go" "$(is "$(jq -r '.current.let_go' <<<"$out")" true)"
out=$(plan '[E("a"; 100)]' '[]' '{session_id: "a", hat: "h1"}')
expect "current session not let go says so" "$(is "$(jq -r '.current.let_go' <<<"$out")" false)"

# --- snapshots for the commands -------------------------------------------------
# snap <status> <state> <band> <last_request>: one session, s1, on h1.
snap() {
    local n; n=$(date +%s)
    jq -nc --argjson n "$n" --arg st "$1" --arg c "$2" --arg b "$3" --argjson lr "$4" '
        {fetched: $n, lost: [],
         entries: [{session_id: "s1-abcdef", hat: "h1", group: null, workspace: "w1", tab: "t1",
                    window_id: "@1", status: $st, state: $c, ttl: 3600, loss: "money",
                    ctx: 250000, recache_tokens: 250000, band: $b,
                    deadline: ($n + 1800), last_request: $lr, compacted: null}]}' \
        > "$QUEUE_DIR/snapshot.json"
}
# The state read: the snapshot as it stands, unless the stub send has run and
# the test says its request should be seen.
queue_refresh() {
    if [[ -e "$work/sent" && -e "$work/answer" ]]; then
        jq -c --argjson n "$(date +%s)" '.fetched = $n | .entries[0].last_request = $n' \
            "$QUEUE_DIR/snapshot.json" > "$work/s" && mv "$work/s" "$QUEUE_DIR/snapshot.json"
    else
        jq -c --argjson n "$(date +%s)" '.fetched = $n' "$QUEUE_DIR/snapshot.json" > "$work/s" \
            && mv "$work/s" "$QUEUE_DIR/snapshot.json"
    fi
    return 0
}
SEND_RC=0
keepwarm_send() { echo "$1 $2 $3" >> "$work/sent"; return "$SEND_RC"; }
QUEUE_KEEPWARM_WAIT=2 QUEUE_KEEPWARM_POLL=1
run() { ( cmd_next "$@" ) </dev/null 2>&1; }
reset() { rm -f "$work/sent" "$work/answer" "$QUEUE_DIR/keep-warm-pending" "$QUEUE_DIR/keep-warm.log" "$QUEUE_DIR/let-go"; SEND_RC=0; }

# --- let go -----------------------------------------------------------------------
reset
snap waiting warm heavy 100
out=$(run --let-go s1-a)
expect "--let-go by id prefix: says so" "$(has "$out" "Let go: h1 / w1 / t1")"
expect "--let-go writes the mark" "$(is "$(awk '{print $1}' "$QUEUE_DIR/let-go")" "s1-abcdef")"
out=$(run --list)
expect "--list shows it under let go" "$(has "$out" "Let go, until their next request:")"
out=$(run --let-go nothing-here)
expect "--let-go of an unknown session is refused" "$(has "$out" "no Claude session")"
out=$(run --let-go w1/t1)
expect "--let-go by <workspace>/<tab>" "$(has "$out" "Let go: h1 / w1 / t1")"
snap waiting warm heavy 100
jq -c '.lost = [.entries[0] + {step: "lost", why: "x", lost_at: .fetched}]' "$QUEUE_DIR/snapshot.json" > "$work/s" \
    && mv "$work/s" "$QUEUE_DIR/snapshot.json"
out=$(run --json)
expect "a let-go session raises no lost line" "$(is "$(jq -r '.lost | length' <<<"$out")" 0)"
rm -f "$QUEUE_DIR/let-go"
out=$(run --json)
expect "  without the mark it does" "$(is "$(jq -r '.lost | length' <<<"$out")" 1)"

# --- keep warm: refusals, nothing sent ----------------------------------------------
for c in "approval warm heavy:answering it is the only way" \
         "question warm heavy:answering it is the only way" \
         "working warm heavy:it keeps itself warm" \
         "waiting cold heavy:is already cold" \
         "waiting warm limit:Finish the thought, or compact now"; do
    reset
    read -r st cs band <<<"${c%%:*}"
    snap "$st" "$cs" "$band" 100
    out=$(run --keep-warm s1-abcdef --yes)
    expect "keep warm refused: $st $cs $band" "$(has "$out" "${c#*:}")"
    expect "  nothing sent" "$(is "$([[ -e "$work/sent" ]] && echo sent || echo none)" none)"
done

# --- keep warm: two steps ----------------------------------------------------------
reset
snap waiting warm heavy 100
out=$(run --keep-warm s1-abcdef --yes)
expect "--yes with no first step is refused" "$(has "$out" "not confirmed")"
out=$(run --keep-warm s1-abcdef)
expect "first step shows the cost" "$(has "$out" "Cost: one warm read of 250k")"
expect "  and how to confirm" "$(has "$out" "hatter next --keep-warm s1-abcdef --yes")"
expect "  and sends nothing" "$(is "$([[ -e "$work/sent" ]] && echo sent || echo none)" none)"
printf 's1-abcdef %s\n' "$(( $(date +%s) - 600 ))" > "$QUEUE_DIR/keep-warm-pending"
out=$(run --keep-warm s1-abcdef --yes)
expect "a first step 10 minutes old does not confirm" "$(has "$out" "not confirmed")"

# --- keep warm: not sent ---------------------------------------------------------
reset
snap waiting warm heavy 100
run --keep-warm s1-abcdef >/dev/null
SEND_RC=2
out=$(run --keep-warm s1-abcdef --yes); rc=$?
expect "text in the input box: not sent, says so" "$(has "$out" "has text in its input box")"
expect "  countdown carries on" "$(has "$out" "The countdown carries on")"
expect "  exits non-zero" "$(is "$rc" 1)"
expect "  logged as failed" "$(is "$(awk '{print $2, $3}' "$QUEUE_DIR/keep-warm.log")" "s1-abcdef failed")"

# --- keep warm: sent, request never seen ------------------------------------------------
reset
snap waiting warm heavy 100
run --keep-warm s1-abcdef >/dev/null
out=$(run --keep-warm s1-abcdef --yes); rc=$?
expect "sent with the hat's destination and window" "$(is "$(cut -d' ' -f1,2 "$work/sent")" "u@h1.example.com @1")"
expect "unseen request: says so" "$(has "$out" "no request from h1 / w1 / t1 was seen")"
expect "  exits non-zero" "$(is "$rc" 1)"
expect "  logged sent, then unseen" "$(is "$(awk '{printf "%s ", $3}' "$QUEUE_DIR/keep-warm.log")" "sent unseen ")"

# --- keep warm: request seen, and a let-go mark cleared ------------------------------------
reset
snap waiting warm heavy 100
run --let-go s1-abcdef >/dev/null
run --keep-warm s1-abcdef >/dev/null
touch "$work/answer"
out=$(run --keep-warm s1-abcdef --yes); rc=$?
expect "request seen: kept warm" "$(has "$out" "Kept warm")"
expect "  exits 0" "$(is "$rc" 0)"
expect "  clears the let-go mark" "$(is "$(cat "$QUEUE_DIR/let-go" 2>/dev/null)" "")"
expect "  logged sent, then kept" "$(is "$(awk '{printf "%s ", $3}' "$QUEUE_DIR/keep-warm.log")" "sent kept ")"
expect "  the first step is used up" "$(is "$(cat "$QUEUE_DIR/keep-warm-pending" 2>/dev/null)" "")"
cfgp='{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"}},"groups":{},"prefs":{"next_keep_warm_prompt":"ping"}}'
printf '%s\n' "$cfgp" > "$XDG_CONFIG_HOME/hatter/config.json"
reset; snap waiting warm heavy 100
run --keep-warm s1-abcdef >/dev/null; touch "$work/answer"; run --keep-warm s1-abcdef --yes >/dev/null
expect "prefs.next_keep_warm_prompt sets the text" "$(is "$(cut -d' ' -f3- "$work/sent")" "ping")"

# --- the input box check -----------------------------------------------------------------
box() { LC_ALL=C awk "$KEEPWARM_BOX_AWK" && echo empty || echo no; }
rule='──────────────────────────────'
nb=$'\xc2\xa0'
expect "box: empty" "$(is "$(printf 'reply\n%s\n❯%s\n%s\n  status line\n' "$rule" "$nb" "$rule" | box)" empty)"
expect "box: typed text" "$(is "$(printf '%s\n❯ half a thought\n%s\n' "$rule" "$rule" | box)" no)"
expect "box: a multi-line draft" "$(is "$(printf '%s\n❯%s\n  second line\n%s\n' "$rule" "$nb" "$rule" | box)" no)"
expect "box: none on screen" "$(is "$(printf 'just output\n> not a box\n' | box)" no)"
expect "box: rules with no prompt between" "$(is "$(printf '%s\nsome dialog\n%s\n' "$rule" "$rule" | box)" no)"

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
