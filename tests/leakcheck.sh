#!/usr/bin/env bash
# tools/leakcheck must stop a hostname nobody listed, and must look at every
# commit in a push rather than only the two ends (#421).
#
# The hosts here are made up, and spelled with $dot so that leakcheck does not
# trip over this file.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/hatter-leakcheck.XXXXXX")
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset HATTER_LEAK_PATTERNS HATTER_LEAK_ACCEPT
mkdir -p "$HOME/.config/hatter"
dot=.
fails=0

expect() { # what, wanted, got
    if [[ "$2" == "$3" ]]; then echo "ok   $1"
    else echo "FAIL $1: wanted '$2', got '$3'"; fails=$((fails + 1)); fi
}

# Run leakcheck, leaving its output in $out and setting $rc.
check() {
    rc=0
    out=$("$root/tools/leakcheck" "$@" 2>&1) || rc=$?
}
text() { printf '%s\n' "$1" > "$work/text"; check --text "$work/text"; }
blocks() { text "$2"; expect "blocks $1" 1 "$rc"; }
allows() { text "$2"; expect "allows $1" 0 "$rc"; }

repo="$work/repo"
git init -q -b main "$repo"
cd "$repo"
git config user.name tester
git config user.email tester@example.com
printf '%s\n' '^www\.public-site\.org$' > .leakcheck-allow
git add . && git commit -qm start
start=$(git rev-parse HEAD)

# --- hostnames
blocks "a host nobody listed"          "run it on shell.acme-corp${dot}org now"
blocks "a bare domain"                 "acme-corp${dot}io"
blocks "a host in capitals"            "Shell.Acme-Corp${dot}ORG"
blocks "a host in a URL"               "https://wiki.acme-corp${dot}com:8443/x"
blocks "a host ending a sentence"      "It is on acme-corp${dot}net."
blocks "a wildcard"                    "Host *${dot}acme-corp${dot}org"
blocks "a cookie domain"               "domain=.login${dot}acme-corp${dot}com"
blocks "a local machine name"          "ssh macbook${dot}local"
blocks "a bad host beside a good one"  "a.example.com b${dot}acme-corp${dot}org"
blocks "a look-alike of an allowed one" "example.com${dot}acme-corp${dot}org"
blocks "a look-alike ending"           "not-github${dot}com"
allows "example.com and below"         "you@dev.example.com and example.org"
allows "GitHub and Claude"             "https://github.com/a/b https://claude.ai/code"
allows "a site in .leakcheck-allow"    "https://www.public-site${dot}org/page"
blocks "a domain after a dot"          "suffix=.acme-corp${dot}io"
blocks "a host after an ellipsis"      "wait...box.acme-corp${dot}org"
blocks "a host with a file ending"     "cert box.acme-corp${dot}org.pem"
blocks "a host with two endings"       "box.acme-corp${dot}org_backup.txt"
blocks "a host with any file ending"    "box.acme-corp${dot}org.toml"
blocks "a bare domain with a file ending" "acme-corp${dot}com.pem"
blocks "a company-network host"        "box.acme${dot}corp"
blocks "a code-like ending on a host"  "box.acme-corp${dot}info"
allows "a jq path"                     ".hats${dot}dev"
allows "a code word"                   "console${dot}info"
allows "file names and versions"       "bin/a.sh settings.local.json v1.2.3 x.py"

text "shell.acme-corp${dot}org"
expect "says it is a host" yes "$(printf '%s' "$out" | grep -q ': host: ' && echo yes || echo no)"
check --locations-only --text "$work/text"
expect "--locations-only does not repeat the host" no \
    "$(printf '%s' "$out" | grep -q 'acme' && echo yes || echo no)"

# --- content that must not slip past the reader
staged() { # what, wanted: checks what is staged, then unstages it
    check --staged
    expect "$1" "$2" "$rc"
    git rm -rqf --cached . && git add .leakcheck-allow && git clean -fdq
}
printf '++ box.acme-corp%sorg\n' "$dot" > notes; git add notes
staged "reads an added line that looks like a file header" 1
printf 'a\0b\nbox.acme-corp%sorg\n' "$dot" > notes.bin; git add notes.bin
staged "reads a file with a NUL byte" 1
mkdir sub; echo "box.acme-corp${dot}org" > notes; git add notes
cd sub; check --staged; expect "--staged in a subdirectory reads the whole repo" 1 "$rc"
check --all; expect "--all in a subdirectory reads the whole repo" 1 "$rc"
cd ..; git rm -qf --cached notes; rm -rf notes sub
echo '*.dat -diff' > .gitattributes; echo "box.acme-corp${dot}org" > x.dat; git add .
staged "reads a file marked -diff" 1
printf 'caf\351\n' > a; echo "box.acme-corp${dot}org" > z; git add a z
LC_ALL=en_US.UTF-8 check --all
expect "--all reads past an invalid byte" 1 "$rc"
staged "--staged reads past an invalid byte" 1
echo secretword > "a b.txt"; git add .
echo '^secretword' > "$HOME/.config/hatter/leak-patterns"
staged "an anchored pattern works in a file name with a space" 1
rm "$HOME/.config/hatter/leak-patterns"
printf 'caf\351\n' > a; git add a
staged "passes a clean file that is not UTF-8" 0

# --- a check that cannot run must not pass
check --range "nosuchref..HEAD"
expect "fails on a range git cannot read" yes "$([[ $rc -ne 0 ]] && echo yes || echo no)"
cp .leakcheck-allow "$work/allow"
echo '(unclosed' >> .leakcheck-allow
blocks_rc2() { text "fine"; expect "$1" 2 "$rc"; }
blocks_rc2 "fails on a broken regex in .leakcheck-allow"
cp "$work/allow" .leakcheck-allow
echo '(unclosed' > "$HOME/.config/hatter/leak-patterns"
blocks_rc2 "fails on a broken private pattern"
rm "$HOME/.config/hatter/leak-patterns"

# --- every commit in a range
echo "box.acme-corp${dot}org" > notes
git add . && git commit -qm "add notes"
echo "nothing" > notes
git add . && git commit -qm "clean up notes"
check --range "$start..HEAD"
expect "finds a detail a later commit removed" 1 "$rc"
check --range "HEAD..HEAD"
expect "passes an empty range" 0 "$rc"

git checkout -q -b clean "$start"
echo fine > notes
git add . && git commit -qm "add notes"
check --range "$start..HEAD"
expect "passes clean commits" 0 "$rc"

git checkout -q -b message "$start"
git commit -q --allow-empty --author "x <x@acme-corp${dot}org>" \
    -m "subject" -m "first one.acme-corp${dot}org" -m "then two.acme-corp${dot}org"
check --range "$start..HEAD"
expect "reports the author and each message line" 3 "$(printf '%s\n' "$out" | grep -c '^commit ')"

# A name only a merge commit brings in.
git checkout -q -b merged "$start"
git merge -q --no-ff --no-commit clean
echo "box.acme-corp${dot}org" >> notes
git add . && git commit -qm "merge"
check --range "clean..HEAD"
expect "finds a detail added in a merge commit" 1 "$rc"

# --- file names
git checkout -q -b names "$start"
touch "box.acme-corp${dot}org"
git add .
check --staged
expect "--staged checks file names" 1 "$rc"
git commit -qm "add a file"
check --range "$start..HEAD"
expect "--range checks file names" 1 "$rc"
check --all
expect "--all checks file names" 1 "$rc"

# --- branch names, through the real hook
git checkout -q clean
mkdir tools && cp "$root/tools/leakcheck" tools/
git update-ref refs/remotes/origin/main "$start"
push() { # remote branch
    rc=0
    printf 'refs/heads/clean %s refs/heads/%s %s\n' "$(git rev-parse HEAD)" "$1" "$start" |
        /bin/bash "$root/.githooks/pre-push" > /dev/null 2>&1 || rc=$?
}
push 12-fix-thing
expect "pre-push passes a plain branch name" 0 "$rc"
push "12-fix-box.acme-corp${dot}org"
expect "pre-push blocks a host in a branch name" 1 "$rc"

# --- the private list still works, and an allowed site cannot excuse it
echo 'secretproj' > "$HOME/.config/hatter/leak-patterns"
blocks "a private word" "about secretproj"
blocks "a private word on a line with an allowed site" "https://www.public-site${dot}org/secretproj"

if [[ $fails -gt 0 ]]; then echo "$fails failed"; exit 1; fi
echo "all passed"
