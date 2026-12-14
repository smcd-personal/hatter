#!/usr/bin/env bash
# install-termux.sh's package step (#413): a tool counts only if it runs. One
# that will not link (Android's "CANNOT LINK EXECUTABLE", from a library left
# out of date) is fixed by upgrading Termux's packages, and a missing one is
# installed only after that upgrade. Stub pkg and tools; no Termux needed.
set -euo pipefail
. "$(dirname "$0")/clean-env.sh"

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
expect() {
    if [[ "$2" ]]; then echo "ok   $1"; else echo "FAIL $1"; printf '%s\n' "$3" | sed 's/^/    /'; fails=$((fails + 1)); fi
}

# run <name> <tools present> <tools broken until an upgrade> [env...]
# A broken tool prints the linker error until the stub pkg upgrades; pkg
# install creates the tools it is asked for (openssh gives ssh and ssh-keygen).
run() {
    local name=$1 present=$2 broken=$3 d="$work/$1" t; shift 3
    mkdir -p "$d/bin" "$d/prefix/com.termux/files/usr" "$d/home"
    : > "$d/calls"
    tool() {
        cat > "$d/bin/$1" <<STUB
#!/bin/bash
if [[ " $broken " == *" $1 "* && ! -e "$d/upgraded" ]]; then
    echo 'CANNOT LINK EXECUTABLE "$1": library "libcrypto.so.4" not found' >&2; exit 1
fi
echo "$1 1.0"
STUB
        chmod +x "$d/bin/$1"
    }
    for t in $present; do tool "$t"; done
    cat > "$d/bin/pkg" <<STUB
#!/bin/bash
echo "pkg \$*" >> "$d/calls"
case "\$1" in
  upgrade) touch "$d/upgraded" ;;
  install) shift; for p in "\$@"; do case "\$p" in
      openssh) for t in ssh ssh-keygen; do printf '#!/bin/bash\necho %s\n' "\$t" > "$d/bin/\$t"; chmod +x "$d/bin/\$t"; done ;;
      -y) ;;
      *) printf '#!/bin/bash\necho %s\n' "\$p" > "$d/bin/\$p"; chmod +x "$d/bin/\$p" ;;
    esac; done ;;
esac
STUB
    chmod +x "$d/bin/pkg"
    ln -s "$(command -v bash)" "$d/bin/bash" 2>/dev/null || true
    env -i HOME="$d/home" PATH="$d/bin:$work/sys" PREFIX="$d/prefix/com.termux/files/usr" \
        INSTALL_TERMUX_STOP=packages "$@" \
        bash "$here/../tools/install-termux.sh" --non-interactive ${INSTALL_ARGS:-} 2>&1 && echo "rc=0" || echo "rc=$?"
}
all="ssh ssh-keygen jq git curl"

# The system's tools, less the ones under test, so "missing" is missing.
mkdir -p "$work/sys"
for dir in /usr/bin /bin; do
    for f in "$dir"/*; do
        n=${f##*/}
        case " $all bash " in *" $n "*) continue ;; esac
        [[ -e "$work/sys/$n" || -L "$work/sys/$n" ]] || ln -s "$f" "$work/sys/$n"
    done
done

out=$(run healthy "$all" "")
expect "all present and running: no pkg call" \
    "$(grep -q 'all present' <<<"$out" && [[ ! -s "$work/healthy/calls" ]] && grep -q 'rc=0' <<<"$out" && echo y)" "$out"

out=$(run broken "$all" "ssh ssh-keygen")
expect "a tool that will not link is reported" "$(grep -q 'ssh ssh-keygen will not run' <<<"$out" && echo y)" "$out"
expect "and fixed by an upgrade, with nothing installed" \
    "$([[ "$(cat "$work/broken/calls")" == 'pkg upgrade -y -o Dpkg::Options::=--force-confold' ]] && grep -q 'rc=0' <<<"$out" && echo y)" "$out$(cat "$work/broken/calls")"

out=$(run missing "jq git curl" "")
expect "a missing package is installed after an upgrade" \
    "$([[ "$(cat "$work/missing/calls")" == $'pkg upgrade -y -o Dpkg::Options::=--force-confold\npkg install -y openssh' ]] && grep -q 'rc=0' <<<"$out" && echo y)" "$out$(cat "$work/missing/calls")"

# Still broken after the upgrade: the stub pkg upgrade does nothing here.
run stuck "$all" "ssh" >/dev/null
sed -i.bak 's/touch .*upgraded"/true/' "$work/stuck/bin/pkg"
rm -f "$work/stuck/upgraded"
out=$(env -i HOME="$work/stuck/home" PATH="$work/stuck/bin:$work/sys" PREFIX="$work/stuck/prefix/com.termux/files/usr" \
      INSTALL_TERMUX_STOP=packages bash "$here/../tools/install-termux.sh" --non-interactive 2>&1 && echo rc=0 || echo "rc=$?")
expect "a tool still broken after the upgrade stops the install with the fix" \
    "$(grep -q "ssh still will not run after pkg upgrade" <<<"$out" && grep -q 'rc=1' <<<"$out" \
       && [[ ! -e "$work/stuck/upgraded" ]] && grep -q '^pkg upgrade' "$work/stuck/calls" && echo y)" "$out"

out=$(run both "ssh ssh-keygen git curl" "git")
expect "missing and broken together: one upgrade, then the install" \
    "$([[ "$(cat "$work/both/calls")" == $'pkg upgrade -y -o Dpkg::Options::=--force-confold\npkg install -y jq' ]] \
       && grep -q 'git will not run' <<<"$out" && grep -q 'rc=0' <<<"$out" && echo y)" "$out$(cat "$work/both/calls")"

out=$(INSTALL_ARGS=--mosh run mosh "$all mosh-client" "mosh-client")
expect "with --mosh, a mosh that will not link is upgraded too" \
    "$(grep -q 'mosh-client will not run' <<<"$out" && grep -q '^pkg upgrade' "$work/mosh/calls" \
       && grep -q 'rc=0' <<<"$out" && echo y)" "$out"

rm -f "$work/broken/upgraded"
out=$(env -i HOME="$work/healthy/home" PATH="$work/broken/bin:$work/sys" INSTALL_TERMUX_STOP=packages \
      bash "$here/../tools/install-termux.sh" --non-interactive 2>&1 && echo rc=0 || echo "rc=$?")
expect "outside Termux a broken tool is reported, not upgraded" \
    "$(grep -q 'will not run - reinstall them' <<<"$out" && grep -q 'rc=1' <<<"$out" && echo y)" "$out"

[[ "$fails" == 0 ]] || { echo "$fails failed"; exit 1; }
echo "all passed"
