#!/usr/bin/env bash
# The package installs the supervisor the greetd config runs, the session
# control the desktop signs out with, and the units that start them.
#
# No package() function meant makepkg made an empty metapackage, so greetd had
# no KibaOS config, no supervisor and no session control anywhere. This runs
# package() out of the recipe and then asks the installed files for the paths
# they name, because a config that names a command this package does not
# install is the same failure one file further in.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-login package contents test: $*" >&2; exit 1; }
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
  # Flat under the basename, which is where makepkg puts every local source
  # (extract_file links it into ${srcdir} itself), including this one, which
  # lives in tests/ in the tree.
  cp -a "$HERE/$file" "$srcdir/$(basename "$file")"
done

# check() runs the half of the session tests that needs no bubblewrap and no
# root, against the staged tree. It is run here as well, because a check()
# that names a file makepkg does not stage is a check that fails on the build
# machine and nowhere else.
(cd "$HERE" && srcdir=$srcdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir
  . ./PKGBUILD
  declare -F check >/dev/null || exit 4
  check
') || fail 'check() failed, or the recipe has none'

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  declare -F package >/dev/null || exit 5
  package
') || fail 'package() failed, or the recipe has none, which makes an empty package'

# The two commands, and ci/vm-smoke.sh asks pacman which package owns
# /usr/bin/kibaos-session-control.
installed usr/bin/kibaos-session-control
runnable usr/bin/kibaos-session-control
exact usr/bin/kibaos-session-control 755
installed usr/bin/kibaos-session-supervisor
runnable usr/bin/kibaos-session-supervisor
exact usr/bin/kibaos-session-supervisor 755

# The display manager unit installer/bin/kibaos-install enables, and the
# secondary greeter unit the switch-user path starts.
installed usr/lib/systemd/system/kibaos-greetd.service
exact usr/lib/systemd/system/kibaos-greetd.service 644
installed usr/lib/systemd/system/kibaos-greetd-vt@.service
exact usr/lib/systemd/system/kibaos-greetd-vt@.service 644
installed usr/lib/kibaos-login/kibaos-greetd-vt
runnable usr/lib/kibaos-login/kibaos-greetd-vt
exact usr/lib/kibaos-login/kibaos-greetd-vt 755

installed etc/greetd/kibaos.toml
exact etc/greetd/kibaos.toml 644
installed usr/share/polkit-1/rules.d/49-kibaos-greeter-switch.rules
exact usr/share/polkit-1/rules.d/49-kibaos-greeter-switch.rules 644
installed usr/share/licenses/kibaos-login/LICENSE
exact usr/share/licenses/kibaos-login/LICENSE 644

# The three paths this package names for itself.
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-greetd-vt@.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] ||
  fail "kibaos-greetd-vt@.service runs $start, which is not installed"
config=$(sed -n 's/.*--config[= ]\([^ "]*\).*/\1/p' "$HERE/kibaos-greetd.service")
[[ -f $pkgdir$config ]] ||
  fail "kibaos-greetd.service reads $config, which is not installed"
grep -Fq -- '--session-wrapper /usr/bin/kibaos-session-supervisor' \
  "$pkgdir/etc/greetd/kibaos.toml" ||
  fail 'the greetd config does not use the supervisor this package installs'

# The migrate script in kibaos-login.install rewrites the config by the path
# it is installed at, so the two have to name the same file.
grep -Fq '/etc/greetd/kibaos.toml' "$HERE/kibaos-login.install" ||
  fail 'the install script does not name the config this package installs'

# backup= names files the package installs, and the config is the one this
# package's installer script migrates.
mapfile -t backups < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${backup[@]}"')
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

echo "package contents test: PASS (supervisor, session control, greeter units, greetd config, $(find "$pkgdir" -type f | wc -l) files)"
