#!/usr/bin/env bash
# hatter's version (#440): `hatter version`, --version and -V print
# HATTER_VERSION and nothing else, on a machine with no jq and with a config
# that does not load, and write nothing. The help and the rack's title show the
# same number, and the title rule keeps its width.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

v=$(sed -n 's/^HATTER_VERSION=//p' "$root/bin/hatter")
[[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "HATTER_VERSION is not one X.Y.Z: '$v'"

# jq is there but broken, so a version that reached the config would fail.
mkdir -p "$work/bin" "$work/home/.config/hatter" "$work/empty"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/jq"
chmod +x "$work/bin/jq"
echo 'not json' > "$work/home/.config/hatter/config.json"
for home in "$work/home" "$work/empty"; do
    for a in version --version -V; do
        out=$(HOME="$home" PATH="$work/bin:$PATH" bash "$root/bin/hatter" "$a" 2>&1) \
            || fail "$a: exited non-zero: $out"
        [[ "$out" == "hatter $v" ]] || fail "$a: want 'hatter $v', got '$out'"
    done
done
[[ "$(cat "$work/home/.config/hatter/config.json")" == "not json" ]] || fail "changed the config"
[[ -z "$(ls -A "$work/empty")" ]] || fail "wrote into an empty home"

out=$(HOME="$work/empty" bash "$root/bin/hatter" version --help)
grep -q '^hatter version$' <<<"$out" || fail "version --help: $out"
out=$(HOME="$work/empty" bash "$root/bin/hatter" --help)
# The line before the summary: a first run says it seeded a config above both.
grep -B1 '^hatter - ' <<<"$out" | head -1 | grep -qx "hatter $v" \
    || fail "--help does not start with the version"
# Nothing is written after the text, so a reader that stops at a match in it
# does not kill hatter with SIGPIPE.
sed -n '/^usage_main() {$/,/^}$/p' "$root/bin/hatter" | tail -2 | head -1 | grep -qx USAGE \
    || fail "usage_main writes something after the help text"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    HOME="$work/empty" bash "$root/bin/hatter" --help | grep -q '^  update' \
        || fail "--help into grep -q failed"
done
grep -q '^  version ' <<<"$out" || fail "command list does not name version"

# The rack's title, drawn by its own function, in both styles. Everything
# above main is definitions; main itself is never run.
sed '/^# -* main$/,$d' "$root/bin/hatter" > "$work/hatter-lib.sh"
title() {  # <plain 0|1> <columns>
    bash -c 'source "$1"; PLAIN=$2; COLS=$3
        C_RULE="" C_R="" C_B="" C_DIM="" EDIT_CACHE=""
        term_cols() { echo "$COLS"; }
        edit_header "" HATS caption' _ "$work/hatter-lib.sh" "$1" "$2" \
        | sed $'s/\033\\[[0-9;?]*[A-Za-z]//g' | sed -n 1p
}
[[ "$(title 1 100)" == "hatter rack $v" ]] || fail "plain title: $(title 1 100)"
for cols in 100 40; do
    out=$(title 0 "$cols")
    [[ "$out" == *" hatter rack $v "* ]] || fail "title at $cols: $out"
    want=$cols; [[ $want -le 58 ]] || want=58
    n=$(python3 -c 'import sys; print(len(sys.stdin.buffer.read().decode().rstrip("\n")))' <<<"$out")
    [[ "$n" == "$want" ]] || fail "title at $cols columns is $n wide, not $want: $out"
done

echo "ok: version"
