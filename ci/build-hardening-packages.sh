#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)
BUILD_USER=${KIBAOS_BUILD_USER:-aurabuild}
OUTPUT_DIR=${KIBAOS_HARDENING_PACKAGE_DIR:-/build/kibaos-input/hardening}
SOURCE_CACHE=${KIBAOS_HARDENING_SOURCE_CACHE:-/build/kibaos-input/src}
LOG_DIR=${KIBAOS_HARDENING_LOG_DIR:-/build/kibaos-input/logs}

[[ $(id -u) -eq 0 ]] || {
  echo 'build-hardening-packages.sh must run as root inside the Arch build root' >&2
  exit 1
}
id "$BUILD_USER" >/dev/null 2>&1 || {
  echo "build user does not exist: $BUILD_USER" >&2
  exit 1
}

rm -rf -- "$OUTPUT_DIR"
install -d -m0755 "$SOURCE_CACHE" "$LOG_DIR"
install -d -o "$BUILD_USER" -g "$(id -gn "$BUILD_USER")" -m0755 "$OUTPUT_DIR"

pacman -Sy --needed --noconfirm \
  base-devel bc binutils cpio gettext glibc libelf libgcc openssl pahole perl \
  python rust rust-bindgen rust-src tar xxhash xz zlib zstd flex bison \
  pkgconf pcre2 audit ruby swig python-build python-pip python-setuptools git \
  nftables

runuser -u "$BUILD_USER" -- gpg --batch --import "$REPO_ROOT"/ci/selinux-keys/*.asc

build_package() {
  local package_dir=$1
  runuser -u "$BUILD_USER" -- env \
    -u GPGKEY -u GNUPGHOME \
    PKGDEST="$OUTPUT_DIR" SRCDEST="$SOURCE_CACHE" LOGDEST="$LOG_DIR" \
    bash -lc "cd '$REPO_ROOT/$package_dir' && makepkg --force --noconfirm --clean --nodeps"
}

latest_package() {
  local name=$1
  find "$OUTPUT_DIR" -maxdepth 1 -type f -name "$name-[0-9]*.pkg.tar.*" ! -name '*.sig' \
    -printf '%T@ %p\n' | sort -n | tail -1 | cut -d' ' -f2-
}

build_package kibaos-kernel

for package_dir in \
  libsepol libselinux libsemanage policycoreutils checkpolicy semodule-utils \
  selinux-refpolicy-arch kibaos-selinux; do
  build_package "$package_dir"
  package_file=$(latest_package "$package_dir")
  [[ -n $package_file && -f $package_file ]] || {
    echo "missing built package for $package_dir" >&2
    exit 1
  }
  if [[ $package_dir != kibaos-kernel ]]; then
    pacman -U --noconfirm --needed "$package_file"
  fi
done

touch "$OUTPUT_DIR/.complete"
find "$OUTPUT_DIR" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' -printf '%f\n' | sort
