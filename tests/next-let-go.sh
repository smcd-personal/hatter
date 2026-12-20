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
                    ctx: 250000, recache_tokens: 250000, band: (if $b == "-" then null else $b end),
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
eval "real_$(declare -f keepwarm_send)"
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

# The size band unknown (a hat not provisioned again): refused, not garbled.
reset; snap waiting warm - 100
out=$(run --keep-warm s1-abcdef --yes)
expect "keep warm refused: band unknown" "$(has "$out" "its size against its limit is not known")"
expect "  nothing sent" "$(is "$([[ -e "$work/sent" ]] && echo sent || echo none)" none)"

# A read that fails leaves the old snapshot: its status is not now's.
reset; snap waiting warm heavy 100
jq -c '.fetched -= 60' "$QUEUE_DIR/snapshot.json" > "$work/s" && mv "$work/s" "$QUEUE_DIR/snapshot.json"
eval "good_$(declare -f queue_refresh)"
queue_refresh() { return 0; }
out=$(run --keep-warm s1-abcdef)
expect "keep warm refused when this run's read failed" "$(has "$out" "could not read the hats just now")"
eval "$(declare -f good_queue_refresh | sed 's/^good_//')"

# --- let go refused where it would mean nothing; targets ---------------------------
reset; snap working warm heavy 100
out=$(run --let-go s1-abcdef)
expect "let go of a working session is refused" "$(has "$out" "is working")"
reset; snap waiting cold heavy 100
out=$(run --let-go s1-abcdef)
expect "let go of a cold session is refused" "$(has "$out" "is not warm")"
reset; snap waiting warm heavy 100
jq -c '.entries += [.entries[0] + {session_id: "s1-azz", workspace: "w2"}]' "$QUEUE_DIR/snapshot.json" > "$work/s" \
    && mv "$work/s" "$QUEUE_DIR/snapshot.json"
out=$(run --let-go s1-a)
expect "a prefix two sessions share is ambiguous" "$(has "$out" "matches more than one session")"
out=$(run --let-go t1)
expect "a tab name two sessions share is ambiguous" "$(has "$out" "matches more than one session")"
out=$(run --let-go s1)
expect "a prefix under 4 characters matches nothing" "$(has "$out" "no Claude session")"
out=$(run --let-go --here s1-azz)
expect "--here names the session" "$(has "$out" "Let go: h1 / w2 / t1")"
out=$(run --list --here s1-azz)
expect "--list: the current session let go says so" "$(has "$out" "This session: let go")"
out=$(run --list --let-go s1-azz)
expect "two modes are refused" "$(has "$out" "does not go with")"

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
printf '%s\n' "${cfgp/ping/ping;}" > "$XDG_CONFIG_HOME/hatter/config.json"
reset; snap waiting warm heavy 100
run --keep-warm s1-abcdef >/dev/null; touch "$work/answer"; run --keep-warm s1-abcdef --yes >/dev/null
expect "a prompt ending in ; (tmux's separator) falls back to the default" \
    "$(is "$(cut -d' ' -f3- "$work/sent")" "$KEEPWARM_PROMPT_DEFAULT")"

# --- the remote send, through a fake ssh and tmux ------------------------------------
# ssh runs the command it is given here; tmux answers from TM_* and logs keys.
mkdir -p "$work/fake"
cat > "$work/fake/ssh" <<'SH'
#!/bin/sh
for a; do last=$a; done
exec sh -c "$last"
SH
cat > "$work/fake/tmux" <<'SH'
#!/bin/sh
[ "$1" = -u ] && shift
case "$1" in
    display) case "$*" in
                 *pane_current_command*) [ -n "$TM_CMD" ] || exit 1; echo "$TM_CMD" ;;
                 *window_panes*) echo "${TM_PANES:-1}" ;;
                 *pane_in_mode*) echo "${TM_MODE:-0}" ;;
             esac ;;
    capture-pane) cat "$TM_CAPTURE" ;;
    send-keys) shift; printf '%s|' "$@" >> "$TM_LOG"; echo >> "$TM_LOG"
               case "$*" in *Enter*) [ -z "$TM_ENTER_FAIL" ] || exit 1 ;; esac ;;
esac
SH
chmod +x "$work/fake/ssh" "$work/fake/tmux"
printf 'reply\n%s\n❯\xc2\xa0\n%s\n' "──────────────────" "──────────────────" > "$work/cap.empty"
printf '%s\n❯ draft\n%s\n' "──────────────────" "──────────────────" > "$work/cap.draft"
printf '✻ Thinking… (esc to interrupt)\n%s\n❯\xc2\xa0\n%s\n' "──────────────────" "──────────────────" > "$work/cap.busy"
send() {  # <capture> [env...]: the exit code of the real send
    rm -f "$work/keys"
    ( export PATH="$work/fake:$PATH" TM_LOG="$work/keys" TM_CAPTURE="$work/cap.$1" TM_CMD=claude; shift
      for v; do export "${v?}"; done
      real_keepwarm_send u@h1.example.com @1 "it's fine; \$HOME \"q\"" ); echo $?
}
expect "send: an empty box is typed into, then Enter" "$(is "$(send empty)" 0)"
expect "  the text arrives as given, literally" "$(is "$(head -n 1 "$work/keys")" "-t|@1|-l|--|it's fine; \$HOME \"q\"|")"
expect "  then Enter" "$(is "$(sed -n 2p "$work/keys")" "-t|@1|Enter|")"
expect "send: a draft in the box: 2, nothing typed" "$(is "$(send draft)$([[ -e "$work/keys" ]] && echo typed)" 2)"
expect "send: a turn running: 2, nothing typed" "$(is "$(send busy)$([[ -e "$work/keys" ]] && echo typed)" 2)"
expect "send: a shell in the pane: 3" "$(is "$(send empty TM_CMD=bash)" 3)"
expect "send: a versioned Claude binary is an agent" "$(is "$(send empty TM_CMD=2.1.336)" 0)"
expect "send: no such window: 4" "$(is "$(send empty TM_CMD=)" 4)"
expect "send: copy mode: 5" "$(is "$(send empty TM_MODE=1)" 5)"
expect "send: Enter fails: 6" "$(is "$(send empty TM_ENTER_FAIL=1)" 6)"
expect "send: two panes: 7, nothing typed" "$(is "$(send empty TM_PANES=2)$([[ -e "$work/keys" ]] && echo typed)" 7)"

# --- the input box check -----------------------------------------------------------------
box() { LC_ALL=C awk "$KEEPWARM_BOX_AWK" && echo empty || echo no; }
rule='──────────────────────────────'
nb=$'\xc2\xa0'
expect "box: empty" "$(is "$(printf 'reply\n%s\n❯%s\n%s\n  status line\n' "$rule" "$nb" "$rule" | box)" empty)"
expect "box: typed text" "$(is "$(printf '%s\n❯ half a thought\n%s\n' "$rule" "$rule" | box)" no)"
expect "box: a multi-line draft" "$(is "$(printf '%s\n❯%s\n  second line\n%s\n' "$rule" "$nb" "$rule" | box)" no)"
expect "box: none on screen" "$(is "$(printf 'just output\n> not a box\n' | box)" no)"
expect "box: rules with no prompt between" "$(is "$(printf '%s\nsome dialog\n%s\n' "$rule" "$rule" | box)" no)"
expect "box: empty, but a turn is running" "$(is "$(printf 'esc to interrupt\n%s\n❯%s\n%s\n' "$rule" "$nb" "$rule" | box)" no)"

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
