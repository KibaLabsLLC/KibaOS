#!/bin/bash
# The checks the chromiumos-ash package makes around the Lumen compile.
#
# Usage:
#   ci/chromiumos-ash-build-gate.sh tree-check SRC OUT_DIR
#   ci/chromiumos-ash-build-gate.sh invalidate SRC OUT_DIR
#   ci/chromiumos-ash-build-gate.sh stamp SRC OUT_DIR
#   ci/chromiumos-ash-build-gate.sh require-stamp SRC OUT_DIR
#
# SRC is the Lumen checkout and OUT_DIR the gn output directory inside it,
# named the way the PKGBUILD names them.
#
# tree-check
#   Syntax-check the Lumen sources with the checkout's own
#   tools/lumen/fast_build.sh --check FILE..., which turns the command gn
#   recorded in OUT_DIR/compile_commands.json into a -fsyntax-only run with
#   the include paths, defines, sysroot and --target the real build uses.
#
#   Lumen has --check for the files it is given. It has no --check-tree mode
#   for the whole tree, which is what the package probed for: the probe found
#   nothing, every build skipped the check, and a symbol the tree no longer
#   had (ash::kShellWindowId_DefaultContainer in lumen/ash_shell_init.cc)
#   then cost the whole compile instead of the check's minute.
#
#   A file whose only complaint is a generated header that ninja has not
#   produced yet is named and skipped: the check cannot run on it before the
#   build generates the file, and that is not a defect in the source. Every
#   other diagnostic is the error the compile would stop on, and fails here.
#
# stamp / require-stamp
#   A resumed build (KIBAOS_SKIP_CHROMIUM_BUILD=1) packages the chrome the
#   previous attempt left in OUT_DIR instead of compiling again. A chrome left
#   by an attempt that stopped is not a build: the checkout is cached between
#   runs, so the binary can be from an earlier tree or from an earlier set of
#   gn arguments entirely. stamp records the checkout and the arguments the
#   finished build used, and require-stamp refuses an output whose stamp does
#   not name this checkout and these arguments.
set -euo pipefail

# The file a finished compile leaves, beside the args it was built with.
STAMP_NAME=".kibaos-ash-build-complete"

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' \
    "${BASH_SOURCE[0]}"
}

args_hash() {
  local out_dir="$1"

  if [ -r "${out_dir}/args.gn" ]; then
    sha256sum "${out_dir}/args.gn" | cut -d' ' -f1
  else
    printf 'no-args\n'
  fi
}

revision() {
  local src="$1"

  git -C "${src}" rev-parse HEAD 2>/dev/null || printf 'no-checkout\n'
  return 0
}

invalidate() {
  local out_dir="$2"

  rm -f "${out_dir}/chrome" "${out_dir}/chrome_sandbox" \
    "${out_dir}/${STAMP_NAME}"

  log "invalidated cached chrome outputs and finished-build stamp"
  return 0
}

# The Lumen translation units this fork owns, relative to the checkout.
#
# This used to be the top level only, and the reason given was that the Wayland
# directory includes a header ninja generates. That reason is real and is
# already answered below: a source the check cannot read yet is named as
# unchecked and skipped, not failed. Leaving the directory out entirely was
# not, and it is where both of the last two multi-hour failures landed, at
# lumen/wayland/lde_wayland_server.cc:117: "unknown type name 'Server'" and
# then "'Server' is a private member of 'kibaos::LdeWaylandServer'". Every
# object in that target is compiled only after about three hours of ninja, so
# a defect there cost a whole run to find, twice, and the check that exists to
# find it in a second had never been pointed at the file.
#
# The tool directory is still left out: it holds a generator script, not C++.
lumen_sources() {
  local src="$1"
  local path

  shopt -s nullglob
  for path in "${src}"/lumen/*.cc "${src}"/lumen/wayland/*.cc; do
    printf '%s\n' "${path#"${src}"/}"
  done
  shopt -u nullglob
}

tree_check() {
  local src="$1"
  local out_dir="$2"
  local checker="${src}/tools/lumen/fast_build.sh"
  local log_file
  local path
  local -a sources=()

  if [ ! -f "${checker}" ]; then
    warn "${checker} is missing: the syntax check is skipped"
    return 0
  fi
  if ! grep -q -- '--check' "${checker}"; then
    warn "${checker} has no --check mode: the syntax check is skipped"
    return 0
  fi
  if [ ! -s "${out_dir}/compile_commands.json" ]; then
    warn "${out_dir}/compile_commands.json is missing: the syntax check is skipped"
    return 0
  fi

  mapfile -t sources < <(lumen_sources "${src}")
  if [ "${#sources[@]}" -eq 0 ]; then
    warn "no lumen sources in ${src}: the syntax check is skipped"
    return 0
  fi

  log "tree check: ${#sources[@]} Lumen sources"

  log_file="$(mktemp)"

  # One run for the whole set, because the checker reads the compile database
  # (one entry per translation unit in the tree) for each file it is given.
  # Only a tree that fails is read file by file, which is what names the file.
  if OUT_DIR="${out_dir}" "${checker}" --check "${sources[@]}" \
    >"${log_file}" 2>&1; then
    rm -f "${log_file}"
    log "tree check: every Lumen source compiles"
    return 0
  fi

  for path in "${sources[@]}"; do
    if OUT_DIR="${out_dir}" "${checker}" --check "${path}" \
      >"${log_file}" 2>&1; then
      continue
    fi

    # No diagnostic at all is the checker itself refusing to run (an entry
    # that is not in the database, a compiler that is not downloaded yet),
    # not a source that does not compile.
    if ! grep -qE ':[0-9]+:[0-9]+: (error|fatal error):' "${log_file}"; then
      warn "${path}: not checked: $(grep -m1 '^fast_build: ' "${log_file}" ||
        printf 'the check produced no diagnostic')"
      continue
    fi

    # A generated header the build has not produced yet. Lumen's own note:
    # build the target that generates it once, then re-run the check.
    if grep -q 'file not found' "${log_file}"; then
      warn "${path}: not checked: $(grep -m1 'file not found' "${log_file}")"
      continue
    fi

    cat "${log_file}" >&2
    rm -f "${log_file}"
    printf 'error: %s does not compile with the flags gn recorded for it\n' \
      "${path}" >&2
    return 1
  done
  rm -f "${log_file}"

  log "tree check: every Lumen source the check could read compiles"
  return 0
}

stamp() {
  local src="$1"
  local out_dir="$2"
  local rev

  rev="$(revision "${src}")"
  if [ "${rev}" = "no-checkout" ]; then
    printf 'error: %s is not a git checkout, so no build can be recorded\n' \
      "${src}" >&2
    return 1
  fi

  {
    printf 'revision %s\n' "${rev}"
    printf 'args %s\n' "$(args_hash "${out_dir}")"
  } >"${out_dir}/${STAMP_NAME}"

  log "build recorded: ${rev}"
  return 0
}

require_stamp() {
  local src="$1"
  local out_dir="$2"
  local stamp_file="${out_dir}/${STAMP_NAME}"
  local rev
  local args
  local recorded_rev=""
  local recorded_args=""

  if [ ! -r "${stamp_file}" ]; then
    cat >&2 <<EOF
error: ${out_dir} holds no finished build for ${src}
       ${stamp_file} is missing, so the chrome in ${out_dir} was left by an
       attempt that did not finish. Package it only from a build that did:
       re-run the build without KIBAOS_SKIP_CHROMIUM_BUILD.
EOF
    return 1
  fi

  while read -r key value; do
    case "${key}" in
      revision) recorded_rev="${value}" ;;
      args) recorded_args="${value}" ;;
    esac
  done <"${stamp_file}"

  rev="$(revision "${src}")"
  args="$(args_hash "${out_dir}")"

  if [ "${recorded_rev}" != "${rev}" ]; then
    cat >&2 <<EOF
error: ${out_dir} holds a build of another checkout
       recorded: ${recorded_rev:-nothing}
       this tree: ${rev}
       The chrome in ${out_dir} does not come from the source this run packs.
       Re-run the build without KIBAOS_SKIP_CHROMIUM_BUILD.
EOF
    return 1
  fi

  if [ "${recorded_args}" != "${args}" ]; then
    cat >&2 <<EOF
error: ${out_dir} holds a build of other gn arguments
       recorded: ${recorded_args:-nothing}
       this tree: ${args}
       The chrome in ${out_dir} was configured differently from this run.
       Re-run the build without KIBAOS_SKIP_CHROMIUM_BUILD.
EOF
    return 1
  fi

  log "build recorded for this checkout: ${rev}"
  return 0
}

mode="${1:-}"
case "${mode}" in
  tree-check | invalidate | stamp | require-stamp)
    src="${2:-}"
    out_dir="${3:-}"
    if [ -z "${src}" ] || [ -z "${out_dir}" ]; then
      usage >&2
      exit 2
    fi
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

if [ ! -d "${src}" ]; then
  printf 'error: the checkout does not exist: %s\n' "${src}" >&2
  exit 2
fi

# An absolute path, because the checkout's own tools/lumen/fast_build.sh runs
# from the source root and would read a relative OUT_DIR from there.
canonical() {
  ( cd "$1" 2>/dev/null && pwd -P ) || printf '%s\n' "$1"
}

src="$(canonical "${src}")"
if [ -d "${out_dir}" ]; then
  out_dir="$(canonical "${out_dir}")"
fi

"${mode//-/_}" "${src}" "${out_dir}"
