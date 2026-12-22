#!/usr/bin/env bash
# One group per session per server (#247). A session recorded in two real
# groups, of one hat or of hats sharing an ssh destination, kept both across
# sync, and restore then moved the workspace out of the group it was in. sync
# now drops the entry in the group cmux does not show it in; with cmux showing
# it in neither, both stay and it is said; restore puts it in one group only
# and does not pull a workspace out of a group that records it. Stub cmux and
# ssh; needs only bash and jq.
#
# Hats "alpha" and "beta" share b@shared.example.com; "solo" has its own.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

here=$(cd "$(dirname "$0")" && pwd)
hatter="$here/../bin/hatter"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0

expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
yes_if() { if "$@"; then echo y; else echo n; fi; }

mkdir -p "$work/bin"
sed '/^# -* main$/,$d' "$hatter" > "$work/hatter-lib.sh"

# --- stubs -------------------------------------------------------------------
# Each server is $STUB_DIR/server.<user>, one running session per line; each
# session has one window, "w-<session>". With STUB_RACE=<session>, reading a
# session's windows first records <session> in beta's Lab, as another hatter
# might in that moment.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
cmd="${*: -1}"
dest=""
for a in "$@"; do case "$a" in *@*.example.com) dest="$a" ;; esac; done
[[ "$cmd" == "sh -c "* ]] && { eval "set -- $cmd"; cmd="$3"; }
pre='command -v tmux >/dev/null 2>&1 && tmux() { command tmux -u "$@"; }; '
cmd="${cmd#"$pre"}"
srv="$STUB_DIR/server.${dest%%@*}"
touch "$srv"
case "$cmd" in
    true)                   ;;
    *has-session*)
        s=$(sed -n "s/.*has-session -t '=\([^']*\)'.*/\1/p" <<<"$cmd")
        grep -qxF "$s" "$srv" || exit 1 ;;
    *"sessions.tmp"*)       cat > "$STUB_DIR/told.${dest%%@*}" ;;
    *"@@hatter-ok"*)        cat "$srv"; echo @@hatter-ok ;;
    *"list-sessions -F 'S"*)
        while IFS= read -r s; do [[ -n "$s" ]] && printf 'S\t%s\n' "$s"; done < "$srv"
        while IFS= read -r s; do [[ -n "$s" ]] && printf 'W\t%s\t@1\tw-%s\t/srv\t\n' "$s" "$s"; done < "$srv" ;;
    *"list-windows -t"*)
        s=$(sed -n "s/.*list-windows -t '=\([^']*\)'.*/\1/p" <<<"$cmd")
        if [[ -n "${STUB_RACE:-}" ]]; then
            c="$STUB_DIR/home/.config/hatter/config.json"
            jq --arg s "$STUB_RACE" '.groups.Lab.sessions[$s] = {windows: []}' "$c" > "$c.new" && mv "$c.new" "$c"
        fi
        grep -qxF "$s" "$srv" && printf '@1\tw-%s\t/srv\t\n' "$s" ;;
    *) echo "stub ssh: unexpected: $cmd" >&2; exit 1 ;;
esac
exit 0
STUB

# cmux: $STUB_DIR/tree.json holds the windows and workspaces, and
# $STUB_DIR/groups.<window>.json each window's groups. Changes are made to
# those files and logged to $STUB_DIR/log. STUB_DOWN: cmux cannot be reached.
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
[[ -z "${STUB_DOWN:-}" ]] || exit 1
[[ "${1:-}" == --id-format ]] && shift 2
d="$STUB_DIR"; log="$d/log"
arg() { local want="$1"; shift; while [[ $# -gt 0 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
win_of_ws() { jq -r --arg w "$1" '.windows[] | select(any(.workspaces[]; .id == $w)) | .id' "$d/tree.json"; }
win_of_group() { local f; for f in "$d"/groups.*.json; do
    jq -e --arg g "$1" 'any(.groups[]; .id == $g)' "$f" >/dev/null && { f="${f##*/groups.}"; echo "${f%.json}"; return; }
done; }
edit() { local f="$d/groups.$1.json"; shift; jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
case "$1 ${2:-}" in
    "list-windows --json") jq -c '[.windows[] | {id}]' "$d/tree.json" ;;
    "tree --all")          cat "$d/tree.json" ;;
    "identify "*)          echo '{}' ;;
    "workspace list")      jq -c --arg w "$(arg --window "$@")" '{workspaces: [.windows[] | select(.id == $w) | .workspaces[]]}' "$d/tree.json" ;;
    "workspace-group list") cat "$d/groups.$(arg --window "$@").json" ;;
    "workspace-group create")
        echo "$*" >> "$log"
        name=$(arg --name "$@"); from=$(arg --from "$@"); w=$(win_of_ws "${from%%,*}"); [[ -n "$w" ]] || w=$(arg --window "$@")
        edit "$w" --arg n "$name" --arg f "$from" --arg id "g-new-$name-$w" '
            ($f | split(",")) as $ids
            | .groups |= map(.member_workspace_ids -= $ids)
            | .groups += [{id: $id, name: $n, member_workspace_ids: $ids}]' ;;
    "workspace-group add")
        echo "$*" >> "$log"
        g=$(arg --group "$@"); ws=$(arg --workspace "$@")
        edit "$(win_of_group "$g")" --arg g "$g" --arg ws "$ws" '
            .groups |= map(.member_workspace_ids -= [$ws]
                           | if .id == $g then .member_workspace_ids += [$ws] else . end)' ;;
    "workspace-group ungroup")
        echo "$*" >> "$log"
        edit "$(win_of_group "$3")" --arg g "$3" '.groups |= map(select(.id != $g))' ;;
    "workspace-group "*)   echo "$*" >> "$log" ;;
    "move-workspace-to-window "*)
        echo "$*" >> "$log"
        ws=$(arg --workspace "$@"); to=$(arg --window "$@"); from=$(win_of_ws "$ws")
        jq --arg ws "$ws" --arg to "$to" '(first(.windows[].workspaces[] | select(.id == $ws))) as $x
            | .windows |= map(.workspaces |= map(select(.id != $ws))
                              | if .id == $to then .workspaces += [$x] else . end)' \
            "$d/tree.json" > "$d/tree.new" && mv "$d/tree.new" "$d/tree.json"
        edit "$from" --arg ws "$ws" '.groups |= map(.member_workspace_ids -= [$ws])' ;;
    "reorder-workspace "*) echo "$*" >> "$log" ;;
    "ssh-tmux "*)          ;;
    "rpc "*)               echo '{"panes":[]}' ;;
    *) echo "stub cmux: unexpected: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/ssh" "$work/bin/cmux"


setup() {
    d="$work/$1"
    rm -rf "$d"; mkdir -p "$d/home/.config/hatter"
    printf '%s\n' "$2" > "$d/home/.config/hatter/config.json"
    # "shared" is shown in beta's window, in group Lab; alpha's window shows
    # only its own session.
    cat > "$d/tree.json" <<'JSON'
{"windows": [
  {"id": "W1", "workspaces": [{"id": "a1", "title": "ops-1", "panes": []}]},
  {"id": "W2", "workspaces": [{"id": "b1", "title": "lab-1", "panes": []}, {"id": "x1", "title": "shared", "panes": []}]},
  {"id": "W3", "workspaces": [{"id": "s1", "title": "solo-main", "panes": []}]}]}
JSON
    echo '{"groups": [{"id": "g-ops", "name": "Ops", "member_workspace_ids": ["a1"]}]}' > "$d/groups.W1.json"
    echo '{"groups": [{"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1", "x1"]}]}' > "$d/groups.W2.json"
    echo '{"groups": [{"id": "g-solo", "name": "Solo", "member_workspace_ids": ["s1"]}]}' > "$d/groups.W3.json"
    printf 'ops-1\nlab-1\nshared\n' > "$d/server.b"
    printf 'solo-main\n' > "$d/server.s"
    : > "$d/log"
}
cfg_of() { jq -r "$1" < "$d/home/.config/hatter/config.json"; }
owners() { cfg_of '[.groups | to_entries[] | select(.value.sessions | has("'"$1"'")) | .key] | join(",")'; }
env_in() {
    env HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/state" PATH="$work/bin:$PATH" \
        STUB_DIR="$d" NO_COLOR=1 "$@"
}
hatter_in() { env_in /bin/bash "$hatter" "$@" < /dev/null > "$d/out" 2>&1; }
unchanged() { [[ "$(jq -S . < "$d/home/.config/hatter/config.json")" == "$(jq -S . <<<"$1")" ]]; }

HATS='"hats": {"alpha": {"ssh": "b@shared.example.com"}, "beta": {"ssh": "b@shared.example.com"},
               "solo": {"ssh": "s@solo.example.com"}}'
BASE='"Ops": {"hat": "alpha", "sessions": {"ops-1": {"windows": []}}},
      "Solo": {"hat": "solo", "sessions": {"solo-main": {"windows": []}}}'
LAB='"Lab": {"hat": "beta", "sessions": {"lab-1": {"windows": []}, "shared": {"windows": []}}}'
OLD='"Old": {"hat": "alpha", "sessions": {"shared": {"windows": []}}}'

# --- sync: two hats, one server --------------------------------------------------
# alpha's Old still records "shared"; cmux shows it in beta's Lab.
CROSS="{\"version\": 3, $HATS, \"groups\": {$BASE, $LAB, $OLD}}"
setup cross "$CROSS"
hatter_in sync || true
expect "across hats: the group cmux shows it in keeps it" "$(yes_if [ "$(owners shared)" = "Lab" ])"
expect "...and the drop is said, naming where it is shown" \
    "$(yes_if grep -q 'Old / shared  dropped (cmux shows it in Lab)' "$d/out")"
expect "...other sessions are untouched" "$(yes_if [ "$(owners ops-1)" = "Ops" ])"
hatter_in sync || true
expect "...and a second sync changes nothing more" "$(yes_if [ "$(owners shared)" = "Lab" ])"
hatter_in restore alpha beta || true
expect "...restore then moves no workspace" "$(yes_if eval '! grep -q "^move-workspace-to-window" "$d/log"')"

# The same, the other way: the stale entry is in the hat listed last.
REV="{\"version\": 3, $HATS, \"groups\": {$BASE, $OLD, $LAB}}"
setup cross-rev "$REV"
hatter_in sync || true
expect "order in the config does not decide: cmux does" "$(yes_if [ "$(owners shared)" = "Lab" ])"

# --- sync: one hat, two groups -----------------------------------------------------
SAME=$(jq '.groups.Also = {"hat": "beta", "sessions": {"shared": {"windows": []}}}' <<<"{\"version\": 3, $HATS, \"groups\": {$BASE, $LAB}}")
setup same-hat "$SAME"
hatter_in sync || true
expect "within one hat: the group cmux shows it in keeps it" "$(yes_if [ "$(owners shared)" = "Lab" ])"

# --- sync: a session on another server is a different session -------------------
OTHER=$(jq '.groups.Solo.sessions.shared = {"windows": []}' <<<"$CROSS")
setup other-server "$OTHER"
printf 'solo-main\nshared\n' > "$d/server.s"
hatter_in sync || true
expect "the same name on another server is not touched" \
    "$(yes_if [ "$(cfg_of '.groups.Solo.sessions | has("shared")')" = true ])"

# --- sync: cmux shows it in neither: both stay, and it is said ---------------------
GONE=$(jq '.groups.Lab.sessions |= del(.shared)' <<<"$CROSS")
GONE=$(jq '.groups.Also = {"hat": "beta", "sessions": {"shared": {"windows": []}}}' <<<"$GONE")
setup unshown "$GONE"
jq '.windows[1].workspaces |= map(select(.id != "x1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
echo '{"groups": [{"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1"]}]}' > "$d/groups.W2.json"
hatter_in sync || true
expect "shown in neither: both entries stay" "$(yes_if [ "$(owners shared)" = "Old,Also" ])"
expect "...and sync names the groups" "$(yes_if grep -q 'shared: recorded in more than one group (Old, Also)' "$d/out")"

# --- sync: a config with no duplicates is left as it is ---------------------------
CLEAN="{\"version\": 3, $HATS, \"groups\": {$BASE, $LAB}}"
setup clean "$CLEAN"
hatter_in sync || true
expect "no duplicates: sync changes no session's group" \
    "$(yes_if eval '[ "$(owners shared)" = Lab ] && [ "$(owners lab-1)" = Lab ] && [ "$(owners ops-1)" = Ops ]')"
expect "...and says nothing about duplicates" "$(yes_if eval '! grep -q "more than one group" "$d/out"')"

# A session shown in Unassigned is one no group placed: it must not take the
# real group's entry away.
setup unassigned "$(jq '.groups.Lab.sessions |= del(.shared) | .groups.Ops.sessions.shared = {"windows": []}' <<<"$CLEAN")"
echo '{"groups": [{"id": "g-u2", "name": "Unassigned", "member_workspace_ids": ["x1"]}, {"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1"]}]}' > "$d/groups.W2.json"
hatter_in sync || true
expect "shown in Unassigned only: the real group's entry stays" \
    "$(yes_if [ "$(cfg_of '.groups.Ops.sessions | has("shared")')" = true ])"

# --- restore ------------------------------------------------------------------------
# lib_home <group> <session>: what restore_dup_home says.
home_of() {
    env_in bash -c "source '$work/hatter-lib.sh'; restore_dup_home '$1' '$2'" < /dev/null 2>/dev/null || true
}
setup home-shown "$CROSS"
expect "restore: the group cmux shows it in is home, asked from the other group" \
    "$(yes_if [ "$(home_of Old shared)" = Lab ])"
expect "...and asked from that group" "$(yes_if [ "$(home_of Lab shared)" = Lab ])"
# Another window holds a workspace of the same name first (a mirror in a
# sibling's window): the lookup is in each group's own window.
setup home-mirror "$CROSS"
jq '.windows[0].workspaces += [{"id": "a9", "title": "shared", "panes": []}]' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
expect "a same-named workspace in an earlier window does not decide it" "$(yes_if [ "$(home_of Old shared)" = Lab ])"
setup home-first "$GONE"
jq '.windows[1].workspaces |= map(select(.id != "x1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
expect "shown nowhere: the first recorded group is home" "$(yes_if [ "$(home_of Also shared)" = Old ])"
expect "a session one group records has no dup home" "$(yes_if [ -z "$(home_of Ops ops-1)" ])"

setup restore-two "$GONE"
jq '.windows[1].workspaces |= map(select(.id != "x1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
echo '{"groups": [{"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1"]}, {"id": "g-also", "name": "Also", "member_workspace_ids": ["b1"]}]}' > "$d/groups.W2.json"
echo '{"groups": [{"id": "g-ops", "name": "Ops", "member_workspace_ids": ["a1"]}, {"id": "g-old", "name": "Old", "member_workspace_ids": []}]}' > "$d/groups.W1.json"
hatter_in restore alpha beta || true
expect "restore of the second group skips it, saying where it goes" \
    "$(yes_if grep -q 'skip beta / Also / shared (also recorded in Old' "$d/out")"

# The first-recorded group belongs to a hat this restore does not cover: the
# session must not be left for it (it would be in no group).
setup restore-out-of-set "$GONE"
jq '.windows[1].workspaces |= map(select(.id != "x1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
echo '{"groups": [{"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1"]}, {"id": "g-also", "name": "Also", "member_workspace_ids": ["b1"]}]}' > "$d/groups.W2.json"
hatter_in restore beta || true
expect "restore of beta alone: the first group is alpha's, so beta restores it" \
    "$(yes_if eval '! grep -q "skip beta / Also / shared" "$d/out"')"

# A disabled hat's group is not a candidate, in sync or restore.
DIS=$(jq '.hats.alpha.disabled = true' <<<"$CROSS")
setup disabled "$DIS"
hatter_in sync || true
expect "sync leaves a disabled hat's entry alone" \
    "$(yes_if [ "$(cfg_of '.groups.Old.sessions | has("shared")')" = true ])"
expect "...and does not say it recorded the session twice" "$(yes_if eval '! grep -q "more than one group" "$d/out"')"
setup disabled-home "$DIS"
expect "restore does not count a disabled hat's group" "$(yes_if [ -z "$(home_of Lab shared)" ])"

# A hat whose window cmux does not show: its entries are not judged.
setup no-window "$CROSS"
jq '.windows |= map(select(.id != "W1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
rm "$d/groups.W1.json"
hatter_in sync || true
expect "a hat with no window open keeps its entry" \
    "$(yes_if [ "$(cfg_of '.groups.Old.sessions | has("shared")')" = true ])"

setup restore-first "$GONE"
jq '.windows[1].workspaces |= map(select(.id != "x1"))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
echo '{"groups": [{"id": "g-ops", "name": "Ops", "member_workspace_ids": ["a1"]}, {"id": "g-old", "name": "Old", "member_workspace_ids": []}]}' > "$d/groups.W1.json"
hatter_in restore alpha || true
expect "restore of the first group does not skip it" "$(yes_if eval '! grep -q "skip alpha / Old / shared" "$d/out"')"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "PASS dup-session"
