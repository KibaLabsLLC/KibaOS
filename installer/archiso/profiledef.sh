#!/usr/bin/env bash
# The KibaOS installer image, read by mkarchiso.
#
# Everything KibaOS itself puts on the image is staged beside this file by
# build-iso.sh, which installs the installer's programs, its libraries and its
# data into airootfs and then adds the entry points below.

iso_name="kibaos"
iso_label="KIBAOS"
iso_publisher="Kiba Labs, LLC <https://www.kibaos.com>"
iso_application="KibaOS installer"
# Fixed unless a build says otherwise, so two stagings of the same tree are
# byte-identical and the reproducibility test can compare them.
iso_version="${KIBAOS_ISO_VERSION:-development}"
install_dir="arch"
buildmodes=('iso')
# UEFI, and systemd-boot only.
#
# efiboot/ beside this file is a systemd-boot menu - loader.conf and one entry
# per front end - and `uefi.systemd-boot` is the only mode that reads it. The
# modes this used to declare are why there was no installer medium to boot:
# `uefi.grub` wants a grub/grub.cfg and the two syslinux modes want a
# syslinux/*.cfg, neither directory is in the profile, and archiso validates
# what a declared mode needs before it builds anything.
#
# It is also the mode whose ESP is attached as a real GPT partition: upstream
# `_add_common_xorrisofs_options_uefi` appends efiboot.img as partition 2 with
# the type GUID C12A7328-F81F-11D2-BA4B-00A0C93EC93B, an EFI System
# Partition, and `_make_boot_on_fat` copies the kernel and the initramfs into
# it beside loader/, so the menu needs no ISO 9660 file system. That copy is
# also what makes the FAT image large enough for archiso to ask mkfs.fat for
# FAT32 (`_make_efibootimg` passes -F 32 from 36864 KiB). A profile that
# also declared a BIOS boot mode would need a syslinux/ menu this tree does
# not have, and would switch the partition table back to the layout
# `_add_common_xorrisofs_options_uefi` calls invalid for BIOS booting.
bootmodes=('uefi.systemd-boot')
arch="x86_64"
pacman_conf="pacman.conf"
airootfs_image_type="squashfs"
airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-b' '1048576' '-Xdict-size' '1048576' '-no-duplicates' '-noappend')

# Ownership and modes for the files that matter. build-iso.sh stages each of
# these, and an entry that names a file the staging step does not copy is a
# file with the mode of whatever the copy left behind.
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/etc/gshadow"]="0:0:400"
  ["/etc/passwd"]="0:0:644"
  ["/etc/group"]="0:0:644"
  ["/root"]="0:0:750"
  ["/root/.bash_profile"]="0:0:644"
  ["/root/customize_airootfs.sh"]="0:0:755"
  ["/etc/kibaos/secure-boot/db.key"]="0:0:600"
  ["/etc/kibaos/secure-boot/db.pem"]="0:0:644"

  # The engine and the programs around it. `kibaos-install` and its helpers
  # run as root from a fixed path, because the boot units start them there.
  ["/usr/local/sbin/kibaos-install"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery"]="0:0:755"
  ["/usr/local/sbin/kibaos-hardware-qualify"]="0:0:755"
  ["/usr/local/sbin/kibaos-install-failure"]="0:0:755"
  ["/usr/local/sbin/kibaos-explain"]="0:0:755"
  ["/usr/local/sbin/kibaos-secure-boot-sign"]="0:0:755"
  ["/usr/local/sbin/kibaos-installer-tui"]="0:0:755"
  ["/usr/local/sbin/kibaos-installer-start"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery-start"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery-hotkey"]="0:0:755"
  ["/usr/local/sbin/kibaos-installer-autostart"]="0:0:755"
  ["/usr/local/sbin/kibaos-network-diagnostics"]="0:0:755"
  ["/usr/local/sbin/kibaos-home-perms"]="0:0:755"
  ["/usr/local/sbin/kibaos-refresh-mirrors"]="0:0:755"
  ["/usr/local/bin/kibaos-rate-sampler"]="0:0:755"
  ["/usr/local/bin/kibaos-first-boot-accessibility"]="0:0:755"

  # The desktop, the account it runs as, and the one thing it may start. These
  # are the modes the image's own copies must have: this checkout is read with
  # core.filemode=false, so the mode a file happens to have here is not the
  # mode mkarchiso would give it, and a session program without its
  # executable bit is a desktop entry that starts nothing.
  ["/etc/sysusers.d/kibaos-live.conf"]="0:0:644"
  ["/etc/tmpfiles.d/kibaos-live.conf"]="0:0:644"
  ["/etc/polkit-1/rules.d/49-kibaos-live-installer.rules"]="0:0:644"
  ["/etc/systemd/system/kibaos-live-desktop.service"]="0:0:644"
  ["/etc/systemd/system/kibaos-live-installer.service"]="0:0:644"
  ["/etc/systemd/system/kibaos-internet-recovery.service"]="0:0:644"
  ["/etc/systemd/system/kibaos-recovery-hotkey.service"]="0:0:644"
  ["/etc/systemd/system/kibaos-home-perms.service"]="0:0:644"
  ["/usr/local/sbin/kibaos-live-desktop"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery-screen"]="0:0:755"
  ["/usr/local/bin/kibaos-installer-launch"]="0:0:755"
  ["/usr/share/applications/kibaos-installer.desktop"]="0:0:644"

  # The graphical front end and its modules. Both groups are removed from this
  # file, and the packages they need from packages.x86_64, when a build is not
  # a graphical release.
  ["/usr/local/sbin/kibaos-installer-gui"]="0:0:755"
  ["/usr/local/sbin/kibaos-installer-gui-bridge"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery-gui"]="0:0:755"
  ["/usr/local/sbin/kibaos-recovery-install"]="0:0:755"
  ["/usr/local/sbin/kibaos-verified-boot"]="0:0:755"
  ["/usr/local/lib/kibaos/kibaos_recovery.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_verified_boot.py"]="0:0:644"
  ["/usr/lib/initcpio/install/kibaos-verity"]="0:0:755"
  ["/usr/local/share/kibaos/kibaos-recovery-mascot.png"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/__init__.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/a11y.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/app.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/arcade.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/brand.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/bridge.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/flow.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/locales.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/stage.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/status.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/tokens.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/wait.py"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/theme.css"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/theme-dark.css"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/theme-dark-hc.css"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/theme-hc.css"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos_gui/theme-oled.css"]="0:0:644"

  # The shell libraries both front ends source, and the copy they show.
  ["/usr/local/lib/kibaos/kibaos-account.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-badge.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-copy.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-hardware.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-journal.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-keyboard.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-probe.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-questions.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-renderers.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-staging.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-tui.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-validate.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-wait.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-wifi.sh"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-tips"]="0:0:644"
  ["/usr/local/lib/kibaos/kibaos-live-wl-guard"]="0:0:755"

  # Units the engine installs onto the target, and the artwork the front ends
  # draw.
  ["/usr/local/share/kibaos/kibaos-first-boot-accessibility.service"]="0:0:644"
  ["/usr/local/share/kibaos/kibaos-home-perms.service"]="0:0:644"
  ["/usr/local/share/kibaos/90-kibaos-secure-boot.hook"]="0:0:644"
  ["/usr/local/share/kibaos/kibaos-mark.png"]="0:0:644"
  ["/usr/local/share/kibaos/kibaos-wordmark.png"]="0:0:644"

  # The boot screen, whose artwork comes from the Splash folder of the Kiba
  # Labs Assets repository: the mark, the triangle, and one pre-rendered
  # progress-bar frame per step and wave phase beside them. Those frames are
  # written by that theme's own tooling, so they are copied as they arrive
  # rather than re-drawn here.
  ["/usr/share/plymouth/themes/kibaos/kibaos.plymouth"]="0:0:644"
  ["/usr/share/plymouth/themes/kibaos/kibaos.script"]="0:0:644"
  ["/usr/share/plymouth/themes/kibaos/big.png"]="0:0:644"
  ["/usr/share/plymouth/themes/kibaos/tri.png"]="0:0:644"
  ["/usr/share/plymouth/themes/kibaos/bar_0_0.png"]="0:0:644"

  # The remaining frames of that bar keep the mode the copy gives them; they
  # are only read by the theme's own script.
)
