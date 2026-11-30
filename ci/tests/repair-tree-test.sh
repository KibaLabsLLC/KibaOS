#!/usr/bin/env bash
# ci/repair-tree.sh: one pass over a synced, patched tree repairs every damage
# class the Lumen import left, in every directory and every nested checkout --
# the include lines it deleted, tracked files truncated after the sync, a
# vendored subtree it emptied, GN value lines it stripped, a rust crate list it
# left short, and an import() target it deleted. The repairs run in an order
# where no stage undoes another (the source check restores from HEAD, so it
# goes before the include repair), --report-only names the damage and writes
# nothing, a second pass changes nothing, a stage that cannot finish is a
# warning unless --strict, and a setup mistake stops before the tree is
# touched.
set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/repair-tree.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

tree="${work}/tree"
mirror="${work}/mirror"
patches="${work}/patches"
manifest="${work}/manifest.json"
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

commit() {
    local repo=$1 message=$2
    git -C "${repo}" add -A
    git -C "${repo}" -c user.name=t -c user.email=t@example.invalid \
        commit -qm "${message}"
}

snapshot() {
    ( cd "$1" && find . -name .git -prune -o -type f -print0 |
        sort -z | xargs -0 sha256sum )
}

vendor="//third_party/rust/chromium_crates_io/vendor"

# --- The damaged tree -------------------------------------------------------
#
# What the import left is in the tree's history, not a working tree change:
# Lumen committed the missing include, the stripped GN value, the short rust
# crate list and the missing import target. Only the truncation and the
# deleted header below are uncommitted, because that is what a bad sync does
# after checkout.

# A nested DEPS checkout of its own, so the tree-wide check has to walk into
# third-party dependencies and not only the tree root.
write "${tree}/third_party/dep/BUILD.gn" \
    'group("dep") {' \
    '}'
write "${tree}/third_party/dep/lib.h" '#define DEP_LIB 1'
write "${tree}/third_party/dep/truncated.h" '#define DEP_TRUNCATED 1'
git -C "${tree}/third_party/dep" init -q
commit "${tree}/third_party/dep" 'nested dependency'

write "${tree}/.gitignore" 'third_party/dep/'
write "${tree}/BUILD.gn" \
    'group("root") {' \
    '}'
# gn only discovers a deleted import() target when it evaluates the file.
write "${tree}/lumen/BUILD.gn" \
    'import("//build/edge.gni")' \
    '' \
    'group("chrome") {' \
    '  deps = [ "//third_party/dep:dep" ]' \
    '}'
# The import deleted the quoted include and left the rest of the file alone.
write "${tree}/base/logging.h" \
    '#ifndef BASE_LOGGING_H_' \
    '#define BASE_LOGGING_H_' \
    '' \
    'namespace base { void Log(); }' \
    '' \
    '#endif'
write "${tree}/base/strings.h" \
    '#ifndef BASE_STRINGS_H_' \
    '#define BASE_STRINGS_H_' \
    '#endif'
# The header the import deleted outright: the include is still there, the file
# is not in the tree and no mirror in this fixture carries it, so only the
# pinned copies beside the tool can put it back -- with a mirror or without.
write "${tree}/mojo/public/cpp/bindings/connector.cc" \
    '#include "mojo/public/cpp/system/handle_signal_tracker.h"'
# The pruner removed the value line of a GN assignment, so the file no longer
# parses and only the mirror knows what it held.
write "${tree}/build/config/foo.gni" \
    'declare_args() {' \
    '  some_value =' \
    '}'
# A subtree the build needs whole: a deleted header there is damage, not the
# pruner's decision, because every TU includes it.
write "${tree}/third_party/abseil-cpp/absl/base/config.h" '#define ABSL_CONFIG 1'
# A gnrt crate whose sources list is short of its vendored tree, the shape that
# fails in rustc_wrapper.py thousands of targets later.
write "${tree}/third_party/rust/demo/v1/BUILD.gn" \
    'cargo_crate("lib") {' \
    '  crate_name = "demo"' \
    '  epoch = "1"' \
    '  crate_root =' \
    "      \"${vendor}/demo-v1/src/lib.rs\"" \
    '  sources = [' \
    "    \"${vendor}/demo-v1/src/lib.rs\"," \
    '  ]' \
    '  inputs = []' \
    '' \
    '  cargo_pkg_name = "demo"' \
    '}'
write "${tree}/third_party/rust/chromium_crates_io/vendor/demo-v1/src/lib.rs" \
    'pub mod inner;'
write "${tree}/third_party/rust/chromium_crates_io/vendor/demo-v1/src/inner.rs" \
    'pub fn inner() {}'

git -C "${tree}" init -q
commit "${tree}" 'lumen as imported'

# The two uncommitted failures a bad sync leaves behind.
: >"${tree}/third_party/dep/truncated.h"
rm "${tree}/third_party/abseil-cpp/absl/base/config.h"

# Kept as imported and synced, for the pass that has no mirror to repair from.
damaged="${work}/damaged"
cp -a "${tree}" "${damaged}"

# --- The upstream mirror, at the revision the tree came from ----------------

write "${mirror}/base/logging.h" \
    '#ifndef BASE_LOGGING_H_' \
    '#define BASE_LOGGING_H_' \
    '' \
    '#include "base/strings.h"' \
    '' \
    'namespace base { void Log(); }' \
    '' \
    '#endif'
write "${mirror}/base/strings.h" \
    '#ifndef BASE_STRINGS_H_' \
    '#define BASE_STRINGS_H_' \
    '#endif'
write "${mirror}/build/config/foo.gni" \
    'declare_args() {' \
    '  some_value =' \
    '      "//third_party/dep/lib.h"' \
    '}'
write "${mirror}/build/edge.gni" 'edge_enabled = true'
git -C "${mirror}" init -q
commit "${mirror}" 'upstream'

# --- The patch series, which is what tells the source check that a
# modification is expected rather than damage --------------------------------

write "${patches}/SERIES" '0001-lumen.patch'
write "${patches}/0001-lumen.patch" \
    '--- a/lumen/BUILD.gn' \
    '+++ b/lumen/BUILD.gn' \
    '@@ -1,5 +1,5 @@' \
    ' import("//build/edge.gni")' \
    ' ' \
    ' group("chrome") {' \
    '   deps = [ "//third_party/dep:dep" ]' \
    ' }'

# The fixture passes its own include manifest instead of the ones beside the
# tool: those name real Chromium files and real surrounding lines, and this
# tree is not Chromium. The sweep below is what restores this fixture's
# include, from the mirror, in a directory no manifest names here.
cat >"${manifest}" <<'EOF'
{
  "baseline": "fixture",
  "directory": "base",
  "include": "^\\s*#\\s*include\\s+\"",
  "files": {}
}
EOF

run_repair() {
    bash "${tool}" --tree "$1" --patches "${patches}" --manifest "${manifest}" \
        "${@:2}"
}

# --- --report-only ----------------------------------------------------------

echo "==> --report-only names the damage and writes nothing"
before="$(snapshot "${tree}")"
status=0
run_repair "${tree}" --chromium "${mirror}" --ref HEAD --report-only \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "--report-only exited ${status}, expected 1"
grep -q 'repair-tree: the tree needs repair' "${log}" ||
    fail "--report-only did not say the tree needs repair"
grep -q 'needs repair' "${log}" || fail "--report-only named no stage"
[[ ! -e ${tree}/third_party/abseil-cpp/absl/base/config.h ]] ||
    fail "--report-only restored the deleted abseil header"
[[ ! -s ${tree}/third_party/dep/truncated.h ]] ||
    fail "--report-only restored the truncated header"
[[ ! -e ${tree}/build/edge.gni ]] ||
    fail "--report-only restored the deleted import target"
after="$(snapshot "${tree}")"
[[ ${before} == "${after}" ]] || fail "--report-only changed the tree"

# --- The one pass -----------------------------------------------------------

echo "==> one pass repairs every class, in every directory"
run_repair "${tree}" --chromium "${mirror}" --ref HEAD >"${log}" 2>&1 ||
    fail "the repair failed"
grep -q 'repair-tree: tree repaired' "${log}" ||
    fail "the repair did not report the tree repaired"
grep -qx '#define DEP_TRUNCATED 1' "${tree}/third_party/dep/truncated.h" ||
    fail "the truncated file in the nested checkout was not restored"
[[ -f ${tree}/third_party/abseil-cpp/absl/base/config.h ]] ||
    fail "the deleted abseil header was not restored"
grep -q '#include "base/strings.h"' "${tree}/base/logging.h" ||
    fail "the include the import deleted was not restored"
grep -qx 'edge_enabled = true' "${tree}/build/edge.gni" ||
    fail "the deleted import target was not restored"
grep -q 'third_party/dep/lib.h' "${tree}/build/config/foo.gni" ||
    fail "the GN value line the pruner stripped was not restored"
grep -q 'demo-v1/src/inner.rs' "${tree}/third_party/rust/demo/v1/BUILD.gn" ||
    fail "the short rust crate sources list was not completed"
grep -q 'includes-sweep' "${log}" || fail "the sweep stage did not run"
grep -q 'missing-includes' "${log}" ||
    fail "the missing include stage did not run"
[[ -s ${tree}/mojo/public/cpp/system/handle_signal_tracker.h ]] ||
    fail "the header the mirror lacks was not restored from the pinned copy"
grep -q 'gn-imports' "${log}" || fail "the imports stage did not run"

echo "==> a second pass changes nothing"
before="$(snapshot "${tree}")"
run_repair "${tree}" --chromium "${mirror}" --ref HEAD >"${log}" 2>&1 ||
    fail "the second repair failed"
after="$(snapshot "${tree}")"
[[ ${before} == "${after}" ]] || fail "the second pass changed the tree"

# --- Empty files that are their own checkout's content ----------------------

echo "==> an empty file the checkout holds at HEAD is content, not damage"
empties="${work}/empties"
cp -a "${tree}" "${empties}"
mkdir -p "${empties}/components/feed"
: >"${empties}/components/feed/empty.cc"
commit "${empties}" 'an empty source the upstream tree carries'
status=0
run_repair "${empties}" --chromium "${mirror}" --ref HEAD --strict \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 0 ]] ||
    fail "an empty file HEAD holds failed the pass (exit ${status})"
if grep -q 'hollow' "${log}"; then
    fail "an empty file HEAD holds was reported as damage"
fi
: >"${empties}/base/unexplained.h"
status=0
run_repair "${empties}" --chromium "${mirror}" --ref HEAD --strict \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] ||
    fail "an empty file no checkout tracks exited ${status}, expected 1"
grep -q 'hollow (empty, defines nothing): base/unexplained.h' "${log}" ||
    fail "the empty file git does not track was not named"

echo "==> without a mirror it repairs what needs no upstream, and says what it cannot"
nomirror="${work}/nomirror"
cp -a "${damaged}" "${nomirror}"
# The default mirror is fetched when none is given, so this run has to name a
# default that cannot be fetched rather than depend on the machine not having
# one beside the repository.
KIBAOS_CHROMIUM_MIRROR_DIR="${work}/no-mirror" \
KIBAOS_CHROMIUM_REMOTE="file://${work}/no-such-upstream.git" \
    run_repair "${nomirror}" >"${log}" 2>&1 ||
    fail "the repair without a mirror failed"
grep -q 'WARNING: no chromium mirror' "${log}" ||
    fail "the missing default mirror was not reported"
grep -q 'skipped (no chromium mirror)' "${log}" ||
    fail "the mirror-only stages were not reported as skipped"
grep -qx '#define DEP_TRUNCATED 1' "${nomirror}/third_party/dep/truncated.h" ||
    fail "a truncated file was not restored without a mirror"
[[ -f ${nomirror}/third_party/abseil-cpp/absl/base/config.h ]] ||
    fail "the whole-subtree restore did not run without a mirror"
grep -q 'demo-v1/src/inner.rs' "${nomirror}/third_party/rust/demo/v1/BUILD.gn" ||
    fail "the vendored rust list was not completed without a mirror"
grep -q 'SKIPPED build/config/foo.gni' "${log}" ||
    fail "the GN file only a mirror can repair was not reported"
# The header is the one class a build with no network can still repair.
[[ -s ${nomirror}/mojo/public/cpp/system/handle_signal_tracker.h ]] ||
    fail "the pinned header was not restored without a mirror"
if grep -q 'missing-includes: skipped' "${log}"; then
    fail "the missing include stage was skipped without a mirror"
fi
if grep -q '#include "base/strings.h"' "${nomirror}/base/logging.h"; then
    fail "an include came back without the mirror it was deleted from"
fi

echo "==> with no --chromium it fetches the chromium mirror itself"
# The mirror the pass takes by default is Chromium's tree, fetched the way the
# CI jobs fetch it: blobless and checkout-less into chromium-mirror/ and the
# revision fetched into that. The fixture names its own remote and revision,
# because the real pins/chromium.sha names one this fixture never held.
defaults="${work}/defaults"
cp -a "${damaged}" "${defaults}"
upstream="${work}/upstream.git"
git clone --bare --quiet "${mirror}" "${upstream}"
git -C "${upstream}" config uploadpack.allowFilter true
upstream_ref="$(git -C "${upstream}" rev-parse HEAD)"
status=0
KIBAOS_CHROMIUM_MIRROR_DIR="${work}/default-mirror" \
KIBAOS_CHROMIUM_REMOTE="file://${upstream}" \
KIBAOS_CHROMIUM_REF="${upstream_ref}" \
    run_repair "${defaults}" >"${log}" 2>&1 || status=$?
[[ ${status} -eq 0 ]] ||
    fail "the repair with the default mirror failed (exit ${status})"
grep -q "chromium mirror ${work}/default-mirror at ${upstream_ref}" "${log}" ||
    fail "the default mirror was not named"
[[ -d ${work}/default-mirror/.git ]] ||
    fail "the default mirror was not fetched"
# A repair needs file contents read by path and nothing else, so the mirror must
# stay a clone of entries: no checkout, and a promisor remote so a file's
# content arrives when it is read rather than the whole tree at once.
[[ $(ls -A "${work}/default-mirror" | wc -l) -eq 1 ]] ||
    fail "the default mirror was checked out"
[[ $(git -C "${work}/default-mirror" config --bool remote.origin.promisor) == true ]] ||
    fail "the default mirror would have to fetch every file up front"
grep -q '#include "base/strings.h"' "${defaults}/base/logging.h" ||
    fail "the sweep did not read the default mirror"
grep -qx 'edge_enabled = true' "${defaults}/build/edge.gni" ||
    fail "the imports stage did not read the default mirror"
if grep -q 'skipped (no chromium mirror)' "${log}"; then
    fail "the mirror-only stages were skipped with a default mirror"
fi

# --- Severity ---------------------------------------------------------------

echo "==> a stage that cannot finish is a warning, and --strict makes it fatal"
hollow="${work}/hollow"
cp -a "${tree}" "${hollow}"
: >"${hollow}/base/hollow.h"
status=0
run_repair "${hollow}" --chromium "${mirror}" --ref HEAD >"${log}" 2>&1 ||
    status=$?
[[ ${status} -eq 0 ]] ||
    fail "an advisory stage that could not finish failed the run (exit ${status})"
grep -q 'WARNING: source-check' "${log}" ||
    fail "the empty header was not reported as a warning"
grep -q 'hollow' "${log}" || fail "the warning does not name the empty file"
status=0
run_repair "${hollow}" --chromium "${mirror}" --ref HEAD --strict \
    >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "--strict exited ${status}, expected 1"

# --- Setup mistakes ---------------------------------------------------------

echo "==> a setup mistake stops before the tree is touched"
status=0
bash "${tool}" >"${log}" 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "no arguments exited ${status}, expected 2"
grep -q -- '--tree is required' "${log}" ||
    fail "no arguments did not say what is missing"
status=0
bash "${tool}" --tree "${tree}" --chromium "${mirror}" >"${log}" 2>&1 ||
    status=$?
[[ ${status} -eq 2 ]] ||
    fail "--chromium without --ref exited ${status}, expected 2"
grep -q -- '--chromium needs --ref' "${log}" ||
    fail "--chromium without --ref did not say so"
status=0
bash "${tool}" --tree "${work}/missing" >"${log}" 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "a missing tree exited ${status}, expected 2"

echo "==> all tree-wide repair cases passed"
