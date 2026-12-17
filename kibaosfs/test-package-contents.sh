#!/usr/bin/env bash
# The package builds the workspace and installs the binary its user unit runs.
#
# There was no build() and no package(), so makepkg built an empty metapackage
# from a recipe whose whole subject is a Cargo workspace it never compiled, and
# the Files app had no backend on any machine. Cargo is not run here: this
# checks the recipe, and package() against a stub of what build() leaves.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaosfs package contents test: $*" >&2; exit 1; }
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

# The four functions ci/build-kibaosfs-package.sh and the AUR export depend on,
# and the one string that export rewrites into the unpacked tag's own path.
(cd "$HERE" && bash -c '
  set -Eeuo pipefail
  . ./PKGBUILD
  for function in prepare build check package; do
    declare -F "$function" >/dev/null || exit 4
  done
') || fail 'the recipe is missing prepare(), build(), check() or package()'
grep -Fq '${srcdir}/kibaosfs-src' "$HERE/PKGBUILD" ||
  fail 'the recipe no longer defaults to the workspace path ci/export-aur-bundles.sh rewrites'
grep -Fq 'KIBAOSFS_SRC' "$HERE/PKGBUILD" ||
  fail 'the recipe ignores the workspace path ci/build-kibaosfs-package.sh exports'

# What build() leaves, as a stub, because there is no cargo in this test.
install -d "$srcdir/target/release"
printf '#!/bin/sh\nexit 0\n' >"$srcdir/target/release/kibaosfs"
chmod 0755 "$srcdir/target/release/kibaosfs"

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  package
') || fail 'package() failed'

installed usr/bin/kibaosfs
runnable usr/bin/kibaosfs
exact usr/bin/kibaosfs 755
# A user unit, which is what the file itself says and what the session child
# starts with systemctl --user.
installed usr/lib/systemd/user/kibaosfs.service
exact usr/lib/systemd/user/kibaosfs.service 644
installed usr/share/doc/kibaosfs/README.md
exact usr/share/doc/kibaosfs/README.md 644
installed usr/share/licenses/kibaosfs/LICENSE
exact usr/share/licenses/kibaosfs/LICENSE 644

start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaosfs.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaosfs.service runs $start, which is not installed"
grep -Fq -- '--port 8902' "$HERE/kibaosfs.service" ||
  fail 'the unit no longer names the port the shipped Files page asks for'

# The AUR export inserts one source and one checksum into these two arrays with
# a string replacement, so both have to keep their shape: a source=() opening
# on its own line and a sha256sums=( that starts the same way.
grep -Fq 'source=(' "$HERE/PKGBUILD" || fail 'the recipe has no source array'
num_sources=$(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${#source[@]}"')
num_sums=$(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${#sha256sums[@]}"')
[[ $num_sources == "$num_sums" ]] ||
  fail "the recipe lists $num_sources sources and $num_sums checksums"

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

echo "package contents test: PASS (service binary, user unit, documentation, $(find "$pkgdir" -type f | wc -l) files)"
