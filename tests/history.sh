#!/usr/bin/env bash
# hatter history (#211): the watcher's and the timer's run records and the
# event journal read back as one stream, newest first. Each filter (hat,
# workspace by name or id, tab by name or surface id, since, kind by name,
# prefix or source, limit), one that matches nothing, the table, rotation by
# size, and every field of every row against an allowed list, with no
# credential path or home directory in any value.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export HOME="$work/home" TZ=UTC
cfgdir="$HOME/.config/hatter"
auto="$cfgdir/autosave"
mkdir -p "$auto/events"
cat > "$cfgdir/config.json" <<'EOF'
{"version": 3, "hats": {"dev": {"ssh": "u@dev.example.com"}, "ops": {"ssh": "u@ops.example.com"}},
 "groups": {"api": {"hat": "dev", "sessions": {"dev-api": {}, "dev-web": {}}},
            "db": {"hat": "ops", "sessions": {"ops-db": {}}}}}
EOF

h() {
    # --json prints {schema, generated, rows}; the checks below read the rows.
    if [ "${1:-}" = history ] && [[ " $* " == *" --json "* ]]; then
        "$root/bin/hatter" "$@" | jq -e '.schema == 1 and (.generated | type) == "number" and (.rows | type) == "array"' >/dev/null \
            || { echo "FAIL: not a schema 1 document: $*" >&2; exit 1; }
        "$root/bin/hatter" "$@" | jq '.rows'
    else
        "$root/bin/hatter" "$@"
    fi
}

# The journal, as the watcher writes it: a frame names its workspace by id,
# and only some carry its title.
cat > "$auto/events/2026-01-02.jsonl" <<'EOF'
{"type":"ack","resume":{"after_seq":1}}
{"type":"event","seq":10,"name":"workspace.created","workspace_id":"WS-A","occurred_at":"2026-01-02T10:00:00.100Z","payload":{"title":"dev-api"}}
{"type":"event","seq":11,"name":"surface.closed","workspace_id":"WS-A","surface_id":"SF-1","occurred_at":"2026-01-02T10:05:00.000Z","payload":{"origin":"workspace_teardown","title":"a tab, not the workspace"}}
{"type":"event","seq":12,"name":"workspace.closed","workspace_id":"WS-A","occurred_at":"2026-01-02T10:05:00.500Z","payload":{"title":"dev-api"}}
{"type":"event","seq":13,"name":"workspace.closed","workspace_id":"WS-B","occurred_at":"2026-01-02T11:00:00.000Z","payload":{"title":"ops-db"}}
{"type":"event","seq":14,"name":"surface.created","workspace_id":"WS-A","surface_id":"SF-2","occurred_at":"2026-01-02T12:00:00.000Z","payload":{"title":"a later tab"}}
EOF
# An older record, in the file a rotation leaves.
cat > "$auto/history.1.jsonl" <<'EOF'
{"time":"2026-01-01T09:00:00Z","id":"autosave-1","source":"autosave","kind":"snapshot","outcome":"ok","reason":"saved config-x.json"}
EOF
# Fresh records, through the writer itself. One reason names a credential
# file and the home directory, which must not survive into the record.
h _hist-record watch closed running dev dev-api main "'dev-api' closed in cmux while its tmux session still runs; hatter new dev-api brings it back"
h _hist-record watch reattach failed "" ops-db "" "reattaching failed: cannot read $HOME/.claude/.credentials.json in $HOME/x"
h _hist-record autosave backup failed "" "" "" "push failed: https://pat:s3cret@git.example.com/x.git"

all=$(h history --json)
jq -e 'type == "array" and length == 9' <<<"$all" >/dev/null || fail "all rows: $all"
jq -e '[.[].ts] == ([.[].ts] | sort | reverse)' <<<"$all" >/dev/null || fail "not newest first"
jq -e '[.[] | select(.source == "cmux")] | length == 5' <<<"$all" >/dev/null || fail "journal rows (an ack is not one): $all"

# Every field is one hatter documents; no value names a credential path or
# the home directory.
allowed='["time","ts","id","source","kind","outcome","hat","workspace","tab","workspace_id","surface_id","reason"]'
jq -e --argjson ok "$allowed" 'all(.[]; keys - $ok == [])' <<<"$all" >/dev/null \
    || fail "a field outside the allowed list: $(jq -c --argjson ok "$allowed" '[.[] | keys - $ok] | add' <<<"$all")"
for f in "$auto/history.jsonl" "$auto/history.1.jsonl"; do
    jq -e --argjson ok "$allowed" 'keys - $ok == []' "$f" >/dev/null || fail "a stored field outside the allowed list in $f"
done
if grep -q 'credentials\|'"$HOME" "$auto/history.jsonl"; then fail "a credential path or the home directory was kept: $(cat "$auto/history.jsonl")"; fi
grep -q 'path withheld' "$auto/history.jsonl" || fail "the credential path was not replaced"
if grep -q 's3cret' "$auto/history.jsonl"; then fail "a password in a URL was kept"; fi

# --hat: from the record, or from the config by the workspace's name; a
# journal frame with only an id takes its title from another frame.
dev=$(h history --json --hat dev)
jq -e 'length == 5 and all(.[]; .hat == "dev")' <<<"$dev" >/dev/null || fail "--hat dev: $dev"
jq -e 'any(.[]; .kind == "surface.closed" and .workspace == "dev-api" and .surface_id == "SF-1")' <<<"$dev" >/dev/null \
    || fail "surface frame not named from the workspace's other frames: $dev"
jq -e 'any(.[]; .kind == "reattach" and .hat == "ops")' <<<"$(h history --json --hat OPS)" >/dev/null || fail "--hat is not case-blind, or a record's hat not filled in"

# --workspace by name and by cmux id; --tab by name and by surface id.
jq -e 'length == 5 and all(.[]; .workspace == "dev-api")' <<<"$(h history --json --workspace dev-api)" >/dev/null || fail "--workspace dev-api"
jq -e 'length == 4 and all(.[]; .source == "cmux")' <<<"$(h history --json --workspace ws-a)" >/dev/null || fail "--workspace by id"
jq -e 'length == 1 and .[0].kind == "closed"' <<<"$(h history --json --tab main)" >/dev/null || fail "--tab main"
jq -e 'length == 1 and .[0].kind == "surface.closed"' <<<"$(h history --json --tab sf-1)" >/dev/null || fail "--tab by surface id"

# --since, relative and absolute.
jq -e 'length == 3 and all(.[]; .source != "cmux")' <<<"$(h history --json --since 1d)" >/dev/null || fail "--since 1d"
jq -e 'length == 8' <<<"$(h history --json --since 2026-01-02)" >/dev/null || fail "--since a date"
jq -e 'length == 7' <<<"$(h history --json --since '2026-01-02 10:05')" >/dev/null || fail "--since a date and time"
h history --since yesterday >/dev/null 2>&1 && fail "--since took a word it cannot read"

# --kind: exact, a prefix, a source, several.
jq -e 'length == 1 and .[0].kind == "closed"' <<<"$(h history --json --kind closed)" >/dev/null || fail "--kind closed"
jq -e 'length == 3 and all(.[]; .kind | startswith("workspace."))' <<<"$(h history --json --kind workspace)" >/dev/null || fail "--kind prefix"
jq -e 'length == 2 and all(.[]; .source == "autosave")' <<<"$(h history --json --kind autosave)" >/dev/null || fail "--kind source"
jq -e 'length == 3' <<<"$(h history --json --kind closed,reattach --kind backup)" >/dev/null || fail "--kind several"

# Filters together, and one that matches nothing.
jq -e 'length == 1' <<<"$(h history --json --hat dev --kind workspace.closed)" >/dev/null || fail "two filters"
[ "$(h history --json --workspace nowhere)" = "[]" ] || fail "no match is not []"
h history --workspace nowhere | grep -qx 'Nothing in the history matches.' || fail "no match, table"

# --limit, and the table.
jq -e 'length == 1 and .[0].kind == "backup"' <<<"$(h history --json --limit 1)" >/dev/null || fail "--limit 1 is not the newest"
table=$(h history)
head -1 <<<"$table" | grep -q '^TIME  *SOURCE  *KIND  *HAT  *WORKSPACE  *OUTCOME  *WHAT$' || fail "table header: $table"
grep -q 'closed  *dev  *dev-api  *running' <<<"$table" || fail "table row: $table"
if grep -q '^[0-9-]* [0-9:]*  *cmux ' <<<"$table"; then fail "the table shows cmux events unasked: $table"; fi
grep -q 'cmux  *workspace.closed' <<<"$(h history --kind cmux)" || fail "--kind cmux in the table"

# Rotation: past the limit the file moves to history.1.jsonl, which replaces
# the one before, and both stay readable.
rm -f "$auto/history.jsonl"
for i in 1 2 3 4 5 6; do HATTER_HISTORY_MAX=400 h _hist-record watch wake started "" "" "" "woke $i"; done
[ "$(wc -c < "$auto/history.jsonl")" -lt 400 ] || fail "history.jsonl not rotated"
grep -q 'woke' "$auto/history.1.jsonl" || fail "rotated records not kept in history.1.jsonl"
grep -q 'config-x' "$auto/history.1.jsonl" && fail "history.1.jsonl not replaced"
jq -e 'length >= 2' <<<"$(h history --json --kind wake)" >/dev/null || fail "rotated file not read"

echo "ok"
