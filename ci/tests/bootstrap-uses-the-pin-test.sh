#!/usr/bin/env bash
# The bootstrap builds pins/lumen.sha, the Lumen commit the last green build
# used, and never whatever Lumen's main is today.
#
# It used to read pins/chromium.sha, which is a Chromium revision: a bootstrap
# that asked the Lumen repository for it either failed to check it out, which is
# loud, or built a tree nobody meant to build, which is quiet. The revert that
# deleted the pin went the other way and followed the branch HEAD on every
# dispatch, which moved the tree under the compile and started it again from
# the first object. This test holds the bootstrap to the pin, to the override
# above it, and to failing rather than fetching another tree when the pinned
# commit has left the repository.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() { echo "bootstrap pin test: $*" >&2; exit 1; }

# Forty hex characters each, because the bootstrap rejects anything else and a
# fixture that is not a revision would test the rejection instead.
PINNED=84076ff9d23644f9b08f1b0ebf788e98d997b282
OVERRIDE=0e3c3e4bb0b5b5c3b1f0f9ad6a0f5c6f1b5b0ae1
BRANCH_HEAD=37e0c0c5ff4e1cbb2f0d50bb1e5c8f8f9f4f8d21
GONE=1111111111111111111111111111111111111111

tree="$WORK/tree"
mkdir -p "$tree/ci" "$tree/pins" "$WORK/bin"
cp "$ROOT/ci/bootstrap-chromium-src.sh" "$tree/ci/"
cp "$ROOT/ci/resolve-deps.py" "$tree/ci/"
printf '%s\n' "$PINNED" >"$tree/pins/lumen.sha"
# The revisions the fake repository serves, one per line. GONE is not one of
# them, which is how a pin that has left the repository is tried without a
# network.
printf '%s\n' "$PINNED" "$OVERRIDE" "$BRANCH_HEAD" >"$WORK/served"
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
# bootstrap does with the pin is the question here.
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

# The plan names the pin without asking git for anything. A plan that fetched
# first would make every dry run a dispatch-sized download.
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-plan" 2>&1) ||
  fail "the plan failed: ${out}"
grep -Fq "revision:    ${PINNED} (pinned)" <<<"$out" ||
  fail "the plan does not name the pinned revision: ${out}"
[[ ! -s "$WORK/git.log" ]] ||
  fail "the plan asked git for something: $(<"$WORK/git.log")"

# A pinned run fetches the pin and checks that commit out. This is the
# assertion the whole file exists for: what gets built is the file, not the
# branch, and a run with a pin never asks the repository for a branch at all.
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-pinned" --run 2>&1) ||
  fail "a pinned run failed: ${out}"
grep -Fxq -- "${PINNED}" "$WORK/work-pinned/src/.git/mock-head" 2>/dev/null ||
  fail "the checked out revision is not the pin: $(<"$WORK/work-pinned/src/.git/mock-head")"
grep -Fxq -- "${PINNED}" "$tree/pins/lumen.sha" ||
  fail "the pinned run changed the pin file"
grep -Fq -- "fetch --depth=1 origin ${PINNED}" "$WORK/git.log" ||
  fail "the pin was not what was fetched: $(<"$WORK/git.log")"
if grep -Fq 'ls-remote' "$WORK/git.log"; then
  fail "a pinned run asked for the branch instead: $(<"$WORK/git.log")"
fi

# A checkout already at the pin that finished its sync is the warm tree, and
# fetching it again is how the last dispatch started from the first object.
fetches=$(grep -c -- "fetch --depth=1" "$WORK/git.log" || true)
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-pinned" --run 2>&1) ||
  fail "the warm run failed: ${out}"
grep -Fq "Warm checkout already at ${PINNED}" <<<"$out" ||
  fail "a warm checkout was fetched and synced again: ${out}"
[[ "$(grep -c -- "fetch --depth=1" "$WORK/git.log" || true)" == "$fetches" ]] ||
  fail "the warm checkout was fetched again"

# The override wins over the file, because it is for testing one commit without
# editing a tracked file.
out=$(env "${base_env[@]}" KIBAOS_LUMEN_REVISION="$OVERRIDE" \
  bash "$script" --target "$WORK/work-override" --run 2>&1) ||
  fail "the override was not used: ${out}"
grep -Fxq -- "${OVERRIDE}" "$WORK/work-override/src/.git/mock-head" 2>/dev/null ||
  fail "the override did not decide the checkout"
[[ "$(<"$tree/pins/lumen.sha")" == "$PINNED" ]] ||
  fail "the override rewrote the pin file"

# A pin that is not a revision stops before anything is fetched, and says what
# is wrong with it. Exiting 1 here would read as a network failure.
printf 'not-a-revision\n' >"$tree/pins/lumen.sha"
: >"$WORK/git.log"
status=0
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-invalid" --run 2>&1) ||
  status=$?
[[ "$status" -eq 2 ]] ||
  fail "a malformed pin exited ${status}, not 2: ${out}"
grep -Fq 'not a 40 character git revision' <<<"$out" ||
  fail "a malformed pin failed without saying what is wrong: ${out}"
[[ ! -s "$WORK/git.log" ]] ||
  fail "a malformed pin was fetched anyway: $(<"$WORK/git.log")"

# Without a pin file the bootstrap follows the branch, and says so loudly: a
# tree that quietly followed a branch is the state this pin exists to end.
rm -f "$tree/pins/lumen.sha"
: >"$WORK/git.log"
out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-branch" --run 2>&1) ||
  fail "a tree without a pin did not follow the branch: ${out}"
grep -Fq 'pins/lumen.sha is missing' <<<"$out" ||
  fail "a tree without a pin did not say so: ${out}"
grep -Fq 'warning:' <<<"$out" ||
  fail "a tree without a pin did not warn: ${out}"
grep -Fxq -- "${BRANCH_HEAD}" "$WORK/work-branch/src/.git/mock-head" 2>/dev/null ||
  fail "the branch HEAD was not checked out"
grep -Fq -- "fetch --depth=1 origin ${BRANCH_HEAD}" "$WORK/git.log" ||
  fail "the branch HEAD was not fetched: $(<"$WORK/git.log")"

# A pin the repository does not serve fails, and names the pin file and the
# fetch. Following the branch instead is how a build quietly compiled another
# tree than the series was verified against.
printf '%s\n' "$GONE" >"$tree/pins/lumen.sha"
: >"$WORK/git.log"
if out=$(env "${base_env[@]}" bash "$script" --target "$WORK/work-gone" --run 2>&1); then
  fail "a pin the repository does not serve was replaced by another tree: ${out}"
fi
grep -Fq -- "${GONE}" <<<"$out" ||
  fail "the failure does not name the revision: ${out}"
grep -Fq 'pins/lumen.sha' <<<"$out" ||
  fail "the failure does not name the pin file: ${out}"
grep -Fq -- "fetch --depth=1 origin ${GONE}" <<<"$out" ||
  fail "the failure does not name the fetch: ${out}"
if grep -Fq 'ls-remote' "$WORK/git.log"; then
  fail "the bootstrap resolved the branch instead of failing on the pin"
fi
[[ ! -r "$WORK/work-gone/src/.git/mock-head" ]] ||
  fail "something was checked out after the pinned commit failed to arrive"

echo "bootstrap pin test: PASS"
