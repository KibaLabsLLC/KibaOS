#!/usr/bin/env bash
# ci/ccache-cache.sh hands the build one ccache directory that outlives it,
# with a size limit, so a failed build leaves the objects it compiled behind
# for the next attempt to reuse.
set -euo pipefail

HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${HELPER_DIR}/ccache-cache.sh"

fail() {
  echo "ccache-cache test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-ccache-test.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

cache_dir="${tmp}/ccache"

# 1: the settings a build evals name one directory and a size limit
default_output="$(env -u CCACHE_DIR -u KIBAOS_CCACHE_DIR bash "${HELPER}" env)"
grep -Fqx 'export CCACHE_DIR=/mnt/build/ccache' <<<"${default_output}" ||
  fail "env did not name the default cache directory"
grep -Fxq 'export CCACHE_MAXSIZE=10G' <<<"${default_output}" ||
  fail "env did not set the size limit"
grep -q '^export CCACHE_SLOPPINESS=' <<<"${default_output}" ||
  fail "env did not set the sloppiness"
grep -Fxq 'export CCACHE_COMPRESS=true' <<<"${default_output}" ||
  fail "env did not turn compression on"
grep -Fxq 'export CCACHE_TEMPDIR=/mnt/build/ccache-tmp' <<<"${default_output}" ||
  fail "env did not put the objects being written beside the cache"
grep -Fxq 'export CCACHE_COMPILERCHECK=content' <<<"${default_output}" ||
  fail "env did not identify the compiler by its content"

# 2: the directory and the limit move without editing the script
moved="$(KIBAOS_CCACHE_DIR="${cache_dir}" KIBAOS_CCACHE_MAX_SIZE=2G \
  bash "${HELPER}" env)"
grep -Fqx "export CCACHE_DIR=${cache_dir}" <<<"${moved}" ||
  fail "env ignored KIBAOS_CCACHE_DIR"
grep -Fxq 'export CCACHE_MAXSIZE=2G' <<<"${moved}" ||
  fail "env ignored KIBAOS_CCACHE_MAX_SIZE"
grep -Fqx "export CCACHE_TEMPDIR=${cache_dir}-tmp" <<<"${moved}" ||
  fail "env did not move the temporary directory with the cache"
grep -Fxq "export CCACHE_COMPILERCHECK=content" <<<"${moved}" ||
  fail "env dropped the compiler check when the directory moved"

# 3: eval'ing the output is what the build does, and it touches nothing:
# ccache itself writes into the directory on the first compile
(unset CCACHE_DIR; eval "${moved}"; [ "${CCACHE_DIR}" = "${cache_dir}" ]) ||
  fail "the exported CCACHE_DIR is not the cache directory"
[[ ! -e ${cache_dir} ]] || fail "env created the cache directory"

# 4: what a failed build compiled stays in that directory, and the settings
# the next build reads do not copy it elsewhere or delete it
mkdir -p "${cache_dir}/1"
printf 'object from a failed build\n' >"${cache_dir}/1/a.o"
[[ $(cat "${cache_dir}/1/a.o") == 'object from a failed build' ]] ||
  fail "the cache directory did not keep the object"
KIBAOS_CCACHE_DIR="${cache_dir}" bash "${HELPER}" env >/dev/null ||
  fail "env failed with a populated cache"
KIBAOS_CCACHE_DIR="${cache_dir}" bash "${HELPER}" status >/dev/null ||
  fail "status failed with a populated cache"
[[ $(cat "${cache_dir}/1/a.o") == 'object from a failed build' ]] ||
  fail "reading the settings moved or deleted an object"

# 5: status reports the directory the settings name
status="$(KIBAOS_CCACHE_DIR="${cache_dir}" bash "${HELPER}" status)"
grep -Fq "${cache_dir}" <<<"${status}" || fail "status did not name the directory"

echo 'ccache-cache test passed'
