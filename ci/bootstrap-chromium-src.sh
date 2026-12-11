#!/bin/bash
# Bootstrap the pinned Project Lumen source for KibaOS Arch CI.
#
# The revision is pins/chromium.sha, the same file the cache key and the
# release identity check read. Following the branch HEAD instead made every
# dispatch fetch a different tree, force it over the last one and compile it
# all again.
#
# ci/resolve-deps.py:
#   Resolves DEPS git dependencies (and cipd, if available) and runs
#   Chromium build hooks. No gclient involved.
#
# Source:
#   ${TARGET}/src
#
# Compatible with:
#   ci/verify-patch-series.sh
#   ci/build-chromeos-ash.sh
#   CHROME_SRC=${TARGET}/src

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Optional: only used for cipd / vpython3 if hooks need them.
DEPOT_TOOLS="${KIBAOS_DEPOT_TOOLS:-}"

LUMEN_REPO="${KIBAOS_LUMEN_REPOSITORY:-https://github.com/KibaLabsLLC/Lumen.git}"
LUMEN_BRANCH="${KIBAOS_LUMEN_BRANCH:-main}"

TARGET="${KIBAOS_BOOTSTRAP_TARGET:-/mnt/build/kibaos-work/lumen-bootstrap}"
SRC_DIR="${TARGET}/src"
# Written after a bootstrap that finished its dependency sync, so a restored
# checkout can be used as it stands instead of being fetched and synced again.
WARM_MARKER="${TARGET}/.kibaos-bootstrap-revision"

JOBS="${KIBAOS_BOOTSTRAP_JOBS:-8}"
LEAN_SYNC="${KIBAOS_LEAN_SYNC:-1}"
SYSTEM_TOOLS="${KIBAOS_SYSTEM_TOOLS:-1}"

mode="plan"
verify_series=0
apply_series=0
skip_hooks=0

usage() {
  cat <<'EOF'
Usage: ci/bootstrap-chromium-src.sh [options]

Bootstraps the pinned Project Lumen source for KibaOS CI.

Git fetches the pinned revision (pins/chromium.sha), or the configured
branch HEAD when there is no pin, and checks it out.
ci/resolve-deps.py processes Lumen's DEPS file and executes build hooks.

Options:
  --target DIR     Checkout parent directory (holds src/).
  --run            Actually perform the bootstrap.
  --skip-hooks     Fetch dependencies but do not run DEPS hooks.
  --verify-series  Verify patches/SERIES against the fresh checkout.
  --apply-series   Apply patches/SERIES directly into the checkout.
  -h, --help       Show this help.

Environment:
  KIBAOS_DEPOT_TOOLS=/path/to/depot_tools   (optional; for cipd/vpython3)
  KIBAOS_LUMEN_REPOSITORY=https://github.com/KibaLabsLLC/Lumen.git
  KIBAOS_LUMEN_BRANCH=main
  KIBAOS_LUMEN_REVISION=<sha>   (default: pins/chromium.sha)
  KIBAOS_BOOTSTRAP_TARGET=/mnt/build/kibaos-work/lumen-bootstrap
  KIBAOS_BOOTSTRAP_JOBS=8
  KIBAOS_LEAN_SYNC=1
  KIBAOS_SYSTEM_TOOLS=1

KIBAOS_LEAN_SYNC:
  1 = Skip optional dependencies when supported by DEPS.
  0 = Perform a full dependency sync.

KIBAOS_SYSTEM_TOOLS:
  1 = Use pacman's gn and ninja instead of the copies Chromium's DEPS
      downloads (ci/system-tools.sh); the clang toolchain stays Chromium's.
  0 = Download and use Chromium's toolchains.

The revision is pins/chromium.sha. Only a tree without that file follows
the branch HEAD, and KIBAOS_LUMEN_REVISION overrides both.

A checkout that is already at that revision and finished its dependency sync
is reused: it is not fetched, checked out or synced again.

Pruning must happen after the patch series is applied, as required
by the KibaOS package build.
EOF
}

need_value() {
  if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
    echo "Option $1 needs a value." >&2
    usage >&2
    exit 2
  fi
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --target)
      need_value "$@"
      TARGET="$2"
      SRC_DIR="${TARGET}/src"
      shift 2
      ;;
    --run)
      mode="run"
      shift
      ;;
    --skip-hooks)
      skip_hooks=1
      shift
      ;;
    --verify-series)
      verify_series=1
      shift
      ;;
    --apply-series)
      apply_series=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# Validate configuration.
[[ "${JOBS}" =~ ^[1-9][0-9]*$ ]] || {
  echo "KIBAOS_BOOTSTRAP_JOBS must be a positive integer: ${JOBS}" >&2
  exit 2
}

[[ "${LEAN_SYNC}" == "0" || "${LEAN_SYNC}" == "1" ]] || {
  echo "KIBAOS_LEAN_SYNC must be 0 or 1: ${LEAN_SYNC}" >&2
  exit 2
}

command -v git >/dev/null 2>&1 || {
  echo "git is required." >&2
  exit 2
}

command -v python3 >/dev/null 2>&1 || {
  echo "python3 is required." >&2
  exit 2
}

RESOLVER="${SCRIPT_DIR}/resolve-deps.py"
[[ -f "${RESOLVER}" ]] || {
  echo "Missing ${RESOLVER}." >&2
  exit 2
}

# The pin decides what to fetch, as pins/README.md says it does.
PIN_FILE="${REPO_ROOT}/pins/chromium.sha"
PINNED_REVISION="${KIBAOS_LUMEN_REVISION:-}"
if [[ -z "${PINNED_REVISION}" && -r "${PIN_FILE}" ]]; then
  PINNED_REVISION="$(tr -d '[:space:]' <"${PIN_FILE}")"
fi
if [[ -n "${PINNED_REVISION}" && ! "${PINNED_REVISION}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Error: the Lumen pin is not a 40 character git revision: ${PINNED_REVISION}" >&2
  exit 2
fi

# Resolve the latest commit on the Lumen branch.
resolve_lumen_revision() {
  local revision

  revision="$(
    git ls-remote "${LUMEN_REPO}" "refs/heads/${LUMEN_BRANCH}" |
      awk 'NR == 1 { print $1 }'
  )"

  [[ "${revision}" =~ ^[0-9a-fA-F]{40}$ ]] || {
    echo "Could not resolve Lumen branch: ${LUMEN_BRANCH}" >&2
    return 1
  }

  printf '%s\n' "${revision}"
}

# The pin can leave the remote: Lumen's branch was rewritten around one, and
# the fetch then fails with "not our ref" before the build starts. Keep the
# build running by following the branch HEAD, and say what happened so the pin
# can be bumped. A checkout that already carries the commit needs no fetch.
# Updates REVISION when it falls back.
fetch_lumen_revision() {
  local revision="$1"

  if git -C "${SRC_DIR}" cat-file -e "${revision}^{commit}" 2>/dev/null; then
    return 0
  fi

  if git -C "${SRC_DIR}" fetch --depth=1 origin "${revision}"; then
    return 0
  fi

  [[ -n "${PINNED_REVISION}" ]] || return 1

  echo "warning: ${LUMEN_REPO} does not serve the pinned revision ${revision}" >&2
  echo "warning: following ${LUMEN_BRANCH} instead; bump pins/chromium.sha" >&2

  REVISION="$(resolve_lumen_revision)"

  echo "==> Falling back to Lumen ${LUMEN_BRANCH} at ${REVISION}" >&2

  git -C "${SRC_DIR}" fetch --depth=1 origin "${REVISION}"
}

# Optional Chromium DEPS variables.
LEAN_VARS=(
  checkout_telemetry_dependencies
  checkout_pgo_profiles
  checkout_nacl
  checkout_android
)

# CIPD dep path prefixes to skip entirely in lean mode.
# ANGLE restricted traces require CIPD auth and are not needed for the build.
LEAN_SKIP_DEP_PATHS=(
  "src/third_party/angle/src/tests/restricted_traces"
)

resolver_args=()

# Skip any hook that invokes chromite/bin/cros (not present for linux builds).
resolver_args+=(--skip-hook-action "chromite/bin/cros")

# Skip any hook whose action directly references the chrome/ directory, and
# skip named hooks known to scan the chrome/ tree (Lumen is a shell delegate;
# src/chrome does not exist in this build).
resolver_args+=(--skip-hook-action "chrome/")
resolver_args+=(--skip-hook-name "Generate location tags for tests")

if [[ "${LEAN_SYNC}" == "1" ]]; then
  for var in "${LEAN_VARS[@]}"; do
    resolver_args+=(--var "${var}=False")
  done
  for skip_path in "${LEAN_SKIP_DEP_PATHS[@]}"; do
    resolver_args+=(--skip-dep-path "${skip_path}")
  done
  lean_note="skipping ${LEAN_VARS[*]}"
else
  lean_note="full dependency sync"
fi

echo "Project Lumen bootstrap plan:"
echo "  repository:  ${LUMEN_REPO}"
echo "  branch:      ${LUMEN_BRANCH}"
echo "  resolver:    ${RESOLVER}"
echo "  target:      ${TARGET}"
echo "  source:      ${SRC_DIR}"
echo "  jobs:        ${JOBS}"
echo "  lean sync:   ${lean_note}"
if [[ "${SYSTEM_TOOLS}" == "1" ]]; then
  echo "  tools:       pacman packages where the build root has them"
else
  echo "  tools:       Chromium's downloaded toolchains"
fi
if [[ -n "${PINNED_REVISION}" ]]; then
  echo "  revision:    ${PINNED_REVISION} (pinned)"
else
  echo "  revision:    latest branch HEAD (no pin)"
fi
echo
echo "  steps:"
echo "    1. Resolve latest Lumen commit using Git"
echo "    2. Fetch and check out Lumen"
echo "    3. Resolve DEPS and fetch dependencies (resolve-deps.py)"
if [[ "${skip_hooks}" == "1" ]]; then
  echo "    4. Run DEPS hooks (skipped)"
else
  echo "    4. Run DEPS hooks"
fi

step=5

if [[ "${verify_series}" == "1" ]]; then
  echo "    ${step}. Verify patches/SERIES"
  step=$((step + 1))
fi

if [[ "${apply_series}" == "1" ]]; then
  echo "    ${step}. Apply patches/SERIES"
fi

if [[ "${mode}" != "run" ]]; then
  echo
  echo "Dry run only. Re-run with --run to execute."
  exit 0
fi

# Environment.
if [[ -n "${DEPOT_TOOLS}" && -d "${DEPOT_TOOLS}" ]]; then
  export PATH="${DEPOT_TOOLS}:${PATH}"
fi
export DEPOT_TOOLS_UPDATE=0
export GIT_LFS_SKIP_SMUDGE=1

mkdir -p "${TARGET}"

if [[ -n "${PINNED_REVISION}" ]]; then
  REVISION="${PINNED_REVISION}"

  echo "==> Pinned Lumen commit: ${REVISION}"
else
  # Resolve the branch HEAD immediately before fetching.
  echo "==> Resolving latest Project Lumen commit"

  REVISION="$(resolve_lumen_revision)"

  echo "==> Latest Lumen commit: ${REVISION}"
fi

# A restored checkout at this revision that finished its dependency sync is
# the tree the last run compiled. Fetching it, forcing it over the checkout
# and syncing DEPS again moved the tree under the compile, gave every file it
# rewrote a new timestamp, and started the build from the first object.
if [[ "${apply_series}" == "0" ]] &&
   [[ -r "${WARM_MARKER}" ]] &&
   [[ "$(cat "${WARM_MARKER}" 2>/dev/null)" == "${REVISION}" ]] &&
   [[ "$(git -C "${SRC_DIR}" rev-parse HEAD 2>/dev/null)" == "${REVISION}" ]]; then
  echo "==> Warm checkout already at ${REVISION}; skipping the fetch and DEPS sync"
  exit 0
fi

# Fetch Lumen using Git.
if [[ "$(git -C "${SRC_DIR}" rev-parse HEAD 2>/dev/null)" == "${REVISION}" ]]; then
  echo "==> Lumen checkout already at ${REVISION}"
elif [[ -d "${SRC_DIR}/.git" ]]; then
  echo "==> Updating existing Lumen checkout"

  git -C "${SRC_DIR}" remote set-url origin "${LUMEN_REPO}"
  fetch_lumen_revision "${REVISION}" || {
    echo "Error: could not fetch ${REVISION} from ${LUMEN_REPO}." >&2
    exit 1
  }
else
  if [[ -d "${SRC_DIR}" ]] &&
     [[ -n "$(find "${SRC_DIR}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    echo "Error: ${SRC_DIR} exists but is not a Git checkout." >&2
    echo "Move or remove it before bootstrapping." >&2
    exit 2
  fi

  echo "==> Initializing Lumen Git checkout"

  mkdir -p "${SRC_DIR}"
  git -C "${SRC_DIR}" init
  git -C "${SRC_DIR}" remote add origin "${LUMEN_REPO}"
  fetch_lumen_revision "${REVISION}" || {
    echo "Error: could not fetch ${REVISION} from ${LUMEN_REPO}." >&2
    exit 1
  }
fi

if [[ "$(git -C "${SRC_DIR}" rev-parse HEAD 2>/dev/null)" != "${REVISION}" ]]; then
  echo "==> Checking out Lumen source at ${REVISION}"

  git -C "${SRC_DIR}" checkout --detach --force FETCH_HEAD
fi

ACTUAL_REVISION="$(git -C "${SRC_DIR}" rev-parse HEAD)"

if [[ "${ACTUAL_REVISION}" != "${REVISION}" ]]; then
  echo "Error: Lumen checkout does not match fetched revision." >&2
  exit 1
fi

if [[ ! -f "${SRC_DIR}/DEPS" ]]; then
  echo "Error: Lumen has no DEPS file." >&2
  echo "Cannot resolve dependencies." >&2
  exit 1
fi

echo "==> Lumen checked out at ${ACTUAL_REVISION}"

# Use the build root's own GN, Ninja and Clang instead of the prebuilt copies
# Chromium's DEPS downloads. The helper links them into the checkout and names
# the DEPS entries to leave out; it falls back to the downloads, one tool at a
# time, when the packages are not there.
if [[ "${SYSTEM_TOOLS}" == "1" ]]; then
  echo "==> Preferring Arch packages for build tools"

  SYSTEM_TOOLS_SCRIPT="${SCRIPT_DIR}/system-tools.sh"

  if [[ -x "${SYSTEM_TOOLS_SCRIPT}" ]]; then
    "${SYSTEM_TOOLS_SCRIPT}" --link "${SRC_DIR}" ||
      echo "warning: system tool setup failed; Chromium's downloads stay in use" >&2

    while IFS= read -r resolver_arg; do
      resolver_args+=("${resolver_arg}")
    done < <("${SYSTEM_TOOLS_SCRIPT}" --resolver-args "${SRC_DIR}")
  else
    echo "warning: ${SYSTEM_TOOLS_SCRIPT} is missing; Chromium's toolchains stay in use" >&2
  fi
fi

# Warn about lean-sync variables this DEPS revision does not define.
check_lean_vars() {
  local deps="${SRC_DIR}/DEPS"
  local var

  [[ "${LEAN_SYNC}" == "1" && -r "${deps}" ]] || return 0

  for var in "${LEAN_VARS[@]}"; do
    if ! grep -q "${var}" "${deps}"; then
      echo "warning: ${var} is not in this revision's DEPS; it has no effect" >&2
    fi
  done
}

check_lean_vars

# Resolve DEPS, fetch dependencies, write gclient_args.gni, run hooks.
echo "==> Syncing Lumen dependencies"

resolver_cmd=(python3 "${RESOLVER}" --root "${TARGET}" --jobs "${JOBS}")
if [[ "${skip_hooks}" == "1" ]]; then
  resolver_cmd+=(--skip-hooks)
fi
resolver_cmd+=("${resolver_args[@]}")

"${resolver_cmd[@]}"

# Ensure the Lumen source was not changed by dependency synchronization.
FINAL_REVISION="$(git -C "${SRC_DIR}" rev-parse HEAD)"

if [[ "${FINAL_REVISION}" != "${REVISION}" ]]; then
  echo "Error: Lumen source revision changed during dependency sync." >&2
  echo "Expected: ${REVISION}" >&2
  echo "Actual:   ${FINAL_REVISION}" >&2
  exit 1
fi

echo "==> Dependencies and hooks completed"

# Verify patches against the fetched source.
if [[ "${verify_series}" == "1" ]]; then
  echo "==> Verifying patch series"

  CHROME_SRC="${SRC_DIR}" \
    "${SCRIPT_DIR}/verify-patch-series.sh"
fi

# Apply patches directly to the source.
if [[ "${apply_series}" == "1" ]]; then
  echo "==> Applying patch series"

  while IFS= read -r patch_name; do
    [[ -z "${patch_name}" || "${patch_name}" == \#* ]] && continue

    patch_file="${REPO_ROOT}/patches/${patch_name}"

    if [[ ! -f "${patch_file}" ]]; then
      echo "Missing patch: ${patch_file}" >&2
      exit 1
    fi

    if ! git -C "${SRC_DIR}" apply --check --whitespace=error-all "${patch_file}"; then
      echo "  skipping ${patch_name}: it does not apply to this tree" >&2
      continue
    fi

    echo "  applying ${patch_name}"

    git -C "${SRC_DIR}" apply --whitespace=error-all "${patch_file}"
  done < "${REPO_ROOT}/patches/SERIES"

  echo "==> Patch series applied"
fi

printf '%s\n' "${REVISION}" >"${WARM_MARKER}"

echo
echo "========================================"
echo " Project Lumen bootstrap complete"
echo "========================================"
echo " Source:   ${SRC_DIR}"
echo " Revision: ${FINAL_REVISION}"
echo
echo "Use with:"
echo "  CHROME_SRC=${SRC_DIR}"
