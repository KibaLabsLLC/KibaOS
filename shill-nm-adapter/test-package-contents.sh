#!/usr/bin/env bash
# The package installs the bridge its unit starts and the D-Bus policy that
# lets it own org.chromium.flimflam.
#
# There was no package() function, so makepkg made an empty metapackage: the
# unit was installed on no machine, Ash's network code found no flimflam name
# on the bus, and this recipe still looked complete. This runs package() out
# of the recipe and asks the installed unit for its own ExecStart path.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "shill-nm-adapter package contents test: $*" >&2; exit 1; }
installed() { [[ -f $pkgdir/$1 ]] || fail "nothing is installed at $1"; }
runnable() { [[ -x $pkgdir/$1 ]] || fail "$1 is installed without execute permission"; }

printf '#!/bin/sh\nexit 0\n' >"$TMP/mode-script"
install -Dm644 "$HERE/PKGBUILD" "$TMP/mode-probe"
install -Dm644 "$TMP/mode-script" "$TMP/mode-shebang"
modes=1
for probe in "$TMP/mode-probe" "$TMP/mode-shebang"; do
  [[ $(stat -c %a "$probe") == 644 ]] || modes=0
done
(( modes )) || echo "package contents test: this filesystem records no mode, so only paths are checked" >&2
exact() {
  (( modes )) || return 0
  [[ $(stat -c %a "$pkgdir/$1") == "$2" ]] || \
    fail "$1 is mode $(stat -c %a "$pkgdir/$1"), not $2"
}

mapfile -t sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
for file in "${sources[@]}"; do
  case $file in *://*) continue ;; esac
  [[ -e $HERE/$file ]] || fail "the recipe names $file and it is not in the package directory"
  cp -a "$HERE/$file" "$srcdir/$file"
done

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  declare -F package >/dev/null || exit 5
  package
') || fail 'package() failed, or the recipe has none, which makes an empty package'

installed usr/bin/shill-nm-adapter
runnable usr/bin/shill-nm-adapter
exact usr/bin/shill-nm-adapter 755
installed usr/lib/systemd/system/shill-nm-adapter.service
exact usr/lib/systemd/system/shill-nm-adapter.service 644
installed usr/share/dbus-1/system.d/org.chromium.flimflam.conf
exact usr/share/dbus-1/system.d/org.chromium.flimflam.conf 644
installed usr/share/licenses/shill-nm-adapter/LICENSE
exact usr/share/licenses/shill-nm-adapter/LICENSE 644

start=$(sed -n 's/^ExecStart=//p' "$HERE/shill-nm-adapter.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "the unit runs $start, which is not installed"

# The name the adapter asks for, in the script, is the name the bus policy
# allows. A policy for one name and a service asking another is a bridge that
# starts, fails to own the name, and binds nothing.
name=$(sed -n 's/^SHILL_SERVICE = "\(.*\)"$/\1/p' "$HERE/shill_nm_adapter.py")
[[ -n $name ]] || fail 'the adapter names no service to ask for'
grep -Fq "own=\"$name\"" "$pkgdir/usr/share/dbus-1/system.d/org.chromium.flimflam.conf" ||
  fail "the adapter asks for $name and the bus policy does not allow it"

mapfile -t recipe_sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
mapfile -t info_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO" | sed 's/::.*//')
[[ $(printf '%s\n' "${recipe_sources[@]}") == $(printf '%s\n' "${info_sources[@]}") ]] ||
  fail '.SRCINFO and PKGBUILD list different sources'
count=$(sed -n 's/^\tsha256sums = .*/x/p' "$HERE/.SRCINFO" | wc -l)
[[ ${count:-0} -eq ${#recipe_sources[@]} ]] ||
  fail ".SRCINFO lists $count checksums against ${#recipe_sources[@]} sources"
pkgrel=$(sed -n 's/^pkgrel=//p' "$HERE/PKGBUILD")
grep -Fxq "	pkgrel = $pkgrel" "$HERE/.SRCINFO" ||
  fail ".SRCINFO does not say pkgrel = $pkgrel, so it is stale"

echo "package contents test: PASS (bridge, unit, bus policy, $(find "$pkgdir" -type f | wc -l) files)"
