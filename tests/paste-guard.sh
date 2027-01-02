#!/usr/bin/env bash
# The watcher's paste guard (#409, #461), over a stub cmux and a fake
# clipboard: no cmux, ssh, tmux or real clipboard.
#
#   - the clipboard is looked at only while cmux has the keyboard on a
#     mirrored workspace, and rewritten only if cmux is in front, the focused
#     tab is mirrored and the text has a CR
#   - at the switch to a workspace already learned, no cmux call is made
#   - a rewrite is logged as done only once the workspace has outlived it; one
#     that closed just before or after it is logged as too late
#   - it is off with "prefs": {"paste_guard": "off"}
#   - its log says only that it acted, with byte counts, never the text
#   - what is learned of a workspace: all, some or none of its tabs mirrored,
#     or unsure, and for how long each is believed
#   - the watcher starts one helper, again when it stops, and ends it whole
#   - under HATTER_WATCH_DRY it looks but does not act
#   - on macOS, the osascript itself, on a private pasteboard: the rewrite
#     (CRLF, lone CR, UTF-8), secrets, a stale count early or late, a set that
#     fails or throws; then the whole helper, from cmux's event to the
#     clipboard, in time and too late
#
# Needs bash, jq and perl.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
pbname=""; helper=""
cleanup() {
    [[ -z "$helper" ]] || kill_tree "$helper" 2>/dev/null || true
    # The private pasteboard of the macOS part, if it made one.
    [[ -z "$pbname" ]] || HATTER_PASTEBOARD=$pbname osascript -l JavaScript \
        -e 'ObjC.import("AppKit"); $.NSPasteboard.pasteboardWithName($.NSProcessInfo.processInfo.environment.objectForKey("HATTER_PASTEBOARD")).releaseGlobally' \
        >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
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
config() { # [paste_guard]
    printf '%s\n' '{"version":3,"prefs":{"paste_guard":"'"${1:-on}"'"},"hats":{"h1":{"ssh":"u@h1.example.com"}},
      "groups":{"G":{"hat":"h1","sessions":{"dev":{},"web":{},"mix":{}}}}}' > "$conf"
}
config
# shellcheck source=/dev/null
source "$lib"
set +e

calls="$work/calls"; : > "$calls"
history_f="$AUTOSAVE_DIR/history.jsonl"
asked() { grep -c "^$1" "$calls" | tr -d ' '; }

# The stub cmux. Window W1 shows "dev" (WS-D), whose tabs are all mirrored from
# h1; W2 shows "notes" (WS-N), a local workspace. "web" (WS-W) is mirrored too,
# and "mix" (WS-X) has a mirrored tab (SF-X) and a local one (SF-L). What is
# read from files can change while a helper runs.
cat > "$work/tree.json" <<'J'
{"windows":[
 {"id":"W1","selected_workspace_id":"WS-D","workspaces":[
  {"id":"WS-D","title":"dev","panes":[{"surface_ids":["SF-D1","SF-D2"]}]},
  {"id":"WS-W","title":"web","panes":[{"surface_ids":["SF-W"]}]},
  {"id":"WS-X","title":"mix","panes":[{"surface_ids":["SF-X"]},{"surface_ids":["SF-L"]}]}]},
 {"id":"W2","selected_workspace_id":"WS-N","workspaces":[
  {"id":"WS-N","title":"notes","panes":[{"surface_ids":["SF-N"]}]}]}]}
J
echo '{"window_id":"W1","workspace_id":"WS-X","surface_id":"SF-X"}' > "$work/focused"
echo '[{"id":"W1","key":false},{"id":"W2","key":false}]' > "$work/windows"
map_fail=""; map_mirrored=true
cmux() {
    [[ "$1" != --id-format ]] || shift 2
    printf '%s\n' "$*" >> "$calls"
    case "$1" in
        identify) jq -c '{focused: .}' "$work/focused" ;;
        list-windows) cat "$work/windows" ;;
        tree) cat "$work/tree.json" ;;
        events) cat "$work/events" ;;
        rpc) [[ "$2" == remote.tmux.pane_surfaces && -z "$map_fail" ]] || return 1
             jq -c --argjson m "$map_mirrored" '
                {dev: ["sf-d1", "sf-d2"], web: ["sf-w"], mix: ["sf-x"]}[if .host == "u@h1.example.com" then .session else "" end] as $s
                | {mirrored: ($m and $s != null), panes: [$s[]? | {surface_id: .}]}' <<<"$3" ;;
        *) return 1 ;;
    esac
}
have_cmux() { return 0; }

# --- what is learned of a workspace -------------------------------------------
learn() { paste_learn "$@" | tr '\t\n' ' ,'; }
expect "learn: every tab mirrored" "$(is "$(learn WS-D)" "sf SF-D1,sf SF-D2,ws WS-D all dev,")"
expect "learn: a mirrored and a local tab" "$(is "$(learn WS-X)" "sf SF-X,ws WS-X some mix,")"
expect "learn: a local workspace" "$(is "$(learn WS-N)" "ws WS-N local notes,")"
expect "learn: one cmux no longer shows" "$(is "$(learn WS-Z)" "ws WS-Z unsure,")"
expect "learn: with none named, what each window shows" \
    "$(is "$(learn)" "sf SF-D1,sf SF-D2,ws WS-D all dev,ws WS-N local notes,")"
map_fail=1
expect "learn: cmux gives no map, so unsure" "$(is "$(learn WS-D)" "ws WS-D unsure dev,")"
map_fail=""; map_mirrored=false
expect "learn: a map that says it is not mirrored" "$(is "$(learn WS-D)" "ws WS-D local dev,")"
map_mirrored=true
printf '{ not json\n' > "$conf"
expect "learn: a config hatter cannot read is no answer" "$(is "$(learn WS-D)" "ws WS-D unsure dev,")"
# A group with no hat that records the session (as "Unassigned" can) adds no
# host, and does not lose the real one.
printf '%s\n' '{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"},"h2":{"ssh":"u@h2.example.com"},
  "h3":{"ssh":"u@h3.example.com","disabled":true}},
  "groups":{"Unassigned":{"sessions":{"dev":{}}},"G":{"hat":"h2","sessions":{"x":{}}},
            "H":{"hat":"h1","sessions":{"dev":{}}}}}' > "$conf"
expect "hosts: a hatless group adds none, the recording hat comes first, disabled hats never" \
    "$(is "$(paste_hosts dev | tr '\n' ,)" "u@h1.example.com,u@h2.example.com,")"
config

long=$(printf 'x%.0s' $(seq 600))
jq --arg t "$long" '.windows[1].workspaces[0].title = $t' "$work/tree.json" > "$work/t" && mv "$work/t" "$work/tree.long"
mv "$work/tree.json" "$work/tree.keep"; mv "$work/tree.long" "$work/tree.json"
paste_learn WS-N > "$work/long"; mv "$work/tree.keep" "$work/tree.json"
expect "learn: with a long title, a line still fits one write to the fifo" \
    "$(is "$(grep -c x "$work/long" | tr -d ' ')/$(awk 'length($0) > 511' "$work/long")" "1/")"

# --- cmux's events -------------------------------------------------------------
cat > "$work/events" <<'J'
{"type":"ack"}
{"type":"event","name":"window.keyed","window_id":"W1","workspace_id":"WS-D","payload":{}}
{"type":"event","name":"window.unkeyed","window_id":null,"payload":{"window_id":"W1"}}
{"type":"event","name":"workspace.selected","workspace_id":"WS-W","payload":{"previous_workspace_id":"WS-D"}}
{"type":"event","name":"workspace.selected","workspace_id":"WS-W","payload":{"previous_workspace_id":null}}
{"type":"event","name":"surface.focused","workspace_id":"WS-W","payload":{}}
{"type":"event","name":"surface.created","workspace_id":"WS-W","payload":{}}
{"type":"event","name":"workspace.closed","workspace_id":"WS-W","payload":{"title":"web"}}
{"type":"event","name":"something.else","workspace_id":"WS-W","payload":{}}
not json
J
expect "events: one line for each that matters" \
    "$(is "$(paste_events | tr '\t\n' ' ,')" "start,key W1 WS-D,blur W1,sel WS-W WS-D,sel WS-W -,tab WS-W,new WS-W,gone WS-W,")"
# An event the filter knows but the subscription leaves out would never come.
subs=$(grep '^events' "$calls" | tail -1)
for n in window.keyed window.unkeyed workspace.selected surface.focused surface.created workspace.closed; do
    expect "events: $n is asked for" "$([[ "$subs" == *"--name $n"* ]] && echo y || echo n)"
done

# --- the helper's decisions, over a fake osascript ------------------------------
# What it tells the osascript goes to $told; the test plays the answers. The
# background looks are run in place, so nothing here waits on a clock.
exec 7>/dev/null
told="$work/told"
paste_tell() { printf "$1\n" >> "$told"; }
said() { tr '\t\n' ' ,' < "$told"; : > "$told"; }
paste_ask() { echo "ask $1" >> "$calls"; }
paste_where() { echo where >> "$calls"; }
log="$work/log"
ev() { local l; for l in "$@"; do paste_event "$(printf "$l")" >> "$log" 2>&1 || ev_rc=$?; done; }
logged() { sed -E 's/^[0-9-]+ [0-9:]+ watch: //' "$log"; : > "$log"; }
reset() {
    PASTE_WIN=""; PASTE_WS=""; PASTE_LEFT=""; PASTE_KNOWN=""; PASTE_TABS=" "; PASTE_ASKED=""; PASTE_NEW=" "
    PASTE_ON=0; PASTE_DONE=""; PASTE_GONE=""; PASTE_GONE_AT=-100; PASTE_FIXING=""
    export HATTER_FRONT_APP=$CMUX_BUNDLE; unset HATTER_WATCH_DRY
    config; rm -f "$history_f"; : > "$told"; : > "$log"; ev_rc=0
    ev 'sf\tSF-D1' 'sf\tSF-D2' 'ws\tWS-D\tall\tdev' 'sf\tSF-W' 'ws\tWS-W\tall\tweb' 'sf\tSF-X' 'ws\tWS-X\tsome\tmix' \
       'ws\tWS-N\tlocal\tnotes'
    : > "$calls"
}
# later <seconds>: what is owed then. SECONDS is bash's own clock.
later() { PASTE_DONE_AT=$((PASTE_DONE_AT - $1)); paste_tick >> "$log" 2>&1; }

# In time: the switch, a CR, the rewrite, and the workspace still there after.
reset
ev 'key\tW1\tWS-D'
expect "in time: the switch has the clipboard looked at" "$(is "$(said)" "on,")"
ev 'cr\t7'
expect "in time: a CR is rewritten" "$(is "$(said)" "fix 7,")"
expect "in time: and cmux was asked nothing" "$(is "$(cat "$calls")" "")"
ev 'res\tok\t16\t14'
paste_tick >> "$log"
expect "in time: not logged while it could still have been too late" "$(is "$(logged)" "")"
later 4
expect "in time: then logged, with the tab and the byte counts" \
    "$(is "$(logged)" "paste guard: made the clipboard's line endings LF for a paste into 'dev' (16 bytes before, 14 after)")"
expect "in time: a run record, kind paste" \
    "$(is "$(jq -r '"\(.kind) \(.outcome) \(.workspace)"' "$history_f")" "paste ok dev")"
later 4
expect "in time: logged once" "$(is "$(logged)" "")"
ev 'gone\tWS-D'
expect "in time: a close later on is none of its business" "$(is "$(logged)/$(wc -l < "$history_f" | tr -d ' ')" "/1")"

late="paste guard: too late for 'dev': the workspace closed at about the moment the clipboard's line endings were made LF (16 bytes before, 14 after)"
# Too late: the close comes in after the rewrite.
reset
ev 'key\tW1\tWS-D' 'cr\t7' 'res\tok\t16\t14' 'sel\tWS-W\tWS-D' 'gone\tWS-D'
later 4
expect "late, close after: says too late, and nothing of success" "$(is "$(logged)" "$late")"
expect "late, close after: the run record says late" \
    "$(is "$(jq -r '"\(.kind) \(.outcome) \(.workspace)"' "$history_f")" "paste late dev")"
# Too late: the close is seen before the rewrite's answer.
reset
ev 'key\tW1\tWS-D' 'cr\t7' 'gone\tWS-D' 'res\tok\t16\t14'
later 4
expect "late, close before the answer: says too late" "$(is "$(logged)" "$late")"
# Too late: it closed before the CR was even seen, and cmux shows another
# mirrored workspace in its place by then, as it did in #461.
reset
ev 'key\tW1\tWS-D' 'sel\tWS-W\tWS-D' 'gone\tWS-D' 'cr\t7' 'res\tok\t16\t14'
later 4
expect "late, another in its place: names the one that closed" "$(is "$(logged)" "$late")"
# Not late: another workspace closed meanwhile.
reset
ev 'key\tW1\tWS-D' 'cr\t7' 'res\tok\t16\t14' 'gone\tWS-N'
later 4
expect "another workspace closed: in time all the same" "$([[ "$(logged)" == *"made the clipboard"*"'dev'"* ]] && echo y || echo n)"
# Not late: it closed long before.
reset
ev 'key\tW1\tWS-D' 'sel\tWS-W\tWS-D' 'gone\tWS-D'; PASTE_GONE_AT=$((SECONDS - 10))
ev 'cr\t7' 'res\tok\t16\t14'; later 4
expect "closed well before: in time" "$([[ "$(logged)" == *"made the clipboard"*"'web'"* ]] && echo y || echo n)"

# When it looks, and when it does not.
reset; ev 'key\tW2\tWS-N'
expect "local workspace: the clipboard is not looked at" "$(is "$(said)" "")"
expect "local workspace: nor is cmux asked about it again at once" "$(is "$(cat "$calls")" "")"
ev 'cr\t7'
expect "local workspace: a stray CR line does nothing" "$(is "$(said)" "")"
reset; ev 'key\tW1\tWS-D' 'blur\tW1' 'cr\t7'
expect "cmux left: told to stop, and nothing rewritten" "$(is "$(said)" "on,off,")"
reset; ev 'key\tW1\tWS-D' 'key\tW2\tWS-N' 'blur\tW1'
expect "another window, keyed before the first lost it: that one counts" "$(is "$(said)/$PASTE_WS" "on,off,/WS-N")"
reset; ev 'key\tW2\tWS-N' 'sel\tWS-D\tWS-N'
expect "another workspace in the window: looked at now" "$(is "$(said)" "on,")"
reset; ev 'sel\tWS-Q\tWS-D'
expect "a workspace shown in a window without the keyboard: learned ahead" "$(is "$(said)/$(cat "$calls")" "/ask WS-Q")"
reset; ev 'key\tW1\tWS-D' 'sel\tWS-W\t-'
expect "a selection that does not say where: cmux is asked what has the keyboard" "$(is "$(cat "$calls")" "where")"
n=$PASTE_MOVES; ev "seed\t$n\tW1\tWS-W"
expect "...and its answer counts" "$(is "$PASTE_WS" "WS-W")"
ev "seed\t$n\tW2\tWS-N"
expect "...unless something moved since it was asked" "$(is "$PASTE_WS" "WS-W")"
ev "seed\t$PASTE_MOVES\t-\t-"
expect "...and no window with the keyboard changes nothing" "$(is "$PASTE_WS" "WS-W")"

# A workspace not learned yet: asked about, and looked at once the answer is in.
reset; ev 'key\tW1\tWS-Q'
expect "unknown: not looked at yet, and asked about" "$(is "$(said)/$(cat "$calls")" "/ask WS-Q")"
ev 'ws\tWS-Q\tall\tnew one'
expect "unknown: looked at with the answer" "$(is "$(said)" "on,")"
reset; ev 'key\tW1\tWS-Q' 'key\tW2\tWS-N' 'ws\tWS-Q\tall\tnew one'
expect "unknown: an answer for one no longer shown has nothing looked at" "$(is "$(said)" "")"
# "Not mirrored" is believed for a minute and "unsure" for ten seconds: a mirror
# may be reconnecting. A mirrored one stays one.
aged() { PASTE_KNOWN=$(awk -F '\t' -v OFS='\t' -v s="$1" '$3 > 0 { $3 -= s; if ($3 == 0) $3 = -1 } 1' <<<"$PASTE_KNOWN"); : > "$calls"; }
reset; ev 'key\tW2\tWS-N'; aged 50; paste_tick
expect "local: not asked again within a minute" "$(is "$(cat "$calls")" "")"
aged 11; paste_tick
expect "local: asked again after a minute" "$(is "$(cat "$calls")" "ask WS-N")"
reset; ev 'ws\tWS-Q\tunsure\tq' 'key\tW1\tWS-Q'; aged 11; paste_tick
expect "unsure: asked again after ten seconds" "$(is "$(cat "$calls")" "ask WS-Q")"
reset; aged 100000; ev 'key\tW1\tWS-D'
expect "mirrored: known for good" "$(is "$(said)/$(cat "$calls")" "on,/")"
# Kept to a bound.
reset
for i in $(seq 250); do PASTE_KNOWN+="WS-OLD$i"$'\t'"all"$'\t'"0"$'\t'"t"$'\n'; done
ev 'ws\tWS-Q\tall\tq'
expect "bound: past 200 it starts again, with the newest" "$(is "$PASTE_KNOWN" $'WS-Q\tall\t0\tq\n')"
for i in $(seq 900); do PASTE_TABS+="SF-OLD-$i-0123456789abcdef "; done
ev 'sf\tSF-Q' 'ws\tWS-Q\tsome\tq'
expect "bound: the tabs too, and the newest stay" \
    "$([[ "${#PASTE_TABS}" -lt 20000 && "$PASTE_TABS" == *" SF-Q "* ]] && echo y || echo n)"

# A workspace with a local tab too: the focused tab decides.
reset; ev 'key\tW1\tWS-X' 'cr\t7'
expect "mixed: on the mirrored tab, rewritten" "$(is "$(said)/$(asked identify)" "on,fix 7,/1")"
reset; echo '{"window_id":"W1","workspace_id":"WS-X","surface_id":"SF-L"}' > "$work/focused"
ev 'key\tW1\tWS-X' 'cr\t7'
expect "mixed: on the local tab, left alone" "$(is "$(said)" "on,")"
echo '{"window_id":"W1","workspace_id":"WS-X","surface_id":"SF-X"}' > "$work/focused"
ev 'tab\tWS-X' 'cr\t7'
expect "mixed: then the mirrored tab, looked at again and rewritten" "$(is "$(said)" "on,fix 7,")"
echo '{"window_id":"W1","workspace_id":"WS-X","surface_id":"SF-X","is_browser_surface":true}' > "$work/focused"
ev 'tab\tWS-X' 'cr\t7'
expect "mixed: a browser tab, left alone" "$(is "$(said)" "on,")"
# A wholly mirrored workspace gets a tab: until learned again, tab by tab.
reset; echo '{"window_id":"W1","workspace_id":"WS-D","surface_id":"SF-NEW"}' > "$work/focused"
ev 'key\tW1\tWS-D' 'new\tWS-D'
expect "a new tab: learned again" "$(is "$(grep ask "$calls")" "ask WS-D")"
ev 'tab\tWS-D' 'cr\t7'
expect "a new tab: not taken for mirrored" "$(is "$(said)" "on,on,")"
ev 'sf\tSF-NEW' 'ws\tWS-D\tall\tdev' 'cr\t7'
expect "a new tab: until it is known to be" "$(is "$(said)" "on,fix 7,")"
reset; ev 'new\tWS-D' 'ws\tWS-D\tunsure\tdev'
paste_known WS-D
expect "a new tab, and cmux cannot say: what was known of it stands" "$(is "$PASTE_STATE" "some")"
reset; PASTE_ASKED="WS-D"$'\t'"$SECONDS"$'\n'
ev 'new\tWS-D' 'ws\tWS-D\tall\tdev'
paste_known WS-D
expect "a new tab while it is being learned: that answer is old, so again" "$(is "$PASTE_STATE/$(grep ask "$calls")" "some/ask WS-D")"

# Not in front, though keyed: looked at again shortly, for about a second.
reset; export HATTER_FRONT_APP=com.example.browser
ev 'key\tW1\tWS-D' 'cr\t7'
expect "not in front: not rewritten, but looked at again" "$(is "$(said)" "on,again,")"
for i in $(seq 30); do ev 'cr\t7'; done
expect "not in front: not for ever" "$(is "$(grep -c again "$told" | tr -d ' ')/$(grep -c fix "$told" | tr -d ' ')" "18/0")"
export HATTER_FRONT_APP=$CMUX_BUNDLE; : > "$told"; ev 'cr\t7'
expect "in front by then: rewritten" "$(is "$(said)" "fix 7,")"

# Turned off: at the switch, and with a CR already found.
reset; config off; ev 'key\tW1\tWS-D'
expect "off: the clipboard is not looked at, and the helper ends" "$(is "$(said)/$ev_rc" "/1")"
reset; ev 'key\tW1\tWS-D'; config off; ev 'cr\t7'
expect "turned off in the tab: not rewritten, and the helper ends" "$(is "$(said)/$ev_rc" "on,/1")"

# The answers that are no failure, and one that is.
for r in changed secret empty nocr; do
    reset; ev 'key\tW1\tWS-D' 'cr\t7' "res\t$r"; later 4
    expect "$r: nothing logged, no run record" "$(is "$(logged)$([[ -e "$history_f" ]] && echo record)" "")"
done
reset; ev 'key\tW1\tWS-D' 'cr\t7' 'res\trefused'
expect "refused: logged, with why" \
    "$(is "$(logged)" "paste guard: the clipboard has carriage returns, but could not rewrite it (refused)")"

# A dry run looks but does not act, and says what it would do.
reset; export HATTER_WATCH_DRY=1; ev 'key\tW1\tWS-D' 'cr\t7'
expect "dry run: says what it would do, and does not" "$(is "$(logged)/$(said)" "paste guard dev/on,")"
unset HATTER_WATCH_DRY

# What ends the helper.
ev_rc=0; ev 'eof\tjs'; expect "the osascript went: 3" "$(is "$ev_rc" 3)"
ev_rc=0; ev 'eof\tevents'; expect "cmux's events went: 4" "$(is "$ev_rc" 4)"

# --- which app is in front -------------------------------------------------------
unset HATTER_FRONT_APP
front_asn="ASN:0x0-0x10:"; front_id=$CMUX_BUNDLE
lsappinfo() {
    echo "lsappinfo $1" >> "$calls"
    case "$1" in
        front) echo "$front_asn" ;;
        info) printf '"Some App" %s (in front)\n    bundleID="%s"\n' "$3" "$front_id" ;;
    esac
}
PASTE_ASN=""; : > "$calls"
paste_front_is_cmux && r=y || r=n
expect "front: cmux is seen" "$(is "$r" y)"
paste_front_is_cmux; paste_front_is_cmux
expect "front: once seen, it costs one call a look" "$(is "$(asked lsappinfo)" "4")"
front_asn="ASN:0x0-0x20:"; front_id=com.example.browser
paste_front_is_cmux && r=y || r=n
expect "front: another app is not cmux" "$(is "$r" n)"
front_id=$CMUX_BUNDLE.helper; front_asn="ASN:0x0-0x30:"
paste_front_is_cmux && r=y || r=n
expect "front: a bundle id that only starts with cmux's is not cmux" "$(is "$r" n)"
unset -f lsappinfo

# --- the watcher's side: one helper, started, seen to and ended ------------------
# The helper here is a stand-in that notes its start and waits, in a child of
# its own as the real one does.
WATCH_DIR="$work"
starts="$work/starts"; : > "$starts"; helper_rc=""
paste_run() {
    echo "start" >> "$starts"
    [[ -z "$helper_rc" ]] || return "$helper_rc"
    sleep 300 & echo $! > "$work/child"; wait $!
}
started() { sleep 0.3; wc -l < "$starts" | tr -d ' '; }
guard() { watch_paste_guard "$1" > "$log" 2>&1; }
export HATTER_FRONT_APP=none
guard 1000
expect "watcher: a stand-in front app that is not cmux starts no helper" "$(is "$(started)" 0)"
export HATTER_FRONT_APP=$CMUX_BUNDLE
config off; PASTE_AT=0; guard 1000
expect "watcher: turned off, no helper" "$(is "$(started)" 0)"
config; guard 1005
expect "watcher: turned on, not tried every second" "$(is "$(started)" 0)"
guard 1010
expect "watcher: turned on, started within ten seconds" "$(is "$(started)" 1)"
guard 1011; guard 1030; guard 2000
expect "watcher: one that runs is left alone, and never doubled" "$(is "$(started)" 1)"
p=$PASTE_PID; c=$(cat "$work/child")
watch_cleanup 2>/dev/null; WATCH_DIR="$work"; sleep 0.3
expect "watcher: it ends with the stream, and its children with it" \
    "$(! kill -0 "$p" 2>/dev/null && ! kill -0 "$c" 2>/dev/null && echo y || echo n)"
guard 2001
expect "watcher: the next stream starts it at once" "$(is "$(started)" 2)"
watch_paste_stop; helper_rc=3; PASTE_FAILS=0
guard 3000; sleep 0.3; guard 3001
expect "watcher: it stopped once, no news" "$(is "$(logged)" "")"
guard 3010; sleep 0.3; guard 3011
expect "watcher: twice in a row is said" "$([[ "$(logged)" == *"helper keeps stopping (no clipboard)"*"still trying"* ]] && echo y || echo n)"
guard 3020; sleep 0.3; guard 3021
expect "watcher: once" "$(is "$(logged)" "")"
expect "watcher: and it is still tried" "$(is "$(started)" 5)"
watch_paste_stop
expect "the watcher's stream sees to it on events and on quiet seconds alike" \
    "$(is "$(awk '/^watch_stream\(\) \{/ { f = 1 } f && /watch_paste_guard "\$now"/ { n++ } f && /^\}/ { exit } END { print n + 0 }' "$root/bin/hatter")" "2")"
expect "clean-env keeps every test's watcher off the clipboard" \
    "$(is "$(bash -c '. "$1"; printf %s "$HATTER_FRONT_APP"' _ "$root/tests/clean-env.sh")" "none")"

# --- the osascript, on macOS, on a private pasteboard ----------------------------
if [[ "$(uname -s)" == Darwin ]] && command -v osascript >/dev/null 2>&1; then
    pbname="hatter-test-$$-$RANDOM"
    export HATTER_PASTEBOARD=$pbname
    want() { printf "$1" | od -An -c | tr -s ' \n' ' '; }
    # pb <set text|get|count> [type...]: R is a CR in the text and N an LF. Each
    # extra type set holds the string "extra"; get reads one.
    pb() {
        [[ -n "${HATTER_PASTEBOARD:-}" ]] || { echo "no private pasteboard" >&2; exit 1; }
        osascript -l JavaScript -e 'ObjC.import("AppKit"); ObjC.import("stdlib");
          function run(argv) {
            var pb = $.NSPasteboard.pasteboardWithName($.NSProcessInfo.processInfo.environment.objectForKey("HATTER_PASTEBOARD"));
            var plain = "public.utf8-plain-text";
            if (argv[0] === "count") return pb.changeCount;
            if (argv[0] === "get") {
              var s = pb.stringForType(argv[1] || plain);
              if (!s.isNil()) $.NSFileHandle.fileHandleWithStandardOutput.writeData(s.dataUsingEncoding($.NSUTF8StringEncoding));
              $.exit(0);
            }
            var types = [plain].concat(argv.slice(2));
            pb.clearContents; pb.declareTypesOwner($(types), $());
            pb.setStringForType($(argv[1].replace(/R/g, "\r").replace(/N/g, "\n")), plain);
            for (var i = 1; i < types.length; i++) pb.setStringForType($("extra"), types[i]);
            return "";
          }' "$@" 2>/dev/null | if [[ "$1" == set ]]; then cat >/dev/null; else cat; fi
    }
    bytes() { pb get | od -An -c | tr -s ' \n' ' '; }
    js() { printf "$1" | paste_js | tr '\t\n' ' ,'; }
    fix() { js "fix\t${1:-$(pb count)}\n"; }
    pb set 'aRNbRc'
    if [[ "$(bytes)" == "$(want 'a\r\nb\rc')" ]]; then
        c=$(pb count)
        expect "macOS: a CR is seen, at once" "$(is "$(js 'on\n')" "cr $c,")"
        expect "macOS: seen once for each \"on\"" "$(is "$(js 'on\nfix\t-1\non\n')" "cr $c,res changed,cr $c,")"
        expect "macOS: not looked at before \"on\", nor after \"off\"" "$(is "$(js 'off\nfix\t-1\n')" "res changed,")"
        expect "macOS: CRLF and a lone CR, rewritten" "$(is "$(js "on\nfix\t$c\non\n")" "cr $c,res ok 6 5,")"
        expect "macOS: read back" "$(is "$(bytes)" "$(want 'a\nb\nc')")"
        expect "macOS: a stale count changes nothing" "$(is "$(fix "$c")" "res changed,")"
        pb set 'aRRNbR'
        expect "macOS: CR CR LF is two line ends, a CR at the end one" "$(is "$(fix)/$(bytes)" "res ok 6 5,/$(want 'a\n\nb\n')")"
        pb set 'café 😀RNb'
        expect "macOS: UTF-8 with an emoji survives, counted in bytes" \
            "$(is "$(fix)/$(bytes)" "res ok 13 12,/$(want 'caf\xc3\xa9 \xf0\x9f\x98\x80\nb')")"
        for t in org.nspasteboard.ConcealedType org.nspasteboard.TransientType; do
            pb set 'pwRNx' "$t"
            expect "macOS: $t is not reported" "$(is "$(js 'on\n')" "")"
            expect "macOS: $t is not rewritten" "$(is "$(fix)/$(bytes)" "res secret,/$(want 'pw\r\nx')")"
        done
        pb set ''
        expect "macOS: no text, nothing done" "$(is "$(js 'on\n')$(fix)" "res empty,")"
        # Text with no CR is left as it was, its other types too.
        pb set 'richNtext' public.html; c=$(pb count)
        expect "macOS: no CR, nothing done" "$(is "$(js 'on\n')$(fix)" "res nocr,")"
        expect "macOS: no CR, the same copy, its other types kept" "$(is "$(pb count)/$(pb get public.html)" "$c/extra")"
        # A set that fails, or throws after the clear, puts the old text back
        # rather than leave it empty, and that copy is not reported again.
        for h in fail-set throw; do
            pb set 'oldRNtext'; c=$(pb count)
            expect "macOS: $h is refused, and not tried again" \
                "$(is "$(HATTER_PASTE_HOOK=$h js "on\nfix\t$c\non\n")" "cr $c,res refused,")"
            expect "macOS: $h puts the old text back" "$(is "$(bytes)" "$(want 'old\r\ntext')")"
        done
        # A copy made while the fix ran, after its first check: left alone.
        pb set 'oldRNtext'
        expect "macOS: a late copy is left as it was" "$(is "$(HATTER_PASTE_HOOK=late-copy fix)/$(pb get)" "res changed,/late")"
        # The forced failure is never heeded on the real clipboard: with no
        # private pasteboard the script must not look at it. Checked in the
        # script's text, since running it would touch the clipboard.
        expect "macOS: the test hooks need a private pasteboard" \
            "$(grep -q 'hook = (name.isNil() || h.isNil()) ? ""' <<<"$PASTE_JS" && echo y || echo n)"

        # --- the whole helper, from cmux's event to the clipboard ----------------
        # The real helper and the real osascript in a process of their own, so
        # what this test stubbed above is not in it. Events go in as cmux sends
        # them, and no call to cmux may stand between the switch and the rewrite.
        cat > "$work/run.sh" <<'RUN'
source "$1/hatter-lib.sh"
set +e
work=$1
eval "$(cat "$1/stub")"
( set -euo pipefail; paste_run "$1" )
echo "ended $?"
RUN
        { declare -f cmux have_cmux; declare -p calls map_fail map_mirrored; } > "$work/stub"
        rm -f "$work/events"; mkfifo "$work/events"
        now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000'; }
        send() { printf '%s\n' "$1" >&9; }
        event() { send '{"type":"event","name":"'"$1"'","window_id":"W1","workspace_id":"'"$2"'","payload":{'"${3:-}"'}}'; }
        until_cr_gone() { local i; for i in $(seq 60); do pb get | LC_ALL=C grep -q $'\r' || return 0; done; return 1; }
        until_logged() { local i; for i in $(seq 80); do grep -q "$1" "$work/run.log" && return 0; sleep 0.1; done; return 1; }
        rm -f "$history_f"; : > "$calls"
        /bin/bash "$work/run.sh" "$work" > "$work/run.log" 2>&1 &
        helper=$!
        exec 9> "$work/events"
        send '{"type":"ack"}'
        for i in $(seq 50); do [[ "$(asked rpc)" -lt 2 ]] || break; sleep 0.1; done
        sleep 0.5; : > "$calls"
        # In time: copied elsewhere, then the switch.
        pb set 'HUSHWODRNb'
        sleep 0.3
        expect "whole: with cmux in the background, the clipboard is left alone" "$(is "$(bytes)" "$(want 'HUSHWOD\r\nb')")"
        t=$(now_ms); event window.keyed WS-D
        expect "whole: the switch rewrites it" "$(until_cr_gone && echo y || echo n)"
        took=$(( $(now_ms) - t ))
        echo "     seen rewritten $took ms after the switch, the time to look included"
        expect "whole: soon enough to paste at once (1 s here, for a slow CI)" "$([[ "$took" -lt 1000 ]] && echo y || echo n)"
        expect "whole: with no call to cmux" "$(is "$(cat "$calls")" "")"
        expect "whole: logged as done, a few seconds on" "$(until_logged "made the clipboard's line endings LF for a paste into 'dev' (10 bytes before, 9 after)" && echo y || echo n)"
        # A copy made with cmux in front.
        pb set 'cRNd'
        expect "whole: a copy made with cmux in front is rewritten" "$(until_cr_gone && echo y || echo n)"
        # Too late: the workspace closes as the rewrite lands.
        event window.unkeyed WS-D; pb set 'eRNf'
        event window.keyed WS-D; event workspace.selected WS-W '"previous_workspace_id":"WS-D"'; event workspace.closed WS-D
        expect "whole: a close at that moment is logged as too late" "$(until_logged "too late for 'dev'" && echo y || echo n)"
        sleep 4
        expect "whole: and never as done: that is the two before" "$(is "$(grep -c "made the clipboard" "$work/run.log" | tr -d ' ')" 2)"
        expect "whole: neither the log nor the run record holds the text" \
            "$(is "$(cat "$history_f" "$work/run.log" | grep -c HUSHWOD | tr -d ' ')" "0")"
        # It ends with cmux's events, and leaves nothing running or behind.
        kids=$(pgrep -P "$(pgrep -P "$helper" | head -1)" 2>/dev/null | tr '\n' ' ')
        exec 9>&-
        until_logged '^ended' || true
        expect "whole: it ends with cmux's events" "$(is "$(grep '^ended' "$work/run.log")" "ended 4")"
        sleep 0.5; left=""
        for k in $kids; do ! kill -0 "$k" 2>/dev/null || left+="$(ps -o command= -p "$k" | head -1 | cut -c 1-80) "; done
        expect "whole: and its osascript with it" "$(is "${kids:+had some}/$left" "had some/")"
        expect "whole: its fifo is gone" "$([[ ! -e "$work/paste.in" ]] && echo y || echo n)"
        # Killed outright, the watcher or the helper itself: nothing is left. The
        # helper notices the first by itself, and the osascript the second.
        tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; tree "$c"; done; }
        alive() { local k; for k in $1; do ! kill -0 "$k" 2>/dev/null || echo "$k"; done; }
        until_dead() { local i; for i in $(seq 40); do [[ -n "$(alive "$1")" ]] || return 0; sleep 0.1; done; return 1; }
        for who in watcher helper; do
            /bin/bash "$work/run.sh" "$work" > "$work/run.log" 2>&1 &
            helper=$!
            exec 9> "$work/events"; send '{"type":"ack"}'; sleep 1
            kids=$(tree "$helper" | tr '\n' ' '); sub=${kids%% *}
            # cmux events ends at its next event, once nobody reads it.
            js_pids=$(for k in $kids; do [[ "$(ps -o comm= -p "$k" 2>/dev/null)" != *osascript ]] || echo "$k"; done)
            if [[ "$who" == watcher ]]; then kill -9 "$helper"; gone="$sub $js_pids"; else kill -9 "$sub"; gone=$js_pids; fi
            expect "whole: the $who killed outright leaves no osascript" \
                "$([[ -n "$js_pids" ]] && until_dead "$gone" && echo y || echo n)"
            exec 9>&-
            until_dead "$kids" || kill -9 $(alive "$kids") 2>/dev/null
            wait "$helper" 2>/dev/null
        done
        helper=""
    else
        echo "skip macOS: no pasteboard to test on here"
    fi
fi

[[ "$fails" == 0 ]] && echo "paste-guard: all passed" || { echo "paste-guard: $fails failed"; exit 1; }
