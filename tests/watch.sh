#!/usr/bin/env bash
# The watcher (#69) end to end against a stub cmux whose event stream is a
# script: event lines, plus "SLEEP n" and "TOUCH" (reinstall hatter) steps.
# HATTER_WATCH_DRY makes the watcher print what it would do; the healer and
# sync it calls have their own tests. Needs only bash and jq.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

mkdir -p "$work/bin" "$work/self"
cp "$here/../bin/hatter" "$work/self/hatter"
cat > "$work/bin/cmux" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  list-windows)
    if [[ -n "${STUB_REFUSE:-}" ]]; then echo "Error: ERROR: Authentication required" >&2; exit 1; fi
    echo '[]' ;;
  events)
    echo "events" >> "$STUB_CALLS"
    if [[ -n "${STUB_EVENTS_FAIL:-}" ]]; then echo "Error: boom" >&2; exit 1; fi
    if [[ -n "${STUB_EVENTS_HANG:-}" ]]; then exec sleep "$STUB_EVENTS_HANG"; fi
    while IFS= read -r l; do
      case "$l" in
        "SLEEP "*) sleep "${l#SLEEP }" ;;
        TOUCH)     sleep 1; touch "$STUB_SELF" ;;
        LOCK)      mkdir "$STUB_LOCK" ;;
        UNLOCK)    rmdir "$STUB_LOCK" ;;
        *)         printf '%s\n' "$l" ;;
      esac
    done < "$STUB_EVENTS" ;;
esac
exit 0
STUB
chmod +x "$work/bin/cmux"

ack='{"type":"ack","resume":{"gap":false}}'
ev() { printf '{"type":"event","name":"%s","workspace_id":"%s","surface_id":"%s","payload":{"origin":"%s"}}\n' "$@"; }
drag="$(ev surface.closed WS-A SF-1 detach)
$(ev surface.created WS-B SF-1 detach_attach)"

# watch <name> [VAR=value ...] < event script -> what the watcher printed,
# timestamps and the "watch:" prefix stripped
watch() {
    local name=$1 d="$work/$1"; shift
    mkdir -p "$d/config/hatter"
    local conf='{"version":3,"hats":{},"groups":{}}'
    [[ -z "${WATCH_CONF:-}" ]] || conf=$WATCH_CONF
    printf '%s\n' "$conf" > "$d/config/hatter/config.json"
    cat > "$d/events"
    : > "$d/calls"
    env XDG_CONFIG_HOME="$d/config" PATH="$work/bin:$PATH" STUB_EVENTS="$d/events" \
        STUB_SELF="$work/self/hatter" STUB_LOCK="$d/config/hatter/.lock" STUB_CALLS="$d/calls" \
        HATTER_WATCH_DRY=1 HATTER_WATCH_ONCE=1 HATTER_BOOT_TIME=1 HATTER_WAKE_TIME=1 "$@" \
        /bin/bash "$work/self/hatter" autosave watch 2>&1 </dev/null \
        | sed -E 's/^[0-9-]+ [0-9:]+ watch: //' || true
}

expect() {
    if [[ "$2" ]]; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "$3" | sed 's/^/    /'; fails=$((fails + 1)); fi
}

out=$(watch drag <<<"$ack
SLEEP 2
$drag
SLEEP 2")
expect "a (re)connect heals everything and syncs" "$(sed -n 2,3p <<<"$out" | tr '\n' ' ' | grep -qx 'heal all sync ' && echo y)" "$out"
expect "a drop heals just that tab, then syncs" \
    "$(sed -n 4,5p <<<"$out" | tr '\n' ' ' | grep -qx 'heal WS-B SF-1 sync ' && echo y)" "$out"

out=$(watch noise <<<"$ack
SLEEP 2
$(ev surface.selected WS-A SF-1 bonsplit_selection)
$(ev surface.focused WS-A SF-1 '')
not json at all
{\"type\":\"heartbeat\"}
$(ev agent.hook.Stop WS-A '' '')
{\"type\":\"event\",\"name\":null}
{\"type\":\"event\"}
[1,2]
SLEEP 2
$drag
SLEEP 2")
expect "focus, heartbeats, agent events and junk trigger nothing" \
    "$([[ "$(grep -cE '^(heal|sync)' <<<"$out")" == 4 ]] && echo y)" "$out"
expect "junk does not end the stream: a later drop is still healed" \
    "$(grep -q '^heal WS-B SF-1' <<<"$out" && echo y)" "$out"

out=$(watch burst <<<"$ack
SLEEP 2
$(ev workspace.created WS-C '' '')
$(ev surface.created WS-C SF-2 workspace_initial)
$(ev surface.closed WS-C SF-2 tab_close)
$(ev workspace.reordered WS-C '' '')
$(ev workspace.closed WS-C '' '')
SLEEP 2")
expect "a burst of layout events costs one sync" \
    "$([[ "$(grep -c '^sync' <<<"$out")" == 2 ]] && echo y)" "$out"

out=$(watch owed <<<"$ack
SLEEP 2
$drag")
expect "a drop just before the stream ends is still healed" "$(grep -q '^heal WS-B SF-1' <<<"$out" && echo y)" "$out"

out=$(watch nows <<<"$ack
SLEEP 2
$(ev surface.created '' SF-1 detach_attach)
SLEEP 2")
expect "a drop with no workspace heals everything rather than nothing" \
    "$([[ "$(grep -c '^heal all' <<<"$out")" == 2 ]] && echo y)" "$out"

out=$(watch refused STUB_REFUSE=1 </dev/null)
expect "a refused socket is reported as such" \
    "$(grep -q 'refused the control socket password; retrying' <<<"$out" && echo y)" "$out"

out=$(watch updated <<<"$ack
SLEEP 2
TOUCH
SLEEP 3
$drag
SLEEP 2")
expect "a reinstalled hatter makes the watcher stand down" \
    "$(grep -q 'hatter was updated; restarting' <<<"$out" && ! grep -q '^heal WS-B' <<<"$out" && echo y)" "$out"

# A hatter command holding the config lock is changing cmux: the sync waits for
# it, and is dropped (the timer has it) if the stream ends first.
out=$(watch locked <<<"$ack
SLEEP 2
LOCK
$(ev workspace.created WS-C '' '')
SLEEP 3
UNLOCK
SLEEP 2")
expect "a sync waits for a command's lock, then runs" \
    "$([[ "$(grep -c '^sync' <<<"$out")" == 2 ]] && echo y)" "$out"
out=$(watch locked-out <<<"$ack
SLEEP 2
LOCK
$(ev workspace.created WS-C '' '')
SLEEP 3")
expect "no sync while the lock is held" \
    "$([[ "$(grep -c '^sync' <<<"$out")" == 1 ]] && echo y)" "$out"

# A reorder of only workspaces hatter itself just moved between sibling
# windows is its own doing, and is not synced: a sync for it was how one move
# became a loop (#407). One of a workspace it did not move, or moved too long
# ago, still syncs, as does one that names no workspace (the burst above).
reord() { printf '{"type":"event","name":"workspace.reordered","workspace_id":"%s","payload":{"moved_workspace_ids":[%s]}}\n' "$1" "$2"; }
mkdir -p "$work/ownmove/config/hatter/autosave"
printf '%s WS-M\n%s WS-N\n%s WS-OLD\n' "$(date +%s)" "$(date +%s)" "$(( $(date +%s) - 300 ))" \
    > "$work/ownmove/config/hatter/autosave/self-moves"
out=$(watch ownmove <<<"$ack
SLEEP 2
$(reord ws-m '"ws-m","WS-N"')
SLEEP 2
$(reord WS-M '"WS-M","WS-X"')
SLEEP 2
$(reord WS-OLD '"WS-OLD"')
SLEEP 2")
expect "a reorder of hatter's own moves does not sync" \
    "$(grep -qx 'own move ws-m,WS-N' <<<"$out" && echo y)" "$out"
expect "  one that also moved another workspace does, as does one of an old move" \
    "$([[ "$(grep -c '^sync' <<<"$out")" == 3 ]] && echo y)" "$out"

# The event journal (#204): every frame but heartbeats, filed by the day the
# event happened; days past the limit are dropped when a stream opens.
j="$work/journal/config/hatter/autosave/events"
mkdir -p "$j"
echo old > "$j/2000-01-01.jsonl"
today=$(date -u +%Y-%m-%d)
echo kept > "$j/$today.jsonl"
echo kept > "$j/notes.jsonl"
out=$(watch journal <<<"$ack
SLEEP 2
{\"type\":\"event\",\"name\":\"workspace.closed\",\"workspace_id\":\"WS-J\",\"occurred_at\":\"2026-01-02T23:59:59.900Z\",\"payload\":{\"title\":\"dev-j\"}}
{\"type\":\"heartbeat\"}
{\"type\":\"event\",\"name\":\"workspace.created\",\"workspace_id\":\"WS-K\",\"occurred_at\":\"2026-01-03T00:00:00.100Z\"}
SLEEP 2")
expect "an event is journaled under the day it happened" \
    "$(grep -q '"WS-J"' "$j/2026-01-02.jsonl" && grep -q '"WS-K"' "$j/2026-01-03.jsonl" \
       && ! grep -q WS-K "$j/2026-01-02.jsonl" && echo y)" "$(ls -la "$j"; cat "$j"/2026-*.jsonl 2>&1)"
expect "  the ack is journaled, heartbeats are not" \
    "$(grep -q '"type":"ack"' "$j/$today.jsonl" && ! grep -rq heartbeat "$j" && echo y)" "$(cat "$j/$today.jsonl")"
expect "  and the watcher still acts on the stream" "$(grep -qx sync <<<"$out" && echo y)" "$out"
expect "a day past the limit is dropped; today, and a file not named by day, are kept" \
    "$([[ ! -e "$j/2000-01-01.jsonl" ]] && grep -q kept "$j/$today.jsonl" && [[ -e "$j/notes.jsonl" ]] && echo y)" "$(ls -la "$j")"
expect "the journal is kept out of git" "$(grep -qx '\*' "$j/.gitignore" && echo y)" "$(ls -la "$j")"

# Where a resumed stream picked up, and whether cmux had already lost events.
out=$(watch resumed <<<'{"type":"ack","replay_count":3,"resume":{"after_seq":120,"gap":false,"oldest_seq":100}}
SLEEP 2')
expect "a resume is logged with the event it picked up after" \
    "$(grep -qx 'the event stream resumed after event 120, replaying 3' <<<"$out" && echo y)" "$out"
out=$(watch resumed-gap <<<'{"type":"ack","replay_count":40,"resume":{"after_seq":120,"gap":true,"oldest_seq":500,"gap_reason":"requested sequence is older than the retained in-memory event log"}}
SLEEP 2')
expect "a resume past what cmux kept says events were not seen, and why" \
    "$(grep -qx 'the event stream resumed after event 120, but cmux had kept events only from 500 on (requested sequence is older than the retained in-memory event log); whatever happened in between was not seen. Replaying 40' <<<"$out" && echo y)" "$out"
out=$(watch fresh <<<"$ack
SLEEP 2")
expect "a stream with no cursor to resume from logs no resume" \
    "$(! grep -q 'resumed' <<<"$out" && grep -q '^heal all' <<<"$out" && echo y)" "$out"

# A stream that fails at once backs off and says so once. Not HATTER_WATCH_ONCE:
# this is the retry loop, stopped after 9 seconds. (Not with an alarm: bash
# handles SIGALRM itself.)
d="$work/failing"; mkdir -p "$d/config/hatter"; : > "$d/calls"
echo '{"version":3,"hats":{},"groups":{}}' > "$d/config/hatter/config.json"
env XDG_CONFIG_HOME="$d/config" PATH="$work/bin:$PATH" STUB_CALLS="$d/calls" STUB_EVENTS_FAIL=1 \
    HATTER_WATCH_DRY=1 /bin/bash "$work/self/hatter" autosave watch > "$d/out" 2>&1 </dev/null &
wpid=$!
sleep 9
kill -TERM "$wpid" 2>/dev/null || true
wait "$wpid" 2>/dev/null || true
out=$(cat "$d/out")
expect "a failing stream is reported once" \
    "$([[ "$(grep -c 'event stream ended: Error: boom' <<<"$out")" == 1 ]] && echo y)" "$out"
expect "a failing stream backs off (at most 2 tries in 9s)" \
    "$([[ "$(grep -c '^events' "$d/calls")" -le 2 ]] && echo y)" "$(cat "$d/calls")"

# Killed, the watcher takes its stream and fifo with it.
# The stream is a sleep of a length only this run uses, so nothing else matches.
hang="100.$$"
d="$work/killed"; mkdir -p "$d/config/hatter" "$d/tmp"; : > "$d/calls"
echo '{"version":3,"hats":{},"groups":{}}' > "$d/config/hatter/config.json"
env XDG_CONFIG_HOME="$d/config" PATH="$work/bin:$PATH" STUB_CALLS="$d/calls" STUB_EVENTS_HANG="$hang" \
    TMPDIR="$d/tmp" HATTER_WATCH_DRY=1 /bin/bash "$work/self/hatter" autosave watch \
    > "$d/out" 2>&1 </dev/null &
wpid=$!
sleep 3
kill -TERM "$wpid" 2>/dev/null || true
wait "$wpid" 2>/dev/null || true
sleep 1
left=$(pgrep -f "sleep $hang" || true)
expect "a killed watcher leaves no stream running" "$([[ -z "$left" ]] && echo y)" "left: $left"
expect "a killed watcher leaves no fifo behind" \
    "$([[ -z "$(ls -A "$d/tmp")" ]] && echo y)" "$(ls -la "$d/tmp")"
[[ -z "$left" ]] || kill $left 2>/dev/null || true

# cmux's New Workspace (#339): a "Terminal N" with no custom title, in a window
# that had others, is noted for the new-workspace check; anything else that
# is created only syncs.
made() { printf '{"type":"event","name":"workspace.created","workspace_id":"%s","payload":{"title":"%s","custom_title":%s,"tab_count":%s}}\n' "$@"; }
out=$(watch created <<<"$ack
SLEEP 2
$(made WS-N 'Terminal 4' null 4)
SLEEP 2
$(made WS-1 'Terminal 1' null 1)
$(made WS-T dev-api null 4)
$(made WS-C 'Terminal 5' '"notes"' 4)
SLEEP 2")
expect "a new Terminal N workspace is noted, and syncs" \
    "$(sed -n 4,5p <<<"$out" | tr '\n' ' ' | grep -qx 'noted WS-N (Terminal 4) sync ' && echo y)" "$out"
expect "a window's first, a mirror and a renamed one are not noted" \
    "$(grep -c '^noted' <<<"$out" | grep -qx 1 && echo y)" "$out"

out=$(watch created-odd <<<"$ack
SLEEP 2
{\"type\":\"event\",\"name\":\"workspace.created\",\"workspace_id\":\"WS-P\"}
SLEEP 2
{\"type\":\"event\",\"name\":\"workspace.created\",\"workspace_id\":\"WS-O\",\"occurred_at\":\"2020-01-01T00:00:00.000Z\",\"payload\":{\"title\":\"Terminal 4\",\"custom_title\":null,\"tab_count\":4}}
SLEEP 2")
expect "a created event with no payload still syncs" \
    "$(sed -n 4p <<<"$out" | grep -qx 'sync' && echo y)" "$out"
expect "a replayed old Terminal N is not noted" \
    "$(grep -q '^noted' <<<"$out" || echo y)" "$out"

# Refresh on leave (#410): leaving a tab, workspace or window, or cmux, has
# the queue snapshot read again soon after, and once more a little later.
# The delays are shortened here: 1 and 3 seconds.
q=(HATTER_WATCH_QUEUE_AFTER=1 HATTER_WATCH_QUEUE_AGAIN=3)
win() { printf '{"type":"event","name":"%s","window_id":"%s"%s}\n' "$1" "$2" "${3:-}"; }
for e in "$(ev surface.focused WS-A SF-1 bonsplit_selection)" \
         "$(ev workspace.selected WS-A '' '')" \
         "$(win window.focused W-1)" \
         "$(win window.unkeyed W-1)" \
         "$(win window.focused W-2 ",\"occurred_at\":\"$(date -u +%Y-%m-%dT%H:%M:%S).123Z\"")"; do
    name=$(jq -r '.name + (if .occurred_at then " (stamped now)" else "" end)' <<<"$e")
    out=$(watch "left-$name" "${q[@]}" <<<"$ack
SLEEP 2
$e
SLEEP 5")
    expect "leaving by $name refreshes the queue, then again" \
        "$([[ "$(grep -c '^queue refresh' <<<"$out")" == 2 ]] && echo y)" "$out"
done

out=$(watch left-burst "${q[@]}" <<<"$ack
SLEEP 2
$(ev surface.focused WS-A SF-1 '')
$(ev surface.focused WS-A SF-2 '')
$(ev workspace.selected WS-B '' '')
$(ev surface.focused WS-B SF-3 '')
SLEEP 5")
expect "clicking through tabs settles into one pair of refreshes" \
    "$([[ "$(grep -c '^queue refresh' <<<"$out")" == 2 ]] && echo y)" "$out"

# Leaves every second for 4 seconds: the first refresh (1s) is not pushed
# back past the first leave, so it comes while the cycling goes on.
out=$(watch left-cycle "${q[@]}" HATTER_WATCH_QUEUE_AFTER=2 <<<"$ack
SLEEP 2
$(ev surface.focused WS-A SF-1 '')
SLEEP 0.9
$(ev surface.focused WS-A SF-2 '')
SLEEP 0.9
$(ev surface.focused WS-A SF-1 '')
SLEEP 0.9
$(ev surface.focused WS-A SF-2 '')
SLEEP 0.9
$(ev surface.focused WS-A SF-1 '')
SLEEP 0.5")
expect "cycling through tabs without a pause still refreshes" \
    "$(grep -q '^queue refresh' <<<"$out" && echo y)" "$out"

out=$(watch left-none "${q[@]}" <<<"$ack
SLEEP 2
{\"type\":\"event\",\"name\":\"surface.focused\",\"workspace_id\":\"WS-A\",\"surface_id\":\"SF-1\",\"occurred_at\":\"2020-01-01T00:00:00.000Z\"}
{\"type\":\"event\",\"name\":\"workspace.selected\",\"workspace_id\":\"WS-A\",\"occurred_at\":\"2020-01-01T00:00:00.000Z\"}
$(win window.unkeyed W-1 ',"occurred_at":"2020-01-01T00:00:00.000Z"')
$(win window.keyed W-1)
$(ev surface.created WS-C SF-2 workspace_initial)
SLEEP 5")
expect "a replayed focus, a window gaining the keyboard and layout events refresh nothing" \
    "$(grep -q '^queue refresh' <<<"$out" || echo y)" "$out"

out=$(WATCH_CONF='{"version":3,"hats":{},"groups":{},"prefs":{"next_queue":"off"}}' \
      watch left-off "${q[@]}" <<<"$ack
SLEEP 2
$(ev surface.focused WS-A SF-1 '')
SLEEP 5")
expect "with the queue turned off, leaving refreshes nothing" \
    "$(grep -q '^queue refresh' <<<"$out" || echo y)" "$out"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
