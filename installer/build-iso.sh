#!/usr/bin/env bash
# Stage and build a dated, package-locked KibaOS ArchISO image.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$ROOT/.." && pwd -P)
STAGE_ONLY=0
if [[ ${1:-} == --stage-only ]]; then
  STAGE_ONLY=1
  shift
fi
[[ $# -eq 0 ]] || { echo "Usage: $0 [--stage-only]" >&2; exit 2; }
# The snapshot the image installs from is the date this tree is pinned to, so a
# build is not asked twice for a fact it already has. pins/arch.snapshot is what
# the package build and ci/run.sh read for the same purpose; a caller that
# names KIBAOS_ARCH_SNAPSHOT still wins, which is how the tests stage a fixed
# date and how a release can be rebuilt against the date it shipped from.
SNAPSHOT_PIN="$REPO_ROOT/pins/arch.snapshot"
if [[ -z ${KIBAOS_ARCH_SNAPSHOT:-} && -r $SNAPSHOT_PIN ]]; then
  KIBAOS_ARCH_SNAPSHOT=$(tr -d '[:space:]' <"$SNAPSHOT_PIN")
fi
: "${KIBAOS_ARCH_SNAPSHOT:?Set KIBAOS_ARCH_SNAPSHOT=YYYY/MM/DD, or write the date to $SNAPSHOT_PIN}"
# The repository is what a package build of this tree leaves behind, so the ISO
# step of that build is not asked for a path it can see. ci/build-release-
# candidate.sh promotes the packages it built into .build/private-repo, and the
# image step runs after it in the same container; looking there is what makes
# `bash installer/build-iso.sh` work in that container with nothing else set.
# A checkout that builds packages by hand keeps its own repository, so that
# layout is looked for as well; a path that names neither is still refused,
# instead of staging an image whose lock nothing produced.
if [[ -z ${KIBAOS_REPO_DIR:-} ]]; then
  for candidate in "$REPO_ROOT/.build/private-repo" "$REPO_ROOT/private-repo"; do
    if [[ -d $candidate ]]; then
      KIBAOS_REPO_DIR=$candidate
      break
    fi
  done
fi
: "${KIBAOS_REPO_DIR:?Set KIBAOS_REPO_DIR to the verified release repository, or run this after ci/build-release-candidate.sh, which writes $REPO_ROOT/.build/private-repo}"

[[ $KIBAOS_ARCH_SNAPSHOT =~ ^20[0-9]{2}/(0[1-9]|1[0-2])/(0[1-9]|[12][0-9]|3[01])$ ]] || {
  echo 'build-iso: KIBAOS_ARCH_SNAPSHOT must be YYYY/MM/DD' >&2
  exit 2
}
normalized_snapshot=$(date -u -d "${KIBAOS_ARCH_SNAPSHOT//\//-}" +%Y/%m/%d 2>/dev/null || true)
[[ $normalized_snapshot == "$KIBAOS_ARCH_SNAPSHOT" ]] || {
  echo 'build-iso: KIBAOS_ARCH_SNAPSHOT is not a real calendar date' >&2
  exit 2
}
if (( ! STAGE_ONLY )); then
  command -v mkarchiso >/dev/null || { echo 'build-iso: install the archiso package first' >&2; exit 1; }
  command -v python3 >/dev/null || { echo 'build-iso: python3 is required to write the ISO SBOM' >&2; exit 1; }
  # archiso checks the rest of what it needs before it starts (it names
  # dosfstools for mkfs.fat and mtools for mmd and mcopy), and this one it
  # does not: xorriso writes the image after the whole root file system has
  # been packed, so a builder without it spends the hour and then fails on the
  # last step.
  if ! command -v xorriso >/dev/null 2>&1 && ! command -v xorrisofs >/dev/null 2>&1; then
    echo 'build-iso: xorriso is required to write the image, and comes from libisoburn' >&2
    exit 1
  fi
  if [[ ${KIBAOS_SECURE_BOOT:-1} == 1 ]]; then
    command -v sbctl >/dev/null || {
      echo 'build-iso: sbctl is required to generate this image Secure Boot key and enrollment files' >&2
      exit 1
    }
  fi
fi

WORK_ROOT=${KIBAOS_INSTALLER_WORK_ROOT:-/mnt/build/kibaos-work/installer}
OUTPUT_DIR=${KIBAOS_ISO_OUTPUT_DIR:-$WORK_ROOT/output}
STAGE=$WORK_ROOT/profile
BUILD_WORK=$WORK_ROOT/work
REPO_URL=${KIBAOS_REPO_URL:-file:///var/cache/kibaos/repo}
# The core OS package repository. Installed systems add [kibaos-core] and sync
# it; the image carries the same database and key so it can be checked offline.
REPO_NAME=${KIBAOS_REPO_NAME:-kibaos-core}
ALLOW_UNSIGNED=${KIBAOS_ALLOW_UNSIGNED:-0}
RELEASE_CHANNEL=${KIBAOS_RELEASE_CHANNEL:-development}
GUI_RELEASE=${KIBAOS_GUI_RELEASE:-0}
# A per-image Secure Boot key and auto-enrollment set is the default so one
# medium boots with Secure Boot on firmware in setup mode, installs with the
# same key, and still boots on firmware without Secure Boot (including the
# 2011 MacBook Air). KIBAOS_SECURE_BOOT=0 omits the key material for builders
# without sbctl or for a byte-reproducible build.
SECURE_BOOT=${KIBAOS_SECURE_BOOT:-1}
LIVE_WL=${KIBAOS_LIVE_WL:-1}
SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(date -u -d "${KIBAOS_ARCH_SNAPSHOT//\//-} 00:00:00" +%s)}
MAX_ISO_BYTES=${KIBAOS_MAX_ISO_BYTES:-4294967296}
ISO_SIGNING_KEY=${KIBAOS_ISO_SIGNING_KEY:-}
ISO_SIGNING_FINGERPRINT=${KIBAOS_ISO_SIGNING_FINGERPRINT:-}
REQUIRE_ISO_SIGNATURE=${KIBAOS_REQUIRE_ISO_SIGNATURE:-0}
# Every image leaves with a signature on it. A release build signs with the
# release key. Any other build makes a key for that build alone and publishes
# the public half beside the image, so the image can still be checked by
# somebody who has never had the release key.
ISO_RANDOM_SIGNING_KEY=${KIBAOS_ISO_RANDOM_SIGNING_KEY:-1}
export SOURCE_DATE_EPOCH

[[ $WORK_ROOT == /* && $WORK_ROOT != / ]] || { echo 'build-iso: work root must be an absolute non-root path' >&2; exit 2; }
[[ $MAX_ISO_BYTES =~ ^[0-9]+$ && $MAX_ISO_BYTES -gt 0 ]] || {
  echo 'build-iso: KIBAOS_MAX_ISO_BYTES must be a positive integer' >&2
  exit 2
}
[[ $REQUIRE_ISO_SIGNATURE == 0 || $REQUIRE_ISO_SIGNATURE == 1 ]] || {
  echo 'build-iso: KIBAOS_REQUIRE_ISO_SIGNATURE must be 0 or 1' >&2
  exit 2
}
[[ $ISO_RANDOM_SIGNING_KEY == 0 || $ISO_RANDOM_SIGNING_KEY == 1 ]] || {
  echo 'build-iso: KIBAOS_ISO_RANDOM_SIGNING_KEY must be 0 or 1' >&2
  exit 2
}
case $RELEASE_CHANNEL in
  development|soak|candidate|public) ;;
  *)
    echo 'build-iso: KIBAOS_RELEASE_CHANNEL must be development, soak, candidate, or public' >&2
    exit 2
    ;;
esac
[[ $LIVE_WL == 0 || $LIVE_WL == 1 ]] || {
  echo 'build-iso: KIBAOS_LIVE_WL must be 0 or 1' >&2
  exit 2
}
[[ $SECURE_BOOT == 0 || $SECURE_BOOT == 1 ]] || {
  echo 'build-iso: KIBAOS_SECURE_BOOT must be 0 or 1' >&2
  exit 2
}
[[ $GUI_RELEASE == 0 || $GUI_RELEASE == 1 ]] || {
  echo 'build-iso: KIBAOS_GUI_RELEASE must be 0 or 1' >&2
  exit 2
}
if (( GUI_RELEASE )) && [[ $RELEASE_CHANNEL != candidate && $RELEASE_CHANNEL != public ]]; then
  echo 'build-iso: GUI releases require candidate or public KIBAOS_RELEASE_CHANNEL' >&2
  exit 2
fi
# What the medium is for.
#
# `live` is the product image that ships today: the desktop as it is installed,
# with the installer in it. `installer` is the medium somebody writes to a USB
# to install KibaOS from, and it says so about itself - in the file name, in
# the ISO's application id, and in the title of the entry its boot menu runs -
# instead of looking like a second copy of the installed system. A medium that
# boots into a desktop is one somebody starts using and never installs, which is
# the whole reason this mode exists.
IMAGE_MODE=${KIBAOS_IMAGE_MODE:-live}
case $IMAGE_MODE in
  live|installer) ;;
  *)
    echo 'build-iso: KIBAOS_IMAGE_MODE must be live or installer' >&2
    exit 2
    ;;
esac

# Whether the medium carries the desktop as well as the installer.
#
# The desktop is the one an install puts on a disk, running from the medium, so
# trying KibaOS does not mean installing it first. It is on by default for both
# image modes; KIBAOS_LIVE_DESKTOP=0 builds a text-only medium when space or a
# minimal image is needed.
LIVE_DESKTOP=${KIBAOS_LIVE_DESKTOP:-1}
[[ $LIVE_DESKTOP == 0 || $LIVE_DESKTOP == 1 ]] || {
  echo 'build-iso: KIBAOS_LIVE_DESKTOP must be 0 or 1' >&2
  exit 2
}

# The generated key material lives in a private temporary directory only long
# enough to stage it, and the staged private key is removed from the host work
# tree once mkarchiso has packed it into the image. The live image intentionally
# carries the key so the installer can sign the installed boot chain with the
# same certificate the ISO enrolled; it is not a release signing key.
SECURE_BOOT_TMP=
secure_boot_cleanup() {
  [[ -z ${SECURE_BOOT_TMP:-} ]] || rm -rf -- "$SECURE_BOOT_TMP"
  rm -f -- "$STAGE/airootfs/etc/kibaos/secure-boot/db.key" \
    "$BUILD_WORK/x86_64/airootfs/etc/kibaos/secure-boot/db.key"
}
trap secure_boot_cleanup EXIT

if [[ -n $ISO_SIGNING_KEY ]]; then
  command -v gpg >/dev/null || { echo 'build-iso: gpg is required for ISO signatures' >&2; exit 1; }
  gpg --batch --list-secret-keys "$ISO_SIGNING_KEY" >/dev/null 2>&1 || {
    echo 'build-iso: ISO signing key is not available in the builder keyring' >&2
    exit 1
  }
  expected_iso_fingerprint=${ISO_SIGNING_FINGERPRINT//[[:space:]]/}
  expected_iso_fingerprint=${expected_iso_fingerprint^^}
  [[ $expected_iso_fingerprint =~ ^[0-9A-F]{40,64}$ ]] || {
    echo 'build-iso: KIBAOS_ISO_SIGNING_FINGERPRINT must be a full fingerprint when ISO signatures are enabled' >&2
    exit 1
  }
  iso_key_fingerprints=$(gpg --batch --with-colons --list-secret-keys "$ISO_SIGNING_KEY" 2>/dev/null | \
    awk -F: '$1 == "fpr" {print toupper($10)}') || {
    echo 'build-iso: could not read ISO signing-key fingerprint' >&2
    exit 1
  }
  grep -Fxq "$expected_iso_fingerprint" <<<"$iso_key_fingerprints" || {
    echo 'build-iso: ISO signing key does not contain the requested fingerprint' >&2
    exit 1
  }
elif (( REQUIRE_ISO_SIGNATURE )) && (( ! ISO_RANDOM_SIGNING_KEY )); then
  echo 'build-iso: KIBAOS_ISO_SIGNING_KEY is required when ISO signatures are required' >&2
  exit 1
elif (( ! STAGE_ONLY )) && (( ISO_RANDOM_SIGNING_KEY )); then
  # The key itself is made after mkarchiso has run, but a builder that cannot
  # make one should hear about it before the image takes an hour to assemble.
  for command in gpg gpgv; do
    command -v "$command" >/dev/null || {
      echo "build-iso: signing every image needs $command" >&2
      exit 1
    }
  done
fi

# A signed repository is detected from the packages beside its index. The
# builder that signed them (the full build-kibaos.sh path, which holds the
# release key in its own keyring) exports KIBAOS_REPO_KEY and
# KIBAOS_REPO_FINGERPRINT for the image; a caller that signed the repository
# outside that path (a local rerun of build-release-candidate.sh, a release
# archive handed to build-iso.sh) has the same public key in the archive's
# kibaos-release.gpg next to the staged repository. When the repository really
# is signed, the image has to be able to verify it, so the key is resolved
# here from the archive instead of failing after the packages were copied.
if [[ $ALLOW_UNSIGNED != 1 && -z ${KIBAOS_REPO_KEY:-} && -z ${KIBAOS_REPO_FINGERPRINT:-} ]]; then
  repo_parent=$(cd "$KIBAOS_REPO_DIR/.." && pwd)
  if [[ -r $repo_parent/kibaos-release.gpg ]]; then
    KIBAOS_REPO_KEY=$repo_parent/kibaos-release.gpg
    KIBAOS_REPO_FINGERPRINT=${KIBAOS_REPO_FINGERPRINT:-$(gpg --batch --show-keys --with-colons "$KIBAOS_REPO_KEY" 2>/dev/null |
      awk -F: '/^fpr:/ { print $10; exit }')}
    export KIBAOS_REPO_KEY KIBAOS_REPO_FINGERPRINT
    echo "build-iso: using repository key ${KIBAOS_REPO_KEY} (${KIBAOS_REPO_FINGERPRINT:-unknown}) from the release archive"
  fi
fi

if [[ $ALLOW_UNSIGNED != 1 ]]; then
  : "${KIBAOS_REPO_KEY:?Signed images require KIBAOS_REPO_KEY}"
  : "${KIBAOS_REPO_FINGERPRINT:?Signed images require KIBAOS_REPO_FINGERPRINT}"
  [[ -r $KIBAOS_REPO_KEY ]] || { echo "build-iso: key not readable: $KIBAOS_REPO_KEY" >&2; exit 1; }
fi
# What the medium is built from, said before the staging pass rather than after
# it. A path that is not a repository is refused here with the path and the
# step that writes one; mkarchiso only sees the staged copy, so it fails later
# with a pacman error about a database that is not in it, several minutes into
# a build that read every package file first.
if [[ ! -d $KIBAOS_REPO_DIR ]]; then
  echo "build-iso: KIBAOS_REPO_DIR=$KIBAOS_REPO_DIR is not a directory; ci/build-release-candidate.sh promotes the packages it built into .build/private-repo" >&2
  exit 1
fi
# The database is the repository to the image: the live desktop is installed
# from this directory at build time, and pacman reads the index, not the files
# beside it. The package files and the lock are checked further down, so a
# missing index is named here where it is still a repository problem.
if ! compgen -G "${KIBAOS_REPO_DIR%/}/$REPO_NAME.db" >/dev/null &&
  ! compgen -G "${KIBAOS_REPO_DIR%/}/$REPO_NAME.db.tar.*" >/dev/null; then
  echo "build-iso: $KIBAOS_REPO_DIR has no $REPO_NAME database, so the image package list cannot be installed from it; ci/build-release-candidate.sh writes the database with the repository" >&2
  exit 1
fi

rm -rf -- "$STAGE" "$BUILD_WORK"
install -d -m 0755 "$STAGE" "$OUTPUT_DIR" "$BUILD_WORK"
cp -a "$ROOT/archiso/." "$STAGE/"
# The installer medium names itself.
#
# Three things say what this image is, and an installer build sets them: the
# profile's iso_name becomes the file name mkarchiso writes, its
# iso_application becomes the ISO's application id, and the title of the entry
# its menu boots becomes "KibaOS installer". The menu has no timeout, so the
# entry loader.conf names as default is the only one that starts unless a key
# is held - a first entry called "KibaOS" on this medium is how somebody ends
# up using it as a live desktop and losing the work when the USB is removed.
#
# The product profile names the live desktop. Installer mode and text-only
# builds explicitly select the graphical installer below, so the two media do
# not silently share a default entry.
#
# These are written in the staged copy rather than in the profile in the tree,
# which is what keeps `live` the image that ships today: a build that does not
# ask for the installer mode stages that profile unchanged, byte for byte.
if [[ $IMAGE_MODE == installer ]]; then
  # Said again rather than inherited, so the medium cannot start calling itself
  # something else the day the live image's application id changes.
  sed -i \
    -e 's/^iso_name=.*/iso_name="kibaos-installer"/' \
    -e 's/^iso_application=.*/iso_application="KibaOS installer"/' \
    "$STAGE/profiledef.sh"
  sed -i 's/^title[[:space:]][[:space:]]*KibaOS$/title   KibaOS installer/' \
    "$STAGE/efiboot/loader/entries/01-kibaos-gui.conf"
  # A sed that matched nothing would leave the entry titled for the other
  # medium. The mode test checks this too; a build that quietly publishes the
  # wrong medium costs a release.
  grep -Fxq 'title   KibaOS installer' \
    "$STAGE/efiboot/loader/entries/01-kibaos-gui.conf" || {
    echo 'build-iso: could not name the graphical installer boot entry' >&2
    exit 1
  }
  grep -Fxq 'iso_name="kibaos-installer"' "$STAGE/profiledef.sh" || {
    echo 'build-iso: could not name the installer medium' >&2
    exit 1
  }
fi
if [[ $IMAGE_MODE == installer ]] || (( ! LIVE_DESKTOP )); then
  sed -i \
    -e 's/^default .*/default 01-kibaos-gui.conf/' \
    -e 's/^timeout .*/timeout 10/' \
    "$STAGE/efiboot/loader/loader.conf"
fi
# mkarchiso names the file it writes <iso_name>-<iso_version>-<arch>.iso, from
# the profile it is given, so the name is read out of the staged profile rather
# than typed a second time here: a mode that renames the medium renames it in
# one place, and the search for the finished image cannot disagree with the file
# that was written.
ISO_NAME=$(
  set -Eeuo pipefail
  # mkarchiso declares this before it sources a profile, and a permission table
  # read as an indexed array is an arithmetic error.
  declare -A file_permissions=()
  iso_name=
  . "$STAGE/profiledef.sh"
  printf '%s\n' "$iso_name"
)
[[ -n $ISO_NAME ]] || {
  echo 'build-iso: the staged profile names no ISO file' >&2
  exit 1
}
if (( GUI_RELEASE )); then
  REPO_ROOT=$(cd -- "$ROOT/.." && pwd -P)
  ROOT="$REPO_ROOT" python3 "$REPO_ROOT/ci/verify-gui-release-manifest.py" \
    "$REPO_ROOT/installer/gui-release-manifest.json"
fi
install -Dm0755 "$ROOT/bin/kibaos-install" "$STAGE/airootfs/usr/local/sbin/kibaos-install"
install -Dm0755 "$ROOT/bin/kibaos-secure-boot-sign" "$STAGE/airootfs/usr/local/sbin/kibaos-secure-boot-sign"
install -Dm0644 "$ROOT/secure-boot/90-kibaos-secure-boot.hook" \
  "$STAGE/airootfs/usr/local/share/kibaos/90-kibaos-secure-boot.hook"
# Runs in the airootfs chroot before mkarchiso copies systemd-boot and the
# kernel out of it. With no key staged (KIBAOS_SECURE_BOOT=0) it is a no-op.
install -Dm0755 "$ROOT/secure-boot/customize-airootfs.sh" \
  "$STAGE/airootfs/root/customize_airootfs.sh"
install -Dm0755 "$ROOT/bin/kibaos-recovery" "$STAGE/airootfs/usr/local/sbin/kibaos-recovery"
install -Dm0755 "$ROOT/bin/kibaos-hardware-qualify" "$STAGE/airootfs/usr/local/sbin/kibaos-hardware-qualify"
install -Dm0755 "$ROOT/bin/kibaos-install-failure" "$STAGE/airootfs/usr/local/sbin/kibaos-install-failure"
install -Dm0755 "$ROOT/bin/kibaos-explain" "$STAGE/airootfs/usr/local/sbin/kibaos-explain"
# The catalogue goes beside the libraries and not beside the program, because
# `/usr/local/sbin` is for things that run.
install -Dm0644 "$ROOT/data/hardware-notes.tsv" "$STAGE/airootfs/usr/local/lib/kibaos/hardware-notes.tsv"
install -Dm0755 "$ROOT/bin/kibaos-rate-sampler" "$STAGE/airootfs/usr/local/bin/kibaos-rate-sampler"
install -Dm0755 "$ROOT/bin/kibaos-first-boot-accessibility" "$STAGE/airootfs/usr/local/bin/kibaos-first-boot-accessibility"
install -Dm0644 "$ROOT/units/kibaos-first-boot-accessibility.service" "$STAGE/airootfs/usr/local/share/kibaos/kibaos-first-boot-accessibility.service"
install -Dm0755 "$ROOT/bin/kibaos-home-perms" "$STAGE/airootfs/usr/local/sbin/kibaos-home-perms"
install -Dm0644 "$ROOT/units/kibaos-home-perms.service" "$STAGE/airootfs/usr/local/share/kibaos/kibaos-home-perms.service"
install -Dm0644 "$ROOT/units/kibaos-home-perms.service" "$STAGE/airootfs/etc/systemd/system/kibaos-home-perms.service"
install -Dm0755 "$ROOT/archiso/airootfs/usr/local/sbin/kibaos-network-diagnostics" \
  "$STAGE/airootfs/usr/local/sbin/kibaos-network-diagnostics"
install -Dm0755 "$ROOT/bin/kibaos-installer-tui" "$STAGE/airootfs/usr/local/sbin/kibaos-installer-tui"
install -Dm0755 "$ROOT/bin/kibaos-installer-start" "$STAGE/airootfs/usr/local/sbin/kibaos-installer-start"
install -Dm0755 "$ROOT/bin/kibaos-recovery-start" "$STAGE/airootfs/usr/local/sbin/kibaos-recovery-start"
install -Dm0755 "$ROOT/bin/kibaos-recovery-hotkey" "$STAGE/airootfs/usr/local/sbin/kibaos-recovery-hotkey"
install -Dm0644 "$ROOT/archiso/airootfs/etc/systemd/system/kibaos-internet-recovery.service" \
  "$STAGE/airootfs/etc/systemd/system/kibaos-internet-recovery.service"
install -Dm0644 "$ROOT/archiso/airootfs/etc/systemd/system/kibaos-recovery-hotkey.service" \
  "$STAGE/airootfs/etc/systemd/system/kibaos-recovery-hotkey.service"
if (( GUI_RELEASE )); then
  # The graphical payload is a 0.2.0 candidate surface, not a file that may
  # quietly leak into the older text-only image. Keep the complete module set
  # here so a new GUI module cannot be present in source and absent from the
  # candidate image.
  install -Dm0755 "$ROOT/bin/kibaos-installer-gui" "$STAGE/airootfs/usr/local/sbin/kibaos-installer-gui"
  install -Dm0755 "$ROOT/bin/kibaos-installer-gui-bridge" "$STAGE/airootfs/usr/local/sbin/kibaos-installer-gui-bridge"
  install -Dm0755 "$ROOT/bin/kibaos-recovery-gui" "$STAGE/airootfs/usr/local/sbin/kibaos-recovery-gui"
  install -Dm0644 "$ROOT/lib/kibaos_recovery.py" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos_recovery.py"
  install -Dm0644 "$ROOT/assets/kibaos-recovery-mascot.png" \
    "$STAGE/airootfs/usr/local/share/kibaos/kibaos-recovery-mascot.png"
  for _gui_module in __init__ a11y arcade bridge flow app brand locales stage status tokens wait; do
    install -Dm0644 "$ROOT/lib/kibaos_gui/${_gui_module}.py" \
      "$STAGE/airootfs/usr/local/lib/kibaos/kibaos_gui/${_gui_module}.py"
  done
  # Both stylesheets. GTK's @define-color is global, so the dark scheme is a
  # second sheet the front end swaps in rather than a section of the first.
  for _sheet in theme.css theme-dark.css theme-hc.css theme-dark-hc.css theme-oled.css; do
    install -Dm0644 "$ROOT/lib/kibaos_gui/${_sheet}" \
      "$STAGE/airootfs/usr/local/lib/kibaos/kibaos_gui/${_sheet}"
  done
  install -Dm0644 "$ROOT/gui-release-manifest.json" \
    "$STAGE/airootfs/etc/kibaos-installer/gui-release-manifest.json"
  printf '%s\n' enabled >"$STAGE/airootfs/etc/kibaos-installer/gui-enabled"
else
  # A default or development build remains text-only. Remove the graphical
  # runtime closure and profile ownership entries from the copied profile so a
  # routine 0.1.x rebuild cannot publish the unreleased GUI by accident.
  #
  # Each removal is then read back, because a package list that names the
  # toolkit with a trailing space, a comment or a different case survives a
  # line-at-a-time `sed`, and the image then carries a GUI closure that its
  # profile no longer owns: a text-only medium with half a front end on it,
  # which nothing in the build says a word about.
  _gui_leaked=()
  for _gui_package in cage gtk4 libadwaita python-cairo python-gobject ttf-jetbrains-mono; do
    sed -i "/^${_gui_package}$/d" "$STAGE/packages.x86_64"
    grep -Fxq "$_gui_package" "$STAGE/packages.x86_64" && _gui_leaked+=("$_gui_package")
  done
  if (( ${#_gui_leaked[@]} )); then
    echo "build-iso: a text-only build still lists ${_gui_leaked[*]} in packages.x86_64, so it carries the graphical front end's runtime; write the name alone on its own line to have it removed" >&2
    exit 1
  fi
  sed -i \
    -e '/kibaos-installer-gui/d' \
    -e '/kibaos-recovery-gui/d' \
    -e '/kibaos_recovery.py/d' \
    -e '/kibaos-recovery-mascot.png/d' \
    -e '/kibaos_gui\//d' \
    "$STAGE/profiledef.sh"
fi
# The mark and the wordmark are drawn from the real artwork rather than
# redrawn in code, so the installer and the product carry the same logo.
for _asset in kibaos-mark.png kibaos-wordmark.png; do
  install -Dm0644 "$ROOT/assets/${_asset}" \
    "$STAGE/airootfs/usr/local/share/kibaos/${_asset}"
done
# The welcome panel, when the tree carries it. Optional on purpose: the
# welcome screen draws the brand's own ground and mark when the file is
# absent, and a build that refuses to run because one picture is missing is
# worse than a welcome screen without the picture.
if [[ -f $ROOT/assets/kibaos-welcome.png ]]; then
  install -Dm0644 "$ROOT/assets/kibaos-welcome.png" \
    "$STAGE/airootfs/usr/local/share/kibaos/kibaos-welcome.png"
fi
# These files arrive through the profile copy above. Install them again
# so a checkout with group-write bits cannot change the mode of a root-owned
# boot theme in the image. The 808 progress-bar frames beside them are copied
# whole by that copy and need no second pass.
for _theme_asset in kibaos.plymouth kibaos.script big.png tri.png; do
  install -Dm0644 \
    "$ROOT/archiso/airootfs/usr/share/plymouth/themes/kibaos/${_theme_asset}" \
    "$STAGE/airootfs/usr/share/plymouth/themes/kibaos/${_theme_asset}"
done
# The wallpapers, and the manifest that indexes them.
#
# The manifest first and by name, because the front end finds the set by
# looking for it: a directory of images with no manifest is not a set, and an
# image staged without one would be a picture nothing can name.
#
# The whole directory rather than a list, because a list here is a list that
# goes stale the next time somebody adds a photograph, and the gate that
# decides what belongs in the set already ran when the manifest was written.
install -Dm0644 "$ROOT/wallpapers/manifest.tsv" \
  "$STAGE/airootfs/usr/local/share/kibaos/wallpapers/manifest.tsv"
while IFS=$'\t' read -r _wallpaper _rest; do
  [[ -n ${_wallpaper:-} && ${_wallpaper:0:1} != '#' ]] || continue
  install -Dm0644 "$ROOT/wallpapers/${_wallpaper}" \
    "$STAGE/airootfs/usr/local/share/kibaos/wallpapers/${_wallpaper}"
done < "$ROOT/wallpapers/manifest.tsv"
install -Dm0644 "$ROOT/lib/kibaos-validate.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-validate.sh"
install -Dm0644 "$ROOT/lib/kibaos-journal.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-journal.sh"
install -Dm0644 "$ROOT/lib/kibaos-staging.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-staging.sh"
install -Dm0644 "$ROOT/lib/kibaos-questions.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-questions.sh"
install -Dm0644 "$ROOT/lib/kibaos-wifi.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-wifi.sh"
install -Dm0644 "$ROOT/lib/kibaos-keyboard.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-keyboard.sh"
install -Dm0644 "$ROOT/lib/kibaos-hardware.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-hardware.sh"
install -Dm0755 "$ROOT/lib/kibaos-live-wl-guard" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-live-wl-guard"
install -Dm0644 "$ROOT/lib/kibaos-tui.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-tui.sh"
# The help screen reads this matrix from beside the libraries. Without it the
# text installer falls back to printing the address and never draws the code.
install -Dm0644 "$ROOT/lib/kibaos-qr-help" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-qr-help"
install -Dm0644 "$ROOT/lib/kibaos-copy.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-copy.sh"
install -Dm0644 "$ROOT/lib/kibaos-wait.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-wait.sh"
install -Dm0644 "$ROOT/lib/kibaos-tips" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-tips"
install -Dm0644 "$ROOT/lib/kibaos-probe.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-probe.sh"
install -Dm0644 "$ROOT/lib/kibaos-renderers.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-renderers.sh"
install -Dm0644 "$ROOT/lib/kibaos-account.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-account.sh"
install -Dm0644 "$ROOT/lib/kibaos-badge.sh" "$STAGE/airootfs/usr/local/lib/kibaos/kibaos-badge.sh"
install -d -m 0755 "$STAGE/airootfs/opt/kibaos/repo" "$STAGE/airootfs/etc/kibaos-installer"
"$ROOT/tools/generate-package-lock.sh" "$KIBAOS_REPO_DIR" "$STAGE/airootfs/opt/kibaos/repo/packages.lock" "$ROOT/expected-packages.txt"
while read -r _digest filename _pkgname _pkgver _arch; do
  [[ -n ${filename:-} ]] || continue
  install -m 0644 -- "${KIBAOS_REPO_DIR%/}/$filename" \
    "$STAGE/airootfs/opt/kibaos/repo/$filename"
  # The repository's SHA256SUMS covers detached package signatures as well as
  # the packages, and it is checked against the staged tree below. A signed
  # repository therefore has to bring its signatures across here, beside the
  # packages. Staging them later, in the branch that verifies them, is too
  # late: the manifest has already been checked against a directory that was
  # missing every .sig it lists. An unsigned development repository has no
  # signature lines in its manifest, which is why that order held until the
  # first signed image was built.
  if [[ -r ${KIBAOS_REPO_DIR%/}/${filename}.sig ]]; then
    install -m 0644 -- "${KIBAOS_REPO_DIR%/}/${filename}.sig" \
      "$STAGE/airootfs/opt/kibaos/repo/${filename}.sig"
  fi
done < <(awk '!/^#/ {print $1, $2, $3, $4, $5}' \
  "$STAGE/airootfs/opt/kibaos/repo/packages.lock")
for metadata in \
  "$KIBAOS_REPO_DIR"/"$REPO_NAME".db "$KIBAOS_REPO_DIR"/"$REPO_NAME".db.* \
  "$KIBAOS_REPO_DIR"/"$REPO_NAME".files "$KIBAOS_REPO_DIR"/"$REPO_NAME".files.*; do
  [[ -f $metadata ]] || continue
  install -m 0644 -- "$metadata" "$STAGE/airootfs/opt/kibaos/repo/$(basename "$metadata")"
done
(
  cd "$STAGE/airootfs/opt/kibaos/repo"
  sha256sum -c <(awk '!/^#/ {print $1 "  " $2}' packages.lock)
) >/dev/null
if [[ -r ${KIBAOS_REPO_DIR%/}/SHA256SUMS ]]; then
  install -m 0644 -- "${KIBAOS_REPO_DIR%/}/SHA256SUMS" \
    "$STAGE/airootfs/opt/kibaos/repo/SHA256SUMS"
  (
    cd "$KIBAOS_REPO_DIR"
    sha256sum -c --quiet SHA256SUMS
  ) || {
    echo 'build-iso: source repository SHA256SUMS verification failed' >&2
    exit 1
  }
  (
    cd "$STAGE/airootfs/opt/kibaos/repo"
    sha256sum -c --quiet SHA256SUMS
  ) || {
    echo 'build-iso: staged repository SHA256SUMS verification failed' >&2
    exit 1
  }
fi
printf '%s\n' "$KIBAOS_ARCH_SNAPSHOT" >"$STAGE/airootfs/etc/kibaos-installer/snapshot"

# The desktop, with the rest of what an install would put on a disk, so that
# what somebody tries from the medium is what they would get.
#
# The package files are already on the medium, staged above, and every one of
# them has been checked against packages.lock and SHA256SUMS before this point.
# What is missing is a repository for mkarchiso to install them from: the
# profile's pacman.conf has core and extra and no [kibaos-core], so a package
# list naming them would fail the build rather than add the desktop. The stanza
# below names the staged directory, and only this build-time copy of pacman.conf
# gets it. SigLevel is relaxed here because these exact bytes were verified
# against the lock a few lines up; the image's own /etc/pacman.conf keeps the
# signature requirement every install depends on.
if (( LIVE_DESKTOP )); then
  cat >>"$STAGE/packages.x86_64" <<'LIVEDESKTOP'

# The live desktop: the desktop and the rest of what an install puts on a disk,
# so that trying KibaOS and installing it run the same programs.
chromiumos-ash
kibaos
kibaos-login
kibaosfs
kibad
kibaos-host-bridge
kibaos-power
helium-browser-bin
# kibaos depends on pipewire-jack, and a package in the KDE chain (ffmpeg via
# kpipewire) depends on the virtual 'jack' provider. pacstrap runs pacman
# without --noconfirm and stdin is not a terminal, so pacman picked the first
# provider jack2 and then refused the conflict with pipewire-jack. Naming
# pipewire-jack directly makes the provider choice unambiguous and silent.
pipewire-jack
LIVEDESKTOP
fi

cat >>"$STAGE/packages.x86_64" <<'HARDENINGPACKAGES'
libsepol
libselinux
libsemanage
policycoreutils
checkpolicy
semodule-utils
selinux-refpolicy-arch
kibaos-selinux
HARDENINGPACKAGES
printf '\n[kibaos-core]\nSigLevel = Never\nServer = file://%s\nServer = file:///opt/kibaos/repo\n' \
  "$STAGE/airootfs/opt/kibaos/repo" >>"$STAGE/pacman.conf"

if [[ $ALLOW_UNSIGNED == 1 ]]; then
  # Keep the exception visible in the image instead of inheriting a silent
  # Optional default. Signed images retain Required local-file verification.
  sed -i -E 's/^LocalFileSigLevel[[:space:]]*=.*/LocalFileSigLevel = Optional/' \
    "$STAGE/pacman.conf" "$STAGE/airootfs/etc/pacman.conf"
  printf '%s\n' development-unsigned >"$STAGE/airootfs/etc/kibaos-installer/repo-fingerprint"
else
  for command in gpg gpgv; do
    command -v "$command" >/dev/null || { echo "build-iso: signed images require $command" >&2; exit 1; }
  done
  expected_fingerprint=${KIBAOS_REPO_FINGERPRINT//[[:space:]]/}
  expected_fingerprint=${expected_fingerprint^^}
  [[ $expected_fingerprint =~ ^[0-9A-F]{40,64}$ ]] || { echo 'build-iso: invalid full repository fingerprint' >&2; exit 1; }
  key_listing=$(gpg --batch --show-keys --with-colons "$KIBAOS_REPO_KEY" 2>/dev/null) || {
    echo 'build-iso: repository public key could not be parsed' >&2
    exit 1
  }
  if awk -F: '$1 == "sec" {found=1} END {exit !found}' <<<"$key_listing"; then
    echo 'build-iso: refusing to embed a repository secret key' >&2
    exit 1
  fi
  key_fingerprints=$(awk -F: '$1 == "fpr" {print toupper($10)}' <<<"$key_listing")
  if ! grep -Fxq "$expected_fingerprint" <<<"$key_fingerprints"; then
    echo 'build-iso: repository key does not contain the requested fingerprint' >&2
    exit 1
  fi
  while read -r -a lock_fields; do
    filename=${lock_fields[1]:-}
    [[ -n $filename ]] || continue
    source_signature=${KIBAOS_REPO_DIR%/}/${filename}.sig
    [[ -r $source_signature ]] || { echo "build-iso: missing signature: ${filename}.sig" >&2; exit 1; }
    install -m 0644 -- "$source_signature" \
      "$STAGE/airootfs/opt/kibaos/repo/${filename}.sig"
    package=$STAGE/airootfs/opt/kibaos/repo/$filename
    gpgv --keyring "$KIBAOS_REPO_KEY" "${package}.sig" "$package" >/dev/null 2>&1 || {
      echo "build-iso: invalid signature: $filename" >&2
      exit 1
    }
  done < <(awk '!/^#/ {print $1, $2, $3}' "$STAGE/airootfs/opt/kibaos/repo/packages.lock")
  install -Dm0644 "$KIBAOS_REPO_KEY" "$STAGE/airootfs/opt/kibaos/repo/kibaos-repository.gpg"
  printf '%s\n' "$expected_fingerprint" >"$STAGE/airootfs/etc/kibaos-installer/repo-fingerprint"
fi
printf '%s\n' "$REPO_URL" >"$STAGE/airootfs/etc/kibaos-installer/repo-url"

sed -i \
  -e "s|__KIBAOS_ARCH_SNAPSHOT__|$KIBAOS_ARCH_SNAPSHOT|g" \
  "$STAGE/pacman.conf" "$STAGE/airootfs/etc/pacman.d/mirrorlist"

install -d -m 0755 "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants"
# The Arch system package enables systemd-firstboot from sysinit.target when
# the live root has no first-boot state. That prompt belongs on an installed
# system, not in front of KibaOS's own language and timezone page. Mask it in
# the image so no boot entry can reach the generic Arch setup screen.
ln -s /dev/null "$STAGE/airootfs/etc/systemd/system/systemd-firstboot.service"
ln -s /usr/lib/systemd/system/NetworkManager.service "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/NetworkManager.service"
ln -s /usr/lib/systemd/system/kibaos-refresh-mirrors.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-refresh-mirrors.service"
# The seat manager. wlroots asks libseat for a seat before it looks at a
# graphics device, libseat can only get one from seatd or from logind, and the
# autostart is a systemd oneshot with no logind session. seatd was on the image
# and was never enabled, so there was no seat, so the graphical installer could
# not start on any machine at all.
ln -s /usr/lib/systemd/system/seatd.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/seatd.service"
ln -s /etc/systemd/system/kibaos-home-perms.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-home-perms.service"
ln -s /etc/systemd/system/kibaos-installer-autostart.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-installer-autostart.service"
ln -s /etc/systemd/system/kibaos-recovery-hotkey.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-recovery-hotkey.service"
# Both are enabled and their conditions decide which one runs. The serial unit
# asks for kibaos.installer=serial on the kernel command line and the tty1 one
# refuses it, so exactly one of them ever claims a console.
ln -s /etc/systemd/system/kibaos-installer-serial.service \
  "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-installer-serial.service"
# The desktop, when this medium carries it. Its unit asks for
# kibaos.installer=desktop on the kernel command line, so it is enabled once
# and only the entry that asks for the desktop starts it. The installer unit
# beside it is not enabled: it has no [Install] section on purpose and is
# started from the desktop's "Install KibaOS" entry, never at boot.
if (( LIVE_DESKTOP )); then
  ln -s /etc/systemd/system/kibaos-live-desktop.service \
    "$STAGE/airootfs/etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service"
fi
find "$STAGE" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

if (( STAGE_ONLY )); then
  printf 'staged_profile=%s\nsource_date_epoch=%s\n' "$STAGE" "$SOURCE_DATE_EPOCH"
  sha256sum "$STAGE/airootfs/opt/kibaos/repo/packages.lock"
  exit 0
fi

# Broadcom's wl, built for the image's kernel, so most Intel Macs have Wi-Fi
# in the installer. build-live-wl.sh says how. KIBAOS_LIVE_WL=0 leaves it out,
# for a builder without a compiler; those Macs then need a cable or a phone.
if (( LIVE_WL )); then
  "$ROOT/build-live-wl.sh" "$STAGE" "$WORK_ROOT/live-wl"
  find "$STAGE/airootfs/usr/lib/modules" "$STAGE/airootfs/usr/share/licenses" \
    -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
fi

# Every name the profile installs, read against the pinned snapshot first.
#
# The profile's pacman.conf names one date of the Arch archive, and mkarchiso
# installs from it one package at a time: a name that date does not publish
# stops the build inside mkarchiso's log, after the packages before it were
# already installed, with the failure several hundred lines down. Reading that
# date's own databases first costs a minute and ends with the names, which is
# what a maintainer can act on: a package the snapshot dropped, or a pin that
# moved away from a package the image still needs.
#
# The two databases are also what makes an unreachable archive a build failure
# here rather than a mkarchiso error about a download that never happened.
check_snapshot_packages() {
  local db="$WORK_ROOT/snapshot-db"
  local -a names=() missing=() pacman_flags=(--noconfirm --dbpath "$db/db" --cachedir "$db/cache" --config "$STAGE/pacman.conf" --logfile /dev/null)
  local name
  # A builder that already holds every package, or one without a network, can
  # turn this off and take mkarchiso's own report instead.
  [[ ${KIBAOS_SKIP_SNAPSHOT_CHECK:-0} == 1 ]] && return 0
  command -v pacman >/dev/null 2>&1 || return 0
  mapfile -t names < <(grep -vE '^[[:space:]]*(#|$)' "$STAGE/packages.x86_64")
  (( ${#names[@]} )) || return 0
  rm -rf -- "$db"
  install -d -m 0755 "$db/db" "$db/cache"
  if ! pacman -Sy "${pacman_flags[@]}" >"$db/sync.log" 2>&1; then
    echo "build-iso: cannot read the Arch snapshot $KIBAOS_ARCH_SNAPSHOT, which is the date this image installs from; archive.archlinux.org must be reachable, or KIBAOS_SKIP_SNAPSHOT_CHECK=1 takes mkarchiso's own report instead" >&2
    tail -n 5 "$db/sync.log" >&2
    exit 1
  fi
  pacman -Sp "${pacman_flags[@]}" --print-format '%n' "${names[@]}" >/dev/null 2>"$db/print.err" && return 0
  # pacman stops at the first name it cannot resolve; asking about each one
  # finishes the count, because a snapshot that lost one package often lost
  # the family around it, and each of those is a separate edit.
  for name in "${names[@]}"; do
    pacman -Sp "${pacman_flags[@]}" --print-format '%n' "$name" >/dev/null 2>&1 || missing+=("$name")
  done
  if (( ${#missing[@]} )); then
    echo "build-iso: the Arch snapshot $KIBAOS_ARCH_SNAPSHOT does not carry: ${missing[*]}" >&2
    echo "build-iso: remove those names from the profile or hardening package list, or move pins/arch.snapshot to a date that publishes them" >&2
  else
    echo 'build-iso: the pinned snapshot could not resolve the package list' >&2
  fi
  tail -n 5 "$db/print.err" >&2
  exit 1
}

check_snapshot_packages

# One image, both firmware worlds. On firmware in setup mode systemd-boot
# enrolls the generated db/KEK/PK set from /loader/keys/auto together with the
# Microsoft vendor certificates (so option ROMs and an existing Windows install
# keep working), then reboots into the signed systemd-boot and kernel. On
# firmware with Secure Boot off, and on the 2011 MacBook Air which has no
# Secure Boot, the enrollment files are never read and the same signed binaries
# boot normally. Firmware already locked to vendor keys cannot start this
# self-signed boot loader without disabling Secure Boot first; a Microsoft-
# signed shim is not available in the pinned snapshot.
stage_secure_boot() {
  local secure_boot_tmp log
  secure_boot_tmp=$(mktemp -d "$WORK_ROOT/secure-boot.XXXXXX") || {
    echo 'build-iso: could not create a private directory for Secure Boot keys' >&2
    exit 1
  }
  SECURE_BOOT_TMP=$secure_boot_tmp
  chmod 700 "$secure_boot_tmp"
  install -d -m 0700 "$secure_boot_tmp/keys" "$secure_boot_tmp/auth"
  cat >"$secure_boot_tmp/sbctl.conf" <<EOF
---
keydir: "$secure_boot_tmp/keys"
guid: "$secure_boot_tmp/GUID"
files_db: "$secure_boot_tmp/files.json"
bundles_db: "$secure_boot_tmp/bundles.json"
landlock: false
db_additions:
- microsoft
EOF
  log=$secure_boot_tmp/sbctl.log
  if ! sbctl --config "$secure_boot_tmp/sbctl.conf" create-keys >"$log" 2>&1; then
    tail -n 10 "$log" >&2
    echo 'build-iso: sbctl could not create the per-image Secure Boot keys' >&2
    exit 1
  fi
  if ! (cd "$secure_boot_tmp/auth" && \
      sbctl --config "$secure_boot_tmp/sbctl.conf" enroll-keys --microsoft --export auth \
      >>"$log" 2>&1); then
    tail -n 10 "$log" >&2
    echo 'build-iso: sbctl could not export the Secure Boot enrollment files' >&2
    exit 1
  fi
  local file
  for file in PK.auth KEK.auth db.auth; do
    [[ -s $secure_boot_tmp/auth/$file ]] || {
      echo "build-iso: Secure Boot enrollment file is missing: $file" >&2
      exit 1
    }
  done
  for file in key pem; do
    [[ -s $secure_boot_tmp/keys/db/db.$file ]] || {
      echo "build-iso: generated Secure Boot db.$file is missing" >&2
      exit 1
    }
  done
  # mkarchiso copies loader.conf and entries into $BUILD_WORK/loader itself
  # but leaves existing subdirectories alone, and copies that whole directory
  # into the ISO and the FAT ESP.
  install -d -m 0755 "$BUILD_WORK/loader/keys/auto"
  install -m 0644 "$secure_boot_tmp/auth/PK.auth" \
    "$secure_boot_tmp/auth/KEK.auth" "$secure_boot_tmp/auth/db.auth" \
    "$BUILD_WORK/loader/keys/auto/"
  # The live image keeps the key and certificate for the installer. The same
  # certificate is the one the enrollment files put in the firmware db, so an
  # installed system signed with it boots under Secure Boot without another
  # enrollment step.
  install -d -m 0755 "$STAGE/airootfs/etc/kibaos/secure-boot"
  install -m 0600 "$secure_boot_tmp/keys/db/db.key" \
    "$STAGE/airootfs/etc/kibaos/secure-boot/db.key"
  install -m 0644 "$secure_boot_tmp/keys/db/db.pem" \
    "$STAGE/airootfs/etc/kibaos/secure-boot/db.pem"
  touch -h -d "@$SOURCE_DATE_EPOCH" \
    "$BUILD_WORK/loader/keys/auto/PK.auth" \
    "$BUILD_WORK/loader/keys/auto/KEK.auth" \
    "$BUILD_WORK/loader/keys/auto/db.auth" \
    "$STAGE/airootfs/etc/kibaos/secure-boot/db.key" \
    "$STAGE/airootfs/etc/kibaos/secure-boot/db.pem"
  rm -rf -- "$secure_boot_tmp"
  SECURE_BOOT_TMP=
}
if (( SECURE_BOOT )); then
  stage_secure_boot
fi

mkarchiso -v -w "$BUILD_WORK" -o "$OUTPUT_DIR" "$STAGE"
# The signed live image already carries its key for the installer; nothing on
# the host needs the private half after mkarchiso has packed the squashfs.
rm -f -- "$STAGE/airootfs/etc/kibaos/secure-boot/db.key" \
  "$BUILD_WORK/x86_64/airootfs/etc/kibaos/secure-boot/db.key"

iso=$(find "$OUTPUT_DIR" -maxdepth 1 -type f -name "$ISO_NAME-*.iso" -printf '%T@ %p\n' | sort -n | tail -1 | cut -d' ' -f2-)
[[ -n $iso ]] || { echo 'build-iso: mkarchiso produced no KibaOS ISO' >&2; exit 1; }
# The name the finished file carries, when a caller names one.
#
# mkarchiso names the image <iso_name>-<iso_version>-<arch>.iso from the
# profile, which is the right name for somebody who boots the medium and the
# wrong one for a pipeline that publishes the file under its build number. The
# rename happens here, before the checksum, the SBOM, the signature and every
# gate below, so all of them describe the file that is published rather than a
# name that only exists on the way there.
if [[ -n ${KIBAOS_ISO_NAME:-} ]]; then
  [[ $KIBAOS_ISO_NAME != */* ]] || {
    echo 'build-iso: KIBAOS_ISO_NAME must be a file name, not a path' >&2
    exit 2
  }
  mv -f -- "$iso" "$OUTPUT_DIR/$KIBAOS_ISO_NAME"
  iso="$OUTPUT_DIR/$KIBAOS_ISO_NAME"
fi
iso_bytes=$(stat -c '%s' "$iso")
if (( iso_bytes > MAX_ISO_BYTES )); then
  echo "build-iso: ISO is ${iso_bytes} bytes, above KIBAOS_MAX_ISO_BYTES=${MAX_ISO_BYTES}" >&2
  if (( LIVE_DESKTOP )); then
    # The desktop is the largest thing this build can add, and it is counted
    # twice on the medium: once inside the squashfs and once as the package
    # files the squashfs beside it installs from. Naming it here is the
    # difference between a build that failed for a reason and one that failed
    # for a number.
    echo 'build-iso: the live desktop is the largest thing in this image; KIBAOS_LIVE_DESKTOP=0 builds the medium without it' >&2
  fi
  exit 1
fi
package_count=$(find "$STAGE/airootfs/opt/kibaos/repo" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' | wc -l)
package_bytes=$(find "$STAGE/airootfs/opt/kibaos/repo" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' -printf '%s\n' | awk '{sum += $1} END {print sum + 0}')
(cd "$(dirname "$iso")" && sha256sum "$(basename "$iso")") | tee "$iso.sha256"
sbom="$iso.sbom.spdx.json"
python3 "$ROOT/../ci/write-iso-sbom.py" \
  --iso "$iso" \
  --repo-dir "$STAGE/airootfs/opt/kibaos/repo" \
  --output "$sbom"
# Sign the image and its SBOM.
#
# A build with no release key used to leave an unsigned image, and a signature
# that nobody could check without the builder's own keyring is only slightly
# better than none. So the key for such a build is made here, used here, and
# thrown away here, and its public half is written beside the image: a reader
# needs the image, the signature and the key on that same filesystem, and
# nothing from this machine.
sign_artifacts() {
  local user=$1
  gpg --batch --yes --local-user "$user" --detach-sign --output "$iso.sig" "$iso"
  gpg --batch --yes --local-user "$user" --detach-sign --output "$sbom.sig" "$sbom"
}

iso_signing_key_file=not-created
if [[ -n $ISO_SIGNING_KEY ]]; then
  sign_artifacts "$ISO_SIGNING_KEY"
  gpg --batch --verify "$iso.sig" "$iso" >/dev/null 2>&1
  gpg --batch --verify "$sbom.sig" "$sbom" >/dev/null 2>&1
  # The public half travels with the image here too, so the release needs
  # nothing from the builder's keyring to check what it is about to publish.
  iso_signing_key_file=$(basename "$iso").signing-key.gpg
  gpg --batch --export "$expected_iso_fingerprint" >"$iso.signing-key.gpg"
elif (( ISO_RANDOM_SIGNING_KEY )); then
  iso_signing_home=$WORK_ROOT/iso-signing-keyring
  rm -rf -- "$iso_signing_home"
  install -d -m 0700 "$iso_signing_home"
  cat >"$WORK_ROOT/iso-signing-key.params" <<'KEYPARAMS'
Key-Type: RSA
Key-Length: 3072
Key-Usage: sign
Name-Real: KibaOS ISO build
Name-Email: iso-signing@kibaos.invalid
Expire-Date: 0
%no-protection
%commit
KEYPARAMS
  GNUPGHOME=$iso_signing_home gpg --batch --quiet --generate-key \
    "$WORK_ROOT/iso-signing-key.params" >/dev/null 2>&1 || {
    echo 'build-iso: could not generate a signing key for this build' >&2
    exit 1
  }
  expected_iso_fingerprint=$(GNUPGHOME=$iso_signing_home gpg --batch --with-colons \
    --list-secret-keys 2>/dev/null | awk -F: '$1 == "fpr" {print toupper($10); exit}')
  [[ $expected_iso_fingerprint =~ ^[0-9A-F]{40,64}$ ]] || {
    echo 'build-iso: generated signing key has no usable fingerprint' >&2
    exit 1
  }
  iso_signing_key_file=$(basename "$iso").signing-key.gpg
  iso_signing_key_path="$iso.signing-key.gpg"
  GNUPGHOME=$iso_signing_home gpg --batch --export "$expected_iso_fingerprint" \
    >"$iso_signing_key_path"
  GNUPGHOME=$iso_signing_home sign_artifacts "$expected_iso_fingerprint"
  # The private half belongs to this build and nothing else.
  rm -rf -- "$iso_signing_home" "$WORK_ROOT/iso-signing-key.params"
fi
sbom_sha256=$(sha256sum "$sbom" | awk '{print $1}')
{
  printf 'arch_snapshot=%s\n' "$KIBAOS_ARCH_SNAPSHOT"
  printf 'source_date_epoch=%s\n' "$SOURCE_DATE_EPOCH"
  printf 'repo_url=%s\n' "$REPO_URL"
  printf 'repo_fingerprint=%s\n' "${expected_fingerprint:-unsigned}"
  printf 'iso_bytes=%s\n' "$iso_bytes"
  printf 'iso_max_bytes=%s\n' "$MAX_ISO_BYTES"
  printf 'package_count=%s\n' "$package_count"
  printf 'package_bytes=%s\n' "$package_bytes"
  printf 'sbom_file=%s\n' "$(basename "$sbom")"
  printf 'sbom_sha256=%s\n' "$sbom_sha256"
  if [[ -f $iso.sig ]]; then
    printf 'iso_signature=%s\n' "$(basename "$iso.sig")"
    printf 'sbom_signature=%s\n' "$(basename "$sbom.sig")"
    printf 'iso_signing_fingerprint=%s\n' "$expected_iso_fingerprint"
    printf 'iso_signing_key=%s\n' "$iso_signing_key_file"
  else
    printf 'iso_signature=not-created\n'
    printf 'sbom_signature=not-created\n'
    printf 'iso_signing_fingerprint=not-set\n'
    printf 'iso_signing_key=not-created\n'
  fi
  printf 'archiso_version=%s\n' "$(pacman -Q archiso 2>/dev/null || printf unknown)"
  printf 'release_channel=%s\n' "$RELEASE_CHANNEL"
  printf 'gui_release=%s\n' "$GUI_RELEASE"
  printf 'secure_boot=%s\n' "$SECURE_BOOT"
  if (( GUI_RELEASE )); then
    printf 'gui_manifest_sha256=%s\n' "$(sha256sum "$STAGE/airootfs/etc/kibaos-installer/gui-release-manifest.json" | awk '{print $1}')"
  else
    # Said rather than left out. ci/verify-iso-artifacts.sh requires a text
    # release to state that it embeds no GUI manifest, in the same way the
    # signature fields say not-created: an absent key and a key that says
    # nothing is embedded are the same string to a reader, and only one of
    # them was written on purpose.
    printf 'gui_manifest_sha256=%s\n' not-embedded
  fi
  packages_lock_sha256=$(cd "$(dirname "$STAGE/airootfs/opt/kibaos/repo/packages.lock")" && sha256sum packages.lock | awk '{print $1}')
  printf 'packages_lock_sha256=%s\n' "$packages_lock_sha256"
} >"$iso.build-info"

# The gate that runs before publication, run here as well, so the signature
# this build just made is checked against the key published beside the image.
# An image that fails it has not produced a releasable artifact, and learning
# that now costs the build instead of the upload.
if [[ -f $iso.sig ]]; then
  "$ROOT/../ci/verify-iso-artifacts.sh" "$iso" --require-signature
else
  "$ROOT/../ci/verify-iso-artifacts.sh" "$iso"
fi
printf '%s\n' "$iso"
