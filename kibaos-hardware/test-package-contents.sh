#!/usr/bin/env bash
# The package installs every file its own units, hook and scripts read.
#
# The trap here is not a wrong path: it is no package() function at all.
# makepkg makes an empty metapackage from a recipe like that without saying
# anything, so the fan unit, the initramfs drop-in, the Wi-Fi country unit and
# the NetworkManager setting were missing from every installed system while this
# recipe looked complete, and installer/bin/kibaos-install went on to enable the
# fan unit on a machine that did not have it.
#
# So this runs package() out of the recipe into a temporary directory, from a
# source tree made here, and checks the files rather than the recipe. It also
# asks each unit and hook for the path it names, so moving a file and not the
# unit that runs it fails here rather than on somebody's laptop.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "package contents test: $*" >&2; exit 1; }

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

# The recipe's own files where makepkg would put them, and the three files from
# mbpfan's tarball as stubs: what is checked is where each one goes.
for file in 90-kibaos-hardware.conf kibaos-hardware-initcpio.conf \
    kibaos-mbpfan.service 90-kibaos-wifi.conf kibaos-wifi-country \
    kibaos-wifi-country.service 90-kibaos-wifi-country.dispatcher \
    90-kibaos-wifi-country.rules LICENSE; do
  cp "$HERE/$file" "$srcdir/$file"
done
mbpfan_ver=$(sed -n 's/^_mbpfan_ver=//p' "$HERE/PKGBUILD")
install -d "$srcdir/mbpfan-$mbpfan_ver/bin"
printf '#!/bin/sh\nexit 0\n' >"$srcdir/mbpfan-$mbpfan_ver/bin/mbpfan"
chmod 755 "$srcdir/mbpfan-$mbpfan_ver/bin/mbpfan"
: >"$srcdir/mbpfan-$mbpfan_ver/mbpfan.conf"
: >"$srcdir/mbpfan-$mbpfan_ver/mbpfan.depend.conf"
: >"$srcdir/mbpfan-$mbpfan_ver/COPYING"

# package(), out of the recipe itself, with the two variables makepkg sets.
(
  cd "$HERE"
  srcdir=$srcdir pkgdir=$pkgdir bash -c '
    set -Eeuo pipefail
    srcdir=$srcdir pkgdir=$pkgdir
    . ./PKGBUILD
    if [[ -z ${pkgdir:-} ]]; then exit 4; fi
    declare -F package >/dev/null || exit 5
    package
  '
) || fail 'package() failed, or the recipe has none, which makes an empty package'

installed() { [[ -f $pkgdir/$1 ]] || fail "nothing is installed at $1"; }
runnable() { [[ -x $pkgdir/$1 ]] || fail "$1 is installed without execute permission"; }

# Every file a unit, a hook or a script in this package reads.
installed usr/bin/mbpfan
runnable usr/bin/mbpfan
installed etc/mbpfan.conf
installed usr/lib/modules-load.d/mbpfan.depend.conf
installed usr/lib/systemd/system/kibaos-mbpfan.service
installed usr/lib/systemd/system/kibaos-wifi-country.service
installed etc/mkinitcpio.conf.d/90-kibaos-hardware.conf
installed usr/lib/initcpio/kibaos-hardware.conf
installed etc/NetworkManager/conf.d/90-kibaos-wifi.conf
installed etc/NetworkManager/dispatcher.d/90-kibaos-wifi-country.dispatcher
runnable etc/NetworkManager/dispatcher.d/90-kibaos-wifi-country.dispatcher
installed usr/lib/udev/rules.d/90-kibaos-wifi-country.rules
installed usr/lib/kibaos/kibaos-wifi-country
runnable usr/lib/kibaos/kibaos-wifi-country
installed usr/share/licenses/kibaos-hardware/LICENSE
installed usr/share/licenses/kibaos-hardware/COPYING

# A path a unit names is a path the package installs, asked of the files
# themselves.
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-mbpfan.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaos-mbpfan.service runs $start, which is not installed"
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-wifi-country.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaos-wifi-country.service runs $start, which is not installed"
grep -Fq "exec $start" "$HERE/90-kibaos-wifi-country.dispatcher" ||
  fail "the NetworkManager hook does not run $start"
grep -Fq '/usr/lib/initcpio/kibaos-hardware.conf' \
  "$pkgdir/etc/mkinitcpio.conf.d/90-kibaos-hardware.conf" ||
  fail 'the mkinitcpio drop-in does not read its rules from /usr/lib/initcpio'
grep -Fq 'mbpfan.service' "$HERE/90-kibaos-wifi-country.rules" &&
  fail 'the udev rule starts the fan unit, which is the wrong unit'

# backup= names files the package installs. An entry for a file it does not
# install is a promise to keep something that was never there.
mapfile -t backups < <(cd "$HERE" && bash -c 'set -eu; . ./PKGBUILD; printf "%s\n" "${backup[@]}"')
(( ${#backups[@]} > 0 )) || fail 'the recipe has no backup list to check'
for path in "${backups[@]}"; do
  installed "$path"
done

# .SRCINFO is written by hand in this tree, so a source or a release listed in
# one file and not the other is drift a builder only finds at the end.
mapfile -t recipe_sources < <(cd "$HERE" && bash -c 'set -eu; . ./PKGBUILD
  printf "%s\n" "${source[@]}"' | sed 's/::.*//')
mapfile -t srcinfo_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO" | sed 's/::.*//')
diff -u <(printf '%s\n' "${recipe_sources[@]}" | LC_ALL=C sort) \
  <(printf '%s\n' "${srcinfo_sources[@]}" | LC_ALL=C sort) >/dev/null ||
  fail '.SRCINFO and PKGBUILD list different sources'
pkgrel=$(sed -n 's/^pkgrel=//p' "$HERE/PKGBUILD")
grep -Fxq "	pkgrel = $pkgrel" "$HERE/.SRCINFO" ||
  fail ".SRCINFO does not say pkgrel = $pkgrel, so it is stale"

echo "package contents test: PASS (fan, initramfs drop-in, Wi-Fi country, backup list, $(find "$pkgdir" -type f | wc -l) files)"
