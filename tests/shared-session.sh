#!/usr/bin/env bash
# A session name recorded by hats on different servers says nothing by itself
# about whose window, or whose workspace, it is (#454).
#
# "alpha" and "beta" share a server, "solo" and "other" have one each. alpha,
# solo and other all record a session "notes".
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
bin="${HATTER_BIN:-$root/bin/hatter}"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
is() { [[ "$2" == "$3" ]] || { echo "FAIL: $1: got '$2', want '$3'" >&2; fails=$((fails + 1)); }; }

# layout.json: {"windows":[{id, workspaces:[{id,title,host?}], groups:[{id,name,members}]}]}
# A workspace with a host is a mirror of that server's session of its title, on
# a surface named sf-<id>; one without is a header, or a mirror still landing.
mkdir -p "$work/bin" "$work/cfg/hatter"
cat > "$work/bin/cmux" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$work/calls"
lay="$work/layout.json"
[[ "\${1:-}" == --id-format ]] && shift 2
win="" ws="" g=""
for ((i = 1; i <= \$#; i++)); do
    j=\$((i + 1))
    [[ "\${!i}" == --window ]] && win="\${!j}"
    [[ "\${!i}" == --workspace ]] && ws="\${!j}"
    [[ "\${!i}" == --group ]] && g="\${!j}"
done
change() { jq "\$@" "\$lay" > "\$lay.new" && mv "\$lay.new" "\$lay"; }
case "\$1 \${2:-}" in
    "ping "*|"identify "*) echo '{}' ;;
    "list-windows "*) jq -c '[.windows[] | {id}]' "\$lay" ;;
    "tree "*) jq -c '{windows: [.windows[] | {id, workspaces: [.workspaces[]
                  | {id, title, panes: [{surfaces: [{id: ("sf-" + .id)}]}]}]}]}' "\$lay" ;;
    "workspace list") jq -c --arg w "\$win" '{workspaces: [.windows[] | select(.id == \$w) | .workspaces[] | {id, title}]}' "\$lay" ;;
    "workspace-group list")
        jq -c --arg w "\$win" '{groups: [.windows[] | select(.id == \$w) | .groups[]?
                                 | {id, name, member_workspace_ids: .members}]}' "\$lay" ;;
    "rpc remote.tmux.pane_surfaces")
        jq -c --argjson p "\$3" '[.windows[].workspaces[] | select(.host == \$p.host and .title == \$p.session)
            | {surface_id: ("SF-" + .id), window_id: "@1"}] | {mirrored: (length > 0), panes: .}' "\$lay" ;;
    "move-workspace-to-window "*)
        change --arg ws "\$ws" --arg w "\$win" '
            (first(.windows[].workspaces[] | select(.id == \$ws))) as \$x
            | .windows |= map(.workspaces |= map(select(.id != \$ws))
                              | .groups = [.groups[]? | .members |= map(select(. != \$ws))]
                              | if .id == \$w then .workspaces += [\$x] else . end)' ;;
    "workspace-group add")
        change --arg g "\$g" --arg ws "\$ws" '(.windows[].groups[]? | select(.id == \$g) | .members) += [\$ws]' ;;
    "reorder-workspace "*|"workspace-group "*) ;;
    *) echo "stub cmux: unexpected: \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/cmux"

A=b@shared.example.com S=s@solo.example.com O=o@other.example.com
conf() { cat > "$work/cfg/hatter/config.json"; }
CONF='{"version":3,
 "hats":{"alpha":{"ssh":"'$A'"},"beta":{"ssh":"'$A'"},"solo":{"ssh":"'$S'"},"other":{"ssh":"'$O'"}},
 "groups":{"Ops":{"hat":"alpha","sessions":{"notes":{}}},
           "Web":{"hat":"alpha","sessions":{"web":{}}},
           "Lab":{"hat":"beta","sessions":{"lab":{}}},
           "Solo":{"hat":"solo","sessions":{"notes":{}}},
           "Other":{"hat":"other","sessions":{"notes":{},"mail":{}}}}}'
conf <<<"$CONF"

sed '/^# -* main$/,$d' "$bin" > "$work/hatter-lib.sh"
run() {
    : > "$work/calls"
    PATH="$work/bin:$PATH" XDG_CONFIG_HOME="$work/cfg" bash -c "source '$work/hatter-lib.sh'; sleep() { :; }; $1"
}
layout() { jq -c "${2:-.}" <<<"$1" > "$work/layout.json"; }
win_of() { run "find_hat_window $1"; }
members() { jq -r --arg g "$1" '[.windows[].groups[] | select(.id == $g) | .members[]] | sort | join(",")' "$work/layout.json"; }
where() { jq -r --arg i "$1" '.windows[] | select(any(.workspaces[]; .id == $i)) | .id' "$work/layout.json"; }

# After a restart: alpha, beta and solo have only their empty groups; other's
# window has its sessions back.
RESTART='{"windows":[
 {"id":"WO","workspaces":[{"id":"ho","title":""},{"id":"on","title":"notes","host":"'$O'"},{"id":"om","title":"mail","host":"'$O'"}],
  "groups":[{"id":"g-other","name":"Other","members":["ho","on","om"]}]},
 {"id":"WA","workspaces":[{"id":"h1","title":"Ops"},{"id":"h2","title":"Web"}],
  "groups":[{"id":"g-ops","name":"Ops","members":["h1"]},{"id":"g-web","name":"Web","members":["h2"]}]},
 {"id":"WB","workspaces":[{"id":"h3","title":"Lab"}],"groups":[{"id":"g-lab","name":"Lab","members":["h3"]}]},
 {"id":"WS","workspaces":[{"id":"h4","title":"Solo"}],"groups":[{"id":"g-solo","name":"Solo","members":["h4"]}]}]}'

# --- window choice -----------------------------------------------------------
layout "$RESTART"
is "with a sibling: its own window, not other's" "$(win_of alpha)" WA
is "with no sibling: its own window, not other's" "$(win_of solo)" WS
is "the sibling" "$(win_of beta)" WB
is "other keeps its window" "$(win_of other)" WO

layout "$RESTART" '.windows |= map(select(.id == "WO"))'
is "no window of its own: none, with a sibling" "$(win_of alpha)" ""
is "no window of its own: none, with no sibling" "$(win_of solo)" ""

# The pane map settles it: a mirror of the hat's own server is evidence, even
# with no group around it.
layout '{"windows":[
 {"id":"WO","workspaces":[{"id":"on","title":"notes","host":"'$O'"},{"id":"om","title":"mail","host":"'$O'"}],"groups":[]},
 {"id":"WX","workspaces":[{"id":"sn","title":"notes","host":"'$S'"}],"groups":[]},
 {"id":"WY","workspaces":[{"id":"an","title":"notes","host":"'$A'"}],"groups":[]}]}'
is "mirrored from its server, no sibling" "$(win_of solo)" WX
is "mirrored from its server, with a sibling" "$(win_of alpha)" WY

# One group name on two servers does not claim the other hat's window.
conf <<<"$(jq '.groups.Solo.name = "Other"' <<<"$CONF")"
layout "$RESTART" '.windows |= map(select(.id == "WO"))'
is "a group name in common" "$(win_of solo)" ""
is "a group name in common, the owner" "$(win_of other)" WO
# But a workspace of another server dragged into a hat's window leaves it the hat's.
conf <<<"$CONF"
layout "$RESTART" '.windows |= map(select(.id != "WO")) | (.windows[] | select(.id == "WS") | .workspaces) += [{"id":"om","title":"mail","host":"'$O'"}]'
is "another server's workspace in it" "$(win_of solo)" WS

# Both a group and a session name in common: the pane map still says whose the
# window is, also when the shared session is all its owner has.
layout '{"windows":[
 {"id":"WO","workspaces":[{"id":"ho","title":""},{"id":"on","title":"notes","host":"'$O'"}],"groups":[{"id":"g1","name":"Dev","members":["ho","on"]}]},
 {"id":"WS","workspaces":[{"id":"hs","title":""}],"groups":[{"id":"g2","name":"Dev","members":["hs"]}]}]}'
both=$(cat "$work/layout.json")
conf <<<"$(jq '.groups.Solo.name = "Dev" | .groups.Other = {"hat":"other","name":"Dev","sessions":{"notes":{}}}' <<<"$CONF")"
is "group and session in common: its own window" "$(win_of solo)" WS
is "group and session in common: the owner" "$(win_of other)" WO
layout "$both" '.windows |= map(select(.id == "WO"))'
is "group and session in common: no window of its own" "$(win_of solo)" ""
conf <<<"$(jq '.groups.Ops.name = "Dev" | .groups.Other = {"hat":"other","name":"Dev","sessions":{"notes":{}}}' <<<"$CONF")"
is "the same, with a sibling" "$(win_of alpha)" ""

# A window with only header workspaces left stays the hat's, beside a stray
# workspace of a hat with no window. No session name in common.
conf <<<"$(jq 'del(.groups.Solo) | .groups.Ops.sessions = {"ops":{}}' <<<"$CONF")"
layout '{"windows":[{"id":"WA","workspaces":[{"id":"h1","title":"Ops"},{"id":"h2","title":"Web"},{"id":"om","title":"mail"}],"groups":[]}]}'
is "headers only, and a stray" "$(win_of alpha)" WA

# No name in common: the same layouts, by title alone, and no pane map asked for.
conf <<<"$(jq '.groups.Solo.sessions = {"todo":{}} | .groups.Ops.sessions = {"ops":{}}' <<<"$CONF")"
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"t","title":"todo"}]'
is "no shared name, no sibling" "$(win_of solo)" WS
is "no shared name: no pane map read" "$(grep -c 'rpc' "$work/calls" || true)" 0
is "no shared name, with a sibling" "$(win_of alpha)" WA
conf <<<"$CONF"

# --- the workspace, by title -------------------------------------------------
layout "$RESTART" '(.windows[] | select(.id == "WO") | .workspaces) += [{"id":"sn","title":"notes","host":"'$S'"}]'
is "two in one window: solo's" "$(run "workspace_ref_by_title notes WO $S")" sn
is "two in one window: other's" "$(run "workspace_ref_by_title notes WO $O")" on
is "waiting pulls its own over" "$(run "wait_for_workspace notes WS 2 $S")" sn
is "the other one stays" "$(where on)" WO
layout "$RESTART"
is "waiting never takes another server's" "$(run "wait_for_workspace notes WS 2 $S")" ""
is "another server's was not moved" "$(where on)" WO
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"new","title":"notes"}]'
is "in its window, not mapped yet: taken" "$(run "workspace_ref_by_title notes WS $S")" new
is "a name on one server needs no map" "$(run "workspace_ref_by_title mail '' $O"; grep -c rpc "$work/calls" || true)" om0

# --- what is missing ---------------------------------------------------------
missing() { run "remote_tmux_state() { printf 'S\\tnotes\\n'; }; hat_missing solo" | tr '\037' '|'; }
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"o2","title":"notes","host":"'$O'"}]'
is "another server's does not stand in for it" "$(missing)" "notes|not mirrored"
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"sn","title":"notes","host":"'$S'"}]'
is "its own is there" "$(missing)" ""

# --- a local workspace made remote -------------------------------------------
adopt() { run "hatter_lock() { :; }; hatter_unlock() { :; }; focus_now() { :; }; focus_restore() { :; }; watch_rec() { :; }
     cmd_new() { :; }; adopt_plan() { :; }; watch_adopt_run loc WS solo notes Solo" >/dev/null 2>&1; sed -n 's/.*reorder-workspace --workspace \([^ ]*\).*/\1/p' "$work/calls"; }
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"loc","title":"notes"},{"id":"o2","title":"notes","host":"'$O'"},{"id":"sn","title":"notes","host":"'$S'"}]'
is "adopted: its own is placed" "$(adopt)" sn
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"loc","title":"notes"},{"id":"o2","title":"notes","host":"'$O'"}]'
is "adopted, not shown yet: another server's is not touched" "$(adopt)" ""

# --- loose workspaces --------------------------------------------------------
layout "$RESTART" '(.windows[] | select(.id == "WS") | .workspaces) += [{"id":"sn","title":"notes","host":"'$S'"},{"id":"o2","title":"notes","host":"'$O'"}]'
run "settle_ungrouped solo WS notes '{}' '' '' 2>/dev/null" >/dev/null
is "only its own goes in the group" "$(members g-solo)" h4,sn
layout "$RESTART" '(.windows[] | select(.id == "WB") | .workspaces) += [{"id":"an","title":"notes","host":"'$A'"},{"id":"o2","title":"notes","host":"'$O'"}]'
run "settle_siblings beta WB $'notes\nlab' 2>/dev/null" >/dev/null
is "a sibling's goes home" "$(where an)" WA
is "another server's is not sent there" "$(where o2)" WB

[[ "$fails" == 0 ]] || { echo "$fails failed" >&2; exit 1; }
echo "PASS shared-session"
