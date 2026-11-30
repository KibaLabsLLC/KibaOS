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

write "${tree}/BUILD.gn" 'group("root") {}'
write "${tree}/mojo/public/cpp/bindings/connector.h" \
    '#include "mojo/public/cpp/system/message_pipe.h"' \
    '#include "mojo/public/cpp/system/handle_signal_tracker.h"' \
    'namespace mojo { class Connector {}; }'
write "${tree}/mojo/public/cpp/system/message_pipe.h" '#pragma once'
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
write "${mirror}/mojo/public/cpp/system/handle.h" '#pragma once'
write "${mirror}/base/util/helper.h" 'int helper() { return 1; }'
write "${mirror}/util/parent.h" 'int parent() { return 1; }'
git -C "${mirror}" init -q
git -C "${mirror}" add -A
git -C "${mirror}" -c user.name=t -c user.email=t@example.invalid \
    commit -qm 'upstream'
ref="$(git -C "${mirror}" rev-parse HEAD)"

echo "==> report mode names what the mirror can restore and writes nothing"
status=0
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" --ref "${ref}" \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "report mode exited ${status}, expected 1"
for want in mojo/public/cpp/system/handle_signal_tracker.h \
    mojo/public/cpp/system/handle.h base/util/helper.h util/parent.h; do
    grep -qF "would restore ${want}" "${log}" ||
        fail "report mode did not name ${want}"
done
grep -qF '4 to restore' "${log}" || fail "report mode miscounted the targets"
grep -qF 'third_party/dep/include/dep.h' "${log}" ||
    fail "report mode did not name the target the mirror lacks"
[[ ! -e ${tree}/mojo/public/cpp/system/handle_signal_tracker.h ]] ||
    fail "report mode wrote a header"
[[ ! -e ${tree}/base/util/helper.h ]] ||
    fail "report mode wrote a restored include"

echo "==> apply mode writes the mirror's bytes, transitively"
python3 "${tool}" --tree "${tree}" --chromium "${mirror}" --ref "${ref}" \
    --apply >"${log}" 2>&1 || fail "apply mode failed"
cmp -s "${tree}/mojo/public/cpp/system/handle_signal_tracker.h" \
    "${mirror}/mojo/public/cpp/system/handle_signal_tracker.h" ||
    fail "the restored header is not the mirror's content"
cmp -s "${tree}/base/util/helper.h" "${mirror}/base/util/helper.h" ||
    fail "the include beside the file that names it was not restored"
cmp -s "${tree}/util/parent.h" "${mirror}/util/parent.h" ||
    fail "the include that walks up out of its directory was not restored"
cmp -s "${tree}/mojo/public/cpp/system/handle.h" \
    "${mirror}/mojo/public/cpp/system/handle.h" ||
    fail "the restored header's own missing include was not restored"
grep -qF '4 restored' "${log}" || fail "apply mode miscounted the restores"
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

echo "==> a pinned copy restores a header with no mirror at all"
pinned="${work}/pinned"
write "${pinned}/mojo/public/cpp/system/handle_signal_tracker.h" \
    '// pinned at the chromium pin' \
    'namespace mojo { class HandleSignalTracker {}; }'
pinned_tree="${work}/pinned-tree"
write "${pinned_tree}/BUILD.gn" 'group("root") {}'
write "${pinned_tree}/mojo/public/cpp/bindings/connector.h" \
    '#include "mojo/public/cpp/system/handle_signal_tracker.h"'
python3 "${tool}" --tree "${pinned_tree}" --pinned "${pinned}" --apply \
    >"${log}" 2>&1 || fail "the pinned restore without a mirror failed"
cmp -s "${pinned_tree}/mojo/public/cpp/system/handle_signal_tracker.h" \
    "${pinned}/mojo/public/cpp/system/handle_signal_tracker.h" ||
    fail "the restored header is not the pinned copy"
grep -qF '1 restored' "${log}" || fail "the pinned restore miscounted"

# The default is the directory beside the tool, so a caller that names no
# mirror and no --pinned still reads the copies the repository carries.
[[ -d "${repo_root}/ci/missing-includes" ]] ||
    fail "the pinned copies beside the tool are not there"
python3 "${tool}" --tree "${pinned_tree}" --apply >>"${log}" 2>&1 ||
    fail "the default pinned directory was not used"

echo "==> a pinned copy stands in for a file the mirror does not carry"
write "${pinned}/third_party/dep/include/dep.h" '#pragma once'
dep_tree="${work}/dep-tree"
write "${dep_tree}/BUILD.gn" 'group("root") {}'
write "${dep_tree}/base/dependency.cc" \
    '#include "third_party/dep/include/dep.h"'
python3 "${tool}" --tree "${dep_tree}" --chromium "${mirror}" \
    --ref "${ref}" --pinned "${pinned}" --apply >"${log}" 2>&1 ||
    fail "the pinned fallback beside a mirror failed"
cmp -s "${dep_tree}/third_party/dep/include/dep.h" \
    "${pinned}/third_party/dep/include/dep.h" ||
    fail "the target the mirror lacked was not taken from the pinned copy"
grep -qF '1 restored' "${log}" || fail "the fallback restore miscounted"

echo "==> --ref without --chromium is a setup error"
status=0
python3 "${tool}" --tree "${tree}" --ref "${ref}" --pinned "${pinned}" \
    --apply >"${log}" 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "--ref alone exited ${status}, expected 2"

echo "==> a blobless mirror is warmed in one fetch, and the record reused"
# The mirror the CI jobs cache is a blobless clone, so every header it has
# never fetched is a server round trip of its own. The stage asks for the
# pinned tree's source-sized blobs in one filtered fetch and records that it
# did beside the mirror, so the stages after it -- and the next run -- read
# them from disk.
blobless="${work}/blobless"
blobless_upstream="${blobless}/upstream"
blobless_mirror="${blobless}/mirror"
blobless_tree="${blobless}/tree"
write "${blobless_upstream}/BUILD.gn" 'group("root") {}'
write "${blobless_upstream}/mojo/public/cpp/system/handle.h" '#pragma once'
write "${blobless_upstream}/mojo/public/cpp/system/handle_signal_tracker.h" \
    '#include "mojo/public/cpp/system/handle.h"'
git -C "${blobless_upstream}" init -q
git -C "${blobless_upstream}" add -A
git -C "${blobless_upstream}" -c user.name=t -c user.email=t@example.invalid \
    commit -qm blobless
git -C "${blobless_upstream}" config uploadpack.allowFilter true
git clone -q --filter=blob:none --no-checkout --depth 1 \
    "file://${blobless_upstream}" "${blobless_mirror}"
cat >"${blobless}/upload-pack" <<EOF
#!/bin/sh
echo x >> "${blobless}/calls"
exec git-upload-pack "\$@"
EOF
chmod +x "${blobless}/upload-pack"
git -C "${blobless_mirror}" config remote.origin.uploadpack \
    "${blobless}/upload-pack"
write "${blobless_tree}/BUILD.gn" 'group("root") {}'
write "${blobless_tree}/mojo/public/cpp/bindings/connector.h" \
    '#include "mojo/public/cpp/system/handle_signal_tracker.h"'
: >"${blobless}/calls"
python3 "${tool}" --tree "${blobless_tree}" --chromium "${blobless_mirror}" \
    --ref HEAD --apply >"${log}" 2>&1 || fail "the blobless restore failed"
grep -q 'one pack' "${log}" ||
    fail "the restore did not warm the blobless mirror"
grep -qF '2 restored' "${log}" ||
    fail "the blobless restore did not restore the header and its own include"
[[ -f ${blobless_mirror}/.git/kibaos-sweep-warm ]] ||
    fail "the warm fetch was not recorded beside the mirror"
[[ $(wc -l <"${blobless}/calls") -eq 1 ]] ||
    fail "the restore made $(wc -l <"${blobless}/calls") fetches, not one"
rm -f "${blobless_tree}/mojo/public/cpp/system/handle_signal_tracker.h" \
    "${blobless_tree}/mojo/public/cpp/system/handle.h"
: >"${blobless}/calls"
python3 "${tool}" --tree "${blobless_tree}" --chromium "${blobless_mirror}" \
    --ref HEAD --apply >"${log}" 2>&1 ||
    fail "the second blobless restore failed"
grep -qF '2 restored' "${log}" ||
    fail "the second blobless restore restored nothing"
[[ ! -s ${blobless}/calls ]] ||
    fail "a recorded warm fetch was made again"
if grep -q 'one pack' "${log}"; then
    fail "a recorded warm fetch was announced again"
fi

echo "==> all missing include cases passed"
