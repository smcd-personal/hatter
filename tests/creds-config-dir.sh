#!/usr/bin/env bash
# The Claude login goes where Claude Code reads it (#367): .credentials.json
# in $CLAUDE_CONFIG_DIR when the hat's account sets it, else ~/.claude. The
# real hat-creds, with the variable in its environment, from the account's
# login shell only, and not at all; and hatter passing a hat's
# claude_config_dir from the config, or nothing for a hat without one, for
# status, status --json and a push. Needs bash, jq and python3.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

here=$(cd "$(dirname "$0")" && pwd)
hatter="$here/../bin/hatter"
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
expect() {
    if [[ "$2" == y ]]; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "${3:-}" | sed 's/^/    /'; fails=$((fails + 1)); fi
}
yes_if() { if "$@" >/dev/null; then echo y; else echo n; fi; }
both() { if [ "$1$2" = yy ]; then echo y; else echo n; fi; }

remote="$work/remote"
mkdir -p "$work/bin" "$work/home/.config/hatter" "$remote/.local/bin"
sed -n '/^cat > "\$HOME\/.local\/bin\/hat-creds" <<.HATCREDS.$/,/^HATCREDS$/p' "$hatter" | sed '1d;$d' \
    > "$remote/.local/bin/hat-creds"
sed '/^# -* main$/,$d' "$hatter" > "$work/hatter-lib.sh"

# Login shells for the server's account: one whose profile sets nothing, and
# one whose profile prints a line and exports CLAUDE_CONFIG_DIR.
# Each refuses to run as anything but a login shell, so the probe must ask
# for one.
cat > "$work/plain-sh" <<'EOF'
#!/bin/sh
[ "$1" = -lc ] || { echo "not asked as a login shell: $1" >&2; exit 9; }
shift; exec /bin/sh -c "$1"
EOF
cat > "$work/profile-sh" <<EOF
#!/bin/sh
[ "\$1" = -lc ] || { echo "not asked as a login shell: \$1" >&2; exit 9; }
shift; echo "Welcome to the server"; CLAUDE_CONFIG_DIR="\$HOME/fromprofile"; export CLAUDE_CONFIG_DIR; exec /bin/sh -c "\$1"
EOF
chmod +x "$work/plain-sh" "$work/profile-sh"

envelope='{"version":1,"accounts":[{"email":"pat@example.com","credentials":{"claudeAiOauth":{"accessToken":"A","refreshToken":"R","expiresAt":9999999999999}},"config":{"oauthAccount":{"emailAddress":"pat@example.com"}}}]}'
hc() { env -u CLAUDE_CONFIG_DIR HOME="$remote" "$@"; }
creds="$remote/.local/bin/hat-creds"

# --- hat-creds on its own ---------------------------------------------------------
out=$(printf '%s' "$envelope" | hc SHELL="$work/plain-sh" python3 "$creds" install)
expect "unset: the login lands in ~/.claude" \
    "$(both "$(yes_if [ -f "$remote/.claude/.credentials.json" ])" "$(yes_if grep -q oauthAccount "$remote/.claude.json")")" "$out"
st=$(hc SHELL="$work/plain-sh" python3 "$creds" status)
expect "unset: status says it read ~/.claude/.credentials.json" \
    "$(yes_if jq -e '.path == "~/.claude/.credentials.json" and .kind == "oauth"' <<<"$st")" "$st"

out=$(printf '%s' "$envelope" | hc SHELL="$work/plain-sh" CLAUDE_CONFIG_DIR="$remote/cc" python3 "$creds" install)
expect "set: the login and the account land in \$CLAUDE_CONFIG_DIR" \
    "$(both "$(yes_if [ -f "$remote/cc/.credentials.json" ])" "$(yes_if grep -q pat@example.com "$remote/cc/.claude.json")")" "$out"
st=$(hc SHELL="$work/plain-sh" CLAUDE_CONFIG_DIR="$remote/cc" python3 "$creds" status)
expect "set: status reads it there, and names it" \
    "$(yes_if jq -e '.path == "~/cc/.credentials.json" and .kind == "oauth" and .email == "pat@example.com"' <<<"$st")" "$st"

st=$(hc SHELL="$work/profile-sh" python3 "$creds" status)
expect "only the login profile sets it: it is found, past the profile's noise" \
    "$(yes_if jq -e '.path == "~/fromprofile/.credentials.json" and .kind == "none"' <<<"$st")" "$st"

st=$(hc SHELL="$work/profile-sh" CLAUDE_CONFIG_DIR= python3 "$creds" status)
expect "set but empty: ~/.claude, and the login shell is not asked" \
    "$(yes_if jq -e '.path == "~/.claude/.credentials.json"' <<<"$st")" "$st"
st=$(hc SHELL="$work/profile-sh" python3 "$creds" status --agent codex)
expect "a Codex status does not ask the login shell, or report Claude's path" \
    "$(yes_if jq -e '.agent == "codex" and (has("path") | not)' <<<"$st")" "$st"

# --- hatter passes a hat's claude_config_dir ----------------------------------------
# ssh runs the remote command for real, as the server's account, whose login
# shell sets nothing.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
for a; do last="$a"; done
printf '%s\n' "$last" >> "$STUB_DIR/ssh-log"
env -u CLAUDE_CONFIG_DIR HOME="$STUB_DIR/remote" SHELL="$STUB_DIR/plain-sh" sh -c "$last"
STUB
cat > "$work/bin/cswap" <<STUB
#!/usr/bin/env bash
case "\$1" in export) printf '%s' '$envelope' ;; esac
STUB
printf '#!/bin/sh\nexit 1\n' > "$work/bin/cmux"
chmod +x "$work/bin/ssh" "$work/bin/cswap" "$work/bin/cmux"
cat > "$work/home/.config/hatter/config.json" <<'EOF'
{"version": 3,
 "hats": {"dev": {"ssh": "dev@dev.example.com", "claude_config_dir": "~/viaconfig"},
          "odd": {"ssh": "odd@odd.example.com", "claude_config_dir": "~/it's a dir; $(touch pwned)"},
          "ops": {"ssh": "ops@ops.example.com"}},
 "groups": {}}
EOF
run() {
    env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
        XDG_CACHE_HOME="$work/cache" PATH="$work/bin:/usr/bin:/bin" STUB_DIR="$work" \
        HATTER_CSWAP="$work/bin/cswap" NO_COLOR=1 \
        /bin/bash -c "source '$work/hatter-lib.sh'; $1" < /dev/null 2>&1
}
rm -rf "$remote/.claude" "$remote/.claude.json"

out=$(run 'creds_push_to 1 pat@example.com "" dev')
expect "a push to a hat with claude_config_dir lands in it" \
    "$(both "$(yes_if [ -f "$remote/viaconfig/.credentials.json" ])" "$(yes_if [ ! -e "$remote/.claude/.credentials.json" ])")" "$out"
out=$(run 'creds_push_to 1 pat@example.com "" ops')
expect "a push to a hat without one lands in ~/.claude" \
    "$(yes_if [ -f "$remote/.claude/.credentials.json" ])" "$out"
expect "only the hat with a value sends one" \
    "$(both "$(yes_if grep -q 'CLAUDE_CONFIG_DIR=.*viaconfig.*install' <<<"$(sed -n 1p "$work/ssh-log")")" \
            "$(yes_if [ "$(sed -n 2p "$work/ssh-log" | grep -c CLAUDE_CONFIG_DIR)" = 0 ])")" "$(cat "$work/ssh-log")"
out=$(run 'creds_push_to 1 pat@example.com "" odd')
expect "a value with a quote, a space and \$( ) arrives whole, and runs nothing" \
    "$(both "$(yes_if [ -f "$remote/it's a dir; \$(touch pwned)/.credentials.json" ])" "$(yes_if [ ! -e "$remote/pwned" ])")" "$out"

js=$(env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
    PATH="$work/bin:/usr/bin:/bin" STUB_DIR="$work" NO_COLOR=1 "$hatter" creds status --json 2>&1)
expect "status --json names each hat's file" \
    "$(yes_if jq -e '[.hats[] | {(.name): .claude.path}] | add
        == {"dev": "~/viaconfig/.credentials.json", "odd": "~/it'"'"'s a dir; $(touch pwned)/.credentials.json",
            "ops": "~/.claude/.credentials.json"}' <<<"$js")" "$js"

rm -f "$remote/viaconfig/.credentials.json"
txt=$(env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
    PATH="$work/bin:/usr/bin:/bin" STUB_DIR="$work" NO_COLOR=1 "$hatter" creds status 2>&1)
expect "status says where it looked when there is nothing there" \
    "$(yes_if grep -q 'dev  *no credential installed in ~/viaconfig/.credentials.json' <<<"$txt")" "$txt"
expect "...and a login in the usual place reads as before" \
    "$(yes_if grep -q 'ops  *pat@example.com  token ok for [0-9]*m$' <<<"$txt")" "$txt"

out=$(env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
    PATH="$work/bin:/usr/bin:/bin" STUB_DIR="$work" NO_COLOR=1 "$hatter" creds clear odd 2>&1)
expect "clear removes the login from the hat's own directory" \
    "$(yes_if [ ! -e "$remote/it's a dir; \$(touch pwned)/.credentials.json" ])" "$out"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
