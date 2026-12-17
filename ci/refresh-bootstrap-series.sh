#!/bin/bash
# Refresh a warm pinned Lumen checkout to the current KibaOS patch series.
#
# A patch that no longer applies is skipped only when patches/STATUS records it
# as carried or obsolete, and the run fails on one that has no decision, so this
# cannot quietly refresh a tree to a series it does not match.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHROME_SRC="${CHROME_SRC:-/mnt/build/kibaos-work/chromium-bootstrap/src}"
REVISION="${KIBAOS_CHROMIUM_REVISION:-}"
WORKDIR="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work}"
VERIFY_DIR="${WORKDIR}/bootstrap-series-refresh.$$"
PATHS_FILE="${VERIFY_DIR}.paths"
APPLIED_PATHS_FILE="${VERIFY_DIR}.applied-paths"
check_only=0

case "${1:-}" in
  --check)
    check_only=1
    shift
    ;;
  "")
    ;;
  *)
    echo "Usage: $0 [--check]" >&2
    exit 2
    ;;
esac
[[ "$#" -eq 0 ]] || {
  echo "Usage: $0 [--check]" >&2
  exit 2
}

cleanup() {
  git -C "${CHROME_SRC}" worktree remove --force "${VERIFY_DIR}" \
    >/dev/null 2>&1 || true
  rm -f "${PATHS_FILE}" "${APPLIED_PATHS_FILE}"
}
trap cleanup EXIT

if [[ ! -e "${CHROME_SRC}/.git" ]]; then
  echo "Pinned Chromium checkout not found: ${CHROME_SRC}" >&2
  exit 2
fi

if [[ -z "${REVISION}" ]]; then
  REVISION="$(git -C "${CHROME_SRC}" rev-parse HEAD)"
fi

owner_uid="$(stat -c '%u' "${CHROME_SRC}")"
if [[ "$(id -u)" != "${owner_uid}" ]]; then
  echo "Run as the checkout owner (uid ${owner_uid}); current uid is $(id -u)." >&2
  exit 2
fi

mkdir -p "${WORKDIR}" || {
  echo "Work directory is not writable: ${WORKDIR}" >&2
  exit 2
}
if [[ ! -w "${WORKDIR}" ]]; then
  echo "Work directory is not writable: ${WORKDIR}" >&2
  exit 2
fi

actual_revision="$(git -C "${CHROME_SRC}" rev-parse HEAD)"
if [[ "${actual_revision}" != "${REVISION}" ]]; then
  echo "Pinned checkout is at ${actual_revision}, expected ${REVISION}." >&2
  exit 1
fi

echo "==> Creating clean series reference at ${REVISION}"
while IFS= read -r patch_name; do
  [[ -z "${patch_name}" || "${patch_name}" == \#* ]] && continue
  awk '/^\+\+\+ b\// {sub(/^\+\+\+ b\//, ""); print}' \
    "${REPO_ROOT}/patches/${patch_name}"
done < "${REPO_ROOT}/patches/SERIES" | sort -u > "${PATHS_FILE}"

if [[ ! -s "${PATHS_FILE}" ]]; then
  echo "Patch series owns no files." >&2
  exit 1
fi

git -C "${CHROME_SRC}" worktree add --detach --no-checkout \
  "${VERIFY_DIR}" "${REVISION}" >/dev/null
git -C "${VERIFY_DIR}" sparse-checkout init --no-cone
git -C "${VERIFY_DIR}" sparse-checkout set --no-cone --stdin \
  < "${PATHS_FILE}"
git -C "${VERIFY_DIR}" checkout --detach "${REVISION}" >/dev/null

# A patch whose context has moved with the tree is skipped rather than
# stopping the refresh, and the files it owns are left out of the set below:
# in the reference worktree they still hold the tree's own content, and
# copying that over the checkout would undo whatever the tree already says.
#
# A skip is only allowed when patches/STATUS says the pinned tree already
# carries the change or the file it edits is gone. A patch that has stopped
# applying with no decision recorded is the drift ci/verify-patch-series.sh
# fails on, and this exits on it before it copies anything over the tree.
declare -A status_of=()
status_file="${REPO_ROOT}/patches/STATUS"
if [[ -r "${status_file}" ]]; then
  while IFS=$'\t' read -r state name evidence; do
    [[ -z "${state}" || "${state}" == \#* ]] && continue
    case "${state}" in
      carried|obsolete) status_of["${name}"]="${state}" ;;
      *)
        echo "Unknown status '${state}' in ${status_file}" >&2
        exit 2
        ;;
    esac
  done <"${status_file}"
fi

: >"${APPLIED_PATHS_FILE}"
skipped=0
drift=0
drift_patches=()
while IFS= read -r patch_name; do
  [[ -z "${patch_name}" || "${patch_name}" == \#* ]] && continue
  if ! git -C "${VERIFY_DIR}" apply --check --whitespace=error-all \
      "${REPO_ROOT}/patches/${patch_name}"; then
    if [[ -n "${status_of[${patch_name}]:-}" ]]; then
      echo "  ${patch_name} is ${status_of[${patch_name}]}; it owns no file to refresh" >&2
      skipped=$((skipped + 1))
      continue
    fi
    echo "  ${patch_name} does not apply to ${REVISION:0:12} and patches/STATUS says nothing about it" >&2
    drift_patches+=("${patch_name}")
    drift=$((drift + 1))
    continue
  fi
  echo "  applying ${patch_name}"
  git -C "${VERIFY_DIR}" apply --whitespace=error-all \
    "${REPO_ROOT}/patches/${patch_name}"
  awk '/^\+\+\+ b\// {sub(/^\+\+\+ b\//, ""); print}' \
    "${REPO_ROOT}/patches/${patch_name}" >>"${APPLIED_PATHS_FILE}"
done < "${REPO_ROOT}/patches/SERIES"
sort -u -o "${APPLIED_PATHS_FILE}" "${APPLIED_PATHS_FILE}"
if (( skipped > 0 )); then
  echo "  ${skipped} patch(es) recorded as carried or obsolete; their files keep the tree's content" >&2
fi
if (( drift > 0 )); then
  echo "Patch(es) that no longer apply and have no decision in ${status_file}:" >&2
  printf '  %s\n' "${drift_patches[@]}" >&2
  echo "Refusing to refresh a tree to a series that is not decided." >&2
  exit 1
fi

if [[ "${check_only}" == 1 ]]; then
  echo "==> Checking $(wc -l < "${APPLIED_PATHS_FILE}") patch-owned files"
else
  echo "==> Refreshing $(wc -l < "${APPLIED_PATHS_FILE}") patch-owned files"
fi
refreshed=0
mismatches=0
while IFS= read -r path; do
  if [[ ! -e "${CHROME_SRC}/${path}" ]] ||
      ! cmp -s "${VERIFY_DIR}/${path}" "${CHROME_SRC}/${path}"; then
    if [[ "${check_only}" == 1 ]]; then
      echo "Bootstrap source mismatch: ${path}" >&2
      mismatches=$((mismatches + 1))
      continue
    fi
    mkdir -p "${CHROME_SRC}/$(dirname "${path}")"
    cp -a "${VERIFY_DIR}/${path}" "${CHROME_SRC}/${path}"
    refreshed=$((refreshed + 1))
  fi
done < "${APPLIED_PATHS_FILE}"
if [[ "${check_only}" == 1 ]]; then
  if (( mismatches > 0 )); then
    echo "Bootstrap source mismatch count: ${mismatches}" >&2
    exit 1
  fi
  echo "Bootstrap source matches the current series: ${CHROME_SRC}"
  exit 0
fi
echo "==> Updated ${refreshed} byte-different files"

mismatches=0
while IFS= read -r path; do
  if ! cmp -s "${VERIFY_DIR}/${path}" "${CHROME_SRC}/${path}"; then
    echo "Mismatch after refresh: ${path}" >&2
    mismatches=$((mismatches + 1))
  fi
done < "${APPLIED_PATHS_FILE}"

if (( mismatches > 0 )); then
  echo "Bootstrap refresh mismatch count: ${mismatches}" >&2
  exit 1
fi

echo "Bootstrap source matches the current series: ${CHROME_SRC}"
