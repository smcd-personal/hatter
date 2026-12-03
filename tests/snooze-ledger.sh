#!/usr/bin/env bash
# The snooze ledger (#356): a second copy of every snooze record that needs no
# tmux window id, so a tab whose registry entry lost its .snooze across a tmux
# restart is not left hidden for good. Against a real tmux on a private
# socket, with hat-snooze, hat-registry and hat-restore as provision writes
# them:
#
#   - a snooze writes a keyed record to the ledger; waking removes it
#   - a record from before the ledger is given a key by the timer
#   - an agent's tab that lost its record gets it back from the ledger, by
#     session id, and then wakes on time
#   - a shell's tab gets it back by name, only when one record has that name
#   - a name never claims an agent's record ("shell" is a common name)
#   - a tab with no record anywhere is reported once, not skipped in silence,
#     and not touched while hat-restore is still rebuilding
#   - unsnooze brings back a tab with no record: to the session its agent's
#     transcript names, or to --to; with neither, it refuses and says how
#   - ledger-gc drops a record no tab can claim, and keeps the others
#   - forget drops the ledger records of a disabled hat's sessions
#   - a reboot: hat-restore rebuilds the box with agents recording themselves
#     in between, and every tab keeps its record; one whose entry still loses
#     it is given it back by the next tick
#
# Needs bash, jq and tmux; skipped without them.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
command -v jq   >/dev/null 2>&1 || { echo "skip: no jq here for snooze-ledger"; exit 0; }
command -v tmux >/dev/null 2>&1 || { echo "skip: no tmux here for snooze-ledger"; exit 0; }
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
k="hatter-test-ledger-$$"
k2="hatter-test-ledger2-$$"
cleanup() {
    tmux -L "$k" kill-server 2>/dev/null || true
    tmux -L "$k2" kill-server 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

mkdir -p "$work/bin"
extract() {  # extract <marker> <file>
    sed -n "/<<'$1'\$/,/^$1\$/p" "$root/bin/hatter" | sed '1d;$d' > "$work/bin/$2"
    chmod +x "$work/bin/$2"
    [[ -s "$work/bin/$2" ]] || fail "could not extract $2 from bin/hatter"
}
extract HATSNOOZE hat-snooze
extract HATREGISTRY hat-registry
extract HATRESTORE hat-restore

export XDG_STATE_HOME="$work/state" HAT_REGISTRY="$work/bin/hat-registry"
export CLAUDE_CONFIG_DIR="$work/claude" HAT_NO_LOGIN_ENV=1 HAT_TZ=UTC
P="$XDG_STATE_HOME/hatter/panes"
L="$XDG_STATE_HOME/hatter/snoozed"
mkdir -p "$P" "$CLAUDE_CONFIG_DIR/projects/-tmp"
SN="$work/bin/hat-snooze"
REG="$work/bin/hat-registry"

tmux -L "$k" -f /dev/null new-session -d -s s -n a -x 120 -y 40
tmux -L "$k" new-window -d -t '=s:1' -n b
tmux -L "$k" new-window -d -t '=s:2' -n c
tmux -L "$k" new-window -d -t '=s:3' -n d
tmux -L "$k" new-window -d -t '=s:4' -n shell
tmux -L "$k" new-window -d -t '=s:5' -n shell2
tmux -L "$k" new-window -d -t '=s:6' -n e
tmux -L "$k" new-session -d -s u -n u0 -x 120 -y 40
tmux -L "$k" new-window -d -t '=u:1' -n u1
export TMUX="$(tmux -L "$k" display-message -p '#{socket_path}'),1,0"
unset TMUX_PANE
T() { tmux -L "$k" "$@"; }
wid() { T list-windows -a -F '#{session_name} #{window_name} #{window_id}' | awk -v s="$1" -v n="$2" '$1 == s && $2 == n { print $3 }'; }
pane() { T display-message -p -t "$1" '#{pane_id}'; }
srv=$(T display-message -p -t '=s' '#{pid}.#{start_time}')
slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9_.@-' '_'; }
efile() { printf '%s/%s-%s.json' "$P" "$(slug "$srv")" "$(slug "$1")"; }
entry() { cat "$(efile "$1")" 2>/dev/null || echo '{}'; }
where() { T display-message -p -t "$1" '#{session_name}'; }
lose() {  # lose <window id>: its entry loses .snooze, as a restart can
    jq -c 'del(.snooze)' "$(efile "$1")" > "$work/x" && mv "$work/x" "$(efile "$1")"
}
ledger_n() { find "$L" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }
sid1=11111111-1111-1111-1111-111111111111
sid2=22222222-2222-2222-2222-222222222222

# --- a snooze is in the ledger, keyed; waking takes it out ---------------------
A=$(wid s a)
"$REG" put "$(pane "$A")" claude "$sid1" live /tmp
"$SN" snooze -t "$A" 2h >/dev/null || fail "snooze a"
key=$(entry "$A" | jq -r '.snooze.key // ""')
[[ -n "$key" ]] || fail "the record has no key: $(entry "$A")"
lf="$L/$(slug "$key").json"
[[ -f "$lf" ]] || fail "no ledger record at $lf"
[[ "$(jq -r .session_id "$lf")" == "$sid1" ]] || fail "the ledger record lacks the session id: $(cat "$lf")"
[[ "$(jq -c .snooze "$lf")" == "$(entry "$A" | jq -c .snooze)" ]] || fail "ledger and registry disagree"
ok "a snooze writes a keyed ledger record with the agent's session id"

# Snoozed again: the same record, with the new time.
"$SN" snooze -t "$A" 3h >/dev/null || fail "re-snooze a"
[[ "$(entry "$A" | jq -r .snooze.key)" == "$key" ]] || fail "re-snooze changed the key"
[[ "$(jq -r .snooze.until "$lf")" == "$(entry "$A" | jq -r .snooze.until)" ]] || fail "the ledger kept the old time"
[[ "$(ledger_n)" == 1 ]] || fail "re-snooze left $(ledger_n) ledger records"
ok "snoozing again updates the same ledger record"

"$SN" unsnooze "$A" >/dev/null || fail "unsnooze a"
[[ ! -e "$lf" ]] || fail "waking left the ledger record"
[[ "$(where "$A")" == s ]] || fail "a not back in s"
ok "waking removes the ledger record"

# --- a record from before the ledger gets a key from the timer ------------------
B=$(wid s b)
"$SN" snooze -t "$B" 2h >/dev/null || fail "snooze b"
old=$(entry "$B" | jq -c '.snooze | del(.key)')
rm -f "$L"/*.json
jq -c --argjson z "$old" '.snooze = $z' "$(efile "$B")" > "$work/x" && mv "$work/x" "$(efile "$B")"
"$SN" tick 2>/dev/null
key=$(entry "$B" | jq -r '.snooze.key // ""')
[[ -n "$key" && -f "$L/$(slug "$key").json" ]] || fail "tick did not key an old record: $(entry "$B")"
ok "the timer gives a record from before the ledger a key, and a ledger copy"

# --- an agent's tab that lost its record gets it back by session id -------------
C=$(wid s c)
"$REG" put "$(pane "$C")" claude "$sid2" live /tmp
"$SN" snooze -t "$C" 2h >/dev/null || fail "snooze c"
want=$(entry "$C" | jq -c .snooze)
lose "$C"
[[ "$(entry "$C" | jq -r '.snooze // "none"')" == none ]] || fail "could not strip c's record"
err=$("$SN" tick 2>&1 >/dev/null)
[[ "$(entry "$C" | jq -c .snooze)" == "$want" ]] || fail "tick did not restore c's record: $(entry "$C")"
[[ "$err" == *"'c' ($C) had lost its record; restored it from the ledger: back to s"* ]] || fail "no word of the restore: $err"
[[ "$(where "$C")" == hatter-snooze ]] || fail "c woke early"
ok "a lost agent record comes back from the ledger, and says so"

# ...and then wakes on time, to its place.
HAT_NOW=$(( $(entry "$C" | jq -r .snooze.until) + 1 )) "$SN" tick >/dev/null 2>&1
[[ "$(where "$C")" == s ]] || fail "c did not wake after its record came back"
ok "...and it wakes when due"

# --- a shell: by name, and only one record with that name ----------------------
SH=$(wid s shell)
"$SN" snooze -t "$SH" 2h >/dev/null || fail "snooze shell"
want=$(entry "$SH" | jq -c .snooze)
lose "$SH"
"$SN" tick 2>/dev/null
[[ "$(entry "$SH" | jq -c .snooze)" == "$want" ]] || fail "a shell's record not restored by name: $(entry "$SH")"
ok "a shell's lost record comes back by its name"

# A second, unclaimed record of the same name: which one is unknowable.
lose "$SH"
jq -c '.key = "other-shell" | .snooze.key = "other-shell" | .snooze.from = "u"' \
    "$L/$(slug "$(jq -r .key <<<"$want")").json" > "$L/other-shell.json"
err=$("$SN" tick 2>&1 >/dev/null)
[[ "$(entry "$SH" | jq -r '.snooze // "none"')" == none ]] || fail "an ambiguous name claimed a record: $(entry "$SH")"
[[ "$err" == *"'shell' ($SH) is snoozed with no record of when it wakes or where it came from"* ]] || fail "no report of the lost shell: $err"
[[ "$(T show-options -wqv -t "$SH" @hatter-snooze-lost)" == 1 ]] || fail "the report is not marked on the tab"
err=$("$SN" tick 2>&1 >/dev/null)
[[ "$err" != *"'shell'"* ]] || fail "reported a second time: $err"
ok "two records of one name claim neither; the tab is reported, once"

# --- a name never claims an agent's record --------------------------------------
D=$(wid s d)
T rename-window -t "$D" shell2x
"$REG" put "$(pane "$D")" claude 33333333-3333-3333-3333-333333333333 live /tmp
"$SN" snooze -t "$D" 2h >/dev/null || fail "snooze d"
dkey=$(entry "$D" | jq -r .snooze.key)
lose "$D"
# Its ledger record now names another agent: no session id match.
jq -c '.session_id = "44444444-4444-4444-4444-444444444444"' "$L/$(slug "$dkey").json" > "$work/x" \
    && mv "$work/x" "$L/$(slug "$dkey").json"
"$SN" tick 2>/dev/null
[[ "$(entry "$D" | jq -r '.snooze // "none"')" == none ]] || fail "an agent's tab took another agent's record by name"
ok "a tab never takes an agent's record by name"

# --- not while hat-restore is rebuilding ---------------------------------------
S2=$(wid s shell2)
"$SN" snooze -t "$S2" 2h >/dev/null || fail "snooze shell2"
lose "$S2"
sleep 60 & rp=$!
echo "$rp" > "$XDG_STATE_HOME/hatter/restoring"
err=$("$SN" tick 2>&1 >/dev/null)
[[ "$(entry "$S2" | jq -r '.snooze // "none"')" == none ]] || fail "tick recovered while restoring"
[[ "$err" != *"shell2"* ]] || fail "tick reported while restoring: $err"
kill "$rp" 2>/dev/null || true; wait "$rp" 2>/dev/null || true
rm -f "$XDG_STATE_HOME/hatter/restoring"
"$SN" tick 2>/dev/null
[[ "$(entry "$S2" | jq -r '.snooze.from // "none"')" == s ]] || fail "shell2 not recovered once restore was done"
ok "nothing is recovered or reported while hat-restore rebuilds"

# --- unsnooze a tab with no record -----------------------------------------------
# To where its agent's transcript says it came from.
jq -nc --arg id t1 '{type: "assistant", message: {content: [{type: "tool_use", id: $id,
        input: {command: "~/.local/bin/hat-snooze snooze 4d"}}]}}' > "$CLAUDE_CONFIG_DIR/projects/-tmp/33333333-3333-3333-3333-333333333333.jsonl"
jq -nc --arg id t1 '{type: "user", message: {content: [{type: "tool_result", tool_use_id: $id,
        content: "hat-snooze: '"'"'d'"'"' snoozed from u until Tue 08 Dec 09:00 UTC (UTC)"}]}}' >> "$CLAUDE_CONFIG_DIR/projects/-tmp/33333333-3333-3333-3333-333333333333.jsonl"
# A later snooze of another tab (-t) says nothing about this one.
jq -nc --arg id t2 '{type: "assistant", message: {content: [{type: "tool_use", id: $id,
        input: {command: "hat-snooze snooze -t @99 1h"}}]}}' >> "$CLAUDE_CONFIG_DIR/projects/-tmp/33333333-3333-3333-3333-333333333333.jsonl"
jq -nc --arg id t2 '{type: "user", message: {content: [{type: "tool_result", tool_use_id: $id,
        content: "hat-snooze: '"'"'x'"'"' snoozed from s until Tue 08 Dec 10:00 UTC (UTC)"}]}}' >> "$CLAUDE_CONFIG_DIR/projects/-tmp/33333333-3333-3333-3333-333333333333.jsonl"
out=$("$SN" unsnooze "$D" 2>&1) || fail "unsnooze by transcript failed: $out"
[[ "$out" == *"had lost its record; its agent snoozed it from u"* ]] || fail "no word of the transcript: $out"
[[ "$(where "$D")" == u ]] || fail "d not back in u, its transcript's session"
ok "unsnooze of a recordless agent tab goes where its transcript says, not where a -t snooze went"

# With nothing to go on: refused, and told how; then --to.
SH=$(wid hatter-snooze shell)
out=$("$SN" unsnooze "$SH" 2>&1) && fail "unsnooze guessed: $out"
[[ "$out" == *"has no record of where it came from; say where with: hat-snooze unsnooze $SH --to <session>"* ]] || fail "refusal: $out"
[[ "$(where "$SH")" == hatter-snooze ]] || fail "a refused tab moved"
out=$("$SN" unsnooze "$SH" --to u 2>&1) || fail "unsnooze --to failed: $out"
[[ "$(where "$SH")" == u ]] || fail "--to did not put it in u"
[[ -z "$(T show-options -wqv -t "$SH" @hatter-snooze-lost)" ]] || fail "the lost mark outlived the wake"
out=$("$SN" unsnooze "$S2" --to hatter-snooze 2>&1) && fail "--to the box was taken"
ok "with nothing known, unsnooze refuses and says how; --to puts it there, unmarked"

# Woken by --to while the ledger still has its record: that record goes too,
# or the next tab of that name to lose its record could take it.
E=$(wid s e)
"$SN" snooze -t "$E" 2h >/dev/null || fail "snooze e"
ekey=$(entry "$E" | jq -r .snooze.key)
lose "$E"
"$SN" unsnooze "$E" --to s >/dev/null 2>&1 || fail "unsnooze e --to s"
[[ "$(where "$E")" == s ]] || fail "e not back in s"
[[ ! -e "$L/$(slug "$ekey").json" ]] || fail "--to left e's ledger record behind"
# ...and moved out by hand, the same.
"$SN" snooze -t "$E" 2h >/dev/null || fail "snooze e again"
ekey=$(entry "$E" | jq -r .snooze.key)
lose "$E"
T move-window -d -s "$E" -t '=s:'
# Nothing visits a tab that has neither its record nor a place in the box;
# ledger-gc drops the copy once its first day is over.
jq -c '.snooze.since = 1000' "$L/$(slug "$ekey").json" > "$work/x" && mv "$work/x" "$L/$(slug "$ekey").json"
"$SN" tick 2>/dev/null
[[ ! -e "$L/$(slug "$ekey").json" ]] || fail "a tab moved out by hand left its ledger record behind"
ok "a tab leaving the box without its record does not leave its ledger copy for long"

# --- ledger-gc -------------------------------------------------------------------
# Old and unclaimed: goes. Recent: stays. Claimed by a tab in the box: stays.
mk() {  # mk <key> <sid> <name> <since>
    jq -nc --arg k "$1" --arg s "$2" --arg n "$3" --argjson t "$4" \
        '{key: $k, session_id: $s, kind: "claude", name: $n,
          snooze: {key: $k, until: 9999999999, from: "s", name: $n, since: $t}}' > "$L/$1.json"
}
rm -f "$L"/*.json
"$SN" snooze -t "$S2" 2h >/dev/null 2>&1 || true
mk gone-old 55555555-5555-5555-5555-555555555555 x 1000
mk gone-new 66666666-6666-6666-6666-666666666666 y "$(date +%s)"
mk shell-claimed "" "shell2" 1000
"$REG" ledger-gc
[[ ! -e "$L/gone-old.json" ]] || fail "ledger-gc kept an old record no tab can claim"
[[ -e "$L/gone-new.json" ]] || fail "ledger-gc dropped a record within its first day"
[[ -e "$L/shell-claimed.json" ]] || fail "ledger-gc dropped a record a tab in the box could claim"
[[ -e "$L/$(slug "$(entry "$S2" | jq -r .snooze.key)").json" ]] || fail "ledger-gc dropped a held record"
ok "ledger-gc drops only what no tab can claim"

# --- forget takes a disabled hat's ledger records --------------------------------
mk forget-me 77777777-7777-7777-7777-777777777777 z "$(date +%s)"
jq -c '.snooze.from = "gone-session"' "$L/forget-me.json" > "$work/x" && mv "$work/x" "$L/forget-me.json"
"$REG" forget gone-session >/dev/null
[[ ! -e "$L/forget-me.json" ]] || fail "forget left the ledger record of a forgotten session"
[[ -e "$L/gone-new.json" ]] || fail "forget took another session's ledger record"
ok "forget drops the ledger records of the sessions it forgets"

# --- a reboot --------------------------------------------------------------------
# A new tmux server; the registry and ledger from the old one, every box tab
# an agent that records itself (twice, at different moments) while
# hat-restore rebuilds and after.
rm -rf "$P" "$L"; mkdir -p "$P" "$work/home/.local/bin"
cp "$work/bin/hat-registry" "$work/bin/hat-restore" "$work/home/.local/bin/"
cat > "$work/home/.local/bin/hat-launch" <<EOF
#!/usr/bin/env bash
[ "\$1" = --resume ] || exec sleep 600
sleep "0.\$(( RANDOM % 9 ))"
"$work/home/.local/bin/hat-registry" put "\$TMUX_PANE" claude "\$3" live /tmp "\$\$"
sleep "0.\$(( RANDOM % 9 ))"
"$work/home/.local/bin/hat-registry" put "\$TMUX_PANE" claude "\$3" live /tmp
exec sleep 600
EOF
chmod +x "$work/home/.local/bin/hat-launch"
for i in 0 1; do
    jq -n --argjson i "$i" '{session: "o", window: $i, name: "o\($i)", cwd: "/tmp", kind: "shell",
          session_id: "", state: "live", window_id: "@\($i)", server: "1.1"}' > "$P/1.1-@$i.json"
done
for i in 0 1 2 3 5 6; do
    s=$(printf '%08d-0000-0000-0000-%012d' "$i" "$i")
    jq -n --argjson i "$i" --arg s "$s" '{session: "hatter-snooze", window: $i, name: "t\($i)", cwd: "/tmp",
          kind: "claude", session_id: $s, state: "live", window_id: "@\(10 + $i)", server: "1.1",
          snooze: {key: "k\($i)", until: 9999999999, from: "o", index: 1, after: "", name: "t\($i)",
                   mode: "remind", since: 1000}}' > "$P/1.1-@$((10 + i)).json"
done
mkdir -p "$L"
for f in "$P"/1.1-@1[0-9].json; do
    jq -c '{key: .snooze.key, session_id, kind, name, snooze}' "$f" > "$L/$(jq -r .snooze.key "$f").json"
done
tmux -L "$k2" -f /dev/null new-session -d -s bootstrap -x 80 -y 20
TMUX="$(tmux -L "$k2" display-message -p '#{socket_path}'),1,0" HOME="$work/home" "$work/home/.local/bin/hat-restore" --boot
sleep 3
export TMUX="$(tmux -L "$k2" display-message -p '#{socket_path}'),1,0"
T() { tmux -L "$k2" "$@"; }
srv=$(T display-message -p -t '=hatter-snooze' '#{pid}.#{start_time}')
n=0
for w in $(T list-windows -t '=hatter-snooze' -F '#{window_id}'); do
    n=$((n + 1))
    [[ "$(entry "$w" | jq -r '.snooze.from // "none"')" == o ]] || fail "reboot lost $w's record: $(entry "$w")"
done
[[ "$n" == 6 ]] || fail "the box came back with $n tabs, not 6"
ok "a reboot with agents recording themselves keeps every record"

# The path #356 could not pin down: an entry that loses it anyway.
w=$(T list-windows -t '=hatter-snooze' -F '#{window_id}' | sed -n 3p)
want=$(entry "$w" | jq -c .snooze)
lose "$w"
"$SN" tick 2>/dev/null
[[ "$(entry "$w" | jq -c .snooze)" == "$want" ]] || fail "after a reboot, tick did not restore $w: $(entry "$w")"
ok "...and a record lost after it anyway comes back from the ledger"

echo "snooze-ledger: ok"
