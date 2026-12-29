# KibaOS and Secure Boot

Secure Boot is a firmware policy. An installed loader and kernel must be signed
by a certificate that the firmware trusts.

When Secure Boot is enabled, the installer checks the available signing path
before it changes the disk. A supported setup can enroll a KibaOS certificate
on a new machine, or use a certificate that is already trusted by the
firmware. If neither path is available, the installer explains what is
missing before the erase gate instead of leaving an installation that cannot
boot.

## One image, with or without Secure Boot

`installer/build-iso.sh` builds a Secure Boot capable medium by default. For
each build it generates a throwaway KibaOS certificate and key, signs the
image's systemd-boot and kernel with it, and places a signed enrollment set in
`/loader/keys/auto` on the EFI system partition:

- **Firmware in setup mode:** systemd-boot enrolls the KibaOS `db`, `KEK` and
  `PK` together with the Microsoft vendor certificates (Windows and option
  ROMs), then reboots into the signed loader and kernel. The live installer
  signs the installed systemd-boot and kernels with the same certificate, so
  the installed system boots with Secure Boot enabled.
- **Firmware with Secure Boot off, or a Mac with no Secure Boot:** the
  enrollment files are never used and the signed loader and kernel boot
  normally. The installed boot chain is signed too, which changes nothing on
  firmware that does not verify signatures.
- **Firmware already locked to vendor Secure Boot keys:** a self-signed
  systemd-boot is not trusted by firmware and the pinned Arch snapshot has no
  Microsoft-signed shim, so Secure Boot must be disabled in firmware setup to
  boot this medium. The installed system then boots with Secure Boot disabled.

`KIBAOS_SECURE_BOOT=0` builds the image without this key material, for a
builder without `sbctl` or for a reproducible build. A build with signing
support requires `sbctl` on the builder and `sbsigntools` on the image.

The per-image Secure Boot key is generated at build time and is not sourced
from the repository. Because one ISO must enroll its own certificate and also
sign the installed system after that enrollment, the private half is carried
inside that ISO's live filesystem (root-only, mode 0600) and copied to
`/etc/kernel` on the installed target only when Secure Boot signing is active.
It is not the offline release signing key. Release signing keys stay offline,
protected, and out of repositories, images, logs, and diagnostic exports; an
ISO GPG signature is separate from signing the boot chain.

The verified recovery downloader authenticates the downloaded ISO with the
offline release public key, then passes the per-image key and certificate paths
to the existing installer through its environment. The installer signs the
normal and recovery UKIs with that per-image key and verifies them with
`sbverify`. The private key is kept root-only on the writable Secure Boot
data subvolume; it is not embedded in either dm-verity root or printed in a
report. See `docs/verified-boot.md` for the layout and validation limits.
