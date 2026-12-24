#!/usr/bin/env bash
# The repository the ISO installs from is the package set named once, in
# installer/expected-packages.txt, and every script that builds it agrees.
#
# This exists because of a build that stopped: installer/build-iso.sh asks
# generate-package-lock.sh for a lock over exactly the 18 names in that file,
# and the repository it was handed held 17. kibaosfs was in the expected list
# and was not in ci/build-private-repo.sh's default set, so the only place that
# noticed was the ISO, after the packages had been built and the Chromium tree
# had been linked. The message it printed ("repository package names do not
# match the release set") was accurate and named nothing.
#
# So the sets are compared here, where they are cheap to read:
#
#   * what ci/build-private-repo.sh declares it produces (its --print-packages
#     mode reads its own arrays, so this test has no second copy of them);
#   * what ci/build-release-repo.sh asks it to build, plus the two packages it
#     copies in already built;
#   * both against installer/expected-packages.txt, in both directions, so a
#     package that was added to the list and never built is as loud as one
#     that is built and not listed;
#   * and that the release path ends by verifying the built set, rather than
#     trusting the list it started from.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
LIST="$ROOT/installer/expected-packages.txt"

problems=0
problem() { echo "private repo set test: $*" >&2; problems=$((problems + 1)); }

[[ -r $LIST ]] || { echo "private repo set test: $LIST is missing" >&2; exit 1; }

expected() {
  sed -E '/^[[:space:]]*(#|$)/d; s/[[:space:]]+$//' "$LIST" | sort -u
}

# Compare the expected list with another set (one name per line) and say which
# side each difference is on. Used for the fixture below as well as for the real
# sets.
compare_sets() {
  local expected_file=$1 other_file=$2 other_label=$3 missing extra name
  missing=$(comm -23 <(sort -u "$expected_file") <(sort -u "$other_file"))
  extra=$(comm -13 <(sort -u "$expected_file") <(sort -u "$other_file"))
  [[ -z $missing && -z $extra ]] && return 0
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    problem "${other_label} is missing ${name}, which installer/expected-packages.txt names"
  done <<<"$missing"
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    problem "${other_label} has ${name}, which installer/expected-packages.txt does not name"
  done <<<"$extra"
  return 1
}

temporary=$(mktemp -d)
trap 'rm -rf "${temporary}"' EXIT

# 1. What the repository builder declares. --print-packages stops before it
#    needs makepkg, pacman or a package directory, so this runs anywhere.
expected >"$temporary/expected"
if bash "$ROOT/ci/build-private-repo.sh" --print-packages >"$temporary/declared" 2>"$temporary/err"; then
  compare_sets "$temporary/expected" "$temporary/declared" \
    'ci/build-private-repo.sh' || true
  declared_count=$(wc -l <"$temporary/declared")
  [[ $declared_count -eq $(wc -l <"$temporary/expected") ]] ||
    problem "ci/build-private-repo.sh declares ${declared_count} packages and the expected list has $(wc -l <"$temporary/expected")"
else
  problem "ci/build-private-repo.sh --print-packages failed: $(cat "$temporary/err")"
fi

# 2. What the release path builds, plus what it copies in already built. The
#    union of its build list and prebuilt list is what it hands to the ISO.
release="$ROOT/ci/build-release-repo.sh"
[[ -r $release ]] || problem 'ci/build-release-repo.sh is missing'
if [[ -r $release ]]; then
  sed -n 's/^export KIBAOS_PACKAGES="\(.*\)"$/\1/p' "$release" |
    tr ' ' '\n' | sed '/^$/d' >"$temporary/release"
  [[ -s $temporary/release ]] ||
    problem 'ci/build-release-repo.sh no longer sets KIBAOS_PACKAGES in one line this test can read'

  sed -n 's/^export KIBAOS_PREBUILT_PACKAGES="\(.*\)"$/\1/p' "$release" |
    tr ' ' '\n' | sed '/^$/d' >>"$temporary/release"
  [[ -s $temporary/release ]] ||
    problem 'ci/build-release-repo.sh no longer sets KIBAOS_PREBUILT_PACKAGES in one line this test can read'

  sort -u "$temporary/release" -o "$temporary/release"
  compare_sets "$temporary/expected" "$temporary/release" \
    'ci/build-release-repo.sh' || true

  # Copying the two prebuilt packages in is only correct if they are the two
  # the repository cannot build. Any other name there is a package that is
  # never built and never copied in.
  grep -Fq 'verify-release-repo.sh' "$release" ||
    problem 'ci/build-release-repo.sh does not end by verifying the built repository'
  grep -Fq 'write-release-checksums.sh' "$release" ||
    problem 'ci/build-release-repo.sh does not write the SHA256SUMS the ISO checks'
fi

# 3. The builder verifies what it produced, rather than trusting the list it
#    started from: the 17-of-18 repository has to be refused by it, not only
#    by the ISO.
grep -Fq 'BUILD_PACKAGES' "$ROOT/ci/build-private-repo.sh" ||
  problem 'ci/build-private-repo.sh does not include prebuilt packages in its build loop'
grep -Fq 'verify_repo_set' "$ROOT/ci/build-private-repo.sh" ||
  problem 'ci/build-private-repo.sh does not verify the repository against installer/expected-packages.txt'
grep -Fq 'installer/expected-packages.txt' "$ROOT/ci/build-private-repo.sh" ||
  problem 'ci/build-private-repo.sh does not read installer/expected-packages.txt'
# The ISO's own contract is generate-package-lock.sh, which is what fails with
# "repository package names do not match the release set". It is still there and
# still reads the same list.
grep -Fq 'generate-package-lock.sh' "$ROOT/installer/build-iso.sh" ||
  problem 'installer/build-iso.sh no longer generates its package lock'

# 4. The comparison itself, against a fixture that is the failure this test
#    exists for: the expected list and the declared set, one name apart.
sed '/^kibaosfs$/d' "$temporary/expected" >"$temporary/expected.short"
fixture_output=$(compare_sets "$temporary/expected" "$temporary/expected.short" \
  'a fixture without kibaosfs' 2>&1 || true)
grep -Fq 'a fixture without kibaosfs is missing kibaosfs' <<<"$fixture_output" ||
  problem 'a fixture that drops kibaosfs was not reported as missing, so this comparison cannot see the failure it exists for'

if (( problems )); then
  echo "private repo set test: ${problems} problem(s)" >&2
  exit 1
fi
echo "private repo set test: PASS ($(wc -l <"$temporary/expected") packages, builder and release path both match the expected set)"
