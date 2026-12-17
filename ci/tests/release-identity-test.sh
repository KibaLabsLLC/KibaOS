#!/usr/bin/env bash
# Fixture coverage for the release identity gate.
#
# The gate exists because the pin, the package and the built tree were allowed
# to describe different things. Lumen is not a Chromium checkout any more: it
# deletes chrome/ and the rest of the browser tree, so there is no Chromium
# pin, and the version comes from the Lumen tree. The cases below hold the gate
# to that: a tree carrying VERSION 160.x passes with no pins/chromium.* file
# anywhere, a tree that disagrees with the package fails, and an absent input
# the gate was given fails rather than being skipped.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

GOOD_LUMEN=84076ff9d23644f9b08f1b0ebf788e98d997b282
OTHER_LUMEN=db481d89f470d9b1aa2f3eb0135e8a00935e071e
TREE_VERSION=160.0.8157.0
PACKAGE_VERSION=160.0.8157.0
OTHER_VERSION=160.0.8116.0

# A git that answers the one question the gate asks a tree: where its HEAD is.
# The tree itself is files, not a checkout, because the gate only asks that.
fake_bin="$TMP/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/git" <<'FAKE'
#!/bin/sh
set -e
printf '%s\n' "$*" >>"${MOCK_GIT_LOG:-/dev/null}"
while [ "${1:-}" = "-C" ]; do
  shift 2
done
case "${1:-}" in
  rev-parse)
    case "${2:-}" in
      --git-dir) printf '.\n' ;;
      HEAD)
        [ -r "${MOCK_GIT_HEAD:-}" ] || exit 1
        cat "${MOCK_GIT_HEAD}"
        ;;
      *) exit 2 ;;
    esac
    ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$fake_bin/git"

# The tree the gate is pointed at: a Lumen checkout at HEAD, with the root
# VERSION its upstream history is at and the chrome/VERSION the series writes.
source_tree() {
  local head=$1
  rm -rf "$TMP/src"
  install -d -m 0755 "$TMP/src/chrome"
  printf '%s\n' "$head" >"$TMP/head"
  printf 'MAJOR=160\nMINOR=0\nBUILD=8157\nPATCH=0\n' >"$TMP/src/VERSION"
  printf 'MAJOR=160\nMINOR=0\nBUILD=8157\nPATCH=0\n' >"$TMP/src/chrome/VERSION"
}

# A repository tree where the Lumen pin and the package agree, and no
# pins/chromium.* file exists at all.
build_fixture() {
  local head=${1:-$GOOD_LUMEN}
  rm -rf "$TMP/tree"
  install -d -m 0755 "$TMP/tree/pins" "$TMP/tree/chromiumos-ash"
  printf '%s\n' "$GOOD_LUMEN" >"$TMP/tree/pins/lumen.sha"
  printf 'pkgname=chromiumos-ash\npkgver=%s\npkgrel=1\n' "$PACKAGE_VERSION" \
    >"$TMP/tree/chromiumos-ash/PKGBUILD"
  printf 'pkgbase = chromiumos-ash\n\tpkgver = %s\n\tpkgrel = 1\n' "$PACKAGE_VERSION" \
    >"$TMP/tree/chromiumos-ash/.SRCINFO"
  : >"$TMP/git.log"
  source_tree "$head"
}

gate() {
  KIBAOS_IDENTITY_ROOT="$TMP/tree" \
    PATH="$fake_bin:$PATH" \
    MOCK_GIT_HEAD="$TMP/head" \
    MOCK_GIT_LOG="$TMP/git.log" \
    "$ROOT/ci/verify-release-identity.sh" "$@"
}

refuses() {
  local what=$1
  shift
  if gate "$@" >"$TMP/out" 2>&1; then
    printf 'release identity gate accepted %s\n' "$what" >&2
    cat "$TMP/out" >&2
    exit 1
  fi
}

accepts() {
  local what=$1
  shift
  if ! gate "$@" >"$TMP/out" 2>&1; then
    printf 'release identity gate refused %s\n' "$what" >&2
    cat "$TMP/out" >&2
    exit 1
  fi
}

# The case this gate was rewritten for: a tree carrying VERSION 160.x passes
# with no Chromium pin to read or compare, and the note says which version the
# binary and the package carry.
build_fixture
if [[ -n $(find "$TMP/tree/pins" -name 'chromium.*' -print -quit) ]]; then
  echo 'the fixture carries a Chromium pin, which the gate no longer reads' >&2
  exit 1
fi
accepts 'a tree carrying VERSION 160.x with no Chromium pin' --tree "$TMP/src"
grep -Fq "version ${PACKAGE_VERSION}" "$TMP/out" ||
  { echo 'the pass line does not name the version the tree carries' >&2; cat "$TMP/out" >&2; exit 1; }
grep -Fq "Lumen ${GOOD_LUMEN:0:12}" "$TMP/out" ||
  { echo 'the pass line does not name the Lumen revision' >&2; cat "$TMP/out" >&2; exit 1; }
if grep -Fq "VERSION is ${TREE_VERSION}" "$TMP/out"; then
  echo 'a tree whose two version files agree was noted as differing' >&2
  cat "$TMP/out" >&2
  exit 1
fi
if grep -Fq 'Chromium revision' "$TMP/out"; then
  echo 'the gate still mentions a Chromium revision' >&2
  cat "$TMP/out" >&2
  exit 1
fi

# A tree ahead of its pin is a note, not a failure: VERSION is where the
# fork's history is, chrome/VERSION is what the series writes and what the
# binary reports, and moving the pin is what closes the gap.
build_fixture
printf 'MAJOR=161\nMINOR=0\nBUILD=8200\nPATCH=0\n' >"$TMP/src/VERSION"
accepts 'a tree whose VERSION is ahead of its chrome/VERSION' --tree "$TMP/src"
grep -Fq 'VERSION is 161.0.8200.0' "$TMP/out" ||
  { echo 'a tree ahead of its chrome/VERSION was not noted' >&2; cat "$TMP/out" >&2; exit 1; }

# The same files with no tree: the state before a bootstrap. The gate passes
# on the pin and the package, and says the tree checks were skipped rather
# than reporting a tree check it never made.
build_fixture
accepts 'the pin and the package with no tree'
grep -Fq 'tree: skipped, no tree was given' "$TMP/out" ||
  { echo 'the pass line does not name the skipped tree checks' >&2; cat "$TMP/out" >&2; exit 1; }

# A tree only implied by the environment, not there yet, is skipped by name.
build_fixture
export KIBAOS_LUMEN_TREE="$TMP/absent"
accepts 'a tree path that does not exist yet'
grep -Fq 'does not exist yet' "$TMP/out" ||
  { echo 'an absent implied tree was not named' >&2; cat "$TMP/out" >&2; exit 1; }
unset KIBAOS_LUMEN_TREE

# A tree given with --tree is an input the caller named, so an absent one is a
# failure rather than a skip.
build_fixture
refuses 'a tree given with --tree that is not there' --tree "$TMP/absent"
grep -Fq 'was given with --tree, but it is not there' "$TMP/out" ||
  { echo 'an absent named tree did not say why' >&2; cat "$TMP/out" >&2; exit 1; }

# The pin is required, and it is the only pin.
build_fixture
rm -f "$TMP/tree/pins/lumen.sha"
refuses 'a tree with no Lumen pin' --tree "$TMP/src"

build_fixture
printf 'not-a-revision\n' >"$TMP/tree/pins/lumen.sha"
refuses 'a Lumen pin that is not a revision' --tree "$TMP/src"

# The tree has to prove the pin by being it.
build_fixture "$OTHER_LUMEN"
refuses 'a Lumen HEAD that is not pins/lumen.sha' --tree "$TMP/src"

# The version the series writes into the tree is what the package carries.
build_fixture
sed -i 's/BUILD=8157/BUILD=8158/' "$TMP/src/chrome/VERSION"
refuses 'a chrome/VERSION that is not the package version' --tree "$TMP/src"

# A tree with neither version file cannot prove a version.
build_fixture
rm -f "$TMP/src/VERSION" "$TMP/src/chrome/VERSION"
refuses 'a tree with neither VERSION nor chrome/VERSION' --tree "$TMP/src"
grep -Fq 'carries neither a usable VERSION nor a usable chrome/VERSION' "$TMP/out" ||
  { echo 'a tree with no version did not say what is missing' >&2; cat "$TMP/out" >&2; exit 1; }

# A root VERSION alone is the version, when the series has not been applied.
build_fixture
rm -f "$TMP/src/chrome/VERSION"
printf 'pkgname=chromiumos-ash\npkgver=%s\npkgrel=1\n' "$TREE_VERSION" \
  >"$TMP/tree/chromiumos-ash/PKGBUILD"
printf 'pkgbase = chromiumos-ash\n\tpkgver = %s\n\tpkgrel = 1\n' "$TREE_VERSION" \
  >"$TMP/tree/chromiumos-ash/.SRCINFO"
accepts 'a tree whose VERSION is the only version file' --tree "$TMP/src"
grep -Fq 'no chrome/VERSION' "$TMP/out" ||
  { echo 'a tree without chrome/VERSION did not say so' >&2; cat "$TMP/out" >&2; exit 1; }

# The package has to declare a version, and the generated metadata has to agree.
build_fixture
sed -i 's/^pkgver=.*/pkgver=158/' "$TMP/tree/chromiumos-ash/PKGBUILD"
refuses 'a pkgver that is not a dotted version'

build_fixture
sed -i 's/pkgver = .*/pkgver = 158.0.8016.0/' "$TMP/tree/chromiumos-ash/.SRCINFO"
refuses 'generated metadata declaring another version'

build_fixture
rm -f "$TMP/tree/chromiumos-ash/.SRCINFO"
refuses 'a package with no generated metadata'

build_fixture
rm -f "$TMP/tree/chromiumos-ash/PKGBUILD"
refuses 'a package with no PKGBUILD'

# A version in prose is a claim somebody will believe.
build_fixture
printf 'KibaOS ships Chromium 152.0.7947.0.\n' >"$TMP/tree/NOTES.md"
refuses 'a document naming a version the tree does not carry' --tree "$TMP/src"

# And the same document naming the right one is not a failure. A gate that
# refuses correct trees gets switched off within the week.
build_fixture
printf 'KibaOS ships Chromium %s.\n' "$PACKAGE_VERSION" >"$TMP/tree/NOTES.md"
accepts 'a document naming the version the tree carries' --tree "$TMP/src"

printf 'release identity fixture: PASS\n'
