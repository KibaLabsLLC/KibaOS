#!/bin/bash
# Build KibaOS packages and publish them into a local pacman repository.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="${REPO_DIR:-${REPO_ROOT}/private-repo}"
REPO_NAME="${REPO_NAME:-kibaos-core}"
DEFAULT_PACKAGES=(
  "kibaos-account-helper"
  "kibaos-system-helper"
  "shill-nm-adapter"
  "kibaos-power"
  "kibaos-hardware"
  "kibaos-host-bridge"
  "chromiumos-ash"
  "kibaos-login"
  "kibaos-greeter"
  "kibaos-boot-theme"
  "kibaos-kai"
  "kibaos-android"
  "kibaos-atlas"
  "helium-browser-bin"
  "kibaos-webapp-shortcuts"
  "kibad"
  "kibaosfs"
  "kibaos"
  "kibaos-full"
)
# These packages are copied into REPO_DIR rather than built by the loop below.
# chromiumos-ash needs a Chromium tree and kibaosfs a Cargo workspace; the
# SELinux packages are built by ci/build-hardening-packages.sh.
# They are still part of the set the ISO requires, so the build loop below uses
# the union of the normal and prebuilt lists instead of silently omitting them.
DEFAULT_PREBUILT_PACKAGES=(
  "chromiumos-ash"
  "kibaosfs"
  "libsepol"
  "libselinux"
  "libsemanage"
  "policycoreutils"
  "checkpolicy"
  "semodule-utils"
  "selinux-refpolicy-arch"
  "kibaos-selinux"
)
DEFAULT_NODEPS_PACKAGES=(
  "kibaos-account-helper"
  "kibaos-system-helper"
  "shill-nm-adapter"
  "kibaos-power"
  "kibaos-hardware"
  "kibaos-host-bridge"
  "kibaos-login"
  "kibaos-greeter"
  "kibaos-boot-theme"
  "kibaos-kai"
  "kibaos-android"
  "kibaos-atlas"
  "helium-browser-bin"
  "kibaos-webapp-shortcuts"
  "kibaos"
  "kibaos-full"
)

if [[ -n "${KIBAOS_PACKAGES:-}" ]]; then
  read -r -a PACKAGES <<<"${KIBAOS_PACKAGES}"
  packages_were_named=1
else
  PACKAGES=("${DEFAULT_PACKAGES[@]}")
  packages_were_named=0
fi
if [[ -n "${KIBAOS_PREBUILT_PACKAGES:-}" ]]; then
  read -r -a PREBUILT_PACKAGES <<<"${KIBAOS_PREBUILT_PACKAGES}"
else
  PREBUILT_PACKAGES=("${DEFAULT_PREBUILT_PACKAGES[@]}")
fi
if [[ -n "${KIBAOS_NODEPS_PACKAGES:-}" ]]; then
  read -r -a NODEPS_PACKAGES <<<"${KIBAOS_NODEPS_PACKAGES}"
else
  NODEPS_PACKAGES=("${DEFAULT_NODEPS_PACKAGES[@]}")
fi
# Constrained builders may list package directories whose sandboxed checks
# cannot run in their build root; normal builds leave this empty.
if [[ -n "${KIBAOS_NOCHECK_PACKAGES:-}" ]]; then
  read -r -a NOCHECK_PACKAGES <<<"${KIBAOS_NOCHECK_PACKAGES}"
else
  NOCHECK_PACKAGES=()
fi

read -r -a makepkg_flags <<<"${MAKEPKG_FLAGS:---force --syncdeps --noconfirm --clean}"

# The set a repository has to contain is the one the ISO installs, named once in
# installer/expected-packages.txt. It is read here rather than kept in a second
# list, because two lists is how the repository came to hold 17 of 18 packages
# while every script that read one of the lists was satisfied.
repo_set_members() {
  local -a expected=()
  local name
  mapfile -t expected < <(
    sed -E '/^[[:space:]]*(#|$)/d; s/[[:space:]]+$//' \
      "${REPO_ROOT}/installer/expected-packages.txt"
  )
  (( ${#expected[@]} > 0 )) || {
    echo "The expected package list is empty" >&2
    exit 1
  }
  printf '%s\n' "${expected[@]}"
}

# Names of the packages REPO_DIR actually holds, newest file per name, so a
# repository with two versions of one package counts once.
repo_set_present() {
  local package_file
  find "${REPO_DIR}" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' \
    -print0 |
    while IFS= read -r -d '' package_file; do
      pacman -Qp "${package_file}" | cut -d' ' -f1
    done | sort -u
}

# Fail when the repository is not the set the ISO requires, and name what is
# missing and what does not belong: the ISO's own error says "repository package
# names do not match the release set", which is true and does not say which.
verify_repo_set() {
  local -a expected=() present=() missing=() extra=()
  local name
  mapfile -t expected < <(repo_set_members)
  mapfile -t present < <(repo_set_present | sed '/^$/d')
  (( ${#present[@]} > 0 )) || {
    echo "No package files found in ${REPO_DIR}" >&2
    exit 1
  }
  for name in "${expected[@]}"; do
    printf '%s\n' "${present[@]}" | grep -Fxq "${name}" || missing+=("${name}")
  done
  for name in "${present[@]}"; do
    printf '%s\n' "${expected[@]}" | grep -Fxq "${name}" || extra+=("${name}")
  done
  if (( ${#missing[@]} || ${#extra[@]} )); then
    echo "The repository is not the package set the ISO installs:" >&2
    (( ${#missing[@]} )) && printf '  missing: %s\n' "${missing[@]}" >&2
    (( ${#extra[@]} )) && printf '  not in the expected set: %s\n' "${extra[@]}" >&2
    echo "Copy a prebuilt package in (KIBAOS_PREBUILT_PACKAGES), or build it, before an ISO is assembled from this repository." >&2
    exit 1
  fi
  echo "Repository set verified: ${#present[@]} packages, exactly installer/expected-packages.txt"
}

# The declared set, printed for ci/tests/private-repo-set-test.sh. It reads the
# script rather than a copy of these arrays, so the test cannot drift from them.
if [[ "${1:-}" == --print-packages ]]; then
  printf '%s\n' "${PACKAGES[@]}" "${PREBUILT_PACKAGES[@]}" | sort -u
  exit 0
fi

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

build_package() {
  local pkgdir="$1"
  local flags=("${makepkg_flags[@]}")
  local build_root="${KIBAOS_BUILD_ROOT:-${REPO_ROOT}/.build}"
  local package_build_dir="${build_root}/${pkgdir}"
  local package_source_dir="${build_root}/sources/${pkgdir}"
  local package_log_dir="${build_root}/logs/${pkgdir}"

  if is_nodeps_package "${pkgdir}"; then
    flags=()
    for flag in "${makepkg_flags[@]}"; do
      if [[ "${flag}" != "--syncdeps" && "${flag}" != "-s" ]]; then
        flags+=("${flag}")
      fi
    done
    if ! has_flag "--nodeps" "${flags[@]}"; then
      flags+=("--nodeps")
    fi
  fi
  if is_nocheck_package "${pkgdir}" && ! has_flag "--nocheck" "${flags[@]}"; then
    flags+=("--nocheck")
  fi

  echo "==> Building ${pkgdir}"
  mkdir -p "${package_build_dir}" "${package_source_dir}" "${package_log_dir}"
  (
    cd "${REPO_ROOT}/${pkgdir}"
    BUILDDIR="${package_build_dir}" \
      SRCDEST="${package_source_dir}" LOGDEST="${package_log_dir}" \
      PKGDEST="${REPO_DIR}" PKGEXT="${PKGEXT:-.pkg.tar.zst}" \
      makepkg "${flags[@]}"
  )
}

has_flag() {
  local needle="$1"
  shift
  local flag
  for flag in "$@"; do
    [[ "${flag}" == "${needle}" ]] && return 0
  done
  return 1
}

is_nodeps_package() {
  local pkgdir="$1"
  local nodeps_pkg
  for nodeps_pkg in "${NODEPS_PACKAGES[@]}"; do
    [[ "${pkgdir}" == "${nodeps_pkg}" ]] && return 0
  done
  return 1
}

is_nocheck_package() {
  local pkgdir="$1"
  local nocheck_pkg
  for nocheck_pkg in "${NOCHECK_PACKAGES[@]}"; do
    [[ "${pkgdir}" == "${nocheck_pkg}" ]] && return 0
  done
  return 1
}

is_prebuilt_package() {
  local pkgdir="$1"
  local prebuilt_pkg
  for prebuilt_pkg in "${PREBUILT_PACKAGES[@]}"; do
    [[ "${pkgdir}" == "${prebuilt_pkg}" ]] && return 0
  done
  return 1
}

# Whether REPO_DIR already holds a package with this directory's name.
repo_has_package() {
  local name="$1"
  repo_set_present | grep -Fxq "${name}"
}

need makepkg
need pacman
need repo-add
need vercmp
if [[ -n "${GPGKEY:-}" ]]; then
  need gpg
fi

mkdir -p "${REPO_DIR}"

BUILD_PACKAGES=()
declare -A build_seen=()
for pkgdir in "${PACKAGES[@]}" "${PREBUILT_PACKAGES[@]}"; do
  [[ -n ${build_seen[$pkgdir]:-} ]] && continue
  build_seen[$pkgdir]=1
  BUILD_PACKAGES+=("$pkgdir")
done
for pkgdir in "${BUILD_PACKAGES[@]}"; do
  # A package whose sources are not in this tree arrives built: copying it in
  # is the step, and a missing one is named here rather than discovered by the
  # ISO hours later as "the repository names do not match the release set".
  if is_prebuilt_package "${pkgdir}" && repo_has_package "${pkgdir}"; then
    echo "==> Using the prebuilt ${pkgdir} already in ${REPO_DIR}"
    continue
  fi
  if is_prebuilt_package "${pkgdir}"; then
    echo "Missing the prebuilt ${pkgdir} in ${REPO_DIR}: chromiumos-ash comes from ci/build-current-chromiumos-ash-package.sh and kibaosfs from ci/build-kibaosfs-package.sh; copy the package in, or name it with KIBAOS_PREBUILT_PACKAGES." >&2
    exit 1
  fi
  build_package "${pkgdir}"
done

mapfile -t all_package_files < <(find "${REPO_DIR}" -maxdepth 1 \
  -name '*.pkg.tar.*' ! -name '*.sig' -type f | sort)
declare -A latest_package_files=()
declare -A latest_package_versions=()
for package_file in "${all_package_files[@]}"; do
  read -r package_name package_version < <(pacman -Qp "${package_file}")
  if [[ -z "${latest_package_files[${package_name}]:-}" ]] ||
      [[ "$(vercmp "${package_version}" \
        "${latest_package_versions[${package_name}]}")" -gt 0 ]]; then
    latest_package_files["${package_name}"]="${package_file}"
    latest_package_versions["${package_name}"]="${package_version}"
  fi
done
mapfile -t package_files < <(
  for package_name in "${!latest_package_files[@]}"; do
    printf '%s\n' "${latest_package_files[${package_name}]}"
  done | sort
)
if [[ "${#package_files[@]}" -eq 0 ]]; then
  echo "No package files found in ${REPO_DIR}" >&2
  exit 1
fi

if [[ -n "${GPGKEY:-}" ]]; then
  if [[ "${KIBAOS_SIGN_PACKAGES:-1}" = "1" ]]; then
    for package_file in "${package_files[@]}"; do
      gpg --batch --yes --detach-sign --local-user "${GPGKEY}" \
        "${package_file}"
    done
  fi
  repo-add --sign --key "${GPGKEY}" "${REPO_DIR}/${REPO_NAME}.db.tar.gz" "${package_files[@]}"
else
  repo-add "${REPO_DIR}/${REPO_NAME}.db.tar.gz" "${package_files[@]}"
fi

echo "Repository ready: ${REPO_DIR}/${REPO_NAME}.db.tar.gz"

# Whether this run produces the repository the ISO installs. A run that names
# its own package list is a subset (the package job names the 14 it can build),
# and the whole set is not what it is making. The default run is the release
# shape, and there the set is the contract installer/build-iso.sh checks.
verify_set="${KIBAOS_VERIFY_REPO_SET:-}"
if [[ -z "${verify_set}" ]]; then
  if (( packages_were_named )); then
    verify_set=0
  else
    verify_set=1
  fi
fi
if [[ "${verify_set}" = "1" ]]; then
  verify_repo_set
fi
