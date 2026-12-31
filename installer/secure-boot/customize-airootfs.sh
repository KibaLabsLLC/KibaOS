#!/usr/bin/env bash
# Sign the live image's own boot chain with the per-image Secure Boot key that
# build-iso.sh generated for this build. mkarchiso runs this inside the
# airootfs chroot after pacstrap and before it copies systemd-boot and the
# kernel into the ISO and the EFI system partition, so the signed copies are
# the ones both the ISO tree and the ESP carry.
set -Eeuo pipefail

KEY=/etc/kibaos/secure-boot/db.key
CERT=/etc/kibaos/secure-boot/db.pem

# Remove any desktop entry, in any directory, whose file name or displayed
# name has Qt in it (for example Qt Linguist), and any visible entry whose
# displayed name or generic name says server, hardware, browser, utility or
# video capture. Helium is the one browser that stays. Packages are not
# uninstalled, and comments are not matched so unrelated apps stay.
remove_unwanted_desktop_entries() {
  local entry base name text entry_type no_display
  while IFS= read -r -d '' entry; do
    base=${entry##*/}
    case ${base,,} in *qt*) rm -f -- "$entry"; continue ;; esac
    name=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && $1 == "Name" { sub(/^[^=]*=/, ""); print }' "$entry")
    if printf '%s\n' "$name" | grep -Fiq 'qt'; then
      rm -f -- "$entry"
      continue
    fi
    case ${base,,} in *helium*) continue ;; esac
    entry_type=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && $1 == "Type" { print $2; exit }' "$entry")
    [[ -z $entry_type || $entry_type == Application ]] || continue
    no_display=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && $1 == "NoDisplay" { print tolower($2); exit }' "$entry")
    if [[ $no_display == true ]]; then continue; fi
    text=$(awk -F= '/^\[/ { in_main = ($0 == "[Desktop Entry]"); next }
      in_main && ($1 == "Name" || $1 == "GenericName") {
        sub(/^[^=]*=/, ""); print
      }' "$entry")
    if printf '%s\n' "$text" |
      grep -Eiq '(^|[^[:alnum:]])(server|hardware|browser|utility|utilities)([^[:alnum:]]|$)|video capture'; then
      rm -f -- "$entry"
    fi
  done < <(find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp \) -prune -o -type f -name '*.desktop' -print0 2>/dev/null)
}
remove_unwanted_desktop_entries

# A build with KIBAOS_SECURE_BOOT=0 carries no key and leaves the image
# unchanged. This is also how a reproducibility build opts out of per-build
# random key material.
if [[ ! -r $KEY && ! -r $CERT ]]; then
  exit 0
fi
[[ -r $KEY && -r $CERT ]] || {
  echo 'customize-airootfs: Secure Boot key and certificate are incomplete' >&2
  exit 1
}
for command in sbsign sbverify; do
  command -v "$command" >/dev/null || {
    echo "customize-airootfs: $command is required to sign the image boot chain" >&2
    exit 1
  }
done

sign_in_place() {
  local target=$1 temporary
  [[ -r $target ]] || return 0
  if sbverify --cert "$CERT" "$target" >/dev/null 2>&1; then
    return 0
  fi
  temporary=$(mktemp "${target}.sbsign.XXXXXX")
  if ! sbsign --key "$KEY" --cert "$CERT" --output "$temporary" "$target" >/dev/null 2>&1; then
    rm -f -- "$temporary"
    echo "customize-airootfs: could not sign $target" >&2
    return 1
  fi
  if ! sbverify --cert "$CERT" "$temporary" >/dev/null 2>&1; then
    rm -f -- "$temporary"
    echo "customize-airootfs: signature verification failed for $target" >&2
    return 1
  fi
  install -m 0644 "$temporary" "$target"
  rm -f -- "$temporary"
}

# systemd-boot is copied by mkarchiso into EFI/BOOT/BOOTX64.EFI after this
# script runs. The kernel is copied into the ISO tree and the FAT ESP after
# this script runs as well.
sign_in_place /usr/lib/systemd/boot/efi/systemd-bootx64.efi
sign_in_place /boot/vmlinuz-linux
