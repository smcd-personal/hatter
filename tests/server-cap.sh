#!/usr/bin/env bash
# One hat that hangs does not hold up a command that asks every hat (#445):
# each server is given a set time, the others' answers still print, and the
# one that ran out is said to be not reached, never to have nothing running.
# One that is slow but inside the time is read as usual.
# Stub ssh, tmux and cmux; needs only bash, jq and perl.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"
unset HATTER_SERVER_TIMEOUT

here=$(cd "$(dirname "$0")" && pwd)
hatter="$here/../bin/hatter"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0

expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
yes_if() { if "$@"; then echo y; else echo n; fi; }
has() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }

mkdir -p "$work/bin" "$work/remote" "$work/home/.config/hatter" "$work/rhome/.local/bin"
sed '/^# -* main$/,$d' "$hatter" > "$work/hatter-lib.sh"
cfg="$work/home/.config/hatter/config.json"

# ssh: up.example.com runs the command for real, against the stub tmux.
# hang.example.com, while $STUB_DIR/hang exists, prints part of an answer and
# then hangs, in a child that outlives it and holds its stdout and stderr, as
# a ProxyCommand does. slow.example.com answers after a second.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
case " $* " in
    *" u@hang.example.com "*)
        if [ -e "$STUB_DIR/hang" ]; then
            printf 'S\thang-a\t9.1\nhang-a\n'
            echo x >> "$STUB_DIR/hung"
            sleep 25
            exit 0
        fi ;;
    *" u@slow.example.com "*) sleep 1 ;;
esac
HOME="$STUB_DIR/rhome" PATH="$STUB_DIR/remote:$PATH" exec sh -c "${@: -1}"
STUB
cat > "$work/remote/tmux" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = -u ]; then shift; fi
case "$1 $*" in
    list-sessions*'S	#S'*) printf 'S\tup-a\t9.1\n' ;;
    list-sessions*) echo up-a ;;
    list-windows*) printf 'W\tup-a\t@1\tmain\t/srv\t\t\t\n' ;;
esac
STUB
# No cmux: nothing here may reach a real one.
printf '#!/bin/sh\nexit 1\n' > "$work/bin/cmux"
printf '#!/bin/sh\n[ "$1" != list ] || printf "@7\\037nap\\037up-a\\0371\\0371999999999\\037\\n"\n' \
    > "$work/rhome/.local/bin/hat-snooze"
printf '#!/bin/sh\nexit 0\n' > "$work/rhome/.local/bin/hat-hibernate"
chmod +x "$work/bin/ssh" "$work/bin/cmux" "$work/remote/tmux" "$work/rhome/.local/bin/"*

cat > "$cfg" <<'EOF'
{"version": 3,
 "hats": {"hang": {"ssh": "u@hang.example.com", "remote_dir": "$HOME"},
          "up":   {"ssh": "u@up.example.com", "remote_dir": "$HOME"}},
 "groups": {"H": {"hat": "hang", "sessions": {"hang-a": {"windows": []}, "hang-b": {"windows": []}}},
            "U": {"hat": "up", "sessions": {"up-a": {"windows": []}, "up-b": {"windows": []}}}}}
EOF
cp "$cfg" "$work/before.json"

CAP=2
in_env() {
    env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
        PATH="$work/bin:$PATH" STUB_DIR="$work" HATTER_SERVER_TIMEOUT="$CAP" "$@" < /dev/null 2>&1
}
# timed <command...>: its output in $out, its exit in $rc, its seconds in $took.
timed() {
    local t0
    t0=$(date +%s); rc=0
    out=$("$@") || rc=$?
    took=$(( $(date +%s) - t0 ))
}
cli() { timed in_env /bin/bash "$hatter" "$@"; }
# run <shell code>: in a shell that has sourced hatter, against the stubs.
run() { timed in_env /bin/bash -c "source '$work/hatter-lib.sh'; $1"; }
# The hang is 25 s. Well under that, and over the cap by what a busy CI
# machine may add.
quick() { [[ "$took" -lt 12 ]]; }

# --- the helper: a cap is a failure to reach, with nothing on stdout -----------
touch "$work/hang"
run 'rc=0; o=$(server_ssh 2 u@hang.example.com "echo hi" 2>/dev/null) || rc=$?; echo "[$o] $rc"'
expect "helper: a capped call is 255, and its partial output is dropped" "$(yes_if [ "$out" = "[] 255" ])"
expect "...within the cap, though a child still holds its output" "$(yes_if quick)"
run 'server_ssh 2 u@hang.example.com "echo hi" 2>&1 >/dev/null || true'
expect "...and all it says is that there was no answer" "$(yes_if [ "$out" = "no answer in 2s" ])"
run 'rc=0; o=$(server_ssh 2 u@up.example.com "echo hi; exit 3") || rc=$?; echo "[$o] $rc"'
expect "helper: a server that answers gives its output and its own exit" "$(yes_if [ "$out" = "[hi] 3" ])"
run 'echo in | server_ssh -i 2 u@up.example.com cat'
expect "helper: -i passes stdin on" "$(yes_if [ "$out" = in ])"
run 'server_ssh 5 u@slow.example.com "echo hi"'
expect "helper: a slow server inside the cap is not cut off" "$(yes_if [ "$out" = hi ])"
run 'ssh_fail_code "no answer in 2s"; ssh_why "no answer in 2s"'
expect "a cap is a timeout in a column, and says how long in a message" \
    "$(yes_if [ "$out" = $'timeout\nno answer in 2s' ])"

# --- HATTER_SERVER_TIMEOUT -----------------------------------------------------
caps() { CAP="$1" run 'echo "$PROBE_CAP $PS_CAP $FIND_CAP"'; }
caps "";   expect "unset, each kind of question has its own time" "$(yes_if [ "$out" = "12 30 120" ])"
caps 45;   expect "set, it is the time for all of them" "$(yes_if [ "$out" = "45 45 45" ])"
caps 0;    expect "0 does not turn the cap off" "$(yes_if [ "$out" = "12 30 120" ])"
caps soon; expect "nor does a word" "$(yes_if [ "$out" = "12 30 120" ])"

# --- list ----------------------------------------------------------------------
cli list
expect "list: done within the cap" "$(yes_if quick)"
expect "list: the hat that hung is not reached, with why" \
    "$(yes_if has "$out" "live state unknown: server not reached: no answer in 2s")"
expect "list: ...and nothing is said about its sessions" "$(yes_if lacks "$(grep hang- <<<"$out")" running)"
expect "list: ...and it says how to leave the hat out" \
    "$(yes_if has "$out" "hatter hat disable hang --keep-running")"
expect "list: the other hat is read as usual" "$(yes_if grep -q 'up-b ([0-9]*) not running' <<<"$out")"
expect "list: ...and not called unreached" "$(yes_if lacks "$out" "disable up")"

# --- the rest that ask every hat -----------------------------------------------
cli snoozed
expect "snoozed: within the cap, says who did not answer, and lists the rest" \
    "$(yes_if eval 'quick && has "$out" "hang: could not ask (no answer in 2s)" && has "$out" "up-a:nap"')"
cli hibernated
expect "hibernated: within the cap, and says who did not answer" \
    "$(yes_if eval 'quick && has "$out" "hang: could not ask (no answer in 2s)" && lacks "$out" "up: could"')"
cli find --no-go needle
expect "find: within the cap, and says who was not searched" \
    "$(yes_if eval 'quick && has "$out" "could not reach hang (u@hang.example.com): no answer in 2s"')"
cli creds status
expect "creds status: within the cap, and says who did not answer" \
    "$(yes_if eval 'quick && has "$out" "unreachable (no answer in 2s)" && lacks "$out" "up          unreachable"')"
run 'tz_set Europe/London'
expect "time zone: within the cap, set where it could be" \
    "$(yes_if eval 'quick && has "$out" "hang: not set (no answer in 2s)" && has "$out" "up: set"')"
cp "$work/before.json" "$cfg"
ssh-keygen -q -t ed25519 -N '' -f "$work/k" >/dev/null
cli key add "$work/k.pub" --all
expect "key add --all: within the cap, and the hat that answers gets the key" \
    "$(yes_if eval 'quick && grep -q "hang  *unreachable (no answer in 2s) - not added" <<<"$out" && grep -q "up  *added" <<<"$out"')"
mkdir -p "$work/rack"
run "colour_setup; EDIT_CACHE='$work/rack'; edit_refresh_all"
expect "rack: within the cap, the hat is down and not one with no tmux" \
    "$(yes_if eval 'quick && [ "$(cat "$work/rack/sessions.hang.down")" = timeout ] && [ ! -e "$work/rack/sessions.up.down" ]')"

# --- nothing that rebuilds or rewrites takes it for "nothing running" ----------
run "hat_missing hang | tr '\\037' '|'"
expect "restore --missing: the hat is unreachable, not missing its sessions" \
    "$(yes_if [ "$out" = "|unreachable (no answer in 2s)" ])"
run "find_hat_window() { :; }; hat_missing up | tr '\\037' '|'"
expect "restore --missing: one that answers has its gap named" "$(yes_if has "$out" "up-b|no tmux session")"
: > "$work/hung"
run 'require_cmux() { :; }; cmux_order_guard() { :; }; cmux_snapshot() { :; }; cmux_snapshot_drop() { :; }
     find_hat_window() { :; }; cmd_restore --missing hang'
expect "restore --missing: skips it, having waited for it once" \
    "$(yes_if eval 'has "$out" "unreachable (no answer in 2s)" && [ "$(wc -l < "$work/hung" | tr -d " ")" = 1 ]')"
run 'remote_tmux_state u@hang.example.com 2>/dev/null || echo "rc $?"'
expect "sync: a server cut off part way through its answer gives none" "$(yes_if [ "$out" = "rc 255" ])"
cli hat disable hang --yes --no-sync
expect "hat disable: refuses, since what runs there is unknown" \
    "$(yes_if eval '[ "$rc" != 0 ] && has "$out" "no answer in 2s"')"
expect "...and the config is as it was" "$(yes_if cmp -s "$work/before.json" "$cfg")"

# --- the same hats, all answering ----------------------------------------------
rm -f "$work/hang"
cli list
expect "list: with every hat answering, none is unknown and nothing is suggested" \
    "$(yes_if eval 'lacks "$out" unknown && lacks "$out" "hat disable" && grep -q "hang-a ([0-9]*) not running" <<<"$out"')"
cli snoozed
expect "snoozed: with every hat answering, none is left out" "$(yes_if lacks "$out" "could not ask")"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "ok: server-cap"
