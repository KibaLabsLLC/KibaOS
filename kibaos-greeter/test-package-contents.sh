#!/usr/bin/env bash
# The package installs the login screen, every module it imports, and the
# example greetd config that names it.
#
# There was no package() function, so makepkg made an empty metapackage: the
# launcher, the session wrapper, the modules behind them and the greetd example
# were installed on no machine, and greetd had nothing to start. This runs
# package() out of the recipe and then checks the two directories the greeter
# imports from, every module it names, and the digests the recipe records.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-greeter package contents test: $*" >&2; exit 1; }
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
mapfile -t sums < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${sha256sums[@]}"')
mapfile -t modules < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${_module[@]}"')
[[ ${#sources[@]} -eq ${#sums[@]} ]] ||
  fail "the recipe lists ${#sources[@]} sources and ${#sums[@]} checksums"

# Where each source really lives. The flat top level entries are symlinks into
# the package, and a checkout that does not create symlinks keeps the target
# path in a small file instead, so the target is named here rather than copied.
source_path() {
  case $1 in
    extract-copy.py) printf '%s\n' tools/extract-copy.py ;;
    kibaos-greeter.pot) printf '%s\n' po/kibaos-greeter.pot ;;
    *)
      if [[ -f $HERE/kibaos_greeter/$1 ]]; then printf '%s\n' "kibaos_greeter/$1"
      elif [[ -f $HERE/tests/$1 ]]; then printf '%s\n' "tests/$1"
      else printf '%s\n' "$1"
      fi ;;
  esac
}

# Every source, as makepkg would stage it, and each one against the digest the
# recipe records for it. A stale digest stops the real build at its integrity
# check, and the message it stops with is about a download that never happened.
for i in "${!sources[@]}"; do
  path=$(source_path "${sources[$i]}")
  [[ -f $HERE/$path ]] || fail "the recipe names ${sources[$i]} and $path is not there"
  cp -a "$HERE/$path" "$srcdir/${sources[$i]}"
  actual=$(sha256sum "$srcdir/${sources[$i]}" | cut -d' ' -f1)
  [[ $actual == "${sums[$i]}" ]] ||
    fail "the recorded digest for ${sources[$i]} is not the digest of $path"
done

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  declare -F package >/dev/null || exit 5
  package
') || fail 'package() failed, or the recipe has none, which makes an empty package'

installed usr/bin/kibaos-greeter
runnable usr/bin/kibaos-greeter
exact usr/bin/kibaos-greeter 755
installed usr/lib/kibaos-greeter/kibaos-greeter-session
runnable usr/lib/kibaos-greeter/kibaos-greeter-session
exact usr/lib/kibaos-greeter/kibaos-greeter-session 755
installed usr/share/kibaos-greeter/kibaos.toml.example
exact usr/share/kibaos-greeter/kibaos.toml.example 644
installed usr/share/polkit-1/rules.d/49-kibaos-greeter-network.rules
exact usr/share/polkit-1/rules.d/49-kibaos-greeter-network.rules 644
installed usr/share/doc/kibaos-greeter/README.md
exact usr/share/doc/kibaos-greeter/README.md 644
installed usr/share/licenses/kibaos-greeter/LICENSE
exact usr/share/licenses/kibaos-greeter/LICENSE 644

# Every module, in the directory the launcher puts on sys.path. A module in the
# tree and not in the package is a login screen whose first import fails.
for module in "${modules[@]}"; do
  installed "usr/lib/kibaos-greeter/kibaos_greeter/$module"
  exact "usr/lib/kibaos-greeter/kibaos_greeter/$module" 644
done
grep -Fq 'sys.path.insert(0, "/usr/lib/kibaos-greeter")' "$HERE/kibaos-greeter" ||
  fail 'the launcher no longer imports from the installed directory'
grep -Fq 'from kibaos_greeter.app import run' "$HERE/kibaos-greeter" ||
  fail 'the launcher no longer imports the app module'

# The wrapper greetd is told to run, and the greeter it starts.
grep -Fq '"/usr/lib/kibaos-greeter/kibaos-greeter-session"' \
  "$HERE/kibaos.toml.example" ||
  fail 'the example greetd config does not name the installed session wrapper'
grep -Fq ' /usr/bin/kibaos-greeter' "$HERE/kibaos-greeter-session" &&
  grep -Fq -- '--session "$session_command"' "$HERE/kibaos-greeter-session" ||
  fail 'the session wrapper does not start the installed greeter'

# The install script copies the example by path, so the two have to agree.
grep -Fq '/usr/share/kibaos-greeter/kibaos.toml.example' \
  "$HERE/kibaos-greeter.install" ||
  fail 'the install script copies the example from a path this package does not install'

# The two state directories, which the modules name in their own defaults and
# the install script gives to the greeter user.
for path in usr/lib/kibaos-greeter/kibaos_greeter/accounts.py \
    usr/lib/kibaos-greeter/kibaos_greeter/locate.py; do
  grep -Fq '/var/lib/kibaos-greeter' "$pkgdir/$path" ||
    grep -Fq '/var/cache/kibaos-greeter' "$pkgdir/$path" ||
    fail "$path no longer names a state directory this package creates"
done
[[ -d $pkgdir/var/lib/kibaos-greeter ]] ||
  fail 'package() does not create /var/lib/kibaos-greeter'
[[ -d $pkgdir/var/cache/kibaos-greeter ]] ||
  fail 'package() does not create /var/cache/kibaos-greeter'

# The tests are in the recipe so the build can run them; they are not part of
# what an installed machine gets.
if find "$pkgdir" -name '*_test.py' -print -quit | grep -q .; then
  fail 'the package installs the test suite'
fi

mapfile -t info_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO" | sed 's/::.*//')
[[ $(printf '%s\n' "${sources[@]}") == $(printf '%s\n' "${info_sources[@]}") ]] ||
  fail '.SRCINFO and PKGBUILD list different sources'
count=$(sed -n 's/^\tsha256sums = .*/x/p' "$HERE/.SRCINFO" | wc -l)
[[ ${count:-0} -eq ${#sources[@]} ]] ||
  fail ".SRCINFO lists $count checksums against ${#sources[@]} sources"
pkgrel=$(sed -n 's/^pkgrel=//p' "$HERE/PKGBUILD")
grep -Fxq "	pkgrel = $pkgrel" "$HERE/.SRCINFO" ||
  fail ".SRCINFO does not say pkgrel = $pkgrel, so it is stale"

echo "package contents test: PASS (launcher, session wrapper, ${#modules[@]} modules, greetd example, state directories, $(find "$pkgdir" -type f | wc -l) files)"
