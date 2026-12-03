#!/usr/bin/env bash
# hatter runs with no terminal from the desktop app and from timers. A
# command it starts with `</dev/tty` then never runs: the redirect fails
# first (#215). from_tty uses the terminal when there is one and hatter's own
# stdin when not. Needs bash; the terminal case needs script(1).
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
fails=0
expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}

# --- the class: no command started from bin/hatter reads </dev/tty bare -------
bare=$(grep -nE '"\$0"[^#]*</dev/tty' "$root/bin/hatter" || true)
expect "no \"\$0\" ... </dev/tty in bin/hatter" "$([[ -z "$bare" ]] && echo y || echo n)"
[[ -z "$bare" ]] || printf '     %s\n' "$bare"

# --- from_tty itself ------------------------------------------------------------
sed -n '/^from_tty() {$/,/^}$/p' "$root/bin/hatter" > "$work/fn.sh"
expect "from_tty is in bin/hatter" "$([[ -s "$work/fn.sh" ]] && echo y || echo n)"

# No terminal: setsid where there is one, else this shell as it is (CI and
# the app have none).
cat > "$work/run.sh" <<'SH'
. "$1"
out=$(from_tty cat <<<"piped") || exit 7
[ "$out" = piped ] || exit 8
from_tty test -t 0 && exit 9
exit 0
SH
if command -v setsid >/dev/null 2>&1; then
    rc=0; setsid bash "$work/run.sh" "$work/fn.sh" </dev/null || rc=$?
else
    rc=0; ( bash "$work/run.sh" "$work/fn.sh" ) || rc=$?
    # A run that has a terminal can't test the no-terminal case.
    if { : </dev/tty; } 2>/dev/null; then rc=skip; fi
fi
if [[ "$rc" == skip ]]; then
    echo "skip no terminal: this run has one and no setsid"
else
    expect "no terminal: the command still runs, on hatter's stdin (rc $rc)" "$([[ "$rc" == 0 ]] && echo y || echo n)"
fi

# A terminal: script(1) gives the command one, and from_tty must use it even
# though stdin is a pipe.
cat > "$work/tty.sh" <<'SH'
. "$1"
echo piped | { from_tty test -t 0 && echo TTY-IN || echo NO-TTY; }
SH
if command -v script >/dev/null 2>&1; then
    if script -q /dev/null true </dev/null >/dev/null 2>&1; then
        got=$(script -q /dev/null bash "$work/tty.sh" "$work/fn.sh" </dev/null 2>&1 | tr -d '\r' || true)
    else
        got=$(script -qec "bash $work/tty.sh $work/fn.sh" /dev/null </dev/null 2>&1 | tr -d '\r' || true)
    fi
    expect "a terminal: the command reads it, not the pipe" "$([[ "$got" == *TTY-IN* ]] && echo y || echo n)"
    [[ "$got" == *TTY-IN* ]] || printf '     got: %s\n' "$got"
else
    echo "skip a terminal: no script(1)"
fi

echo
[[ $fails -eq 0 ]] && echo "all passed" || { echo "$fails failed"; exit 1; }
