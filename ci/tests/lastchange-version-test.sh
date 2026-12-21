#!/usr/bin/env bash
# The lastchange hooks for the main Lumen checkout read its HEAD commit.
#
# Lumen commits carry no Change-Id, so lastchange.py's default --filter
# (^Change-Id:) matches nothing in the shallow checkout and the hooks fall back
# to version 0.0.0. The resolver adds --filter=. to those hooks; the skia and
# dawn sub-checkout hooks keep the default filter.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOLVER="${SCRIPT_DIR}/resolve-deps.py"

fail() {
  echo "lastchange version test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-lastchange-test.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

root="${tmp}/root"
mkdir -p "${root}/src/build/util"
cat >"${root}/src/build/util/lastchange.py" <<'PY'
import os
import sys
with open(os.environ["LASTCHANGE_LOG"], "a", encoding="utf-8") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
PY

cat >"${root}/src/DEPS" <<'EOF'
hooks = [
  {
    'name': 'lastchange',
    'pattern': '.',
    'action': ['python3', 'src/build/util/lastchange.py', 'main', '-o', 'src/build/util/LASTCHANGE'],
  },
  {
    'name': 'lastchange_skia',
    'pattern': '.',
    'action': ['python3', 'src/build/util/lastchange.py', 'skia', '-s', 'src/third_party/skia'],
  },
]
EOF

log="${tmp}/argv.log"
cd "${root}"
LASTCHANGE_LOG="${log}" python3 "${RESOLVER}" --root "${root}" --jobs 1 \
  >"${tmp}/resolver.log"

args="$(cat "${log}")"
main_line="$(grep '^main ' "${log}" || true)"
skia_line="$(grep '^skia ' "${log}" || true)"
[[ "${main_line}" == *"--filter=."* ]] ||
  fail "the main lastchange hook did not get --filter=. (${args})"
[[ "${skia_line}" != *"--filter"* ]] ||
  fail "the skia sub-checkout hook should keep the default filter (${args})"

echo "lastchange version test passed"
