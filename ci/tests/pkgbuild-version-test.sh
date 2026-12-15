#!/usr/bin/env bash
# The Chromium milestone in this repository is one number, and every recipe that
# names it says the same thing.
#
# This exists because of a real install failure. The desktop and the full meta
# package require `chromiumos-ash>=X`, and X was a constant in four recipes that
# were each edited by hand. Nothing compared them, so the tree could ship a
# metabpackage that demanded a version of the browser package no recipe in the
# tree would produce: pacman refuses the install, and the message is about a
# dependency and not about the four files that disagree.
#
# The pin files are gone (`pins/chromium.sha`, `pins/chromium.version`,
# `pins/chromium.provenance`), so nothing here reads them any more. The number
# that matters is the one the tree the build compiles carries in its //VERSION,
# and `chromiumos-ash/PKGBUILD` records it. So:
#
#   * every recipe that mirrors the milestone declares the same pkgver;
#   * every version constraint on `chromiumos-ash` or `kibaos` is one the
#     repository can satisfy (it is never above the milestone);
#   * `.SRCINFO` says what the recipe says, so the package that is published
#     is the one the recipe describes;
#   * no recipe reads a pin file that no longer exists;
#   * when a Lumen tree is on this machine, its //VERSION is that number. That
#     is the check against the build itself, and it is a skip on a machine
#     without the tree, said out loud rather than passed.
#
# installer/expected-packages.txt is a list of directory names and stays one:
# a version in it would make the ISO's package lock change every time the
# browser moves, and `generate-package-lock.sh` compares it to package names.
set -Eeuo pipefail

ROOT=${KIBAOS_SOURCE_ROOT:-$(cd -- "$(dirname -- "$0")/../.." && pwd -P)}
LIST="$ROOT/installer/expected-packages.txt"

problems=0
problem() { echo "pkgbuild version test: $*" >&2; problems=$((problems + 1)); }
skip() { echo "pkgbuild version test: SKIP ($*)"; }

# The package that is built at the milestone. Its pkgver is the recorded
# number: every other recipe that mirrors it is compared against it.
milestone=$(sed -n 's/^pkgver=//p' "$ROOT/chromiumos-ash/PKGBUILD")
[[ $milestone =~ ^[0-9]+(\.[0-9]+)+$ ]] ||
  { echo "pkgbuild version test: chromiumos-ash/PKGBUILD has no static pkgver" >&2; exit 1; }

# The recipes that take the browser's version as their own.
mirrors=()
for package in kibaos kibaos-android kibaos-full; do
  mirrors+=("$package")
done

srcinfo_pkgver() {
  sed -n 's/^\tpkgver = //p' "$1"
}

# >= in the way comparison tools read it, which is what pacman uses.
at_least() {
  [[ $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1) == "$2" ]]
}

for package in "${mirrors[@]}"; do
  dir="$ROOT/$package"
  [[ -r $dir/PKGBUILD && -r $dir/.SRCINFO ]] ||
    { problem "$package has no PKGBUILD or .SRCINFO"; continue; }
  own=$(sed -n 's/^pkgver=//p' "$dir/PKGBUILD")
  [[ $own == "$milestone" ]] ||
    problem "$package is $own and chromiumos-ash is $milestone, and $package mirrors it"
  recorded=$(srcinfo_pkgver "$dir/.SRCINFO")
  [[ $recorded == "$own" ]] ||
    problem "$package: .SRCINFO says pkgver=$recorded, the PKGBUILD says $own"
done

# Read each recipe's depends= as bash reads it, once, so an array that spans
# several lines is read the same way makepkg reads it.
for package in $(sed -E '/^[[:space:]]*(#|$)/d' "$LIST"); do
  dir="$ROOT/$package"
  [[ -r $dir/PKGBUILD ]] || continue
  while IFS= read -r dep; do
    [[ $dep =~ '^(chromiumos-ash|kibaos)>=([0-9][0-9A-Za-z.:_-]*)' ]] || continue
    version=${BASH_REMATCH[2]}
    at_least "$milestone" "$version" ||
      problem "$package/PKGBUILD requires ${BASH_REMATCH[1]}>=${version} and this repository produces ${BASH_REMATCH[1]} ${milestone}: pacman cannot satisfy it"
  done < <(cd "$dir" && bash -c '. ./PKGBUILD; printf "%s\n" "${depends[@]}" "${makedepends[@]}" "${checkdepends[@]}" "${optdepends[@]}"' 2>/dev/null || true)
done

# The published metadata has to say the same thing, or the repository serves a
# dependency the recipe does not have.
for package in "${mirrors[@]}"; do
  recorded=$(sed -n 's/^\tdepends = //p' "$ROOT/$package/.SRCINFO" |
    grep -E '^(chromiumos-ash|kibaos)>=' || true)
  [[ -n $recorded ]] || continue
  while IFS= read -r dep; do
    version=${dep##*>=}
    at_least "$milestone" "$version" ||
      problem "$package/.SRCINFO records ${dep}, which this repository cannot satisfy at ${milestone}"
  done <<<"$recorded"
done

# A pin file that no longer exists. Read from the code, with comments stripped:
# a comment that says the pins are gone is not a read of one.
for package in $(sed -E '/^[[:space:]]*(#|$)/d' "$LIST"); do
  file="$ROOT/$package/PKGBUILD"
  [[ -r $file ]] || continue
  if sed 's/#.*//' "$file" | grep -Eq 'pins/chromium\.(sha|version|provenance)'; then
    problem "$package/PKGBUILD reads a pin file that was removed (pins/chromium.*)"
  fi
done

# The list of package directories is a list of names. A version in it would make
# the ISO's package lock change with every browser move, and every comparison
# that reads it (generate-package-lock.sh, verify-release-repo.sh, the gate)
# compares names.
[[ -r $LIST ]] || { echo "pkgbuild version test: $LIST is missing" >&2; exit 1; }
while IFS= read -r line; do
  [[ -n $line && $line != \#* ]] || continue
  [[ $line =~ ^[a-z0-9][a-z0-9@._+-]*$ ]] ||
    problem "installer/expected-packages.txt names something that is not a bare package name: $line"
done <"$LIST"

# The tree itself, when it is here. VERSION in a Lumen checkout is the file
# `//VERSION` the fork rewrote; the built package's pkgver has to be that
# number, or the package is labelled 160 while it carries a 161 binary.
lumen=${KIBAOS_LUMEN_TREE:-}
if [[ -z $lumen && -d $ROOT/../Lumen ]]; then
  lumen=$(cd -- "$ROOT/../Lumen" && pwd -P)
fi
if [[ -n $lumen ]]; then
  version_file=
  for candidate in chrome/VERSION VERSION; do
    [[ -r $lumen/$candidate ]] && { version_file=$lumen/$candidate; break; }
  done
  if [[ -n $version_file ]]; then
    tree_version=$(sed -n 's/^MAJOR=//p' "$version_file")
    if [[ -n $tree_version ]]; then
      tree_version="${tree_version}.$(sed -n 's/^MINOR=//p' "$version_file")"
      tree_version="${tree_version}.$(sed -n 's/^BUILD=//p' "$version_file")"
      tree_version="${tree_version}.$(sed -n 's/^PATCH=//p' "$version_file")"
      [[ $tree_version == "$milestone" ]] ||
        problem "the Lumen tree is ${tree_version} and chromiumos-ash is ${milestone}"
    fi
  else
    skip "$version_file has no MAJOR/MINOR/BUILD/PATCH lines"
  fi
else
  skip 'no Lumen tree on this machine, so the milestone is only checked against the recipes; run with KIBAOS_LUMEN_TREE=/path/to/Lumen to check it against //VERSION'
fi

if (( problems )); then
  echo "pkgbuild version test: ${problems} problem(s)" >&2
  exit 1
fi

# A check that has never failed is a check nobody knows the shape of. This one
# is run against a copy of the five files it reads, with one recipe left behind
# at the old milestone, and it has to go red: that is the exact edit (one file
# bumped, another forgotten) this test exists to catch.
if [[ ${KIBAOS_VERSION_TEST_SELFTEST:-0} != 1 ]]; then
  fixture=$(mktemp -d)
  trap 'rm -rf "${fixture}"' EXIT
  mkdir -p "$fixture/installer" "$fixture/ci" "$fixture/chromiumos-ash"
  cp -a "$ROOT/chromiumos-ash/PKGBUILD" "$fixture/chromiumos-ash/"
  cp -a "$ROOT/ci/export-aur-bundles.sh" "$fixture/ci/"
  printf 'kibaos\nkibaos-android\nkibaos-full\n' >"$fixture/installer/expected-packages.txt"
  for package in kibaos kibaos-android kibaos-full; do
    mkdir -p "$fixture/$package"
    cp -a "$ROOT/$package/PKGBUILD" "$ROOT/$package/.SRCINFO" "$fixture/$package/"
  done
  sed -i 's/^pkgver=.*/pkgver=157.0.8100.0/' "$fixture/kibaos-android/PKGBUILD"
  if KIBAOS_SOURCE_ROOT="$fixture" KIBAOS_VERSION_TEST_SELFTEST=1 \
      bash "$0" >"$fixture/out" 2>&1; then
    echo 'pkgbuild version test: a fixture with one recipe at the old milestone passed, so this check cannot see the failure it exists for' >&2
    exit 1
  fi
  grep -Fq 'kibaos-android is 157.0.8100.0 and chromiumos-ash is' "$fixture/out" ||
    { echo 'pkgbuild version test: the fixture failed for some other reason than the milestone' >&2; sed 's/^/  /' "$fixture/out" >&2; exit 1; }
  echo 'pkgbuild version test: the fixture with one stale recipe is rejected, as it should be'
fi

echo "pkgbuild version test: PASS (milestone ${milestone} in ${#mirrors[@]} recipes and every constraint)"
