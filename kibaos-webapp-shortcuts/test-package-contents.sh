#!/usr/bin/env bash
# The package installs the web session helper its own usage text names.
#
# There was no package() function, so makepkg made an empty metapackage and
# the helper was installed on no machine; the package's install script still
# removed the legacy launchers it used to ship. This runs package() out of the
# recipe and checks the file, then the one path the helper names for the
# browser it starts (which belongs to chromiumos-ash and is not this
# package's to install).
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-webapp-shortcuts package contents test: $*" >&2; exit 1; }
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

installed usr/bin/kibaos-web-session
runnable usr/bin/kibaos-web-session
exact usr/bin/kibaos-web-session 755
installed usr/share/licenses/kibaos-webapp-shortcuts/LICENSE
exact usr/share/licenses/kibaos-webapp-shortcuts/LICENSE 644

# The helper's usage text is what names it without a path, so the name it
# prints is the name that has to be on PATH.
grep -Fq 'Usage:' "$pkgdir/usr/bin/kibaos-web-session" ||
  fail 'the installed helper prints no usage text'
grep -Fq 'kibaos-web-session connect google' \
  "$pkgdir/usr/bin/kibaos-web-session" ||
  fail 'the helper does not name itself kibaos-web-session'

# The browser it starts belongs to chromiumos-ash, so it is a note and not an
# assertion: a machine with a different path there is not this package's bug.
grep -Fq 'CHROME="${KIBAOS_CHROME:-/usr/lib/chromiumos-ash/chrome}"' \
  "$pkgdir/usr/bin/kibaos-web-session" ||
  fail 'the helper no longer takes its browser path from KIBAOS_CHROME'

# The install script removes launchers by path, so it is read here to keep the
# two files honest about which package used to own them.
grep -Fq 'usr/share/applications/kibaos-web-*.desktop' \
  "$HERE/kibaos-webapp-shortcuts.install" ||
  fail 'the install script no longer removes the legacy launchers'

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

echo "package contents test: PASS (web session helper, $(find "$pkgdir" -type f | wc -l) files)"
