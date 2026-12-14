#!/usr/bin/env bash
# A patch that no longer applies must fail the series check, and a patch the
# pinned tree already carries (or one whose file the tree does not have) must
# pass it with a line that says which it is.
#
# This is the defect the old line hid: CI reported "Patch series applied
# cleanly: 20 patches (9 skipped)" and stayed green while nine patches were
# dropped from the build. The fixture below is three patches against a two-line
# tree: one applies, one has context the tree does not have, and one edits a
# file the tree does not carry. Without a decision in patches/STATUS the last
# two are drift and the check has to fail, naming each one; with the decision
# recorded it has to pass and say "carried"/"obsolete" rather than "cleanly".
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() { echo "patch series honesty test: $*" >&2; exit 1; }

SRC="$WORK/src"
PATCHES="$WORK/patches"
mkdir -p "$SRC" "$PATCHES" "$WORK/work"

# The tree: one file with two lines, and nothing else.
printf 'one\ntwo\n' >"$SRC/a.txt"
git -C "$SRC" init -q
git -C "$SRC" add a.txt
git -C "$SRC" -c user.name=fixture -c user.email=fixture@example.invalid \
  commit -q -m 'the tree the series is checked against'

# 0001 applies.
cat >"$PATCHES/0001-applies.patch" <<'PATCH'
diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
@@ -1,2 +1,3 @@
 one
 two
+three
PATCH

# 0002 does not: its context is from another tree.
cat >"$PATCHES/0002-drifts.patch" <<'PATCH'
diff --git a/a.txt b/a.txt
--- a/a.txt
+++ b/a.txt
@@ -1,2 +1,2 @@
 one
-two
+2
PATCH

# 0003 edits a file this tree does not carry.
cat >"$PATCHES/0003-gone.patch" <<'PATCH'
diff --git a/missing.txt b/missing.txt
--- a/missing.txt
+++ b/missing.txt
@@ -1,1 +1,2 @@
 one
+two
PATCH

printf '%s\n' 0001-applies.patch 0002-drifts.patch 0003-gone.patch \
  >"$PATCHES/SERIES"

check() {
  CHROME_SRC="$SRC" \
    PATCH_DIR="$PATCHES" \
    SERIES_FILE="$PATCHES/SERIES" \
    STATUS_FILE="$PATCHES/STATUS" \
    KIBAOS_WORKDIR="$WORK/work" \
    "$ROOT/ci/verify-patch-series.sh" "$@" >"$WORK/out" 2>&1
}

status=0
if check; then
  fail "a series with two unexplained skips passed: $(<"$WORK/out")"
fi
grep -Fq '0002-drifts.patch does not apply' "$WORK/out" ||
  fail "the drift was not named by patch: $(<"$WORK/out")"
grep -Fq '0003-gone.patch does not apply' "$WORK/out" ||
  fail "the second drift was not named, so the worklist stops at the first"
grep -Fq '2 without a decision' "$WORK/out" ||
  fail "the failure count did not say how many patches are undecided: $(<"$WORK/out")"
if grep -Fq 'applies cleanly' "$WORK/out"; then
  fail "a series that dropped patches called itself clean: $(<"$WORK/out")"
fi

# The decisions recorded, one of each, and the same tree passes.
printf 'carried\t0002-drifts.patch\tfixture: the tree already says two\nobsolete\t0003-gone.patch\tfixture: missing.txt is gone\n' \
  >"$PATCHES/STATUS"
if ! check; then
  fail "a series with its skips decided was refused: $(<"$WORK/out")"
fi
grep -Fq '1 applied, 1 carried, 1 obsolete' "$WORK/out" ||
  fail "the pass line does not count what it decided: $(<"$WORK/out")"
grep -Fq '0002-drifts.patch applies, but' "$WORK/out" &&
  fail "a carried patch was reported as stale as well"

# A decision that has gone stale fails: 0001 applies, so a STATUS line that
# says it does not is wrong, and the next reader would believe it.
printf 'carried\t0001-applies.patch\tfixture: nothing to do\n' \
  >"$PATCHES/STATUS"
if check; then
  fail "a STATUS line that contradicts the tree passed: $(<"$WORK/out")"
fi
grep -Fq '0001-applies.patch applies, but' "$WORK/out" ||
  fail "a stale decision was not named: $(<"$WORK/out")"

# And a decision file that cannot be read is a usage error, not a pass.
printf 'maybe\t0002-drifts.patch\tfixture: no such status\n' \
  >"$PATCHES/STATUS"
status=0
if check; then
  fail "a STATUS file with an unknown status passed"
else
  status=$?
fi
[[ $status -eq 2 ]] ||
  fail "an unknown status exited ${status}, not 2"

# A status entry that names a patch the series does not list is a typo that
# leaves the patch it meant to decide undecided, so it is refused.
printf 'obsolete\t9999-not-in-the-series.patch\tfixture: a typo\n' \
  >"$PATCHES/STATUS"
status=0
if check; then
  fail "a STATUS entry for a patch outside the series passed"
else
  status=$?
fi
[[ $status -eq 2 ]] ||
  fail "a STATUS entry outside the series exited ${status}, not 2"

echo "patch series honesty test: PASS"
