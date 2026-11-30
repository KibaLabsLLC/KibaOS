#!/usr/bin/env bash
# ci/restore-imported-includes.py: the include blocks Lumen's source import
# dropped go back exactly where Chromium has them -- same lines, same blank
# lines, inside the branch that needed them -- for every tree a manifest
# names, the manifests are generated from two trees rather than edited by
# hand, a block between two blank lines goes to the occurrence the repair
# finds rather than the one the baseline had, a file already restored is left
# alone, a second run writes nothing, and a block with nowhere to go stops the
# run instead of being guessed at.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/restore-imported-includes.py"
abseil_include='^\s*#\s*include\s+"absl/'
quoted_include='^\s*#\s*include\s+"'

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

baseline="${work}/baseline"
tree="${work}/tree"
abseil="third_party/abseil-cpp"
protobuf="third_party/protobuf/src"
manifest="${work}/manifest.json"
out="${work}/out"

fail() {
    echo "FAIL: $*" >&2
    if [[ -f "${out}" ]]; then
        sed 's/^/    /' "${out}" >&2
    fi
    exit 1
}

# Write a file with its blank lines exactly as given.
write() {
    local path=$1
    shift
    mkdir -p "$(dirname "${path}")"
    printf '%s\n' "$@" >"${path}"
}

# Every file the build compiles needs, in Chromium's copy and, after the
# import's strip, in Lumen's -- the same lines minus the quoted abseil ones.
setup_pair() {
    local root=$1
    write "${root}/${abseil}/absl/base/internal/thread_identity.cc" \
        '// Licensed under the Apache License, Version 2.0.' \
        '' \
        '#include <atomic>' \
        '#include <memory>' \
        '' \
        '#include "absl/base/attributes.h"' \
        '#include "absl/base/config.h"' \
        '#include "absl/base/internal/thread_identity.h"' \
        '' \
        '#if ABSL_THREAD_IDENTITY_MODE != 1' \
        '#include <pthread.h>' \
        '#endif' \
        '' \
        'namespace absl {'
    write "${root}/${abseil}/absl/types/compare.h" \
        '#ifndef ABSL_TYPES_COMPARE_H_' \
        '#define ABSL_TYPES_COMPARE_H_' \
        '' \
        '#ifdef ABSL_USES_STD_ORDERING' \
        '' \
        '#include <type_traits>' \
        '' \
        '#include "absl/base/config.h"' \
        '' \
        '#else' \
        '' \
        '#include <type_traits>' \
        '' \
        '#include "absl/base/attributes.h"' \
        '#include "absl/meta/type_traits.h"' \
        '' \
        '#endif' \
        '' \
        'namespace absl {'
    write "${root}/${abseil}/absl/types/span.h" \
        '#ifndef ABSL_TYPES_SPAN_H_' \
        '#define ABSL_TYPES_SPAN_H_' \
        '' \
        '#include "absl/base/config.h"' \
        '' \
        'namespace absl {'
}

mkdir -p "${baseline}" "${tree}"
setup_pair "${baseline}"
setup_pair "${tree}"
# What the import did: drop every quoted abseil include, keep everything else
# where it was, blank lines included.
while IFS= read -r -d '' file; do
    rel="${file#"${tree}/"}"
    grep -v '^#include "absl/' "${baseline}/${rel}" >"${tree}/${rel}" || true
done < <(find "${tree}/${abseil}" -type f \( -name '*.h' -o -name '*.cc' \) \
    -print0)
# Lumen has restored this one itself, which is what the import's own fixes
# look like and what the repair must leave alone.
cp "${baseline}/${abseil}/absl/types/span.h" \
    "${tree}/${abseil}/absl/types/span.h"

echo "==> --generate records the dropped blocks, deterministically"
python3 "${tool}" --generate --baseline "${baseline}" --tree "${tree}" \
    --dir "${abseil}" --include-pattern "${abseil_include}" \
    --manifest "${manifest}" >"${out}" 2>&1 ||
    fail "--generate failed"
grep -q 'wrote 3 block(s) in 2 file(s)' "${out}" ||
    fail "the two stripped files did not produce three blocks"
python3 "${tool}" --generate --baseline "${baseline}" --tree "${tree}" \
    --dir "${abseil}" --include-pattern "${abseil_include}" \
    --manifest "${work}/again.json" >"${out}" 2>&1 ||
    fail "the second --generate failed"
cmp -s "${manifest}" "${work}/again.json" ||
    fail "the generated manifest is not deterministic"
# parse: only the two stripped files, and span.h (restored by Lumen already)
# is not in it.
if ! python3 - "${manifest}" "${abseil}" "${abseil_include}" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["directory"] == sys.argv[2], data["directory"]
assert data["include"] == sys.argv[3], data["include"]
assert set(data["files"]) == {"absl/base/internal/thread_identity.cc",
                              "absl/types/compare.h"}, sorted(data["files"])
EOF
then
    fail "the manifest does not describe its own repair"
fi

echo "==> report mode names what is missing and writes nothing"
cp "${tree}/${abseil}/absl/types/compare.h" "${work}/before.h"
status=0
python3 "${tool}" --tree "${tree}" --manifest "${manifest}" >"${out}" 2>&1 ||
    status=$?
[[ ${status} -eq 1 ]] || fail "report mode exited ${status}, expected 1"
grep -q "${abseil}: missing 3: absl/base/internal/thread_identity.cc" "${out}" ||
    fail "report does not name the tree and count the source's three includes"
grep -q "${abseil}: missing 3: absl/types/compare.h" "${out}" ||
    fail "report does not count the header's three includes"
if grep -q 'absl/types/span.h' "${out}"; then
    fail "a file that already has its includes was reported"
fi
cmp -s "${work}/before.h" "${tree}/${abseil}/absl/types/compare.h" ||
    fail "report mode changed the header"

echo "==> --apply reproduces Chromium's copy exactly, blank lines included"
python3 "${tool}" --tree "${tree}" --manifest "${manifest}" --apply \
    >"${out}" 2>&1 || fail "--apply failed"
grep -q 'restored 6 include line(s) in 2 file(s)' "${out}" ||
    fail "the repair does not report six lines in two files"
diff -r "${baseline}/${abseil}" "${tree}/${abseil}" ||
    fail "the repaired tree is not Chromium's copy"

echo "==> both sides of an #else get the include they need"
sed -n '/#ifdef ABSL_USES_STD_ORDERING/,/#else/p' \
    "${tree}/${abseil}/absl/types/compare.h" |
    grep -q 'absl/base/config.h' ||
    fail "the include before #else was not restored"
sed -n '/#else/,/#endif/p' "${tree}/${abseil}/absl/types/compare.h" |
    grep -q 'absl/meta/type_traits.h' ||
    fail "the include after #else was not restored"

echo "==> a second --apply changes nothing"
cp "${tree}/${abseil}/absl/types/compare.h" "${work}/first.h"
python3 "${tool}" --tree "${tree}" --manifest "${manifest}" --apply \
    >"${out}" 2>&1 || fail "the second --apply failed"
grep -q 'already there' "${out}" ||
    fail "the second --apply did not report a whole tree"
cmp -s "${work}/first.h" "${tree}/${abseil}/absl/types/compare.h" ||
    fail "the second --apply changed the header"

echo "==> every manifest's tree is repaired in the same run"
write "${baseline}/${protobuf}/google/protobuf/any_lite.cc" \
    '// Protocol Buffers' \
    '' \
    '#include <string>' \
    '' \
    '#include "absl/strings/string_view.h"' \
    '#include "google/protobuf/any.h"' \
    '#include "google/protobuf/message_lite.h"' \
    '' \
    'namespace google {'
write "${tree}/${protobuf}/google/protobuf/any_lite.cc" \
    '// Protocol Buffers' \
    '' \
    '#include <string>' \
    '' \
    '' \
    'namespace google {'
python3 "${tool}" --generate --baseline "${baseline}" --tree "${tree}" \
    --dir "${protobuf}" --include-pattern "${quoted_include}" \
    --manifest "${work}/protobuf.json" >"${out}" 2>&1 ||
    fail "--generate failed for the second tree"
python3 "${tool}" --tree "${tree}" --manifest "${manifest}" \
    --manifest "${work}/protobuf.json" --apply >"${out}" 2>&1 ||
    fail "the two-manifest --apply failed"
grep -q "${protobuf}: missing 3: google/protobuf/any_lite.cc" "${out}" ||
    fail "the second tree's includes were not reported"
diff -r "${baseline}/${protobuf}" "${tree}/${protobuf}" ||
    fail "the second tree was not put back"

echo "==> a block between two blank lines goes to the occurrence the repair sees"
write "${baseline}/${abseil}/absl/base/blank_anchor.h" \
    '#include "absl/one.h"' \
    '' \
    '#include "absl/two.h"' \
    '' \
    '#include "absl/three.h"' \
    '' \
    '' \
    '' \
    '// Must be included last.' \
    '#include "absl/port.h"' \
    '' \
    'namespace absl {'
write "${tree}/${abseil}/absl/base/blank_anchor.h" \
    '' \
    '' \
    '' \
    '' \
    '' \
    '// Must be included last.' \
    '' \
    'namespace absl {'
python3 "${tool}" --generate --baseline "${baseline}" --tree "${tree}" \
    --dir "${abseil}" --include-pattern "${abseil_include}" \
    --manifest "${work}/blank.json" >"${out}" 2>&1 ||
    fail "--generate failed on the blank anchor"
python3 "${tool}" --tree "${tree}" --manifest "${work}/blank.json" --apply \
    >"${out}" 2>&1 || fail "the blank anchor repair failed"
diff "${baseline}/${abseil}/absl/base/blank_anchor.h" \
    "${tree}/${abseil}/absl/base/blank_anchor.h" ||
    fail "the block landed at the wrong blank line pair"

echo "==> the line above still places a block whose pair is gone"
write "${tree}/${abseil}/absl/base/fallback.h" \
    '#ifndef ABSL_BASE_FALLBACK_H_' \
    '#define ABSL_BASE_FALLBACK_H_' \
    '' \
    '#include <stddef.h>' \
    '' \
    '#endif'
cat >"${work}/fallback.json" <<EOF
{
  "directory": "${abseil}",
  "include": "^\\\\s*#\\\\s*include\\\\s+\"absl/",
  "files": {
    "absl/base/fallback.h": [
      {"after": "#include <stddef.h>\\n", "before": "#include <vector>\\n", "n": 1,
       "add": ["#include \"absl/base/config.h\"\\n"]}
    ]
  }
}
EOF
python3 "${tool}" --tree "${tree}" --manifest "${work}/fallback.json" \
    --apply >"${out}" 2>&1 || fail "the fallback placement failed"
sed -n '4,6p' "${tree}/${abseil}/absl/base/fallback.h" |
    grep -qx '#include "absl/base/config.h"' ||
    fail "the block was not placed after the line above it"

echo "==> a block with nowhere to go fails instead of being guessed at"
write "${tree}/${abseil}/absl/base/lost.h" \
    '#ifndef ABSL_BASE_LOST_H_' \
    '#define ABSL_BASE_LOST_H_' \
    '' \
    '#endif'
cp "${tree}/${abseil}/absl/base/lost.h" "${work}/lost.h"
cat >"${work}/lost.json" <<EOF
{
  "directory": "${abseil}",
  "include": "^\\\\s*#\\\\s*include\\\\s+\"absl/",
  "files": {
    "absl/base/lost.h": [
      {"after": "#include <stddef.h>\\n", "before": "#endif\\n", "n": 1,
       "add": ["#include \"absl/base/config.h\"\\n"]}
    ]
  }
}
EOF
status=0
python3 "${tool}" --tree "${tree}" --manifest "${work}/lost.json" --apply \
    >"${out}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "an unplaceable block exited ${status}, expected 1"
grep -q 'cannot place' "${out}" || fail "an unplaceable block was not named"
cmp -s "${work}/lost.h" "${tree}/${abseil}/absl/base/lost.h" ||
    fail "an unplaceable block still changed the header"

echo "==> a file the import also took other lines from keeps only its includes"
mkdir -p "${work}/mixed/base/${abseil}/absl/base/internal" \
    "${work}/mixed/tree/${abseil}/absl/base/internal"
write "${work}/mixed/base/${abseil}/absl/base/internal/cycleclock.cc" \
    '// Licensed under the Apache License, Version 2.0.' \
    '' \
    '#include <sys/types.h>' \
    '#include "absl/base/config.h"' \
    '#include "absl/base/internal/cycleclock.h"' \
    '' \
    'namespace absl {'
write "${work}/mixed/tree/${abseil}/absl/base/internal/cycleclock.cc" \
    '// Licensed under the Apache License, Version 2.0.' \
    '' \
    '#include "absl/base/internal/cycleclock.h"' \
    '' \
    'namespace absl {'
python3 "${tool}" --generate --baseline "${work}/mixed/base" \
    --tree "${work}/mixed/tree" --dir "${abseil}" \
    --include-pattern "${abseil_include}" \
    --manifest "${work}/mixed.json" >"${out}" 2>&1 ||
    fail "--generate failed on the mixed file"
python3 "${tool}" --tree "${work}/mixed/tree" --manifest "${work}/mixed.json" \
    --apply >"${out}" 2>&1 || fail "the mixed file was not repaired"
grep -qx '#include "absl/base/config.h"' \
    "${work}/mixed/tree/${abseil}/absl/base/internal/cycleclock.cc" ||
    fail "the include the import dropped was not restored"
if grep -q 'sys/types.h' \
    "${work}/mixed/tree/${abseil}/absl/base/internal/cycleclock.cc"; then
    fail "a line the import took that is not an abseil include was added"
fi

echo "==> a manifest entry whose file is gone is skipped, not fatal"
python3 - "${manifest}" "${work}/gone.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
data["files"] = {"absl/base/pruned.h": data["files"].popitem()[1]}
json.dump(data, open(sys.argv[2], "w"))
EOF
python3 "${tool}" --tree "${tree}" --manifest "${work}/gone.json" --apply \
    >"${out}" 2>&1 || fail "an absent file made the restore fail"
grep -q '1 not in this tree' "${out}" ||
    fail "an absent file was not reported as skipped"

echo "==> a malformed manifest is refused"
printf '{"files": {"absl/types/span.h": [{"after": 1}]}}\n' >"${work}/bad.json"
status=0
python3 "${tool}" --tree "${tree}" --manifest "${work}/bad.json" \
    >"${out}" 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "a malformed manifest exited ${status}, expected 2"

echo "==> a directory or path outside the tree is refused"
for bad in /absolute/path ../escape; do
    printf '{"directory": "%s", "include": "x", "files": {}}\n' "${bad}" \
        >"${work}/escape.json"
    status=0
    python3 "${tool}" --tree "${tree}" --manifest "${work}/escape.json" \
        >"${out}" 2>&1 || status=$?
    [[ ${status} -eq 2 ]] || fail "directory '${bad}' exited ${status}, expected 2"
    printf '{"directory": "%s", "include": "x", "files": {"%s": []}}\n' \
        "${abseil}" "${bad}" >"${work}/escape.json"
    status=0
    python3 "${tool}" --tree "${tree}" --manifest "${work}/escape.json" \
        >"${out}" 2>&1 || status=$?
    [[ ${status} -eq 2 ]] || fail "file '${bad}' exited ${status}, expected 2"
done

echo "==> a subtree another manifest owns is recorded, not repaired"
python3 "${tool}" --generate --baseline "${work}/mixed/base" \
    --tree "${work}/mixed/tree" --dir "${abseil}" \
    --include-pattern "${abseil_include}" \
    --exclude-dir "${abseil}/absl/base" \
    --manifest "${work}/exclude.json" >"${out}" 2>&1 ||
    fail "--generate with --exclude-dir failed"
grep -q 'leaving absl/base to another manifest' "${out}" ||
    fail "the exclusion was not reported"
if ! python3 - "${work}/exclude.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["exclude"] == ["absl/base"], data.get("exclude")
assert data["files"] == {}, sorted(data["files"])
EOF
then
    fail "the excluded subtree is still in the manifest"
fi

echo "==> an exclusion outside the manifest's directory is refused"
for bad in '../escape' "${abseil}" 'other/dir'; do
    status=0
    python3 "${tool}" --generate --baseline "${baseline}" --tree "${tree}" \
        --dir "${abseil}" --include-pattern "${abseil_include}" \
        --exclude-dir "${bad}" --manifest "${work}/bad-exclude.json" \
        >"${out}" 2>&1 || status=$?
    [[ ${status} -eq 2 ]] ||
        fail "--exclude-dir '${bad}' exited ${status}, expected 2"
done

echo "==> every manifest beside the tool is restored without --manifest"
mkdir -p "${work}/empty"
status=0
python3 "${tool}" --tree "${work}/empty" >"${out}" 2>&1 || status=$?
[[ ${status} -eq 0 ]] ||
    fail "the default manifest run exited ${status}, expected 0"
manifests=0
for manifest in "${repo_root}"/ci/*-includes.json; do
    manifests=$((manifests + 1))
    directory=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["directory"])' \
        "${manifest}")
    grep -q "==> imported-includes: ${directory}: " "${out}" ||
        fail "${manifest} is not restored without --manifest"
done
[[ ${manifests} -ge 30 ]] ||
    fail "only ${manifests} manifests beside the tool, expected the tree's"
for directory in \
    third_party/abseil-cpp \
    third_party/protobuf/src \
    base \
    build \
    third_party/zlib \
    third_party/libxml \
    ash \
    ui \
    chromeos \
    components \
    services \
    media \
    net \
    content/public \
    base/allocator/partition_allocator/src/partition_alloc; do
    grep -q "==> imported-includes: ${directory}: " "${out}" ||
        fail "no manifest beside the tool covers ${directory}"
done

echo "==> build-includes.json restores the allocator's buildflag include"
if ! python3 - "${repo_root}/ci/build-includes.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["directory"] == "build", data["directory"]
lines = [line for hunk in data["files"]["rust/allocator/allocator_impls.cc"]
         for line in hunk["add"]]
assert '#include "build/rust/allocator/buildflags.h"\n' in lines, lines
EOF
then
    fail "the build manifest does not restore the allocator's buildflag include"
fi

echo "==> base-includes.json leaves partition_alloc to its own manifest"
if ! python3 - "${repo_root}/ci/base-includes.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
prefix = "allocator/partition_allocator/src/partition_alloc"
assert data["directory"] == "base", data["directory"]
assert data["exclude"] == [prefix], data.get("exclude")
assert not [name for name in data["files"]
            if name == prefix or name.startswith(prefix + "/")], \
    "the base manifest claims partition_alloc"
EOF
then
    fail "the base manifest does not exclude partition_alloc"
fi

echo "==> a stripped subtree comes back whole, not just the file that failed"
zlib='third_party/zlib'
write "${work}/zl/base/${zlib}/contrib/optimizations/inflate.c" \
    '/* inflate.c -- zlib decompression' \
    ' */' \
    '' \
    '#include "zutil.h"' \
    '#include "inftrees.h"' \
    '' \
    '#ifdef MAKEFIXED' \
    '#else /* !BUILDFIXED */' \
    '#   include "inffixed.h"' \
    '#endif /* BUILDFIXED */' \
    '    state->lencode = lenfix;'
write "${work}/zl/tree/${zlib}/contrib/optimizations/inflate.c" \
    '/* inflate.c -- zlib decompression' \
    ' */' \
    '' \
    '' \
    '#ifdef MAKEFIXED' \
    '#else /* !BUILDFIXED */' \
    '#endif /* BUILDFIXED */' \
    '    state->lencode = lenfix;'
write "${work}/zl/base/${zlib}/contrib/minizip/ioapi.h" \
    '#include <stdio.h>' \
    '' \
    '#include "zlib.h"' \
    '' \
    'extern int ZEXPORT unzOpen();'
write "${work}/zl/tree/${zlib}/contrib/minizip/ioapi.h" \
    '#include <stdio.h>' \
    '' \
    '' \
    'extern int ZEXPORT unzOpen();'
python3 "${tool}" --generate --baseline "${work}/zl/base" --tree "${work}/zl/tree" \
    --dir "${zlib}" --include-pattern "${quoted_include}" \
    --manifest "${work}/zl.json" >"${out}" 2>&1 ||
    fail "--generate failed for the stripped zlib subtree"
grep -q 'wrote 3 block(s) in 2 file(s)' "${out}" ||
    fail "the zlib subtree did not produce three blocks in two files"
python3 "${tool}" --tree "${work}/zl/tree" --manifest "${work}/zl.json" --apply \
    >"${out}" 2>&1 || fail "the zlib subtree repair failed"
grep -q 'restored 4 include line(s) in 2 file(s)' "${out}" ||
    fail "the zlib repair does not report four lines in two files"
diff -r "${work}/zl/base/${zlib}" "${work}/zl/tree/${zlib}" ||
    fail "the repaired zlib subtree is not the baseline copy"
sed -n '/#else \/\* !BUILDFIXED \*\//,/#endif/p' \
    "${work}/zl/tree/${zlib}/contrib/optimizations/inflate.c" |
    grep -q 'inffixed.h' ||
    fail "the include inside the #else branch was not restored"

echo "==> the shipped zlib manifest describes that repair"
python3 - "${repo_root}/ci/zlib-includes.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["directory"] == "third_party/zlib", data["directory"]
assert data["include"] == '^\\s*#\\s*include\\s+"', data["include"]
hunks = data["files"]["contrib/optimizations/inflate.c"]
adds = [line for hunk in hunks for line in hunk["add"]]
assert '#include "zutil.h"\n' in adds, adds
# fixedtables() assigns lenfix and distfix in this file's own TU, so the
# in-function include is as load-bearing as the block at the top.
assert '#   include "inffixed.h"\n' in adds, adds
EOF

echo "==> the shipped desktop manifests carry the closure's include blocks"
if ! python3 - "${repo_root}/ci" <<'EOF'
import json, os, sys
root = sys.argv[1]
# The executable is lumen/main.cc plus //ash; these are the directories that
# closure compiles, and each must have a manifest generated against the pin.
for name, directory in (
        ("ash", "ash"), ("ui", "ui"), ("chromeos", "chromeos"),
        ("components", "components"), ("services", "services"),
        ("media", "media"), ("net", "net"), ("cc", "cc"),
        ("gpu", "gpu"), ("mojo", "mojo"), ("device", "device"),
        ("skia", "skia"), ("crypto", "crypto"), ("sandbox", "sandbox"),
        ("ipc", "ipc"), ("url", "url"),
        ("content-public", "content/public"),
        ("blink-public", "third_party/blink/public"),
        ("crashpad", "third_party/crashpad"),
        ("opus", "third_party/opus"), ("ipcz", "third_party/ipcz")):
    path = os.path.join(root, name + "-includes.json")
    data = json.load(open(path))
    assert data["directory"] == directory, (path, data["directory"])
    assert data["baseline"].startswith("chromium/src "), (path, data["baseline"])
    assert data["files"], path + " has no blocks"
    assert data["include"] == '^\\s*#\\s*include\\s+"', (path, data["include"])
# The browser trees are not in the closure: blink is headers only, so there is
# no manifest for its sources, and nothing claims chrome/.
for absent in ("blink", "chrome", "remoting", "pdf"):
    assert not os.path.exists(os.path.join(root, absent + "-includes.json")), absent
EOF
then
    fail "the desktop closure's manifests are missing or mislabelled"
fi

echo "==> the shipped libxml manifest carries the private headers"
if ! python3 - "${repo_root}/ci/libxml-includes.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["directory"] == "third_party/libxml", data["directory"]
assert data["include"] == '^\\s*#\\s*include\\s+"', data["include"]
# The three objects the build stopped on first: HTMLtree.c reads
# htmlMetaEncodingOffsets from private/html.h, SAX2.c needs private/parser.h,
# and HTMLparser.c lost the whole private block.
for name, wanted in (
        ("src/HTMLtree.c", '#include "private/html.h"\n'),
        ("src/SAX2.c", '#include "private/parser.h"\n'),
        ("src/HTMLparser.c", '#include "private/parser.h"\n')):
    adds = [line for hunk in data["files"][name] for line in hunk["add"]]
    assert wanted in adds, (name, adds)
# libxml.h and testdso.c lost a quoted include that is not under private/,
# which is why the manifest's pattern is a bare quoted include.
assert '#include "config.h"\n' in [
    line for hunk in data["files"]["src/libxml.h"] for line in hunk["add"]]
EOF
then
    fail "the libxml manifest does not restore the private headers"
fi

echo "==> --sweep repairs every source in every directory from the mirror"
sweep_mirror="${work}/sweep/mirror"
sweep_tree="${work}/sweep/tree"
write "${sweep_mirror}/a/deep/dir/base.c" \
    '/* deep */' \
    '' \
    '#include "one.h"' \
    '#include "two.h"' \
    '' \
    'int f(void);'
write "${sweep_tree}/a/deep/dir/base.c" \
    '/* deep */' \
    '' \
    '' \
    'int f(void);'
write "${sweep_mirror}/other/third/header.h" \
    '#ifndef HEADER_H_' \
    '#define HEADER_H_' \
    '' \
    '#include "base.h"' \
    '' \
    '#endif'
write "${sweep_tree}/other/third/header.h" \
    '#ifndef HEADER_H_' \
    '#define HEADER_H_' \
    '' \
    '' \
    '#endif'
# A file Lumen has edited: its code must survive the sweep untouched.
write "${sweep_mirror}/other/code.cc" \
    '#include "kept.h"' \
    '' \
    'int g() {}'
write "${sweep_tree}/other/code.cc" \
    '#include "kept.h"' \
    '' \
    'int g() { return 1; }'
git init -q "${sweep_mirror}"
git -C "${sweep_mirror}" add -A
git -C "${sweep_mirror}" -c user.name=test -c user.email=test@example.com \
    commit -qm baseline
cp "${sweep_tree}/a/deep/dir/base.c" "${work}/sweep/before.c"
status=0
python3 "${tool}" --tree "${sweep_tree}" --sweep \
    --chromium "${sweep_mirror}" --ref HEAD >"${out}" 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "--sweep report mode exited ${status}, expected 1"
grep -q 'missing 2: a/deep/dir/base.c' "${out}" ||
    fail "the sweep did not name the deep file's two includes"
grep -q 'missing 1: other/third/header.h' "${out}" ||
    fail "the sweep did not reach the second directory"
cmp -s "${work}/sweep/before.c" "${sweep_tree}/a/deep/dir/base.c" ||
    fail "report mode changed a file"
python3 "${tool}" --tree "${sweep_tree}" --sweep \
    --chromium "${sweep_mirror}" --ref HEAD --apply >"${out}" 2>&1 ||
    fail "--sweep --apply failed"
grep -q 'restored 3 include line(s) in 2 file(s)' "${out}" ||
    fail "the sweep does not report three lines in two files"
diff "${sweep_mirror}/a/deep/dir/base.c" "${sweep_tree}/a/deep/dir/base.c" ||
    fail "the deep file was not put back"
diff "${sweep_mirror}/other/third/header.h" \
    "${sweep_tree}/other/third/header.h" ||
    fail "the second directory's header was not put back"
grep -qx 'int g() { return 1; }' "${sweep_tree}/other/code.cc" ||
    fail "the sweep reverted a file's own edit"
python3 "${tool}" --tree "${sweep_tree}" --sweep \
    --chromium "${sweep_mirror}" --ref HEAD --apply >"${out}" 2>&1 ||
    fail "the second --sweep failed"
grep -q 'every include the import took is already back' "${out}" ||
    fail "the second sweep did not report a whole tree"

# --sweep replaces the manifests rather than being another list to keep.
status=0
python3 "${tool}" --tree "${sweep_tree}" --sweep --apply >"${out}" 2>&1 ||
    status=$?
[[ ${status} -eq 2 ]] || fail "--sweep without a mirror exited ${status}, expected 2"
grep -q 'needs --chromium' "${out}" ||
    fail "--sweep without a mirror did not say what it needs"

echo "==> an include Lumen's base dropped is not put back"
# The mirror is pinned to a Chromium revision older than Lumen's base: it can
# still carry a block naming a header Lumen has since removed. The base's own
# file list decides, so the line whose target the base still tracks goes back
# and the line the base dropped stays out.
stale_tree="${work}/stale/tree"
stale_mirror="${work}/stale/mirror"
write "${stale_mirror}/pkg/file.cc" \
    '// top' \
    '#include "pkg/kept.h"' \
    '#include "pkg/removed.h"' \
    '' \
    'int main() {}'
write "${stale_tree}/pkg/file.cc" \
    '// top' \
    '' \
    'int main() {}'
write "${stale_tree}/pkg/kept.h" '#pragma once'
git init -q "${stale_tree}"
git -C "${stale_tree}" add -A
git -C "${stale_tree}" -c user.name=test -c user.email=test@example.com \
    commit -qm 'lumen base'
git init -q "${stale_mirror}"
git -C "${stale_mirror}" add -A
git -C "${stale_mirror}" -c user.name=test -c user.email=test@example.com \
    commit -qm 'pin'
cat >"${work}/stale.json" <<'EOF'
{
  "baseline": "fixture",
  "directory": "pkg",
  "include": "^\\s*#\\s*include\\s+\"",
  "files": {
    "file.cc": [
      {"after": "// top\n", "before": "int main() {}\n", "n": 1,
       "add": ["#include \"pkg/kept.h\"\n", "#include \"pkg/removed.h\"\n"]}
    ]
  }
}
EOF
python3 "${tool}" --tree "${stale_tree}" --manifest "${work}/stale.json" \
    --apply >"${out}" 2>&1 || fail "the stale manifest restore failed"
grep -q '#include "pkg/kept.h"' "${stale_tree}/pkg/file.cc" ||
    fail "the manifest did not restore the include the base still has"
if grep -q 'removed.h' "${stale_tree}/pkg/file.cc"; then
    fail "the manifest restored an include Lumen's base dropped"
fi
grep -q 'skipping 1 include line(s) Lumen' "${out}" ||
    fail "the manifest did not report the line it skipped"
grep -q 'pkg/removed.h' "${out}" ||
    fail "the manifest did not name the line it skipped"

# The same rule for --sweep: reset the file and let the sweep find the block.
git -C "${stale_tree}" checkout -q -- pkg/file.cc
python3 "${tool}" --tree "${stale_tree}" --sweep \
    --chromium "${stale_mirror}" --ref HEAD --apply >"${out}" 2>&1 ||
    fail "the stale sweep failed"
grep -q '#include "pkg/kept.h"' "${stale_tree}/pkg/file.cc" ||
    fail "the sweep did not restore the include the base still has"
if grep -q 'removed.h' "${stale_tree}/pkg/file.cc"; then
    fail "the sweep restored an include Lumen's base dropped"
fi
grep -q 'skipping 1 include line(s) Lumen' "${out}" ||
    fail "the sweep did not report the line it skipped"

# A tree with no git base has nothing to ask, and keeps the old behaviour.
status=0
python3 "${tool}" --tree "${sweep_tree}" --sweep \
    --chromium "${sweep_mirror}" --ref HEAD --apply >"${out}" 2>&1 ||
    status=$?
[[ ${status} -eq 0 ]] || fail "a tree without a base exited ${status}"

echo "==> all imported include cases passed"
