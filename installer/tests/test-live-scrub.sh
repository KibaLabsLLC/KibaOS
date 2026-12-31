#!/usr/bin/env bash
# What the installer takes out of the live image, and why the subtraction
# matters.
#
# The installer copies the live root, so every file that only the medium needs
# has to be removed from the copy. The one that matters most is the account:
# /etc/sysusers.d/kibaos-live.conf makes `liveuser` in wheel, with nothing on
# the medium asking for a password, at every boot. Left in a copied root, every
# installed KibaOS makes that account again on every boot, beside the account
# the install just asked for.
#
# This runs the function the installer runs, against a fixture root with a
# stand-in arch-chroot. It proves the list and the loop; it is not a copy, a
# chroot, a pacstrap or an install, and only a real execute-path run of
# installer/EXECUTE_PATH_CONTRACT.md can prove those.
set -Eeuo pipefail
trap 'case $- in *e*) printf "%s: line %s gave up: %s\n" "${0##*/}" "$LINENO" "$BASH_COMMAND" >&2 ;; esac' ERR

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
AIROOTFS=$ROOT/installer/archiso/airootfs
INSTALL=$ROOT/installer/bin/kibaos-install
BASH_BIN=$(command -v bash)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'live scrub test: %s\n' "$*" >&2; exit 1; }

# Everything only the medium needs, by the name the installer removes. Each is
# in the live tree, so a file renamed there is a missing fixture here rather
# than a list that quietly stopped matching anything.
only_the_medium=(
  etc/sysusers.d/kibaos-live.conf
  etc/tmpfiles.d/kibaos-live.conf
  etc/polkit-1/rules.d/49-kibaos-live-installer.rules
  etc/systemd/system/kibaos-live-desktop.service
  etc/systemd/system/kibaos-live-installer.service
  etc/systemd/system/kibaos-installer-flag.path
  etc/systemd/system/kibaos-installer-flag.service
  usr/local/sbin/kibaos-live-desktop
  usr/local/sbin/kibaos-installer-flag
  usr/local/sbin/kibaos-recovery-screen
  usr/local/bin/kibaos-installer-launch
  usr/share/applications/kibaos-installer.desktop
)
recovery_only_the_medium=(
  etc/systemd/system/kibaos-internet-recovery.service
  etc/systemd/system/kibaos-recovery-hotkey.service
  etc/kibaos/secure-boot/db.key
  etc/kernel/secure-boot-private-key.pem
  usr/local/sbin/kibaos-recovery-start
  usr/local/sbin/kibaos-recovery-hotkey
  usr/local/sbin/kibaos-recovery-gui
  usr/local/sbin/kibaos-recovery-install
  usr/local/sbin/kibaos-verified-boot
  usr/local/lib/kibaos/kibaos_recovery.py
  usr/local/lib/kibaos/kibaos_verified_boot.py
  usr/local/share/kibaos/kibaos-recovery-mascot.png
)
all_only_the_medium=("${only_the_medium[@]}" "${recovery_only_the_medium[@]}")
# The link that enables the desktop unit is made while the image is built, so it
# is not in the tree to check; the removal is what matters.
wants=(
  etc/systemd/system/multi-user.target.wants/kibaos-live-desktop.service
  etc/systemd/system/multi-user.target.wants/kibaos-installer-flag.path
  etc/systemd/system/multi-user.target.wants/kibaos-recovery-hotkey.service
  etc/systemd/system/sysinit.target.wants/kibaos-recovery-hotkey.service
)

for path in "${all_only_the_medium[@]}" "${wants[@]}"; do
  grep -Fq -- "$path" "$INSTALL" ||
    fail "the installer keeps $path in the copied system"
done
for path in "${only_the_medium[@]}"; do
  [[ -e $AIROOTFS/$path ]] || fail "the live tree no longer carries $path"
done
# Why the account matters, in the words the files use: it is in wheel, and the
# medium's passwordless wheel rule goes with it.
grep -Fxq 'm liveuser wheel' "$AIROOTFS/etc/sysusers.d/kibaos-live.conf" ||
  fail 'the live account is not in wheel, so this test is checking the wrong risk'
grep -Fq 'etc/sudoers.d/g_wheel' "$INSTALL" ||
  fail 'the installer keeps the passwordless wheel rule on the copied system'
# And the dry run has to describe what the real run does: a plan that still
# says only "live-session files" while the real run removes an account is a
# plan somebody approves without reading it.
grep -Fq 'the live session, its account, its desktop launcher' "$INSTALL" ||
  fail 'the dry run does not say what the scrub removes'

# The function the installer runs, against a fixture root. arch-chroot is a
# stand-in: its userdel removes the account from the fixture's passwd, and its
# pacman has no live tooling to report, so what this sees is the removals.
install -d "$TMP/bin" "$TMP/target/etc/ssh" "$TMP/target/home/liveuser" \
  "$TMP/target/etc/systemd/system/multi-user.target.wants" \
  "$TMP/target/etc/systemd/system/sysinit.target.wants"
for path in "${all_only_the_medium[@]}"; do
  install -Dm0644 /dev/null "$TMP/target/$path"
done
for path in "${wants[@]}"; do
  ln -s "/etc/systemd/system/$(basename "$path")" "$TMP/target/$path"
done
cat >"$TMP/target/etc/passwd" <<'PASSWD'
root:x:0:0::/root:/bin/bash
liveuser:x:1000:1000::/home/liveuser:/bin/bash
PASSWD
printf '%s\n' 'HOOKS=(base udev archiso)' >"$TMP/target/etc/mkinitcpio.conf"
printf '%s\n' keep >"$TMP/target/etc/ssh/sshd_config"
printf '%s\n' 'live' >"$TMP/target/home/liveuser/notes.txt"

cat >"$TMP/bin/arch-chroot" <<STUB
#!$BASH_BIN
shift
case "\$1" in
  userdel) sed -i '/^liveuser:/d' "$TMP/target/etc/passwd" ;;
esac
exit 0
STUB
chmod 0755 "$TMP/bin/arch-chroot"

scrub=$(awk '/^scrub_live_identity\(\) \{/,/^\}/' "$INSTALL")
[[ -n $scrub ]] || fail 'kibaos-install no longer has a scrub_live_identity function'

MODE=execute
MOUNTPOINT=$TMP/target
log() { :; }
die() { fail "$*"; }
PATH="$TMP/bin:$PATH"
eval "$scrub"
scrub_live_identity

# The subtraction, and what it must not touch.
for path in "${all_only_the_medium[@]}" "${wants[@]}"; do
  [[ ! -e $TMP/target/$path ]] || fail "the copied system still has $path"
done
[[ ! -e $TMP/target/home/liveuser ]] || fail 'the copied system still has the live home'
if grep -q '^liveuser:' "$TMP/target/etc/passwd"; then
  fail 'the copied system still has the live account'
fi
grep -q '^root:' "$TMP/target/etc/passwd" ||
  fail 'the scrub removed the account the install asked for'
[[ -r $TMP/target/etc/ssh/sshd_config ]] ||
  fail "the scrub removed a file that is not only the medium's"
grep -Fq 'HOOKS=(base systemd autodetect' "$TMP/target/etc/mkinitcpio.conf" ||
  fail 'the scrub left the live hook set in the copied system'

echo 'live scrub test: PASS (the copied system keeps no live account, no live session files and no installer route into root, and keeps everything else)'
