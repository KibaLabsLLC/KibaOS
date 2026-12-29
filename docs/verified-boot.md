# KibaOS verified boot and immutable root

## Status and scope

Verified boot is mandatory for a new, unencrypted Btrfs wipe installation.
The installer creates separate dm-verity root and recovery devices, signs the
normal and recovery UKIs with the per-image Secure Boot key, and installs an
initramfs path that never deliberately mounts an unverified root.

This is an implementation, not a hardware qualification. Real `veritysetup`
format/dump/verify operations and a real signed `ukify` build have been tested
with disposable files and a disposable key. Device-mapper activation, a full
ISO build, firmware Secure Boot, VM boot, tamper recovery, and physical hardware
still require validation.

LUKS, `alongside`, ext4, XFS, file swap, hibernation, and A/B snapshot requests
are rejected before partitioning. They are not silently downgraded to an
unverified installation. The default target minimum is 32 GiB; the layout must
be recalculated before supporting smaller disks.

## Disk layout

A wipe install uses six GPT partitions:

| Partition | Default size | Purpose |
| --- | --- | --- |
| 1 | 2 GiB | EFI system partition, signed UKIs, loader configuration, and enrollment files |
| 2 | 8 GiB | dm-verity root data |
| 3 | 1 GiB | dm-verity root hash tree |
| 4 | 4 GiB | dm-verity recovery data |
| 5 | 1 GiB | dm-verity recovery hash tree |
| 6 | remaining space | writable Btrfs data |

The root and recovery data devices contain Btrfs `@` subvolumes. The hash
devices are separate block devices. The signed UKI command line carries the
root hash, salt, and stable partition identifiers; it is not stored only in a
writable boot entry.

## Immutable root and writable mounts

The verified root is mounted read-only. User data and the package stores that
need writes are separate Btrfs subvolumes on partition 6:

| Mount point | Writable subvolume |
| --- | --- |
| `/home` | `@home` |
| `/var/log` | `@var_log` |
| `/.snapshots` | `@snapshots` |
| `/var/lib/kibaos` | `@secure_boot` |
| `/var/lib/flatpak` | `@flatpak` |
| `/var/cache/flatpak` | `@flatpak_cache` |
| `/boot` | EFI system partition |

Flatpak therefore keeps its system installation and cache writable without
making the dm-verity root writable. `/run` and `/tmp` remain runtime
filesystems rather than parts of the verified root.

## Signed UKI and fail-closed recovery

The installer uses `ukify` with the per-image private key and certificate and
verifies each resulting UKI with `sbverify`. The normal UKI contains the normal
root verity metadata and the recovery metadata needed for fallback. The
recovery UKI contains only recovery metadata and cannot select the normal root.

The custom `kibaos-verity` initramfs hook activates dm-verity before the normal
root mount. It tests the verified mount and replaces mkinitcpio's emergency
shell handler. A normal-root activation or mount failure enters the verified
recovery root. A recovery activation, mount, or init failure powers off instead
of offering an unverified rescue root. Unsigned boot entries are removed before
sealing, and a helper failure leaves the loader without a fallback entry.

The recovery partition contains a recovery-only systemd configuration. It does
not start the live desktop or installer autostart. The recovery GUI can download
and verify a new ISO and hand off to the existing installer; it does not write
an ISO directly to a disk.

## Signing-key handling

The per-image private key is never embedded in the repository or printed in a
report. During installation it is stored root-only on the writable
`@secure_boot` subvolume, with `/etc/kernel/secure-boot-private-key.pem` as a
symlink for the existing update-signing helper. The live private key is removed
from the normal verified root and from the recovery verified root. The public
certificate and enrollment files remain available as required by Secure Boot.

## Updates and remaining work

An immutable root must not be modified by an ordinary package transaction.
Until an atomic root-image/hash-tree/UKI update tool is implemented, updates
use the verified recovery and reinstall path rather than pretending that an
in-place package update is safe. The existing package signing hook must not be
treated as a complete UKI update mechanism.

Before calling the feature hardware-verified, complete:

- device-mapper `open`, read-only Btrfs mount, close, and tamper tests;
- initramfs normal-root failure and recovery-root failure tests;
- signed UKI inspection, firmware Secure Boot enrollment, and tampered-cmdline
  rejection tests;
- a full ISO build and UEFI VM boot, including Flatpak installation and writes
  to `/home`, `/var/lib/flatpak`, and `/var/cache/flatpak`;
- physical-machine boot, recovery, and verified-reinstall tests;
- an atomic update design and validation before enabling in-place updates.
