#!/usr/bin/env bash
# The waiting-for-input flag (#138), exactly as provision writes it.
#
#   - hat-attn, against a real tmux on a private socket: each hook event sets or
#     clears @hatter-waiting and writes an OSC 9 notification into the pane
#     (caught with pipe-pane), or stays quiet - for idle_prompt, any tool but
#     AskUserQuestion, a snoozed tab, and an agent run by another agent. A
#     Stop sets the flag but rings only when its last message ends in a
#     question (#246, #249).
#   - the hatter skill (#137): written for Claude Code and Codex where each is,
#     rewritten each run, and someone's own SKILL.md left alone
#   - the settings wiring: provision adds hat-attn to Claude's settings.json and
#     Codex's hooks.json next to what is there, once, however often it runs.
#
# Needs bash, jq and tmux; the tmux half is skipped without tmux.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "skip: no jq here for hat-attn"; exit 0; }
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
k="hatter-test-attn-$$"
cleanup() { tmux -L "$k" kill-server 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

sed -n "/<<'HATATTN'\$/,/^HATATTN\$/p" "$root/bin/hatter" | sed '1d;$d' > "$work/hat-attn"
chmod +x "$work/hat-attn"
grep -q '^# hat-attn' "$work/hat-attn" || fail "could not extract hat-attn from bin/hatter"

# Outside tmux it does nothing, and says nothing on stdout (the hook channel).
out=$(printf '{"hook_event_name":"Stop"}' | env -u TMUX -u TMUX_PANE "$work/hat-attn") \
    || fail "hat-attn outside tmux exited non-zero"
[[ -z "$out" ]] || fail "hat-attn wrote to stdout: $out"
# ... except to answer a /snooze, which outside tmux cannot run but must not
# reach the model either (#375). Any other prompt passes as before.
out=$(printf '%s' '{"hook_event_name":"UserPromptSubmit","prompt":"/snooze 4h"}' | env -u TMUX -u TMUX_PANE "$work/hat-attn") \
    || fail "hat-attn outside tmux exited non-zero on /snooze"
[[ "$(printf '%s' "$out" | jq -r .decision)" == block && "$out" == *"not in a tab hatter manages"* ]] \
    || fail "/snooze outside tmux: '$out'"
out=$(printf '%s' '{"hook_event_name":"UserPromptSubmit","prompt":"go"}' | env -u TMUX -u TMUX_PANE "$work/hat-attn")
[[ -z "$out" ]] || fail "a plain prompt outside tmux got: $out"

# --- hat-attn against a real tmux --------------------------------------------
if command -v tmux >/dev/null 2>&1; then
    tmux -L "$k" -f /dev/null new-session -d -s s -n "my tab" -x 100 -y 30
    sock="$(tmux -L "$k" display-message -p '#{socket_path}'),1,0"
    pane=$(tmux -L "$k" list-panes -t '=s:0' -F '#{pane_id}')
    tmux -L "$k" pipe-pane -O -t "$pane" "cat >> '$work/out'"
    waiting() { tmux -L "$k" show-options -wqv -t "$pane" @hatter-waiting; }

    # The agent a hook runs under: a process named claude. A second one above it
    # makes the inner one nested. Symlinks, so `ps` reports the name we chose.
    mkdir -p "$work/a" "$work/b"
    ln -s "$(command -v bash)" "$work/a/claude"
    ln -s "$(command -v bash)" "$work/b/claude"
    # Hooks run from the tmux server, as an agent's do: whatever runs this test
    # (an agent, say) must not be an ancestor, or every hook would look nested.
    # inner: hat-attn as a hook of the claude running it. outer: a claude that
    # runs a claude. run: the entry point, called from the tmux server.
    printf '%s\n' '"$HAT" < "$F"; :' > "$work/inner"
    printf '%s\n' '"$A" "$INNER"; :' > "$work/outer"
    cat > "$work/run" <<RUN
#!/bin/sh
export TMUX="$sock" TMUX_PANE="$pane" HAT="$work/hat-attn" F="\$1"
export HOME="$work/hh"
export A="$work/a/claude" INNER="$work/inner"
if [ "\${2:-}" = nested ]; then "$work/b/claude" "$work/outer"
else "$work/a/claude" "$work/inner"; fi > "$work/stdout"
RUN
    chmod +x "$work/run"
    n=0
    hook() {  # hook <json> [nested]
        n=$((n + 1)); printf '%s' "$1" > "$work/p$n"
        tmux -L "$k" run-shell "'$work/run' '$work/p$n' ${2:-}"
        cat "$work/stdout"
    }
    nested_hook() { hook "$1" nested >/dev/null; }
    osc_count() { { grep -o $'\033\\]9;[^\007]*\007' "$work/out" 2>/dev/null || true; } | wc -l | tr -d ' '; }
    last_osc() { grep -o $'\033\\]9;[^\007]*' "$work/out" | tail -n 1 | sed $'s/^\033\\]9;//'; }
    settle() { sleep 0.3; }

    # A turn that ended is flagged for hatter ps but not rung: the agent is
    # not blocked on anyone (#246).
    out=$(hook '{"hook_event_name":"Stop","session_id":"x"}'); settle
    [[ -z "$out" ]] || fail "Stop wrote to stdout: $out"
    [[ "$(waiting)" == done ]] || fail "Stop: @hatter-waiting is '$(waiting)', want done"
    [[ "$(osc_count)" == 0 ]] || fail "Stop: $(osc_count) OSC 9 notifications, want none"

    hook '{"hook_event_name":"UserPromptSubmit","prompt":"go"}'; settle
    [[ -z "$(waiting)" ]] || fail "UserPromptSubmit left @hatter-waiting as '$(waiting)'"
    [[ "$(osc_count)" == 0 ]] || fail "UserPromptSubmit sent a notification"

    # A blocked agent does ring.
    hook '{"hook_event_name":"Notification","notification_type":"permission_prompt","message":"needs Bash"}'; settle
    [[ "$(waiting)" == approval ]] || fail "permission_prompt: @hatter-waiting is '$(waiting)'"
    # When it was set, for ps to tell a flag that outlived its dialog (#434).
    at=$(tmux -L "$k" show-options -wqv -t "$pane" @hatter-waiting-at)
    [[ "$at" =~ ^[0-9]+$ ]] && (( at >= $(date +%s) - 60 )) || fail "permission_prompt: @hatter-waiting-at is '$at', want now"
    [[ "$(osc_count)" == 1 ]] || fail "permission_prompt: $(osc_count) OSC 9 notifications, want 1"
    [[ "$(last_osc)" == "Needs approval in my tab" ]] || fail "permission_prompt: text is '$(last_osc)'"

    hook '{"hook_event_name":"PermissionRequest","tool_name":"Bash","turn_id":"t"}'; settle
    [[ "$(osc_count)" == 2 ]] || fail "Codex PermissionRequest: no notification"

    # idle_prompt repeats a Stop; it must not notify either.
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Notification","notification_type":"idle_prompt"}'; settle
    [[ -z "$(waiting)" && "$(osc_count)" == 2 ]] || fail "idle_prompt notified"

    # PreToolUse has no notification_type: an empty middle field must not shift
    # the tool name. Only AskUserQuestion counts.
    hook '{"hook_event_name":"PreToolUse","tool_name":"Bash"}'; settle
    [[ -z "$(waiting)" && "$(osc_count)" == 2 ]] || fail "PreToolUse Bash notified"
    hook '{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}'; settle
    [[ "$(waiting)" == question ]] || fail "AskUserQuestion: @hatter-waiting is '$(waiting)'"
    [[ "$(osc_count)" == 3 ]] || fail "AskUserQuestion: $(osc_count) OSC 9 notifications, want 3"
    [[ "$(last_osc)" == "Has a question in my tab" ]] || fail "AskUserQuestion: text is '$(last_osc)'"

    # A Stop after a ring adds none.
    hook '{"hook_event_name":"Stop"}'; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 3 ]] || fail "Stop after a question: waiting='$(waiting)', $(osc_count) notifications"

    # A Stop whose last message ends in a question rings (#249): from the
    # payload, past markdown and quotes, and from the transcript when the
    # payload has no last message. A question mid-message does not count.
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","last_assistant_message":"Done. Is that what you wanted?\n"}'; settle
    [[ "$(waiting)" == question && "$(osc_count)" == 4 ]] || fail "Stop with a question: waiting='$(waiting)', $(osc_count) notifications"
    [[ "$(last_osc)" == "Has a question in my tab" ]] || fail "Stop with a question: text is '$(last_osc)'"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","last_assistant_message":"Ready.\n\n**Should I merge it?**  "}'; settle
    [[ "$(waiting)" == question && "$(osc_count)" == 5 ]] || fail "Stop with a bold question: waiting='$(waiting)', $(osc_count) notifications"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","last_assistant_message":"Why did it fail? A stale lock. Fixed."}'; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 5 ]] || fail "Stop with a mid-message question: waiting='$(waiting)', $(osc_count) notifications"
    # Transcript fallback: the last assistant text wins over earlier ones and
    # over a later tool-only entry; a broken line is skipped.
    {
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Earlier, ok?"}]}}'
        echo '{"type":"user","message":{"content":"yes"}}'
        echo 'not json'
        echo '{"type":"assistant","message":"a string, not an object"}'
        echo '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"Want me to open the PR?"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}'
    } > "$work/t-question.jsonl"
    {
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Should I?"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Merged."}]}}'
    } > "$work/t-done.jsonl"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook "{\"hook_event_name\":\"Stop\",\"transcript_path\":\"$work/t-question.jsonl\"}"; settle
    [[ "$(waiting)" == question && "$(osc_count)" == 6 ]] || fail "Stop, transcript question: waiting='$(waiting)', $(osc_count) notifications"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook "{\"hook_event_name\":\"Stop\",\"transcript_path\":\"$work/t-done.jsonl\"}"; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 6 ]] || fail "Stop, transcript statement: waiting='$(waiting)', $(osc_count) notifications"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","transcript_path":"/nonexistent/t.jsonl"}'; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 6 ]] || fail "Stop, missing transcript: waiting='$(waiting)', $(osc_count) notifications"

    # A Stop with a line that starts with a configured marker rings even with
    # no "?" (#251), also when more text follows that line (#257); the marker
    # in the middle of a line, or no markers file, does not. Each case is also run the other way, so the test takes both
    # sides of the new branch.
    mkdir -p "$work/hh/.local/state/hatter"; mf="$work/hh/.local/state/hatter/attn-markers"
    marked='{"hook_event_name":"Stop","last_assistant_message":"Done.\n\n  > \u25a0 Over to you: pick a palette.\n\n"}'
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook "$marked"; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 6 ]] || fail "marker, no markers file: waiting='$(waiting)', $(osc_count) notifications"
    printf '%s\n' 'Your turn:' '' '■ Over to you' > "$mf"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook "$marked"; settle
    [[ "$(waiting)" == question && "$(osc_count)" == 7 ]] || fail "marker on the last line: waiting='$(waiting)', $(osc_count) notifications"
    [[ "$(last_osc)" == "Has a question in my tab" ]] || fail "marker on the last line: text is '$(last_osc)'"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","last_assistant_message":"Summary.\n\n- **Your turn:** keep it or drop it.\n\nSide note: issue 9 looks done. I can close it, or start the next plan."}'; settle
    [[ "$(waiting)" == question && "$(osc_count)" == 8 ]] || fail "marker line with text after it: waiting='$(waiting)', $(osc_count) notifications"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook '{"hook_event_name":"Stop","last_assistant_message":"The docs now say Your turn: in the footer.\nNow merged."}'; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 8 ]] || fail "marker mid-line: waiting='$(waiting)', $(osc_count) notifications"
    hook '{"hook_event_name":"UserPromptSubmit"}'
    hook "{\"hook_event_name\":\"Stop\",\"transcript_path\":\"$work/t-done.jsonl\"}"; settle
    [[ "$(waiting)" == done && "$(osc_count)" == 8 ]] || fail "markers set, plain statement: waiting='$(waiting)', $(osc_count) notifications"
    rm -f "$mf"

    # An agent run by an agent stays quiet, flag and all.
    hook '{"hook_event_name":"UserPromptSubmit"}'
    nested_hook '{"hook_event_name":"Notification","notification_type":"permission_prompt"}'; settle
    [[ -z "$(waiting)" && "$(osc_count)" == 8 ]] || fail "a nested agent's prompt notified (waiting='$(waiting)')"

    # @hatter-working (#288): the time the turn opened, set by UserPromptSubmit
    # and cleared by Stop. A wait on the human keeps the turn open (the
    # watcher tells quiet from busy). A nested agent neither opens nor ends it.
    working() { tmux -L "$k" show-options -wqv -t "$pane" @hatter-working; }
    hook '{"hook_event_name":"Stop"}'; settle
    [[ -z "$(working)" ]] || fail "Stop left @hatter-working as '$(working)'"
    nested_hook '{"hook_event_name":"UserPromptSubmit"}'; settle
    [[ -z "$(working)" ]] || fail "a nested agent's prompt opened the turn: '$(working)'"
    hook '{"hook_event_name":"UserPromptSubmit"}'; settle
    [[ "$(working)" =~ ^[0-9]+$ ]] || fail "UserPromptSubmit: @hatter-working is '$(working)', want a time"
    hook '{"hook_event_name":"Notification","notification_type":"permission_prompt"}'; settle
    [[ -n "$(working)" ]] || fail "a permission prompt ended the turn"
    nested_hook '{"hook_event_name":"Stop"}'; settle
    [[ -n "$(working)" ]] || fail "a nested agent's Stop ended the outer turn"
    hook '{"hook_event_name":"Stop"}'; settle
    [[ -z "$(working)" ]] || fail "Stop after a prompt left @hatter-working as '$(working)'"

    # A snoozed tab's wake (#322): hat-snooze sets woken and @hatter-woke-at;
    # the agent's next event replaces the flag and drops the time, and the
    # human's next prompt clears both.
    woke() { tmux -L "$k" show-options -wqv -t "$pane" @hatter-woke-at; }
    tmux -L "$k" set-option -w -t "$pane" @hatter-waiting woken
    tmux -L "$k" set-option -w -t "$pane" @hatter-woke-at 1000
    hook '{"hook_event_name":"UserPromptSubmit"}'; settle
    [[ -z "$(waiting)$(woke)" ]] || fail "UserPromptSubmit left woken: '$(waiting)' '$(woke)'"
    tmux -L "$k" set-option -w -t "$pane" @hatter-waiting woken
    tmux -L "$k" set-option -w -t "$pane" @hatter-woke-at 1000
    # A plain Stop: sets the flag without ringing, so the counts below hold.
    hook '{"hook_event_name":"Stop"}'; settle
    [[ "$(waiting)" == done && -z "$(woke)" ]] || fail "a Stop after a wake: '$(waiting)' '$(woke)'"
    # Untouched by an event that sets nothing.
    tmux -L "$k" set-option -w -t "$pane" @hatter-waiting woken
    tmux -L "$k" set-option -w -t "$pane" @hatter-woke-at 1000
    hook '{"hook_event_name":"Notification","notification_type":"idle_prompt"}'; settle
    [[ "$(waiting)" == woken && "$(woke)" == 1000 ]] || fail "idle_prompt cleared a wake: '$(waiting)' '$(woke)'"
    hook '{"hook_event_name":"UserPromptSubmit"}'; settle
    hook '{"hook_event_name":"Stop"}'; settle

    # A snoozed tab keeps the flag but is not announced.
    tmux -L "$k" set-option -w -t "$pane" @hatter-snooze-until 9999999999
    hook '{"hook_event_name":"Notification","notification_type":"permission_prompt"}'; settle
    [[ "$(waiting)" == approval ]] || fail "snoozed: @hatter-waiting is '$(waiting)'"
    [[ "$(osc_count)" == 9 ]] || fail "a snoozed tab was announced"
    tmux -L "$k" set-option -wu -t "$pane" @hatter-snooze-until

    # Control bytes in a tab name cannot end the notification early.
    tmux -L "$k" rename-window -t "$pane" $'evil\007name'
    hook '{"hook_event_name":"Notification","notification_type":"permission_prompt"}'; settle
    # (tmux itself prints a BEL in a name as the text \a; hat-attn strips any
    # control byte that gets past that.) The text arrives whole.
    t=$(last_osc)
    [[ "$t" == "Needs approval in evil"*name ]] || fail "the notification was cut short: '$t'"
    [[ "$t" != *[[:cntrl:]]* ]] || fail "a control byte reached the notification: '$t'"

    # /snooze with no model turn (#371): hat-attn runs hat-snooze and blocks
    # the prompt, its answer the one JSON line on stdout. Each pass-through
    # case is checked too: those must reach the model as before.
    hs="$work/hh/.local/bin/hat-snooze" hslog="$work/hs.log"
    reason() { printf '%s' "$1" | jq -r 'select(.decision == "block") | .reason' 2>/dev/null; }
    ups() {  # ups <prompt> [nested]: a UserPromptSubmit carrying <prompt>
        hook "$(jq -nc --arg p "$1" '{hook_event_name: "UserPromptSubmit", prompt: $p}')" ${2:-}
    }
    # No hat-snooze on the box: still answered, never the model (#375).
    hook '{"hook_event_name":"Stop"}' >/dev/null
    out=$(ups '/snooze 4h'); settle
    [[ "$(reason "$out")" == "No hat-snooze on this server"* ]] || fail "/snooze with no hat-snooze: '$out'"
    [[ -z "$(working)" ]] || fail "/snooze with no hat-snooze opened a turn"

    mkdir -p "${hs%/*}"
    cat > "$hs" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$hslog"
[ -e "$work/hs-fail" ] && { echo "hat-snooze: cannot read 'blue'" >&2; exit 1; }
echo "hat-snooze: 'my tab' snoozed until later"
STUB
    chmod +x "$hs"
    snoozes() { cat "$hslog" 2>/dev/null; }

    tmux -L "$k" set-option -w -t "$pane" @hatter-waiting question
    out=$(ups '/snooze 4h'); settle
    [[ "$(reason "$out")" == "hat-snooze: 'my tab' snoozed until later" ]] || fail "/snooze 4h: stdout is '$out'"
    [[ "$(snoozes)" == "snooze -- 4h" ]] || fail "/snooze 4h ran: '$(snoozes)'"
    [[ -z "$(working)" ]] || fail "/snooze 4h opened a turn no Stop will close: '$(working)'"
    [[ "$(waiting)" == done ]] || fail "/snooze 4h: @hatter-waiting is '$(waiting)', want done"
    rm -f "$hslog"

    # Extra spaces and a trailing newline are fine; words go to hat-snooze as
    # words, never through a shell (no glob, no command substitution).
    out=$(ups $'  /hatter snooze  fri   9am \n'); settle
    [[ -n "$(reason "$out")" && "$(snoozes)" == "snooze -- fri 9am" ]] || fail "/hatter snooze fri 9am ran: '$(snoozes)' ($out)"
    rm -f "$hslog"
    out=$(ups '/snooze * $(touch '"$work"'/pwned) -t x'); settle
    [[ -n "$(reason "$out")" && ! -e "$work/pwned" ]] || fail "/snooze with shell characters: '$out'"
    [[ "$(snoozes)" == "snooze -- * \$(touch $work/pwned) -t x" ]] || fail "/snooze with shell characters ran: '$(snoozes)'"
    rm -f "$hslog"

    for p in '/snooze list' '/hatter list'; do
        out=$(ups "$p"); settle
        [[ -n "$(reason "$out")" && "$(snoozes)" == "list --text" ]] || fail "$p ran: '$(snoozes)' ($out)"
        rm -f "$hslog"
    done

    # Bare /snooze: say what to type, run nothing.
    out=$(ups '/snooze'); settle
    [[ "$(reason "$out")" == "Say when."* && -z "$(snoozes)" ]] || fail "bare /snooze: '$out', ran '$(snoozes)'"

    # hat-snooze says no: still blocked (a model would only repeat it), with
    # its message.
    touch "$work/hs-fail"
    out=$(ups '/snooze blue'); settle
    [[ "$(reason "$out")" == "hat-snooze: cannot read 'blue'" ]] || fail "failing hat-snooze: '$out'"
    rm -f "$work/hs-fail" "$hslog"
    # One that dies silently is named as failing, not as fine.
    cp "$hs" "$work/hs-real"; printf '#!/bin/sh\nexit 3\n' > "$hs"
    out=$(ups '/snooze 4h'); settle
    [[ "$(reason "$out")" == "hat-snooze failed (exit 3) and said nothing" ]] || fail "silent failing hat-snooze: '$out'"
    cp "$work/hs-real" "$hs"

    # A /snooze or /hatter that cannot run is answered with what is wrong,
    # and nothing runs: no turn, no transcript sent (#375). The tab's state
    # is left alone.
    tmux -L "$k" set-option -w -t "$pane" @hatter-waiting question
    for c in $'/snooze 4h\nthen fix the test|/snooze takes one line' \
             '/hatter continue at 5|/hatter knows snooze <when> and list, not '"'continue'" \
             '/hatter snoze 4h|/hatter knows snooze <when> and list, not '"'snoze'" \
             '/hatter list all|/hatter list takes nothing after it' \
             '/hatter|/hatter snooze <when> or /hatter list' \
             '/hatter snooze|Say when.'; do
        p=${c%%|*} want=${c#*|}
        out=$(ups "$p"); settle
        [[ "$(reason "$out")" == "$want"* ]] || fail "'$p': reason '$(reason "$out")', want '$want...' ($out)"
        [[ -z "$(snoozes)" && -z "$(working)" ]] || fail "'$p' ran '$(snoozes)' or opened a turn"
        [[ "$(waiting)" == question ]] || fail "'$p' changed @hatter-waiting to '$(waiting)'"
    done

    # A prompt that is not a /snooze or /hatter goes to the model, and opens a
    # turn as before.
    for p in 'go' 'please /snooze 4h' '/snoozer 4h' '/hatterly' $'see below\n/snooze 4h'; do
        out=$(ups "$p"); settle
        [[ -z "$out" && -z "$(snoozes)" ]] || fail "'$p' was taken: '$out', ran '$(snoozes)'"
        [[ -n "$(working)" ]] || fail "'$p' did not open a turn"
        hook '{"hook_event_name":"Stop"}' >/dev/null
    done
    # An agent run by an agent is the outer agent's business, even /snooze.
    out=$(ups '/snooze 4h' nested); settle
    [[ -z "$out" && -z "$(snoozes)" ]] || fail "a nested agent's /snooze was taken: '$out'"
else
    echo "skip: no tmux here for the hat-attn hook half"
fi

# --- the settings wiring ------------------------------------------------------
# The block of provision's remote script from the Claude settings through the
# Codex hooks, run as-is against a scratch home.
sed -n '/^claude_cfg=\$(/,/^# A systemd user unit only fires/p' "$root/bin/hatter" | sed '$d' > "$work/wire.sh"
grep -q 'hat-attn wired into \$codex_hooks' "$work/wire.sh" || fail "could not extract the hook wiring"

h="$work/home"; mkdir -p "$h/cfg" "$h/.codex" "$work/bin"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/codex"; chmod +x "$work/bin/codex"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/claude"; chmod +x "$work/bin/claude"
# A settings file with a hook of its own, under a CLAUDE_CONFIG_DIR.
printf '%s\n' '{"model":"x","hooks":{"Stop":[{"hooks":[{"type":"command","command":"/usr/bin/true"}]}]}}' > "$h/cfg/settings.json"
# A login shell that is only a shell: a real one would find whatever codex this
# machine has.
printf '#!/bin/sh\n[ "$1" = -lc ] && shift\nexec /bin/sh -c "$1"\n' > "$work/loginsh"; chmod +x "$work/loginsh"
wire() {
    HOME="$h" SHELL="$work/loginsh" CLAUDE_CONFIG_DIR="$h/cfg" PATH="$work/bin:/usr/bin:/bin" \
        bash "$work/wire.sh" >/dev/null 2>"$work/wire.err" \
        || fail "the wiring failed: $(cat "$work/wire.err")"
}
wire; wire     # twice: the second run must change nothing

s="$h/cfg/settings.json"; a="$h/.local/bin/hat-attn"
[[ "$(jq -r .model "$s")" == x ]] || fail "settings.json lost its own keys"
[[ "$(jq '[.hooks.Stop[].hooks[].command] | length' "$s")" == 2 ]] \
    || fail "Stop hooks: $(jq -c .hooks.Stop "$s"), want the existing one plus hat-attn once"
jq -e --arg a "$a" '.hooks.Stop[0].hooks[0].command == "/usr/bin/true"' "$s" >/dev/null \
    || fail "the existing Stop hook moved or went"
for ev in Notification UserPromptSubmit; do
    [[ "$(jq --arg a "$a" "[.hooks.${ev}[].hooks[] | select(.command == \$a)] | length" "$s")" == 1 ]] \
        || fail "$ev: hat-attn is not there exactly once"
done
jq -e --arg a "$a" '[.hooks.PreToolUse[] | select(.hooks[].command == $a)] == [{matcher:"AskUserQuestion",hooks:[{type:"command",command:$a}]}]' "$s" >/dev/null \
    || fail "PreToolUse: $(jq -c .hooks.PreToolUse "$s"), want hat-attn for AskUserQuestion only"
[[ "$(jq --arg c "$h/.local/bin/hat-record" '[.hooks.SessionStart[].hooks[] | select(.command == $c)] | length' "$s")" == 1 ]] \
    || fail "hat-record is not in SessionStart exactly once"

# The hatter skill (#137): in Claude Code's config dir and Codex's user
# skills folder, one file, the same in both, and marked as hatter's.
ks="$h/cfg/skills/hatter/SKILL.md"; xs="$h/.agents/skills/hatter/SKILL.md"
[[ -f "$ks" ]] || fail "no hatter skill under CLAUDE_CONFIG_DIR"
[[ -f "$xs" ]] || fail "no hatter skill in ~/.agents/skills for Codex"
cmp -s "$ks" "$xs" || fail "the Claude and Codex skills differ"
[[ "$(sed -n 2p "$ks")" == "name: hatter" ]] || fail "SKILL.md frontmatter: $(head -3 "$ks")"
grep -q '^description: ' "$ks" || fail "SKILL.md has no description"
grep -q 'hatter-managed' "$ks"  || fail "SKILL.md is not marked as hatter's"
grep -q "hat-snooze snooze '<when>'" "$ks" || fail "the skill does not run hat-snooze"
grep -q '/snooze <when>' "$ks" || fail "the hatter skill does not mention /snooze"
# The snooze skill (#223): the short form, beside it, with the same steps.
kz="$h/cfg/skills/snooze/SKILL.md"; xz="$h/.agents/skills/snooze/SKILL.md"
[[ -f "$kz" ]] || fail "no snooze skill under CLAUDE_CONFIG_DIR"
[[ -f "$xz" ]] || fail "no snooze skill in ~/.agents/skills for Codex"
cmp -s "$kz" "$xz" || fail "the Claude and Codex snooze skills differ"
[[ "$(sed -n 2p "$kz")" == "name: snooze" ]] || fail "snooze SKILL.md frontmatter: $(head -3 "$kz")"
grep -q '^description: ' "$kz" || fail "snooze SKILL.md has no description"
grep -q 'hatter-managed' "$kz"  || fail "snooze SKILL.md is not marked as hatter's"
grep -q "hat-snooze snooze '<when>'" "$kz" || fail "the snooze skill does not run hat-snooze"
grep -q "hat-snooze list --text" "$kz" || fail "the snooze skill has no list"
# How to snooze is written once: the same lines in both skills.
diff <(sed -n "/^Hide this tab/,/change nothing/p" "$ks") <(sed -n "/^Hide this tab/,/change nothing/p" "$kz") >/dev/null \
    || fail "the two skills say how to snooze differently"
[[ -n "$(sed -n "/^Hide this tab/,/change nothing/p" "$kz")" ]] || fail "the snooze skill has no steps"
# A second run changes neither.
cp "$ks" "$work/ks.1"; cp "$kz" "$work/kz.1"
wire
cmp -s "$ks" "$work/ks.1" && cmp -s "$kz" "$work/kz.1" || fail "a second provision changed a skill"
[[ ! -e "$h/.claude/skills" ]] || fail "skill written to ~/.claude despite CLAUDE_CONFIG_DIR"
# Someone's own hatter or snooze skill is left alone; hatter's own is rewritten.
printf 'mine\n' > "$xs"
printf 'my snooze\n' > "$kz"
echo stale >> "$ks"
echo stale >> "$xz"
wire
[[ "$(cat "$xs")" == mine ]] || fail "provision overwrote a SKILL.md that is not hatter's"
[[ "$(cat "$kz")" == "my snooze" ]] || fail "provision overwrote a snooze SKILL.md that is not hatter's"
grep -q "$xs is not hatter" "$work/wire.err" || fail "no warning about the hatter skill left alone"
grep -q "$kz is not hatter" "$work/wire.err" || fail "no warning about the snooze skill left alone"
grep -q '^stale$' "$ks" && fail "provision did not rewrite its own skill"
grep -q '^stale$' "$xz" && fail "provision did not rewrite its own snooze skill"
rm -rf "$h/.agents"

c="$h/.codex/hooks.json"
[[ -f "$c" ]] || fail "no Codex hooks.json written"
for ev in PermissionRequest Stop UserPromptSubmit; do
    [[ "$(jq --arg a "$a" "[.hooks.${ev}[].hooks[] | select(.command == \$a)] | length" "$c")" == 1 ]] \
        || fail "Codex $ev: hat-attn is not there exactly once"
done

# A Codex hooks.json of its own keeps what it has.
printf '%s\n' '{"description":"mine","hooks":{"Stop":[{"hooks":[{"type":"command","command":"/usr/bin/true"}]}]}}' > "$c"
wire
[[ "$(jq -r .description "$c")" == mine ]] || fail "Codex hooks.json lost its own keys"
[[ "$(jq '[.hooks.Stop[].hooks[].command] | length' "$c")" == 2 ]] || fail "Codex Stop: $(jq -c .hooks.Stop "$c")"

# No codex on the login PATH: no hooks.json and no skill for it. No claude
# on it either, but a Claude config dir: claude is somewhere the login PATH
# does not show (nvm, say), and gets the skill. Neither: no skill.
rm -rf "$h/.codex" "$h/.agents" "$h/cfg/skills" "$work/bin/codex" "$work/bin/claude"
wire
[[ ! -e "$h/.codex/hooks.json" ]] || fail "wrote Codex hooks where there is no codex"
[[ ! -e "$h/.agents/skills/hatter" ]] || fail "wrote a Codex skill where there is no codex"
[[ ! -e "$h/.agents/skills/snooze" ]] || fail "wrote a Codex snooze skill where there is no codex"
[[ -f "$h/cfg/skills/hatter/SKILL.md" ]] || fail "no Claude skill though Claude has a config dir"
[[ -f "$h/cfg/skills/snooze/SKILL.md" ]] || fail "no Claude snooze skill though Claude has a config dir"
rm -rf "$h/cfg"
wire
[[ ! -e "$h/cfg/skills/hatter" ]] || fail "wrote a Claude skill where there is no claude and no config dir"
[[ ! -e "$h/cfg/skills/snooze" ]] || fail "wrote a Claude snooze skill where there is no claude and no config dir"

echo "ok: hat-attn"
