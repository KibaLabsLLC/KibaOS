#!/usr/bin/env bash
# Every package that ships files has a package() that installs them.
#
# A PKGBUILD with a `source=` array and no `package()` still builds. makepkg
# produces a package with the right name, the right version and no files in
# it, and nothing about that looks like a failure: it is a clean build, a
# clean install, and a desktop with none of its programs. Ten packages in this
# tree were in exactly that state, and the only thing that noticed was one
# test that happened to grep for a path inside a package().
#
# So the rule is checked once, here, for every package in the repository:
# something read from a file and shipped must arrive somewhere. A metapackage
# has no sources and is skipped by the same rule rather than by a list.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
LIST="$ROOT/installer/expected-packages.txt"

fail() { echo "pkgbuild package function test: $*" >&2; exit 1; }

[[ -r $LIST ]] || fail 'installer/expected-packages.txt is missing'

failures=0
problems() { echo "pkgbuild package function test: $*" >&2; failures=$((failures + 1)); }

while IFS= read -r package; do
  [[ -n $package && $package != \#* ]] || continue
  dir="$ROOT/$package"
  [[ -r "$dir/PKGBUILD" ]] || { problems "$package has no PKGBUILD"; continue; }
  [[ -r "$dir/.SRCINFO" ]] || problems "$package has no .SRCINFO"

  # Sourced in a subshell, because that is what makepkg does and a second,
  # worse parser here would disagree with it sooner or later.
  info=$(cd "$dir" && bash -c '
    . ./PKGBUILD
    printf "sources=%s\n" "${#source[@]}"
    if declare -F package >/dev/null; then
      printf "package=yes\n"
      body=$(declare -f package)
      case $body in
        *pkgdir*) printf "installs=yes\n" ;;
        *)        printf "installs=no\n" ;;
      esac
    else
      printf "package=no\n"
    fi
    printf "pkgrel=%s\n" "${pkgrel:-}"
  ') || fail "$package: its PKGBUILD could not be read by bash"

  sources=$(sed -n 's/^sources=//p' <<<"$info")
  has_package=$(sed -n 's/^package=//p' <<<"$info")
  installs=$(sed -n 's/^installs=//p' <<<"$info")
  pkgrel=$(sed -n 's/^pkgrel=//p' <<<"$info")

  if (( sources > 0 )) && [[ $has_package != yes ]]; then
    problems "$package lists $sources source file(s) and has no package(), so it would build as an empty package"
  fi
  if [[ $has_package == yes && $installs != yes ]]; then
    problems "$package defines package() and never writes to \$pkgdir, so it installs nothing"
  fi

  # A package that was fixed has to be newer than the empty one it replaces,
  # or an installed machine keeps the empty package. The generated file and
  # the recipe are checked against each other for the same reason.
  if [[ -r "$dir/.SRCINFO" ]]; then
    recorded=$(sed -n 's/^\tpkgrel = //p' "$dir/.SRCINFO" | head -1)
    [[ "$recorded" == "$pkgrel" ]] || \
      problems "$package: .SRCINFO says pkgrel=$recorded, the PKGBUILD says pkgrel=$pkgrel"
  fi
done <"$LIST"

if (( failures )); then
  fail "$failures problem(s) in the package recipes"
fi

echo "pkgbuild package function test: PASS (every package with files installs them)"
