#!/usr/bin/env bash
# The bootstrap builds pins/chromium.sha, not whatever Lumen's main is today.
#
# It used to resolve the branch HEAD and force that over the warm checkout on
# every dispatch. The tree then moved under the build between runs, every file
# the checkout rewrote got a new timestamp, and ninja started the compile from
# the first object. pins/README.md already said the bootstrap reads the pin.
# This test holds it to that, and to refusing a pin that is not a revision.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() { echo "bootstrap pin test: $*" >&2; exit 1; }

tree="$WORK/tree"
mkdir -p "$tree/ci" "$tree/pins" "$WORK/bin"
cp "$ROOT/ci/bootstrap-chromium-src.sh" "$tree/ci/"
cp "$ROOT/ci/resolve-deps.py" "$tree/ci/"
cp "$ROOT/pins/chromium.sha" "$tree/pins/"

# A git that fails the moment it runs: the plan has to read the pin without
# asking the network for a branch HEAD.
printf '#!/bin/sh\nexit 1\n' >"$WORK/bin/git"
chmod +x "$WORK/bin/git"

sha=$(tr -d '[:space:]' <"$tree/pins/chromium.sha")

out=$(PATH="$WORK/bin:$PATH" bash "$tree/ci/bootstrap-chromium-src.sh" --target "$WORK/work" 2>&1) ||
  fail "the plan failed: ${out}"

grep -Fq "revision:    ${sha} (pinned)" <<<"$out" ||
  fail "the plan does not name the pinned revision: ${out}"

# A pin that is not a revision stops before anything is fetched.
printf 'not-a-revision\n' >"$tree/pins/chromium.sha"
if out=$(PATH="$WORK/bin:$PATH" bash "$tree/ci/bootstrap-chromium-src.sh" --target "$WORK/work" 2>&1); then
  fail "an invalid pin was accepted: ${out}"
fi
grep -Fq 'not a 40 character git revision' <<<"$out" ||
  fail "an invalid pin failed without saying what is wrong with it: ${out}"

echo "bootstrap pin test: PASS"
