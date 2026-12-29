#!/usr/bin/env bash
# Inspect an already-built ArchISO without booting or modifying a target disk.
set -Eeuo pipefail

usage() {
  printf '%s\n' 'Usage: ci/verify-iso-structure.sh ISO [--full] [--require-gui]' >&2
}
ISO=${1:-}
FULL=0
REQUIRE_GUI=0
if [[ $# -gt 1 ]]; then
  for option in "${@:2}"; do
    case $option in
      --full) FULL=1 ;;
      --require-gui) REQUIRE_GUI=1; FULL=1 ;;
      *) usage; exit 2 ;;
    esac
  done
fi
[[ -n $ISO ]] || { usage; exit 2; }
[[ $ISO == /* ]] || ISO=$(readlink -f -- "$ISO")
[[ -f $ISO ]] || { echo "verify-iso-structure: ISO does not exist: $ISO" >&2; exit 1; }
command -v bsdtar >/dev/null 2>&1 || {
  echo 'verify-iso-structure: bsdtar is required' >&2
  exit 1
}

TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT

# The ESP, which is the part of this medium Apple firmware reads.
#
# Every check below reads the ISO 9660 tree and the El Torito catalogue, and
# that is what a PC firmware uses. The 2011 Mac this medium is for reads
# neither: it starts what the partitions of the written USB name, so it finds
# an EFI System Partition and the loader inside it, and neither of those is
# visible in the two views of the image below. archiso attaches efiboot.img
# as exactly that partition (`-appended_part_as_gpt` in
# _add_common_xorrisofs_options_uefi), so this reads the image's own
# partition table and then the boot sector of the partition it names. A medium
# that carries the loader in the ISO 9660 tree only looks correct to every
# check below and does not answer that firmware.
#
# A file that is not an ISO 9660 image is the tar-shaped fixture this script's
# own test builds, and there is nothing here for it to inspect.
bytes_at() { od -An -v -tx1 -j "$1" -N "$2" -- "$ISO" 2>/dev/null | tr -d ' \n'; }
hex_of() { od -An -v -tx1 -- | tr -d ' \n'; }
# A little-endian unsigned integer, the way the GPT header and its partition
# entries store every number.
le_number() {
  local offset=$1 count=$2 value=0 byte index=0
  while IFS= read -r byte; do
    value=$(( value + byte * (1 << (8 * index)) ))
    index=$(( index + 1 ))
  done < <(od -An -v -tu1 -j "$offset" -N "$count" -- "$ISO" |
    tr -s ' ' '\n' | sed '/^$/d')
  printf '%s\n' "$value"
}

if [[ $(bytes_at 32769 5) != "$(printf '%s' CD001 | hex_of)" ]]; then
  printf '%s\n' 'verify-iso-structure: ESP checks not applicable (this is not an ISO 9660 image)'
else
  [[ $(bytes_at 512 8) == "$(printf '%s' 'EFI PART' | hex_of)" ]] || {
    echo 'verify-iso-structure: the image has no GPT, so no firmware can find an EFI system partition in it' >&2
    exit 1
  }
  # The GPT header says where its partition-entry array is and how big one
  # entry is, so both are read rather than assumed.
  entries_lba=$(le_number 584 8)
  entry_count=$(le_number 592 4)
  entry_size=$(le_number 596 4)
  # C12A7328-F81F-11D2-BA4B-00A0C93EC93B, the type GUID of an EFI System
  # Partition, in the mixed-endian order an entry stores it.
  esp_type=28732ac11ff8d211ba4b00a0c93ec93b
  esp_start=
  esp_end=
  for (( entry = 0; entry < entry_count; entry++ )); do
    base=$(( entries_lba * 512 + entry * entry_size ))
    [[ $(bytes_at "$base" 16) == "$esp_type" ]] || continue
    esp_start=$(le_number $(( base + 32 )) 8)
    esp_end=$(le_number $(( base + 40 )) 8)
    break
  done
  [[ -n $esp_start ]] || {
    echo 'verify-iso-structure: the image has no EFI system partition, so the firmware this medium is for has nothing to start' >&2
    exit 1
  }
  # FAT32, because that is the size archiso asks for when an ESP carries the
  # kernel as well as the boot loader: `_make_efibootimg` passes `-F 32` once
  # the files it copies come to 36864 KiB or more, and mkfs.fat on its own
  # would not pick FAT32 below 512 MiB. An ESP holding the boot loader alone
  # stays below that and is FAT16, so this is also a statement that the kernel
  # and the initramfs are still in the partition the loader reads them from.
  [[ $(bytes_at $(( esp_start * 512 + 82 )) 5) == "$(printf '%s' FAT32 | hex_of)" ]] || {
    echo 'verify-iso-structure: the EFI system partition is not FAT32' >&2
    exit 1
  }
  # The loader inside it, which is the file the firmware is told to start.
  #
  # This half needs mtools, and every host that can build this profile has it:
  # `_validate_common_requirements_bootmode_uefi` refuses a UEFI boot mode
  # whose host lacks mmd and mcopy. So a host that cannot list the ESP says
  # so and fails, instead of passing an image it never looked inside.
  command -v mdir >/dev/null 2>&1 || {
    echo 'verify-iso-structure: mtools is required to list the EFI system partition' >&2
    exit 1
  }
  dd if="$ISO" of="$TMP/esp.img" bs=512 skip="$esp_start" \
    count="$(( esp_end - esp_start + 1 ))" 2>/dev/null
  esp_listing=$(mdir -b -i "$TMP/esp.img" ::/EFI/BOOT 2>/dev/null || true)
  grep -Fiq 'BOOTX64.EFI' <<<"$esp_listing" || {
    echo 'verify-iso-structure: the EFI system partition does not list EFI/BOOT/BOOTX64.EFI' >&2
    exit 1
  }
fi

listing="$TMP/iso.list"
bsdtar -tf "$ISO" | sed 's#^\./##' >"$listing"
# The loader in the UEFI fallback path. archiso installs systemd-boot's
# binary there as BOOTx64.EFI, and the check is case-insensitive because the
# copy firmware reads it from is the FAT file system in the ESP, where case
# does not decide which file a name means. The ISO 9660 copy beside it is for
# a machine that mounts the medium, not for a firmware that boots it.
grep -Eiq '^EFI/BOOT/BOOTX64\.EFI$' "$listing" || {
  echo 'verify-iso-structure: UEFI x86_64 fallback loader is missing' >&2
  exit 1
}
grep -Fxq 'loader/loader.conf' "$listing" || {
  echo 'verify-iso-structure: systemd-boot loader.conf is missing' >&2
  exit 1
}
grep -Eq '^loader/entries/[^/]+\.conf$' "$listing" || {
  echo 'verify-iso-structure: no systemd-boot entry was found' >&2
  exit 1
}
loader_conf=$(bsdtar -xOf "$ISO" loader/loader.conf)
grep -Fxq 'editor no' <<<"$loader_conf" || {
  echo 'verify-iso-structure: ISO boot editor is not disabled' >&2
  exit 1
}
secure_boot_build=0
if [[ -r $ISO.build-info ]]; then
  secure_boot_build=$(awk -F= '$1 == "secure_boot" {print $2; exit}' "$ISO.build-info")
  [[ -n $secure_boot_build ]] || secure_boot_build=0
  [[ $secure_boot_build == 0 || $secure_boot_build == 1 ]] || {
    echo 'verify-iso-structure: build-info has an invalid secure_boot value' >&2
    exit 1
  }
fi
if [[ $secure_boot_build == 1 ]]; then
  grep -Fxq 'secure-boot-enroll force' <<<"$loader_conf" || {
    echo 'verify-iso-structure: Secure Boot image does not enable automatic enrollment' >&2
    exit 1
  }
  for auth in PK KEK db; do
    grep -Fqx "loader/keys/auto/$auth.auth" "$listing" || {
      echo "verify-iso-structure: Secure Boot enrollment file is missing: $auth.auth" >&2
      exit 1
    }
  done
  if [[ -r $TMP/esp.img ]]; then
    esp_keys=$(mdir -b -i "$TMP/esp.img" ::/loader/keys/auto 2>/dev/null || true)
    for auth in PK KEK db; do
      grep -Fiq "$auth.AUTH" <<<"$esp_keys" || {
        echo "verify-iso-structure: EFI system partition is missing Secure Boot key $auth.auth" >&2
        exit 1
      }
    done
  fi
fi
# The entry firmware runs when the menu timeout expires. A default that names a
# file which is not there is a machine that shows nothing at all.
default_entry=$(awk '$1 == "default" {print $2; exit}' <<<"$loader_conf")
[[ -n $default_entry ]] && grep -Fqx "loader/entries/$default_entry" "$listing" || {
  echo 'verify-iso-structure: the default boot entry does not exist' >&2
  exit 1
}
entry=
entry_text=
while IFS= read -r candidate; do
  candidate_text=$(bsdtar -xOf "$ISO" "$candidate")
  if grep -Eq '^(linux|initrd)[[:space:]]' <<<"$candidate_text"; then
    entry=$candidate
    entry_text=$candidate_text
    break
  fi
done < <(grep -E '^loader/entries/[^/]+\.conf$' "$listing")
[[ -n $entry ]] || {
  echo 'verify-iso-structure: no kernel/initramfs live entry found' >&2
  exit 1
}
grep -Fq 'cow_spacesize=' <<<"$entry_text" || {
  echo 'verify-iso-structure: live entry has no bounded COW space option' >&2
  exit 1
}
# What the entries boot, and where from. systemd-boot reads these paths from
# the file system it was started from, which is the ESP, and archiso fills that
# ESP from the ISO 9660 tree (`_make_boot_on_fat` copies /boot there). An entry
# that names a kernel only one of the two carries is a menu that lists the
# installer and then loads nothing.
while IFS= read -r boot_entry; do
  boot_entry_text=$(bsdtar -xOf "$ISO" "$boot_entry")
  for boot_key in linux initrd efi; do
    while IFS= read -r boot_path; do
      [[ -n $boot_path ]] || continue
      boot_path=${boot_path#/}
      grep -Fqx "$boot_path" "$listing" || {
        echo "verify-iso-structure: ${boot_entry} boots $boot_path, which the image does not carry" >&2
        exit 1
      }
    done < <(awk -v key="$boot_key" '$1 == key && NF > 1 {print $2}' <<<"$boot_entry_text")
  done
done < <(grep -E '^loader/entries/[^/]+\.conf$' "$listing")

if (( FULL )); then
  command -v unsquashfs >/dev/null 2>&1 || {
    echo 'verify-iso-structure: unsquashfs is required for --full' >&2
    exit 1
  }
  squashfs=$(grep -E '^arch/[^/]+/airootfs\.sfs$' "$listing" | head -1)
  [[ -n $squashfs ]] || {
    echo 'verify-iso-structure: airootfs squashfs is missing' >&2
    exit 1
  }
  image="$TMP/airootfs.sfs"
  bsdtar -xOf "$ISO" "$squashfs" >"$image"
  contents="$TMP/airootfs.list"
  unsquashfs -l "$image" >"$contents"
  required_payload=(
    usr/local/sbin/kibaos-installer-start \
    usr/local/sbin/kibaos-installer-tui \
    usr/local/sbin/kibaos-install \
    usr/local/sbin/kibaos-verified-boot \
    usr/local/sbin/kibaos-recovery \
    usr/local/lib/kibaos/kibaos_verified_boot.py \
    usr/lib/initcpio/install/kibaos-verity \
    usr/local/lib/kibaos/kibaos-journal.sh \
    usr/local/lib/kibaos/kibaos-staging.sh \
    usr/local/lib/kibaos/kibaos-wifi.sh \
    usr/local/lib/kibaos/kibaos-keyboard.sh \
    opt/kibaos/repo/packages.lock \
    etc/kibaos-installer/snapshot
  )
  if grep -Fqx 'squashfs-root/etc/kibaos-installer/gui-enabled' "$contents"; then
    gui_enabled=1
    required_payload+=(
      usr/local/sbin/kibaos-installer-gui
      usr/local/sbin/kibaos-installer-gui-bridge
      usr/local/sbin/kibaos-recovery-gui
      usr/local/sbin/kibaos-recovery-install
      usr/local/sbin/kibaos-recovery-start
      usr/local/sbin/kibaos-recovery-hotkey
      usr/local/lib/kibaos/kibaos_recovery.py
      usr/local/lib/kibaos/kibaos_gui/__init__.py
      usr/local/lib/kibaos/kibaos_gui/app.py
      usr/local/lib/kibaos/kibaos_gui/bridge.py
      usr/local/lib/kibaos/kibaos_gui/flow.py
      etc/kibaos-installer/gui-release-manifest.json
    )
  else
    gui_enabled=0
  fi
  if (( REQUIRE_GUI && !gui_enabled )); then
    echo 'verify-iso-structure: requested GUI release but the ISO has no GUI marker' >&2
    exit 1
  fi
  for required in "${required_payload[@]}"; do
    grep -Fq "squashfs-root/$required" "$contents" || {
      echo "verify-iso-structure: missing live payload: $required" >&2
      exit 1
    }
  done
  if grep -Fqx 'squashfs-root/usr/local/sbin/kibaos-installer' "$contents"; then
    echo 'verify-iso-structure: legacy installer is present in the live image' >&2
    exit 1
  fi

  # The lock file is part of the release provenance, so verify it against the
  # package archives inside the final squashfs rather than trusting the
  # pre-mkarchiso staging directory. Extracting individual files with
  # unsquashfs keeps this gate bounded without materialising the whole live
  # filesystem a second time.
  lock_file="$TMP/packages.lock"
  unsquashfs -cat "$image" opt/kibaos/repo/packages.lock >"$lock_file" 2>"$TMP/lock.err" || {
    echo 'verify-iso-structure: cannot extract embedded packages.lock' >&2
    exit 1
  }
  lock_entries="$TMP/lock.entries"
  if ! awk '
    BEGIN { valid = 1; count = 0 }
    !/^#/ && NF {
      if (NF < 2 || $1 !~ /^[[:xdigit:]]{64}$/ || $2 !~ /^[^/]+[.]pkg[.]tar[.][^/]+$/) {
        valid = 0
        next
      }
      print $1 "\t" $2
      count++
    }
    END { exit !(valid && count > 0) }
  ' "$lock_file" >"$lock_entries"; then
    echo 'verify-iso-structure: embedded packages.lock is malformed' >&2
    exit 1
  fi
  if [[ $(cut -f2 "$lock_entries" | sort | uniq -d | head -1) ]]; then
    echo 'verify-iso-structure: embedded packages.lock contains duplicate archives' >&2
    exit 1
  fi

  # A detached signature sits beside the archive it signs and its name ends in
  # .pkg.tar.<compression>.sig, which the archive pattern matches as well. On an
  # unsigned image there are none, so the pattern was right until the first
  # signed one, where every signature read as a package the lock had not listed.
  mapfile -t embedded_packages < <(
    awk '$1 ~ /^squashfs-root\/opt\/kibaos\/repo\/[^/]+[.]pkg[.]tar[.][^/]+$/ &&
         $1 !~ /[.]sig$/ {
      sub(/^squashfs-root\/opt\/kibaos\/repo\//, "", $1)
      print $1
    }' "$contents"
  )
  mapfile -t embedded_signatures < <(
    awk '$1 ~ /^squashfs-root\/opt\/kibaos\/repo\/[^/]+[.]pkg[.]tar[.][^/]+[.]sig$/ {
      sub(/^squashfs-root\/opt\/kibaos\/repo\//, "", $1)
      print $1
    }' "$contents"
  )
  package_index=0
  while IFS=$'\t' read -r expected filename; do
    package_index=$((package_index + 1))
    matches=0
    for embedded in "${embedded_packages[@]}"; do
      [[ $embedded == "$filename" ]] && matches=$((matches + 1))
    done
    if (( matches != 1 )); then
      echo "verify-iso-structure: lock archive is not embedded exactly once: $filename" >&2
      exit 1
    fi
    package_file="$TMP/package-${package_index}.pkg"
    unsquashfs -cat "$image" "opt/kibaos/repo/$filename" >"$package_file" 2>"$TMP/package.err" || {
      echo "verify-iso-structure: cannot extract locked archive: $filename" >&2
      exit 1
    }
    actual=$(sha256sum "$package_file" | awk '{print $1}')
    [[ $actual == "$expected" ]] || {
      echo "verify-iso-structure: package checksum mismatch: $filename" >&2
      exit 1
    }
  done <"$lock_entries"
  # Partial signing is the dangerous state: it looks signed and is not. Either
  # the image carries a signature for every locked archive or it carries none.
  if (( ${#embedded_signatures[@]} )); then
    while IFS=$'\t' read -r _expected filename; do
      grep -Fqx -- "${filename}.sig" <(printf '%s\n' "${embedded_signatures[@]}") || {
        echo "verify-iso-structure: signed image is missing a signature: ${filename}.sig" >&2
        exit 1
      }
    done <"$lock_entries"
  fi
  for embedded in "${embedded_packages[@]}"; do
    grep -Fqx -- "$embedded" <(cut -f2 "$lock_entries") || {
      echo "verify-iso-structure: unlisted package archive in ISO: $embedded" >&2
      exit 1
    }
  done

  if (( REQUIRE_GUI )); then
    build_info="$ISO.build-info"
    [[ -r $build_info ]] || {
      echo 'verify-iso-structure: requested GUI release but build-info is missing' >&2
      exit 1
    }
    release_channel=$(awk -F= '$1 == "release_channel" {print $2}' "$build_info")
    [[ $release_channel == candidate || $release_channel == public ]] || {
      echo 'verify-iso-structure: requested GUI release must use candidate or public build channel' >&2
      exit 1
    }
    gui_release=$(awk -F= '$1 == "gui_release" {print $2}' "$build_info")
    [[ $gui_release == 1 ]] || {
      echo 'verify-iso-structure: requested GUI release but build-info is not GUI-enabled' >&2
      exit 1
    }
    expected_manifest_digest=$(awk -F= '$1 == "gui_manifest_sha256" {print $2}' "$build_info")
    [[ $expected_manifest_digest =~ ^[[:xdigit:]]{64}$ ]] || {
      echo 'verify-iso-structure: GUI build-info lacks a manifest digest' >&2
      exit 1
    }
    manifest_file="$TMP/gui-release-manifest.json"
    unsquashfs -cat "$image" etc/kibaos-installer/gui-release-manifest.json >"$manifest_file" 2>"$TMP/gui-manifest.err" || {
      echo 'verify-iso-structure: requested GUI release but its manifest is missing' >&2
      exit 1
    }
    actual_manifest_digest=$(sha256sum "$manifest_file" | awk '{print $1}')
    [[ $actual_manifest_digest == "$expected_manifest_digest" ]] || {
      echo 'verify-iso-structure: embedded GUI manifest digest does not match build-info' >&2
      exit 1
    }
    python3 - "$manifest_file" "$contents" <<'PY'
import json
import pathlib
import sys

manifest = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
contents = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
if not isinstance(manifest, dict):
    raise SystemExit("verify-iso-structure: embedded GUI manifest is not an object")
if manifest.get("schema") != 1 or manifest.get("release") != "0.2.0":
    raise SystemExit("verify-iso-structure: embedded GUI manifest is not a 0.2.0 candidate")
if manifest.get("status") != "candidate":
    raise SystemExit("verify-iso-structure: embedded GUI manifest is not marked candidate")
if "x86_64" not in manifest.get("architectures", []):
    raise SystemExit("verify-iso-structure: embedded GUI manifest omits x86_64")
expected_payload = {
    "installer/bin/kibaos-installer-gui",
    "installer/bin/kibaos-installer-gui-bridge",
    "installer/bin/kibaos-installer-start",
    "installer/bin/kibaos-recovery-gui",
    "installer/bin/kibaos-recovery-install",
    "installer/bin/kibaos-recovery-start",
    "installer/bin/kibaos-recovery-hotkey",
    "installer/bin/kibaos-verified-boot",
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
}
payload = manifest.get("payload")
if not isinstance(payload, list):
    raise SystemExit("verify-iso-structure: embedded GUI manifest payload is not a list")
payload_paths = {entry.get("path") for entry in payload if isinstance(entry, dict)}
if not expected_payload.issubset(payload_paths):
    raise SystemExit("verify-iso-structure: embedded GUI manifest omits required source payload")
for entry in payload:
    path = entry.get("path")
    if path.startswith("installer/bin/"):
        staged = "squashfs-root/usr/local/sbin/" + path.removeprefix("installer/bin/")
    elif path.startswith("installer/lib/"):
        staged = "squashfs-root/usr/local/lib/kibaos/" + path.removeprefix("installer/lib/")
    else:
        raise SystemExit(f"verify-iso-structure: unsupported GUI payload path: {path}")
    if staged not in contents:
        raise SystemExit(f"verify-iso-structure: GUI payload is not staged: {path}")
if sorted(manifest.get("runtime_packages", [])) != [
    "cage", "gtk4", "libadwaita", "python-cairo", "python-gobject", "ttf-jetbrains-mono"
]:
    raise SystemExit("verify-iso-structure: embedded GUI runtime closure is incomplete")
policy = manifest.get("public_release_policy")
if not isinstance(policy, dict) or policy.get("gui_in_0_1_0") is not False:
    raise SystemExit("verify-iso-structure: embedded GUI manifest does not exclude GUI from 0.1.0")
for key in (
    "artifact_signature_required",
    "full_profile_build_required",
    "physical_accelerated_runtime_required",
):
    if policy.get(key) is not True:
        raise SystemExit(f"verify-iso-structure: embedded GUI policy is not fail-closed for {key}")
PY
  fi
fi

if (( FULL )); then
  if (( REQUIRE_GUI )); then
    printf 'ISO structure verification: PASS (UEFI, boot policy, squashfs payload, GUI 0.2.0 marker)\n'
  else
    printf 'ISO structure verification: PASS (UEFI, boot policy, squashfs payload)\n'
  fi
else
  printf 'ISO structure verification: PASS (UEFI and boot policy; use --full for squashfs payload)\n'
fi
