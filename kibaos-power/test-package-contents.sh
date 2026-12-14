#!/usr/bin/env bash
# The package installs the daemon its unit starts, the sleep hook systemd
# runs, and the file the backup list promises.
#
# There was no package() at all, so makepkg made an empty metapackage and the
# unit, the sleep hook, the udev rule and the logind drop-in were installed on
# no machine. So this runs package() out of the recipe and then asks the
# installed files for the paths they name: the unit's ExecStart, its
# ReadWritePaths and the hooks directory are all things another file has to
# agree with.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-power package contents test: $*" >&2; exit 1; }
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

installed usr/lib/kibaos/kibaos-powerd
runnable usr/lib/kibaos/kibaos-powerd
exact usr/lib/kibaos/kibaos-powerd 755
installed usr/bin/kibaos-power-status
runnable usr/bin/kibaos-power-status
exact usr/bin/kibaos-power-status 755
installed usr/lib/systemd/system/kibaos-powerd.service
exact usr/lib/systemd/system/kibaos-powerd.service 644
installed usr/lib/systemd/system-sleep/kibaos-power-sleep
runnable usr/lib/systemd/system-sleep/kibaos-power-sleep
exact usr/lib/systemd/system-sleep/kibaos-power-sleep 755
installed etc/systemd/logind.conf.d/60-kibaos-laptop.conf
exact etc/systemd/logind.conf.d/60-kibaos-laptop.conf 644
installed usr/lib/udev/rules.d/60-kibaos-backlight.rules
exact usr/lib/udev/rules.d/60-kibaos-backlight.rules 644
installed usr/share/dbus-1/system.d/org.kibaos.Power.conf
exact usr/share/dbus-1/system.d/org.kibaos.Power.conf 644
installed usr/lib/tmpfiles.d/kibaos-power.conf
exact usr/lib/tmpfiles.d/kibaos-power.conf 644
installed usr/share/licenses/kibaos-power/LICENSE
exact usr/share/licenses/kibaos-power/LICENSE 644

# The unit's ExecStart is a path in this package, and the directories it may
# write are the ones the tmpfiles entry creates.
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-powerd.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaos-powerd.service runs $start, which is not installed"
for path in $(sed -n 's/^ReadWritePaths=//p' "$HERE/kibaos-powerd.service"); do
  grep -Eq "^d[[:space:]]+$path[[:space:]]" \
    "$pkgdir/usr/lib/tmpfiles.d/kibaos-power.conf" ||
    fail "the unit writes $path and the tmpfiles entry does not create it"
done

# The sleep hook is only run from system-sleep; systemd does not read a
# shebang out of PATH, so anywhere else is a hook nothing calls.
grep -Fq '/var/lib/kibaos' "$pkgdir/usr/lib/systemd/system-sleep/kibaos-power-sleep" ||
  fail 'the sleep hook does not use the state directory the unit allows'

# backup= names files the package installs. An entry for a file it does not
# install is a promise to keep something that was never there.
mapfile -t backups < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${backup[@]}"')
(( ${#backups[@]} > 0 )) || fail 'the recipe has no backup list to check'
for path in "${backups[@]}"; do installed "$path"; done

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

echo "package contents test: PASS (daemon, unit, sleep hook, tmpfiles, backup list, $(find "$pkgdir" -type f | wc -l) files)"
