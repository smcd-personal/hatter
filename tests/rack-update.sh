#!/usr/bin/env bash
# A rack left open while hatter is replaced reopens on the new file at the next
# menu key, without acting on that key (#458). A file that is missing, broken or
# still being written leaves the open rack as it is, and so does no change.
#
# The rack runs for real inside a private tmux server, against a stub config,
# with cmux, cswap and ssh stubbed. HATTER_BIN can point it at another copy.
# Skipped without tmux. Needs bash, jq and tmux.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: no tmux"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: no jq"; exit 0; }

root=$(cd "$(dirname "$0")/.." && pwd)
src="${HATTER_BIN:-$root/bin/hatter}"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
sock="hatter-test-rackup-$$"
sockpath=""
cleanup() {
    tmux -L "$sock" kill-server 2>/dev/null || true
    [[ "$sockpath" == */hatter-test-rackup-$$ ]] && rm -f "$sockpath"
    rm -rf "$work"
}
trap cleanup EXIT
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

mkdir -p "$work/cfg/hatter" "$work/bin" "$work/home" "$work/tmp"
cat > "$work/cfg/hatter/config.json" <<'EOF'
{"version":3,
 "hats":{"alpha":{"ssh":"u@alpha.example.com"},"beta":{"ssh":"u@beta.example.com"}},
 "groups":{"Atlas":{"hat":"beta","sessions":{"one":{}}}}}
EOF
# One window, beta's, which the rack is launched from: it opens on beta's row.
cat > "$work/bin/cmux" <<'EOF'
#!/bin/sh
[ "$1" = --id-format ] && shift 2
case "$1 $2" in
    "list-windows "*) echo '[{"id":"W1"}]' ;;
    "tree "*) echo '{"windows":[{"id":"W1","workspaces":[{"id":"LAUNCH","title":"one"}]}]}' ;;
    "workspace list") echo '{"workspaces":[{"id":"LAUNCH","title":"one"}]}' ;;
    "workspace-group list") echo '{"groups":[{"name":"Atlas"}]}' ;;
    *) exit 1 ;;
esac
EOF
printf '#!/bin/sh\necho "{\\"accounts\\": []}"\n' > "$work/bin/cswap"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/ssh"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/tmux"
ln -s "$(command -v jq)" "$work/bin/jq"
chmod +x "$work/bin/cmux" "$work/bin/cswap" "$work/bin/ssh" "$work/bin/tmux"

# put <version> <mtime>: install a copy as `install` does, a new file in the
# old one's place. The rack reads the time, so each copy gets its own, in the past.
put() {
    sed "s/^HATTER_VERSION=.*/HATTER_VERSION=$1/" "$src" > "$work/new"
    chmod 755 "$work/new"
    [[ -z "${2:-}" ]] || touch -t "$2" "$work/new"
    mv -f "$work/new" "$work/bin/hatter"
}
put 0.0.1 202001010101

loc=$(locale -a 2>/dev/null | grep -i -m1 -E '^(en_US|C)\.utf-?8$' || true)
T() { tmux -L "$sock" "$@"; }
# By its bare name, which bash finds on PATH: the rack still has to know its file.
T -f /dev/null new-session -d -c "$work/home" -x 100 -y 40 -s rack \
    "env -i HOME='$work/home' PATH='$work/bin:/usr/bin:/bin' TERM=xterm-256color LANG='${loc:-C}' \
     TMPDIR='$work/tmp' CMUX_WORKSPACE_ID=LAUNCH XDG_CONFIG_HOME='$work/cfg' HATTER_CSWAP='$work/bin/cswap' \
     bash hatter rack; echo RACK ENDED \$?; sleep 60"
sockpath=$(T display-message -p '#{socket_path}')

screen() { T capture-pane -p -t rack; }
send() { T send-keys -t rack "$@"; }
# see <what> <text>...: every text is on the screen, within 15 seconds.
see() {
    local what="$1" n=0 t s ok
    shift
    while [[ $n -lt 75 ]]; do
        s=$(screen); ok=1
        for t in "$@"; do [[ "$s" == *"$t"* ]] || ok=0; done
        [[ $ok == 1 ]] && return 0
        sleep 0.2; n=$((n + 1))
    done
    fail "$what: never saw: $*"; printf '%s\n' "$s" >&2
}
# gone <what> <text>: the text leaves the screen. An Esc must be read before the
# next key goes, or the two arrive as one escape sequence.
gone() {
    local n=0
    while [[ $n -lt 75 ]]; do
        [[ "$(screen)" != *"$2"* ]] && return 0
        sleep 0.2; n=$((n + 1))
    done
    fail "$1: '$2' stayed"
}
unseen() { [[ "$(screen)" != *"$2"* ]] || fail "$1: saw '$2'"; }
caches() { find "$work/tmp" -maxdepth 1 -name 'hatter-edit.*' | wc -l | tr -d ' '; }

on() { screen | grep -q "▸.*$2" || { fail "$1: not on $2's row"; screen >&2; }; }

see "opens" "hatter rack 0.0.1" "S sync / restore"
on "opens" beta

# Not replaced: keys act as ever.
send Enter; see "no update" "hatter rack 0.0.1" "GROUPS"
unseen "no update" "reopened"

# Replaced by one that does not parse, then by nothing: the old rack carries on.
printf 'if\n' > "$work/broken"; touch -t 202001010202 "$work/broken"
mv -f "$work/broken" "$work/bin/hatter"
send Enter; see "broken file" "hatter rack 0.0.1" "WORKSPACES"
rm -f "$work/bin/hatter"
send Escape; see "no file" "hatter rack 0.0.1" "GROUPS"

# Just written: it may not be whole yet. A time ahead of now, so a slow machine
# still sees it as fresh.
put 0.0.2 "$(( $(date +%Y) + 1 ))01010101"
send Enter; see "fresh file" "hatter rack 0.0.1" "WORKSPACES"

# A question already open is answered, by the old rack.
send a; see "question" "new workspace name"
put 0.0.3 202001010303
send Escape; gone "question cancelled" "new workspace name"
see "question cancelled" "hatter rack 0.0.1" "WORKSPACES"

# The next menu key reopens the rack, from any level, and is not acted on. Nor is
# what was typed after it: the 1 would move to alpha.
send d 1
see "reopened" "hatter rack 0.0.3" "HATS" "hatter is now 0.0.3: the rack reopened"
unseen "reopened" "remove one"
sleep 0.5; on "reopened" beta
[[ "$(caches)" == 1 ]] || fail "reopened: $(caches) cache directories, not 1"

# Only once: the new rack takes keys, and the note goes.
send Down; send Up; send Enter; see "after" "hatter rack 0.0.3" "GROUPS"
send Escape; see "back at the top" "S sync / restore"
unseen "back at the top" "reopened"

# And again for the next update; q quits rather than reopening.
put 0.0.4 202001010404
send S; see "second update" "hatter rack 0.0.4" "reopened"
unseen "second update" "SYNC / RESTORE"
put 0.0.5 202001010505
send q; see "q" "RACK ENDED 0"
unseen "q" "0.0.5"
[[ "$(caches)" == 0 ]] || fail "q: a cache directory was left behind"

[[ $fails -eq 0 ]] || { echo "rack-update: $fails failure(s)" >&2; exit 1; }
echo "rack-update: ok"
