#!/usr/bin/env bash
# The package builds the helper and installs it with the PAM stack it asks for.
#
# There was no build() and no package(), so a C++ source was never compiled
# and makepkg made an empty metapackage. The helper's own source is the
# evidence here: pam_start("kibaos", ...) names the PAM service, and PAM reads
# that name from /etc/pam.d/kibaos, so the two have to arrive together.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-account-helper package contents test: $*" >&2; exit 1; }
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

# build() compiles, and there is no compiler in this test. What is checked is
# that the recipe has one, and what package() does with what it produces.
(cd "$HERE" && bash -c '
  set -Eeuo pipefail
  . ./PKGBUILD
  declare -F build >/dev/null || exit 4
  declare -F package >/dev/null || exit 5
') || fail 'the recipe has no build() or no package()'

# The binary build() would leave in ${srcdir}, as a stub.
printf '#!/bin/sh\nexit 0\n' >"$srcdir/kibaos-account-helper"
chmod 0755 "$srcdir/kibaos-account-helper"

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  package
') || fail 'package() failed'

installed usr/bin/kibaos-account-helper
runnable usr/bin/kibaos-account-helper
exact usr/bin/kibaos-account-helper 755
installed etc/pam.d/kibaos
exact etc/pam.d/kibaos 644
installed usr/share/licenses/kibaos-account-helper/LICENSE
exact usr/share/licenses/kibaos-account-helper/LICENSE 644

# The PAM service name in the source and the file in /etc/pam.d are one name.
service=$(sed -n 's/.*pam_start("\([^"]*\)".*/\1/p' "$HERE/kibaos-account-helper.cc" | head -1)
[[ -n $service ]] || fail 'the source names no PAM service'
[[ -f $pkgdir/etc/pam.d/$service ]] ||
  fail "the source calls pam_start(\"$service\") and /etc/pam.d/$service is not installed"

# The build really compiles the source it ships, and links PAM.
grep -Fq 'kibaos-account-helper.cc' "$HERE/PKGBUILD" || fail 'build() does not name the source'
grep -Fq -- '-lpam' "$HERE/PKGBUILD" || fail 'build() does not link PAM'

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

echo "package contents test: PASS (helper binary, PAM stack, $(find "$pkgdir" -type f | wc -l) files)"
