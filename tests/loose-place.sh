#!/usr/bin/env bash
# A group cmux remakes lands at the top of the sidebar, above any workspace in
# no group, and cmux's group move only trades group slots: a loose workspace
# keeps its row. So a remade group passed a loose workspace that sat above it,
# and placement, which looked at groups only, saw nothing to move (#349).
# The stub cmux keeps the sidebar as rows the way cmux does, so a group move
# leaves loose rows where they are. Driven through ensure_cmux_group, as the
# watcher's reattach makes a group. Needs only bash and jq.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
hatter="$root/bin/hatter"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0

expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
yes_if() { if "$@"; then echo y; else echo n; fi; }
not() { ! "$@"; }

mkdir -p "$work/bin"
lib="$work/hatter-lib.sh"
sed '/^# -* main$/,$d' "$hatter" > "$lib"

# cmux: one window, W1. $STUB_DIR/side.json is the sidebar: workspaces in
# order, each with its group or null, and the groups' names and pins. A new
# group's anchor goes first, as cmux puts it. Changes are logged.
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --id-format ]] && shift 2
d="$STUB_DIR"; log="$d/log"; f="$d/side.json"
arg() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
edit() { jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
case "$1 ${2:-}" in
    "ping "*|"version "*)  echo ok ;;
    "list-windows --json") echo '[{"id": "W1"}]' ;;
    "workspace list")      jq -c '{workspaces: [.ws[] | {id, title: .id}]}' "$f" ;;
    "workspace-group list")
        jq -c '. as $s | {groups: [.ws | map(.g) | reduce .[] as $x ([]; if $x == null or index($x) then . else . + [$x] end)
            | .[] as $gid | {id: $gid, name: $s.names[$gid], is_pinned: ($s.pinned | index($gid) != null),
                             member_workspace_ids: [$s.ws[] | select(.g == $gid) | .id]}]}' "$f" ;;
    "focus-window "*)      ;;
    "workspace-group create")
        echo "$*" >> "$log"
        n=$(arg --name "$@")
        edit --arg n "$n" '.names["g-" + $n] = $n | .ws = [{id: ("anc-" + $n), g: ("g-" + $n)}] + .ws' ;;
    "workspace-group add")
        echo "$*" >> "$log"
        g=$(arg --group "$@"); w=$(arg --workspace "$@")
        edit --arg g "$g" --arg w "$w" '
            [.ws[] | select(.id != $w)] as $r
            | ([$r | to_entries[] | select(.value.g == $g) | .key] | last) as $at
            | .ws = $r[:$at + 1] + [{id: $w, g: $g}] + $r[$at + 1:]' ;;
    "workspace-group move")
        # Trade group slots: the groups' order changes, loose rows stay put.
        echo "$*" >> "$log"
        edit --arg g "$3" --argjson i "$(arg --to-index "$@")" '
            (reduce .ws[] as $w ([]; if $w.g == null then . + [{w: $w}]
                                     elif (last // {}).g == $w.g then . else . + [{g: $w.g}] end)) as $rows
            | [$rows[] | select(.g) | .g] as $order
            | ($order | map(select(. != $g))) as $rest
            | ($rest[:$i] + [$g] + $rest[$i:]) as $new
            | . as $s
            | .ws = (reduce $rows[] as $row ({out: [], k: 0};
                if $row.w then .out += [$row.w]
                else .k as $k | .out += [$s.ws[] | select(.g == $new[$k])] | .k += 1 end) | .out)' ;;
    "reorder-workspace "*)
        echo "$*" >> "$log"
        w=$(arg --workspace "$@"); a=$(arg --after "$@"); i=$(arg --index "$@")
        edit --arg w "$w" --arg a "$a" --arg i "$i" '
            (.ws[] | select(.id == $w)) as $me
            | [.ws[] | select(.id != $w)] as $r
            | (if $a != "" then ($r | map(.id) | index($a)) + 1 else ($i | tonumber) end) as $at
            | .ws = $r[:$at] + [$me] + $r[$at:]' ;;
    "workspace-group "*)   echo "$*" >> "$log" ;;
    "identify "*)          echo '{}' ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/cmux"

# Three groups of one hat, saved A B C. L and M are workspaces in no group.
CONFIG='{"version": 3,
  "hats": {"dev": {"ssh": "dev@dev.example.com", "remote_dir": "$HOME"}},
  "groups": {"A": {"hat": "dev", "sessions": {"dev-a": {"windows": []}}},
             "B": {"hat": "dev", "sessions": {"dev-b": {"windows": []}}},
             "C": {"hat": "dev", "sessions": {"dev-c": {"windows": []}}}}}'

# setup <name> <sidebar rows>: rows like "L A:a C:c", a loose workspace or
# group:workspace.
setup() {
    d="$work/$1"
    rm -rf "$d"; mkdir -p "$d/home/.config/hatter"
    printf '%s\n' "$CONFIG" > "$d/home/.config/hatter/config.json"
    local r ws='[]'
    for r in $2; do
        if [[ "$r" == *:* ]]; then
            ws=$(jq -c --arg g "g-${r%%:*}" --arg id "${r#*:}" '. + [{id: $id, g: $g}]' <<<"$ws")
        else
            ws=$(jq -c --arg id "$r" '. + [{id: $id, g: null}]' <<<"$ws")
        fi
    done
    jq -n --argjson ws "$ws" '{ws: $ws, pinned: [],
        names: ([$ws[] | select(.g) | {key: .g, value: (.g | ltrimstr("g-"))}] | from_entries)}' > "$d/side.json"
    : > "$d/log"
}
# The sidebar's rows now: loose workspaces by id, groups by name.
rows() {
    jq -r 'reduce .ws[] as $w ([]; if $w.g == null then . + [$w.id]
               elif (last // "") == ($w.g | ltrimstr("g-")) then . else . + [$w.g | ltrimstr("g-")] end)
           | join(" ")' "$d/side.json"
}
ensure() {
    env HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/state" \
        PATH="$work/bin:$PATH" STUB_DIR="$d" NO_COLOR=1 \
        bash -c "source '$lib'; ensure_cmux_group '$1' W1 >/dev/null" < /dev/null >> "$d/out" 2>&1 || true
}

# The reported case: a loose workspace at the top, then A and B. A is lost and
# remade, first among the groups, so the group move has nothing to do.
setup top 'L B:b'
ensure A
expect "a remade first group goes below the loose workspace above it: L A B" \
    "$(yes_if [ "$(rows)" = "L A B" ])"

# The same window with no loose workspace: nothing but the group to place.
setup none 'B:b C:c'
ensure A
expect "with no loose workspace the group still goes first: A B C" \
    "$(yes_if [ "$(rows)" = "A B C" ])"
expect "...and no workspace is reordered" \
    "$(yes_if not grep -q "reorder-workspace" "$d/log")"

# A group remade in the middle: the group move trades slots, which would put A
# above L; L goes back on top.
setup middle 'L A:a C:c'
ensure B
expect "a group remade in the middle keeps the loose workspace on top: L A B C" \
    "$(yes_if [ "$(rows)" = "L A B C" ])"

# Loose workspaces between groups and at the end stay where they were.
setup between 'A:a L C:c M'
ensure B
expect "loose workspaces between and after groups keep their places: A B L C M" \
    "$(yes_if [ "$(rows)" = "A B L C M" ])"

# A loose workspace already where it belongs is not touched.
setup still 'A:a C:c L'
ensure B
expect "a group remade with the loose workspace last: A B C L" \
    "$(yes_if [ "$(rows)" = "A B C L" ])"
expect "...and the loose workspace is not reordered" \
    "$(yes_if not grep -q "reorder-workspace" "$d/log")"

# Two loose workspaces on top, one after the other, both stay above.
setup two 'L M B:b'
ensure A
expect "two loose workspaces on top stay on top, in order: L M A B" \
    "$(yes_if [ "$(rows)" = "L M A B" ])"

# A group the config does not know keeps its row, and the loose one too.
setup foreign 'Z:z L B:b'
ensure A
expect "a group the config does not know and a loose workspace keep their places: Z L A B" \
    "$(yes_if [ "$(rows)" = "Z L A B" ])"

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
