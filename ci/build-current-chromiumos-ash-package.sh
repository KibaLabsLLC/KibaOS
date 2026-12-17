#!/bin/bash
# Build chromiumos-ash from the pinned bootstrap checkout and current series.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHROME_SRC="${CHROME_SRC:-/mnt/build/kibaos-work/chromium-bootstrap/src}"
WORKDIR="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work/current-package}"
PACKAGE_SRC="${WORKDIR}/chromiumos-ash"

for command in rsync makepkg; do
  command -v "${command}" >/dev/null 2>&1 || {
    echo "Missing required command: ${command}" >&2
    exit 2
  }
done

if [[ "$(id -u)" != "$(stat -c '%u' "${CHROME_SRC}")" ]]; then
  echo "Run as the owner of ${CHROME_SRC}." >&2
  exit 2
fi

CHROME_SRC="${CHROME_SRC}" KIBAOS_WORKDIR="${WORKDIR}" \
  "${SCRIPT_DIR}/refresh-bootstrap-series.sh"

mkdir -p "${WORKDIR}" "${WORKDIR}/build" "${WORKDIR}/pkgdest" \
  "${WORKDIR}/srcdest" "${WORKDIR}/logdest"
rm -rf "${PACKAGE_SRC}"
rsync -a --exclude pkg --exclude src \
  "${REPO_ROOT}/chromiumos-ash/" "${PACKAGE_SRC}/"

export CHROME_SRC
# The PKGBUILD is rsynced away from ci/, so hand it the tool that puts the
# Files page into resources.pak and the path to the shill-nm-adapter source
# its fail-closed network guard checks.
export KIBAOS_FILES_PAK_TOOL="${REPO_ROOT}/ci/build-files-pak.sh"
export KIBAOS_CI_DIR="${REPO_ROOT}/ci"
export KIBAOS_SHILL_ADAPTER_DIR="${REPO_ROOT}/shill-nm-adapter"
export BUILDDIR="${WORKDIR}/build"
export PKGDEST="${WORKDIR}/pkgdest"
export SRCDEST="${WORKDIR}/srcdest"
export LOGDEST="${WORKDIR}/logdest"
export PATH="${CHROME_SRC}/buildtools/linux64:${CHROME_SRC}/third_party/ninja:${PATH}"

cd "${PACKAGE_SRC}"
makepkg --force --noconfirm --clean --nodeps

# The -debug package is written last and matches the same name pattern, so
# it sorts first by mtime; the package without debug is the one that ships
# the binaries (and the one whose file list has them).
package_file="$(find "${PKGDEST}" -maxdepth 1 -type f \
  -name 'chromiumos-ash-*.pkg.tar.*' ! -name 'chromiumos-ash-debug-*' ! -name '*.sig' -printf '%T@ %p\n' |
  sort -nr | head -1 | cut -d' ' -f2-)"
if [[ -z "${package_file}" ]]; then
  echo "Package build completed without an artifact in ${PKGDEST}." >&2
  exit 1
fi

if command -v pacman >/dev/null 2>&1; then
  pacman -Qip "${package_file}" >/dev/null
  pacman -Qlp "${package_file}" >/dev/null
fi

package_list="${WORKDIR}/package-files.txt"
bsdtar -tf "${package_file}" > "${package_list}"
for required_entry in \
    usr/bin/chromiumos-ash \
    usr/bin/chromiumos-ash-session \
    usr/bin/chromiumos-ash-session-child \
    usr/lib/chromiumos-ash/chrome \
    usr/lib/chromiumos-ash/chrome-sandbox \
    usr/lib/chromiumos-ash/kibaos-session-manager-shim.py; do
  if ! grep -Fxq "${required_entry}" "${package_list}"; then
    echo "Package is missing required entry: ${required_entry}" >&2
    exit 1
  fi
done

# The resources the desktop reads from beside the binary. package() copies them
# from //lumen:chrome's runtime_deps and warns when one is not there, so a
# package can ship every required entry above and still start with no text or
# images. Only the paks this build wrote are required: a tree that predates
# them builds without them, which main.cc logs and survives (Lumen links the
# ICU data into the binary, so icudtl.dat is not one of these).
out_dir="${KIBAOS_OUT_DIR:-${CHROME_SRC}/out/Ash}"
for built_pak in \
    resources.pak \
    chrome_100_percent.pak \
    locales/en-US.pak; do
  if [ ! -e "${out_dir}/${built_pak}" ]; then
    echo "note: ${out_dir}/${built_pak} was not built, so it is not required" >&2
    continue
  fi
  if ! grep -Fxq "usr/lib/chromiumos-ash/${built_pak}" "${package_list}"; then
    echo "Package is missing a file the build wrote: ${built_pak}" >&2
    echo "Expected usr/lib/chromiumos-ash/${built_pak}: the desktop reads it" >&2
    echo "from beside the binary, and package() copies it from the build's" >&2
    echo "runtime_deps. Check that gn desc still lists it in ${out_dir}." >&2
    exit 1
  fi
done

sha256sum "${package_file}"
printf 'Packaged Chrome SHA-256: '
bsdtar -xOf "${package_file}" usr/lib/chromiumos-ash/chrome | sha256sum
echo "Current chromiumos-ash package: ${package_file}"
