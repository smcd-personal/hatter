#!/usr/bin/env bash
# Adding a group makes a workspace of its name in it and goes there (#452):
# for a group with nothing in it, not for one in use, and without taking a
# workspace of that name out of another group. cmux titles a group's header
# with the group's name, so a header is never taken for the session of the
# same name: not as the workspace to go to, nor as proof that it is shown.
# Stub cmux and ssh. Needs only bash and jq.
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

mkdir -p "$work/bin"
lib="$work/hatter-lib.sh"
sed '/^# -* main$/,$d' "$hatter" > "$lib"

# The server: $STUB_DIR/server lists its sessions. A new one is added to it.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
cmd="${*: -1}"
[[ "$cmd" == "sh -c "* ]] && { eval "set -- $cmd"; cmd="$3"; }
srv="$STUB_DIR/server"
case "$cmd" in
    *"has-session"*)
        s=$(sed -n "s/.*has-session -t '*=\([^' ]*\)'*.*/\1/p" <<<"$cmd")
        grep -qxF -- "$s" "$srv" ;;
    *"new-session -d"*)
        echo "$cmd" >> "$STUB_DIR/log"
        sed -n "s/.*new-session -d -s '*\([^' ]*\)'*.*/\1/p" <<<"$cmd" >> "$srv" ;;
    *) exit 0 ;;
esac
STUB

# cmux: one window, W1. A new group gets a header workspace titled with its
# name, listed before anything mirrored later, as cmux does it.
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == --id-format ]] && shift 2
d="$STUB_DIR"
echo "$*" >> "$d/calls"
arg() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
edit() { local f="$1"; shift; jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
mirror() {
    edit "$d/tree.json" --arg s "$1" '.windows[0].workspaces |= if any(.[]; .id == "ws-" + $s) then .
        else . + [{id: ("ws-" + $s), title: $s, panes: []}] end'
}
case "$1 ${2:-}" in
    "ping "*|"version "*)   echo ok ;;
    "list-windows "*)       echo '[{"id": "W1"}]' ;;
    "tree --all")           cat "$d/tree.json" ;;
    "workspace list")       jq -c '{workspaces: .windows[0].workspaces}' "$d/tree.json" ;;
    "workspace-group list") cat "$d/groups.json" ;;
    "workspace-group create")
        n=$(arg --name "$@")
        edit "$d/tree.json" --arg n "$n" '.windows[0].workspaces += [{id: ("head-" + $n), title: $n, panes: []}]'
        edit "$d/groups.json" --arg n "$n" '.groups += [{id: ("g-" + $n), name: $n,
            anchor_workspace_id: ("head-" + $n), anchor_workspace_is_generated: true,
            member_workspace_ids: ["head-" + $n]}]' ;;
    "workspace-group add")
        edit "$d/groups.json" --arg g "$(arg --group "$@")" --arg w "$(arg --workspace "$@")" \
            '.groups |= map(.member_workspace_ids -= [$w] | if .id == $g then .member_workspace_ids += [$w] else . end)' ;;
    "identify "*) echo '{"focused": {"window_id": "W1", "workspace_id": "x"}}' ;;
    "ssh-tmux "*) while IFS= read -r s; do mirror "$s"; done < "$d/server" ;;
    "workspace select"|"select-workspace "*) arg --workspace "$@" > "$d/selected" ;;
    "rpc remote.tmux.state") echo '{"attached": false}' ;;
    "rpc "*) echo '{"panes": []}' ;;
    *) ;;
esac
exit 0
STUB
chmod +x "$work/bin/ssh" "$work/bin/cmux"

# setup <name> <groups json> <sessions running>: a "dev" hat whose window shows
# every group with its header, and every session, in the group that has it.
setup() {
    d="$work/$1"
    mkdir -p "$d/home/.config/hatter"
    jq -n --argjson g "$2" '{version: 3, hats: {dev: {ssh: "dev@dev.example.com", remote_dir: "/srv"}}, groups: $g}' \
        > "$d/home/.config/hatter/config.json"
    jq -n --argjson g "$2" '{windows: [{id: "W1", workspaces: [$g | to_entries[] | (.value.name // .key) as $n
        | {id: ("head-" + $n), title: $n, panes: []},
          (.value.sessions | keys[] | {id: ("ws-" + .), title: ., panes: []})]}]}' > "$d/tree.json"
    jq -n --argjson g "$2" '{groups: [$g | to_entries[] | (.value.name // .key) as $n
        | {id: ("g-" + $n), name: $n, anchor_workspace_id: ("head-" + $n), anchor_workspace_is_generated: true,
           member_workspace_ids: (["head-" + $n] + [.value.sessions | keys[] | "ws-" + .])}]}' > "$d/groups.json"
    printf '%s\n' $3 > "$d/server"
    : > "$d/log"; : > "$d/calls"; : > "$d/selected"
}
run_env() {
    env HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/state" TMPDIR="$d" \
        PATH="$work/bin:$PATH" STUB_DIR="$d" NO_COLOR=1 "$@" < /dev/null
}
add() { rc=0; run_env "$hatter" group add "$1" --hat dev > "$d/out" 2>&1 || rc=$?; }
recorded() { jq -r --arg g "$1" '.groups[$g].sessions // {} | keys | join(" ")' "$d/home/.config/hatter/config.json"; }
members() { jq -r --arg g "$1" '.groups[] | select(.name == $g) | .member_workspace_ids | join(" ")' "$d/groups.json"; }

OPS='"Ops": {"hat": "dev", "sessions": {"notes": {}}}'

setup new "{$OPS}" "notes"
add Atlas
is "new group: succeeds" "$rc" 0
is "new group: records a workspace of its name" "$(recorded Atlas)" Atlas
is "new group: one session made, in the hat's directory" "$(grep -c "new-session.*Atlas.*/srv" "$d/log")" 1
is "new group: no second tab" "$(grep -c new-window "$d/log" || true)" 0
is "new group: the session's workspace is in it, under the header" "$(members Atlas)" "head-Atlas ws-Atlas"
is "new group: cmux ends on the session, not the header" "$(cat "$d/selected")" ws-Atlas
[[ "$rc" == 0 ]] || cat "$d/out"

add Atlas
is "again, now in use: succeeds" "$rc" 0
is "again: no other session" "$(grep -c new-session "$d/log")" 1

setup used "{$OPS}" "notes"
add Ops
is "group in use: nothing made" "$(recorded Ops)|$(cat "$d/log")" "notes|"
is "group in use: goes nowhere" "$(cat "$d/selected")" ""

setup taken '{"Ops": {"hat": "dev", "sessions": {"Atlas": {}}}}' "Atlas"
add Atlas
is "name in another group: takes the hat's prefix" "$(recorded Atlas)" dev-Atlas
is "name in another group: that one stays" "$(recorded Ops)" Atlas

setup short '{"Ops": {"hat": "dev", "sessions": {"dev-Atlas": {}}}}' "dev-Atlas"
add Atlas
is "prefixed name in another group: the plain name is made" "$(recorded Atlas)" Atlas
is "prefixed name in another group: that one stays" "$(recorded Ops)" dev-Atlas

setup both '{"Ops": {"hat": "dev", "sessions": {"Atlas": {}, "dev-Atlas": {}}}}' "Atlas dev-Atlas"
add Atlas
is "both names taken: the group is made, empty" "$rc|$(recorded Atlas)|$(members Atlas)" "0||head-Atlas"
is "both names taken: says so" "$(grep -c 'left empty' "$d/out")" 1

setup left '{"Unassigned@dev": {"hat": "dev", "name": "Unassigned", "managed": true, "sessions": {"Atlas": {}}}}' "Atlas"
add Atlas
is "left in Unassigned: taken back, not made again" "$(recorded Atlas)|$(recorded Unassigned@dev)|$(cat "$d/log")" "Atlas||"

# --- titles, with a header of the session's name ------------------------------
lib_run() { run_env bash -c 'lib="$1"; shift; source "$lib"; "$@"' _ "$lib" "$@"; }
TWIN='{"Atlas": {"hat": "dev", "sessions": {"Atlas": {}, "notes": {}}}}'
titles() { lib_run cmux_json tree --all | jq -r '[.windows[].workspaces[].title] | join(",")'; }

setup twin "$TWIN" "Atlas notes"
is "shown: found by title, not the header" "$(lib_run workspace_ref_by_title Atlas W1)" ws-Atlas
is "shown: found in any window" "$(lib_run workspace_ref_by_title Atlas)" ws-Atlas
is "shown: the tree has the title once" "$(titles)" ",Atlas,notes"

jq '.windows[0].workspaces |= map(select(.id != "ws-Atlas"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
is "only the header: not found" "$(lib_run workspace_ref_by_title Atlas W1)" ""
is "only the header: the tree does not show it" "$(titles)" ",notes"

jq '.groups[0].anchor_workspace_is_generated = false' "$d/groups.json" > "$d/t" && mv "$d/t" "$d/groups.json"
is "a promoted header keeps its title" "$(titles)" "Atlas,notes"

setup plain "{$OPS}" "notes"
is "no session named like a group: titles as they are" "$(titles)" "Ops,notes"
is "no session named like a group: groups not asked for" "$(grep -c 'workspace-group list' "$d/calls" || true)" 0

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "PASS group-workspace"
