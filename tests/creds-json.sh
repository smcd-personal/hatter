#!/usr/bin/env bash
# hatter creds list --json and creds status --json (#363): the logins with
# their usage windows and the hats holding each, and each hat's token state,
# asked of every hat at once. Fake cswap, Codex homes and ssh; the answers
# from the hats are canned hat-creds output. Needs bash, jq and python3.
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
mkdir -p "$work/bin" "$work/home/.config/hatter"

at() { date -u -r $(( $(date +%s) + $1 )) +%Y-%m-%dT%H:%M:%S.5+00:00 2>/dev/null \
       || date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.5+00:00; }
# cswap's list: a personal login with only a 7d window, active here; a team
# login with both windows, its 5h spent. Each carries a field that looks like
# a token, which must never come out.
cat > "$work/list.json" <<EOF
{"accounts": [
 {"number": 1, "email": "pat@example.com", "organizationUuid": "org-p", "active": true,
  "accessToken": "SECRET-ACCESS-1", "refreshToken": "SECRET-REFRESH-1",
  "plan": {"organizationType": "claude_max"},
  "usage": {"sevenDay": {"pct": 30, "resetsAt": "$(at 172800)"}}},
 {"number": 2, "email": "tess@example.com", "organizationUuid": "org-t", "organizationName": "Example Team",
  "accessToken": "SECRET-ACCESS-2",
  "plan": {"organizationType": "claude_team"},
  "usage": {"fiveHour": {"pct": 100, "resetsAt": "$(at 3600)"}, "sevenDay": {"pct": 60, "resetsAt": "$(at 86400)"}}}
]}
EOF
cat > "$work/bin/cswap" <<'STUB'
#!/usr/bin/env bash
case "$1" in list) cat "$STUB_DIR/list.json" ;; esac
STUB

# One Codex home, out on the dev hat, so its usage is not read from here.
python3 -I - "$work/home/.codex-kim" <<'EOF'
import base64, json, os, sys
d = sys.argv[1]
b = lambda o: base64.urlsafe_b64encode(json.dumps(o).encode()).decode().rstrip("=")
os.makedirs(d, exist_ok=True)
claims = {"email": "kim@example.com", "https://api.openai.com/auth":
          {"chatgpt_plan_type": "plus", "chatgpt_account_id": "ws-k"}}
json.dump({"auth_mode": "chatgpt", "OPENAI_API_KEY": None,
           "tokens": {"id_token": "h." + b(claims) + ".s", "access_token": "SECRET-CODEX-ACCESS",
                      "refresh_token": "SECRET-CODEX-REFRESH", "account_id": "ws-k"}},
          open(os.path.join(d, "auth.json"), "w"))
EOF

# Each server answers as hat-creds would: Claude's status, @@codex, Codex's.
cat > "$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -G ] && exit 0
case " $* " in
  *" u@dev.example.com "*)
    echo '{"kind": "oauth", "email": "pat@example.com", "organizationName": null, "expiresInSeconds": 3000, "expired": false, "hasRefreshToken": true}'
    echo '@@codex'
    echo '{"agent": "codex", "kind": "chatgpt", "email": "kim@example.com", "expiresInSeconds": 900, "expired": false, "hasRefreshToken": true}' ;;
  *" u@ops.example.com "*)
    echo '{"kind": "oauth", "email": "tess@example.com", "organizationName": "Example Team", "expiresInSeconds": -60, "expired": true, "hasRefreshToken": false}'
    echo '@@codex'
    # A hat-creds from before Codex: --agent is ignored, Claude's answer again.
    echo '{"kind": "oauth", "email": "tess@example.com", "expired": true, "hasRefreshToken": false}' ;;
  *" u@stale.example.com "*)
    echo '{"kind": "oauth", "email": "pat@example.com", "expiresInSeconds": -5, "expired": true, "hasRefreshToken": true}'
    echo '@@codex'
    echo '{"agent": "codex", "kind": "none"}' ;;
  *" u@norefresh.example.com "*)
    # A credentials file holding only MCP sign-ins: no Claude login.
    echo '{"kind": "unknown", "email": "pat@example.com"}'
    echo '@@codex'
    echo '{"agent": "codex", "kind": "chatgpt", "email": "kim@example.com", "expiresInSeconds": 600, "expired": false, "hasRefreshToken": false}' ;;
  *" u@bare.example.com "*) : ;;
  *" u@down.example.com "*) echo "ssh: connect to host down.example.com port 22: Connection refused" >&2; exit 255 ;;
  *" u@hang.example.com "*) exec sleep 30 ;;
esac
STUB
printf '#!/bin/sh\nexit 1\n' > "$work/bin/cmux"
# A codex that is installed but never asked: kim's login is out on a hat.
printf '#!/bin/sh\nexit 2\n' > "$work/bin/codex"
chmod +x "$work/bin/cswap" "$work/bin/ssh" "$work/bin/cmux" "$work/bin/codex"

cat > "$work/home/.config/hatter/config.json" <<'EOF'
{"version": 3,
 "hats": {"dev":   {"ssh": "u@dev.example.com", "credential": "pat@example.com", "credential_org": "org-p",
                    "codex_credential": "kim@example.com", "codex_credential_home": "kim",
                    "codex_credential_workspace": "ws-k"},
          "ops":   {"ssh": "u@ops.example.com", "credential": "tess@example.com"},
          "stale": {"ssh": "u@stale.example.com", "credential": "pat@example.com"},
          "bare":  {"ssh": "u@bare.example.com"},
          "down":  {"ssh": "u@down.example.com"},
          "hang":  {"ssh": "u@hang.example.com"},
          "nossh": {},
          "norefresh": {"ssh": "u@norefresh.example.com"},
          "off":   {"ssh": "u@off.example.com", "disabled": true}},
 "groups": {}}
EOF

hatter() {
    env HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" XDG_STATE_HOME="$work/state" \
        XDG_CACHE_HOME="$work/cache" PATH="$work/bin:$PATH" STUB_DIR="$work" NO_COLOR=1 \
        HATTER_CODEX=codex HATTER_SERVER_TIMEOUT=2 HATTER_TTY=/dev/null \
        "$hatter" "$@" < /dev/null
}

# --- creds list --json ---------------------------------------------------------
list=$(hatter creds list --json 2>"$work/err") || { echo "FAIL list --json exited non-zero: $(cat "$work/err")"; exit 1; }
q() { jq -r "$1" <<<"$list"; }
expect "list --json is schema 1, with cswap found" "$(yes_if [ "$(q '"\(.schema) \(.cswap)"')" = "1 true" ])"
# Two runs, so what counts from the clock (when, and each window's time to
# reset) can differ by a second; the rest must not.
steady='del(.generated, .logins[].windows[].resets_in)'
expect "bare creds --json is the same document" \
    "$(yes_if [ "$(hatter creds --json | jq -c "$steady")" = "$(jq -c "$steady" <<<"$list")" ])"
expect "Claude logins best first, then Codex, lettered" \
    "$(yes_if [ "$(q '[.logins[] | "\(.letter):\(.agent):\(.email)"] | join(" ")')" = \
        "a:claude:pat@example.com b:claude:tess@example.com c:codex:kim@example.com" ])"
pat='.logins[] | select(.email == "pat@example.com")'
tess='.logins[] | select(.email == "tess@example.com")'
kim='.logins[] | select(.email == "kim@example.com")'
expect "a window the plan lacks is none" "$(yes_if [ "$(q "$pat | .windows.five_hour.state")" = none ])"
expect "70% left of 7d is ok, with the time to reset" \
    "$(yes_if [ "$(q "$pat | .windows.seven_day | \"\(.state) \(.left) \(.resets_in > 172000 and .resets_in <= 172800)\"")" = "ok 70 true" ])"
expect "a spent 5h window, and the login's health is its worst window" \
    "$(yes_if [ "$(q "$tess | \"\(.windows.five_hour.state) \(.windows.five_hour.left) \(.health)\"")" = "spent 0 spent" ])"
expect "40% left is low" "$(yes_if [ "$(q "$tess | .windows.seven_day.state")" = low ])"
expect "role, organisation label, active and best" \
    "$(yes_if [ "$(q "$pat | \"\(.role) \(.active) \(.best)\"")|$(q "$tess | \"\(.role) \(.label) \(.active) \(.best)\"")" = \
        "personal true true|team Example Team false false" ])"
expect "the hats holding each login, by organisation" \
    "$(yes_if [ "$(q "$pat | .hats | join(\",\")")|$(q "$tess | .hats | join(\",\")")" = "dev,stale|ops" ])"
expect "a Codex login out on a hat is not read here, and names its home" \
    "$(yes_if [ "$(q "$kim | \"\(.slot) \(.windows.seven_day.state) \(.health) \(.hats | join(\",\"))\"")" = "kim on_hat unknown dev" ])"
expect "hats: enabled ones only, in config order, with what each was given" \
    "$(yes_if [ "$(q '[.hats[] | "\(.name):\(.claude.email // "-"):\(.codex.home // "-")"] | join(" ")')" = \
        "dev:pat@example.com:kim ops:tess@example.com:- stale:pat@example.com:- bare:-:- down:-:- hang:-:- nossh:-:- norefresh:-:-" ])"
expect "no token, or any part of one, in list --json" \
    "$(yes_if bash -c '! grep -q -e SECRET -e "h\.ey" -e refresh_token -e access_token <<<"$1"' _ "$list")"

# --- creds status --json -------------------------------------------------------
start=$(date +%s)
status=$(hatter creds status --json 2>"$work/err") || { echo "FAIL status --json exited non-zero: $(cat "$work/err")"; exit 1; }
took=$(( $(date +%s) - start ))
s() { jq -r "$1" <<<"$status"; }
h() { s ".hats[] | select(.name == \"$1\") | $2"; }
expect "status --json lists the enabled hats in config order" \
    "$(yes_if [ "$(s '[.hats[].name] | join(" ")')" = "dev ops stale bare down hang nossh norefresh" ])"
expect "a good Claude login: ok, with its email and seconds left" \
    "$(yes_if [ "$(h dev '.claude | "\(.state) \(.email) \(.expires_in)"')" = "ok pat@example.com 3000" ])"
expect "a good Codex login: ok" "$(yes_if [ "$(h dev '.codex.state')" = ok ])"
expect "expired with no refresh token: dead" "$(yes_if [ "$(h ops '.claude.state')" = dead ])"
expect "a hat-creds from before Codex: old, not its Claude answer" "$(yes_if [ "$(h ops '.codex.state')" = old ])"
expect "expired with a refresh token: stale" "$(yes_if [ "$(h stale '.claude.state')" = stale ])"
expect "no Codex login: none" "$(yes_if [ "$(h stale '.codex.state')" = none ])"
expect "a credentials file with no Claude login in it is none, in text too" \
    "$(yes_if bash -c '[[ "$1" == *"no Claude login in"* && "$1" != *"token ok"* ]]' _ "$(hatter creds status norefresh 2>&1)")"
expect "a Codex login with no refresh token is dead even before it expires" \
    "$(yes_if [ "$(h norefresh '"\(.codex.state) \(.claude.state)"')" = "dead none" ])"
expect "no answer from hat-creds: no_answer" "$(yes_if [ "$(h bare '.claude.state')" = no_answer ])"
expect "a refused connection: unreachable, with why" \
    "$(yes_if [ "$(h down '"\(.reachable) \(.why) \(.claude)"')" = "false connection refused null" ])"
expect "a hat that hangs is cut off at the cap" \
    "$(yes_if [ "$(h hang '"\(.reachable) \(.why)"')" = "false no answer in 2s" ])"
expect "a hat with no ssh destination says so" "$(yes_if [ "$(h nossh '.why')" = "no ssh destination" ])"
expect "the hats are asked at once: the hang costs one cap, not the sum" "$(yes_if [ "$took" -lt 8 ])"
expect "no token in status --json" "$(yes_if bash -c '! grep -q -e SECRET -e refresh_token -e access_token <<<"$1"' _ "$status")"

one=$(hatter creds status --json dev)
expect "status --json <hat> asks only that hat" "$(yes_if [ "$(jq -r '[.hats[].name] | join(" ")' <<<"$one")" = dev ])"
expect "status <hat> --json works the same way round" \
    "$(yes_if [ "$(hatter creds status dev --json | jq -r '[.hats[].name] | join(" ")')" = dev ])"
if hatter creds status --json nosuch >/dev/null 2>&1; then r=n; else r=y; fi
expect "status --json of an unknown hat fails" "$r"
if out=$(hatter creds status --json off 2>&1); then r=n; else r=$(yes_if bash -c '[[ "$1" == *disabled* ]]' _ "$out"); fi
expect "status --json of a disabled hat fails, saying so" "$r"
expect "a hat name in another case is the same hat" \
    "$(yes_if [ "$(hatter creds status --json DEV | jq -r '[.hats[].name] | join(" ")')" = dev ])"
# The text forms are unchanged by the flag's existence.
expect "creds status without --json is still text" "$(yes_if bash -c '[[ "$1" != "{"* ]]' _ "$(hatter creds status dev 2>&1)")"

if [[ $fails -gt 0 ]]; then echo "creds-json: $fails failed"; exit 1; fi
echo "ok: creds-json"
