#!/usr/bin/env bash
# Check AUR export safety without makepkg, network, or a package build.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
chmod 0755 "$TMP"
digest=$(printf '0%.0s' {1..64})
ash=$(printf 'a%.0s' {1..64})
fail() { echo "aur-export-policy: $*" >&2; exit 1; }

# ci/export-aur-bundles.sh rewrites the kibaosfs recipe with python3. A machine
# without a working one (a store alias that is not Python, say) says so here
# instead of reporting the export as broken.
if ! python3 -B -c 'import sys' >/dev/null 2>&1; then
  echo 'aur-export-policy: SKIP (no working python3, which the exporter uses)'
  exit 0
fi

KIBAOS_AUR_OUTPUT="$TMP/aur" KIBAOS_AUR_REF=v9.9.9 \
  KIBAOS_AUR_SOURCE_SHA256="$digest" KIBAOS_AUR_CHROMIUM_SHA256="$ash" \
  "$ROOT/ci/export-aur-bundles.sh" >"$TMP/export.out"

count=$(find "$TMP/aur" -mindepth 1 -maxdepth 1 -type d | wc -l)
[[ $count -eq 25 ]] || fail "expected 25 AUR package directories, found $count"
# kibaos-full names kibad and kibaos-kai, so the AUR export must carry both.
[[ -f $TMP/aur/kibad/PKGBUILD ]] || fail 'kibad was not exported'
[[ -f $TMP/aur/kibaos-kernel/PKGBUILD ]] || fail 'the custom kernel was not exported'
[[ -f $TMP/aur/kibaos-selinux/PKGBUILD ]] || fail 'the SELinux integration was not exported'
[[ -f $TMP/aur/kibaos-kai/audio.cpp ]] ||
  fail 'kibaos-kai sources are not in its AUR directory'
# Its mascot picture is over the AUR git size budget, so it comes from the tag.
grep -Fq "raw/v9.9.9/kibaos-kai/gummi.png" "$TMP/aur/kibaos-kai/PKGBUILD" ||
  fail 'kibaos-kai picture URL'
[[ ! -e $TMP/aur/kibaos-kai/gummi.png ]] ||
  fail 'kibaos-kai picture was copied into AUR git'
grep -Fq 'KibaD::git+https://github.com/KibaLabsLLC/KibaD#commit=' "$TMP/aur/kibad/PKGBUILD" ||
  fail 'kibad source is not the pinned upstream commit'
grep -Fq 'kibad' "$TMP/aur/kibaos-full/PKGBUILD" || fail 'kibaos-full no longer names kibad'

# The binary package is the release build, and its dependencies are the real
# package's, read rather than copied.
bin=$TMP/aur/chromiumos-ash-bin/PKGBUILD
pkgver=$(awk -F= '$1 == "pkgver" {print $2; exit}' "$ROOT/chromiumos-ash/PKGBUILD")
pkgrel=$(awk -F= '$1 == "pkgrel" {print $2; exit}' "$ROOT/chromiumos-ash/PKGBUILD")
grep -Fq "pkgver=${pkgver}" "$bin" || fail 'bin pkgver'
grep -Fq "pkgrel=${pkgrel}" "$bin" || fail 'bin pkgrel'
grep -Fq "sha256sums=('$ash'" "$bin" || fail 'bin digest'
grep -Fq 'releases/download/kibaos-core/chromiumos-ash-${pkgver}-${pkgrel}-${CARCH}.pkg.tar.zst' "$bin" ||
  fail 'bin source URL'
want=$(bash -c 'source "$1"; echo "${#depends[@]}"' _ "$ROOT/chromiumos-ash/PKGBUILD")
got=$(bash -c 'source "$1"; echo "${#depends[@]}"' _ "$bin")
[[ $want == "$got" ]] || fail "bin has $got dependencies, chromiumos-ash has $want"

# Sources come from the tag, and nothing large goes into AUR git.
grep -Fq "archive/v9.9.9.tar.gz" "$TMP/aur/kibaosfs/PKGBUILD" || fail 'kibaosfs archive'
grep -Fq 'kibaos-9.9.9/kibaosfs/workspace' "$TMP/aur/kibaosfs/PKGBUILD" || fail 'kibaosfs tree'
[[ ! -e $TMP/aur/kibaosfs/workspace ]] || fail 'kibaosfs workspace copied into AUR git'
grep -Fq '"chromiumos-ash-bin>=' "$TMP/aur/kibaos/PKGBUILD" || fail 'kibaos names the -bin package'
if find "$TMP/aur" -type f -size +1M -print -quit | grep -q .; then
  fail 'export contains a file over 1 MiB'
fi
if find "$TMP/aur" -name .SRCINFO -print -quit | grep -q .; then
  fail 'a stale .SRCINFO was copied'
fi

echo 'AUR export policy test: PASS'
