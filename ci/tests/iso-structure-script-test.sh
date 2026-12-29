#!/usr/bin/env bash
# Exercise the cheap ISO-structure checks with an archive-shaped fixture.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# A tree shaped like the one mkarchiso leaves on the ISO: the boot loader in
# the UEFI fallback path, a menu with one entry, and the kernel and initramfs
# that entry boots. The entry checks in the gate follow those paths into the
# listing, because systemd-boot resolves them from the file system it was
# started from and not from the ISO 9660 tree.
image_tree() { # directory
  local tree=$1
  install -d "$tree/EFI/BOOT" "$tree/loader/entries" "$tree/loader/uki" "$tree/arch/boot/x86_64"
  printf '%s\n' boot >"$tree/EFI/BOOT/BOOTx64.EFI"
  printf '%s\n' kernel >"$tree/arch/boot/x86_64/vmlinuz-linux"
  printf '%s\n' initramfs >"$tree/arch/boot/x86_64/initramfs-linux.img"
  printf '%s\n' 'default 01-kibaos-linux.conf' 'editor no' >"$tree/loader/loader.conf"
  printf '%s\n' 'title KibaOS' 'linux /arch/boot/x86_64/vmlinuz-linux' \
    'initrd /arch/boot/x86_64/initramfs-linux.img' 'options cow_spacesize=4G' \
    >"$tree/loader/entries/01-kibaos-linux.conf"
  printf '%s\n' uki >"$tree/loader/uki/kibaos.efi"
  printf '%s\n' 'title KibaOS UKI' 'efi /loader/uki/kibaos.efi' \
    >"$tree/loader/entries/02-kibaos-uki.conf"
}
image_tree "$TMP/tree"
(cd "$TMP/tree" && bsdtar -cf "$TMP/fixture.iso" .)

"$ROOT/ci/verify-iso-structure.sh" "$TMP/fixture.iso"
printf '%s\n' 'editor yes' >"$TMP/tree/loader/loader.conf"
(cd "$TMP/tree" && bsdtar -cf "$TMP/bad.iso" .)
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/bad.iso" >"$TMP/bad.out" 2>&1; then
  echo 'ISO with editable boot loader unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'ISO boot editor is not disabled' "$TMP/bad.out"

# The partition table and the FAT file system in it, which is the half of this
# medium Apple firmware reads. These fixtures are the bytes a hybrid image has
# there, without an ISO 9660 file system or a bootable kernel: the gate reads
# the partition type and the boot sector of the partition it names.
hex_bytes() { # hex string -> escape sequence printf %b understands
  local hex=$1 i
  for (( i = 0; i < ${#hex}; i += 2 )); do
    printf '\\x%s' "${hex:i:2}"
  done
}
le() { # value, byte count -> the same escape sequence, little endian
  local value=$1 count=$2 i
  for (( i = 0; i < count; i++ )); do
    printf '\\x%02x' $(( (value >> (8 * i)) & 0xff ))
  done
}
put() { # file, offset, escape sequence
  printf '%b' "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}
# `type` is the partition-type GUID, and `filesystem` is what the boot sector
# of that partition says it is.
hybrid_image() { # file, filesystem, type GUID
  local file=$1 filesystem=$2 type=$3
  dd if=/dev/zero of="$file" bs=512 count=4096 2>/dev/null
  put "$file" 32768 "$(printf '\\001')CD001"
  put "$file" 512 'EFI PART'
  # Where the partition entries are, how many there are, and how big one is.
  put "$file" 584 "$(le 2 8)"
  put "$file" 592 "$(le 128 4)"
  put "$file" 596 "$(le 128 4)"
  put "$file" 1024 "$(hex_bytes "$type")"
  put "$file" 1056 "$(le 2048 8)"
  put "$file" 1064 "$(le 3071 8)"
  put "$file" $(( 2048 * 512 + 71 )) \
    "$(printf '%-11s%-8s' ARCHISO_EFI "$filesystem")"
}
esp_guid=28732ac11ff8d211ba4b00a0c93ec93b
basic_data_guid=ebd0a0a2b9e5443387c068b6b72699c7

hybrid_image "$TMP/no-gpt.iso" FAT32 "$esp_guid"
put "$TMP/no-gpt.iso" 512 'XXXXXXXX'
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/no-gpt.iso" >"$TMP/no-gpt.out" 2>&1; then
  echo 'ISO without a partition table unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'the image has no GPT' "$TMP/no-gpt.out"

hybrid_image "$TMP/no-esp.iso" FAT32 "$basic_data_guid"
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/no-esp.iso" >"$TMP/no-esp.out" 2>&1; then
  echo 'ISO without an EFI system partition unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'the image has no EFI system partition' "$TMP/no-esp.out"

hybrid_image "$TMP/fat16.iso" FAT16 "$esp_guid"
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/fat16.iso" >"$TMP/fat16.out" 2>&1; then
  echo 'ISO with a FAT16 ESP unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'the EFI system partition is not FAT32' "$TMP/fat16.out"

# A host that cannot list the ESP says so instead of passing an image it never
# looked inside. Every host that can build this profile has mtools - archiso
# refuses a UEFI boot mode whose host lacks mmd and mcopy - so this fixture
# hands the gate a PATH with the tools it needs and no mdir in it. The
# interpreter is named by its path, because that PATH could not find bash.
install -d "$TMP/tools"
for tool in bsdtar dd mktemp od readlink rm sed tr; do
  ln -s "$(command -v "$tool")" "$TMP/tools/$tool"
done
hybrid_image "$TMP/esp-fat32.iso" FAT32 "$esp_guid"
if PATH="$TMP/tools" "$BASH" "$ROOT/ci/verify-iso-structure.sh" \
    "$TMP/esp-fat32.iso" >"$TMP/no-mtools.out" 2>&1; then
  echo 'ISO inspected on a host without mtools unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'mtools is required to list the EFI system partition' "$TMP/no-mtools.out"

# Full-mode provenance fixture: the final squashfs must contain exactly the
# archives named by packages.lock, and their bytes must match the locked
# SHA-256 values. This is deliberately tiny; the real gate uses the same
# unsquashfs path against the release image.
install -d \
  "$TMP/squash/opt/kibaos/repo" \
  "$TMP/squash/usr/local/sbin" \
  "$TMP/squash/usr/local/lib/kibaos" \
  "$TMP/squash/etc/kibaos-installer"
for helper in kibaos-installer-tui kibaos-install kibaos-recovery kibaos-installer-start \
  kibaos-installer-gui kibaos-installer-gui-bridge kibaos-recovery-gui \
  kibaos-recovery-start kibaos-recovery-hotkey kibaos-recovery-install kibaos-verified-boot; do
printf '%s\n' helper >"$TMP/squash/usr/local/sbin/$helper"
done
printf '%s\n' journal >"$TMP/squash/usr/local/lib/kibaos/kibaos-journal.sh"
printf '%s\n' staging >"$TMP/squash/usr/local/lib/kibaos/kibaos-staging.sh"
printf '%s\n' wifi >"$TMP/squash/usr/local/lib/kibaos/kibaos-wifi.sh"
printf '%s\n' keyboard >"$TMP/squash/usr/local/lib/kibaos/kibaos-keyboard.sh"
printf '%s\n' recovery >"$TMP/squash/usr/local/lib/kibaos/kibaos_recovery.py"
printf '%s\n' verified >"$TMP/squash/usr/local/lib/kibaos/kibaos_verified_boot.py"
install -d "$TMP/squash/usr/lib/initcpio/install"
printf '%s\n' verified-hook >"$TMP/squash/usr/lib/initcpio/install/kibaos-verity"
install -d "$TMP/squash/usr/local/lib/kibaos/kibaos_gui"
for module in __init__ a11y arcade app brand bridge flow locales stage status tokens wait; do
  printf '%s\n' "$module" >"$TMP/squash/usr/local/lib/kibaos/kibaos_gui/$module.py"
done
for sheet in theme.css theme-dark.css theme-hc.css theme-dark-hc.css theme-oled.css; do
  printf '%s\n' "$sheet" >"$TMP/squash/usr/local/lib/kibaos/kibaos_gui/$sheet"
done
printf '%s\n' enabled >"$TMP/squash/etc/kibaos-installer/gui-enabled"
python3 - "$TMP/squash/etc/kibaos-installer/gui-release-manifest.json" <<'PY'
import json
import pathlib
import sys

paths = [
    "installer/bin/kibaos-installer-gui",
    "installer/bin/kibaos-installer-gui-bridge",
    "installer/bin/kibaos-installer-start",
    "installer/bin/kibaos-recovery-gui",
    "installer/bin/kibaos-recovery-install",
    "installer/bin/kibaos-verified-boot",
    "installer/bin/kibaos-recovery-start",
    "installer/bin/kibaos-recovery-hotkey",
    "installer/lib/kibaos_recovery.py",
    "installer/lib/kibaos_verified_boot.py",
    "installer/lib/kibaos-wifi.sh",
    "installer/lib/kibaos-keyboard.sh",
    "installer/lib/kibaos_gui/__init__.py",
    "installer/lib/kibaos_gui/a11y.py",
    "installer/lib/kibaos_gui/arcade.py",
    "installer/lib/kibaos_gui/app.py",
    "installer/lib/kibaos_gui/brand.py",
    "installer/lib/kibaos_gui/bridge.py",
    "installer/lib/kibaos_gui/flow.py",
    "installer/lib/kibaos_gui/locales.py",
    "installer/lib/kibaos_gui/stage.py",
    "installer/lib/kibaos_gui/status.py",
    "installer/lib/kibaos_gui/tokens.py",
    "installer/lib/kibaos_gui/wait.py",
    "installer/lib/kibaos_gui/theme.css",
    "installer/lib/kibaos_gui/theme-dark.css",
    "installer/lib/kibaos_gui/theme-hc.css",
    "installer/lib/kibaos_gui/theme-dark-hc.css",
    "installer/lib/kibaos_gui/theme-oled.css",
]
manifest = {
    "schema": 1,
    "release": "0.2.0",
    "status": "candidate",
    "architectures": ["x86_64"],
    "payload": [{"path": path, "sha256": "0" * 64} for path in paths],
    "runtime_packages": [
        "cage", "gtk4", "libadwaita", "python-cairo", "python-gobject",
        "ttf-jetbrains-mono",
    ],
    "public_release_policy": {
        "gui_in_0_1_0": False,
        "artifact_signature_required": True,
        "full_profile_build_required": True,
        "physical_accelerated_runtime_required": True,
    },
}
pathlib.Path(sys.argv[1]).write_text(json.dumps(manifest), encoding="utf-8")
PY
cp "$TMP/squash/etc/kibaos-installer/gui-release-manifest.json" \
  "$TMP/valid-gui-release-manifest.json"
printf '%s\n' 2026/07/12 >"$TMP/squash/etc/kibaos-installer/snapshot"
install -d "$TMP/package"
printf '%s\n' 'pkgname = kibaos' 'pkgver = 1.0-1' 'arch = any' \
  >"$TMP/package/.PKGINFO"
bsdtar -cf "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst" \
  -C "$TMP/package" .PKGINFO
package_digest=$(sha256sum \
  "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst" | awk '{print $1}')
# Keep the exact bytes the lock was computed from. A later step has to put this
# archive back, and rebuilding it there would embed a fresh .PKGINFO mtime.
cp "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst" \
  "$TMP/locked-package.tar.zst"
printf '%s %s kibaos 1.0-1 any\n' "$package_digest" \
  kibaos-1.0-1-any.pkg.tar.zst \
  >"$TMP/squash/opt/kibaos/repo/packages.lock"
install -d "$TMP/iso-tree/arch/x86_64"
mksquashfs "$TMP/squash" "$TMP/iso-tree/arch/x86_64/airootfs.sfs" \
  -noappend -quiet
image_tree "$TMP/iso-tree"
(cd "$TMP/iso-tree" && bsdtar -cf "$TMP/full.iso" .)
"$ROOT/ci/verify-iso-structure.sh" "$TMP/full.iso" --full
printf 'release_channel=candidate\ngui_release=1\ngui_manifest_sha256=%s\n' \
  "$(sha256sum "$TMP/valid-gui-release-manifest.json" | awk '{print $1}')" \
  >"$TMP/full.iso.build-info"
"$ROOT/ci/verify-iso-structure.sh" "$TMP/full.iso" --full --require-gui

# The image must not carry the retired prompt by prompt installer, even if the
# current launcher never selects it.
printf '%s\n' old >"$TMP/squash/usr/local/sbin/kibaos-installer"
mksquashfs "$TMP/squash" "$TMP/legacy.sfs" -noappend -quiet
cp -a "$TMP/iso-tree" "$TMP/legacy-tree"
cp "$TMP/legacy.sfs" "$TMP/legacy-tree/arch/x86_64/airootfs.sfs"
(cd "$TMP/legacy-tree" && bsdtar -cf "$TMP/legacy.iso" .)
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/legacy.iso" --full \
  >"$TMP/legacy.out" 2>&1; then
  echo 'ISO with the legacy installer unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'legacy installer is present in the live image' "$TMP/legacy.out"
rm -f -- "$TMP/squash/usr/local/sbin/kibaos-installer"

# A GUI payload built on the unsigned development channel is not a releasable
# 0.2.0 candidate, even when its embedded manifest is otherwise valid.
sed 's/^release_channel=.*/release_channel=development/' \
  "$TMP/full.iso.build-info" >"$TMP/dev-gui.iso.build-info"
if mv "$TMP/dev-gui.iso.build-info" "$TMP/full.iso.build-info" && \
  "$ROOT/ci/verify-iso-structure.sh" "$TMP/full.iso" --full --require-gui \
    >"$TMP/dev-gui.out" 2>&1; then
  echo 'development-channel GUI ISO unexpectedly passed the release gate' >&2
  exit 1
fi
grep -Fq 'must use candidate or public build channel' "$TMP/dev-gui.out"
sed 's/^release_channel=.*/release_channel=candidate/' \
  "$TMP/full.iso.build-info" >"$TMP/full.iso.build-info.restored"
mv "$TMP/full.iso.build-info.restored" "$TMP/full.iso.build-info"

# A downgraded embedded manifest must fail the explicit GUI artifact gate.
printf '%s\n' '{"schema":1,"release":"0.1.0"}' \
  >"$TMP/squash/etc/kibaos-installer/gui-release-manifest.json"
mksquashfs "$TMP/squash" "$TMP/iso-tree/arch/x86_64/airootfs.sfs" \
  -noappend -quiet
(cd "$TMP/iso-tree" && bsdtar -cf "$TMP/bad-gui-manifest.iso" .)
printf 'release_channel=candidate\ngui_release=1\ngui_manifest_sha256=%s\n' \
  "$(sha256sum "$TMP/squash/etc/kibaos-installer/gui-release-manifest.json" | awk '{print $1}')" \
  >"$TMP/bad-gui-manifest.iso.build-info"
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/bad-gui-manifest.iso" \
    --full --require-gui >"$TMP/bad-gui-manifest.out" 2>&1; then
  echo 'ISO with a downgraded GUI manifest unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'embedded GUI manifest is not a 0.2.0 candidate' \
  "$TMP/bad-gui-manifest.out"
cp "$TMP/valid-gui-release-manifest.json" \
  "$TMP/squash/etc/kibaos-installer/gui-release-manifest.json"

# A changed archive with the old lock digest must fail the final-artifact gate.
printf '%s\n' changed >"$TMP/package/README"
bsdtar -cf "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst" \
  -C "$TMP/package" .PKGINFO README
mksquashfs "$TMP/squash" "$TMP/iso-tree/arch/x86_64/airootfs.sfs" \
  -noappend -quiet
(cd "$TMP/iso-tree" && bsdtar -cf "$TMP/tampered-full.iso" .)
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/tampered-full.iso" --full \
    >"$TMP/tampered-full.out" 2>&1; then
  echo 'ISO with a changed locked archive unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'package checksum mismatch' "$TMP/tampered-full.out"

# An unlisted archive must fail even when the listed archive itself is valid.
cp "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst" \
  "$TMP/squash/opt/kibaos/repo/extra-1.0-1-any.pkg.tar.zst"
# Restore the locked archive and rebuild the tiny squashfs. Copy the bytes the
# lock was computed from rather than re-creating the archive: bsdtar records the
# .PKGINFO mtime, so a rebuild only matched the digest when both writes landed in
# the same one second tick, and this check intermittently saw a checksum mismatch
# instead of the unlisted archive it is meant to be testing for.
cp "$TMP/locked-package.tar.zst" \
  "$TMP/squash/opt/kibaos/repo/kibaos-1.0-1-any.pkg.tar.zst"
mksquashfs "$TMP/squash" "$TMP/iso-tree/arch/x86_64/airootfs.sfs" \
  -noappend -quiet
(cd "$TMP/iso-tree" && bsdtar -cf "$TMP/unlisted-full.iso" .)
if "$ROOT/ci/verify-iso-structure.sh" "$TMP/unlisted-full.iso" --full \
    >"$TMP/unlisted.out" 2>&1; then
  echo 'ISO with an unlisted archive unexpectedly passed' >&2
  exit 1
fi
grep -Fq 'unlisted package archive' "$TMP/unlisted.out"

echo 'ISO structure script test: PASS'
