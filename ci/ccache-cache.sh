#!/usr/bin/env bash
# ccache-cache.sh: the ccache settings the Chromium/Ash build runs with.
#
# ccache stores every object it compiles in one directory. That directory
# outlives the build, so a build that fails still leaves everything it had
# compiled behind, and the next attempt reuses it instead of compiling from the
# first file again. Nothing here copies, snapshots or deletes it: the directory
# is the cache, and it carries a size limit that ccache enforces by evicting
# its own oldest entries.
#
# Usage:
#   ccache-cache.sh env      print the CCACHE_* settings a build should eval
#   ccache-cache.sh status   show the directory, its size and ccache's stats
#
# Environment:
#   KIBAOS_CCACHE_DIR         the cache directory (default: /mnt/build/ccache)
#   KIBAOS_CCACHE_MAX_SIZE    ccache's size limit (default: 10G)
#   KIBAOS_CCACHE_SLOPPINESS  what ccache may ignore (default below)
#   KIBAOS_CCACHE_COMPRESS    store objects compressed (default: true)
set -euo pipefail

CACHE_DIR=${KIBAOS_CCACHE_DIR:-/mnt/build/ccache}
MAX_SIZE=${KIBAOS_CCACHE_MAX_SIZE:-10G}
COMPRESS=${KIBAOS_CCACHE_COMPRESS:-true}
# Generated headers get rewritten between runs, and this tree regenerates its
# own around every patch series refresh. Trusting their contents instead of
# their timestamps keeps those translation units cacheable; symbol_level=0
# means no debug information carries a date either.
SLOPPINESS=${KIBAOS_CCACHE_SLOPPINESS:-include_file_mtime,include_file_ctime,time_macros}

usage() {
  cat <<EOF
Usage: $0 <env|status>

  env      Print the CCACHE_* exports a build should eval
  status   Show the cache directory, its size and ccache's statistics

Defaults:
  cache directory=${CACHE_DIR}
  size limit=${MAX_SIZE}
EOF
}

print_env() {
  printf 'export CCACHE_DIR=%q\n' "${CACHE_DIR}"
  printf 'export CCACHE_MAXSIZE=%q\n' "${MAX_SIZE}"
  printf 'export CCACHE_SLOPPINESS=%q\n' "${SLOPPINESS}"
  printf 'export CCACHE_COMPRESS=%q\n' "${COMPRESS}"
}

status() {
  echo "cache directory: ${CACHE_DIR}"
  echo "size limit:      ${MAX_SIZE}"

  if [ -d "${CACHE_DIR}" ]; then
    if command -v du >/dev/null 2>&1; then
      printf 'cache size:      '
      du -sh "${CACHE_DIR}" | cut -f1
    fi
  else
    echo 'cache size:      empty, ccache creates it on the first compile'
  fi

  if command -v ccache >/dev/null 2>&1; then
    CCACHE_DIR="${CACHE_DIR}" CCACHE_MAXSIZE="${MAX_SIZE}" \
      ccache --show-stats 2>/dev/null || true
  else
    echo 'ccache: not installed, so no build can use this cache'
  fi
}

case ${1:-} in
  env)
    print_env
    ;;
  status)
    status
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
