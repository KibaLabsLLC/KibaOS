#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
python3 "$ROOT/installer/tests/verified_boot_test.py"
grep -Fxq 'VERIFIED_BOOT=1' "$ROOT/installer/bin/kibaos-install"
! grep -Fq -- '--no-verified-boot' "$ROOT/installer/bin/kibaos-install"
grep -Fxq 'systemd-ukify' "$ROOT/installer/archiso/packages.x86_64"
grep -Fq 'kibaos-verity' "$ROOT/installer/bin/kibaos-install"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf '%s\n' '$6$test$not-a-password' >"$TMP/password"
chmod 0600 "$TMP/password"
if "$ROOT/installer/bin/kibaos-install" --target /dev/kibaos-test-disk \
    --username audit --password-hash-file "$TMP/password" --filesystem ext4 --dry-run \
    >"$TMP/ext4.out" 2>&1; then
  echo 'ext4 unexpectedly passed the mandatory verified-boot profile' >&2
  exit 1
fi
grep -Fq 'verified boot requires Btrfs' "$TMP/ext4.out"
if "$ROOT/installer/bin/kibaos-install" --target /dev/kibaos-test-disk \
    --username audit --password-hash-file "$TMP/password" --encrypt --dry-run \
    >"$TMP/luks.out" 2>&1; then
  echo 'LUKS unexpectedly passed the mandatory verified-boot profile' >&2
  exit 1
fi
grep -Fq 'verified boot cannot be combined with LUKS' "$TMP/luks.out"
install -d "$TMP/verified/etc/kibaos-install"
printf '%s\n' 'verified_boot=1' >"$TMP/verified/etc/kibaos-install/manifest"
if KIBAOS_SECURE_BOOT_ROOT="$TMP/verified" "$ROOT/installer/bin/kibaos-secure-boot-sign" \
    >"$TMP/update.out" 2>&1; then
  echo 'a kernel-only update unexpectedly passed for a verified installation' >&2
  exit 1
fi
grep -Fq 'atomic UKI update' "$TMP/update.out"
printf '%s\n' 'verified boot profile test: PASS'
