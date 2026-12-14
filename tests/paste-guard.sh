#!/usr/bin/env bash
# The watcher's paste guard (#409), over a stub cmux and a fake clipboard: no
# cmux, ssh, tmux or real clipboard.
#
#   - paste_guard_fix makes each CRLF and each lone CR LF, and nothing else
#   - the guard rewrites the clipboard only when cmux is in front, the
#     focused tab is mirrored and the text has a CR; with any of those
#     missing it leaves the clipboard alone, and stops before the dearer
#     checks
#   - a concealed or transient clipboard is never read or rewritten
#   - it is off with "prefs": {"paste_guard": "off"}
#   - its log says only that it acted, with byte counts, never the text
#   - a tab's answer is kept, a failed rewrite is not retried on the same
#     clipboard, and a look is at most once a second
#   - on macOS, the osascript layer itself, on a private pasteboard
#
# Needs bash, jq and perl.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
pbname=""
cleanup() {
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
config_on() {
    printf '%s\n' '{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"}},
      "groups":{"G":{"hat":"h1","sessions":{"dev":{}}}}}' > "$conf"
}
config_on
# shellcheck source=/dev/null
source "$lib"
set +e

# --- paste_guard_fix -----------------------------------------------------------
fix() { printf "$1" | paste_guard_fix | od -An -c | tr -s ' \n' ' '; }
want() { printf "$1" | od -An -c | tr -s ' \n' ' '; }
expect "fix: CRLF becomes LF" "$(is "$(fix 'a\r\nb\r\nc')" "$(want 'a\nb\nc')")"
expect "fix: a lone CR becomes LF" "$(is "$(fix 'a\rb\rc\r')" "$(want 'a\nb\nc\n')")"
expect "fix: CR CR LF is two line ends" "$(is "$(fix 'a\r\r\nb')" "$(want 'a\n\nb')")"
expect "fix: LF-only text is untouched" "$(is "$(fix 'a\nb\n\nc')" "$(want 'a\nb\n\nc')")"
expect "fix: no line end is added" "$(is "$(fix 'abc')" "$(want 'abc')")"
expect "fix: empty stays empty" "$(is "$(printf '' | paste_guard_fix | wc -c | tr -d ' ')" "0")"
expect "fix: UTF-8 passes through" "$(is "$(fix 'caf\xc3\xa9\r\n\xe2\x9c\x93')" "$(want 'caf\xc3\xa9\n\xe2\x9c\x93')")"

# --- the guard, over a fake clipboard and a stub cmux ----------------------------
# The fake clipboard: its text, change count and kind (plain or secret). Every
# read and write is logged in $calls, as cmux calls are.
clip="$work/clip"; calls="$work/calls"
# pbpaste is the CR check's cheap read, and like the real one it reads a
# secret too; paste_read is the osascript read, which refuses one.
unset HATTER_PASTEBOARD
pbpaste() { echo "read pbpaste" >> "$calls"; cat "$clip"; }
clip_set() { printf "$1" > "$clip"; echo "${2:-plain}" > "$clip.kind"; echo $(( $(cat "$clip.count" 2>/dev/null || echo 0) + 1 )) > "$clip.count"; }
clip_bytes() { od -An -c < "$clip" | tr -s ' \n' ' '; }
change_on_read=""; change_kind=plain
paste_probe() { echo probe >> "$calls"; echo "$(cat "$clip.count") $(cat "$clip.kind")"; }
paste_read() {
    echo read >> "$calls"
    [[ "$(cat "$clip.kind")" != secret ]] || return 2
    cat "$clip"
    # Someone copies something new once the guard has looked at the kind.
    [[ -z "$change_on_read" ]] || ! grep -q '^probe' "$calls" || clip_set "$change_on_read" "$change_kind"
}
fail_write=""
paste_write() {
    # Nothing but the change count may ever be an argument.
    [[ $# == 1 && "$1" =~ ^[0-9]+$ ]] || { echo "badargs"; return 0; }
    echo "write $1" >> "$calls"
    local text; text=$(cat; echo .); text=${text%.}
    [[ -n "$text" ]] || { echo empty; return 0; }
    [[ -z "$fail_write" ]] || { echo refused; return 0; }
    [[ "$(cat "$clip.count")" == "$1" ]] || { echo changed; return 0; }
    [[ "$(cat "$clip.kind")" != secret ]] || { echo secret; return 0; }
    printf '%s' "$text" > "$clip"
    echo $(( $(cat "$clip.count") + 1 )) > "$clip.count"
    echo "ok $(printf '%s' "$text" | wc -c | tr -d ' ')"
}

# The stub cmux: window W1 shows "dev", mirrored from h1, with tab SF-M, plus
# a local tab SF-L in the same workspace; the focused tab is $focus.
focus="SF-M"; browser=false
fixture_tree='{"windows":[{"id":"W1","workspaces":[{"id":"WS1","title":"dev"}]}]}'
cmux() {
    local a=("$@")
    [[ "${a[0]}" != --id-format ]] || a=("${a[@]:2}")
    printf '%s\n' "${a[*]}" >> "$calls"
    case "${a[0]}" in
        identify) jq -nc --arg s "$focus" --argjson b "$browser" \
                      '{focused: {window_id: "W1", workspace_id: "WS1", surface_id: $s, is_browser_surface: $b}}' ;;
        tree) printf '%s' "$fixture_tree" ;;
        rpc) [[ "${a[1]}" == remote.tmux.pane_surfaces ]] || return 1
             [[ "$(jq -r '"\(.host) \(.session)"' <<<"${a[2]}")" == "u@h1.example.com dev" ]] || return 1
             printf '%s' '{"mirrored":true,"panes":[{"surface_id":"sf-m","window_id":"@1"}]}' ;;
        *) return 1 ;;
    esac
}
have_cmux() { return 0; }
tick=1000
# look: one watcher look, a second after the last; $out is what it logged.
# Never in a subshell: what the guard keeps between looks must survive.
out=""
look() {
    tick=$((tick + 1)); : > "$calls"
    watch_paste_guard "$tick" > "$work/out" 2>&1
    out=$(cat "$work/out")
}
reset() {
    WATCH_PASTE_MIRRORED=""; WATCH_PASTE_LOCAL=""; WATCH_PASTE_FAILED=""
    focus="SF-M"; browser=false; change_on_read=""; change_kind=plain; fail_write=""
    export HATTER_FRONT_APP=$CMUX_BUNDLE
    config_on
    rm -f "$AUTOSAVE_DIR/history.jsonl"
}
asked() { grep -c "^$1" "$calls" | tr -d ' '; }

# Taken: cmux in front, a mirrored tab, CRLF in the clipboard.
reset; clip_set 'SECRETWORD\r\nb\r\nc'
look
expect "taken: CRLF is rewritten" "$(is "$(clip_bytes)" "$(want 'SECRETWORD\nb\nc')")"
expect "taken: the log names the tab and the byte counts" \
    "$(is "$(sed -E 's/^[0-9-]+ [0-9:]+ watch: //' <<<"$out")" \
          "paste guard: made the clipboard's line endings LF for a paste into 'dev' (16 bytes before, 14 after)")"
expect "taken: neither the log nor the run record holds the text" \
    "$(is "$(cat "$AUTOSAVE_DIR/history.jsonl" - <<<"$out" | grep -c SECRETWORD)" "0")"
expect "taken: a run record, kind paste" \
    "$(is "$(jq -r '"\(.kind) \(.outcome) \(.workspace)"' "$AUTOSAVE_DIR/history.jsonl")" "paste ok dev")"
expect "taken: a rewrite asks before it writes" "$(is "$(grep -E '^(probe|write)' "$calls" | tr '\n' ',')" "probe,write 1,")"

look
expect "after the rewrite: no CR, so cmux is not asked" "$(is "$(asked identify)" "0")"
expect "after the rewrite: nothing logged" "$(is "$out" "")"

reset; clip_set 'a\rb\rc'
look
expect "taken: a lone CR is rewritten" "$(is "$(clip_bytes)" "$(want 'a\nb\nc')")"

# Not taken: cmux in the background.
reset; clip_set 'a\r\nb'; export HATTER_FRONT_APP=com.example.browser
look
expect "background: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"
expect "background: the clipboard is not even read" "$(is "$(asked read)" "0")"
expect "background: cmux is not asked" "$(is "$(asked identify)" "0")"
expect "background: nothing logged" "$(is "$out" "")"

# Not taken: turned off.
reset; clip_set 'a\r\nb'
printf '%s\n' '{"version":3,"prefs":{"paste_guard":"off"},"hats":{"h1":{"ssh":"u@h1.example.com"}},
  "groups":{"G":{"hat":"h1","sessions":{"dev":{}}}}}' > "$conf"
look
expect "off: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"
expect "off: the clipboard is not read" "$(is "$(asked read)" "0")"

# Not taken: LF only, and empty.
reset; clip_set 'a\nb\n'
look
expect "LF only: untouched" "$(is "$(clip_bytes)" "$(want 'a\nb\n')")"
expect "LF only: cmux is not asked" "$(is "$(asked identify)" "0")"
expect "LF only: nothing written" "$(is "$(asked write)" "0")"
reset; clip_set ''
look
expect "empty: untouched, nothing written" "$(is "$(clip_bytes)/$(asked write)" "/0")"

# Not taken: a local tab, even in a mirrored workspace, and a browser tab.
reset; clip_set 'a\r\nb'; focus="SF-L"
look
expect "local tab: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"
expect "local tab: the clipboard's kind is not asked" "$(is "$(asked probe)" "0")"
expect "local tab: nothing logged" "$(is "$out" "")"
look
expect "local tab: the answer is kept, cmux is not asked for maps again" \
    "$(is "$(asked identify)/$(asked tree)/$(asked rpc)" "1/0/0")"
focus="SF-M"; look
expect "then the mirrored tab: rewritten" "$(is "$(clip_bytes)" "$(want 'a\nb')")"
reset; clip_set 'a\r\nb'; browser=true
look
expect "browser tab: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"

# A mirrored tab's answer is kept too.
reset; clip_set 'a\r\nb'; look; clip_set 'c\r\nd'; look
expect "mirrored tab: the second look asks cmux only who has focus" \
    "$(is "$(asked identify)/$(asked tree)/$(asked rpc)" "1/0/0")"
expect "mirrored tab: and still rewrites" "$(is "$(clip_bytes)" "$(want 'c\nd')")"

# Not taken: a password manager's clipboard.
# (Which types make one a secret is the osascript layer's: see the end.)
reset; clip_set 'pw\r\nx' secret
look
expect "secret: untouched" "$(is "$(clip_bytes)" "$(want 'pw\r\nx')")"
expect "secret: nothing written" "$(is "$(asked write)" "0")"
expect "secret: nothing logged" "$(is "$out" "")"
expect "secret: read only by the CR check" "$(is "$(grep -c '^read' "$calls" | tr -d ' ')/$(asked 'read$')" "1/0")"

# The clipboard changes while the guard works: the new copy is left alone,
# and that is no failure.
reset; clip_set 'a\r\nb'; change_on_read='new\r\ncopy'
look
expect "changed under it: the new copy is untouched" "$(is "$(clip_bytes)" "$(want 'new\r\ncopy')")"
expect "changed under it: nothing logged" "$(is "$out" "")"
change_on_read=""; look
expect "changed under it: the next look rewrites the new copy" "$(is "$(clip_bytes)" "$(want 'new\ncopy')")"

# It turns into a password manager's copy after the guard looked: the read
# gives nothing, so the write is "empty". No failure: no record, and the next
# copy is looked at as usual.
reset; clip_set 'a\r\nb'; change_on_read='pw\r\nx'; change_kind=secret
look
expect "turned secret: untouched" "$(is "$(clip_bytes)" "$(want 'pw\r\nx')")"
expect "turned secret: the write had nothing" "$(is "$(asked write)" "1")"
expect "turned secret: nothing logged, no run record" \
    "$(is "$out/$([[ -e "$AUTOSAVE_DIR/history.jsonl" ]] && echo record)" "/")"
expect "turned secret: not marked failed" "$(is "$WATCH_PASTE_FAILED" "")"
change_on_read=""; clip_set 'c\r\nd'; look
expect "turned secret: the next copy is rewritten" "$(is "$(clip_bytes)" "$(want 'c\nd')")"

# A rewrite that fails is logged once, and not tried again on the same copy.
reset; clip_set 'a\r\nb'; fail_write=1
look
expect "failed: logged, with why" \
    "$(is "$(sed -E 's/^[0-9-]+ [0-9:]+ watch: //' <<<"$out")" \
          "paste guard: the clipboard has carriage returns, but could not rewrite it (refused)")"
look
expect "failed: not tried again on the same copy" "$(is "$(asked write)/$out" "0/")"
fail_write=""; clip_set 'c\r\nd'; look
expect "failed: a new copy is tried" "$(is "$(clip_bytes)" "$(want 'c\nd')")"

# At most one look a second.
reset; clip_set 'a\nb'; look; : > "$calls"; watch_paste_guard "$tick"
expect "once a second: a second look in the same second does nothing" "$(is "$(wc -l < "$calls" | tr -d ' ')" "0")"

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
# Each look in this shell, not a subshell, so the ASN it keeps survives.
WATCH_PASTE_ASN=""; : > "$calls"
paste_front_is_cmux && r=y || r=n
expect "front: cmux is seen" "$(is "$r" y)"
paste_front_is_cmux; paste_front_is_cmux
expect "front: the same app again costs one call a look" "$(is "$(grep -c '^lsappinfo' "$calls" | tr -d ' ')" "4")"
front_asn="ASN:0x0-0x20:"; front_id=com.example.browser
paste_front_is_cmux && r=y || r=n
expect "front: another app is not cmux" "$(is "$r" n)"
front_id=$CMUX_BUNDLE.helper; front_asn="ASN:0x0-0x30:"
paste_front_is_cmux && r=y || r=n
expect "front: a bundle id that only starts with cmux's is not cmux" "$(is "$r" n)"
unset -f lsappinfo
export HATTER_FRONT_APP=none

# --- where it runs ---------------------------------------------------------------
expect "the watcher's stream looks on events and on quiet seconds alike" \
    "$(is "$(awk '/^watch_stream\(\) \{/ { f = 1 } f && /watch_paste_guard "\$now"/ { n++ } f && /^\}/ { exit } END { print n + 0 }' "$root/bin/hatter")" "2")"
expect "clean-env keeps every test's watcher off the clipboard" \
    "$(is "$(bash -c '. "$1"; printf %s "$HATTER_FRONT_APP"' _ "$root/tests/clean-env.sh")" "none")"

# --- the osascript layer, on macOS, on a private pasteboard ----------------------
if [[ "$(uname -s)" == Darwin ]] && command -v osascript >/dev/null 2>&1; then
    unset -f paste_probe paste_read paste_write
    eval "$(grep -E '^paste_(probe|read|write)\(\)' "$lib")"
    pbname="hatter-test-$$-$RANDOM"
    export HATTER_PASTEBOARD=$pbname
    # pb_set <text, R for CR and N for LF> [extra type]
    pb_set() {
        [[ -n "${HATTER_PASTEBOARD:-}" ]] || { echo "no private pasteboard" >&2; exit 1; }
        osascript -l JavaScript -e 'ObjC.import("AppKit");
          function run(argv) {
            var pb = $.NSPasteboard.pasteboardWithName($.NSProcessInfo.processInfo.environment.objectForKey("HATTER_PASTEBOARD"));
            var types = ["public.utf8-plain-text"].concat(argv.slice(1));
            pb.clearContents; pb.declareTypesOwner($(types), $());
            pb.setStringForType($(argv[0].replace(/R/g, "\r").replace(/N/g, "\n")), "public.utf8-plain-text");
            for (var i = 1; i < types.length; i++) pb.setStringForType($(""), types[i]);
            return "";
          }' "$@" >/dev/null 2>&1
    }
    if pb_set 'aRNbRc' && [[ "$(paste_probe)" == *" plain" ]]; then
        expect "macOS: a CR is seen" "$(paste_has_cr && echo y || echo n)"
        count=$(paste_probe); count=${count%% *}
        expect "macOS: written" "$(is "$(paste_read | paste_guard_fix | paste_write "$count")" "ok 5")"
        expect "macOS: read back" "$(is "$(paste_read | od -An -c | tr -s ' \n' ' ')" "$(want 'a\nb\nc')")"
        expect "macOS: no CR now" "$(paste_has_cr && echo n || echo y)"
        expect "macOS: a stale count writes nothing" "$(is "$(printf x | paste_write "$count")" "changed")"
        pb_set 'caféRN' && expect "macOS: UTF-8 survives" \
            "$(is "$(paste_read | paste_guard_fix | od -An -c | tr -s ' \n' ' ')" "$(want 'caf\xc3\xa9\n')")"
        for t in org.nspasteboard.ConcealedType org.nspasteboard.TransientType; do
            pb_set 'pwRNx' "$t"
            p=$(paste_probe)
            expect "macOS: $t is a secret" "$(is "${p#* }" "secret")"
            expect "macOS: $t is not read" "$(is "$(paste_read | wc -c | tr -d ' ')" "0")"
            expect "macOS: $t is not written" "$(is "$(printf x | paste_write "${p%% *}")" "secret")"
        done
        pb_set 'aRb'; p=$(paste_probe)
        expect "macOS: empty input writes nothing" "$(is "$(printf '' | paste_write "${p%% *}")" "empty")"
        # A set that fails puts the old text back rather than leave it empty.
        pb_set 'oldRNtext'; p=$(paste_probe)
        expect "macOS: a failed set says so" \
            "$(is "$(printf 'new' | HATTER_PASTE_FAIL_SET=1 paste_write "${p%% *}")" "refused")"
        expect "macOS: a failed set puts the old text back" \
            "$(is "$(paste_read | od -An -c | tr -s ' \n' ' ')" "$(want 'old\r\ntext')")"
        pb_set 'oldRNtext'; p=$(paste_probe)
        expect "macOS: without the failure the set lands" \
            "$(is "$(printf 'new' | paste_write "${p%% *}")/$(paste_read)" "ok 3/new")"
        # The forced failure is never heeded on the real clipboard: with no
        # private pasteboard the script must not look at it. Checked in the
        # script's text, since running it would touch the clipboard.
        expect "macOS: the forced failure needs a private pasteboard" \
            "$(grep -q 'fail = !name.isNil() && ' <<<"$PASTE_JS" && echo y || echo n)"
    else
        echo "skip macOS: no pasteboard to test on here"
    fi
fi

[[ "$fails" == 0 ]] && echo "paste-guard: all passed" || { echo "paste-guard: $fails failed"; exit 1; }
