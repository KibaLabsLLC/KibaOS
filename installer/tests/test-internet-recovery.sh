#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
python3 "$ROOT/installer/tests/internet_recovery_test.py"
grep -Fq 'recovery)' "$ROOT/installer/archiso/airootfs/usr/local/sbin/kibaos-installer-autostart"
grep -Fq 'kibaos.installer=recovery' "$ROOT/installer/archiso/efiboot/loader/entries/10-kibaos-recovery.conf"
grep -Fxq 'title   KibaOS Recovery' "$ROOT/installer/archiso/efiboot/loader/entries/10-kibaos-recovery.conf"
grep -Fq 'ConditionPathExists=/run/archiso' "$ROOT/installer/archiso/airootfs/etc/systemd/system/kibaos-recovery-hotkey.service"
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
