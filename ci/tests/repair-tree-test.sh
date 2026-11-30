#!/usr/bin/env bash
# ci/repair-tree.sh: one pass over a synced, patched tree repairs the GN damage
# the Lumen pruner left in every directory -- the value lines it stripped, the
# rust crate lists it emptied or left short of the vendored crate, and the
# import() targets it deleted. --report-only names the damage and writes
# nothing, a second pass changes nothing, and a setup mistake stops before the
# tree is touched.
set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/repair-tree.sh"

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

# --- The pruned tree --------------------------------------------------------

write "${tree}/BUILD.gn" \
    'group("root") {' \
    '}'
# gn only discovers a deleted import() target when it evaluates the file.
write "${tree}/lumen/BUILD.gn" \
    'import("//build/edge.gni")' \
    '' \
    'group("chrome") {' \
    '}'
# The pruner removed the value line of a GN assignment, so the file no longer
# parses and only the mirror knows what it held.
write "${tree}/build/config/foo.gni" \
    'declare_args() {' \
    '  some_value =' \
    '}'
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

# --- The upstream mirror, at the revision the tree came from ----------------

write "${mirror}/build/config/foo.gni" \
    'declare_args() {' \
    '  some_value =' \
    '      "//third_party/demo"' \
    '}'
write "${mirror}/build/edge.gni" 'edge_enabled = true'
git -C "${mirror}" init -q
commit "${mirror}" 'upstream'

run_repair() {
    bash "${tool}" --tree "$1" "${@:2}"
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
grep -qx 'edge_enabled = true' "${tree}/build/edge.gni" ||
    fail "the deleted import target was not restored"
grep -q 'third_party/demo' "${tree}/build/config/foo.gni" ||
    fail "the GN value line the pruner stripped was not restored"
grep -q 'demo-v1/src/inner.rs' "${tree}/third_party/rust/demo/v1/BUILD.gn" ||
    fail "the short rust crate sources list was not completed"
grep -q 'gn-imports' "${log}" || fail "the imports stage did not run"

echo "==> a second pass changes nothing"
before="$(snapshot "${tree}")"
run_repair "${tree}" --chromium "${mirror}" --ref HEAD >"${log}" 2>&1 ||
    fail "the second repair failed"
after="$(snapshot "${tree}")"
[[ ${before} == "${after}" ]] || fail "the second pass changed the tree"

# --- No mirror --------------------------------------------------------------

echo "==> without a mirror it refills the crate lists and names what it cannot"
# The default mirror is fetched when none is given, so this run has to name a
# default that cannot be fetched rather than depend on the machine not having
# one beside the repository.
nomirror="${work}/nomirror"
cp -a "${tree}" "${nomirror}"
# Put the pruner's damage back, so the run has something to report.
write "${nomirror}/build/config/foo.gni" \
    'declare_args() {' \
    '  some_value =' \
    '}'
rm "${nomirror}/build/edge.gni"
write "${nomirror}/third_party/rust/demo/v1/BUILD.gn" \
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
KIBAOS_CHROMIUM_MIRROR_DIR="${work}/no-mirror" \
KIBAOS_CHROMIUM_REMOTE="file://${work}/no-such-upstream.git" \
    run_repair "${nomirror}" >"${log}" 2>&1 ||
    fail "the repair without a mirror failed"
grep -q 'WARNING: no chromium mirror' "${log}" ||
    fail "the missing default mirror was not reported"
grep -q 'skipped (no chromium mirror)' "${log}" ||
    fail "the imports stage was not reported as skipped"
grep -q 'demo-v1/src/inner.rs' "${nomirror}/third_party/rust/demo/v1/BUILD.gn" ||
    fail "the vendored rust list was not completed without a mirror"
grep -q 'SKIPPED build/config/foo.gni' "${log}" ||
    fail "the GN file only a mirror can repair was not reported"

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
