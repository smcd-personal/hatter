#!/usr/bin/env bash
# Two hats on one ssh destination that both record a session must not pass its
# workspace back and forth between their windows (#407). A settle pass makes
# at most one move for it, and the next pass none; settle_siblings itself
# moves no session that two hats record, and says so once. A session only one
# hat records still goes home as before (#244), and a hat with no sibling is
# not touched.
#
# Hats "alpha" and "beta" share b@shared.example.com; "solo" has a server of
# its own. The stub cmux answers from layout.json and changes it on a move.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- a stub cmux, answering from layout.json and changing it on a move -------
# layout.json: {"windows":[{"id", "workspaces":[{id,title}], "groups":[{id,name,members:[ids]}]}]}
mkdir -p "$work/bin" "$work/cfg/hatter"
cat > "$work/bin/cmux" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$work/calls"
lay="$work/layout.json"
[[ -n "\${STUB_DOWN:-}" ]] && exit 1
[[ "\${1:-}" == --id-format ]] && shift 2
win="" ws=""
for ((i = 1; i <= \$#; i++)); do
    j=\$((i + 1))
    [[ "\${!i}" == --window ]] && win="\${!j}"
    [[ "\${!i}" == --workspace ]] && ws="\${!j}"
done
case "\$1 \${2:-}" in
    "ping "*|"identify "*) echo '{}' ;;
    "list-windows "*) jq -c '[.windows[] | {id}]' "\$lay" ;;
    "tree "*) jq -c '{windows: [.windows[] | {id, workspaces}]}' "\$lay" ;;
    "workspace list") jq -c --arg w "\$win" '{workspaces: [.windows[] | select(.id == \$w) | .workspaces[]]}' "\$lay" ;;
    "workspace-group list")
        jq -c --arg w "\$win" '{groups: [.windows[] | select(.id == \$w) | .groups[]?
                                 | {id, name, member_workspace_ids: .members}]}' "\$lay" ;;
    "move-workspace-to-window "*)
        # A moved workspace leaves its group, and arrives loose.
        jq --arg ws "\$ws" --arg w "\$win" '
            (first(.windows[].workspaces[] | select(.id == \$ws))) as \$x
            | .windows |= map(.workspaces |= map(select(.id != \$ws))
                              | .groups = [.groups[]? | .members |= map(select(. != \$ws))])
            | .windows |= map(if .id == \$w then .workspaces += [\$x] else . end)' \
            "\$lay" > "\$lay.new" && mv "\$lay.new" "\$lay" ;;
    "workspace-group add")
        g=""; for ((i = 1; i <= \$#; i++)); do j=\$((i + 1)); [[ "\${!i}" == --group ]] && g="\${!j}"; done
        jq --arg g "\$g" --arg ws "\$ws" '(.windows[].groups[]? | select(.id == \$g) | .members) += [\$ws]' \
            "\$lay" > "\$lay.new" && mv "\$lay.new" "\$lay" ;;
    "workspace-group "*|"reorder-workspace "*) ;;
    *) echo "stub cmux: unexpected: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/cmux"

sed '/^# -* main$/,$d' "$root/bin/hatter" > "$work/hatter-lib.sh"
run() {
    : > "$work/calls"
    PATH="$work/bin:$PATH" XDG_CONFIG_HOME="$work/cfg" bash -c "source '$work/hatter-lib.sh'; $1"
}
conf() { printf '%s\n' "$1" > "$work/cfg/hatter/config.json"; rm -rf "$work/cfg/hatter/autosave"; }
layout() { printf '%s\n' "$1" > "$work/layout.json"; }
moves() { grep -c '^move-workspace-to-window' "$work/calls" || true; }
where() {  # where <title> -> the window that shows it
    jq -r --arg t "$1" '[.windows[] | select(any(.workspaces[]; .title == $t)) | .id] | join(",")' "$work/layout.json"
}
recorded_by() {  # recorded_by <session> -> the group keys that record it
    jq -r --arg s "$1" '[.groups | to_entries[] | select(.value.sessions | has($s)) | .key] | join(",")' \
        "$work/cfg/hatter/config.json"
}

HATS='"hats":{"alpha":{"ssh":"b@shared.example.com"},
              "beta":{"ssh":"b@shared.example.com"},
              "solo":{"ssh":"s@solo.example.com"}}'
GRPS='"Ops":{"hat":"alpha","sessions":{"ops-1":{}}},
        "Lab":{"hat":"beta","sessions":{"lab-1":{}}},
        "Solo":{"hat":"solo","sessions":{"solo-main":{}}}'
UA='"Unassigned@alpha":{"hat":"alpha","name":"Unassigned","managed":true,"sessions":{"shared":{}}}'
UB='"Unassigned@beta":{"hat":"beta","name":"Unassigned","managed":true,"sessions":{"shared":{}}}'
# alpha's window W1, beta's W2, solo's W3. "shared" is in beta's Unassigned.
LAYOUT='{"windows":[
 {"id":"W1","workspaces":[{"id":"a1","title":"ops-1"}],"groups":[{"id":"g-ops","name":"Ops","members":["a1"]}]},
 {"id":"W2","workspaces":[{"id":"b1","title":"lab-1"},{"id":"x1","title":"shared"}],
  "groups":[{"id":"g-lab","name":"Lab","members":["b1"]},{"id":"g-u2","name":"Unassigned","members":["x1"]}]},
 {"id":"W3","workspaces":[{"id":"s1","title":"solo-main"}],"groups":[{"id":"g-solo","name":"Solo","members":["s1"]}]}]}'
live=$'ops-1\nlab-1\nshared'
# One sync's settling: every hat on the server, in turn, as sync_once does.
PASS="settle_ungrouped alpha W1 '$live' '{}' '' '' 2>/dev/null; settle_ungrouped beta W2 '$live' '{}' '' '' 2>/dev/null"

# --- (a) one session under two sibling hats ----------------------------------
# Both Unassigned groups record it. One pass makes at most one move, the next
# none: the bug was a move each way on every pass, without end.
conf "{\"version\":3, $HATS, \"groups\":{$GRPS, $UA, $UB}}"
layout "$LAYOUT"
run "$PASS" >/dev/null
n=$(moves)
[[ "$n" -le 1 ]] || { cat "$work/calls" >&2; fail "two owners: the first pass moved $n times, want at most 1"; }
run "$PASS" >/dev/null
n=$(moves)
[[ "$n" == 0 ]] || { cat "$work/calls" >&2; fail "two owners: the second pass moved $n times, want 0"; }
[[ "$(recorded_by shared)" == "Unassigned@beta" ]] \
    || fail "two owners: recorded by '$(recorded_by shared)', want only Unassigned@beta (whose window shows it)"
[[ "$(where shared)" == W2 ]] || fail "two owners: shared is in '$(where shared)', want W2"

# settle_siblings alone, with both owners still in the config (two real groups,
# which hatter leaves to the user): no move from either side, said once.
conf "{\"version\":3, $HATS, \"groups\":{$GRPS,
       \"Both\":{\"hat\":\"alpha\",\"sessions\":{\"shared\":{}}},
       \"Also\":{\"hat\":\"beta\",\"sessions\":{\"shared\":{}}}}}"
layout "$(jq -c '(.windows[] | select(.id == "W2") | .groups) |= map(select(.name != "Unassigned"))' <<<"$LAYOUT")"
out=$(run "settle_siblings alpha W1 '$live'; echo moved=\$SIBLINGS_MOVED" 2>&1)
grep -q 'moved=0' <<<"$out" || fail "two real owners: alpha's settle moved: $out"
grep -q "'shared' is recorded under more than one hat" <<<"$out" || fail "two real owners: not said: $out"
out=$(run "settle_siblings beta W2 '$live'; echo moved=\$SIBLINGS_MOVED" 2>&1)
grep -q 'moved=0' <<<"$out" || fail "two real owners: beta's settle moved: $out"
grep -q "recorded under more than one hat" <<<"$out" && fail "two real owners: said again on the next pass: $out"
[[ "$(where shared)" == W2 ]] || fail "two real owners: shared is in '$(where shared)', want W2 (left alone)"
# Once one owner lets it go, it is no longer held back, and is said again if
# it ever has two owners again.
conf "{\"version\":3, $HATS, \"groups\":{$GRPS, \"Both\":{\"hat\":\"alpha\",\"sessions\":{\"shared\":{}}}}}"
mkdir -p "$work/cfg/hatter/autosave"
printf 'b@shared.example.com\037shared\n' > "$work/cfg/hatter/autosave/sibling-claims"
n=$(run "settle_siblings alpha W1 '$live' 2>/dev/null; echo \$SIBLINGS_MOVED")
[[ "$n" == 1 && "$(where shared)" == W1 ]] || fail "one owner again: moved $n, shared in '$(where shared)', want 1 and W1"
[[ ! -s "$work/cfg/hatter/autosave/sibling-claims" ]] \
    || fail "one owner again: still noted as twice recorded: $(cat "$work/cfg/hatter/autosave/sibling-claims")"

# --- (b) the session under one hat only: it goes home, as before -------------
conf "{\"version\":3, $HATS, \"groups\":{$GRPS, $UA}}"
layout "$LAYOUT"
run "$PASS" >/dev/null
n=$(moves)
[[ "$n" == 1 ]] || { cat "$work/calls" >&2; fail "one owner: the pass moved $n times, want 1"; }
[[ "$(where shared)" == W1 ]] || fail "one owner: shared is in '$(where shared)', want W1 (alpha's)"
[[ "$(recorded_by shared)" == "Unassigned@alpha" ]] || fail "one owner: recorded by '$(recorded_by shared)'"
# The move is noted, so the watcher does not take the reorders it causes for
# news (tests/watch.sh has the watcher's side).
grep -q ' X1$' "$work/cfg/hatter/autosave/self-moves" 2>/dev/null \
    || fail "one owner: the move was not noted for the watcher: $(cat "$work/cfg/hatter/autosave/self-moves" 2>&1)"
run "$PASS" >/dev/null
n=$(moves)
[[ "$n" == 0 ]] || fail "one owner: the second pass moved $n times, want 0"

# --- (c) a hat with no sibling: no change -----------------------------------
conf "{\"version\":3, $HATS, \"groups\":{$GRPS, $UA, $UB}}"
layout "$LAYOUT"
cp "$work/cfg/hatter/config.json" "$work/before.json"
run "settle_ungrouped solo W3 'solo-main' '{}' '' '' 2>/dev/null; settle_siblings solo W3 'solo-main' 2>/dev/null" >/dev/null
grep -qE 'move-workspace|workspace-group add' "$work/calls" && fail "solo: cmux was changed: $(cat "$work/calls")"
[[ "$(jq -S . "$work/cfg/hatter/config.json")" == "$(jq -S . "$work/before.json")" ]] \
    || fail "solo: its pass changed the config"

echo "PASS sibling-bounce"
