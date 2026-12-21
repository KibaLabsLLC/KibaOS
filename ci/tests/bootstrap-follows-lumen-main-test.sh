#!/usr/bin/env bash
# The bootstrap builds Lumen main HEAD, and never a stale pin file.
#
# There is no pins/lumen.sha any more: each run resolves the Lumen branch (main
# by default) and checks that commit out. KIBAOS_LUMEN_REVISION names one exact
# commit for a single run. This test holds the bootstrap to the branch, to the
# override above it, and to failing when the branch cannot be resolved.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() { echo "bootstrap branch test: $*" >&2; exit 1; }

# Forty hex characters each, because the bootstrap rejects anything else and a
# fixture that is not a revision would test the rejection instead.
OVERRIDE=0e3c3e4bb0b5b5c3b1f0f9ad6a0f5c6f1b5b0ae1
BRANCH_HEAD=37e0c0c5ff4e1cbb2f0d50bb1e5c8f8f9f4f8d21
GONE=1111111111111111111111111111111111111111

tree="$WORK/tree"
mkdir -p "$tree/ci" "$WORK/bin"
cp "$ROOT/ci/bootstrap-chromium-src.sh" "$tree/ci/"
cp "$ROOT/ci/resolve-deps.py" "$tree/ci/"
# The revisions the fake repository serves, one per line. GONE is not one of
# them, which is how an unreachable commit is tried without a network.
printf '%s\n' "$OVERRIDE" "$BRANCH_HEAD" >"$WORK/served"
: >"$WORK/git.log"
: >"$WORK/python.log"

# A git that answers the few questions the bootstrap asks and records every
# call, so a fetch the test did not expect is visible rather than harmless.
cat >"$WORK/bin/git" <<'FAKE'
#!/bin/sh
set -e
printf '%s\n' "$*" >>"$MOCK_GIT_LOG"

dir=.
if [ "${1:-}" = "-C" ]; then
  dir=$2
  shift 2
fi
cmd=${1:-}
[ "$#" -gt 0 ] && shift

head_file="$dir/.git/mock-head"
fetch_head="$dir/.git/mock-fetch-head"

served() { grep -Fxq -- "$1" "$MOCK_GIT_SERVED"; }

case "$cmd" in
  rev-parse)
    [ -r "$head_file" ] || exit 1
    cat "$head_file"
    ;;
  cat-file)
    # cat-file -e <rev>^{commit}
    rev=${2%^{commit}}
    [ "${1:-}" = "-e" ] || exit 2
    [ -r "$head_file" ] && [ "$(cat "$head_file")" = "$rev" ] && exit 0
    exit 1
    ;;
  ls-remote)
    served "$MOCK_GIT_BRANCH_HEAD" || exit 1
    printf '%s\t%s\n' "$MOCK_GIT_BRANCH_HEAD" "$2"
    ;;
  init)
    mkdir -p "$dir/.git"
    ;;
  remote)
    ;;
  fetch)
    # fetch --depth=1 origin <rev>
    if ! served "${3:-}"; then
      echo "fatal: remote error: upload-pack: not our ref ${3:-}" >&2
      exit 1
    fi
    printf '%s\n' "$3" >"$fetch_head"
    ;;
  checkout)
    [ -r "$fetch_head" ] || exit 2
    cp "$fetch_head" "$head_file"
    # The commit carries a DEPS file, which the bootstrap reads next. It names
    # the optional checkouts the lean sync turns off, so no warning is printed.
    {
      printf 'checkout_android = False\n'
      printf 'checkout_nacl = False\n'
      printf 'checkout_pgo_profiles = False\n'
      printf 'checkout_telemetry_dependencies = False\n'
    } >"$dir/DEPS"
    ;;
  *)
    echo "fake git: unexpected command: $cmd $*" >&2
    exit 2
    ;;
esac
FAKE
chmod +x "$WORK/bin/git"

# The resolver is a Python program and this test does not run it: what the
# bootstrap does with the revision is the question here.
cat >"$WORK/bin/python3" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" >>"$MOCK_PYTHON_LOG"
exit 0
FAKE
chmod +x "$WORK/bin/python3"

base_env=(
  "KIBAOS_LUMEN_REPOSITORY=https://example.invalid/Lumen.git"
  "KIBAOS_SYSTEM_TOOLS=0"
  "MOCK_GIT_LOG=$WORK/git.log"
  "MOCK_GIT_SERVED=$WORK/served"
  "MOCK_GIT_BRANCH_HEAD=$BRANCH_HEAD"
  "MOCK_PYTHON_LOG=$WORK/python.log"
  "PATH=$WORK/bin:/usr/bin:/bin"
)
script="$tree/ci/bootstrap-chromium-src.sh"

# The plan names the branch and does not ask git for anything. A plan that
# fetched first would make every dry run a dispatch-sized download.
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-plan" 2>&1) ||
  fail "the plan failed: ${out}"
grep -Fq 'branch:      main' <<<"$out" ||
  fail "the plan does not name the branch: ${out}"
grep -Fq 'revision:    latest main HEAD' <<<"$out" ||
  fail "the plan does not say the revision is the main HEAD: ${out}"
[[ ! -s "$WORK/git.log" ]] ||
  fail "the plan asked git for something: $(<"$WORK/git.log")"

# A plain run resolves main HEAD and checks that commit out.
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-branch" --run 2>&1) ||
  fail "a branch run failed: ${out}"
grep -Fxq -- "${BRANCH_HEAD}" "$WORK/work-branch/src/.git/mock-head" 2>/dev/null ||
  fail "the checked out revision is not main HEAD: $(<"$WORK/work-branch/src/.git/mock-head")"
grep -Fq -- "fetch --depth=1 origin ${BRANCH_HEAD}" "$WORK/git.log" ||
  fail "the branch HEAD was not what was fetched: $(<"$WORK/git.log")"
grep -Fq 'ls-remote' "$WORK/git.log" ||
  fail "the branch HEAD was not resolved: $(<"$WORK/git.log")"
[[ ! -e "$tree/pins/lumen.sha" ]] ||
  fail "the bootstrap created or requires a pin file"

# A checkout already at main HEAD that finished its sync is the warm tree, and
# fetching it again is how the last dispatch started from the first object.
fetches=$(grep -c -- "fetch --depth=1" "$WORK/git.log" || true)
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-branch" --run 2>&1) ||
  fail "the warm run failed: ${out}"
grep -Fq "Warm checkout already at ${BRANCH_HEAD}" <<<"$out" ||
  fail "a warm checkout was fetched and synced again: ${out}"
[[ "$(grep -c -- "fetch --depth=1" "$WORK/git.log" || true)" == "$fetches" ]] ||
  fail "the warm checkout was fetched again"

# The override builds one exact commit and does not ask for the branch.
: >"$WORK/git.log"
out=$(env "${base_env[@]}" KIBAOS_LUMEN_REVISION="$OVERRIDE" \
  bash "$script" --target "$WORK/work-override" --run 2>&1) ||
  fail "the override was not used: ${out}"
grep -Fxq -- "${OVERRIDE}" "$WORK/work-override/src/.git/mock-head" 2>/dev/null ||
  fail "the override did not decide the checkout"
if grep -Fq 'ls-remote' "$WORK/git.log"; then
  fail "the override asked for the branch instead: $(<"$WORK/git.log")"
fi

# An override that is not a revision stops before anything is fetched, and
# says what is wrong with it. Exiting 1 here would read as a network failure.
: >"$WORK/git.log"
status=0
out=$(env "${base_env[@]}" KIBAOS_LUMEN_REVISION=not-a-revision \
  bash "$script" --target "$WORK/work-invalid" --run 2>&1) || status=$?
[[ "$status" -eq 2 ]] ||
  fail "a malformed override exited ${status}, not 2: ${out}"
grep -Fq 'not a 40 character git revision' <<<"$out" ||
  fail "a malformed override failed without saying what is wrong: ${out}"
[[ ! -s "$WORK/git.log" ]] ||
  fail "a malformed override was fetched anyway: $(<"$WORK/git.log")"

# An override the repository does not serve fails, and names the fetch.
: >"$WORK/git.log"
if out=$(env "${base_env[@]}" KIBAOS_LUMEN_REVISION="$GONE" \
  bash "$script" --target "$WORK/work-gone" --run 2>&1); then
  fail "an unreachable override was replaced by another tree: ${out}"
fi
grep -Fq -- "${GONE}" <<<"$out" ||
  fail "the failure does not name the revision: ${out}"
grep -Fq -- "fetch --depth=1 origin ${GONE}" <<<"$out" ||
  fail "the failure does not name the fetch: ${out}"
[[ ! -r "$WORK/work-gone/src/.git/mock-head" ]] ||
  fail "something was checked out after the override failed to arrive"

# A branch that cannot be resolved fails before anything is checked out.
: >"$WORK/git.log"
if out=$(env "${base_env[@]}" MOCK_GIT_BRANCH_HEAD="$GONE" \
  bash "$script" --target "$WORK/work-unresolved" --run 2>&1); then
  fail "an unresolvable branch was accepted: ${out}"
fi
grep -Fq 'Could not resolve Lumen branch: main' <<<"$out" ||
  fail "the failure does not say the branch could not be resolved: ${out}"
[[ ! -r "$WORK/work-unresolved/src/.git/mock-head" ]] ||
  fail "something was checked out after the branch failed to resolve"

echo "bootstrap branch test: PASS"
