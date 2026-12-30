#!/usr/bin/env bash
# A group whose header closed is given a new one (#355). cmux makes the
# group's first member the header when its own closes, and the group then looks
# as if that member's tabs were gone. sync, the watcher, restore and repair
# rebuild such a group, keeping its members, order, look and place; a group
# whose header is not one of hatter's sessions is never touched. The stub cmux
# keeps the sidebar as cmux does: an anchor cannot be moved out of its group,
# a new group lands at the top, and moving a group only trades group slots.
# Needs only bash and jq.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
hatter="$root/bin/hatter"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
is() {
    if [[ "$2" == "$3" ]]; then echo "ok   $1"
    else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi
}
yes_if() { if "$@"; then echo y; else echo n; fi; }

mkdir -p "$work/bin"
# The server runs what $STUB_DIR/server lists, one tab each.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
cmd="${*: -1}"
[[ "$cmd" == "sh -c "* ]] && { eval "set -- $cmd"; cmd="$3"; }
srv="$STUB_DIR/server"
case "$cmd" in
    *"sessions.tmp"*)  cat > /dev/null ;;
    *"@@hatter-ok"*)   cat "$srv"; echo @@hatter-ok ;;
    *"list-sessions -F "*S*)
        while IFS= read -r s; do printf 'S\t%s\t1.1\n' "$s"; done < "$srv"
        while IFS= read -r s; do printf 'W\t%s\t@1\tw\t/srv\t\t\t\n' "$s"; done < "$srv" ;;
    *has-session*)     [ ! -e "$STUB_DIR/ended" ] ;;
    *) exit 0 ;;
esac
STUB

# cmux: one window, W1. side.json: .ws, the workspaces in sidebar order (id,
# title, group or null, and "local" for one cmux does not mirror), and .g, the
# groups by id. Changes are logged. STUB_FAIL=<verb> refuses that one.
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --id-format ]] && shift 2
d="$STUB_DIR"; f="$d/side.json"
arg() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
# One change at a time, as cmux makes them.
edit() {
    until mkdir "$d/edit" 2>/dev/null; do sleep 0.02; done
    jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; local rc=$?
    rmdir "$d/edit"; return $rc
}
change() {
    echo "$*" >> "$d/log"
    [[ "${STUB_FAIL:-}" != "${2:-}" && "${STUB_FAIL:-}" != "${2:-} $(arg --workspace "$@")" ]] || exit 1
}
ROWS='(reduce .ws[] as $w ([]; if $w.g == null then . + [{w: $w}]
           elif (last // {}).g == $w.g then . else . + [{g: $w.g}] end))'
case "$1 ${2:-}" in
    "ping "*|"version "*) echo ok ;;
    "list-windows "*)     echo '[{"id": "W1"}]' ;;
    "identify "*)         echo '{"focused": {"window_id": "W1", "workspace_id": "x"}}' ;;
    "tree --all")
        jq -c '{windows: [{id: "W1", workspaces: [.ws[] | {id, title, panes: [{surfaces: [{id: ("sf-" + .id)}]}]}]}]}' "$f" ;;
    "workspace list")     jq -c '{workspaces: [.ws[] | {id, title}]}' "$f" ;;
    "workspace-group list")
        jq -c '. as $s | {groups: [.ws | map(.g // empty) | reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end)
            | .[] as $id | $s.g[$id] | {id: $id, name, custom_color: .color, icon_symbol: .icon,
                is_pinned: (.pinned // false), is_collapsed: (.collapsed // false), idempotency_key: .key,
                anchor_workspace_id: .anchor, anchor_workspace_is_generated: .gen,
                member_workspace_ids: [$s.ws[] | select(.g == $id) | .id]}]}' "$f" ;;
    "rpc remote.tmux.pane_surfaces")
        jq -c --argjson p "$3" '[.ws[] | select(.title == $p.session and (.local | not)) | {surface_id: ("sf-" + .id)}]
            | {mirrored: (length > 0), panes: .}' "$f" ;;
    "workspace-group create")
        change "$@"
        from=$(arg --from "$@")
        edit --arg n "$(arg --name "$@")" --arg k "$(arg --idempotency-key "$@")" --arg from "$from" --arg id "new$$" '
            if any(.g[]; .key == $k) then .
            elif $from == "" then .g[$id] = {name: $n, key: $k, gen: true, anchor: ("head-" + $id)}
                | .ws = [{id: ("head-" + $id), title: $n, g: $id, local: true}] + .ws
            else ($from | split(",")) as $ids | .g[$id] = {name: $n, key: $k, gen: false, anchor: $ids[0]}
                | .ws = [.ws[] | select(.id as $i | $ids | index([$i])) | .g = $id]
                      + [.ws[] | select(.id as $i | $ids | index([$i]) | not)] end' ;;
    "workspace-group add")
        change "$@"
        g=$(arg --group "$@") w=$(arg --workspace "$@")
        jq -e --arg g "$g" --arg w "$w" '.g[$g] != null and all(.g | to_entries[]; .key == $g or .value.anchor != $w)' "$f" >/dev/null || exit 1
        edit --arg g "$g" --arg w "$w" --arg at "${STUB_ADD_AT:-first}" '
            (.ws[] | select(.id == $w)) as $me
            | if $me.g == $g then . else
                [.ws[] | select(.id != $w)] as $r
                | ([$r | to_entries[] | select(.value.g == $g) | .key] | if $at == "last" then last else first end) as $i
                | .ws = $r[:$i + 1] + [$me + {g: $g}] + $r[$i + 1:] end' ;;
    "workspace-group ungroup")
        change "$@"
        jq -e --arg g "$3" '.g[$g] != null' "$f" >/dev/null || exit 1
        if [[ "$*" == *--remove-generated-anchor* ]]; then
            jq -e --arg g "$3" '.g[$g].gen and ([.ws[] | select(.g == $g)] | length) == 1' "$f" >/dev/null || exit 1
            edit --arg g "$3" 'del(.g[$g]) | .ws |= map(select(.g != $g))'
        else edit --arg g "$3" 'del(.g[$g]) | .ws |= map(if .g == $g then .g = null else . end)'; fi ;;
    "workspace-group move")
        change "$@"
        edit --arg g "$3" --argjson i "$(arg --to-index "$@")" '. as $s | '"$ROWS"' as $rows
            | [$rows[] | select(.g) | .g] | map(select(. != $g)) | (.[:$i] + [$g] + .[$i:]) as $new
            | $s | .ws = (reduce $rows[] as $row ({out: [], k: 0};
                if $row.w then .out += [$row.w]
                else .k as $k | .out += [$s.ws[] | select(.g == $new[$k])] | .k += 1 end) | .out)' ;;
    "workspace-group set-color") change "$@"; edit --arg g "$3" --arg v "$5" '.g[$g].color = $v' ;;
    "workspace-group set-icon")  change "$@"; edit --arg g "$3" --arg v "$5" '.g[$g].icon = $v' ;;
    "workspace-group collapse")  change "$@"; edit --arg g "$3" '.g[$g].collapsed = true' ;;
    "workspace-group pin")
        change "$@"
        edit --arg g "$3" '.g[$g].pinned = true
            | .g as $all | .ws |= ([.[] | select(.g != null and $all[.g].pinned)] + [.[] | select(.g == null or ($all[.g].pinned | not))])' ;;
    "reorder-workspace "*)
        change "$@"
        edit --arg w "$(arg --workspace "$@")" --arg a "$(arg --after "$@")" --arg b "$(arg --before "$@")" '
            (.ws[] | select(.id == $w)) as $me | [.ws[] | select(.id != $w)] as $r | ($r | map(.id)) as $ids
            | (if $a != "" then ($ids | index([$a])) + 1 elif $b != "" then ($ids | index([$b])) else 0 end) as $i
            | .ws = $r[:$i] + [$me] + $r[$i:]' ;;
    "close-workspace "*) change "$@" ;;
    "events "*)
        # A sound window first; then its header closes, as a hand would.
        echo '{"type": "ack"}'; sleep 4
        : > "$d/log"; cp "$d/closed.json" "$f"
        echo '{"type": "event", "name": "workspace.closed", "workspace_id": "head-A", "payload": {"title": "A"}}'
        sleep 1 ;;
    *) ;;
esac
STUB
chmod +x "$work/bin/ssh" "$work/bin/cmux"

# setup <name> <sidebar>: rows like "L A:a1,a2 B:b1", a workspace in no group
# or a group with its header and members. dev-<member> is recorded and running.
setup() {
    d="$work/$1"
    rm -rf "$d"; mkdir -p "$d/home/.config/hatter"
    jq -n --arg rows "$2" '
        [$rows | split(" ")[] | split(":") | {k: .[0], m: (.[1] // "" | split(","))}] as $r
        | {ws: [$r[] | .k as $k | if .m == [] then {id: $k, title: ("Terminal " + $k), g: null, local: true}
                else {id: ("head-" + $k), title: $k, g: $k, local: true}, (.m[] | {id: ., title: ("dev-" + .), g: $k}) end],
           g: ([$r[] | select(.m != []) | {key: .k, value: {name: .k, color: "#112233", gen: true, anchor: ("head-" + .k)}}] | from_entries)}' \
        > "$d/side.json"
    jq '{version: 3, hats: {dev: {ssh: "dev@dev.example.com", remote_dir: "$HOME"}},
         groups: (. as $s | .g | with_entries(.key as $k | .value = {hat: "dev", color: "#112233",
            sessions: ([$s.ws[] | select(.g == $k and (.local | not)) | {key: .title, value: {windows: []}}] | from_entries)}))}' \
        "$d/side.json" > "$d/home/.config/hatter/config.json"
    jq -r '.ws[] | select(.local | not) | .title' "$d/side.json" > "$d/server"
    : > "$d/log"
}
side() { jq "$@" "$d/side.json" > "$d/s" && mv "$d/s" "$d/side.json"; }
# close_header <group>: cmux makes the next member the header.
close_header() {
    side --arg g "$1" '.g[$g].anchor as $a | .ws |= map(select(.id != $a))
        | .g[$g] += {gen: false, anchor: first(.ws[] | select(.g == $g) | .id)}'
}
hatter_in() {
    env HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/state" TMPDIR="$d" \
        PATH="$work/bin:$PATH" STUB_DIR="$d" NO_COLOR=1 /bin/bash "$hatter" "$@" < /dev/null >> "$d/out" 2>&1 || true
}
# The window, in the form setup takes. A group whose header is a member of its
# own is "A!:"; a workspace made or left over shows as a row it should not have.
rows() {
    jq -r '.g as $g | reduce .ws[] as $w ([];
            if $w.g == null then . + [{k: $w.id}]
            elif (last // {}).g == $w.g then .[-1].m += [$w.id]
            else . + [{g: $w.g, k: $g[$w.g].name, m: [$w.id]}] end)
        | map(if .g == null then .k
              else $g[.g] as $x | .k + (if $x.gen and .m[0] == $x.anchor then ":" + (.m[1:] | join(",")) else "!:" + (.m | join(",")) end) end)
        | join(" ")' "$d/side.json"
}
look() { jq -r --arg n "$1" 'first(.g[] | select(.name == $n)) | "\(.color) \(.icon) \(.pinned) \(.collapsed)"' "$d/side.json"; }
logged() { grep -c -- "$1" "$d/log" || true; }

# --- left alone -----------------------------------------------------------------
setup sound 'A:a1 B:b1,b2'
hatter_in sync
is "a group with a header cmux made is untouched" "$(cat "$d/log")" ""

# After a cmux restart a sound header can say it was not generated. It is a
# local shell with the group's name, and here a session has that name too.
setup unknown 'A:a1 B:b1'
side '.g.A.gen = false | (.ws[] | select(.id == "a1") | .title) = "A"'
jq '.groups.A.sessions = {"A": {"windows": []}}' "$d/home/.config/hatter/config.json" > "$d/c"
mv "$d/c" "$d/home/.config/hatter/config.json"
printf 'A\ndev-b1\n' > "$d/server"
hatter_in sync; hatter_in repair A
is "a header that is no session of hatter's is untouched, whatever its name" \
    "$(logged 'workspace-group\|reorder') $(jq -r .g.A.anchor "$d/side.json")" "0 head-A"

# --- rebuilt --------------------------------------------------------------------
setup single 'A:a1 B:b1'
close_header A
is "(the stub: a closed header makes the member the header)" "$(rows)" "A!:a1 B:b1"
hatter_in sync
is "a group of one gets a header of its own, and its one member" "$(rows)" "A:a1 B:b1"
is "...and nothing was closed" "$(logged close-workspace)" 0
: > "$d/log"; hatter_in sync
is "...and the next sync has nothing to change" "$(cat "$d/log")" ""

for at in first last; do
    setup "multi-$at" 'L A:a1 M B:b1,b2,b3 N C:c1 O'
    close_header B
    side '.g.B += {color: "#445566", icon: "star", collapsed: true}'
    STUB_ADD_AT=$at hatter_in sync
    is "members ($at), neighbours and loose workspaces keep their places" "$(rows)" 'L A:a1 M B:b1,b2,b3 N C:c1 O'
    is "...and the group its colour, icon and collapse" "$(look B)" "#445566 star null true"
done

# The window's order counts, not the config's, which was saved as A B C.
setup live-order 'A:a1 B:b1 C:c1'
side '.ws |= (map(select(.g == "C")) + map(select(.g != "C")))'
close_header B
hatter_in restore dev
is "restore: the place is the window's, not the saved one" "$(rows)" "C:c1 A:a1 B:b1"

setup pinned 'P:p1 Q:q1,q2 A:a1'
side '.g.P.pinned = true | .g.Q.pinned = true'
close_header Q
hatter_in sync
is "a pinned group stays pinned, in its place" "$(rows) $(look Q)" "P:p1 Q:q1,q2 A:a1 #112233 null true null"

setup several 'L A:a1 B:b1,b2 C:c1'
close_header A; close_header B; close_header C
hatter_in sync
is "every header closed: every group is rebuilt" "$(rows)" "L A:a1 B:b1,b2 C:c1"

# cmux makes the first of the workspaces it is given the header.
setup from 'A:a1 B:b1'
side 'del(.g.B) | .ws |= map(select(.id != "head-B") | if .id == "b1" then .g = null else . end)'
hatter_in sync
is "a group hatter makes from loose workspaces gets a header in the same sync" "$(rows)" "A:a1 B:b1"

setup missing 'A:a1 B:b1'
close_header B
hatter_in restore --missing dev
is "restore --missing does it with nothing else missing" "$(rows)" "A:a1 B:b1"

setup repair 'A:a1 B:b1'
close_header B
touch "$d/ended"
hatter_in repair dev-b1
is "repair does it before it looks at the session" "$(rows)" "A:a1 B:b1"

setup watch 'A:a1,a2 B:b1'
cp "$d/side.json" "$d/sound.json"
close_header A; mv "$d/side.json" "$d/closed.json"; mv "$d/sound.json" "$d/side.json"
HATTER_WATCH_ONCE=1 hatter_in autosave watch
is "the watcher does it when the header closes" "$(rows) $(logged 'group create')" "A:a1,a2 B:b1 1"

# --- part way, and twice --------------------------------------------------------
setup no-create 'L A:a1,a2 B:b1'
close_header A
STUB_FAIL=create hatter_in sync
is "cmux will not make the group: nothing is taken apart" "$(rows) $(logged ungroup)" "L A!:a1,a2 B:b1 0"
: > "$d/log"; hatter_in sync
is "...the next sync leaves it for a while, as each try moves focus" "$(logged 'group create')" 0
hatter_in restore dev
is "...and a restore tries again at once" "$(rows)" "L A:a1,a2 B:b1"

setup no-ungroup 'A:a1,a2 B:b1'
close_header A
STUB_FAIL=ungroup hatter_in restore dev
rm -rf "$d/state/hatter"; hatter_in sync
is "a try that left its new group behind is finished with that one" "$(rows)" "A:a1,a2 B:b1"

setup no-add 'A:a1,a2,a3 B:b1'
close_header A
STUB_FAIL="add a2" hatter_in sync
is "a workspace cmux would not add stays open" "$(jq '[.ws[] | select(.id == "a2")] | length' "$d/side.json")" 1
hatter_in sync
is "...and the next sync puts it back in its place" "$(rows)" "A:a1,a2,a3 B:b1"

# Killed with the old group dissolved and the new one empty.
setup killed 'A:a1,a2 B:b1'
side '.ws |= map(if .id == "a1" or .id == "a2" then .g = null else . end)'
mkdir -p "$d/state/hatter/reanchor.W1.lock"
hatter_in sync
is "while one hatter rebuilds, another leaves the loose workspaces to it" "$(logged 'group add')" 0
touch -t 202001010000 "$d/state/hatter/reanchor.W1.lock"
hatter_in sync
is "...unless it was killed: then a sync finishes the group" "$(rows)" "A:a1,a2 B:b1"

setup twice 'L A:a1,a2,a3 M B:b1'
close_header A
hatter_in sync & p1=$!
hatter_in sync & p2=$!
wait "$p1" "$p2"
hatter_in sync
is "two at once make one group, whole and in place" "$(rows)" "L A:a1,a2,a3 M B:b1"

[[ "$fails" -eq 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
