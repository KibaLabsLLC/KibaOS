#!/usr/bin/env bash
# Check that a KibaOS installer medium is shaped like the one a 2011 Mac boots.
#
# The 2011 MacBook Air is Apple EFI and has no BIOS: its firmware enumerates
# the partitions of the disk it is handed, picks the one whose GPT type is
# C12A7328-F81F-11D2-BA4B-00A0C93EC93B, mounts the FAT file system in it
# and starts \EFI\BOOT\BOOTX64.EFI from that file system. Nothing else on the
# medium exists for it: not the El Torito catalogue, not the ISO 9660 tree, not
# a boot sector. So every check below reads the medium's partition table and the
# file system inside the EFI System Partition, and the ISO 9660 tree is read
# only for what a machine that mounts the medium sees.
#
# Five things are asserted, and each one has been the thing that stopped a
# machine:
#
#   1. a GPT, because that is the table the firmware reads;
#   2. a partition of type C12A7328-..., because that is the one it picks;
#   3. FAT32 in it, because that is what archiso asks mkfs.fat for once the
#      kernel and the initramfs are copied into the partition, so a FAT16 ESP
#      is an ESP that does not hold them;
#   4. EFI/BOOT/BOOTX64.EFI in it, because that is the only path the
#      firmware falls back to;
#   5. every boot entry's kernel and initramfs in it, because systemd-boot can
#      read nothing but the file system it was started from: the entries name
#      /arch/boot/x86_64/..., and those files have to be inside the ESP, not
#      beside it in the ISO 9660 tree where only a mounted medium sees them.
#
# An existing medium can be checked by naming it:
#
#   KIBAOS_MAC_BOOT_MEDIUM=/path/to/kibaos-installer.iso ./test-mac-boot-media.sh
#
# With no medium named, one is built here: the profile's own efiboot/ menu, in
# an ESP sized the way mkarchiso sizes it, appended to an ISO 9660 image with
# the options mkarchiso passes. That needs mkfs.fat (dosfstools), mmd and mcopy
# (mtools) and xorriso, which every host that can build this profile already
# has - archiso refuses a UEFI boot mode whose host lacks mmd and mcopy - and a
# host without them skips that half by name instead of passing a medium it never
# looked inside.
#
# The four ways this medium has gone wrong are then made from it, and each has
# to be caught by the check it belongs to: no BOOTX64.EFI in the partition, a
# partition of type Microsoft basic data, a FAT16 partition, and a default entry
# that names a file the partition does not carry. A guard that has only ever
# passed is a guard nobody has seen fail.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
PROFILE=$ROOT/installer/archiso
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT

# C12A7328-F81F-11D2-BA4B-00A0C93EC93B and EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
# in the mixed-endian order a GPT entry stores them.
ESP_GUID=28732ac11ff8d211ba4b00a0c93ec93b
BASIC_DATA_GUID=ebd0a0a2b9e5443387c068b6b72699c7

fail() { printf 'mac boot media: %s\n' "$*" >&2; exit 1; }

hex_of() { od -An -v -tx1 -- | tr -d ' \n'; }
hex_at() { od -An -v -tx1 -j "$2" -N "$3" -- "$1" 2>/dev/null | tr -d ' \n'; }

# Escape a hex string so printf %b writes those bytes.
escaped() {
  local hex=$1 out= i
  for (( i = 0; i + 2 <= ${#hex}; i += 2 )); do
    printf -v out '%s\\x%s' "$out" "${hex:i:2}"
  done
  printf '%b' "$out"
}

# A little-endian unsigned integer, the way the GPT and the FAT store numbers.
le() {
  local file=$1 offset=$2 count=$3 value=0 index=0 byte
  while IFS= read -r byte; do
    value=$(( value + byte * (1 << (8 * index)) ))
    index=$(( index + 1 ))
  done < <(od -An -v -tu1 -j "$offset" -N "$count" -- "$file" |
    tr -s ' ' '\n' | sed '/^$/d')
  printf '%s\n' "$value"
}

# The GPT entry of the EFI system partition: "start end", or nothing.
esp_partition() {
  local iso=$1 entries_lba entry_count entry_size entry base
  entries_lba=$(le "$iso" 584 8)
  entry_count=$(le "$iso" 592 4)
  entry_size=$(le "$iso" 596 4)
  for (( entry = 0; entry < entry_count; entry++ )); do
    base=$(( entries_lba * 512 + entry * entry_size ))
    [[ $(hex_at "$iso" "$base" 16) == "$ESP_GUID" ]] || continue
    printf '%s %s\n' "$(le "$iso" $(( base + 32 )) 8)" \
      "$(le "$iso" $(( base + 40 )) 8)"
    return 0
  done
  return 1
}

FAT_DATA_OFF=0
FAT_CLUSTER_BYTES=0
FAT_CLUSTER_SECTORS=0
FAT_FAT_OFF=0
FAT_ROOT=0

fat_geometry() {
  local img=$1 bps sectors_per_cluster reserved fats_per_disk sectors_per_fat
  bps=$(le "$img" 11 2)
  sectors_per_cluster=$(le "$img" 13 1)
  reserved=$(le "$img" 14 2)
  fats_per_disk=$(le "$img" 16 1)
  sectors_per_fat=$(le "$img" 36 4)
  FAT_ROOT=$(le "$img" 44 4)
  FAT_CLUSTER_SECTORS=$sectors_per_cluster
  FAT_CLUSTER_BYTES=$(( bps * sectors_per_cluster ))
  FAT_FAT_OFF=$(( reserved * bps ))
  FAT_DATA_OFF=$(( (reserved + fats_per_disk * sectors_per_fat) * bps ))
  (( FAT_CLUSTER_BYTES > 0 ))
}

fat_chain() { # image, first cluster -> the clusters of that chain
  local img=$1 cluster=$2 next
  while :; do
    printf '%s\n' "$cluster"
    next=$(le "$img" $(( FAT_FAT_OFF + cluster * 4 )) 4)
    next=$(( next & 0x0FFFFFFF ))
    (( next >= 2 && next < 0x0FFFFFF8 )) || break
    cluster=$next
  done
}

# The characters of one LFN entry: 5, then 6, then 2 UTF-16LE code units.
utf16_string() {
  local hex=$1 out= unit i
  for (( i = 0; i + 4 <= ${#hex}; i += 4 )); do
    unit=${hex:i:4}
    if [[ $unit == 0000 || $unit == ffff ]]; then break; fi
    if [[ ${unit:2:2} != 00 ]]; then break; fi
    printf -v out '%s\\x%s' "$out" "${unit:0:2}"
  done
  printf '%b' "$out"
}

# The 8.3 name of a short directory entry, as hex.
sfn_name() {
  local base ext
  base=$(escaped "${1:0:16}")
  ext=$(escaped "${1:16:6}")
  while [[ $base == *' ' ]]; do base=${base% }; done
  while [[ $ext == *' ' ]]; do ext=${ext% }; done
  if [[ -n $ext ]]; then
    printf '%s.%s' "$base" "$ext"
  else
    printf '%s' "$base"
  fi
}

# Every entry of one directory: offset, attributes, first cluster, size, name.
fat_scan() { # image, first cluster
  local img=$1 first=$2 chain cluster off hex count index entry attr
  local size first_cluster long
  chain=$(fat_chain "$img" "$first")
  long=
  for cluster in $chain; do
    off=$(( FAT_DATA_OFF + (cluster - 2) * FAT_CLUSTER_BYTES ))
    hex=$(hex_at "$img" "$off" "$FAT_CLUSTER_BYTES")
    count=$(( ${#hex} / 64 ))
    for (( index = 0; index < count; index++ )); do
      entry=${hex:$(( index * 64 )):64}
      attr=$(( 16#${entry:22:2} ))
      if (( attr == 0x0F )); then
        long="$(utf16_string "${entry:2:20}${entry:28:24}${entry:56:8}")${long}"
        continue
      fi
      if [[ ${entry:0:2} == 00 ]]; then return 0; fi   # end of the directory
      if [[ ${entry:0:2} == e5 ]]; then                 # deleted
        long=
        continue
      fi
      size=$(( 16#${entry:62:2}${entry:60:2}${entry:58:2}${entry:56:2} ))
      first_cluster=$(( (16#${entry:42:2}${entry:40:2} << 16) |
        16#${entry:54:2}${entry:52:2} ))
      if [[ -n $long ]]; then
        printf '%s\t%s\t%s\t%s\t%s\n' "$(( off + index * 32 ))" "$attr" \
          "$first_cluster" "$size" "$long"
      else
        printf '%s\t%s\t%s\t%s\t%s\n' "$(( off + index * 32 ))" "$attr" \
          "$first_cluster" "$size" "$(sfn_name "${entry:0:22}")"
      fi
      long=
    done
  done
}

fat_list() { # image -> "F path" or "D path" for every entry below the root
  fat_geometry "$1" || return 1
  fat_walk "$1" "$FAT_ROOT" ""
}

fat_walk() {
  local img=$1 first=$2 prefix=$3 offset attr cluster size name
  while IFS=$'\t' read -r offset attr cluster size name; do
    [[ -n $name ]] || continue
    if [[ $name == . || $name == .. ]]; then continue; fi
    if (( attr & 0x10 )); then
      printf 'D %s%s\n' "$prefix" "$name"
      fat_walk "$img" "$cluster" "$prefix$name/"
    else
      printf 'F %s%s\n' "$prefix" "$name"
    fi
  done < <(fat_scan "$img" "$first")
}

fat_lookup() { # image, path -> "offset first-cluster size" for that name
  local img=$1 rest=$2 part cluster=$FAT_ROOT found offset attr
  local first_cluster size name
  while [[ -n $rest ]]; do
    part=${rest%%/*}
    if [[ $part == "$rest" ]]; then rest=; else rest=${rest#*/}; fi
    found=
    while IFS=$'\t' read -r offset attr first_cluster size name; do
      [[ $name == "$part" ]] || continue
      found="$offset $first_cluster $size"
      break
    done < <(fat_scan "$img" "$cluster")
    [[ -n $found ]] || return 1
    cluster=${found#* }
    cluster=${cluster%% *}
  done
  printf '%s\n' "$found"
}

fat_cat() { # image, path -> the bytes of that file
  local img=$1 path=$2 info cluster size member
  info=$(fat_lookup "$img" "$path") || return 1
  cluster=${info#* }
  cluster=${cluster%% *}
  size=${info##* }
  : >"$TMP/fat.cat"
  for member in $(fat_chain "$img" "$cluster"); do
    dd if="$img" bs=512 status=none \
      skip=$(( FAT_DATA_OFF / 512 + (member - 2) * FAT_CLUSTER_SECTORS )) \
      count="$FAT_CLUSTER_SECTORS" >>"$TMP/fat.cat"
  done
  head -c "$size" "$TMP/fat.cat"
}

# --- what a medium has to be ---------------------------------------------
check_medium() {
  local iso=$1 listing lowered esp_start esp_end loader_conf default_entry
  local name_path entry_text boot_key boot_path
  local cd001
  cd001=$(printf '%s' CD001 | hex_of)
  [[ -f $iso ]] || fail "medium does not exist: $iso"
  [[ $(hex_at "$iso" 32769 5) == "$cd001" ]] ||
    fail 'the medium is not an ISO 9660 image'
  # 1. The table the firmware reads.
  [[ $(hex_at "$iso" 512 8) == "$(printf '%s' 'EFI PART' | hex_of)" ]] ||
    fail 'the medium has no GPT, so no firmware can find a partition in it'
  # 2. The partition it picks, by type GUID.
  if ! read -r esp_start esp_end < <(esp_partition "$iso"); then
    fail 'the medium has no EFI system partition: no partition carries type C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
  fi
  # The firmware mounts the partition, so everything below is read from a copy
  # of it and not from the ISO 9660 tree beside it.
  dd if="$iso" of="$TMP/esp.img" bs=512 skip="$esp_start" \
    count="$(( esp_end - esp_start + 1 ))" status=none
  # 3. FAT32 in it.
  [[ $(hex_at "$TMP/esp.img" 82 5) == "$(printf '%s' FAT32 | hex_of)" ]] ||
    fail 'the EFI system partition is not FAT32'
  fat_geometry "$TMP/esp.img" ||
    fail 'the EFI system partition carries no readable FAT geometry'
  listing=$(fat_list "$TMP/esp.img") ||
    fail 'the file system in the EFI system partition cannot be read'
  [[ -n $listing ]] || fail 'the file system in the EFI system partition is empty'
  lowered=$(tr 'A-Z' 'a-z' <<<"$listing")
  # 4. The one path Apple firmware falls back to.
  if ! grep -Fxq 'f efi/boot/bootx64.efi' <<<"$lowered"; then
    fail 'the partition does not carry the fallback loader EFI/BOOT/BOOTX64.EFI'
  fi
  if ! grep -Fxq 'f loader/loader.conf' <<<"$lowered"; then
    fail 'the partition does not carry loader/loader.conf'
  fi
  # systemd-boot reads the menu from the partition it was started from, so the
  # copy read here is the one that decides what the machine does.
  loader_conf=$(fat_cat "$TMP/esp.img" loader/loader.conf) ||
    fail 'the partition carries no readable loader/loader.conf'
  if ! grep -Fxq 'editor no' <<<"$loader_conf"; then
    fail 'the boot editor is not disabled in the partition'
  fi
  default_entry=$(awk '$1 == "default" {print $2; exit}' <<<"$loader_conf")
  [[ -n $default_entry ]] || fail 'loader.conf names no default entry'
  # 5. The default entry, and every entry's kernel and initramfs, in the
  # partition.
  if ! grep -Fxq "f loader/entries/$(tr 'A-Z' 'a-z' <<<"$default_entry")" \
    <<<"$lowered"; then
    fail "the default entry $default_entry names is not in the partition"
  fi
  while IFS= read -r name_path; do
    [[ -n $name_path ]] || continue
    entry_text=$(fat_cat "$TMP/esp.img" "loader/entries/$name_path") ||
      fail "the partition carries no readable loader/entries/$name_path"
    if grep -Fq '%' <<<"$entry_text"; then
      fail "loader/entries/$name_path still carries an unexpanded placeholder"
    fi
    for boot_key in linux initrd; do
      while IFS= read -r boot_path; do
        [[ -n $boot_path ]] || continue
        boot_path=${boot_path#/}
        if ! grep -Fxq "f $(tr 'A-Z' 'a-z' <<<"$boot_path")" <<<"$lowered"; then
          fail "loader/entries/$name_path boots $boot_path, which the partition does not carry"
        fi
      done < <(awk -v key="$boot_key" '$1 == key && NF > 1 {print $2}' \
        <<<"$entry_text")
    done
  done < <(awk '$1 == "F" && $2 ~ /^loader\/entries\/[^/]+[.]conf$/ {
      sub(/^loader\/entries\//, "", $2); print $2 }' <<<"$listing")

  # A machine that mounts the medium instead of booting it reads the ISO 9660
  # tree, so the same files have to be there as well.
  bsdtar -tf "$iso" | sed 's#^\./##' >"$TMP/iso.list"
  if ! grep -Eiq '^EFI/BOOT/BOOTX64\.EFI$' "$TMP/iso.list"; then
    fail 'the ISO 9660 tree does not carry EFI/BOOT/BOOTX64.EFI'
  fi
  if ! grep -Fxq 'loader/loader.conf' "$TMP/iso.list"; then
    fail 'the ISO 9660 tree does not carry loader/loader.conf'
  fi
  while IFS= read -r name_path; do
    [[ -n $name_path ]] || continue
    if ! grep -Fxq "loader/entries/$name_path" "$TMP/iso.list"; then
      fail "the ISO 9660 tree does not carry loader/entries/$name_path"
    fi
  done < <(awk '$1 == "F" && $2 ~ /^loader\/entries\/[^/]+[.]conf$/ {
      sub(/^loader\/entries\//, "", $2); print $2 }' <<<"$listing")
  printf 'mac boot media: %s has a FAT32 ESP at LBA %s-%s with %s fallback loader\n' \
    "$(basename -- "$iso")" "$esp_start" "$esp_end" \
    "$(grep -Fxc 'f efi/boot/bootx64.efi' <<<"$lowered")"
}

# --- building one --------------------------------------------------------
build_medium() {
  local esp_tree=$TMP/build/esp isofs=$TMP/build/isofs entry size_kib img
  for tool in mkfs.fat mmd mcopy xorriso; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      printf 'mac boot media: SKIP (%s is needed to build a medium; name one with KIBAOS_MAC_BOOT_MEDIUM)\n' \
        "$tool"
      exit 0
    fi
  done
  install -d "$esp_tree/EFI/BOOT" "$esp_tree/loader/entries" \
    "$esp_tree/arch/boot/x86_64" "$isofs"
  # systemd-boot's binary at the path mkarchiso installs it at
  # (_make_common_bootmode_uefi.systemd-boot_copy_files). Its bytes are not
  # what is being checked here and the build would need Arch's packages.
  { printf 'MZ'; dd if=/dev/zero bs=1024 count=120 status=none; } \
    >"$esp_tree/EFI/BOOT/BOOTX64.EFI"
  # The profile's own menu, with the substitutions mkarchiso makes.
  menu() {
    sed -e 's|%ARCHISO_LABEL%|KIBAOS|g' -e 's|%ARCHISO_UUID%|0123456789abcdef|g' \
      -e 's|%INSTALL_DIR%|arch|g' -e 's|%KERNEL_PARAMS%||g' -e 's|%ARCH%|x86_64|g' "$1"
  }
  menu "$PROFILE/efiboot/loader/loader.conf" >"$esp_tree/loader/loader.conf"
  for entry in "$PROFILE"/efiboot/loader/entries/*.conf; do
    menu "$entry" >"$esp_tree/loader/entries/${entry##*/}"
  done
  # Kernel and initramfs, inside the partition at the paths the entries name.
  # Smaller than the real ones and still above the size at which archiso stops
  # copying them into the FAT image, which is what makes it FAT32.
  dd if=/dev/zero of="$esp_tree/arch/boot/x86_64/vmlinuz-linux" \
    bs=1M count=8 status=none
  dd if=/dev/zero of="$esp_tree/arch/boot/x86_64/initramfs-linux.img" \
    bs=1M count=32 status=none
  cp -a "$esp_tree/." "$isofs/"
  install -d "$isofs/arch/x86_64"
  dd if=/dev/zero of="$isofs/arch/x86_64/airootfs.sfs" bs=1M count=1 status=none
  # The size and the file system mkarchiso asks for: every efiboot file plus
  # 8 MiB, in whole MiB (_make_efibootimg), and FAT32 from 36864 KiB up.
  size_kib=$(du -bcs -- "$esp_tree/EFI" "$esp_tree/loader" \
    "$esp_tree/arch/boot/x86_64/vmlinuz-linux" \
    "$esp_tree/arch/boot/x86_64/initramfs-linux.img" |
    awk 'function ceil(x){return int(x)+(x>int(x))}
         END {print 1024*ceil(($1/1024+8192)/1024)}')
  (( size_kib >= 36864 )) ||
    fail "the synthetic payload is ${size_kib} KiB, under archiso's FAT32 threshold"
  img=$TMP/build/efiboot.img
  rm -f -- "$img"
  mkfs.fat -C -n ARCHISO_EFI -F 32 "$img" "$size_kib" >/dev/null
  mmd -i "$img" ::/EFI ::/loader ::/arch
  mmd -i "$img" ::/EFI/BOOT ::/loader/entries ::/arch/boot
  mmd -i "$img" ::/arch/boot/x86_64
  mcopy -i "$img" "$esp_tree/EFI/BOOT/BOOTX64.EFI" ::/EFI/BOOT/
  mcopy -i "$img" "$esp_tree/loader/loader.conf" ::/loader/
  mcopy -i "$img" "$esp_tree"/loader/entries/*.conf ::/loader/entries/
  mcopy -i "$img" "$esp_tree/arch/boot/x86_64/vmlinuz-linux" \
    "$esp_tree/arch/boot/x86_64/initramfs-linux.img" ::/arch/boot/x86_64/
  # The invocation mkarchiso builds with: the ISO 9660 tree, then the FAT image
  # appended as partition 2 of type C12A7328-..., with a real GPT
  # (-partition_offset 16, -appended_part_as_gpt) and the El Torito UEFI entry.
  xorriso -no_rc -as mkisofs \
    -iso-level 3 -full-iso9660-filenames -joliet -joliet-long -rational-rock \
    -volid KIBAOS -appid 'KibaOS installer' \
    -partition_offset 16 \
    -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$img" \
    -appended_part_as_gpt \
    -eltorito-alt-boot -e '--interval:appended_partition_2:all::' -no-emul-boot \
    -eltorito-catalog EFI/boot.cat \
    -output "$TMP/built.iso" "$isofs" >"$TMP/xorriso.log" 2>&1 ||
    fail 'xorriso could not build the synthetic medium'
}

# --- the four ways it has gone wrong -------------------------------------
mutant() { # medium -> a copy of it, at one path, to be patched
  rm -f -- "$TMP/mutant.iso"
  if ! cp --reflink=auto -- "$1" "$TMP/mutant.iso" 2>/dev/null; then
    cp -- "$1" "$TMP/mutant.iso"
  fi
  printf '%s\n' "$TMP/mutant.iso"
}

patched() { # file, offset, bytes as a printf %b string
  printf '%b' "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}

expect_failure() { # medium, the text the failure has to name
  local medium=$1 expected=$2 output
  if output=$(check_medium "$medium" 2>&1); then
    fail "a medium where ${expected} unexpectedly passed"
  fi
  if ! grep -Fq -- "$expected" <<<"$output"; then
    printf '%s\n' "$output" >&2
    fail "the failure did not name '${expected}'"
  fi
  printf 'mac boot media: caught %s\n' "$expected"
}

medium=${KIBAOS_MAC_BOOT_MEDIUM:-}
if [[ -n $medium ]]; then
  [[ $medium == /* ]] ||
    medium=$(cd -- "$(dirname -- "$medium")" && pwd -P)/$(basename -- "$medium")
  printf 'mac boot media: checking %s\n' "$medium"
else
  build_medium
  medium=$TMP/built.iso
  printf 'mac boot media: built %s\n' "$medium"
fi

check_medium "$medium"

read -r esp_start esp_end < <(esp_partition "$medium") ||
  fail 'the medium has no EFI system partition to mutate'
esp_img=$TMP/esp.img
dd if="$medium" of="$esp_img" bs=512 skip="$esp_start" status=none
fat_geometry "$esp_img" || fail 'the EFI system partition has no FAT geometry'

# 1. No fallback loader: the firmware finds a partition and nothing to start.
mutant_iso=$(mutant "$medium")
loader_offset=$(fat_lookup "$esp_img" EFI/BOOT/BOOTX64.EFI | cut -d' ' -f1)
[[ -n $loader_offset ]] || fail 'the partition has no BOOTX64.EFI to delete'
patched "$mutant_iso" "$(( esp_start * 512 + loader_offset ))" '\xe5'
expect_failure "$mutant_iso" 'the partition does not carry the fallback loader'

# 2. An ESP that carries the Microsoft basic data type instead, which is the
# type upstream writes for an image that also boots from a BIOS
# (`-isohybrid-gpt-basdat`): the firmware never looks at that partition.
mutant_iso=$(mutant "$medium")
entries_lba=$(le "$medium" 584 8)
entry_size=$(le "$medium" 596 4)
entry_index=0
esp_base=
while (( entry_index < 128 )); do
  base=$(( entries_lba * 512 + entry_index * entry_size ))
  if [[ $(hex_at "$medium" "$base" 16) == "$ESP_GUID" ]]; then
    esp_base=$base
    break
  fi
  entry_index=$(( entry_index + 1 ))
done
[[ -n $esp_base ]] || fail 'the medium has no EFI system partition to retype'
patched "$mutant_iso" "$esp_base" "$(escaped "$BASIC_DATA_GUID")"
expect_failure "$mutant_iso" 'no partition carries type C12A7328'

# 3. A FAT16 partition, which is what archiso makes when the kernel and the
# initramfs were not copied into it.
mutant_iso=$(mutant "$medium")
patched "$mutant_iso" "$(( esp_start * 512 + 82 ))" 'FAT16'
expect_failure "$mutant_iso" 'the EFI system partition is not FAT32'

# 4. A default entry that the partition does not carry. The menu has no
# timeout, so this is a machine that shows nothing at all.
mutant_iso=$(mutant "$medium")
read -r conf_offset conf_cluster conf_size <<<"$(fat_lookup "$esp_img" loader/loader.conf)"
[[ -n $conf_offset ]] || fail 'the partition has no loader.conf to edit'
conf_data=$(( FAT_DATA_OFF + (conf_cluster - 2) * FAT_CLUSTER_BYTES ))
# "default 08-kibaos-desktop.conf" -> "default 99-missing-entry-.conf", the
# same length, so the rest of the file keeps its place.
patched "$mutant_iso" "$(( esp_start * 512 + conf_data + 8 ))" '99-missing-entry-.conf'
expect_failure "$mutant_iso" 'names is not in the partition'

printf '%s\n' 'mac boot media test: PASS (GPT, EFI system partition, FAT32, fallback loader, kernel and initramfs in the partition)'
