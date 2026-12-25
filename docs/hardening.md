# KibaOS hardening and boot design

This document describes the hardening path in this branch. It distinguishes
what the source tree implements from what still needs a build root, a VM, or
physical hardware.

## Live desktop and installer

The product live image boots `08-kibaos-desktop.conf` with a zero timeout. The
live account starts the desktop without a login prompt, and the desktop includes
the **Install KibaOS** shortcut. The installer image still defaults to
`01-kibaos-gui.conf` with a short menu timeout so it cannot be mistaken for a
product image. `KIBAOS_LIVE_DESKTOP=0` builds a text-only medium.

## Kernel and crash reporting

`kibaos-kernel` rebuilds the pinned Arch kernel instead of claiming that the
stock kernel has KibaOS's crash settings. Its `config.x86_64` contains:

- `CONFIG_DRM_PANIC=y`
- `CONFIG_DRM_PANIC_FOREGROUND_COLOR=0xffffff`
- `CONFIG_DRM_PANIC_BACKGROUND_COLOR=0x0000aa`
- `CONFIG_DRM_PANIC_SCREEN="qr_code"`
- `CONFIG_DRM_PANIC_SCREEN_QR_CODE=y`
- `CONFIG_DRM_PANIC_SCREEN_QR_CODE_URL="https://kibaos.com"`

The QR URL is compile-time kernel configuration, not a runtime boot parameter.
The kernel package also carries matching headers and an ALPM hook that rebuilds
initramfs images. `systemd-bsod` is supplied by Arch's `systemd` package. The
installed system uses the `systemd` initramfs hook, and installation verification
checks both the service and its presence in the generated initramfs.

In-tree module signing remains enabled. Forced signatures are not enabled because
the matching headers do not include a DKMS signing key and the Broadcom package
does not provide one. Forcing that option would make out-of-tree drivers
unloadable. Broadcom/DKMS behavior still needs a hardware test.

## SELinux

The SELinux userspace and reference-policy recipes are pinned from
`archlinuxhardened`; no unsigned third-party pacman repository is used. The
installed target enables `kibaos-selinux-init.service` after `local-fs.target`.
The service loads `refpolicy-arch`, relabels after a new policy load or when the
relabel stamp is absent, and only then calls `setenforce 1`.

If policy loading, relabeling, or enforcement fails, the service reports the
failure and leaves SELinux permissive rather than making the machine
unbootable. The live ISO deliberately boots with `selinux=0`; its temporary root
is not the installed hardening target. A VM test must prove the enforcing path,
policy-load failure path, and relabel behavior before release.

## Firewall

`nftables` is enabled on the installed target, not on the live installer medium.
The installer writes `/etc/nftables.conf` after copying the live root; the
`kibaos-selinux` package does not ship that path because Arch's `nftables`
package owns it. The table is `inet kibaos_filter`:

- input defaults to drop, with established/related, loopback, ICMP/ICMPv6,
  DHCP/DHCPv6, and SSH allowed;
- forward defaults to drop;
- output defaults to accept.

Enabling the firewall on the live medium by default would block package downloads
during installation.

## A/B boot slots

Btrfs installations have two bootable snapshot slots, `kibaos.conf` and
`kibaos-rollback.conf`. The initial second slot is the writable
`@snapshots/ab-factory/snapshot` root. This is snapshot-slot A/B, not a
dual-partition installation.

Before a package transaction, `kibaos-recovery ab-prepare` snapshots the running
root into the other slot and selects that known-good entry. The pre-transaction
hook uses `AbortOnFail = Yes`, so an update cannot proceed without a fallback.
After a successful transaction, `ab-commit` gives the updated entry three boot
attempts and removes its uncounted duplicate. systemd-boot tries the other slot
if the updated entry fails. `systemd-boot-check-no-failures.service` and
`systemd-bless-boot` mark an entry good only after the boot completes without
failed services. The transition works when the update runs from either slot;
LUKS uses the same encrypted Btrfs filesystem for both slots.

Old A/B snapshots are pruned while preserving the running snapshot and the new
fallback. Manual snapshot retention is unchanged. ext4 and xfs installations do
not claim A/B or snapshot rollback.

## Verification status

The source integrity, checksum, package metadata, installer dry-run, recovery,
live-desktop, hardware-detection, and staging tests can run in the source sandbox.
A full kernel compile, SELinux policy load, ISO build, QEMU boot, DKMS build, and
physical-hardware test are separate release gates and are not claimed by the
source-only checks.
