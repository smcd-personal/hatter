#!/usr/bin/env bash
# Minimized hat windows across a cmux restart (#423), over a stub cmux and a
# stub accessibility layer: no cmux, ssh, tmux or real window is touched.
#
#   - sync's look records each hat's window as minimized or shown, keyed by
#     hat, and the cmux process it saw
#   - after a restart (a new process), a hat saved minimized gets its window
#     minimized again; one saved shown, and one with no record, are left
#   - a window that turns up later is minimized when it does, until the
#     owed minimize runs out
#   - ambiguous does nothing: two accessibility windows with one identifier,
#     none (another Space), or two hats with one window
#   - the window with the keyboard is never minimized: it stays owed, and a
#     later look minimizes it once it has lost the keyboard; the flag is read
#     again just before the minimize
#   - an owed window already minimized is only recorded
#   - no permission, no app, no window list, or a failed minimize changes
#     nothing
#   - "prefs": {"keep_minimized": ...} false, "off", "false", "0" and
#     HATTER_AX_APP=none turn it off; true, "on" and unset leave it on
#   - sync calls it with the windows it found
#   - on macOS, the osascript layer itself runs, on an app that is not there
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
conf="$XDG_CONFIG_HOME/hatter/config.json"
# config [keep_minimized as JSON]
config() {
    jq -n --argjson p "${1:-null}" '{version: 3,
        hats: {a: {ssh: "u@a.example.com"}, b: {ssh: "u@b.example.com"},
               c: {ssh: "u@c.example.com"}, d: {ssh: "u@d.example.com"}},
        groups: {}} + (if $p == null then {} else {prefs: {keep_minimized: $p}} end)' > "$conf"
}
config
# shellcheck source=/dev/null
source "$lib"
set +e

state="$HOME/.local/state/hatter/minimized.json"
calls="$work/calls"

# --- the stubs ------------------------------------------------------------------
# cmux lists $S_WINS: "<id>:<key>" words. The accessibility layer answers for
# app $S_PID with $S_AX: "<id>:<min|shown>" words, an id twice for two windows
# with one identifier. $S_AX_ANSWER, when set, is all it says (untrusted, apps 0).
# A minimize is logged in $calls and makes that window min; $S_MIN_FAILS makes
# it fail. $S_WINS_LATER, when set, is the list from the second list-windows of
# a look on (a click during it); $S_LW_FAIL makes list-windows fail.
S_WINS=""; S_AX=""; S_PID=100; S_AX_ANSWER=""; S_MIN_FAILS=""; S_WINS_LATER=""; S_LW_FAIL=""
cmux() {
    local a=("$@")
    [[ "${a[0]}" != --id-format ]] || a=("${a[@]:2}")
    printf 'cmux %s\n' "${a[*]}" >> "$calls"
    case "${a[0]}" in
        list-windows)
            [[ -z "$S_LW_FAIL" ]] || return 1
            local x out="[" list="$S_WINS"
            [[ -z "$S_WINS_LATER" ]] || [[ $(grep -c '^cmux list-windows' "$calls") -lt 2 ]] || list="$S_WINS_LATER"
            for x in $list; do out+="{\"id\":\"${x%%:*}\",\"key\":${x##*:}},"; done
            printf '%s]\n' "${out%,}" ;;
        identify) echo '{"focused":{"window_id":"WK"}}' ;;
        *) return 1 ;;
    esac
}
have_cmux() { return 0; }
mini_can() { return 0; }
mini_js() {
    printf 'ax %s\n' "$*" >> "$calls"
    [[ "$2" == org.example.cmux ]] || { echo "apps 0"; return 0; }
    [[ -z "$S_AX_ANSWER" ]] || { echo "$S_AX_ANSWER"; return 0; }
    local x n=0
    if [[ "$1" == read ]]; then
        echo "pid $S_PID"
        for x in $S_AX; do echo "win ${x%%:*} ${x##*:}"; done
        return 0
    fi
    for x in $S_AX; do [[ "${x%%:*}" != "$3" ]] || n=$((n + 1)); done
    [[ "$n" == 1 ]] || { echo "ambiguous $n"; return 0; }
    [[ -z "$S_MIN_FAILS" ]] || { echo "failed -25200"; return 0; }
    [[ " $S_AX " != *" $3:min "* ]] || { echo already; return 0; }
    S_AX=" $S_AX "; S_AX=${S_AX/ $3:shown / $3:min }; S_AX=${S_AX# }; S_AX=${S_AX% }
    echo ok
}
export HATTER_AX_APP=org.example.cmux

# track <pairs>: one look, as sync makes it; $out is what it printed.
out=""
track() { : > "$calls"; out=$(mini_track "$1" 2>&1); }
minimized_calls() { grep '^ax min ' "$calls" | awk '{ print $4 }' | paste -sd, -; }
saved() { jq -r --arg h "$1" 'if .hats[$h] then .hats[$h].minimized | tostring else "none" end' "$state" 2>/dev/null || echo "nofile"; }
owed() { jq -r --arg h "$1" '.pending | has($h)' "$state" 2>/dev/null || echo "nofile"; }
pairs=$'a\tW1\nb\tW2\nc\tW3\n'
reset() {
    rm -f "$state"; config; S_PID=100; S_AX_ANSWER=""; S_MIN_FAILS=""; S_WINS_LATER=""; S_LW_FAIL=""
    export HATTER_AX_APP=org.example.cmux
}

# --- record, then restart -----------------------------------------------------------
reset
# a minimized, b shown, c has no window yet; W9 is no hat's and has the keyboard.
S_WINS="W1:false W2:false W9:true"; S_AX="W1:min W2:shown W9:shown"
track "$pairs"
expect "first look: a saved minimized" "$(is "$(saved a)" true)"
expect "first look: b saved shown" "$(is "$(saved b)" false)"
expect "first look: c (no window) has no record" "$(is "$(saved c)" none)"
expect "first look: the window is keyed by hat, with its id" "$(is "$(jq -r '.hats.a.window' "$state")" W1)"
expect "first look: the cmux process is saved" "$(is "$(jq -r '.instance' "$state")" 100)"
expect "first look: nothing minimized" "$(is "$(minimized_calls)" "")"
expect "first look: nothing owed" "$(is "$(jq -c '.pending' "$state")" "{}")"

# The same process again: nothing owed, even with a saved-minimized window shown.
S_AX="W1:shown W2:shown W9:shown"
cp "$state" "$work/before"
jq '.hats.a.minimized = true' "$work/before" > "$state"
track "$pairs"
expect "no restart: a window someone unminimized is not minimized" "$(is "$(minimized_calls)" "")"
expect "no restart: and is saved shown" "$(is "$(saved a)" false)"

# Back to a minimized, then cmux restarts with every window shown.
S_AX="W1:min W2:shown W9:shown"; track "$pairs"
S_PID=200; S_AX="W1:shown W2:shown W9:shown W3:shown"; S_WINS="W1:false W2:false W3:false W9:true"
track $'a\tW1\nb\tW2\nc\tW3\n'
expect "restart: a (saved minimized) is minimized again" "$(is "$(minimized_calls)" W1)"
expect "restart: and says so" "$(is "$(grep -c 'a: window minimized again' <<<"$out")" 1)"
expect "restart: a is saved minimized, owed nothing" "$(is "$(saved a) $(owed a)" "true false")"
expect "restart: b (saved shown) is left shown" "$(is "$(saved b)" false)"
expect "restart: c (no record) is left, and now recorded shown" "$(is "$(saved c)" false)"
expect "restart: the new process is saved" "$(is "$(jq -r '.instance' "$state")" 200)"
track $'a\tW1\nb\tW2\nc\tW3\n'
expect "restart: a later look minimizes nothing again" "$(is "$(minimized_calls)" "")"

# --- a window that turns up later ---------------------------------------------------
reset
S_WINS="W1:false W2:false"; S_AX="W1:min W2:min"; track "$pairs"
S_PID=200; S_WINS="W2:false"; S_AX="W2:shown"
track $'a\t\nb\tW2\n'
expect "later: b minimized at once" "$(is "$(minimized_calls)" W2)"
expect "later: a, with no window yet, is still owed" "$(is "$(owed a) $(saved a)" "true true")"
S_WINS="W1:false W2:false"; S_AX="W1:shown W2:min"
track "$pairs"
expect "later: a minimized once its window is back" "$(is "$(minimized_calls)" W1)"
expect "later: owed nothing more" "$(is "$(owed a)" false)"

# Owed, but its time ran out: a window opened long after is left alone.
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_PID=200; S_WINS="W9:true"; S_AX="W9:shown"; track $'a\t\n'
expect "ran out: owed while its window is not back" "$(is "$(owed a)" true)"
jq '.pending.a = 1' "$state" > "$state.x" && mv "$state.x" "$state"
S_WINS="W1:false"; S_AX="W1:shown"; track $'a\tW1\n'
expect "ran out: a window back after the restart window is not minimized" "$(is "$(minimized_calls)" "")"

# --- ambiguous does nothing -----------------------------------------------------------
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_PID=200; S_AX="W1:shown W1:shown"
track $'a\tW1\n'
expect "ambiguous: two windows with one identifier, nothing minimized" "$(is "$(grep -c '^ax min' "$calls")" 0)"
expect "ambiguous: still owed, record kept" "$(is "$(owed a) $(saved a)" "true true")"
S_AX=""
track $'a\tW1\n'
expect "ambiguous: no accessibility window (another Space), nothing minimized" "$(is "$(grep -c '^ax min' "$calls")" 0)"
expect "ambiguous: record kept" "$(is "$(saved a)" true)"

# Two hats on one window: neither is recorded or minimized.
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\nb\tW1\n'
expect "one window, two hats: no record for either" "$(is "$(saved a) $(saved b)" "none none")"
track $'a\tW1\n'
S_PID=200; S_AX="W1:shown"
track $'a\tW1\nb\tW1\n'
expect "one window, two hats: nothing minimized" "$(is "$(minimized_calls)" "")"

# Unknown state outside a restart keeps the record too.
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_AX="W1:unknown"; track $'a\tW1\n'
expect "unknown: the record is kept" "$(is "$(saved a)" true)"

# --- the window with the keyboard -------------------------------------------------------
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_PID=200; S_WINS="W1:true"; S_AX="W1:shown"
track $'a\tW1\n'
expect "keyboard: not minimized" "$(is "$(minimized_calls)" "")"
expect "keyboard: still owed, record kept" "$(is "$(saved a) $(owed a)" "true true")"
expect "keyboard: says why" "$(is "$(grep -c 'has the keyboard' <<<"$out")" 1)"
S_WINS="W1:false W9:true"
track $'a\tW1\n'
expect "keyboard: a later look, the keyboard elsewhere, minimizes it" "$(is "$(minimized_calls)" W1)"
expect "keyboard: then owed nothing" "$(is "$(saved a) $(owed a)" "true false")"

# The user clicks into the window during the look: the read just before the
# minimize sees it.
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_PID=200; S_AX="W1:shown"; S_WINS="W1:false W9:true"; S_WINS_LATER="W1:true W9:false"
track $'a\tW1\n'
expect "keyboard taken during the look: not minimized" "$(is "$(minimized_calls)" "")"
expect "keyboard taken during the look: asked again" "$(is "$(grep -c '^cmux list-windows' "$calls")" 2)"
expect "keyboard taken during the look: still owed" "$(is "$(owed a)" true)"
S_WINS_LATER=""
: > "$calls"
S_WINS_LATER="W1:false"; S_AX="W1:shown"
track $'a\tW1\n'
expect "keyboard: the read before the minimize says no keyboard, so it runs" "$(is "$(minimized_calls)" W1)"

# --- owed, and already minimized -------------------------------------------------------
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
S_PID=200; S_AX="W1:min"
track $'a\tW1\n'
expect "already minimized: no minimize call" "$(is "$(grep -c '^ax min' "$calls")" 0)"
expect "already minimized: says nothing" "$(is "$out" "")"
expect "already minimized: recorded, owed nothing" "$(is "$(saved a) $(owed a)" "true false")"

# --- failures change nothing ---------------------------------------------------------------
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
cp "$state" "$work/saved"
S_PID=200; S_AX="W1:shown"; S_AX_ANSWER="untrusted"
track $'a\tW1\n'
expect "no permission: no minimize" "$(is "$(grep -c '^ax min' "$calls")" 0)"
expect "no permission: the state is not touched" "$(cmp -s "$state" "$work/saved" && echo y || echo n)"
S_AX_ANSWER="apps 0"; track $'a\tW1\n'
expect "no app: the state is not touched" "$(cmp -s "$state" "$work/saved" && echo y || echo n)"
S_AX_ANSWER=""; S_MIN_FAILS=1
track $'a\tW1\n'
expect "minimize fails: tried" "$(is "$(minimized_calls)" W1)"
expect "minimize fails: still owed, record kept" "$(is "$(owed a) $(saved a)" "true true")"
S_MIN_FAILS=""
track $'a\tW1\n'
expect "minimize fails: the next look tries again" "$(is "$(minimized_calls)" W1)"
# No window list: nothing read or written.
cp "$state" "$work/saved"
S_LW_FAIL=1; track $'a\tW1\n'
expect "list-windows fails: no accessibility read, no minimize" "$(is "$(grep -c '^ax ' "$calls")" 0)"
expect "list-windows fails: the state is not touched" "$(cmp -s "$state" "$work/saved" && echo y || echo n)"
S_LW_FAIL=""; S_WINS=""; track $'a\tW1\n'
expect "no windows: no accessibility read, no minimize" "$(is "$(grep -c '^ax ' "$calls")" 0)"
expect "no windows: the state is not touched" "$(cmp -s "$state" "$work/saved" && echo y || echo n)"
S_WINS="W1:false"
mini_can() { return 1; }
rm -f "$state"; track $'a\tW1\n'
expect "not macOS or no osascript: nothing read, nothing written" \
    "$(is "$(cat "$calls")$(test -e "$state" && echo file)" "")"
mini_can() { return 0; }

# --- off -----------------------------------------------------------------------------------
reset
S_WINS="W1:false"; S_AX="W1:min"; track $'a\tW1\n'
cp "$state" "$work/saved"
S_PID=200; S_AX="W1:shown"
for v in '"off"' false '"false"' '"0"' '"OFF"' 0; do
    config "$v"
    track $'a\tW1\n'
    expect "pref $v: nothing read or minimized" "$(is "$(cat "$calls")" "")"
    expect "pref $v: the state is not touched" "$(cmp -s "$state" "$work/saved" && echo y || echo n)"
done
for v in '"on"' true; do
    config "$v"
    expect "pref $v: on" "$(mini_on && echo y || echo n)"
done
config; HATTER_AX_APP=none
track $'a\tW1\n'
expect "HATTER_AX_APP=none: nothing read or minimized" "$(is "$(cat "$calls")" "")"
HATTER_AX_APP=org.example.cmux
track $'a\tW1\n'
expect "back on: the owed minimize runs" "$(is "$(minimized_calls)" W1)"

# --- the write -----------------------------------------------------------------------------
expect "write: no temp file left beside the state" "$(is "$(ls -A "${state%/*}" | grep -v '^minimized.json$' || true)" "")"
grep -q 'mv -f "$f.$$" "$f"' "$root/bin/hatter" && expect "write: a temp name of its own per process" y \
    || expect "write: a temp name of its own per process" n

# --- sync hands it the windows it found ---------------------------------------------------
body=$(awk '/^sync_once\(\) \{/ { f = 1 } f { print } f && /^}/ { exit }' "$root/bin/hatter")
expect "sync_once calls mini_track with its hats and windows" \
    "$( grep -q 'mini_pairs+="${hats\[$i\]}"$'"'"'\\t'"'"'"${wins\[$i\]}"' <<<"$body" \
        && grep -q 'mini_track "$mini_pairs"' <<<"$body" && echo y || echo n)"

# --- the osascript layer, on an app that is not running ------------------------------------
if [[ "$(uname -s)" == Darwin ]] && command -v osascript >/dev/null 2>&1; then
    r=$(osascript -l JavaScript -e "$MINI_JS" read org.example.not-running 2>&1 </dev/null)
    case "$r" in
        "apps 0"|untrusted) expect "osascript: read on a missing app answers '$r'" y ;;
        *) printf '  got: %q\n' "$r" >&2; expect "osascript: read on a missing app" n ;;
    esac
    r=$(osascript -l JavaScript -e "$MINI_JS" min org.example.not-running W1 2>&1 </dev/null)
    case "$r" in
        "apps 0"|untrusted) expect "osascript: min on a missing app answers '$r'" y ;;
        *) printf '  got: %q\n' "$r" >&2; expect "osascript: min on a missing app" n ;;
    esac
else
    echo "skip osascript layer: not macOS"
fi

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
