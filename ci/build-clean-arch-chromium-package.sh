#!/bin/bash
# Build chromiumos-ash from a fresh output tree inside the Arch validation root.
set -euo pipefail

[[ "$(id -u)" -eq 0 ]] || {
  echo "build-clean-arch-chromium-package.sh must run as root." >&2
  exit 2
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORKDIR="${KIBAOS_WORKDIR:-/mnt/build/kibaos-work}"
ARCHROOT="${ARCHROOT:-${WORKDIR}/archroot}"
CHROME_SRC="${CHROME_SRC:-${WORKDIR}/chromium-bootstrap/src}"
arch_source="${ARCHROOT}/build/chromium-src"
clean_output="${ARCHROOT}/build/chromium-clean-out/Ash"
package_source="${ARCHROOT}/build/chromium-clean-package-src"
package_dest="${ARCHROOT}/build/clean-arch-package"
reuse_clean_output="${KIBAOS_REUSE_CLEAN_OUTPUT:-0}"
skip_gn_gen="${KIBAOS_SKIP_GN_GEN:-0}"
mounted_source=0
mounted_root=0
mounted_output=0

for command in arch-chroot mount mountpoint rsync runuser; do
  command -v "${command}" >/dev/null 2>&1 || {
    echo "Missing required command: ${command}" >&2
    exit 2
  }
done
[[ -d "${ARCHROOT}" && -d "${CHROME_SRC}" ]] || {
  echo "Missing Arch root or pinned Chromium checkout." >&2
  exit 2
}
[[ "${reuse_clean_output}" == 0 || "${reuse_clean_output}" == 1 ]] || {
  echo "KIBAOS_REUSE_CLEAN_OUTPUT must be 0 or 1." >&2
  exit 2
}
[[ "${skip_gn_gen}" == 0 || "${skip_gn_gen}" == 1 ]] || {
  echo "KIBAOS_SKIP_GN_GEN must be 0 or 1." >&2
  exit 2
}
if [[ "${skip_gn_gen}" == 1 && "${reuse_clean_output}" != 1 ]]; then
  echo "KIBAOS_SKIP_GN_GEN=1 requires KIBAOS_REUSE_CLEAN_OUTPUT=1." >&2
  exit 2
fi
if [[ "${skip_gn_gen}" == 1 && ! -f "${clean_output}/build.ninja" ]]; then
  echo "Cannot skip GN generation without ${clean_output}/build.ninja." >&2
  exit 2
fi

arch_build_uid="$(stat -c '%u' "${ARCHROOT}/home/aurabuild")"
arch_build_gid="$(stat -c '%g' "${ARCHROOT}/home/aurabuild")"
chrome_owner="$(stat -c '%U' "${CHROME_SRC}")"
chrome_owner_uid="$(stat -c '%u' "${CHROME_SRC}")"
chrome_owner_gid="$(stat -c '%g' "${CHROME_SRC}")"
series_check_workdir="${WORKDIR}/clean-series-check"
install -d -o "${chrome_owner_uid}" -g "${chrome_owner_gid}" -m 755 \
  "${series_check_workdir}"

runuser -u "${chrome_owner}" -- /usr/bin/env \
  CHROME_SRC="${CHROME_SRC}" KIBAOS_WORKDIR="${series_check_workdir}" \
  "${SCRIPT_DIR}/refresh-bootstrap-series.sh" --check

cleanup() {
  if [[ "${mounted_output}" == 1 ]]; then
    umount "${arch_source}/out/Ash"
  fi
  if [[ "${mounted_source}" == 1 ]]; then
    umount "${arch_source}"
  fi
  if [[ "${mounted_root}" == 1 ]]; then
    umount "${ARCHROOT}"
  fi
}
trap cleanup EXIT

if ! mountpoint -q "${ARCHROOT}"; then
  mount --bind "${ARCHROOT}" "${ARCHROOT}"
  mounted_root=1
fi
install -d -m 755 "${arch_source}"
if ! mountpoint -q "${arch_source}"; then
  mount --bind "${CHROME_SRC}" "${arch_source}"
  mounted_source=1
fi

if [[ "${reuse_clean_output}" == 0 ]]; then
  rm -rf "${ARCHROOT}/build/chromium-clean-out"
fi
rm -rf "${package_source}" "${package_dest}"
install -d -o "${arch_build_uid}" -g "${arch_build_gid}" -m 755 \
  "${clean_output}" "${package_source}" "${package_dest}"

rsync -a --exclude pkg --exclude src \
  "${REPO_ROOT}/chromiumos-ash/" "${package_source}/"
chown -R "${arch_build_uid}:${arch_build_gid}" \
  "${ARCHROOT}/build/chromium-clean-out" \
  "${package_source}" "${package_dest}"

# The quoted script intentionally expands nproc inside the Arch root.
# shellcheck disable=SC2016
arch-chroot "${ARCHROOT}" /usr/bin/runuser -u aurabuild -- \
  /usr/bin/env \
  KIBAOS_SKIP_GN_GEN="${skip_gn_gen}" \
  PATH=/build/chromium-src/buildtools/linux64:/build/chromium-src/third_party/ninja:/usr/local/sbin:/usr/local/bin:/usr/bin \
  /usr/bin/nice -n "${KIBAOS_BUILD_NICE:-15}" \
  /usr/bin/bash -lc '
    cd /build/chromium-src
    if [[ "${KIBAOS_SKIP_GN_GEN}" != 1 ]]; then
      gn gen /build/chromium-clean-out/Ash --root=/build/chromium-src --export-compile-commands --args="
        target_os = \"chromeos\"
        target_cpu = \"x64\"
        is_debug = false
        is_component_build = false
        is_official_build = false
        is_chrome_branded = false
        is_chromeos_device = false
        symbol_level = 0
        blink_symbol_level = 0
        v8_symbol_level = 0
        use_goma = false
        use_sysroot = true
        use_ozone = true
        ozone_platform_wayland = true
        use_system_minigbm = true
        enable_rust = true
        use_official_google_api_keys = false
        # NaCl left the tree upstream, which also removed this GN argument;
        # passing it now fails gn gen: the build argument has no effect.
        enable_print_preview = false
        enable_remoting = false

        # The experimental Clang modules build fails on the pruned abseil
        # target graph, so compile textually.
        use_clang_modules = false

        # Tools the bootstrap took from pacman instead of downloading; the
        # file is empty or absent when the Chromium toolchain is in use.
        $(cat /build/chromium-src/out/.kibaos/system-tools.gn 2>/dev/null)
      "
    fi
    if grep -Eq "^[[:space:]]*google_(api_key|default_client_id|default_client_secret)[[:space:]]*=[[:space:]]*\"[^\"]+\"" /build/chromium-clean-out/Ash/args.gn; then
      echo "No-key KibaOS build contains a Google credential" >&2
      exit 1
    fi
    # -fsyntax-only over the Lumen sources before ninja starts; the flags are
    # the ones the gn gen above recorded. Lumen has --check FILE, not the
    # --check-tree this used to ask for: the probe never matched, so the check
    # was skipped on every build. This runs inside the Arch root, where the
    # repository ci directory is not mounted, so the classification that
    # ci/chromiumos-ash-build-gate.sh makes (a generated header the build has
    # not written yet is not a defect) is not here: a file that needs one is
    # named and skipped by the check itself, and the rest still fail.
    echo "==> tree check"
    if grep -q -- "--check" tools/lumen/fast_build.sh 2>/dev/null; then
      shopt -s nullglob
      lumen_sources=(lumen/*.cc lumen/wayland/*.cc)
      shopt -u nullglob
      if [ "${#lumen_sources[@]}" -eq 0 ]; then
        echo "warning: no lumen sources in this checkout; the check is skipped" >&2
      else
        OUT_DIR=/build/chromium-clean-out/Ash tools/lumen/fast_build.sh \
          --check "${lumen_sources[@]}" || exit 1
      fi
    else
      echo "warning: this checkout has no fast_build.sh with the --check" >&2
      echo "         mode, so the syntax check is skipped; refresh the" >&2
      echo "         checkout to get the check back" >&2
    fi
    ninja -C /build/chromium-clean-out/Ash -j"$(nproc)" chrome chrome_sandbox
  '

mount --bind "${clean_output}" "${arch_source}/out/Ash"
mounted_output=1

arch-chroot "${ARCHROOT}" /usr/bin/runuser -u aurabuild -- \
  /usr/bin/env \
  CHROME_SRC=/build/chromium-src \
  KIBAOS_SKIP_CHROMIUM_BUILD=1 \
  BUILDDIR=/build/chromium-clean-package-src/build \
  PKGDEST=/build/clean-arch-package \
  SRCDEST=/build/chromium-clean-package-src/srcdest \
  LOGDEST=/build/chromium-clean-package-src/logs \
  PATH=/build/chromium-src/buildtools/linux64:/build/chromium-src/third_party/ninja:/usr/local/sbin:/usr/local/bin:/usr/bin \
  /usr/bin/nice -n "${KIBAOS_BUILD_NICE:-15}" \
  /usr/bin/bash -lc \
  'cd /build/chromium-clean-package-src && makepkg --force --noconfirm --clean --nodeps'

package_file="$(find "${package_dest}" -maxdepth 1 -type f \
  -name 'chromiumos-ash-*.pkg.tar.*' ! -name 'chromiumos-ash-debug-*' ! -name '*.sig' -print -quit)"
[[ -n "${package_file}" ]] || {
  echo "Clean Arch build produced no package." >&2
  exit 1
}
pacman -Qip "${package_file}" >/dev/null
pacman -Qlp "${package_file}" >/dev/null
sha256sum "${package_file}"
echo "Clean Arch Chromium package: ${package_file}"
