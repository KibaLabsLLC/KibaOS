#!/usr/bin/env bash
# ci/chromiumos-ash-build-gate.sh is what the chromiumos-ash package runs
# around the Lumen compile: the syntax check before ninja and the record of a
# finished build that a resumed run needs. This checks that it calls the mode
# Lumen has (--check FILE, not --check-tree), that a source which does not
# compile fails the check, that a source whose generated header is missing does
# not, and that a resumed run refuses an output a failed attempt left.
set -euo pipefail

HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${HELPER_DIR}/chromiumos-ash-build-gate.sh"

fail() {
  echo "chromiumos-ash-build-gate test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-ash-gate-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# A checkout with the three Lumen sources and a checker that answers the way
# tools/lumen/fast_build.sh --check does: one line per file, and the compiler
# diagnostics for the files it was told to reject.
make_tree() {
  local tree="$1"

  mkdir -p "${tree}/src/lumen" "${tree}/src/lumen/wayland" \
    "${tree}/src/tools/lumen" "${tree}/out"
  printf 'int main() { return 0; }\n' >"${tree}/src/lumen/main.cc"
  printf 'bool Init();\n' >"${tree}/src/lumen/ash_shell_init.cc"
  printf 'struct Server;\n' >"${tree}/src/lumen/wayland/lde_wayland_server.cc"
  printf '["a compile command"]\n' >"${tree}/out/compile_commands.json"
  printf 'use_clang_modules = false\n' >"${tree}/out/args.gn"

  # --check is the mode Lumen has. Anything else is the caller's bug, and the
  # fixture fails loudly so a --check-tree call cannot pass here.
  cat >"${tree}/src/tools/lumen/fast_build.sh" <<'SH'
#!/usr/bin/env bash
# Records what it was asked to check, then answers per file.
set -euo pipefail
[ "${1:-}" = "--check" ] || {
  printf 'fast_build: unknown mode %s\n' "$1" >&2
  exit 2
}
shift
printf '%s\n' "$*" >>"${FAKE_CHECK_CALLS:?}"
rc=0
for src in "$@"; do
  case "${src}" in
    *"${FAKE_REJECT:-none}"*)
      printf 'fast_build: checking %s\n' "$src"
      printf '%s:1:1: error: no member named %s\n' "${src}" "'kFake'" >&2
      printf 'fast_build: %s syntax FAILED\n' "${src}" >&2
      rc=1
      ;;
    *"${FAKE_UNBUILT:-none}"*)
      printf 'fast_build: checking %s\n' "$src"
      printf '%s:1:10: fatal error: %s file not found\n' "${src}" \
        "'gen/ui/fake/protocol.h'" >&2
      printf 'fast_build: %s syntax FAILED\n' "${src}" >&2
      rc=1
      ;;
    *)
      printf 'fast_build: checking %s\n' "$src"
      printf 'fast_build: %s syntax OK (12 ms)\n' "${src}"
      ;;
  esac
done
exit "${rc}"
SH
  chmod +x "${tree}/src/tools/lumen/fast_build.sh"

  git -C "${tree}/src" init --quiet
  git -C "${tree}/src" config user.email test@example.com
  git -C "${tree}/src" config user.name test
  git -C "${tree}/src" add .
  git -C "${tree}/src" commit --quiet -m 'a tree to build'
}

# 1: the Lumen sources are checked with the mode the checkout has, and this
# package asked for a mode that does not exist (--check-tree), which is what
# skipped the check on every build.
tree="${tmp}/clean"
make_tree "${tree}"
: >"${tmp}/calls"
FAKE_CHECK_CALLS="${tmp}/calls" \
  bash "${HELPER}" tree-check "${tree}/src" "${tree}/out" >"${tmp}/out" 2>&1 ||
  fail "a tree whose sources compile did not pass the check"
grep -q 'lumen/ash_shell_init.cc' "${tmp}/calls" ||
  fail "the check did not hand lumen/ash_shell_init.cc to tools/lumen/fast_build.sh --check: $(cat "${tmp}/calls")"
grep -q 'lumen/main.cc' "${tmp}/calls" ||
  fail "the check did not hand lumen/main.cc to tools/lumen/fast_build.sh --check: $(cat "${tmp}/calls")"
grep -q 'lumen/wayland/lde_wayland_server.cc' "${tmp}/calls" ||
  fail "the check did not hand lumen/wayland/lde_wayland_server.cc to tools/lumen/fast_build.sh --check, so a defect there costs the whole compile again: $(cat "${tmp}/calls")"
grep -q 'tree check: 3 Lumen sources' "${tmp}/out" ||
  fail "the check did not report the sources it checked: $(cat "${tmp}/out")"

# 2: a source the compiler rejects fails the check, and the diagnostic is in
# the log: this is the ash::kShellWindowId_DefaultContainer failure, which
# the skipped check never caught before the whole compile.
tree="${tmp}/reject"
make_tree "${tree}"
: >"${tmp}/calls"
set +e
FAKE_CHECK_CALLS="${tmp}/calls" FAKE_REJECT=ash_shell_init \
  bash "${HELPER}" tree-check "${tree}/src" "${tree}/out" >"${tmp}/out" 2>&1
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "a source that does not compile passed the check"
grep -q 'no member named' "${tmp}/out" ||
  fail "the compiler's error was not kept in the log"
grep -q 'lumen/ash_shell_init.cc does not compile' "${tmp}/out" ||
  fail "the failing source was not named"

# 3: a file whose generated header the build has not written yet is not a
# defect in the source: the check names it and carries on. This is what lets
# the Wayland sources be checked at all: lde_wayland_server.cc includes the
# xdg-shell protocol header, which exists only once ninja has generated it, so
# on a tree before its first build the check must skip it rather than fail.
tree="${tmp}/unbuilt"
make_tree "${tree}"
: >"${tmp}/calls"
FAKE_CHECK_CALLS="${tmp}/calls" FAKE_UNBUILT=wayland/lde_wayland_server \
  bash "${HELPER}" tree-check "${tree}/src" "${tree}/out" >"${tmp}/out" 2>&1 ||
  fail "a source whose generated header is missing failed the check"
grep -q 'not checked:.*file not found' "${tmp}/out" ||
  fail "the source whose header is missing was not reported as unchecked"

# 4: a checkout with no --check mode is not a failure: an older tree keeps
# the build it had, and the check says it was skipped.
tree="${tmp}/nomode"
make_tree "${tree}"
printf '#!/usr/bin/env bash\nexit 0\n' >"${tree}/src/tools/lumen/fast_build.sh"
chmod +x "${tree}/src/tools/lumen/fast_build.sh"
bash "${HELPER}" tree-check "${tree}/src" "${tree}/out" >"${tmp}/out" 2>&1 ||
  fail "a checkout without the check mode failed the build"
grep -q 'has no --check mode' "${tmp}/out" ||
  fail "the skipped check was not reported"

# 5: a resumed build packages the chrome the last attempt left, and the record
# of a finished build is what says that attempt finished.
tree="${tmp}/stamp"
make_tree "${tree}"
bash "${HELPER}" require-stamp "${tree}/src" "${tree}/out" \
  >"${tmp}/out" 2>&1 &&
  fail "an output with no record of a finished build was accepted"
grep -q 'holds no finished build' "${tmp}/out" ||
  fail "the missing build record was not named"

bash "${HELPER}" stamp "${tree}/src" "${tree}/out" >"${tmp}/out" 2>&1 ||
  fail "a finished build could not be recorded"
bash "${HELPER}" require-stamp "${tree}/src" "${tree}/out" \
  >"${tmp}/out" 2>&1 ||
  fail "the build that was recorded was refused"

# A fresh build invalidates both executable outputs and the old stamp before
# ninja runs. Otherwise cached chrome and a previous stamp can survive a
# failed or merely up-to-date attempt.
touch "${tree}/out/chrome" "${tree}/out/chrome_sandbox"
bash "${HELPER}" invalidate "${tree}/src" "${tree}/out" >/dev/null ||
  fail "a fresh build could not invalidate cached outputs"
[ ! -e "${tree}/out/chrome" ] ||
  fail "invalidate left cached chrome in place"
[ ! -e "${tree}/out/chrome_sandbox" ] ||
  fail "invalidate left cached chrome_sandbox in place"
[ ! -e "${tree}/out/.kibaos-ash-build-complete" ] ||
  fail "invalidate left the previous finished-build stamp in place"

# 6: another checkout, or other gn arguments, is another build: the cached
# chrome in the output is not the one this run would produce.
tree="${tmp}/other"
make_tree "${tree}"
bash "${HELPER}" stamp "${tree}/src" "${tree}/out" >/dev/null 2>&1
printf 'use_clang_modules = true\n' >"${tree}/out/args.gn"
bash "${HELPER}" require-stamp "${tree}/src" "${tree}/out" \
  >"${tmp}/out" 2>&1 &&
  fail "an output built with other gn arguments was accepted"
grep -q 'other gn arguments' "${tmp}/out" ||
  fail "the other gn arguments were not named"

printf 'int other() { return 1; }\n' >"${tree}/src/lumen/main.cc"
git -C "${tree}/src" add .
git -C "${tree}/src" commit --quiet -m 'another tree'
bash "${HELPER}" require-stamp "${tree}/src" "${tree}/out" \
  >"${tmp}/out" 2>&1 &&
  fail "an output built from another checkout was accepted"
grep -q 'another checkout' "${tmp}/out" ||
  fail "the other checkout was not named"

# 7: the package asks the checkout for the mode it has. The --check-tree probe
# that skipped the check on every build is one line, and it is in this file's
# history; a package that stops calling this script, or that probes for a mode
# Lumen does not have, is the same regression again.
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
pkgbuild="${repo}/chromiumos-ash/PKGBUILD"
grep -q 'chromiumos-ash-build-gate.sh' "${pkgbuild}" ||
  fail "chromiumos-ash/PKGBUILD does not run ci/chromiumos-ash-build-gate.sh"
if grep -v '^[[:space:]]*#' "${pkgbuild}" | grep -q -- '--check-tree'; then
  fail "chromiumos-ash/PKGBUILD still asks the checkout for a --check-tree mode"
fi
grep -q 'bash "${gate}" invalidate "${chrome_src}" "${out_dir}"' "${pkgbuild}" ||
  fail "chromiumos-ash/PKGBUILD does not invalidate cached chrome before a fresh build"

workflow="${repo}/.github/workflows/build.yml"
grep -q 'restore-keys: chromium-bootstrap-x86_64-' "${workflow}" &&
  fail "the workflow can restore a cache for another Lumen/patch state"
if grep -q 'key: chromium-bootstrap-x86_64-' "${workflow}"; then
  grep -q 'steps.lumen-revision.outputs.revision.*hashFiles.*patches/' "${workflow}" ||
    fail "the bootstrap cache key does not include the Lumen commit and patch/build state"
fi

echo 'chromiumos-ash-build-gate test passed'
