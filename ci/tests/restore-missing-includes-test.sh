#!/usr/bin/env bash
# ci/restore-missing-includes.py: a header the tree still includes but no
# longer holds is restored from the chromium mirror at the pin -- the class
# connector.h failed in on mojo/public/cpp/system/handle_signal_tracker.h.
# A quoted include resolves beside the file that names it and then from the
# source root; a target under gen/ is generated, not pruned; one the mirror
# does not carry either is left to its build or platform; a restored header
# that includes another missing one has that one restored in the same run;
# report mode writes nothing and exits 1, apply mode writes the mirror's bytes
# and a second run changes nothing.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/restore-missing-includes.py"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

tree="${work}/tree"
mirror="${work}/mirror"
log="${work}/log"

fail() {
    echo "FAIL: $*" >&2
    if [[ -s ${log} ]]; then
        sed 's/^/    /' "${log}" >&2
    fi
    exit 1
}

write() {
    local path=$1
    shift
    mkdir -p "$(dirname "${path}")"
    printf '%s\n' "$@" >"${path}"
}

# --- the tree the import left: the include survived, the header did not ---
#
# The tree is a Lumen checkout, so its base is its git HEAD: the headers the
# import deleted are still tracked there, and the one the pin carries but
# Lumen's base dropped (handle_signal_tracker.h) is not. The tree is committed
# before the deletions, so both kinds of include are present at run time.

write "${tree}/BUILD.gn" 'group("root") {}'
write "${tree}/mojo/public/cpp/bindings/connector.h" \
    '#include "mojo/public/cpp/system/message_pipe.h"' \
    '#include "mojo/public/cpp/system/handle_signal_tracker.h"' \
    'namespace mojo { class Connector {}; }'
write "${tree}/mojo/public/cpp/system/message_pipe.h" '#pragma once'
write "${tree}/base/util/helper.h" 'int helper();'
write "${tree}/base/util/helper_impl.h" 'int helper_impl();'
write "${tree}/util/parent.h" 'int parent();'
write "${tree}/base/relative.cc" \
    '#include "util/helper.h"' \
    'int helper();'
write "${tree}/base/parent.cc" \
    '#include "../util/parent.h"' \
    'int parent();'
# Beside the file that names it: a relative include resolves there first.
# gen/ is written into the build directory, never checked in.
write "${tree}/base/generated.cc" '#include "gen/generated.h"'
# A dependency checkout the mirror does not carry: reported, not guessed at.
write "${tree}/base/dependency.cc" '#include "third_party/dep/include/dep.h"'
# Escapes the tree: not a path this tool may place.
write "${tree}/base/outside.cc" '#include "../../../../etc/passwd"'
# An angle include is resolved by the build's -I flags, not by this tool.
write "${tree}/base/system.cc" '#include <string>'

# --- the mirror at the pin: the content the include expects ---

write "${mirror}/mojo/public/cpp/system/handle_signal_tracker.h" \
    '// Copyright 2017 The Chromium Authors' \
    '#include "mojo/public/cpp/system/handle.h"' \
    'namespace mojo { class HandleSignalTracker {}; }'
write "${mirror}/base/util/helper.h" \
    '#include "base/util/helper_impl.h"' \
    'int helper() { return 1; }'
write "${mirror}/base/util/helper_impl.h" 'int helper_impl() { return 1; }'
write "${mirror}/util/parent.h" 'int parent() { return 1; }'
git -C "${mirror}" init -q
git -C "${mirror}" add -A
git -C "${mirror}" -c user.name=t -c user.email=t@example.invalid \
    commit -qm 'upstream'
ref="$(git -C "${mirror}" rev-parse HEAD)"

# Lumen's base: everything committed, then the headers the import deleted.
git -C "${tree}" init -q
git -C "${tree}" add -A
git -C "${tree}" -c user.name=t -c user.email=t@example.invalid \
    commit -qm 'lumen as imported'
rm "${tree}/base/util/helper.h" "${tree}/base/util/helper_impl.h" \
   "${tree}/util/parent.h"

echo "==> report mode names what the mirror can restore and writes nothing"
status=0
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" --ref "${ref}" \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "report mode exited ${status}, expected 1"
for want in base/util/helper.h base/util/helper_impl.h util/parent.h; do
    grep -qF "would restore ${want}" "${log}" ||
        fail "report mode did not name ${want}"
done
grep -qF '3 to restore' "${log}" || fail "report mode miscounted the targets"
grep -qF 'handle_signal_tracker.h is named by' "${log}" ||
    fail "report mode did not name the include Lumen's base dropped"
grep -qF "not in Lumen's base" "${log}" ||
    fail "report mode did not say the header is not in Lumen's base"
grep -qF 'third_party/dep/include/dep.h' "${log}" ||
    fail "report mode did not name the target the mirror lacks"
[[ ! -e ${tree}/mojo/public/cpp/system/handle_signal_tracker.h ]] ||
    fail "the pin's header was restored although Lumen's base lacks it"
[[ ! -e ${tree}/base/util/helper.h ]] ||
    fail "report mode wrote a header"
[[ ! -e ${tree}/base/util/helper.h ]] ||
    fail "report mode wrote a restored include"

echo "==> apply mode writes the mirror's bytes, transitively"
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" --ref "${ref}" \
    --apply >"${log}" 2>&1 || fail "apply mode failed"
cmp -s "${tree}/base/util/helper.h" "${mirror}/base/util/helper.h" ||
    fail "the include beside the file that names it was not restored"
cmp -s "${tree}/base/util/helper_impl.h" \
    "${mirror}/base/util/helper_impl.h" ||
    fail "the restored header's own missing include was not restored"
cmp -s "${tree}/util/parent.h" "${mirror}/util/parent.h" ||
    fail "the include that walks up out of its directory was not restored"
grep -qF '3 restored' "${log}" || fail "apply mode miscounted the restores"
[[ ! -e ${tree}/mojo/public/cpp/system/handle_signal_tracker.h ]] ||
    fail "apply mode restored a header Lumen's base does not have"
[[ ! -e ${tree}/gen/generated.h ]] ||
    fail "a generated include was restored as a source file"
[[ ! -e ${tree}/third_party/dep/include/dep.h ]] ||
    fail "a target the mirror lacks was invented"
[[ ! -e ${tree}/etc/passwd ]] ||
    fail "an include that escapes the tree was followed"

echo "==> a second run writes nothing"
sum_before="$(find "${tree}" -type f | sort | xargs sha256sum | sha256sum)"
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" --ref "${ref}" \
    --apply >"${log}" 2>&1 || fail "the second apply failed"
sum_after="$(find "${tree}" -type f | sort | xargs sha256sum | sha256sum)"
[[ ${sum_before} == "${sum_after}" ]] ||
    fail "the second apply changed the tree again"
grep -qF '0 restored' "${log}" || fail "the second apply restored something"

echo "==> a mirror without the ref is a setup error"
status=0
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" \
    --ref deadbeefdeadbeefdeadbeefdeadbeefdeadbeef \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "a missing ref exited ${status}, expected 2"

echo "==> all missing include cases passed"
