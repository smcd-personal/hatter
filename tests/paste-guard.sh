#!/usr/bin/env bash
# The watcher's paste guard (#409), over a stub cmux and a fake clipboard: no
# cmux, ssh, tmux or real clipboard.
#
#   - the guard rewrites the clipboard only when cmux is in front, the
#     focused tab is mirrored and the text has a CR; with any of those
#     missing it leaves the clipboard alone, and stops before the dearer
#     checks
#   - a concealed or transient clipboard is never rewritten
#   - it is off with "prefs": {"paste_guard": "off"}
#   - its log says only that it acted, with byte counts, never the text
#   - a mirrored tab's answer is kept, a local one for a minute; a clipboard
#     the guard is done with is not looked at again; a look is at most once
#     a second
#   - the CR check reads the clipboard as UTF-8 under launchd's bare locale
#   - on macOS, the osascript layer itself, on a private pasteboard: the
#     rewrite (CRLF, lone CR, UTF-8), secrets, a stale count early or late,
#     a set that fails or throws and puts the old text back, and text with
#     no CR left as it was
#   - under HATTER_WATCH_DRY it looks but does not act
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

want() { printf "$1" | od -An -c | tr -s ' \n' ' '; }

# --- the guard, over a fake clipboard and a stub cmux ----------------------------
# The fake clipboard: its text, change count and kind (plain or secret). Every
# read and rewrite is logged in $calls, as cmux calls are.
clip="$work/clip"; calls="$work/calls"
# pbpaste is the CR check's cheap read. Like the real one it reads a secret
# too, and with no UTF-8 locale it writes nothing for text outside ASCII.
# The watcher runs with no locale at all, as under launchd.
unset HATTER_PASTEBOARD LANG LC_ALL LC_CTYPE
pbpaste() {
    echo "read pbpaste" >> "$calls"
    if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" != *UTF-8* ]] && LC_ALL=C grep -q '[^ -~[:space:]]' "$clip"; then
        return 0
    fi
    cat "$clip"
}
clip_set() { printf "$1" > "$clip"; echo "${2:-plain}" > "$clip.kind"; echo $(( $(cat "$clip.count" 2>/dev/null || echo 0) + 1 )) > "$clip.count"; }
clip_bytes() { od -An -c < "$clip" | tr -s ' \n' ' '; }
# Someone copies something new just before or just after the guard's probe.
change_before_probe=""; change_after_probe=""; change_kind=plain
paste_probe() {
    echo probe >> "$calls"
    [[ -z "$change_before_probe" ]] || clip_set "$change_before_probe" "$change_kind"
    echo "$(cat "$clip.count") $(cat "$clip.kind")"
    [[ -z "$change_after_probe" ]] || clip_set "$change_after_probe" "$change_kind"
}
paste_read() { echo "read osascript" >> "$calls"; [[ "$(cat "$clip.kind")" != secret ]] || return 2; cat "$clip"; }
# The fake of the osascript fix mode, with its answers. text_missing: the
# clipboard's text type gives nothing, though pbpaste saw a CR.
fail_set=""; text_missing=""
paste_fix() {
    # Nothing but the change count may ever be an argument.
    [[ $# == 1 && "$1" =~ ^[0-9]+$ ]] || { echo "badargs"; return 0; }
    echo "fix $1" >> "$calls"
    [[ "$(cat "$clip.count")" == "$1" ]] || { echo changed; return 0; }
    [[ "$(cat "$clip.kind")" != secret ]] || { echo secret; return 0; }
    [[ -s "$clip" && -z "$text_missing" ]] || { echo empty; return 0; }
    LC_ALL=C grep -q $'\r' "$clip" || { echo nocr; return 0; }
    [[ -z "$fail_set" ]] || { echo refused; return 0; }
    local before after
    before=$(wc -c < "$clip" | tr -d ' ')
    LC_ALL=C perl -0777 -pe 's/\r\n?/\n/g' "$clip" > "$clip.new" && mv "$clip.new" "$clip"
    after=$(wc -c < "$clip" | tr -d ' ')
    echo $(( $(cat "$clip.count") + 1 )) > "$clip.count"
    echo "ok $before $after"
}

# The stub cmux: window W1 shows "dev", mirrored from h1, with tab SF-M, plus
# a local tab SF-L in the same workspace; the focused tab is $focus.
focus="SF-M"; browser=false; map_extra=""; map_fail=""; map_mirrored=true
fixture_tree='{"windows":[{"id":"W1","workspaces":[{"id":"WS1","title":"dev"}]}]}'
cmux() {
    local a=("$@")
    [[ "${a[0]}" != --id-format ]] || a=("${a[@]:2}")
    printf '%s\n' "${a[*]}" >> "$calls"
    case "${a[0]}" in
        identify) jq -nc --arg s "$focus" --argjson b "$browser" \
                      '{focused: {window_id: "W1", workspace_id: "WS1", surface_id: $s, is_browser_surface: $b}}' ;;
        tree) printf '%s' "$fixture_tree" ;;
        rpc) [[ "${a[1]}" == remote.tmux.pane_surfaces && -z "$map_fail" ]] || return 1
             [[ "$(jq -r '"\(.host) \(.session)"' <<<"${a[2]}")" == "u@h1.example.com dev" ]] || return 1
             jq -nc --arg x "$map_extra" --argjson m "$map_mirrored" '{mirrored: $m, panes: ([{surface_id: "sf-m", window_id: "@1"}]
                 + (if $x == "" then [] else [{surface_id: $x, window_id: "@2"}] end))}' ;;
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
    WATCH_PASTE_MIRRORED=""; WATCH_PASTE_LOCAL=""; WATCH_PASTE_DONE=""
    focus="SF-M"; browser=false; map_extra=""; map_fail=""; map_mirrored=true
    unset HATTER_WATCH_DRY
    change_before_probe=""; change_after_probe=""; change_kind=plain; fail_set=""; text_missing=""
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
expect "taken: the probe, then one fix, and no other read" \
    "$(is "$(grep -E '^(probe|fix|read osascript)' "$calls" | tr '\n' ',')" "probe,fix 1,")"

look
expect "after the rewrite: no CR, so cmux is not asked" "$(is "$(asked identify)" "0")"
expect "after the rewrite: nothing logged" "$(is "$out" "")"

reset; clip_set 'a\rb\rc'
look
expect "taken: a lone CR is rewritten" "$(is "$(clip_bytes)" "$(want 'a\nb\nc')")"

# The CR check, under launchd's bare locale, on text with characters outside
# ASCII: pbpaste is asked for UTF-8, or it would see nothing.
reset; clip_set 'caf\xc3\xa9 \xf0\x9f\x98\x80\r\nb'
look
expect "outside ASCII: the CR is seen and rewritten" "$(is "$(clip_bytes)" "$(want 'caf\xc3\xa9 \xf0\x9f\x98\x80\nb')")"
expect "outside ASCII: with no locale at all" "$(is "${LANG:-}${LC_ALL:-}${LC_CTYPE:-}" "")"
reset; clip_set 'plain ascii\r\n'
look
expect "ASCII only: rewritten too" "$(is "$(clip_bytes)" "$(want 'plain ascii\n')")"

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
expect "LF only: nothing rewritten" "$(is "$(asked fix)" "0")"
reset; clip_set ''
look
expect "empty: untouched, nothing rewritten" "$(is "$(clip_bytes)/$(asked fix)" "/0")"

# Not taken: a local tab, even in a mirrored workspace, and a browser tab.
reset; clip_set 'a\r\nb'; focus="SF-L"
look
expect "local tab: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"
expect "local tab: the clipboard's kind is not asked" "$(is "$(asked probe)" "0")"
expect "local tab: nothing logged" "$(is "$out" "")"
tick=$((tick + 58)); look
expect "local tab: the answer is kept for a minute, cmux is not asked for maps again" \
    "$(is "$(asked identify)/$(asked tree)/$(asked rpc)" "1/0/0")"
# A minute on, it is asked again: a new tab, or a mirror reconnecting after a
# wake, may be missing from cmux's map for a while. Now it is there.
map_extra="sf-l"; look
expect "local tab: after a minute, asked again" "$(is "$(asked tree)/$(asked rpc)" "1/1")"
expect "local tab: now in the map, rewritten" "$(is "$(clip_bytes)" "$(want 'a\nb')")"
reset; clip_set 'a\r\nb'; focus="SF-L"; look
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
expect "secret: nothing rewritten" "$(is "$(asked fix)" "0")"
expect "secret: nothing logged" "$(is "$out" "")"
expect "secret: read only by the CR check" "$(is "$(asked 'read pbpaste')/$(asked 'read osascript')" "1/0")"

# The clipboard changes between the probe and the fix: the new copy is left
# alone, and that is no failure. The next look, on the new copy, rewrites it.
reset; clip_set 'a\r\nb'; change_after_probe='new\r\ncopy'
look
expect "changed under it: the new copy is untouched" "$(is "$(clip_bytes)" "$(want 'new\r\ncopy')")"
expect "changed under it: nothing logged" "$(is "$out" "")"
change_after_probe=""; look
expect "changed under it: the next look rewrites the new copy" "$(is "$(clip_bytes)" "$(want 'new\ncopy')")"

# A new copy with no CR (a rich copy, say) lands after the CR check but
# before the probe, so the fix sees the count it was given: "nocr", and the
# copy is left as it was, with no record.
reset; clip_set 'a\r\nb'; change_before_probe='rich\ntext'
look
expect "changed to no CR: the fix was asked" "$(is "$(asked fix)" "1")"
expect "changed to no CR: untouched" "$(is "$(clip_bytes)" "$(want 'rich\ntext')")"
expect "changed to no CR: nothing logged, no run record" \
    "$(is "$out/$([[ -e "$AUTOSAVE_DIR/history.jsonl" ]] && echo record)" "/")"

# It turns into a password manager's copy after the probe: "changed", then
# the next look's probe sees the secret. No record either way.
reset; clip_set 'a\r\nb'; change_after_probe='pw\r\nx'; change_kind=secret
look; change_after_probe=""; look
expect "turned secret: untouched" "$(is "$(clip_bytes)" "$(want 'pw\r\nx')")"
expect "turned secret: no run record" "$(is "$([[ -e "$AUTOSAVE_DIR/history.jsonl" ]] && echo record)" "")"

# pbpaste sees a CR, but the clipboard's text type gives nothing: "empty".
# No record, and the guard is done with that copy: it is not tried every
# second. A new copy is looked at as usual.
reset; clip_set 'a\r\nb'; text_missing=1
look
expect "no text: nothing logged, no run record" \
    "$(is "$out/$([[ -e "$AUTOSAVE_DIR/history.jsonl" ]] && echo record)" "/")"
look
expect "no text: not tried again on the same copy" "$(is "$(asked fix)" "0")"
text_missing=""; clip_set 'c\r\nd'; look
expect "no text: a new copy is rewritten" "$(is "$(clip_bytes)" "$(want 'c\nd')")"

# A rewrite that fails is logged once, and not tried again on the same copy.
reset; clip_set 'a\r\nb'; fail_set=1
look
expect "failed: logged, with why" \
    "$(is "$(sed -E 's/^[0-9-]+ [0-9:]+ watch: //' <<<"$out")" \
          "paste guard: the clipboard has carriage returns, but could not rewrite it (refused)")"
look
expect "failed: not tried again on the same copy" "$(is "$(asked fix)/$out" "0/")"
fail_set=""; clip_set 'c\r\nd'; look
expect "failed: a new copy is tried" "$(is "$(clip_bytes)" "$(want 'c\nd')")"

# At most one look a second.
reset; clip_set 'a\nb'; look; : > "$calls"; watch_paste_guard "$tick"
expect "once a second: a second look in the same second does nothing" "$(is "$(wc -l < "$calls" | tr -d ' ')" "0")"

# cmux cannot give the pane map: no answer, so the tab is not kept as local,
# and the next look asks again. Once the map answers, it is rewritten.
reset; clip_set 'a\r\nb'; map_fail=1
look
expect "map fails: untouched, nothing kept as local" "$(is "$(clip_bytes)/$WATCH_PASTE_LOCAL" "$(want 'a\r\nb')/")"
map_fail=""; look
expect "map fails: the next look asks again, and rewrites" "$(is "$(asked rpc)/$(clip_bytes)" "1/$(want 'a\nb')")"

# A map that lists the tab but says the session is not mirrored is no mirror.
reset; clip_set 'a\r\nb'; map_mirrored=false
look
expect "not mirrored by the map: untouched" "$(is "$(clip_bytes)" "$(want 'a\r\nb')")"

# What is kept is kept to a bound: past 200 answers it starts again.
reset; clip_set 'a\r\nb'; focus="SF-L"
for i in 1 2 3 4 5; do WATCH_PASTE_LOCAL+="SF-OLD$i"$'\t'"$((tick + 1000))"$'\n'; done
look
expect "bound: under 200, the answers kept stay" "$(is "$(grep -c . <<<"$WATCH_PASTE_LOCAL")" "6")"
reset; clip_set 'a\r\nb'; focus="SF-L"
for i in $(seq 200); do WATCH_PASTE_LOCAL+="SF-OLD$i"$'\t'"$((tick + 1000))"$'\n'; done
look
expect "bound: at 200, they go, and only this tab's is kept" "$(is "$(grep -c . <<<"$WATCH_PASTE_LOCAL")" "1")"

# A dry run looks but does not act, and says what it would do.
reset; clip_set 'a\r\nb'; export HATTER_WATCH_DRY=1
look
expect "dry run: untouched, the fix not asked" "$(is "$(clip_bytes)/$(asked fix)" "$(want 'a\r\nb')/0")"
expect "dry run: says what it would do, no run record" \
    "$(is "$out/$([[ -e "$AUTOSAVE_DIR/history.jsonl" ]] && echo record)" "paste guard dev/")"
look
expect "dry run: said once a copy" "$(is "$out" "")"
unset HATTER_WATCH_DRY

# --- which hats could mirror a session ------------------------------------------
# A group with no hat that records the session (as "Unassigned" can) adds no
# host, and does not lose the real one.
reset
printf '%s\n' '{"version":3,"hats":{"h1":{"ssh":"u@h1.example.com"},"h2":{"ssh":"u@h2.example.com"},
  "h3":{"ssh":"u@h3.example.com","disabled":true}},
  "groups":{"Unassigned":{"sessions":{"dev":{}}},"G":{"hat":"h2","sessions":{"x":{}}},
            "H":{"hat":"h1","sessions":{"dev":{}}}}}' > "$conf"
expect "hosts: a hatless group adds none, the recording hat comes first, disabled hats never" \
    "$(is "$(paste_hosts dev | tr '\n' ,)" "u@h1.example.com,u@h2.example.com,")"
clip_set 'a\r\nb'; look
expect "hosts: with a hatless group, the mirrored tab is still found" "$(is "$(clip_bytes)" "$(want 'a\nb')")"

# A config hatter cannot read is no answer: the tab is not kept as local.
reset; printf '{ not json\n' > "$conf"; clip_set 'a\r\nb'
look; look
expect "hosts unreadable: asked again on the next look" "$(is "$(asked tree)" "1")"
expect "hosts unreadable: nothing kept as local" "$(is "$WATCH_PASTE_LOCAL" "")"
config_on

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
    unset -f paste_probe paste_read paste_fix
    eval "$(grep -E '^paste_(probe|read|fix)\(\)' "$lib")"
    pbname="hatter-test-$$-$RANDOM"
    export HATTER_PASTEBOARD=$pbname
    # pb_set <text, R for CR and N for LF> [extra type...]: each extra type
    # holds the string "extra".
    pb_set() {
        [[ -n "${HATTER_PASTEBOARD:-}" ]] || { echo "no private pasteboard" >&2; exit 1; }
        osascript -l JavaScript -e 'ObjC.import("AppKit");
          function run(argv) {
            var pb = $.NSPasteboard.pasteboardWithName($.NSProcessInfo.processInfo.environment.objectForKey("HATTER_PASTEBOARD"));
            var types = ["public.utf8-plain-text"].concat(argv.slice(1));
            pb.clearContents; pb.declareTypesOwner($(types), $());
            pb.setStringForType($(argv[0].replace(/R/g, "\r").replace(/N/g, "\n")), "public.utf8-plain-text");
            for (var i = 1; i < types.length; i++) pb.setStringForType($("extra"), types[i]);
            return "";
          }' "$@" >/dev/null 2>&1
    }
    # pb_extra <type>: what that type holds.
    pb_extra() {
        osascript -l JavaScript -e 'ObjC.import("AppKit");
          function run(argv) {
            var pb = $.NSPasteboard.pasteboardWithName($.NSProcessInfo.processInfo.environment.objectForKey("HATTER_PASTEBOARD"));
            var s = pb.stringForType(argv[0]);
            return s.isNil() ? "(none)" : s.js;
          }' "$1" 2>/dev/null
    }
    count() { local p; p=$(paste_probe); printf '%s' "${p%% *}"; }
    bytes() { paste_read | od -An -c | tr -s ' \n' ' '; }
    if pb_set 'aRNbRc' && [[ "$(paste_probe)" == *" plain" ]]; then
        expect "macOS: a CR is seen" "$(paste_has_cr && echo y || echo n)"
        c=$(count)
        expect "macOS: CRLF and a lone CR, rewritten" "$(is "$(paste_fix "$c")" "ok 6 5")"
        expect "macOS: read back" "$(is "$(bytes)" "$(want 'a\nb\nc')")"
        expect "macOS: no CR now" "$(paste_has_cr && echo n || echo y)"
        expect "macOS: a stale count changes nothing" "$(is "$(paste_fix "$c")" "changed")"
        pb_set 'aRRNbR'
        expect "macOS: CR CR LF is two line ends, a CR at the end one" "$(is "$(paste_fix "$(count)")/$(bytes)" "ok 6 5/$(want 'a\n\nb\n')")"
        pb_set 'café 😀RNb'
        expect "macOS: UTF-8 with an emoji survives, counted in bytes" \
            "$(is "$(paste_fix "$(count)")/$(bytes)" "ok 13 12/$(want 'caf\xc3\xa9 \xf0\x9f\x98\x80\nb')")"
        for t in org.nspasteboard.ConcealedType org.nspasteboard.TransientType; do
            pb_set 'pwRNx' "$t"
            p=$(paste_probe)
            expect "macOS: $t is a secret" "$(is "${p#* }" "secret")"
            expect "macOS: $t is not read" "$(is "$(paste_read | wc -c | tr -d ' ')" "0")"
            expect "macOS: $t is not rewritten" "$(is "$(paste_fix "${p%% *}")/$(pb_extra public.utf8-plain-text | od -An -c | tr -s ' \n' ' ')" "secret/$(want 'pw\r\nx\n')")"
        done
        pb_set ''
        expect "macOS: no text, nothing done" "$(is "$(paste_fix "$(count)")" "empty")"
        # Text with no CR is left as it was, its other types too.
        pb_set 'richNtext' public.html
        c=$(count)
        expect "macOS: no CR, nothing done" "$(is "$(paste_fix "$c")" "nocr")"
        expect "macOS: no CR, the clipboard is the same copy" "$(is "$(count)" "$c")"
        expect "macOS: no CR, its other types kept" "$(is "$(pb_extra public.html)" "extra")"
        # A set that fails puts the old text back rather than leave it empty.
        pb_set 'oldRNtext'
        expect "macOS: a failed set says so" "$(is "$(HATTER_PASTE_HOOK=fail-set paste_fix "$(count)")" "refused")"
        expect "macOS: a failed set puts the old text back" "$(is "$(bytes)" "$(want 'old\r\ntext')")"
        # A set that throws, after the clear, does the same.
        pb_set 'oldRNtext'
        expect "macOS: a set that throws says refused" "$(is "$(HATTER_PASTE_HOOK=throw paste_fix "$(count)")" "refused")"
        expect "macOS: a set that throws puts the old text back" "$(is "$(bytes)" "$(want 'old\r\ntext')")"
        # A copy made while the fix ran, after its first check: left alone.
        pb_set 'oldRNtext'
        expect "macOS: a late copy is changed" "$(is "$(HATTER_PASTE_HOOK=late-copy paste_fix "$(count)")" "changed")"
        expect "macOS: a late copy is left as it was" "$(is "$(paste_read)" "late")"
        pb_set 'oldRNtext'
        expect "macOS: without the failure the set lands" "$(is "$(paste_fix "$(count)")/$(bytes)" "ok 9 8/$(want 'old\ntext')")"
        # The forced failure is never heeded on the real clipboard: with no
        # private pasteboard the script must not look at it. Checked in the
        # script's text, since running it would touch the clipboard.
        expect "macOS: the test hooks need a private pasteboard" \
            "$(grep -q 'hook = (name.isNil() || h.isNil()) ? ""' <<<"$PASTE_JS" && echo y || echo n)"
    else
        echo "skip macOS: no pasteboard to test on here"
    fi
fi

[[ "$fails" == 0 ]] && echo "paste-guard: all passed" || { echo "paste-guard: $fails failed"; exit 1; }
