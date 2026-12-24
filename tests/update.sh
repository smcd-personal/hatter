#!/usr/bin/env bash
# hatter update (#425): pull main into a source checkout and install its
# bin/hatter over the running copy, by replacing the file. Covers the first-run
# clone, a fast-forward, already current, --check (with and without an
# update), and the refusals: local changes, off main, and a checkout that
# cannot fast-forward. Each refusal leaves the installed copy untouched.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
mkdir -p "$work/home" "$work/inst/bin" "$work/inst/share/man/man1"

# An upstream repo whose main carries this checkout's hatter. A later commit
# appends a comment, which is what "a newer hatter" looks like here.
up="$work/upstream"
git init -q -b main "$up"
mkdir -p "$up/bin" "$up/tools"
cp "$root/bin/hatter" "$up/bin/hatter"
cp "$root/tools/manpage.py" "$up/tools/manpage.py"
cp "$root/README.md" "$up/README.md"
git -C "$up" add -A && git -C "$up" commit -qm one
bump() {
    echo "# $1" >> "$up/bin/hatter"
    git -C "$up" commit -qam "$1"
}

inst="$work/inst/bin/hatter"
cp "$root/bin/hatter" "$inst"
chmod 755 "$inst"
src="$work/home/.local/share/hatter/src"

# Runs the installed copy, as a person would, with the test's HOME.
hatter() {
    HOME="$work/home" HATTER_REPO_URL="$up" PATH="$work/inst/bin:$PATH" \
        bash "$inst" "$@" </dev/null 2>&1
}

# --- --check with no checkout: says it would clone, clones nothing ----------
out=$(hatter update --check) || fail "check, no checkout: exited non-zero:
$out"
grep -q "will clone" <<<"$out" || fail "check, no checkout: $out"
[[ ! -e "$src" ]] || fail "check, no checkout: made $src"

# --- first run: clones, and the copies already match ------------------------
out=$(hatter update) || fail "first run: exited non-zero:
$out"
grep -q "Cloning" <<<"$out" || fail "first run did not clone: $out"
grep -q "already current" <<<"$out" || fail "first run not current: $out"
[[ -d "$src/.git" ]] || fail "first run: no checkout at $src"

# --- --check with an update waiting: says so, changes nothing ---------------
bump two
before=$(git -C "$src" rev-parse HEAD)
cp "$inst" "$work/inst.before"
out=$(hatter update --check) || fail "check: exited non-zero:
$out"
grep -q "Update available" <<<"$out" || fail "check: no update reported: $out"
grep -q "1 commit" <<<"$out" || fail "check: count missing: $out"
[[ "$(git -C "$src" rev-parse HEAD)" == "$before" ]] || fail "check moved the checkout"
cmp -s "$inst" "$work/inst.before" || fail "check changed the installed copy"

# --- fast-forward: installs by replacing the file, says old and new ---------
# A man page next to the install is rewritten too.
echo stale > "$work/inst/share/man/man1/hatter.1"
# The old file is held open, as a running hatter holds it: replacing the file
# leaves these bytes as they were, rewriting it in place would not.
cp "$inst" "$work/inst.before"
exec 9<"$inst"
out=$(hatter update) || fail "update: exited non-zero:
$out"
grep -q "Updated hatter: .* -> .* (1 commit(s))" <<<"$out" || fail "update: $out"
cmp -s "$inst" "$up/bin/hatter" || fail "update: installed copy is not main's"
[[ -x "$inst" ]] || fail "update: installed copy is not executable"
cmp -s <(cat <&9) "$work/inst.before" || fail "update rewrote the file in place: a running copy would break"
exec 9<&-
grep -q '^\.TH' "$work/inst/share/man/man1/hatter.1" || fail "update: man page not rewritten"

# --- already current: changes nothing ---------------------------------------
cp "$inst" "$work/inst.before"
out=$(hatter update) || fail "current: exited non-zero:
$out"
grep -q "already current" <<<"$out" || fail "current: $out"
out=$(hatter update --check) || fail "check current: exited non-zero"
grep -q "hatter is current" <<<"$out" || fail "check current: $out"

# --- refusals: each exits non-zero and leaves the install alone -------------
refuse() {  # <label> <expected text>
    bump "$1"
    cp "$inst" "$work/inst.before"
    local out
    if out=$(hatter update); then fail "$1: exited 0:
$out"; fi
    grep -q "$2" <<<"$out" || fail "$1: wrong reason: $out"
    cmp -s "$inst" "$work/inst.before" || fail "$1: changed the installed copy"
}

echo local >> "$src/README.md"
refuse dirty "local changes"
git -C "$src" checkout -q -- README.md

git -C "$src" switch -q -c side
refuse off-main "not main"
git -C "$src" switch -q main
git -C "$src" checkout -q --detach
refuse detached "detached HEAD"
git -C "$src" switch -q main

echo mine > "$src/mine.txt"
git -C "$src" add mine.txt && git -C "$src" commit -qm mine
refuse diverged "cannot fast-forward"
git -C "$src" reset -q --hard origin/main

# --- the installed copy already matches main, the checkout is behind --------
# Fast-forwards the checkout; nothing to install.
git -C "$src" reset -q --hard HEAD~1
cp "$up/bin/hatter" "$inst"
out=$(hatter update) || fail "behind, copy current: exited non-zero:
$out"
grep -q "already current" <<<"$out" || fail "behind, copy current: $out"
[[ "$(git -C "$src" rev-parse HEAD)" == "$(git -C "$up" rev-parse HEAD)" ]] \
    || fail "behind, copy current: checkout not fast-forwarded"

# --- checkout current, installed copy differs: installs it ------------------
echo "# local edit" >> "$inst"
out=$(hatter update --check) || fail "check, copy differs: exited non-zero"
grep -q "Update available" <<<"$out" || fail "check, copy differs: $out"
out=$(hatter update) || fail "copy differs: exited non-zero:
$out"
grep -q "it differed from main" <<<"$out" || fail "copy differs: $out"
cmp -s "$inst" "$up/bin/hatter" || fail "copy differs: not installed"

# --- an installed link, or a copy git tracks, is refused untouched ----------
mkdir -p "$work/linked"
ln -s "$inst" "$work/linked/hatter"
out=$(HOME="$work/home" HATTER_REPO_URL="$up" bash "$work/linked/hatter" update 2>&1) \
    && fail "symlink: exited 0"
grep -q "is a link to" <<<"$out" || fail "symlink: $out"
[[ -L "$work/linked/hatter" ]] || fail "symlink: replaced the link"
cp "$src/bin/hatter" "$work/src.before"
out=$(HOME="$work/home" HATTER_REPO_URL="$up" bash "$src/bin/hatter" update 2>&1) \
    && fail "tracked copy: exited 0"
grep -q "file in a git checkout" <<<"$out" || fail "tracked copy: $out"
cmp -s "$src/bin/hatter" "$work/src.before" || fail "tracked copy: changed it"

# --- `bash hatter` in the install directory updates that file, not PATH's ---
mkdir -p "$work/other"
cp "$inst" "$work/other/hatter"
echo "# older" >> "$work/other/hatter"
cp "$inst" "$work/inst.before"
out=$(cd "$work/other" && HOME="$work/home" HATTER_REPO_URL="$up" PATH="$work/inst/bin:$PATH" \
      bash hatter update 2>&1) || fail "bash hatter: exited non-zero:
$out"
cmp -s "$work/other/hatter" "$up/bin/hatter" || fail "bash hatter: did not update ./hatter"
cmp -s "$inst" "$work/inst.before" || fail "bash hatter: updated the copy on PATH instead"

# --- a worktree as HATTER_SRC is a checkout ---------------------------------
# main moves to the worktree, so the clone itself parks on another branch.
git -C "$src" switch -q -c parked
git -C "$src" worktree add -q "$work/wt" main
out=$(HATTER_SRC="$work/wt" hatter update --check) || fail "worktree: exited non-zero:
$out"
grep -q "hatter is current" <<<"$out" || fail "worktree: $out"

# --- HATTER_SRC that is not a checkout is refused, not cloned into ----------
out=$(HATTER_SRC="$work/nowhere" hatter update) && fail "bad HATTER_SRC: exited 0"
grep -q "not a git checkout" <<<"$out" || fail "bad HATTER_SRC: $out"
[[ ! -e "$work/nowhere" ]] || fail "bad HATTER_SRC: made the directory"

# --- the desktop app step (#442): runs with or without a new hatter ---------
# A release with one app in it; --no-app leaves the app directory alone, and
# a plain update installs the app even though bin/hatter is already current.
mkdir -p "$work/release"
python3 - "$work/release/hatter-macos.zip" <<'PY2'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("hatter.app/Contents/MacOS/hatter-gui", "app\n")
PY2
echo 1234567abcdef > "$work/release/hatter-macos.commit"
app_update() {
    # The clone is parked off main by now; the worktree holds main.
    HATTER_SRC="$work/wt" HATTER_APP_DIR="$work/apps" HATTER_APP_URL="file://$work/release" \
        hatter update "$@"
}
out=$(app_update --no-app) || fail "no-app: exited non-zero:
$out"
[[ ! -e "$work/apps" ]] || fail "no-app: touched the app directory"
grep -q "hatter.app" <<<"$out" && fail "no-app: mentions the app: $out"
out=$(app_update) || fail "app: exited non-zero:
$out"
grep -q "already current" <<<"$out" || fail "app: $out"
grep -q "Installed hatter.app 1234567" <<<"$out" || fail "app: not installed: $out"
[[ -f "$work/apps/hatter.app/Contents/MacOS/hatter-gui" ]] || fail "app: no app"
# A failed app step warns, and the update still succeeds.
rm "$work/release/hatter-macos.commit"
out=$(app_update) || fail "app fails: exited non-zero:
$out"
grep -q "hatter.app was not updated" <<<"$out" || fail "app fails: no warning: $out"

# --- the help is there and the command list names it ------------------------
hatter help update | grep -q "hatter update \[--check\]" || fail "no help for update"
hatter update --help | grep -q "\-\-check" || fail "update --help"
hatter --help | grep -q "^  update" || fail "command list does not name update"

echo "ok: update"
