#!/usr/bin/env bash
# ci/repair-pruned-gn.py: a dependency can ship the generator's own BUILD.gn
# template. SwiftShader's llvm-16.0 checkout carries
# scripts/template_BUILD.gn, with %$% substitutions where its generator splices
# in sources and deps; gn never loads it, so it is not damage. It can never
# parse either, and counting it as broken made every run report one more
# skipped file than the tree has real breakage (the build that failed on
# ui/ozone said "10 skipped" beside the nine files the series broke). The scan
# ignores templates by name; a real broken GN file beside one is still
# reported and skipped; and --apply leaves the template byte-for-byte alone.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/repair-pruned-gn.py"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

tree="${work}/tree"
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

# The generator's template, in the shape SwiftShader ships it: complete GN
# around %$% placeholders that are not GN at all.
template="${tree}/third_party/swiftshader/third_party/llvm-16.0/scripts/template_BUILD.gn"
write "${template}" \
    '# Copyright 2020 The SwiftShader Authors. All Rights Reserved.' \
    '' \
    '%$%generated_file_comment' \
    'import("../../src/swiftshader.gni")' \
    '' \
    'config("swiftshader_llvm_private_config") {' \
    '  defines = [' \
    '    "__STDC_CONSTANT_MACROS",' \
    '  ]' \
    '}' \
    '' \
    'swiftshader_llvm_source_set("swiftshader_llvm") {' \
    '  deps = [' \
    '%$%llvm_deps' \
    '  ]' \
    '}' \
    '' \
    'swiftshader_llvm_source_set("swiftshader_llvm_arm") {' \
    '  sources = [' \
    '%$%files_ARM' \
    '  ]' \
    '}'

# A real pruner break beside it: the value line of an assignment is gone.
write "${tree}/build/broken.gni" \
    'group("broken") {' \
    '  sources =' \
    '}'

template_sum="$(sha256sum "${template}")"

# --- the scan does not count the template ----------------------------------
status=0
python3 "${tool}" --lumen "${tree}" --check >"${log}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] ||
    fail "--check exited ${status}, expected 1 for the one real broken file"
grep -qF 'BROKEN build/broken.gni' "${log}" ||
    fail "--check did not report the real broken file"
grep -q '^1 broken, 0 with incomplete rust lists$' "${log}" ||
    fail "--check counted more than the one real broken file"
grep -qF 'template_BUILD.gn' "${log}" &&
    fail "--check reported the generator's template as a broken GN file"

# --- a repair leaves the template alone ------------------------------------
status=0
python3 "${tool}" --lumen "${tree}" --apply >"${log}" 2>&1 || status=$?
[[ ${status} -eq 0 ]] ||
    fail "--apply exited ${status} on a tree whose only break needs a mirror"
grep -qF 'summary: 0 repaired, 0 unrepaired, 1 skipped, 0 files still broken' \
    "${log}" ||
    fail "--apply did not leave the one real break to a mirror"
grep -qF 'SKIPPED build/broken.gni' "${log}" ||
    fail "--apply did not report the file only a mirror could repair"
[[ "$(sha256sum "${template}")" == "${template_sum}" ]] ||
    fail "--apply rewrote the generator's template"

echo "==> the GN generator template is not a GN file"
