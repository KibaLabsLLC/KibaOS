#!/usr/bin/env bash
# The package installs the launcher, the session command and the desktop
# entries that start them.
#
# There was no package() function, so makepkg made an empty metapackage: the
# launcher ci/vm-smoke.sh asks pacman about, the session command it execs and
# the two desktop entries were installed on no machine. This runs package()
# out of the recipe and then follows the paths the installed files name.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos package contents test: $*" >&2; exit 1; }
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

# The five commands, one of which ci/vm-smoke.sh asks pacman about by path.
for command in kibaos kibaos-session kibaos-shell kibaos-hardware-report \
    kibaos-audio; do
  installed "usr/bin/$command"
  runnable "usr/bin/$command"
  exact "usr/bin/$command" 755
done

installed usr/share/wayland-sessions/kibaos.desktop
exact usr/share/wayland-sessions/kibaos.desktop 644
installed usr/share/applications/kibaos-shell.desktop
exact usr/share/applications/kibaos-shell.desktop 644
installed usr/share/licenses/kibaos/LICENSE
exact usr/share/licenses/kibaos/LICENSE 644

# The session entry runs the session command, and the launcher execs it too.
# A desktop file pointing at a name this package does not install is a menu
# entry that does nothing when it is chosen.
exec_line=$(sed -n 's/^Exec=//p' "$HERE/kibaos.desktop")
[[ -x $pkgdir$exec_line ]] ||
  fail "kibaos.desktop runs $exec_line, which is not installed"
shell_line=$(sed -n 's/^Exec=//p' "$HERE/kibaos-shell.desktop")
[[ -x $pkgdir$shell_line ]] ||
  fail "kibaos-shell.desktop runs $shell_line, which is not installed"
grep -Fq 'exec /usr/bin/kibaos-session' "$pkgdir/usr/bin/kibaos" ||
  fail 'the launcher does not exec the session command this package installs'

# Both entry points hand the machine to a command the chromiumos-ash package
# installs. Those paths are not this package's to install, so they are read out
# of its recipe rather than asserted in this package's pkgdir. That recipe is
# what failed here twice: /usr/bin/chrome is installed by nobody, and an entry
# that execs it starts nothing and says so nowhere.
for script in kibaos-session kibaos-shell; do
  exec_line=$(sed -n 's/^exec \([^ ]*\).*/\1/p' "$HERE/$script" | head -1)
  [[ -n $exec_line ]] || fail "$script execs nothing"
  grep -Fq "\"\${pkgdir}$exec_line\"" "$HERE/../chromiumos-ash/PKGBUILD" ||
    fail "$script execs $exec_line, which the chromiumos-ash recipe does not install"
done

mapfile -t recipe_sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
mapfile -t info_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO" | sed 's/::.*//')
[[ $(printf '%s\n' "${recipe_sources[@]}") == $(printf '%s\n' "${info_sources[@]}") ]] ||
  fail '.SRCINFO and PKGBUILD list different sources'
sums=$(sed -n 's/^\tsha256sums = .*/x/p' "$HERE/.SRCINFO" | wc -l)
[[ ${sums:-0} -eq ${#recipe_sources[@]} ]] ||
  fail ".SRCINFO lists $sums checksums against ${#recipe_sources[@]} sources"
pkgrel=$(sed -n 's/^pkgrel=//p' "$HERE/PKGBUILD")
grep -Fxq "	pkgrel = $pkgrel" "$HERE/.SRCINFO" ||
  fail ".SRCINFO does not say pkgrel = $pkgrel, so it is stale"

echo "package contents test: PASS (launcher, session, shell, two tools, two desktop entries, $(find "$pkgdir" -type f | wc -l) files)"
