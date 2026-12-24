#!/usr/bin/env bash
# hatter app install (#442): download the desktop app CI publishes and put it
# in the app directory. The release is a local directory read through file://,
# holding the zip and the commit it was built from. Covers a first install, a
# matching commit that skips the download, a new commit that replaces the app,
# a broken zip that leaves the installed app alone, a deleted app with a
# matching record, and --force.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

rel="$work/release"
apps="$work/Applications"
mkdir -p "$work/home" "$rel"
marker="$work/home/.local/state/hatter/app-commit"

# publish <commit>: a hatter.app whose binary says which commit it is, zipped
# with hatter.app at the top, as CI's `ditto -c -k --keepParent` makes it.
publish() {
    python3 - "$rel/hatter-macos.zip" "$1" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("hatter.app/Contents/Info.plist", "<plist/>\n")
    z.writestr("hatter.app/Contents/MacOS/hatter-gui", "build " + sys.argv[2] + "\n")
PY
    echo "$1" > "$rel/hatter-macos.commit"
}

hatter() {
    HOME="$work/home" HATTER_APP_DIR="$apps" HATTER_APP_URL="file://$rel" \
        bash "$root/bin/hatter" "$@" </dev/null 2>&1
}
built() { cat "$apps/hatter.app/Contents/MacOS/hatter-gui" 2>/dev/null; }
no_leftovers() {
    local left
    left=$(find "$apps" -maxdepth 1 -name '.hatter.app*')
    [[ -z "$left" ]] || fail "$1: left behind: $left"
}

A=aaaaaaa1111111 B=bbbbbbb2222222 C=ccccccc3333333

# --- first install ---------------------------------------------------------
publish "$A"
out=$(hatter app install) || fail "first: exited non-zero:
$out"
grep -q "Installed hatter.app aaaaaaa" <<<"$out" || fail "first: $out"
[[ "$(built)" == "build $A" ]] || fail "first: app is '$(built)'"
[[ "$(cat "$marker")" == "$A" ]] || fail "first: record is not $A"
no_leftovers first

# --- same commit: current, and no download (the zip is gone) ---------------
rm "$rel/hatter-macos.zip"
out=$(hatter app install) || fail "current: exited non-zero:
$out"
grep -q "hatter.app is current: aaaaaaa" <<<"$out" || fail "current: $out"
[[ "$(built)" == "build $A" ]] || fail "current: app changed"

# --- a new commit replaces the app -----------------------------------------
publish "$B"
out=$(hatter app install) || fail "new: exited non-zero:
$out"
grep -q "Updated hatter.app: aaaaaaa -> bbbbbbb" <<<"$out" || fail "new: $out"
[[ "$(built)" == "build $B" ]] || fail "new: app is '$(built)'"
[[ "$(cat "$marker")" == "$B" ]] || fail "new: record is not $B"
no_leftovers new

# --- a broken zip fails and leaves the installed app and record alone ------
echo "not a zip" > "$rel/hatter-macos.zip"
echo "$C" > "$rel/hatter-macos.commit"
if out=$(hatter app install); then fail "broken zip: exited 0:
$out"; fi
grep -q "is unchanged" <<<"$out" || fail "broken zip: $out"
[[ "$(built)" == "build $B" ]] || fail "broken zip: app is '$(built)'"
[[ "$(cat "$marker")" == "$B" ]] || fail "broken zip: record changed"
no_leftovers "broken zip"

# --- a missing zip, and a commit file that is not a commit, also fail ------
rm "$rel/hatter-macos.zip"
if out=$(hatter app install); then fail "missing zip: exited 0:
$out"; fi
grep -q "could not download" <<<"$out" || fail "missing zip: $out"
echo "<html>" > "$rel/hatter-macos.commit"
if out=$(hatter app install); then fail "bad commit: exited 0:
$out"; fi
grep -q "does not name a commit" <<<"$out" || fail "bad commit: $out"
[[ "$(built)" == "build $B" ]] || fail "failures changed the app"
no_leftovers failures

# --- an interrupted swap: the old app aside, none in place -----------------
# The next run puts it back before anything else, so a failed download still
# leaves an app installed.
mv "$apps/hatter.app" "$apps/.hatter.app.old"
if out=$(hatter app install); then fail "interrupted: exited 0:
$out"; fi
[[ "$(built)" == "build $B" ]] || fail "interrupted: app not restored: '$(built)'"
no_leftovers interrupted

# --- a deleted app is installed again though the record matches ------------
publish "$B"
rm -rf "$work/Applications/hatter.app"
out=$(hatter app install) || fail "deleted: exited non-zero:
$out"
grep -q "Installed hatter.app bbbbbbb" <<<"$out" || fail "deleted: $out"
[[ "$(built)" == "build $B" ]] || fail "deleted: not reinstalled"

# --- --force installs over a current app -----------------------------------
echo "local" > "$apps/hatter.app/Contents/MacOS/hatter-gui"
out=$(hatter app install --force) || fail "force: exited non-zero:
$out"
[[ "$(built)" == "build $B" ]] || fail "force: app is '$(built)'"

# --- help ------------------------------------------------------------------
hatter help app | grep -q "hatter app install \[--force\]" || fail "no help for app"
hatter app | grep -q "hatter app install" || fail "bare app does not show help"
hatter --help | grep -q "^  app install" || fail "command list does not name app"
if hatter app frob >/dev/null; then fail "unknown subcommand exited 0"; fi

echo "ok: app-install"
