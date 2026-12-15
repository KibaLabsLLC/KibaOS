#!/usr/bin/env bash
# The package installs what the policy, the rule and the desktop name.
#
# The trap this checks for is not a wrong path: it is no package() function at
# all. makepkg makes an empty metapackage from a recipe like that without
# saying anything, so the helper the policy annotates and the polkit rule that
# authorizes a reboot were missing from every installed machine while this
# recipe looked complete. It runs package() out of the recipe into a temporary
# directory and checks the result, then asks the policy which binary it
# annotates, so moving one and not the other fails here.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-system-helper package contents test: $*" >&2; exit 1; }
installed() { [[ -f $pkgdir/$1 ]] || fail "nothing is installed at $1"; }
runnable() { [[ -x $pkgdir/$1 ]] || fail "$1 is installed without execute permission"; }

# Does this filesystem record a mode at all? On a Windows checkout chmod is a
# no-op, so the mode checks below would pass on every file; the same test in
# the CI container checks them for real.
printf '#!/bin/sh\nexit 0\n' >"$TMP/mode-script"
install -Dm644 "$HERE/PKGBUILD" "$TMP/mode-probe"
install -Dm644 "$TMP/mode-script" "$TMP/mode-shebang"
modes=1
for probe in "$TMP/mode-probe" "$TMP/mode-shebang"; do
  [[ $(stat -c %a "$probe") == 644 ]] || modes=0
done
(( modes )) || echo "package contents test: this filesystem records no mode, so only paths are checked" >&2
exact() {  # exact path mode
  (( modes )) || return 0
  [[ $(stat -c %a "$pkgdir/$1") == "$2" ]] || \
    fail "$1 is mode $(stat -c %a "$pkgdir/$1"), not $2"
}

# Every source the recipe names, where makepkg would put it.
mapfile -t sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
for file in "${sources[@]}"; do
  case $file in *://*) continue ;; esac
  [[ -e $HERE/$file ]] || fail "the recipe names $file and it is not in the package directory"
  cp -a "$HERE/$file" "$srcdir/$file"
done

# package(), out of the recipe itself, with the two variables makepkg sets.
(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  declare -F package >/dev/null || exit 5
  package
') || fail 'package() failed, or the recipe has none, which makes an empty package'

# What package() installs.
installed usr/bin/kibaos-system-helper
runnable usr/bin/kibaos-system-helper
exact usr/bin/kibaos-system-helper 755
installed usr/share/polkit-1/actions/org.kibaos.system-helper.policy
exact usr/share/polkit-1/actions/org.kibaos.system-helper.policy 644
installed usr/share/polkit-1/rules.d/49-kibaos-power.rules
exact usr/share/polkit-1/rules.d/49-kibaos-power.rules 644
installed usr/share/licenses/kibaos-system-helper/LICENSE
exact usr/share/licenses/kibaos-system-helper/LICENSE 644

# The policy names the binary to run. pkexec runs a path and not a name on
# PATH, so an annotation pointing somewhere this package does not install is
# the same bug as no package() at all, one file further in.
exec_path=$(sed -n 's/.*policykit\.exec\.path">\([^<]*\)<.*/\1/p' \
  "$HERE/org.kibaos.system-helper.policy")
[[ -n $exec_path ]] || fail 'the policy annotates no exec.path at all'
[[ -x $pkgdir$exec_path ]] || fail "the policy runs $exec_path, which is not installed"

# The rule has to cover the actions the desktop asks for.
for action in reboot power-off suspend; do
  grep -Fq "org.freedesktop.login1.$action" \
    "$pkgdir/usr/share/polkit-1/rules.d/49-kibaos-power.rules" ||
    fail "the installed rule does not cover org.freedesktop.login1.$action"
done

# .SRCINFO is what a builder and the AUR read. It is written by hand in this
# tree, so a source in one file and not the other is drift nobody sees until
# the build.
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

echo "package contents test: PASS (helper, policy, rule, $(find "$pkgdir" -type f | wc -l) files)"
