#!/usr/bin/env bash
# hatter find reads transcripts from the end (#450): a long one is not read in
# full when what it needs is near the end, and is when it is not; results are
# the same either way. Several sessions are read at a time and none is lost.
# A slow server is named while the search waits for it.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

hd="$work/hd"
proj="$work/claude/projects/-srv-a"
panes="$hd/.local/state/hatter/panes"
mkdir -p "$work/bin" "$work/remote" "$work/cfg/hatter" "$panes" "$proj"

cat > "$work/remote/tmux" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = -u ]; then shift; fi
[ "$1" = list-windows ] || exit 1
for i in 1 2 3 4 5 6 7 8 9; do printf 'dev-a\t%s\t@1%s\n' "$i" "$i"; done
STUB
# grep notes its arguments: a transcript among them is one read in full.
cat > "$work/remote/grep" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/greps"
exec $(command -v grep) "\$@"
STUB
# Not every system has tac, so find must not use it.
cat > "$work/remote/tac" <<STUB
#!/usr/bin/env bash
echo used > "$work/tac-used"
exit 127
STUB
cat > "$work/bin/ssh" <<STUB
#!/usr/bin/env bash
[ "\$1" = -G ] && exit 0
cmd="\${@: -1}"
case "\$*" in *slow.example.com*) sleep "\${SLOW_FOR:-0}" ;; esac
unset XDG_STATE_HOME
HOME="$hd" CLAUDE_CONFIG_DIR="$work/claude" PATH="$work/remote:\$PATH" sh -c "\$cmd"
STUB
chmod +x "$work/remote/"* "$work/bin/ssh"
echo '{"version":3,"hats":{"dev":{"ssh":"u@dev.example.com"}},"groups":{}}' > "$work/cfg/hatter/config.json"

w=0
pane() {   # pane <session id>: a running session, in the next window
    w=$((w + 1))
    jq -n --argjson w "$w" --arg i "$1" \
        '{session: "dev-a", window: $w, name: "tab", cwd: "/srv/a", kind: "claude", session_id: $i}' > "$panes/$1.json"
}
line() { jq -nc --arg t "$1" --arg k "$2" --arg v "$3" '{type: $t, ($k): $v}'; }
said() { jq -nc --arg t "$1" '{type: "user", message: {content: $t}}'; }
# pad <lines>: about that many KB of tool output, which is not conversation.
pad() {
    awk -v n="$1" 'BEGIN { x = sprintf("%900s", ""); gsub(/ /, "x", x)
        for (i = 0; i < n; i++) print "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"" x "\"}]}}" }'
}
find_() {
    PATH="$work/bin:$PATH" XDG_CONFIG_HOME="${CFG:-$work/cfg}" NO_COLOR=1 "$root/bin/hatter" find "$@" </dev/null 2>&1
}
has() { grep -qF -- "$2" <<<"$1" || fail "$3: no '$2' in:
$1"; }
hasnt() { if grep -qF -- "$2" <<<"$1"; then fail "$3: '$2' in:
$1"; fi; }
read_in_full() { grep -qF "/$1.jsonl" "$work/greps"; }

# near: everything at the end, after an older title. early: the title someone
# gave is only at the start, a later one of Claude's at the end. mid: past the
# first 256 KB from the end, within 4 MB. absent: no custom title, no prompt.
{ line custom-title customTitle "oldname near"; pad 5000; line ai-title aiTitle "claudes near"
  line custom-title customTitle "newname near"; line last-prompt lastPrompt "promptnear"; } > "$proj/near.jsonl"
{ line custom-title customTitle "givenname early"; pad 5000; line ai-title aiTitle "claudes early"
  line last-prompt lastPrompt "promptearly"; } > "$proj/early.jsonl"
{ pad 5000; line custom-title customTitle "midname"; line last-prompt lastPrompt "promptmid"; pad 1000; } > "$proj/mid.jsonl"
{ pad 5000; line ai-title aiTitle "claudes absent"; said "nothing else"; } > "$proj/absent.jsonl"
# blank: the given title was cleared, so Claude's counts.
{ line custom-title customTitle ""; line ai-title aiTitle "claudes blank"; line last-prompt lastPrompt "p"; } > "$proj/blank.jsonl"
# talk: the conversation is further back than the first 300 KB read for it.
{ line custom-title customTitle "talk"; said "the walrus question"; pad 1000
  line custom-title customTitle "talk"; line last-prompt lastPrompt "p"; } > "$proj/talk.jsonl"
# chat: more than 10k characters of conversation, the topic before them.
{ said "the narwhal question"; i=0; while [ $i -lt 30 ]; do said "$(printf '%0500d' 0)"; i=$((i + 1)); done
  said "the ocelot question"; pad 1000; line custom-title customTitle "chat"; line last-prompt lastPrompt "p"; } > "$proj/chat.jsonl"
for s in near early mid absent blank talk chat; do pane "$s"; done

: > "$work/greps"
out=$(find_ newname) || fail "near: $out"
has "$out" "newname near" "the last given title"
read_in_full near && fail "near: read in full, with all it needs at the end"
read_in_full mid && fail "mid: read in full, with all it needs in the last 4 MB"
read_in_full early || fail "early: not read in full, so an early title is missed"
read_in_full absent || fail "absent: not read in full"
out=$(find_ promptnear) || fail "near, prompt: $out"
out=$(find_ oldname) && fail "near: matched a replaced title: $out"
out=$(find_ claudes near) && fail "near: Claude's title counted beside a given one: $out"
out=$(find_ givenname) || fail "early title: $out"
has "$out" "givenname early" "a title only at the start"
hasnt "$out" "claudes early" "a title only at the start"
out=$(find_ promptmid) || fail "mid prompt: $out"
has "$out" "midname" "a title further back"
out=$(find_ claudes absent) || fail "absent: $out"
has "$out" "claudes absent" "no given title"
out=$(find_ claudes blank) || fail "blank: $out"
has "$out" "claudes blank" "a cleared given title"
out=$(find_ walrus) || fail "conversation further back: $out"
has "$out" "the walrus question" "conversation further back"
out=$(find_ ocelot) || fail "long conversation: $out"
out=$(find_ narwhal) && fail "matched before the last 10k characters: $out"

# More sessions than are read at a time: each is listed once.
for s in many1 many2; do line custom-title customTitle "$s" > "$proj/$s.jsonl"; pane "$s"; done
out=$(find_ tab) || fail "all sessions: $out"
[ "$(grep -c -E '^ +[0-9]+\) dev ' <<<"$out")" -eq 9 ] || fail "want 9 sessions:
$out"
[ "$(grep -oE 'dev-a:[0-9]' <<<"$out" | sort -u | grep -c '')" -eq 9 ] || fail "a session is listed twice:
$out"
[ ! -e "$work/tac-used" ] || fail "find used tac"

# A server that takes long is named, and one that has answered is not.
hasnt "$out" "still waiting" "a quick search"
mkdir -p "$work/cfg2/hatter"
echo '{"version":3,"hats":{"dev":{"ssh":"u@dev.example.com"},"lag":{"ssh":"u@slow.example.com"}},"groups":{}}' \
    > "$work/cfg2/hatter/config.json"
out=$(CFG="$work/cfg2" SLOW_FOR=3 find_ newname) || fail "slow server: $out"
has "$out" "still waiting for lag..." "a slow server"
has "$out" "newname near" "a slow server"

echo "ok: find-tail"
