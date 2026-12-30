#!/bin/bash
# Write a source/patch manifest for the current KibaOS build inputs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHROME_SRC="${CHROME_SRC:-${REPO_ROOT}/chromium_dev/src}"
WORKDIR="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work}"
OUTPUT="${KIBAOS_SOURCE_MANIFEST:-${WORKDIR}/source-manifest.md}"

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

need git
need sha256sum

install -d -m 755 "$(dirname "${OUTPUT}")"

{
  echo "# KibaOS Source Manifest"
  echo
  echo "- Generated UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "- KibaOS repository: https://github.com/KibaLabsLLC/KibaOS"
  if git -C "${REPO_ROOT}" rev-parse HEAD >/dev/null 2>&1; then
    echo "- KibaOS commit: $(git -C "${REPO_ROOT}" rev-parse HEAD)"
  else
    echo "- KibaOS commit: unavailable"
  fi
  echo "- Lumen source: local checkout (local path intentionally omitted)"
  if [[ -e "${CHROME_SRC}/.git" ]]; then
    echo "- Lumen revision: $(git -C "${CHROME_SRC}" rev-parse HEAD)"
    echo "- Lumen branch: $(git -C "${CHROME_SRC}" rev-parse --abbrev-ref HEAD)"
    echo
    echo "## Lumen Worktree Status"
    echo
    echo "- omitted from the public manifest; the build input is identified by the Lumen revision above"
  else
    echo "- Lumen revision: unavailable"
  fi

  echo
  echo "## Patch Series"
  echo
  while IFS= read -r patch_entry; do
    [[ -z "${patch_entry}" || "${patch_entry}" == \#* ]] && continue
    patch_path="${REPO_ROOT}/patches/${patch_entry}"
    if [[ ! -f "${patch_path}" ]]; then
      echo "- MISSING ${patch_entry}"
      continue
    fi
    patch_hash="$(sha256sum "${patch_path}" | awk '{print $1}')"
    echo "- ${patch_hash}  ${patch_entry}"
  done < "${REPO_ROOT}/patches/SERIES"

  echo
  echo "## Package Sources"
  echo
  package_dirs=(
    kibaos-account-helper
    kibaos-system-helper
    shill-nm-adapter
    kibaos-power
    kibaos-hardware
    kibaos-host-bridge
    chromiumos-ash
    kibaos-login
    kibaos-greeter
    kibaos-boot-theme
    kibaos-kai
    kibaos-android
    kibaos-atlas
    helium-browser-bin
    kibaos-webapp-shortcuts
    kibad
    kibaos
    kibaos-full
  )
  for package_dir in "${package_dirs[@]}"; do
    echo
    echo "### ${package_dir}"
    find "${REPO_ROOT}/${package_dir}" -maxdepth 3 -type f \
      -not -path '*/__pycache__/*' -not -name '*.pyc' | sort | while read -r source_file; do
      source_hash="$(sha256sum "${source_file}" | awk '{print $1}')"
      echo "- ${source_hash}  ${source_file#"${REPO_ROOT}/"}"
    done
  done

  echo
  echo "## CI Scripts"
  echo
  find "${REPO_ROOT}/ci" -maxdepth 1 -type f | sort | while read -r ci_file; do
    ci_hash="$(sha256sum "${ci_file}" | awk '{print $1}')"
    echo "- ${ci_hash}  ci/$(basename "${ci_file}")"
  done
} >"${OUTPUT}"

echo "Source manifest written: ${OUTPUT}"
