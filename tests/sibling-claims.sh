#!/usr/bin/env bash
# One session, one owner (#407). Hats on one ssh destination share its tmux
# server, so a session two of them record has two homes, and their windows
# passed its workspace back and forth. Nothing hatter writes may record a
# session in a hat's Unassigned when a sibling hat already records it (sync,
# the Unassigned settle, remember_session), and a config that already has two
# owners is healed: only Unassigned groups give way, to the hat whose window
# shows the workspace, else the first by name. Stub cmux and ssh; needs only
# bash and jq.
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
        name=$(arg --name "$@"); from=$(arg --from "$@"); w=$(win_of_ws "${from%%,*}")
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
    "rpc "*)               echo '{"panes":[]}' ;;
    *) echo "stub cmux: unexpected: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/ssh" "$work/bin/cmux"

# setup <name> <config json>: alpha's window W1, beta's W2, solo's W3, with
# "shared" in beta's window, in its cmux Unassigned.
setup() {
    d="$work/$1"
    rm -rf "$d"; mkdir -p "$d/home/.config/hatter"
    printf '%s\n' "$2" > "$d/home/.config/hatter/config.json"
    cat > "$d/tree.json" <<'JSON'
{"windows": [
  {"id": "W1", "workspaces": [{"id": "a1", "title": "ops-1", "panes": []}]},
  {"id": "W2", "workspaces": [{"id": "b1", "title": "lab-1", "panes": []}, {"id": "x1", "title": "shared", "panes": []}]},
  {"id": "W3", "workspaces": [{"id": "s1", "title": "solo-main", "panes": []}]}]}
JSON
    echo '{"groups": [{"id": "g-ops", "name": "Ops", "member_workspace_ids": ["a1"]}]}' > "$d/groups.W1.json"
    echo '{"groups": [{"id": "g-u2", "name": "Unassigned", "member_workspace_ids": ["x1"]},
                      {"id": "g-lab", "name": "Lab", "member_workspace_ids": ["b1"]}]}' > "$d/groups.W2.json"
    echo '{"groups": [{"id": "g-solo", "name": "Solo", "member_workspace_ids": ["s1"]}]}' > "$d/groups.W3.json"
    printf 'ops-1\nlab-1\nshared\n' > "$d/server.b"
    printf 'solo-main\n' > "$d/server.s"
    : > "$d/log"
}
cfg_of() { jq -r "$1" < "$d/home/.config/hatter/config.json"; }
owners() { cfg_of '[.groups | to_entries[] | select(.value.sessions | has("'"$1"'")) | .key] | join(",")'; }
env_in() {
    env HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/state" PATH="$work/bin:$PATH" \
        STUB_DIR="$d" "$@"
}
lib_in() { env_in bash -c "source '$work/hatter-lib.sh'; $1" < /dev/null > "$d/out" 2>&1 || true; }
hatter_in() { env_in /bin/bash "$hatter" "$@" < /dev/null > "$d/out" 2>&1; }
unchanged() { [[ "$(jq -S . < "$d/home/.config/hatter/config.json")" == "$(jq -S . <<<"$1")" ]]; }
no_backup() { [[ ! -e "$d/home/.config/hatter/config.json.bak" ]]; }

HATS='"hats": {"alpha": {"ssh": "b@shared.example.com"}, "beta": {"ssh": "b@shared.example.com"},
               "solo": {"ssh": "s@solo.example.com"}}'
BASE='"Ops": {"hat": "alpha", "sessions": {"ops-1": {"windows": []}}},
      "Lab": {"hat": "beta", "sessions": {"lab-1": {"windows": []}}},
      "Solo": {"hat": "solo", "sessions": {"solo-main": {"windows": []}}}'
UA='"Unassigned@alpha": {"hat": "alpha", "name": "Unassigned", "managed": true, "sessions": {"shared": {"windows": []}}}'
UB='"Unassigned@beta": {"hat": "beta", "name": "Unassigned", "managed": true, "sessions": {"shared": {"windows": []}}}'
TWICE="{\"version\": 3, $HATS, \"groups\": {$BASE, $UA, $UB}}"

# --- (d) healing a config that already records a session twice ---------------
setup heal-shown "$TWICE"
lib_in "heal_sibling_claims alpha"
expect "two Unassigneds: the one whose hat's window shows it keeps it" \
    "$(yes_if [ "$(owners shared)" = "Unassigned@beta" ])"
expect "...and the other, left empty, goes" \
    "$(yes_if [ "$(cfg_of '.groups | has("Unassigned@alpha")')" = false ])"
expect "...the config is backed up first" \
    "$(yes_if [ "$(jq -r '.groups["Unassigned@alpha"].sessions | has("shared")' "$d/home/.config/hatter/config.json.bak")" = true ])"
expect "...and it is said" "$(yes_if grep -q 'shared: recorded under alpha and beta' "$d/out")"

setup heal-from-other-side "$TWICE"
lib_in "heal_sibling_claims beta"
expect "the same from beta's side" "$(yes_if [ "$(owners shared)" = "Unassigned@beta" ])"

setup heal-in-W1 "$TWICE"
jq '.windows |= map(.workspaces |= map(select(.id != "x1")))
    | .windows[0].workspaces += [{"id": "x1", "title": "shared", "panes": []}]' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
lib_in "heal_sibling_claims beta"
expect "shown in alpha's window: alpha keeps it" "$(yes_if [ "$(owners shared)" = "Unassigned@alpha" ])"

setup heal-nowhere "$TWICE"
jq '.windows |= map(.workspaces |= map(select(.id != "x1")))' "$d/tree.json" > "$d/t" && mv "$d/t" "$d/tree.json"
lib_in "heal_sibling_claims beta"
expect "shown in no window: the first hat by name keeps it" "$(yes_if [ "$(owners shared)" = "Unassigned@alpha" ])"

R="{\"version\": 3, $HATS, \"groups\": {$BASE, $UA,
     \"Lab\": {\"hat\": \"beta\", \"sessions\": {\"lab-1\": {\"windows\": []}, \"shared\": {\"windows\": []}}}}}"
setup heal-real "$R"
env_in env STUB_DOWN=1 bash -c "source '$work/hatter-lib.sh'; heal_sibling_claims alpha" </dev/null >"$d/out" 2>&1 || true
expect "a real group and an Unassigned: the real group keeps it, with no need of cmux" \
    "$(yes_if [ "$(owners shared)" = "Lab" ])"

R2="{\"version\": 3, $HATS, \"groups\": {$BASE,
     \"Both\": {\"hat\": \"alpha\", \"sessions\": {\"shared\": {}}},
     \"Also\": {\"hat\": \"beta\", \"sessions\": {\"shared\": {}}}}}"
setup heal-two-real "$R2"
lib_in "heal_sibling_claims alpha"
expect "two real groups are the user's: left as they are, nothing backed up" \
    "$(yes_if eval 'unchanged "$R2" && no_backup')"

setup heal-cmux-down "$TWICE"
env_in env STUB_DOWN=1 bash -c "source '$work/hatter-lib.sh'; heal_sibling_claims alpha" </dev/null >"$d/out" 2>&1 || true
expect "two Unassigneds and no cmux to say where it is: nothing changes yet" \
    "$(yes_if eval 'unchanged "$TWICE" && no_backup')"

DIS=$(jq '.hats.beta.disabled = true' <<<"$TWICE")
setup heal-disabled "$DIS"
lib_in "heal_sibling_claims alpha"
expect "a disabled sibling is passed by" "$(yes_if eval 'unchanged "$DIS" && no_backup')"

setup heal-solo "$TWICE"
lib_in "heal_sibling_claims solo"
expect "a hat with no sibling changes nothing" "$(yes_if eval 'unchanged "$TWICE" && no_backup')"

# --- sync does not make a second owner ----------------------------------------
# alpha records shared in Ops; cmux shows it in beta's Unassigned (mirrored in
# there). sync must not record it under beta too, and alpha's settle takes it
# home: one move.
OPS="{\"version\": 3, $HATS, \"groups\": {$BASE}}"
OPS=$(jq '.groups.Ops.sessions.shared = {"windows": []}' <<<"$OPS")
setup sync-sibling "$OPS"
hatter_in sync || true
expect "sync leaves a sibling's session out of this hat's Unassigned" \
    "$(yes_if [ "$(owners shared)" = "Ops" ])"
expect "...and settling takes it home, once" \
    "$(yes_if [ "$(grep -c '^move-workspace-to-window --workspace x1 --window W1' "$d/log")" = 1 ])"
hatter_in sync || true
expect "...and a second sync moves nothing" "$(yes_if [ "$(grep -c '^move-workspace-to-window' "$d/log")" = 1 ])"

# No sibling records it: beta's Unassigned takes it in, as before.
setup sync-nobody "{\"version\": 3, $HATS, \"groups\": {$BASE}}"
hatter_in sync || true
expect "a session no hat records is recorded in the Unassigned that shows it" \
    "$(yes_if [ "$(owners shared)" = "Unassigned@beta" ])"
expect "...and nothing moves" "$(yes_if eval '! grep -q move-workspace "$d/log"')"

# The two-owner config, through a whole sync: one owner, no move.
setup sync-twice "$TWICE"
hatter_in sync || true
expect "sync of a two-owner config leaves one owner" "$(yes_if [ "$(owners shared)" = "Unassigned@beta" ])"
expect "...and moves nothing" "$(yes_if eval '! grep -q move-workspace "$d/log"')"

# --- the Unassigned settle looks again at sibling hats inside the write -------
# "newone" runs and nobody records it; while its windows are read, another
# hatter records it in beta's Lab. alpha's Unassigned must not take it too.
setup race "{\"version\": 3, $HATS, \"groups\": {$BASE}}"
printf 'ops-1\nlab-1\nshared\nnewone\n' > "$d/server.b"
jq '.groups.Lab.sessions.shared = {"windows": []}' "$d/home/.config/hatter/config.json" > "$d/t" \
    && mv "$d/t" "$d/home/.config/hatter/config.json"
env_in env STUB_RACE=newone bash -c "source '$work/hatter-lib.sh'; settle_ungrouped alpha '' 'ops-1
lab-1
shared
newone'" </dev/null >"$d/out" 2>&1 || true
expect "recorded by a sibling meanwhile: not recorded in this hat's Unassigned too" \
    "$(yes_if [ "$(owners newone)" = "Lab" ])"
# Without the race it is alpha's (the first hat by name), as before.
setup no-race "{\"version\": 3, $HATS, \"groups\": {$BASE}}"
printf 'ops-1\nlab-1\nshared\nnewone\n' > "$d/server.b"
jq '.groups.Lab.sessions.shared = {"windows": []}' "$d/home/.config/hatter/config.json" > "$d/t" \
    && mv "$d/t" "$d/home/.config/hatter/config.json"
lib_in "settle_ungrouped alpha '' 'ops-1
lab-1
shared
newone'" || true
expect "...and with no one else recording it, alpha's Unassigned takes it" \
    "$(yes_if [ "$(owners newone)" = "Unassigned@alpha" ])"

# --- remember_session takes it out of a sibling's Unassigned ------------------
S2=$(jq '.hats.solo2 = {"ssh": "s@solo.example.com"}
         | .groups["Unassigned@solo"] = {"hat": "solo", "name": "Unassigned", "managed": true, "sessions": {"shared": {}}}' \
     <<<"{\"version\": 3, $HATS, \"groups\": {$BASE, $UB}}")
setup remember "$S2"
lib_in "remember_session Ops shared"
expect "a session put in a group leaves a sibling hat's Unassigned" \
    "$(yes_if [ "$(owners shared)" = "Ops,Unassigned@solo" ])"
expect "...and a hat on another server keeps its own same-named session" \
    "$(yes_if [ "$(cfg_of '.groups["Unassigned@solo"].sessions | has("shared")')" = true ])"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "PASS sibling-claims"
