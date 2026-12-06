#!/usr/bin/env bash
# hatter autosave status --json (#216): the timer's and the watcher's health
# for the desktop app, against a stub launchctl. Healthy; a timer that has
# not run for longer than AUTOSAVE_STALE; one never run; a watcher loaded
# but not running; neither installed; a failed sync and backup. Each problem
# names the command that fixes it, and a healthy setup has none.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export HOME="$work/home"
auto="$HOME/.config/hatter/autosave"
mkdir -p "$auto" "$work/bin"
printf '{"version": 3, "hats": {}, "groups": {}}\n' > "$HOME/.config/hatter/config.json"

# launchctl print answers for what $STUB_LOADED names (timer, watch) and
# gives the watcher a pid when $STUB_PID is set.
cat > "$work/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
[ "$1" = print ] || exit 0
case "$2" in
    */org.hatter.autosave) [[ " $STUB_LOADED " == *" timer "* ]] || exit 113; echo "state = not running" ;;
    */org.hatter.watch) [[ " $STUB_LOADED " == *" watch "* ]] || exit 113
        [ -z "${STUB_PID:-}" ] || printf '\tpid = %s\n' "$STUB_PID" ;;
    *) exit 113 ;;
esac
EOF
chmod +x "$work/bin/launchctl"
h() { PATH="$work/bin:$PATH" "$root/bin/hatter" "$@"; }
now=$(date +%s)

# Healthy: both loaded, the watcher running, the timer ran 30s ago, a sync ok.
date +%s > "$auto/last-run"; echo $((now - 30)) > "$auto/last-run"
printf 'ok\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$auto/sync-state"
touch "$auto/watch.seq"
printf '{"time":"2026-01-01T00:00:00Z","source":"watch","kind":"closed","outcome":"ended","workspace":"dev-a","reason":"gone"}\n' > "$auto/history.jsonl"
js=$(STUB_LOADED="timer watch" STUB_PID=4242 h autosave status --json)
jq -e '.schema == 1 and (.generated | type) == "number"' <<<"$js" >/dev/null || fail "not a schema 1 document: $js"
jq -e '.timer.installed and (.timer.stale | not) and .timer.interval == 60 and (.timer.last_run | type) == "number"' <<<"$js" >/dev/null || fail "healthy timer: $js"
jq -e '.watcher.installed and .watcher.running and .watcher.pid == 4242 and (.watcher.last_event | type) == "number"' <<<"$js" >/dev/null || fail "healthy watcher: $js"
jq -e '.watcher.last_action.kind == "closed" and .watcher.last_action.workspace == "dev-a"' <<<"$js" >/dev/null || fail "last action: $js"
jq -e '.sync.state == "ok" and (.sync.at | type) == "number" and .sync.error == null' <<<"$js" >/dev/null || fail "sync: $js"
jq -e '.problems == []' <<<"$js" >/dev/null || fail "healthy has problems: $js"

# Stale: the timer last ran 20 minutes ago.
echo $((now - 1200)) > "$auto/last-run"
js=$(STUB_LOADED="timer watch" STUB_PID=4242 h autosave status --json)
jq -e '.timer.stale and ([.problems[].id] == ["timer.stale"]) and .problems[0].fix == "hatter autosave install"
       and (.problems[0].what | test("20 minutes"))' <<<"$js" >/dev/null || fail "stale timer: $js"
# Just inside the limit is not stale.
echo $((now - 240)) > "$auto/last-run"
jq -e '(.timer.stale | not) and .problems == []' <<<"$(STUB_LOADED="timer watch" STUB_PID=1 h autosave status --json)" >/dev/null \
    || fail "4 minutes counted as stale"
# Loaded but never run.
rm -f "$auto/last-run"
jq -e '.timer.stale and .timer.last_run == null and (.problems[0].what | test("has not run yet"))' \
    <<<"$(STUB_LOADED="timer watch" STUB_PID=1 h autosave status --json)" >/dev/null || fail "never run"
echo "$now" > "$auto/last-run"

# A watcher loaded but not running.
js=$(STUB_LOADED="timer watch" h autosave status --json)
jq -e '.watcher.installed and (.watcher.running | not) and .watcher.pid == null
       and [.problems[] | .id + " " + .fix] == ["watcher.stopped hatter autosave install"]' <<<"$js" >/dev/null || fail "stopped watcher: $js"

# Neither installed: two problems, and the timer is not called stale.
js=$(STUB_LOADED="" h autosave status --json)
jq -e '(.timer.installed | not) and (.timer.stale | not) and (.watcher.installed | not)
       and [.problems[].id] == ["timer.missing", "watcher.missing"]
       and all(.problems[]; .fix == "hatter autosave install")' <<<"$js" >/dev/null || fail "not installed: $js"

# A failed sync and a failed backup, each with its own fix.
printf 'failed\n%s\ncmux is not answering\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$auto/sync-state"
printf 'failed\n%s\n%s\nremote rejected\n' "$now" "$(date '+%Y-%m-%d %H:%M:%S')" > "$auto/backup-state"
js=$(STUB_LOADED="timer watch" STUB_PID=1 h autosave status --json)
jq -e '.sync.error == "cmux is not answering" and .backup.state == "failed" and .backup.detail == "remote rejected"
       and [.problems[] | .id + " " + .fix] == ["sync.failed hatter sync", "backup.failed hatter backup"]' <<<"$js" >/dev/null \
    || fail "failed sync and backup: $js"

# The text form is unchanged, and refuses an argument it does not know.
txt=$(STUB_LOADED="timer watch" STUB_PID=1 h autosave status 2>&1)
grep -q 'Watcher: running (pid 1)' <<<"$txt" || fail "text status: $txt"
if h autosave status --jsn >/dev/null 2>&1; then fail "an unknown argument was taken"; fi

echo ok
