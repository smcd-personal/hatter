#!/usr/bin/env bash
# What the listing commands look like (#448). hatter list has a line a hat and
# a line a group, wrapped at a terminal and never in a pipe; hat list and group
# list are aligned tables at a terminal and tab-separated in a pipe. At a
# terminal, colour is on marks, the hat glyph and nothing else, NO_COLOR has no
# escapes, and plain mode no symbols but says the same exceptions. Runs hatter
# on a pseudo-terminal of a set width. Needs bash, jq and python3.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

mkdir -p "$work/cfg/hatter" "$work/bin" "$work/home"
cat > "$work/cfg/hatter/config.json" <<'J'
{"version":3,
 "hats":{"alpha":{"ssh":"u@alpha.example.com","remote_dir":"/srv/app","default_group":"Atlas"},
         "beta":{"ssh":"u@beta.example.com","remote_dir":"$HOME","default_group":"Solo"},
         "gone":{"ssh":"u@gone.example.com","remote_dir":"$HOME","disabled":true},
         "off":{"ssh":"u@off.example.com","remote_dir":"$HOME","disabled":true}},
 "groups":{"Atlas":{"hat":"alpha","sessions":{
             "one":{"windows":[{"name":"x"},{"name":"logs","pinned":true}]},
             "two words":{"windows":[{"name":"x"}]},"stopped":{"windows":[{"name":"x"}]},
             "four":{"windows":[{"name":"x"}]},"five":{"windows":[{"name":"x"}]}}},
           "Bare":{"hat":"alpha","sessions":{}},
           "Solo":{"hat":"beta","sessions":{"lone":{"windows":[{"name":"x"}]}}},
           "Kept":{"hat":"gone","sessions":{"k":{"windows":[]}}}}}
J
cat > "$work/bin/ssh" <<'S'
#!/bin/sh
case "$*" in
  *beta.example.com*) echo "ssh: connect to host beta.example.com port 22: Connection refused" >&2; exit 255 ;;
esac
printf 'one\ntwo words\nfour\nfive\nstray\n@@hatter-ok\n'
S
printf '#!/bin/sh\necho "Socket not found" >&2\nexit 1\n' > "$work/bin/cmux"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/tmux"
ln -s "$(command -v jq)" "$work/bin/jq"
chmod +x "$work/bin/ssh" "$work/bin/cmux" "$work/bin/tmux"
loc=$(locale -a 2>/dev/null | grep -i -m1 -E '^(en_US|C)\.utf-?8$' || true)

cat > "$work/pty.py" <<'P'
import fcntl, os, pty, struct, sys, termios
cols = int(sys.argv[1])
pid, fd = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 50, cols, 0, 0))
    os.execvp(sys.argv[2], sys.argv[2:])
out = b""
while True:
    try:
        got = os.read(fd, 65536)
    except OSError:
        break
    if not got:
        break
    out += got
os.waitpid(pid, 0)
sys.stdout.buffer.write(out.replace(b"\r\n", b"\n"))
P
envs=(HOME="$work/home" PATH="$work/bin:/usr/bin:/bin" TERM=xterm-256color LANG="${loc:-C}"
      XDG_CONFIG_HOME="$work/cfg")
py=$(command -v python3)
at() {  # at <cols> <VAR=value or -> <hatter args>
    local cols="$1" extra="$2"; shift 2
    [[ "$extra" != - ]] || extra="A=1"
    "$py" -I "$work/pty.py" "$cols" env -i "${envs[@]}" "$extra" bash "$root/bin/hatter" "$@"
}
piped() { env -i "${envs[@]}" bash "$root/bin/hatter" "$@" 2>&1; }
has() { grep -qF -- "$2" <<<"$1" || fail "$3: no '$2' in
$1"; }
hasnt() { ! grep -qF -- "$2" <<<"$1" || fail "$3: '$2' in
$1"; }

# --- list, in a pipe: a line a hat, a line a group, a blank between hats ------------------------------
piped hat list >/dev/null   # the first run may seed or migrate
out=$(piped list)
[[ $(wc -l <<<"$out") -eq 10 ]] || fail "list piped: want 10 lines, got
$out"
hasnt "$out" $'\033' "list piped"
has "$out" "● one (2; pinned: logs)   ● two words (1)   ✕ stopped (1) not running   ● four (1)   ● five (1)" "list piped"
has "$out" "/_\\ alpha  u@alpha.example.com  /srv/app  (default group: Atlas)" "list piped"
has "$out" "(empty)" "list: a group with no workspaces"
has "$out" "! stray running, in no group" "list piped"
has "$out" "live state unknown: server not reached: connection refused" "list: a hat that is down"
has "$out" "? lone (1)" "list: a workspace of a hat that is down"
hasnt "$out" "default group: Solo" "list: a hat with one group"
[[ "$(tail -n 2 <<<"$out")" == $'\nDisabled: gone, off' ]] || fail "list: disabled hats in one row at the end, got
$out"
grep -B1 'beta  *u@' <<<"$out" | head -1 | grep -qx '' || fail "list: no blank line between hats"
[[ "$(head -n 1 <<<"$out")" == *alpha* ]] || fail "list: something before the first hat"
hasnt "$out" "cmux windows" "list"
has "$(piped list --windows)" "Live cmux windows" "list --windows"
if piped list --nope >/dev/null; then fail "list --nope was taken"; fi

# --- list, at a terminal ----------------------------------------------------------
out=$(at 60 NO_COLOR=1 list)
hasnt "$out" $'\033' "list with NO_COLOR"
"$py" -I - "$out" <<'P' || fail "list at 60: not wrapped under the first workspace"
import sys
rows = [l for l in sys.argv[1].split("\n") if l.startswith("    ") and "unknown" not in l]
first = next(l for l in rows if "● one" in l)
i = rows.index(first)
cont = rows[i + 1]
ok = max(map(len, rows)) <= 60 and cont.index(cont.strip()) == first.index("●")
sys.exit(0 if ok else print("\n".join(rows)) or 1)
P
out=$(at 200 - list)
has "$out" $'\033[1malpha\033[0m' "list in colour: the hat in bold"
has "$out" $'\033[32m●\033[0m one' "list in colour: running"
has "$out" $'\033[31m✕\033[0m stopped' "list in colour: not running"
has "$out" $'\033[33m!\033[0m stray' "list in colour: in no group"
# Every coloured run holds a mark or the hat glyph.
"$py" -I - "$out" <<'P' || fail "list: colour on words"
import re, sys
runs = re.findall(r"\x1b\[(?:3[0-7]|38;5;\d+)m(.*?)\x1b\[0m", sys.argv[1])
bad = [r for r in runs if r not in ("●", "✕", "!", "?", "/_\\")]
sys.exit(print(bad) or 1 if bad or not runs else 0)
P
out=$(HATTER_PLAIN=1 at 200 HATTER_PLAIN=1 list)
if LC_ALL="${loc:-C}" grep -q '[●✕○]' <<<"$out" || grep -qF '/_\' <<<"$out"; then fail "list plain: ornaments left
$out"; fi
has "$out" "two words (1); stopped (1) not running; four (1)" "list plain"

# --- the tables ---------------------------------------------------------------------
has "$(piped hat list)" $'alpha\t-> u@alpha.example.com  [/srv/app]' "hat list piped"
has "$(piped group list)" $'Solo\t[hat: beta]  lone' "group list piped"
out=$(at 200 NO_COLOR=1 hat list)
has "$out" "  HAT    DESTINATION          DIRECTORY  DEFAULT GROUP  NOTES" "hat list at a terminal"
has "$out" "  gone   u@gone.example.com   \$HOME                     disabled" "hat list: an empty cell keeps its column"
has "$(at 200 - hat list)" $'\033[1m  HAT' "hat list: the header in bold"
out=$(at 40 NO_COLOR=1 group list)
has "$out" "…" "group list at 40: the last column is cut"
[[ $("$py" -I -c 'import sys; print(max(map(len, sys.argv[1].split("\n"))))' "$out") -le 40 ]] \
    || fail "group list at 40: too wide
$out"

# --fit: with room, every column; without, the last goes and the named one is cut.
sed '/^# -* main$/,$d' "$root/bin/hatter" > "$work/lib.sh"
cat > "$work/fit.sh" <<F
source "$work/lib.sh"; NO_COLOR=1; colour_setup
printf '1.\\037a long place / with a long name / tab\\037waiting\\037(the reason why)\\n' | table --fit 1
F
fit() { "$py" -I "$work/pty.py" "$1" env -i "${envs[@]}" bash "$work/fit.sh"; }
[[ "$(fit 100)" == "  1.  a long place / with a long name / tab  waiting  (the reason why)" ]] || fail "fit at 100: $(fit 100)"
[[ "$(fit 40)" == "  1.  …/ with a long name / tab  waiting" ]] || fail "fit at 40: $(fit 40)"

# A snoozed tab with no record: the command that brings it back is never cut.
cat > "$work/bin/ssh" <<'S'
#!/bin/sh
printf '@7\037a tab with quite a long name here\037\0370\037\037\n'
S
out=$(at 50 NO_COLOR=1 snoozed)
has "$out" "  hatter unsnooze --hat alpha @7 [--to <workspace>]" "snoozed at 50"
has "$out" "  HAT    TAB" "snoozed at 50"

# --- messages and help -----------------------------------------------------------------
has "$(at 100 - list --nope)" $'\033[1merror:\033[0m unknown argument' "die in colour"
has "$(at 100 NO_COLOR=1 list --nope)" "error: unknown argument" "die with NO_COLOR"
has "$(at 100 - --help)" $'\033[1m Finding your way:\033[0m' "help: headings in bold"
hasnt "$(at 100 NO_COLOR=1 --help)" $'\033' "help with NO_COLOR"
hasnt "$(piped --help)" $'\033' "help piped"

[[ $fails -eq 0 ]] || { echo "cli-look: $fails failure(s)" >&2; exit 1; }
echo "cli-look: ok"
