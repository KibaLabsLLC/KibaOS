#!/usr/bin/env bash
# The medium's image mode: the product image, and the installer image.
#
# `live` is what ships today and must stay what it is. `installer` is the
# medium somebody writes to a USB to install KibaOS from, and it has to say so
# about itself in three places - the file name, the ISO's application id, and
# the title of the entry its boot menu runs - because that menu has no timeout,
# so its default entry is the only one that starts unless a key is held.
set -Eeuo pipefail
# These assertions are bare `diff` and `grep` under `set -e`, so a stale
# expectation ends the run with an exit code and not one word about where.
# Guarded on errexit still being on, because a non-zero exit inside a
# deliberate check is an expected result being collected, not an assertion.
trap 'case $- in *e*) printf "%s: line %s gave up: %s\n" "${0##*/}" "$LINENO" "$BASH_COMMAND" >&2 ;; esac' ERR

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# Staging reads every package through tools/generate-package-lock.sh, which
# needs bsdtar, so a host without it cannot run the path at all. Say that and
# stop: a skip with a reason, not a red run that looks like a broken mode.
if ! command -v bsdtar >/dev/null 2>&1; then
  echo 'installer image mode test: SKIP (bsdtar is not installed, and build-iso needs it to read the package archives)'
  exit 0
fi

install -d -m 0755 "$TMP/repo" "$TMP/package"
while IFS= read -r name; do
  [[ -n $name ]] || continue
  printf 'pkgname = %s\npkgver = 1.0-1\narch = any\n' "$name" \
    >"$TMP/package/.PKGINFO"
  bsdtar -cf "$TMP/repo/${name}-1.0-1-any.pkg.tar.zst" \
    -C "$TMP/package" .PKGINFO
done <"$ROOT/installer/expected-packages.txt"
printf '%s\n' 'local repository database' >"$TMP/repo/kibaos-core.db.tar.gz"
(cd "$TMP/repo" && sha256sum kibaos-core.db.tar.gz >SHA256SUMS)

stage() { # work root, then any extra environment for the build
  local work=$1
  shift
  env \
    KIBAOS_ARCH_SNAPSHOT=2026/07/12 \
    KIBAOS_REPO_DIR="$TMP/repo" \
    KIBAOS_ALLOW_UNSIGNED=1 \
    KIBAOS_INSTALLER_WORK_ROOT="$work" \
    "$@" \
    "$ROOT/installer/build-iso.sh" --stage-only
}

# A mode nothing builds stops the build before it stages anything, with the
# same kind of message the other settings give. The work root is untouched:
# a typo in an environment variable must not leave half a profile behind.
if stage "$TMP/work_invalid" KIBAOS_IMAGE_MODE=desktop >"$TMP/invalid.out" 2>&1; then
  echo 'an image mode nothing builds unexpectedly staged a profile' >&2
  exit 1
fi
grep -Fq 'build-iso: KIBAOS_IMAGE_MODE must be live or installer' \
  "$TMP/invalid.out"
[[ ! -e $TMP/work_invalid ]]

# And the desktop setting is validated the same way, before anything is staged.
if stage "$TMP/work_invalid_desktop" KIBAOS_LIVE_DESKTOP=2 \
    >"$TMP/invalid_desktop.out" 2>&1; then
  echo 'an invalid KIBAOS_LIVE_DESKTOP unexpectedly staged a profile' >&2
  exit 1
fi
grep -Fq 'build-iso: KIBAOS_LIVE_DESKTOP must be 0 or 1' "$TMP/invalid_desktop.out"
[[ ! -e $TMP/work_invalid_desktop ]]

# The default is `live`, and naming it changes nothing: the product image is
# the one that ships, so a build that says nothing and a build that says
# `live` have to be the same profile.
stage "$TMP/work_default" >/dev/null
stage "$TMP/work_live" KIBAOS_IMAGE_MODE=live >/dev/null
live_profile=$TMP/work_live/profile
# --no-dereference, because the enabled units are absolute symlinks and the
# libraries they name are not on the machine running the test.
if ! diff -r --no-dereference -- "$TMP/work_default/profile" "$live_profile"; then
  echo 'the live image depends on whether the mode was named' >&2
  exit 1
fi

# What the live image says, which is what the profile in the tree says. The
# installer writes to the staged copy only, so the tree still names the
# product image: a maintainer who edits the profile must not find the
# installer's name in it.
grep -Fxq 'iso_name="kibaos"' "$ROOT/installer/archiso/profiledef.sh"
grep -Fxq 'iso_name="kibaos"' "$live_profile/profiledef.sh"
grep -Fxq 'iso_application="KibaOS installer"' "$live_profile/profiledef.sh"
grep -Fxq 'title   KibaOS' \
  "$live_profile/efiboot/loader/entries/01-kibaos-gui.conf"
diff -q "$ROOT/installer/archiso/efiboot/loader/loader.conf" \
  "$live_profile/efiboot/loader/loader.conf"

# The installer image. The graphical installer is the entry the firmware runs,
# because loader.conf carries no timeout and so no menu: holding a key is the
# only way to reach the text, speech, safe-graphics, shell, serial and
# older-Mac entries, and every one of them is still there.
stage "$TMP/work_installer" KIBAOS_IMAGE_MODE=installer >/dev/null
installer_profile=$TMP/work_installer/profile
grep -Fxq 'iso_name="kibaos-installer"' "$installer_profile/profiledef.sh"
grep -Fxq 'iso_application="KibaOS installer"' \
  "$installer_profile/profiledef.sh"
grep -Fxq 'default 01-kibaos-gui.conf' \
  "$installer_profile/efiboot/loader/loader.conf"
[[ -r $installer_profile/efiboot/loader/entries/01-kibaos-gui.conf ]] || {
  echo 'the default boot entry of the installer image does not exist' >&2
  exit 1
}
grep -Fxq 'title   KibaOS installer' \
  "$installer_profile/efiboot/loader/entries/01-kibaos-gui.conf"
# The help screen looks for the QR matrix beside the installer libraries; a
# staged image that leaves it out renders the address only and never the code.
[[ -r $installer_profile/airootfs/usr/local/lib/kibaos/kibaos-qr-help ]] || {
  echo 'the staged image is missing the help QR matrix' >&2
  exit 1
}
cmp -s "$ROOT/installer/lib/kibaos-qr-help" \
  "$installer_profile/airootfs/usr/local/lib/kibaos/kibaos-qr-help" || {
  echo 'the staged help QR matrix differs from the source tree' >&2
  exit 1
}
for entry in gui text speech safe serial none; do
  grep -lq "kibaos.installer=$entry" \
    "$installer_profile"/efiboot/loader/entries/*.conf || {
    echo "the installer image lost the $entry boot entry" >&2
    exit 1
  }
done
# Every entry file the profile carries, by name, rather than the front ends it
# can start: a seventh entry added for one family of machines is exactly the
# file a hand-written list loses track of, and this names the one that went
# missing instead of only saying that something changed.
for entry_path in "$ROOT"/installer/archiso/efiboot/loader/entries/*.conf; do
  entry_name=${entry_path##*/}
  [[ -r $installer_profile/efiboot/loader/entries/$entry_name ]] || {
    echo "the installer image lost the $entry_name boot entry" >&2
    exit 1
  }
done

# The desktop, which an installer medium carries and the product image does
# not. Its package files are already on the medium, so the mode adds the
# package list, the repository stanza mkarchiso installs them from and the
# unit enabled at boot; the desktop's own boot entries are in both stagings,
# because a menu that hides an entry is a menu that has to be read to find out
# why, and the session itself says what the image is missing.
if grep -Fxq 'chromiumos-ash' "$live_profile/packages.x86_64"; then
  echo 'the live image carries the desktop' >&2
  exit 1
fi
if grep -Fq '[kibaos-core]' "$live_profile/pacman.conf"; then
  echo 'the live image points mkarchiso at the KibaOS repository' >&2
  exit 1
fi
if [[ -e $live_profile/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service ]]; then
  echo 'the live image enables the live desktop' >&2
  exit 1
fi
grep -Fxq 'chromiumos-ash' "$installer_profile/packages.x86_64"
grep -Fq '[kibaos-core]' "$installer_profile/pacman.conf"
[[ -L $installer_profile/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service ]] || {
  echo 'the installer image carries the desktop and never starts it' >&2
  exit 1
}

# The mode is those files and nothing else. An installer medium that also
# lost its text installer, its speech entry, its safe-graphics entry or its
# recovery shell is a machine with no way back from a failing install.
#
# loader.conf is not written at all: it already names the graphical entry, and
# the assertion above is what keeps that true, so it is equal in the two
# stagings and is not in this list. The enabled unit is here because only the
# medium that carries the desktop enables it.
changed=$(diff -rq --no-dereference -- "$live_profile" "$installer_profile" |
  sed -e "s|^Files $live_profile/||" -e 's| and .*||' \
    -e "s|^Only in $installer_profile/||" -e 's|: |/|' |
  LC_ALL=C sort || true)
expected=$'airootfs/etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service\nefiboot/loader/entries/01-kibaos-gui.conf\npackages.x86_64\npacman.conf\nprofiledef.sh'
[[ $changed == "$expected" ]] || {
  echo "the installer mode changed more than the files that name it:" >&2
  printf '%s\n' "$changed" >&2
  exit 1
}

# And the escape hatch: the desktop is the largest thing this medium can
# carry, so a build without the room for it has to be able to say no and get
# the installer it would have got before. The same staging with the desktop
# turned off is the live staging, package list, repository stanza and enabled
# unit included.
stage "$TMP/work_no_desktop" KIBAOS_IMAGE_MODE=installer KIBAOS_LIVE_DESKTOP=0 \
  >/dev/null
no_desktop_profile=$TMP/work_no_desktop/profile
diff -q "$live_profile/packages.x86_64" "$no_desktop_profile/packages.x86_64"
diff -q "$live_profile/pacman.conf" "$no_desktop_profile/pacman.conf"
[[ ! -e $no_desktop_profile/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service ]]

# The file mkarchiso writes, from the profile it is given, and the file the
# build looks for afterwards. The build reads the second name out of the staged
# profile, so the two cannot disagree; a build that searched for kibaos-*.iso
# while the profile called itself something else would find the live image an
# earlier run left in the output directory and publish that.
iso_file_name() { # staged profile
  (
    set -Eeuo pipefail
    iso_name= iso_version= arch=
    # mkarchiso declares these before it sources the profile, and a permission
    # table read as an indexed array is an arithmetic error.
    declare -A file_permissions=()
    . "$1/profiledef.sh"
    printf '%s-%s-%s.iso\n' "$iso_name" "$iso_version" "$arch"
  )
}
[[ $(iso_file_name "$live_profile") == kibaos-development-x86_64.iso ]]
[[ $(iso_file_name "$installer_profile") == \
  kibaos-installer-development-x86_64.iso ]]
grep -Fq '. "$STAGE/profiledef.sh"' "$ROOT/installer/build-iso.sh" || {
  echo 'the build does not read the image name out of the staged profile' >&2
  exit 1
}
grep -Fq -- '-name "$ISO_NAME-*.iso"' "$ROOT/installer/build-iso.sh" || {
  echo 'the build does not look for the image by the name the profile gives it' >&2
  exit 1
}

echo 'installer image mode test: PASS'
