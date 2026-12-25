#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
fail() { echo "os hardening test: $*" >&2; exit 1; }

grep -Fxq 'linux' "$ROOT/installer/archiso/packages.x86_64" || fail 'the image does not use the stock Arch kernel'
[[ ! -e $ROOT/kibaos-kernel ]] || fail 'the custom kernel package is still present'

grep -Fxq 'default 08-kibaos-desktop.conf' \
  "$ROOT/installer/archiso/efiboot/loader/loader.conf" || fail 'live image does not default to the desktop'
grep -Fxq 'timeout 0' "$ROOT/installer/archiso/efiboot/loader/loader.conf" || fail 'live image waits at a boot menu'
grep -Fxq 'auto-firmware no' "$ROOT/installer/archiso/efiboot/loader/loader.conf" || fail 'the firmware interface is still a boot menu option'
mapfile -t boot_entries < <(find "$ROOT/installer/archiso/efiboot/loader/entries" -maxdepth 1 -type f -name '*.conf' -printf '%f\n' | sort)
[[ ${#boot_entries[@]} -eq 2 ]] || fail 'the USB menu does not contain exactly two entries'
[[ ${boot_entries[0]} == 08-kibaos-desktop.conf && ${boot_entries[1]} == 10-kibaos-recovery.conf ]] || fail 'the USB menu contains an unexpected entry'
grep -Fxq 'title   KibaOS' "$ROOT/installer/archiso/efiboot/loader/entries/08-kibaos-desktop.conf" || fail 'the live desktop entry has the wrong title'
grep -Fxq 'title   KibaOS Recovery' "$ROOT/installer/archiso/efiboot/loader/entries/10-kibaos-recovery.conf" || fail 'the recovery entry has the wrong title'
grep -Fq 'LIVE_DESKTOP=${KIBAOS_LIVE_DESKTOP:-1}' "$ROOT/installer/build-iso.sh" || fail 'live desktop is not the default build'
grep -Fq 'kibaos-installer.desktop' "$ROOT/installer/archiso/profiledef.sh" || fail 'installer shortcut is not staged'

for entry in "$ROOT"/installer/archiso/efiboot/loader/entries/*.conf; do
  grep -Fq 'selinux=0' "$entry" || fail "${entry##*/} enables SELinux on the temporary live root"
  grep -Fq 'drm.panic_screen=qr_code' "$entry" || fail "${entry##*/} lost the DRM panic screen"
done
grep -Fq 'ROOT_OPTIONS="$ROOT_OPTIONS selinux=1 drm.panic_screen=qr_code"' \
  "$ROOT/installer/bin/kibaos-install" || fail 'installed boot entries do not enable SELinux'
grep -Fq 'lsinitcpio /boot/initramfs-linux.img' "$ROOT/installer/bin/kibaos-install" || fail 'initramfs is not checked for systemd-bsod'
grep -Fq 'systemd-boot-check-no-failures.service' "$ROOT/installer/bin/kibaos-install" || fail 'A/B boot health check is not enabled'
grep -Fq 'ab-prepare --label before-update' "$ROOT/installer/bin/kibaos-install" || fail 'A/B pre-transaction hook is missing'
grep -Fq 'ab-commit' "$ROOT/installer/bin/kibaos-install" || fail 'A/B post-transaction hook is missing'

[[ ! -e $ROOT/kibaos-selinux/selinux.install && ! -e $ROOT/kibaos-selinux/selinux.run ]] || \
  fail 'the broken initramfs semodule hook is still present'
if grep -Eq '^HOOKS=.*selinux' \
  "$ROOT/installer/archiso/airootfs/etc/mkinitcpio.conf.d/archiso.conf" \
  "$ROOT/build-kibaos.sh"; then
  fail 'a live initramfs configuration still contains the SELinux hook'
fi
grep -Fxq 'After=initrd.target local-fs.target' \
  "$ROOT/kibaos-selinux/kibaos-selinux-init.service" || fail 'SELinux starts before filesystems are available'
grep -Fq 'fixfiles -F -r /' "$ROOT/kibaos-selinux/kibaos-selinux-init" || fail 'SELinux does not relabel before enforcement'
grep -Fq 'write_target_file /etc/nftables.conf' "$ROOT/installer/bin/kibaos-install" || fail 'target firewall policy is not written'
grep -Fq 'policy drop;' "$ROOT/installer/bin/kibaos-install" || fail 'firewall does not default to drop'
grep -Fq 'nftables.service' "$ROOT/installer/bin/kibaos-install" || fail 'target firewall service is not enabled'

echo 'os hardening test: PASS'
