#!/usr/bin/env bash
# The package installs everything the Android service names for itself.
#
# There was no package() function, so makepkg made an empty metapackage: the
# service, its loop helpers, the pacman hook that re-patches waydroid, the
# sysusers and tmpfiles entries, the D-Bus activation files and the bridge APK
# were installed on no machine. This runs package() out of the recipe and then
# asks the installed service, hook, desktop file and Python for the paths they
# name, because a service that names a binary this package does not install is
# the same failure one file further in.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

srcdir=$TMP/src
pkgdir=$TMP/pkg
install -d "$srcdir" "$pkgdir"

fail() { echo "kibaos-android package contents test: $*" >&2; exit 1; }
installed() { [[ -f $pkgdir/$1 ]] || fail "nothing is installed at $1"; }
runnable() { [[ -x $pkgdir/$1 ]] || fail "$1 is installed without execute permission"; }

printf '#!/bin/sh\nexit 0\n' >"$TMP/mode-script"
install -Dm644 "$HERE/PKGBUILD" "$TMP/mode-probe"
install -Dm644 "$TMP/mode-script" "$TMP/mode-shebang"
modes=1
for probe in "$TMP/mode-probe" "$TMP/mode-shebang"; do
  [[ $(stat -c %a "$probe") == 644 ]] || modes=0
done
(( modes )) || echo "package contents test: this filesystem records no mode, so only paths are checked" >&2
exact() {
  (( modes )) || return 0
  [[ $(stat -c %a "$pkgdir/$1") == "$2" ]] || \
    fail "$1 is mode $(stat -c %a "$pkgdir/$1"), not $2"
}

mapfile -t sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
for file in "${sources[@]}"; do
  case $file in *://*) continue ;; esac
  [[ -e $HERE/$file ]] || fail "the recipe names $file and it is not in the package directory"
  cp -a "$HERE/$file" "$srcdir/$file"
done

(cd "$HERE" && srcdir=$srcdir pkgdir=$pkgdir bash -c '
  set -Eeuo pipefail
  srcdir=$srcdir pkgdir=$pkgdir
  . ./PKGBUILD
  declare -F package >/dev/null || exit 5
  package
') || fail 'package() failed, or the recipe has none, which makes an empty package'

# The service and the three helpers that run beside it.
installed usr/lib/kibaos-android/kibaos-android
runnable usr/lib/kibaos-android/kibaos-android
exact usr/lib/kibaos-android/kibaos-android 755
installed usr/lib/kibaos-android/kibaos-android-loop
runnable usr/lib/kibaos-android/kibaos-android-loop
exact usr/lib/kibaos-android/kibaos-android-loop 755
installed usr/lib/kibaos-android/kibaos-android-patch-waydroid
runnable usr/lib/kibaos-android/kibaos-android-patch-waydroid
exact usr/lib/kibaos-android/kibaos-android-patch-waydroid 755
installed usr/bin/kibaos-apk-check
runnable usr/bin/kibaos-apk-check
exact usr/bin/kibaos-apk-check 755

# The unit, the two entries systemd reads at boot, and the drop-in that waits
# for the container's loop devices.
installed usr/lib/systemd/system/kibaos-android.service
exact usr/lib/systemd/system/kibaos-android.service 644
installed usr/lib/sysusers.d/kibaos-android.conf
exact usr/lib/sysusers.d/kibaos-android.conf 644
installed usr/lib/tmpfiles.d/kibaos-android.conf
exact usr/lib/tmpfiles.d/kibaos-android.conf 644
installed usr/lib/systemd/system/waydroid-container.service.d/kibaos-android-loop.conf
exact usr/lib/systemd/system/waydroid-container.service.d/kibaos-android-loop.conf 644

# The pacman hook, the file manager action, the APK and its key, the image
# manifest, and the two bus files.
installed usr/share/libalpm/hooks/kibaos-android-waydroid.hook
exact usr/share/libalpm/hooks/kibaos-android-waydroid.hook 644
installed usr/bin/kibaos-android-install
runnable usr/bin/kibaos-android-install
exact usr/bin/kibaos-android-install 755
installed usr/share/applications/kibaos-android-install.desktop
exact usr/share/applications/kibaos-android-install.desktop 644
installed usr/share/kibaos-android/kibaos-bridge.apk
exact usr/share/kibaos-android/kibaos-bridge.apk 644
installed usr/share/kibaos-android/release.gpg
exact usr/share/kibaos-android/release.gpg 644
installed etc/kibaos-android/images.json
exact etc/kibaos-android/images.json 644
installed usr/share/dbus-1/system.d/org.kibaos.Android1.conf
exact usr/share/dbus-1/system.d/org.kibaos.Android1.conf 644
installed usr/share/dbus-1/system-services/org.kibaos.Android1.service
exact usr/share/dbus-1/system-services/org.kibaos.Android1.service 644
installed usr/share/licenses/kibaos-android/LICENSE
exact usr/share/licenses/kibaos-android/LICENSE 644

# Every path the installed files name for this package is in the package.
start=$(sed -n 's/^ExecStart=//p' "$HERE/kibaos-android.service" | cut -d' ' -f1)
[[ -x $pkgdir$start ]] || fail "kibaos-android.service runs $start, which is not installed"
pre=$(sed -n 's/^ExecStartPre=//p' "$HERE/kibaos-android-loop.conf" | cut -d' ' -f1)
[[ -x $pkgdir$pre ]] || fail "the loop drop-in runs $pre, which is not installed"
hook=$(sed -n 's/^Exec = //p' "$HERE/kibaos-android-waydroid.hook" | cut -d' ' -f1)
[[ -x $pkgdir$hook ]] || fail "the pacman hook runs $hook, which is not installed"
desktop=$(sed -n 's/^Exec=//p' "$HERE/kibaos-android-install.desktop" | cut -d' ' -f1)
[[ -x $pkgdir/usr/bin/$desktop ]] ||
  fail "the desktop entry runs $desktop, which is not installed"

# The constants in the service itself, read from the source and not guessed.
grep -Fq 'BRIDGE_APK = "/usr/share/kibaos-android/kibaos-bridge.apk"' \
  "$HERE/kibaos-android" || fail 'the service no longer names the bridge APK path'
installed usr/share/kibaos-android/kibaos-bridge.apk
grep -Fq 'RELEASE_KEYRING = "/usr/share/kibaos-android/release.gpg"' \
  "$HERE/kibaos-android" || fail 'the service no longer names the release keyring'
installed usr/share/kibaos-android/release.gpg
grep -Fq '"/etc/kibaos-android/images.json"' "$HERE/kibaos-android" ||
  fail 'the service no longer reads the manifest from /etc/kibaos-android'
installed etc/kibaos-android/images.json
grep -Fq 'checker = "/usr/bin/kibaos-apk-check"' "$HERE/kibaos-android" ||
  fail 'the service no longer runs /usr/bin/kibaos-apk-check'
installed usr/bin/kibaos-apk-check

# The bus name in the unit, the activation file and the policy are one name.
name=$(sed -n 's/^BusName=//p' "$HERE/kibaos-android.service")
[[ -n $name ]] || fail 'the unit owns no bus name'
grep -Fq "<allow own=\"$name\"/>" \
  "$pkgdir/usr/share/dbus-1/system.d/org.kibaos.Android1.conf" ||
  fail "the unit owns $name and the bus policy does not allow it"
grep -Fxq "Name=$name" \
  "$pkgdir/usr/share/dbus-1/system-services/org.kibaos.Android1.service" ||
  fail "the activation file does not activate $name"

# The manifest is signed by the key beside it, so the install script does not
# keep an old one: backup= must not name it, and the recipe must say why.
if grep -Fq 'etc/kibaos-android/images.json' <(cd "$HERE" && bash -c '
    set -eu; source ./PKGBUILD; printf "%s\n" "${backup[@]}"'); then
  fail 'the signed image manifest is in backup=, which would keep a manifest the new key did not sign'
fi

mapfile -t recipe_sources < <(cd "$HERE" && bash -c '
  set -eu; source ./PKGBUILD; printf "%s\n" "${source[@]}"' | sed 's/::.*//')
mapfile -t info_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO" | sed 's/::.*//')
[[ $(printf '%s\n' "${recipe_sources[@]}") == $(printf '%s\n' "${info_sources[@]}") ]] ||
  fail '.SRCINFO and PKGBUILD list different sources'
count=$(sed -n 's/^\tsha256sums = .*/x/p' "$HERE/.SRCINFO" | wc -l)
[[ ${count:-0} -eq ${#recipe_sources[@]} ]] ||
  fail ".SRCINFO lists $count checksums against ${#recipe_sources[@]} sources"
pkgrel=$(sed -n 's/^pkgrel=//p' "$HERE/PKGBUILD")
grep -Fxq "	pkgrel = $pkgrel" "$HERE/.SRCINFO" ||
  fail ".SRCINFO does not say pkgrel = $pkgrel, so it is stale"

echo "package contents test: PASS (service, loop helpers, hook, sysusers, tmpfiles, D-Bus, manifest, $(find "$pkgdir" -type f | wc -l) files)"
