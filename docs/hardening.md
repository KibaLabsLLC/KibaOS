# KibaOS hardening and boot design

This document describes the hardening path in this branch. It distinguishes
what the source tree implements from what still needs a build root, a VM, or
physical hardware.

## Live desktop and installer

Both USB image modes contain exactly two boot entries: `08-kibaos-desktop.conf`
titled **KibaOS** and `10-kibaos-recovery.conf` titled **KibaOS Recovery**.
The live-desktop entry is the default with a zero timeout in both modes. The
live account starts the desktop without a login prompt, and the desktop includes
the **Install KibaOS** shortcut; installer mode changes the ISO identity, not
this menu. The automatic firmware-interface entry is disabled; firmware remains
reachable with the f key or the UEFI boot menu. `KIBAOS_LIVE_DESKTOP=0` builds a
text-only medium and selects the available installer front end for the KibaOS
entry.

## Kernel and crash reporting

The image uses Arch's stock `linux` kernel. Broadcom DKMS installations also
include the matching `linux-headers` package. `systemd-bsod` is supplied by
Arch's `systemd` package. The installed system uses the `systemd` initramfs
hook, and installation verification checks both the service and its presence
in the generated initramfs.

Boot entries request `drm.panic_screen=qr_code`. The stock kernel supplies its
own panic colors and QR destination; KibaOS no longer overrides those settings
at kernel compile time.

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
