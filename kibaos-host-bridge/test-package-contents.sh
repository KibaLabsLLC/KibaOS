#!/usr/bin/env bash
# The package installs the two bridges, the client, the library they import,
# and the D-Bus and polkit files that name them.
#
# No package() function meant makepkg made an empty metapackage, so every host
# integration call went to a D-Bus name nothing provided. This runs package()
# out of the recipe and then follows the paths the installed files name: the
# unit and both activation files start a binary, and all three Python entry
# points append one directory to sys.path and import a module from it.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-host-bridge package contents test: $*" >&2; exit 1; }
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

# The three commands, one of which ci/vm-smoke.sh asks pacman about by path.
installed usr/bin/kibaos-host-bridge
runnable usr/bin/kibaos-host-bridge
exact usr/bin/kibaos-host-bridge 755
installed usr/bin/kibaos-desktop-bridge
runnable usr/bin/kibaos-desktop-bridge
exact usr/bin/kibaos-desktop-bridge 755
installed usr/bin/kibaos-hostctl
runnable usr/bin/kibaos-hostctl
exact usr/bin/kibaos-hostctl 755

# The library, in the directory the three of them append to sys.path.
installed usr/lib/kibaos-host-bridge/kibaos_host_bridge_core.py
exact usr/lib/kibaos-host-bridge/kibaos_host_bridge_core.py 644

installed usr/lib/systemd/system/kibaos-host-bridge.service
exact usr/lib/systemd/system/kibaos-host-bridge.service 644
installed usr/share/dbus-1/system-services/org.kibaos.HostBridge.service
exact usr/share/dbus-1/system-services/org.kibaos.HostBridge.service 644
installed usr/share/dbus-1/services/org.kibaos.DesktopBridge.service
exact usr/share/dbus-1/services/org.kibaos.DesktopBridge.service 644
installed usr/share/dbus-1/system.d/org.kibaos.HostBridge.conf
exact usr/share/dbus-1/system.d/org.kibaos.HostBridge.conf 644
installed usr/share/polkit-1/actions/org.kibaos.host-bridge.policy
exact usr/share/polkit-1/actions/org.kibaos.host-bridge.policy 644
installed usr/share/doc/kibaos-host-bridge/README.md
exact usr/share/doc/kibaos-host-bridge/README.md 644
installed usr/share/licenses/kibaos-host-bridge/LICENSE
exact usr/share/licenses/kibaos-host-bridge/LICENSE 644

# Each of the four files that starts a program names a path in this package.
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-host-bridge.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaos-host-bridge.service runs $start, which is not installed"
for file in org.kibaos.HostBridge.service org.kibaos.DesktopBridge.service; do
  exec=$(sed -n 's/^Exec=//p' "$HERE/$file")
  [[ -x $pkgdir$exec ]] || fail "$file runs $exec, which is not installed"
done

# The sys.path line in all three entry points names the directory the library
# is installed into, and the module they import is the file installed there.
for file in kibaos_host_bridge.py kibaos_desktop_bridge.py kibaos_hostctl.py; do
  grep -Fq 'sys.path.append("/usr/lib/kibaos-host-bridge")' "$HERE/$file" ||
    fail "$file does not import from the installed library directory"
done
grep -Fq 'from kibaos_host_bridge_core import' "$HERE/kibaos_host_bridge.py" ||
  fail 'the daemon does not import the installed library'

# The policy the README describes: every mutating action the bridge checks has
# an action id in the installed policy.
for action in bluetooth-control storage-control storage-format \
    package-upgrade package-install package-uninstall; do
  grep -Fq "org.kibaos.host-bridge.$action" \
    "$pkgdir/usr/share/polkit-1/actions/org.kibaos.host-bridge.policy" ||
    fail "the installed policy has no org.kibaos.host-bridge.$action"
done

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

echo "package contents test: PASS (two bridges, client, library, D-Bus and polkit files, $(find "$pkgdir" -type f | wc -l) files)"
