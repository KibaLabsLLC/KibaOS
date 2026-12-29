#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
python3 "$ROOT/installer/tests/internet_recovery_test.py"
grep -Fq 'recovery)' "$ROOT/installer/archiso/airootfs/usr/local/sbin/kibaos-installer-autostart"
grep -Fq 'kibaos.installer=recovery' "$ROOT/installer/archiso/efiboot/loader/entries/10-kibaos-recovery.conf"
grep -Fxq 'title   KibaOS Recovery' "$ROOT/installer/archiso/efiboot/loader/entries/10-kibaos-recovery.conf"
HOTKEY_UNIT="$ROOT/installer/archiso/airootfs/etc/systemd/system/kibaos-recovery-hotkey.service"
grep -Fq 'ConditionPathExists=/run/archiso' "$HOTKEY_UNIT"
grep -Fxq 'DefaultDependencies=no' "$HOTKEY_UNIT"
grep -Fxq 'After=systemd-udev-trigger.service' "$HOTKEY_UNIT"
grep -Fxq 'Before=sysinit.target' "$HOTKEY_UNIT"
grep -Fxq 'WantedBy=sysinit.target' "$HOTKEY_UNIT"
! grep -Fq 'After=seatd.service' "$HOTKEY_UNIT"
! grep -Fq 'systemd-udev-settle.service' "$HOTKEY_UNIT"
grep -Fq 'Super+R' "$ROOT/README.md"
grep -Fq 'UEFI firmware does not handle this shortcut' "$ROOT/README.md"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat >"$TMP/installer-start" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${KIBAOS_SECURE_BOOT_KEY:-unset}|$KIBAOS_FORCE_TUI|$KIBAOS_GUI_PROGRAM|$KIBAOS_GUI_LABEL|$*" >"$KIBAOS_RECOVERY_TEST_LOG"
EOF
chmod 0755 "$TMP/installer-start"
KIBAOS_FORCE_TUI=1 \
KIBAOS_SECURE_BOOT_KEY=test-only-key \
KIBAOS_INSTALLER_START="$TMP/installer-start" \
KIBAOS_RECOVERY_TEST_LOG="$TMP/launcher.log" \
  "$ROOT/installer/bin/kibaos-recovery-start" --safe-graphics
grep -Fq 'unset|0|kibaos-recovery-gui|internet recovery|--graphical --safe-graphics' "$TMP/launcher.log"
