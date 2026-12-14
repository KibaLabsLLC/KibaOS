#!/usr/bin/env bash
# Run every package's contents test.
#
# The gate that reads the recipes compares them to each other. This runs them.
# A PKGBUILD with sources and no package() function builds an empty
# metapackage and says nothing, and no comparison between two text files can
# see that: the only way to know what a recipe installs is to run its package()
# and look. Each package's own test does that in a temporary directory, and
# this is the one place that runs all of them, so a new package cannot be
# forgotten the way eight of them already were.
#
# A package whose package() needs a compiler, a browser or the network is not
# here and is named at the end rather than silently covered.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
ROOT=$(cd -- "$HERE/../.." && pwd -P)

shopt -s nullglob
tests=("$ROOT"/*/test-package-contents.sh)
shopt -u nullglob

if (( ${#tests[@]} == 0 )); then
  echo 'package contents: no test-package-contents.sh found, which is itself a failure' >&2
  exit 1
fi

failed=()
for test in "${tests[@]}"; do
  package=$(basename "$(dirname "$test")")
  # Run it with bash rather than exec: a fresh clone on a filesystem that does
  # not keep the mode still has to be able to run the check.
  if output=$(bash "$test" 2>&1); then
    printf '  ok    %s\n' "$package"
  else
    printf '  FAIL  %s\n' "$package"
    printf '%s\n' "$output" | sed 's/^/        /' >&2
    failed+=("$package")
  fi
done

# What is not covered, said out loud. These recipes have a package() that reads
# a tree it has to fetch or compile, which this check does not have.
untested=()
# And what has no excuse: a recipe whose package() installs files that are all
# beside it needs no compiler, no browser and no network, so a contents test can
# run anywhere. One that has none is a package nobody has ever looked inside,
# which is how twelve of them came to build empty packages.
unguarded=()
for dir in "$ROOT"/*/; do
  package=$(basename "$dir")
  [[ -f $dir/PKGBUILD ]] || continue
  [[ -f $dir/test-package-contents.sh ]] && continue
  grep -q '^package()' "$dir/PKGBUILD" || continue
  # A remote source is fetched, and what it unpacks is not here: those recipes
  # need the network and are named, not required.
  remote=$(cd "$dir" && bash -c '. ./PKGBUILD; for s in "${source[@]}"; do case $s in *://*|git+*) echo remote; break ;; esac; done')
  if grep -q '^build()' "$dir/PKGBUILD" || [[ $remote == remote ]]; then
    untested+=("$package")
  else
    unguarded+=("$package")
  fi
done
if (( ${#untested[@]} )); then
  printf 'package contents: no contents test for %s (their package() needs a build)\n' \
    "${untested[*]}"
fi

if (( ${#failed[@]} )); then
  echo "package contents: ${#failed[@]} of ${#tests[@]} packages failed: ${failed[*]}" >&2
  exit 1
fi
if (( ${#unguarded[@]} )); then
  echo "package contents: ${unguarded[*]} install files beside the PKGBUILD and have no test-package-contents.sh, so nothing reads what they install" >&2
  exit 1
fi
echo "package contents: ${#tests[@]} packages pass"
