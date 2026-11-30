#!/usr/bin/env bash
# ci/gn_edge_cut.py: one recovery pass applies the whole reported set.
#
# gn names one referrer per run for a pruned BUILD.gn and one target per run
# for a generated input that lacks its generator dep, so cutting a single edge
# per attempt costs a gn run for every referrer and every sibling target. The
# pass now cuts every reference to the reported subtree (keeping a reference
# into a subtree whose own BUILD.gn survived), cuts every reference to the
# target gn could not resolve, and adds the generator to every target that
# lists the input.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tool="${repo_root}/ci/gn_edge_cut.py"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

parses() {
    local file=$1
    python3 - "${repo_root}/ci/repair-pruned-gn.py" "${file}" <<'PY'
import importlib.util
import sys

repair_path, gn_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("repair_gn", repair_path)
repair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repair)
with open(gn_path, encoding="utf-8") as fh:
    ok, err = repair.parses(fh.read())
print(err or "ok")
sys.exit(0 if ok else 1)
PY
}

run_cut() {
    local tree=$1 log=$2
    python3 "${tool}" --lumen "${tree}" --out-dir out/Ash --log-file "${log}"
}

# ---------------------------------------------------------------------------
# A pruned BUILD.gn: every reference to its subtree is cut in one pass, and a
# reference into the subtree that survived is kept.
# ---------------------------------------------------------------------------
tree="${work}/pruned-subtree"
mkdir -p "${tree}/third_party/devtools-frontend/src/test/api" \
    "${tree}/third_party/devtools-frontend/src/test/e2e" \
    "${tree}/third_party/devtools-frontend/src/test/unit" \
    "${tree}/third_party/keep" "${tree}/chrome/kept"
cat >"${tree}/BUILD.gn" <<'EOF'
group("root") {
}
EOF
cat >"${tree}/third_party/devtools-frontend/src/test/api/BUILD.gn" <<'EOF'
test("api") {
  deps = [ "//chrome", "//base" ]
  data_deps = [ "//chrome/browser:test" ]
}
EOF
cat >"${tree}/third_party/devtools-frontend/src/test/e2e/BUILD.gn" <<'EOF'
test("e2e") {
  deps = [ "//chrome" ]
}
EOF
cat >"${tree}/third_party/devtools-frontend/src/test/unit/BUILD.gn" <<'EOF'
test("unit") {
  deps = [ "//base" ]
}
EOF
cat >"${tree}/chrome/kept/BUILD.gn" <<'EOF'
group("thing") {
}
EOF
cat >"${tree}/third_party/keep/BUILD.gn" <<'EOF'
group("keep") {
  deps = [ "//chrome/kept:thing" ]
}
EOF

log="${work}/subtree.log"
cat >"${log}" <<EOF
ERROR at //third_party/devtools-frontend/src/test/api/BUILD.gn:2:13: Unable to load "${tree}/chrome/BUILD.gn".
      deps = [ "//chrome", "//base" ]
               ^---------
EOF

out=$(run_cut "${tree}" "${log}") ||
    fail "recovery reported nothing to cut for a pruned BUILD.gn"
grep -Fq 'third_party/devtools-frontend/src/test/e2e/BUILD.gn' <<<"${out}" ||
    fail "the referrer gn did not name was left for another pass"
grep -Fq 'third_party/keep/BUILD.gn' <<<"${out}" &&
    fail "a reference into the surviving subtree was cut"

python3 - "${tree}" <<'PY' || fail "the subtree cut left a reference or dropped one it should keep"
import os
import sys

root = sys.argv[1]


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as fh:
        return fh.read()


api = read("third_party/devtools-frontend/src/test/api/BUILD.gn")
assert "//chrome" not in api, api
assert "//base" in api, api
assert "//chrome" not in read(
    "third_party/devtools-frontend/src/test/e2e/BUILD.gn")
assert "//base" in read("third_party/devtools-frontend/src/test/unit/BUILD.gn")
keep = read("third_party/keep/BUILD.gn")
assert "//chrome/kept:thing" in keep, keep
PY

for f in "${tree}/third_party/devtools-frontend/src/test/api/BUILD.gn" \
    "${tree}/third_party/devtools-frontend/src/test/e2e/BUILD.gn" \
    "${tree}/third_party/keep/BUILD.gn"; do
    parses "${f}" >/dev/null || fail "the cut left a file gn cannot parse: ${f}"
done

if run_cut "${tree}" "${log}" >/dev/null 2>&1; then
    fail "a second pass found work after the subtree was cut"
fi

# ---------------------------------------------------------------------------
# An unresolved target: every reference to it is cut, not only the referrer
# gn named.
# ---------------------------------------------------------------------------
tree="${work}/unresolved"
mkdir -p "${tree}/ash/webui/eche_app_ui" "${tree}/ash/webui/media_app_ui"
cat >"${tree}/BUILD.gn" <<'EOF'
group("root") {
}
EOF
cat >"${tree}/ash/webui/eche_app_ui/BUILD.gn" <<'EOF'
source_set("app") {
  deps = [
    "//base",
    "//ash/webui/eche_app_ui/mojom:mojom_js_library_for_compile",
  ]
}
EOF
cat >"${tree}/ash/webui/media_app_ui/BUILD.gn" <<'EOF'
source_set("media") {
  deps = [ "//ash/webui/eche_app_ui/mojom:mojom_js_library_for_compile" ]
}
EOF

log="${work}/unresolved.log"
cat >"${log}" <<'EOF'
ERROR Unresolved dependencies.
//ash/webui/eche_app_ui:app(//build/toolchain/linux:clang_x64)
  needs //ash/webui/eche_app_ui/mojom:mojom_js_library_for_compile(//build/toolchain/linux:clang_x64)
EOF

run_cut "${tree}" "${log}" >/dev/null ||
    fail "recovery reported nothing to cut for an unresolved target"
python3 - "${tree}" <<'PY' || fail "a reference to the unresolved target was left behind"
import os
import sys

root = sys.argv[1]


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as fh:
        return fh.read()


label = "mojom_js_library_for_compile"
for rel in ("ash/webui/eche_app_ui/BUILD.gn",
            "ash/webui/media_app_ui/BUILD.gn"):
    text = read(rel)
    assert label not in text, (rel, text)
assert "//base" in read("ash/webui/eche_app_ui/BUILD.gn")
PY
for f in "${tree}/ash/webui/eche_app_ui/BUILD.gn" \
    "${tree}/ash/webui/media_app_ui/BUILD.gn"; do
    parses "${f}" >/dev/null || fail "the cut left a file gn cannot parse: ${f}"
done

# ---------------------------------------------------------------------------
# A generated input: the generator is added to every target that lists it,
# not only the one gn named, and never to the generator's own target.
# ---------------------------------------------------------------------------
tree="${work}/generated"
mkdir -p "${tree}/ash/webui/eche_app_ui/mojom" "${tree}/ash/webui/other" \
    "${tree}/ash/webui/unrelated"
cat >"${tree}/BUILD.gn" <<'EOF'
group("root") {
}
EOF
cat >"${tree}/ash/webui/eche_app_ui/BUILD.gn" <<'EOF'
preprocess_if_expr("preprocess_mojo") {
  deps = [ "//base" ]
  in_files = [ "ash/webui/eche_app_ui/mojom/eche_app.mojom-lite.js" ]
}

source_set("app") {
  sources = [ "mojom/eche_app.mojom-lite.js" ]
  deps = [ "//base" ]
}
EOF
cat >"${tree}/ash/webui/other/BUILD.gn" <<'EOF'
source_set("other") {
  sources = [ "$root_gen_dir/ash/webui/eche_app_ui/mojom/eche_app.mojom-lite.js" ]
}
EOF
# The same name beside a different target is a different file: it must not
# attract eche's generator in the same pass.
cat >"${tree}/ash/webui/unrelated/BUILD.gn" <<'EOF'
source_set("unrelated") {
  sources = [ "eche_app.mojom-lite.js" ]
}
EOF
cat >"${tree}/ash/webui/eche_app_ui/mojom/BUILD.gn" <<'EOF'
mojom_js_library("mojom_js__generator") {
  sources = [ "eche_app.mojom-lite.js" ]
}
EOF

log="${work}/generated.log"
cat >"${log}" <<'EOF'
ERROR Input to target not generated by a dependency.
The target:
  //ash/webui/eche_app_ui:preprocess_mojo
has an input or source not generated by any dependencies:
  //out/Ash/gen/ash/webui/eche_app_ui/mojom/eche_app.mojom-lite.js (generated by //ash/webui/eche_app_ui/mojom:mojom_js__generator)
To fix this, run:
  gn edit "add deps //ash/webui/eche_app_ui/mojom:mojom_js__generator" //ash/webui/eche_app_ui:preprocess_mojo
If you have generated inputs, there needs to be a dependency path between the
two targets in addition to just listing the files.
EOF

run_cut "${tree}" "${log}" >/dev/null ||
    fail "recovery reported nothing to add for a generated input"
python3 - "${tree}" <<'PY' || fail "the generator dep was not added to every target that lists the input"
import os
import sys

root = sys.argv[1]


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as fh:
        return fh.read()


gen = "ash/webui/eche_app_ui/mojom:mojom_js__generator"
eche = read("ash/webui/eche_app_ui/BUILD.gn")
assert eche.count(gen) == 2, eche
assert gen in read("ash/webui/other/BUILD.gn")
assert gen not in read("ash/webui/unrelated/BUILD.gn")
assert gen not in read("ash/webui/eche_app_ui/mojom/BUILD.gn")
PY
for f in "${tree}/ash/webui/eche_app_ui/BUILD.gn" \
    "${tree}/ash/webui/other/BUILD.gn" \
    "${tree}/ash/webui/unrelated/BUILD.gn" \
    "${tree}/ash/webui/eche_app_ui/mojom/BUILD.gn"; do
    parses "${f}" >/dev/null || fail "the added dep left a file gn cannot parse: ${f}"
done

# ---------------------------------------------------------------------------
# A broad pass is many cuts: the log keeps the count and a bounded sample
# instead of one line per path.
# ---------------------------------------------------------------------------
tree="${work}/many"
mkdir -p "${tree}/targets"
cat >"${tree}/BUILD.gn" <<'EOF'
group("root") {
}
EOF
for i in $(seq 1 40); do
    mkdir -p "${tree}/targets/t${i}"
    printf 'group("t%s") {\n  deps = [ "//chrome" ]\n}\n' "${i}" \
        >"${tree}/targets/t${i}/BUILD.gn"
done

log="${work}/many.log"
cat >"${log}" <<EOF
ERROR at //targets/t1/BUILD.gn:2:13: Unable to load "${tree}/chrome/BUILD.gn".
      deps = [ "//chrome" ]
               ^---------
EOF

out=$(run_cut "${tree}" "${log}") ||
    fail "recovery reported nothing to cut for many references"
grep -Fq 'dropped references: 40' <<<"${out}" ||
    fail "the pass did not count its cuts: ${out}"
grep -Fq 'and 30 more' <<<"${out}" ||
    fail "the pass did not bound its sample: ${out}"
(( $(grep -cF '"//chrome"' <<<"${out}") <= 10 )) ||
    fail "the pass printed more than ten sample paths: ${out}"
(( $(wc -l <<<"${out}") <= 15 )) ||
    fail "the pass printed a line per cut: ${out}"

for f in "${tree}/targets/t1/BUILD.gn" "${tree}/targets/t40/BUILD.gn"; do
    grep -Fq '//chrome' "${f}" && fail "the pass left a reference in ${f}"
done

echo "gn-edge-cut breadth: ok"
