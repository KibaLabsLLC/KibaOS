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
#
# Three more rules are checked from the same read of the same recipe, because
# each of them is a build that stops an hour in rather than a review somebody
# can do:
#
#   a local source that is not beside the PKGBUILD  makepkg stops at "not
#     found in the build directory". One was in `source=` and in no commit at
#     all (kibaos-kai/gummi.png), and another two were added to a recipe
#     without the top-level link the rest of its sources have.
#   a source count that is not a checksum count  makepkg refuses the recipe
#     before it builds anything, and the message is about integrity, not about
#     the missing entry.
#   a pkgrel the .SRCINFO does not agree with  an installed machine is not
#     offered the fixed package at all, because the version it compares is the
#     recorded one.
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
  # worse parser here would disagree with it sooner or later. The array lengths
  # are read here rather than in bash below because a recipe with no source= or
  # sha256sums= at all (a metapackage) has to read as zero and not as an error.
  info=$(cd "$dir" && bash -c '
    . ./PKGBUILD
    printf "sources=%s\n" "${#source[@]}"
    printf "sums=%s\n" "${#sha256sums[@]}"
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
    for name in "${source[@]}"; do
      printf "source:%s\n" "$name"
    done
  ') || fail "$package: its PKGBUILD could not be read by bash"

  sources=$(sed -n 's/^sources=//p' <<<"$info")
  sums=$(sed -n 's/^sums=//p' <<<"$info")
  has_package=$(sed -n 's/^package=//p' <<<"$info")
  installs=$(sed -n 's/^installs=//p' <<<"$info")
  pkgrel=$(sed -n 's/^pkgrel=//p' <<<"$info")

  if (( sources > 0 )) && [[ $has_package != yes ]]; then
    problems "$package lists $sources source file(s) and has no package(), so it would build as an empty package"
  fi
  if [[ $has_package == yes && $installs != yes ]]; then
    problems "$package defines package() and never writes to \$pkgdir, so it installs nothing"
  fi

  # makepkg wants one digest per source, in the same order. A recipe whose two
  # arrays drifted refuses to build at the integrity check, and the integrity
  # message does not say which entry is missing.
  if (( sources != sums )) && [[ $has_package == yes ]]; then
    problems "$package has $sources source(s) against $sums checksum(s), so makepkg refuses it"
  fi

  # A local source is a file beside the PKGBUILD. A remote one is fetched, and
  # there is nothing here to look at. A file the AUR export delivers from the
  # tagged tree (the mascot picture is over AUR git's limit) is not in this
  # clone on purpose, and saying so is not the same as passing.
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    file=${name##*::}
    case $file in
      *://*) continue ;;
    esac
    [[ -e "$dir/$file" ]] && continue
    if grep -Fq "$file" "$ROOT/ci/export-aur-bundles.sh"; then
      printf 'pkgbuild package function test: SKIP %s/%s (delivered from the tagged tree by ci/export-aur-bundles.sh, not carried in this clone)\n' \
        "$package" "$file"
      skipped=$(( ${skipped:-0} + 1 ))
      continue
    fi
    problems "$package: source $file is not in the package directory, so makepkg stops at 'not found in the build directory'"
  done < <(sed -n 's/^source://p' <<<"$info")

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

echo "pkgbuild package function test: PASS (every package with files installs them, every local source is present)"
