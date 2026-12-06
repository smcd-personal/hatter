#!/usr/bin/env bash
# hatter panel (#213): the events kept for the desktop app's panels, and
# their choices. list reads them (and drops those past 7 days or not well
# formed), reattach brings the workspace back unless its tmux session has
# ended, dismiss leaves it closed. Each choice closes its event and leaves a
# run record. Stub cmux and ssh; needs only bash and jq.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin"
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
# ssh: the running sessions are $STUB_DIR/server.<dest>; a server listed in
# $STUB_DIR/down does not answer.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
dest=""
while [[ $# -gt 1 ]]; do
  case "$1" in -o) shift 2 ;; -*) shift ;; *) dest=$1; shift; break ;; esac
done
grep -qxF -- "$dest" "$STUB_DIR/down" 2>/dev/null && { echo "ssh: connect to host $dest: Connection refused" >&2; exit 255; }
case "$*" in
  *@@hatter-ok*) cat "$STUB_DIR/server.$dest" 2>/dev/null || true; echo @@hatter-ok ;;
  *) echo "stub ssh: unexpected: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/cmux" "$work/bin/ssh"

expect() {
    if [[ "$2" ]]; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "$3" | sed 's/^/    /'; fails=$((fails + 1)); fi
}

A=watch-1767267000-4242-1234-1
B=watch-1767268000-4242-1234-2
# setup <case>: a config with hat dev, dev-api in group Work, two open events.
setup() {
    local d="$work/$1"
    mkdir -p "$d/config/hatter/autosave/panels"
    cat > "$d/config/hatter/config.json" <<'JSON'
{"version":3,
 "hats":{"dev":{"ssh":"dev@one.example.com"}},
 "groups":{"Work":{"hat":"dev","sessions":{"dev-api":{"windows":[]},"dev-web":{"windows":[]}}}}}
JSON
    printf '%s\n' dev-api dev-web > "$d/server.dev@one.example.com"
    local now; now=$(date +%s)
    jq -nc --arg id "$A" --argjson at "$((now - 600))" '{id: $id, kind: "closed", hat: "dev", workspace: "dev-api", at: $at, person: false}' \
        > "$d/config/hatter/autosave/panels/$A.json"
    jq -nc --arg id "$B" --argjson at "$((now - 60))" '{id: $id, kind: "closed", hat: "dev", workspace: "dev-web", at: $at, person: false}' \
        > "$d/config/hatter/autosave/panels/$B.json"
}
# run <case> [VAR=value ...] -- <args>: hatter in the case's directory.
run() {
    local d="$work/$1"; shift
    local envs=()
    while [[ $# -gt 0 && "$1" != -- ]]; do envs+=("$1"); shift; done
    shift
    env HOME="$d" XDG_CONFIG_HOME="$d/config" PATH="$work/bin:$PATH" STUB_DIR="$d" ${envs[@]+"${envs[@]}"} \
        /bin/bash "$here/../bin/hatter" "$@" 2>&1 </dev/null
}
dir_of() { printf '%s' "$work/$1/config/hatter/autosave/panels"; }
records() { cat "$work/$1/config/hatter/autosave/history.jsonl" 2>/dev/null || true; }

setup list
out=$(run list -- panel list --json)
expect "list --json: schema 1, the directory, the events newest first" \
    "$(jq -e --arg a "$A" --arg b "$B" --arg dir "$(dir_of list)" \
        '.schema == 1 and (.generated | type) == "number" and .dir == $dir and ([.panels[].id] == [$b, $a])' <<<"$out" >/dev/null && echo y)" "$out"
out=$(run list -- panel list)
expect "list: one line each, with how to choose" \
    "$(grep -q "^$B .* dev  dev-web closed in cmux while its tmux session still runs$" <<<"$out" \
       && grep -q "hatter panel reattach <id>" <<<"$out" && echo y)" "$out"

setup prune
jq -nc '{id: "watch-1-2-3-4", kind: "closed", hat: "dev", workspace: "old", at: 1000, person: false}' > "$(dir_of prune)/watch-1-2-3-4.json"
echo 'not json' > "$(dir_of prune)/watch-5-6-7-8.json"
echo '{}' > "$(dir_of prune)/not-an-id.json"
out=$(run prune -- panel list --json)
expect "list drops an event past 7 days and one that is not an event; leaves an odd name alone" \
    "$([[ "$(jq '.panels | length' <<<"$out")" == 2 && ! -f "$(dir_of prune)/watch-1-2-3-4.json" \
         && ! -f "$(dir_of prune)/watch-5-6-7-8.json" && -f "$(dir_of prune)/not-an-id.json" ]] && echo y)" \
    "$out
$(ls "$(dir_of prune)")"

mkdir -p "$work/empty/config/hatter"
echo '{"version":3,"hats":{},"groups":{}}' > "$work/empty/config/hatter/config.json"
out=$(run empty -- panel list --json)
expect "no directory yet: an empty list, not an error" \
    "$(jq -e '.panels == []' <<<"$out" >/dev/null && echo y)" "$out"
expect "  and the text says so" "$([[ "$(run empty -- panel list)" == "No open events." ]] && echo y)" ""

setup dismiss
out=$(run dismiss -- panel dismiss "$A")
expect "dismiss closes the event and says the session still runs" \
    "$([[ ! -f "$(dir_of dismiss)/$A.json" && -f "$(dir_of dismiss)/$B.json" ]] && grep -q "hatter new dev-api brings it back" <<<"$out" && echo y)" "$out"
expect "  with a run record" \
    "$(records dismiss | jq -e -s 'any(.[]; .source == "panel" and .kind == "dismiss" and .outcome == "ok" and .workspace == "dev-api")' >/dev/null && echo y)" \
    "$(records dismiss)"

setup bad
rc=0; out=$(run bad -- panel dismiss '../../config') || rc=$?
expect "an id not of hatter's shape is refused, and nothing is removed" \
    "$([[ "$rc" != 0 && -f "$work/bad/config/hatter/config.json" ]] && grep -q "not an event id" <<<"$out" && echo y)" "$out"
rc=0; out=$(run bad -- panel dismiss watch-9-9-9-9) || rc=$?
expect "an unknown event is refused" "$([[ "$rc" != 0 ]] && grep -q "no open event watch-9-9-9-9" <<<"$out" && echo y)" "$out"

setup back
out=$(run back HATTER_WATCH_DRY=1 -- panel reattach "$A")
expect "reattach brings the workspace back into its group, as the watcher would" \
    "$(grep -qx "reattach dev-api into Work" <<<"$out" && [[ ! -f "$(dir_of back)/$A.json" ]] && echo y)" "$out"
expect "  with a run record" \
    "$(records back | jq -e -s 'any(.[]; .source == "panel" and .kind == "reattach" and .outcome == "ok")' >/dev/null && echo y)" "$(records back)"

setup fails
rc=0; out=$(run fails HATTER_WATCH_DRY=1 HATTER_WATCH_REATTACH_RC=1 -- panel reattach "$A") || rc=$?
expect "a reattach that fails says why, and the event stays open" \
    "$([[ "$rc" != 0 && -f "$(dir_of fails)/$A.json" ]] && grep -q "bringing 'dev-api' back failed: (dry run)" <<<"$out" \
       && records fails | jq -e -s 'any(.[]; .kind == "reattach" and .outcome == "failed")' >/dev/null && echo y)" "$out"

setup ended
echo dev-web > "$work/ended/server.dev@one.example.com"
rc=0; out=$(run ended HATTER_WATCH_DRY=1 -- panel reattach "$A") || rc=$?
expect "a session that has ended is not brought back; its event closes" \
    "$([[ "$rc" != 0 && ! -f "$(dir_of ended)/$A.json" ]] && grep -q "has ended" <<<"$out" && ! grep -q "^reattach" <<<"$out" \
       && records ended | jq -e -s 'any(.[]; .kind == "reattach" and .outcome == "ended")' >/dev/null && echo y)" "$out"

setup down
echo dev@one.example.com > "$work/down/down"
rc=0; out=$(run down HATTER_WATCH_DRY=1 -- panel reattach "$A") || rc=$?
expect "a server that does not answer: nothing done, the event stays" \
    "$([[ "$rc" != 0 && -f "$(dir_of down)/$A.json" ]] && grep -q "did not answer" <<<"$out" && ! grep -q "^reattach" <<<"$out" && echo y)" "$out"

# Two choices at once: the second waits for the lock, and by then the first
# has closed the event, so it does nothing.
setup race
mkdir "$work/race/config/hatter/.lock"
( rc=0; run race HATTER_WATCH_DRY=1 -- panel reattach "$A" > "$work/race/out" || rc=$?; echo "$rc" > "$work/race/rc" ) &
sleep 2
rm -f "$(dir_of race)/$A.json"
rmdir "$work/race/config/hatter/.lock"
wait
out=$(cat "$work/race/out")
expect "a choice that waited for the lock finds its event closed, and does nothing" \
    "$(rc=$(cat "$work/race/rc"); [[ -n "$rc" && "$rc" != 0 ]] && grep -q "closed meanwhile" <<<"$out" && ! grep -q "^reattach" <<<"$out" && echo y)" "$out"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
