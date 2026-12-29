# Btrfs verified boot and immutable root

## Status and scope

This is a design document, not an implementation claim. The recovery GUI has a
verified SourceForge ISO download and installer-handoff path, but the installer
still does not provide dm-verity, a signed UKI, an immutable installed root, or
an integrity-failure path to KibaOS Recovery. The ISO handoff mounts the live
root read-only; that alone is not verified boot. No production boot files are
changed by this document.

The first implementation is limited to new, unencrypted Btrfs installations.
Existing ext4, XFS, and LUKS installations keep their current behavior. LUKS on
Btrfs needs a separate stacked-encryption design and is not silently included
in the first rollout. The live USB is also outside this document's scope.

## Why the current boot chain is not enough

The installer currently creates an EFI system partition and one root partition.
A Btrfs root contains the `@`, `@home`, `@var_log`, and `@snapshots` subvolumes.
The normal and rollback boot entries select subvolumes on that filesystem.

Secure Boot signing currently covers the systemd-boot loader and kernel images.
It does not authenticate the initramfs and kernel command line as one object.
Consequently, putting a dm-verity root hash in a writable boot entry or in
`/etc/veritytab` inside the root would not establish a trust anchor: an
attacker who can replace the root can also replace the hash and its
configuration.

The recovery GUI also runs in a working root. It cannot be the only recovery
mechanism after that root has failed verification. The update hooks currently
write packages and Btrfs snapshots directly to the installed root, which is
incompatible with a read-only verified root.

## Security requirements

A verified installation must satisfy all of these properties:

- Firmware verifies a signed unified kernel image (UKI) before any initramfs
  code runs.
- The UKI contains the kernel, initramfs, microcode, kernel command line, and
  the expected dm-verity configuration or root hash.
- The root filesystem is assembled through dm-verity and mounted read-only.
- A missing device, bad signature, bad root hash, hash-tree mismatch, or
  veritysetup failure never results in mounting an unverified root.
- Writable user data is separated from the verified operating-system root.
- An integrity failure selects a verified recovery environment, not the normal
  root and not an unverified fallback.
- Updates atomically replace a root image, its hash tree, and its UKI while
  retaining a known-good verified fallback.
- Private signing keys never appear in logs, journals, diagnostic bundles, or
  world-readable installed files.

A read-only mount alone is not verified boot. A hash stored next to a writable
root is not a trust anchor. Both properties are required.

## Proposed disk layout

Use separate devices for the verified root and writable data. The exact sizes
must be calculated during implementation; the current 16 GiB minimum and the
`alongside` free-space check must be revisited rather than reusing them
unchanged.

| Device | Purpose |
| --- | --- |
| EFI system partition | Signed UKIs, boot entries, and firmware enrollment files |
| Verified root data device | A filesystem image containing only the operating-system root |
| Verified hash device | The dm-verity hash tree for that root image |
| Writable Btrfs data device | `@home`, `@var_log`, `@snapshots`, and writable cache data |

The root image contains the OS subvolume, not the writable home, log, cache, or
snapshot subvolumes. At boot, the verified root is mounted read-only. The data
subvolumes are bind-mounted at their existing paths, while `/run` and `/tmp`
remain tmpfs. Swap and hibernation need an explicit data-device design and a
separate resume test; they must not be used to make the verified root writable.

A file-backed root image on the existing writable Btrfs filesystem is not the
preferred layout. It adds loop-device and outer-filesystem failure modes and
makes recovery harder to reason about. It is acceptable only if the signed UKI
and the outer filesystem failure behavior are explicitly designed and tested.

## Root image and hash generation

The installation or update tool must:

1. Build the OS root in a staging area without writable data subvolumes.
2. Create the root filesystem image and the hash-tree device.
3. Run `veritysetup format` with explicit data-block size, hash-block size,
   hash algorithm, and salt policy.
4. Record the root hash, salt, device UUIDs or PARTUUIDs, block sizes, and
   image format in a machine-readable manifest.
5. Verify the image and hash tree with `veritysetup verify` before signing the
   boot artifact.
6. Keep the previous verified slot untouched until the new slot passes all
   checks.

The manifest is build metadata, not a substitute for the signature. The expected
root hash must reach the initramfs through the signed UKI or through a kernel
root-hash signature mechanism whose certificate is also authenticated.

## Signed UKI and boot entries

Use `ukify` to bundle the kernel, initramfs, microcode, and command line into a
UKI. The UKI must include the dm-verity configuration needed by the initramfs,
not merely a root hash in a writable boot entry.

The recommended boot flow is:

1. Firmware verifies the UKI signature.
2. The initramfs reads its embedded verity configuration.
3. `veritysetup` or the systemd veritysetup generator assembles the verified
   device using stable device identifiers and the expected root hash.
4. The verified root is mounted read-only, and writable data is attached
   separately.
5. A failed check enters the recovery path.

The pinned systemd version must be checked before choosing between
`veritytab` with `x-initrd.attach` and a small audited initramfs hook. If
`root-hash-signature-required` is available, it should be enabled with a
certificate carried in the signed initramfs. Do not enable a mode that accepts
an unsigned root hash when signature verification is unavailable.

Boot entries should name the UKI explicitly and disable automatic entry
discovery so a UKI cannot appear twice. The normal slot is the default. The
recovery slot is explicit and is selected automatically only after a verified
boot failure.

## Initramfs and recovery flow

The initramfs needs the device-mapper and dm-verity modules, `veritysetup`,
`dmsetup`, the filesystem tools, and the recovery tools required by the chosen
recovery environment. Missing modules or tools must fail closed.

On a verification failure, the initramfs must not continue to `switch_root`
with the unverified device. It must select the recovery UKI or a minimal
recovery initramfs and record a secret-free reason code.

The recovery environment needs its own verified root image and UKI, built from
a known-good factory snapshot. It must include the graphical recovery program,
network setup, filesystem repair tools, and boot-record backup and restore
functions. If the recovery root also fails verification, the final fallback is
a minimal initramfs recovery shell with offline reinstall instructions. It
must never fall back to the failed normal root.

The current recovery GUI cannot simply be copied into the initramfs: its GTK
runtime and backend need a working userspace root. Packaging that root is a
required implementation task, not an optional detail.

## Integrity checks

Dm-verity provides block-level verification while the verified root is in use.
A signed OS manifest can additionally bind the package set, kernel, initramfs,
and recovery metadata to the same update. The expected manifest digest must be
authenticated by the UKI or another verified channel; a manifest stored only
inside the root is not sufficient.

The integrity policy must distinguish the operating-system root from writable
user data. Changes to home files, logs, or user snapshots are not, by themselves,
a reason to boot the OS recovery environment. Corruption of the verified root,
its hash tree, or its signed boot metadata is.

## Update flow

Traditional pacman transactions cannot write directly to a read-only verified
root. The update design must use one of these explicitly selected models:

- An offline or recovery-environment update tool that builds a new root image,
  hash tree, manifest, and UKI, verifies them, and atomically selects the new
  slot.
- A root-only update service with a narrowly scoped signing policy and a
  writable staging area outside the verified root.

The first model is preferred because it keeps the private release key offline.
The current practice of copying a per-image private key to the installed target
for package hooks must be reviewed before any update hook can sign a new UKI.

A successful update leaves the old verified slot available as a fallback. A
failed image build, signature check, or boot test leaves the old default
unchanged. Pacman hooks must either integrate with this transaction model or be
disabled with a clear explanation; they must not write to the verified root and
then leave an unsigned or partially updated boot entry.

The existing A/B snapshot commands need an adapter for verified slots. Snapshot
retention and pruning must not delete the currently running root, the known-good
fallback, or the recovery root.

## Failure and recovery matrix

| Condition | Required result |
| --- | --- |
| Root data modified | dm-verity rejects the affected I/O; boot recovery |
| Hash tree modified | Verification fails; boot recovery |
| UKI or signature modified | Firmware rejects it; no unverified fallback |
| Root or hash device missing | Fail closed and select recovery |
| Recovery root invalid | Minimal initramfs recovery shell and reinstall guidance |
| Update build or signature fails | Keep the previous verified default |
| Updated root fails its boot test | Restore the previous verified default |
| Writable user data changes | Keep the verified OS boot path; handle data separately |

## Validation matrix

### Source and packaging checks

- Test root-image and hash-generation argument handling with mocked tools.
- Test UKI contents and signature verification, including a tampered cmdline.
- Test verity configuration parsing and every failure branch with mocked
  `veritysetup` and device-mapper commands.
- Run installer dry-run tests for Btrfs and prove that ext4, XFS, and LUKS
  profiles do not acquire dm-verity settings.
- Build the initramfs in the pinned Arch environment and inspect its modules,
  tools, configuration, and recovery payload.
- Run the existing package, source-integrity, and installer regression suites.

### Virtual-machine checks

- Boot with UEFI Secure Boot enabled and prove that the root is read-only.
- Modify the root image and prove that normal boot selects recovery.
- Modify the hash tree and prove the same result.
- Modify the UKI or its signature and prove that firmware rejects it.
- Perform a signed update and prove atomic slot selection and fallback.
- Interrupt an update and prove that the previous verified slot remains
  bootable.
- Exercise recovery Wi-Fi, filesystem repair, and boot-record backup and
  restore from the recovery environment.
- Test the final recovery-shell fallback when the recovery root is invalid.

### Hardware and compatibility checks

- Test firmware key enrollment and Secure Boot disabled operation separately;
  do not claim verified boot when firmware verification is unavailable.
- Test LUKS on Btrfs only after the stacked-encryption design is approved.
- Test ext4 and XFS installations for regressions.
- Test hibernation, swap, snapshot retention, and `alongside` layout changes.
- Complete a physical-machine boot, update, tamper, and recovery pass before
  calling the feature verified.

## Rollout and open decisions

Start with an opt-in installation path. Do not migrate existing systems
automatically. Keep the current installer available as a rollback path until
the virtual-machine and hardware gates pass.

Before implementation, the following decisions need explicit review:

- Partition sizes and the `alongside` layout.
- Use the per-image Secure Boot key for UKI signing; the offline release key
  remains the trust anchor for downloaded ISO metadata. The handoff passes the
  per-image key by path through the environment and never embeds its private
  half in the repository.
- Root image filesystem and recovery image size and packaging.
- The exact systemd veritysetup interfaces in the pinned Arch snapshot.
- LUKS on Btrfs stacking.
- Hibernation, swap, and snapshot-retention semantics.

Until those decisions and the validation matrix are complete, the correct
status remains design only.
