#!/usr/bin/env bash
# The installed system, on the machine this medium exists for.
#
# The image booting on a 2011 MacBook Air is one claim. The system the image
# installs booting there is a different one, and nothing in this repository
# has ever checked it: the ISO boots because its own entry and its own loader
# are written for that firmware, while the installed system boots only because
# the installer wrote a loader at the one path Apple's firmware looks at with
# no help from anything else, a kernel command line for this machine's Wi-Fi,
# and a kernel, an initramfs and a boot entry on an EFI system partition the
# firmware can read.
#
# The facts this is built on, none of them from this repository:
#
#   * When Option is held at power on, Apple's firmware lists every EFI system
#     partition - GPT type C12A7328-F81F-11D2-BA4B-00A0C93EC93B, formatted
#     FAT - that carries \EFI\BOOT\BOOTX64.EFI, and shows it as "EFI Boot"
#     (ArchWiki Mac, "Setup boot loader").
#   * `bootctl install` puts a copy of systemd-boot there: "A copy of
#     systemd-boot will be stored as the EFI default/fallback loader at
#     ESP/EFI/BOOT/BOOT*.EFI" (bootctl(1), install).
#   * The 2011 Airs freeze once their BCM43224 Wi-Fi is used unless
#     message-signalled interrupts are off, which is what pci=nomsi does, and
#     these Airs have no Ethernet at all (ArchWiki Broadcom wireless,
#     "Crashes on older Apple hardware").
#   * On a Mac that still has macOS, the ESP is the ~200 MB partition the
#     firmware and macOS made (ArchWiki Mac, "Partitions"), and rewriting it
#     would take macOS with it (ArchWiki EFI system partition, "Check for an
#     existing partition").
#
# What this test is. It runs the installer's own partition, format, mount,
# bootloader and scrub code - taken out of the engine by the same awk
# extraction installer/tests/test-live-scrub.sh uses - against fake
# sgdisk/mkfs.fat/mount/bootctl/blkid/df/arch-chroot and a target directory.
# The fake bootctl does exactly what bootctl(1) says `install` does, and
# records a marker when it would have written a firmware boot variable, so
# "did the installer ask for something an Apple firmware ignores" is an
# assertion rather than a reading of the source.
#
# What it cannot do is start the result. Whether Apple's firmware loads
# \EFI\BOOT\BOOTX64.EFI from that ESP, whether the Wi-Fi comes up under
# pci=nomsi, and whether the LUKS prompt has a keyboard are all things only
# the Mac can answer; they are listed in the report that goes with this test.
set -Eeuo pipefail
trap 'case $- in *e*) printf "%s: line %s gave up: %s\n" "${0##*/}" "$LINENO" "$BASH_COMMAND" >&2 ;; esac' ERR
# shellcheck source=assert.sh
. "$(dirname -- "$0")/assert.sh"

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
INSTALL=$ROOT/installer/bin/kibaos-install
AIROOTFS=$ROOT/installer/archiso/airootfs
BASH_BIN=$(command -v bash)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

CALLS=$TMP/calls
failures=0
fail() { printf 'test-mac-installed-boot: %s\n' "$*" >&2; failures=$(( failures + 1 )); }
# Gone, and gone as a link too. `-e` is false for a dangling symlink, so a
# wants link whose unit file was removed reads as absent while systemd still
# resolves it and tries to start what it names.
gone() { [[ ! -e $1 && ! -L $1 ]]; }

# --- the engine's own code, taken out of it --------------------------------
#
# Extracted rather than copied: what runs here is the text the install runs,
# and a renamed function or stage is a missing fixture here rather than a
# test that quietly stopped checking anything.
engine_function() {
  local text
  text=$(awk -v name="$1" 'index($0, name "() {") == 1 { found = 1 } found { print } found && /^\}/ { exit }' "$INSTALL")
  [[ -n $text ]] || fail "kibaos-install no longer has a $1 function"
  printf '%s\n' "$text"
}
engine_stage() {
  local text
  text=$(awk -v from="$1" -v to="$2" '
    index($0, from) == 1 { found = 1 }
    found { print }
    found && index($0, to) >= 1 { exit }' "$INSTALL")
  [[ -n $text ]] || fail "kibaos-install no longer has the $1 stage"
  printf '%s\n' "$text"
}

partition_stage=$(engine_stage 'kibaos_journal_begin partition' 'kibaos_journal_ok partition')
format_stage=$(engine_stage 'kibaos_journal_begin format' 'kibaos_journal_ok format')
mount_stage=$(engine_stage 'kibaos_journal_begin mount' 'kibaos_journal_ok mount')
bootloader_stage=$(engine_stage 'kibaos_journal_begin bootloader' 'kibaos_journal_ok bootloader')
scrub=$(engine_function scrub_live_identity)
existing_esp=$(engine_function existing_esp)
partition_path=$(engine_function partition_path)
run=$(engine_function run)
print_command=$(engine_function print_command)
write_target_file=$(engine_function write_target_file)
secure_boot_sign_loader=$(engine_function secure_boot_sign_loader)

eval "$partition_path"
eval "$existing_esp"
eval "$run"
eval "$print_command"
eval "$write_target_file"
eval "$secure_boot_sign_loader"

# The check on the room a shared ESP has. Optional here on purpose: case B is
# where an install without it is a sentence somebody can act on, and an
# extraction failure above would be a line number instead.
engine_optional_function() {
  awk -v name="$1" 'index($0, name "() {") == 1 { found = 1 } found { print } found && /^\}/ { exit }' "$INSTALL"
}
eval "$(engine_optional_function esp_free_bytes)"
eval "$(engine_optional_function alongside_esp_room)"

# The type GUID the installer looks for, which is the one Apple's firmware
# lists (ArchWiki EFI system partition, "GPT partitioned disks").
INSTALLER_ESP_GUID=$(sed -n 's/^ESP_TYPE_GUID=//p' "$INSTALL")
[[ $INSTALLER_ESP_GUID == C12A7328-F81F-11D2-BA4B-00A0C93EC93B ]] ||
  fail "the installer looks for an EFI system partition of type '$INSTALLER_ESP_GUID', which is not the ESP type GUID, so an Apple disk's ESP is not found"
# What `existing_esp` compares against, taken from the engine above.
ESP_TYPE_GUID=$INSTALLER_ESP_GUID

# The journal is a no-op here: it writes a file the install reads afterwards,
# and none of the assertions below are about it.
kibaos_journal_begin() { :; }
kibaos_journal_ok() { :; }
kibaos_journal_emit() { :; }
log() { printf '[log] %s\n' "$*" >&2; }
# A `die` the test can read: the message goes to a file and the shell exits
# with a status no assertion uses, so a refusal can be asserted on both. The
# sentence is printed too, because a stage that refuses is a result this test
# has to report rather than a run that stops at a line number.
die() {
  printf '%s\n' "$*" >"$TMP/die-message"
  printf 'test-mac-installed-boot: the installer refused: %s\n' "$*" >&2
  exit 9
}

# --- the fake machine -----------------------------------------------------
install -d "$TMP/bin"
: >"$CALLS"

fake() {
  local name=$1 body=${2:-}
  cat >"$TMP/bin/$name" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
$body
STUB
  chmod 0755 "$TMP/bin/$name"
}

fake sgdisk
fake wipefs
fake partprobe
fake udevadm
fake mkfs.fat
fake mkfs.btrfs
fake mkfs.ext4
fake mkfs.xfs
fake btrfs
fake mount
fake umount
fake cryptsetup

cat >"$TMP/bin/blkid" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
printf '%s\n' 4f1c2b3d-0000-4000-8000-000000000001
STUB
chmod 0755 "$TMP/bin/blkid"

# bootctl, doing what bootctl(1) says `install` does: the loader itself in
# EFI/systemd and a copy at the default/fallback path the firmware looks at
# with no boot variable. A marker is written when the call would have touched
# a firmware boot variable, because an Apple firmware does not honour one.
cat >"$TMP/bin/bootctl" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
root= esp=/boot verb= variables=yes
for arg in "\$@"; do
  case \$arg in
    --root=*) root=\${arg#--root=} ;;
    --esp-path=*) esp=\${arg#--esp-path=} ;;
    --no-variables) variables=no ;;
    --variables=*) variables=\${arg#--variables=} ;;
    --all-architectures) variables=no ;;
    install|update|remove) verb=\$arg ;;
  esac
done
[ "\$verb" = install ] || exit 0
install -d -- "\$root\$esp/EFI/systemd" "\$root\$esp/EFI/BOOT" || exit 1
: >"\$root\$esp/EFI/systemd/systemd-bootx64.efi"
: >"\$root\$esp/EFI/BOOT/BOOTX64.EFI"
[ "\$variables" = no ] || : >"$TMP/firmware-boot-variable"
exit 0
STUB
chmod 0755 "$TMP/bin/bootctl"

# The partition table of a disk macOS is still on: the ESP is partition 1 and
# its type is the ESP type, not an Apple one. `lsblk` also answers the call
# that finds the partition `alongside` has just made.
cat >"$TMP/bin/lsblk" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
case "\$*" in
  *PARTTYPE*)
    printf '%s\n' \
      "/dev/kibaos-test-disk2 af00" \
      "/dev/kibaos-test-disk1 C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    ;;
  *) printf '%s\n' "/dev/kibaos-test-disk9 KIBAOS_ROOT" ;;
esac
STUB
chmod 0755 "$TMP/bin/lsblk"

# arch-chroot, doing the two things the scrub asks a chroot to do: remove the
# live account from the fixture's passwd, and answer with no live tooling
# installed.
cat >"$TMP/bin/arch-chroot" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
shift
case \$1 in
  userdel) sed -i '/^liveuser:/d' "$TMP/scrub-target/etc/passwd" ;;
  pacman)
    case "\$*" in *-Qq*) : ;; esac
    ;;
esac
exit 0
STUB
chmod 0755 "$TMP/bin/arch-chroot"

PATH="$TMP/bin:$PATH"
# Every tool the stages run has to be the fake, and bash remembers where it
# found one it has already run.
hash -r

# --- case A: the ESP and the loader the firmware will find -----------------
#
# The stages below run in the order the install runs them, with the wipe
# layout the product ships: a 1 GiB ESP of type ef00 formatted FAT32 and
# mounted at /boot, then the bootloader stage.

hw_machine() {
  local root=$1 vendor=$2 product=$3
  install -d "$root/sys/class/dmi/id"
  printf '%s\n' "$vendor" >"$root/sys/class/dmi/id/sys_vendor"
  printf '%s\n' "$product" >"$root/sys/class/dmi/id/product_name"
  install -d "$root/sys/bus/pci/devices/0000:02:00.0"
  printf '0x14e4\n' >"$root/sys/bus/pci/devices/0000:02:00.0/vendor"
  printf '0x4353\n' >"$root/sys/bus/pci/devices/0000:02:00.0/device"
}

hw_machine "$TMP/air41" 'Apple Inc.' 'MacBookAir4,1'
install -d "$TMP/generic"

# shellcheck source=../lib/kibaos-hardware.sh
. "$ROOT/installer/lib/kibaos-hardware.sh"

boot_wipe() {
  local sandbox=$1 hwroot=$2
  MODE=execute
  LAYOUT=wipe
  FILESYSTEM=btrfs
  LUKS=0
  CRYPT_NAME=kibaos-root
  CRYPT_OPENED=0
  SWAP=none
  SWAP_SIZE=auto
  SWAP_FILE=
  SWAP_SIZE_MIB=0
  TARGET=/dev/kibaos-test-disk
  MOUNTPOINT=$sandbox/target
  TARGET_MOUNTED=0
  ROOT_PARTITION_TYPE=8300
  ESP_PART=$(partition_path "$TARGET" 1)
  ROOT_PART=$(partition_path "$TARGET" 2)
  ROOT_DEVICE=$ROOT_PART
  ROOT_UUID=
  ROOT_OPTIONS=
  VERIFIED_BOOT=0
  MICROCODE_IMAGE=
  BOOT_SCREEN_OPTIONS=
  SECURE_BOOT_SIGN=0
  SECURE_BOOT_SETUP_MODE=0
  SECURE_BOOT_ENROLL=manual
  SECURE_BOOT_KEY_FILE=
  SECURE_BOOT_CERT_FILE=
  SELF_DIR=$ROOT/installer/bin
  PACKAGE_LOCK=$TMP/packages.lock
  REPO_NAME=kibaos-core
  REPO_URL=file:///var/cache/kibaos/repo
  REPO_FINGERPRINT=
  : >"$PACKAGE_LOCK"
  : >"$CALLS"
  KIBAOS_HW_ROOT=$hwroot
  kibaos_hw_detect
  eval "$partition_stage"
  eval "$format_stage"
  eval "$mount_stage"
  # What mkinitcpio -P writes onto the ESP: the kernel, every microcode and
  # the initramfs the entries name.
  for artifact in vmlinuz-linux initramfs-linux.img intel-ucode.img amd-ucode.img; do
    install -m 0644 /dev/null "$MOUNTPOINT/boot/$artifact"
  done
  eval "$bootloader_stage"
  # Every command the stages asked for, kept beside the target they wrote, so
  # the assertions below name the run they belong to.
  cp "$CALLS" "$sandbox/calls"
}

boot_wipe "$TMP/generic-run" "$TMP/generic"
boot_wipe "$TMP/mac-run" "$TMP/air41"

# The layout the installer asks for: one ESP of the documented type, big
# enough for a kernel, a microcode image, an initramfs and the rollback copy
# of all three, formatted FAT32 and mounted where the bootloader step looks.
esp_new=$(grep -o -- '--new=1:[^ ]*' "$TMP/generic-run/calls" | head -1)
esp_size=${esp_new##*:+}
case $esp_size in
  *GiB) esp_mib=$(( ${esp_size%GiB} * 1024 )) ;;
  *MiB) esp_mib=${esp_size%MiB} ;;
  *) esp_mib=0 ;;
esac
(( esp_mib >= 512 )) ||
  fail "the EFI system partition the installer creates is '${esp_new:-none}', which is smaller than the 512 MiB an Apple firmware is documented to need and the 1 GiB Arch recommends (ArchWiki EFI system partition, 'Create the partition')"
grep -Fq -- '--typecode=1:ef00' "$TMP/generic-run/calls" ||
  fail 'the ESP is not created with the EFI system partition type, so Apple firmware does not list it'
grep -Eq '^mkfs\.fat -F 32 ' "$TMP/generic-run/calls" ||
  fail 'the ESP is not formatted FAT32, the only file system Apple firmware reads without a driver'
grep -Fq -- "mount /dev/kibaos-test-disk1 $TMP/generic-run/target/boot" "$TMP/generic-run/calls" ||
  fail 'the ESP is not mounted at <target>/boot, where the bootloader step writes and where systemd-boot reads its entries'

# The loader: bootctl, against that ESP, with no firmware boot variable.
grep -Fq -- "bootctl --root=$TMP/generic-run/target --esp-path=/boot --no-variables install" \
  "$TMP/generic-run/calls" ||
  fail 'the bootloader step does not install systemd-boot into the mounted ESP with --no-variables'
# And after the ESP is mounted: bootctl writes into the filesystem at
# --esp-path, so a run before the mount puts the loader on the root file
# system and leaves the ESP without one.
mount_at=$(grep -n "mount /dev/kibaos-test-disk1 $TMP/generic-run/target/boot" \
  "$TMP/generic-run/calls" | head -1 | cut -d: -f1)
bootctl_at=$(grep -n 'bootctl --root=' "$TMP/generic-run/calls" | head -1 | cut -d: -f1)
(( ${mount_at:-0} > 0 && ${bootctl_at:-0} > mount_at )) ||
  fail 'the bootloader step does not run after the ESP is mounted, so systemd-boot is written to the root file system instead of the ESP'
if [[ -e $TMP/firmware-boot-variable ]]; then
  fail 'the bootloader step wrote a firmware boot variable. Apple firmware does not honour one, and a Mac that ignores it needs the fallback loader instead'
fi
for esp in "$TMP/generic-run/target/boot" "$TMP/mac-run/target/boot"; do
  [[ -e $esp/EFI/BOOT/BOOTX64.EFI ]] ||
    fail "no \\EFI\\BOOT\\BOOTX64.EFI on the ESP at $esp. Apple firmware lists only that path, so without it the installed Mac does not boot when the stick is out"
  [[ -e $esp/EFI/systemd/systemd-bootx64.efi ]] ||
    fail "no \\EFI\\systemd\\systemd-bootx64.efi on the ESP at $esp"
done
# And the install's own check looks for it, so a bootctl that did not write it
# is a failed install rather than a system that boots nowhere.
grep -Fq -- '$MOUNTPOINT/boot/EFI/BOOT/BOOTX64.EFI' "$INSTALL" ||
  fail 'the post-install verification no longer requires the UEFI fallback loader'

# The entries: loader.conf names the default, and the entry names the kernel
# and initramfs that mkinitcpio wrote onto the same ESP.
for run_dir in "$TMP/generic-run" "$TMP/mac-run"; do
  boot=$run_dir/target/boot
  grep -Fxq 'default kibaos.conf' "$boot/loader/loader.conf" ||
    fail "loader.conf at $boot does not make kibaos.conf the default entry, so the Mac boots whatever systemd-boot picks"
  grep -Fxq 'editor no' "$boot/loader/loader.conf" ||
    fail "loader.conf at $boot leaves the boot entry editor enabled"
  entry=$boot/loader/entries/kibaos.conf
  [[ -r $entry ]] || fail "no loader entry at $entry"
  grep -Fxq 'linux /vmlinuz-linux' "$entry" ||
    fail "the entry at $entry does not name /vmlinuz-linux, the kernel on this ESP"
  grep -Fxq 'initrd /initramfs-linux.img' "$entry" ||
    fail "the entry at $entry does not name /initramfs-linux.img"
  grep -Eq '^options .*root=UUID=4f1c2b3d-0000-4000-8000-000000000001' "$entry" ||
    fail "the entry at $entry does not carry the installed root UUID"
  grep -Eq '^options .*rootflags=subvol=@' "$entry" ||
    fail "the entry at $entry does not name the btrfs subvolume the system is on"
  grep -Fq 'linux /kibaos-rollback/factory/vmlinuz-linux' "$boot/loader/entries/kibaos-rollback.conf" ||
    fail "the rollback entry at $boot does not name the factory kernel"
done

# --- case B: a disk macOS is still on ------------------------------------
#
# `alongside` adds a partition and reuses the ESP that is already there. It
# must not format that ESP - doing so takes macOS's boot files with it - and
# it must not fill it either: a Mac's ESP is ~200 MB and the install puts a
# kernel, a microcode image, an initramfs and a rollback copy of all three
# on it.

MODE=execute
LAYOUT=alongside
FILESYSTEM=btrfs
LUKS=0
TARGET=/dev/kibaos-test-disk
MOUNTPOINT=$TMP/alongside/target
TARGET_MOUNTED=0
ALONGSIDE_ESP=$(existing_esp "$TARGET")
[[ $ALONGSIDE_ESP == /dev/kibaos-test-disk1 ]] ||
  fail "the ESP on a disk with macOS on it was found as '$ALONGSIDE_ESP', so the installer would add a second ESP the firmware may not list"
ESP_PART=$ALONGSIDE_ESP
ROOT_PART=/dev/kibaos-test-disk9
ROOT_DEVICE=$ROOT_PART
SWAP_FILE=
: >"$CALLS"
eval "$format_stage" 2>"$TMP/alongside.log"
eval "$mount_stage" 2>>"$TMP/alongside.log"
cp "$CALLS" "$TMP/alongside/calls"
grep -Eq '^mkfs\.fat' "$TMP/alongside/calls" &&
  fail 'alongside formatted the ESP it shares with macOS, which destroys the boot files of the system already on the disk'
grep -Fq "mount $ALONGSIDE_ESP $MOUNTPOINT/boot" "$TMP/alongside/calls" ||
  fail 'alongside does not mount the existing ESP at <target>/boot, so the bootloader step writes to a directory on the root file system'
grep -Fq -- 'keeping the existing EFI system partition' "$TMP/alongside.log" ||
  fail 'the installer no longer says it keeps the existing ESP, which is the one promise this path makes'

# The room on it, which the install has to check before it fills the ESP: a
# Mac's ESP is ~200 MB, an empty install needs most of that, and the copy
# that fails is the one that leaves a half-written loader behind.
if ! declare -F alongside_esp_room >/dev/null; then
  fail 'the alongside path does not check how much room is left on the EFI system partition it shares. A Mac with macOS keeps ~200 MB there, and a kernel, an initramfs, a microcode image and their rollback copies do not fit when other systems already have files on it. The install finds out when the ESP is full, after the whole root has been copied.'
else
  # df is the reader: /dev/kibaos-test-disk1 is not a file system here, and
  # the number it would report is the only thing this needs from it.
  df_for() {
    local bytes=$1
    cat >"$TMP/bin/df" <<STUB
#!$BASH_BIN
printf '%s %s\n' "\${0##*/}" "\$*" >>"$CALLS"
printf 'Avail\n%s\n' "$bytes"
STUB
    chmod 0755 "$TMP/bin/df"
  }
  df_for 171966464   # 164 MiB free, the shape of an Apple ESP with macOS on it
  if ( alongside_esp_room "$TMP/alongside/target/boot" ) >/dev/null 2>"$TMP/room.out"; then
    fail 'alongside accepted an EFI system partition with 164 MiB free, and the install puts more than that on it'
  fi
  grep -Fq '171966464' "$TMP/die-message" ||
    fail 'the refusal does not say how much room the shared EFI system partition has, so nobody can tell whether the install fits'
  grep -Fq 'EFI system partition' "$TMP/die-message" ||
    fail 'the refusal does not name the EFI system partition as the thing that is full'
  df_for 734003200   # 700 MiB free: room for the kernel, the initramfs and the copy
  ( alongside_esp_room "$TMP/alongside/target/boot" ) >/dev/null 2>"$TMP/room-ok.out" ||
    fail 'alongside refused an EFI system partition with 700 MiB free'
  grep -Fq '734003200' "$TMP/room-ok.out" ||
    fail 'the install does not say how much room the shared ESP has when there is enough'
  df_for 171966464
  # And the mount stage asks it, or a check nobody runs is a comment.
  grep -Fq 'alongside_esp_room "$MOUNTPOINT/boot"' <<<"$mount_stage" ||
    fail 'the mount stage does not check the room on the shared ESP, so the check above never runs during an install'
  # The plan says it too, before anybody approves an install onto that disk.
  MODE=dry-run
  plan=$(eval "$format_stage"; eval "$mount_stage" 2>&1)
  grep -Eq 'at least [0-9]+ bytes free on the EFI system partition' <<<"$plan" ||
    fail 'the plan for an alongside install does not say the shared ESP has to have room, so the check is a surprise at the end of an install'
fi

# --- case C: the kernel command line of this Mac --------------------------
#
# The live entries carry pci=nomsi for the 2011 Airs; the installed system
# has to carry it too, or Wi-Fi freezes the machine after the reboot, on a
# machine with no other network.
mac_options=$(sed -n '/^options /p' "$TMP/mac-run/target/boot/loader/entries/kibaos.conf")
grep -Fq 'pci=nomsi' <<<"$mac_options" ||
  fail "the installed kernel command line on a MacBookAir4,1 is '$mac_options' and does not carry pci=nomsi. Its BCM43224 Wi-Fi freezes the machine once Wi-Fi is used (ArchWiki Broadcom wireless, 'Crashes on older Apple hardware'), and this machine has no Ethernet, so the installed system has no network at all"
grep -Fq 'pci=nomsi' "$TMP/mac-run/target/boot/loader/entries/kibaos-rollback.conf" ||
  fail 'the rollback entry for a MacBookAir4,1 does not carry pci=nomsi, so the one entry somebody reaches when an update broke the machine freezes on Wi-Fi'
generic_options=$(sed -n '/^options /p' "$TMP/generic-run/target/boot/loader/entries/kibaos.conf")
if grep -Fq 'pci=nomsi' <<<"$generic_options"; then
  fail "pci=nomsi reached a machine that is not a 2011 Air ('$generic_options'). It turns message-signalled interrupts off for every device in the machine, which is a real change for hardware that does not need it"
fi

# --- case D: no Secure Boot on this machine -------------------------------
#
# A 2011 Mac has no T2, so no Secure Boot and nothing to sign. Nothing may
# refuse the install over it, and nothing may require a key.
if grep -Eq 'die .*(Secure Boot (is required|must be (on|enabled|disabled))|sbsign is required)' "$INSTALL"; then
  fail 'the installer refuses a machine over Secure Boot. This Mac has none, and a refusal there is an install that cannot start'
fi
grep -Fq 'Continuing without signing' "$INSTALL" ||
  fail 'the installer no longer says that a machine whose Secure Boot state it cannot read still installs'
grep -Fq 'if (( SECURE_BOOT_SIGN )); then' "$INSTALL" ||
  fail 'the signing path is no longer conditional, so a machine with no key would need one'

# --- case E: the keyboard at the unlock prompt ----------------------------
#
# An encrypted install asks for the passphrase before the system is up, with
# only the initramfs. The 2011 Air's keyboard and trackpad are USB, which the
# keyboard hook carries; it has to be in the installed hook list, before the
# hook that asks.
luks_hooks_list=$(engine_stage '  luks_hook_list=(base systemd' 'luks_hooks="${luks_hook_list[*]}"')
LUKS=1
BOOT_SCREEN=0
VCONSOLE_XKB=
eval "$luks_hooks_list"
[[ -n ${luks_hooks:-} ]] || fail 'the installer no longer builds a hook list for an encrypted install'
grep -Eq '(^| )keyboard( |$)' <<<"$luks_hooks" ||
  fail "the encrypted install's hook list is '$luks_hooks' and has no keyboard hook, so the installed Mac cannot type its passphrase"
grep -Eq '(^| )sd-encrypt( |$)' <<<"$luks_hooks" ||
  fail "the encrypted install's hook list is '$luks_hooks' and does not unlock the disk with sd-encrypt"
keyboard_at=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "keyboard") print i }' <<<"$luks_hooks")
block_at=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "sd-encrypt") print i }' <<<"$luks_hooks")
(( keyboard_at < block_at )) ||
  fail "the hook list '$luks_hooks' asks for the passphrase before it has the keyboard"
grep -Fq 'HOOKS=(${luks_hooks})' "$INSTALL" ||
  fail 'the encrypted install no longer writes that hook list into the installed mkinitcpio.conf'

# --- case F: what the copied system must not keep -------------------------
#
# The install copies the live root, so every file that only the medium needs
# has to go. The one this case starts with is the account: a passwordless
# liveuser in wheel, made at every boot, beside the account the install asked
# for. The rest is the medium's session and its route into root.
#
# The target below is built from the live tree itself - the units, the
# sysusers file, the autostart script - so a file renamed there is a missing
# fixture here rather than an assertion that stopped matching.
install -d "$TMP/scrub-target/etc/systemd/system/multi-user.target.wants" \
  "$TMP/scrub-target/home/liveuser" "$TMP/scrub-target/etc/ssh" \
  "$TMP/scrub-target/etc/sudoers.d"
live_only=(
  etc/sysusers.d/kibaos-live.conf
  etc/tmpfiles.d/kibaos-live.conf
  etc/polkit-1/rules.d/49-kibaos-live-installer.rules
  etc/systemd/system/kibaos-live-desktop.service
  etc/systemd/system/kibaos-live-installer.service
  etc/systemd/system/kibaos-installer-flag.path
  etc/systemd/system/kibaos-installer-flag.service
  etc/systemd/system/kibaos-installer-autostart.service
  etc/systemd/system/kibaos-installer-serial.service
  etc/systemd/system/getty@tty1.service.d/autologin.conf
  usr/local/sbin/kibaos-live-desktop
  usr/local/sbin/kibaos-installer-flag
  usr/local/sbin/kibaos-recovery-screen
  usr/local/sbin/kibaos-installer-autostart
  usr/local/bin/kibaos-installer-launch
  usr/share/applications/kibaos-installer.desktop
)
for path in "${live_only[@]}"; do
  [[ -e $AIROOTFS/$path ]] || fail "the live tree no longer carries $path, so this fixture is checking nothing"
  install -Dm0644 "$AIROOTFS/$path" "$TMP/scrub-target/$path"
done
# Made while the image is built, so it is not in the tree to copy.
printf '%s\n' '%wheel ALL=(ALL) NOPASSWD: ALL' >"$TMP/scrub-target/etc/sudoers.d/g_wheel"
# And the links that enable them at boot.
for unit in kibaos-live-desktop kibaos-installer-autostart kibaos-installer-serial; do
  ln -s "/etc/systemd/system/$unit.service" \
    "$TMP/scrub-target/etc/systemd/system/multi-user.target.wants/$unit.service"
done
ln -s /etc/systemd/system/kibaos-installer-flag.path \
  "$TMP/scrub-target/etc/systemd/system/multi-user.target.wants/kibaos-installer-flag.path"
cat >"$TMP/scrub-target/etc/passwd" <<'PASSWD'
root:x:0:0::/root:/bin/bash
liveuser:x:1000:1000::/home/liveuser:/bin/bash
PASSWD
printf '%s\n' 'HOOKS=(base udev archiso)' >"$TMP/scrub-target/etc/mkinitcpio.conf"
printf '%s\n' keep >"$TMP/scrub-target/etc/ssh/sshd_config"
printf '%s\n' live >"$TMP/scrub-target/home/liveuser/notes.txt"

MODE=execute
MOUNTPOINT=$TMP/scrub-target
eval "$scrub"
scrub_live_identity

for path in "${live_only[@]}" \
  etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service \
  etc/systemd/system/multi-user.target.wants/kibaos-installer-flag.path \
  etc/systemd/system/multi-user.target.wants/kibaos-installer-autostart.service \
  etc/systemd/system/multi-user.target.wants/kibaos-installer-serial.service \
  etc/sudoers.d/g_wheel \
  home/liveuser; do
  gone "$TMP/scrub-target/$path" ||
    fail "the copied system still has $path, which only the medium needs"
done
grep -q '^liveuser:' "$TMP/scrub-target/etc/passwd" &&
  fail 'the copied system still has the passwordless live account'
grep -q '^root:' "$TMP/scrub-target/etc/passwd" ||
  fail 'the scrub removed the account the install asked for'
grep -Fxq keep "$TMP/scrub-target/etc/ssh/sshd_config" ||
  fail "the scrub removed a file that is not only the medium's"
grep -Eq '^HOOKS=\(base systemd autodetect' "$TMP/scrub-target/etc/mkinitcpio.conf" ||
  fail 'the copied system still has the live hook set'

# The particular one that reaches a screen after the reboot: the medium's
# installer unit is enabled at boot with a condition that is true on an
# installed system - the installed command line carries no kibaos.installer= at
# all - and it holds /dev/tty1, which is the virtual terminal greetd draws the
# login screen on (/etc/greetd/kibaos.toml, vt = 1), with TTYReset and
# TTYVHangup on it.
if ! gone "$TMP/scrub-target/etc/systemd/system/kibaos-installer-autostart.service"; then
  fail "the installed system keeps the medium's installer unit. Its condition is true when the command line carries no kibaos.installer=, which is exactly the installed command line, so at every boot it takes /dev/tty1, resets it and hangs it up, and that is the terminal greetd draws the login screen on"
fi

(( failures == 0 )) || {
  printf 'test-mac-installed-boot: %s failed\n' "$failures" >&2
  exit 1
}
echo 'test-mac-installed-boot: PASS (ESP typed, sized and formatted; the Apple fallback loader and its entries written for the installed kernel; pci=nomsi on this Mac and only there; the shared ESP measured before it is filled; no live account, no live session and no installer route in the copied system)'
