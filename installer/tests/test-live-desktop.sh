#!/usr/bin/env bash
# The live desktop entry: the desktop with no login, and the installer from it.
#
# The medium grows a third way to boot. `gui` and `text` start an installer;
# `desktop` starts the KibaDE desktop from this medium so somebody can try it,
# and the desktop carries an entry that starts the same installer. None of that
# may turn into a login screen, a black screen, or a disk that was written
# without being asked.
#
# Everything here runs against fakes: no seatd, no systemd, no live account and
# no GPU. What a real boot has to prove is named at the end of the file.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
AIROOTFS=$ROOT/installer/archiso/airootfs
AUTOSTART=$AIROOTFS/usr/local/sbin/kibaos-installer-autostart
LIVE=$AIROOTFS/usr/local/sbin/kibaos-live-desktop
LAUNCH=$AIROOTFS/usr/local/bin/kibaos-installer-launch
DESKTOP_FILE=$AIROOTFS/usr/share/applications/kibaos-installer.desktop
RULE=$AIROOTFS/etc/polkit-1/rules.d/49-kibaos-live-installer.rules
SYSUSERS=$AIROOTFS/etc/sysusers.d/kibaos-live.conf
TMPFILES=$AIROOTFS/etc/tmpfiles.d/kibaos-live.conf
UNIT=$AIROOTFS/etc/systemd/system/kibaos-live-desktop.service
INSTALLER_UNIT=$AIROOTFS/etc/systemd/system/kibaos-live-installer.service
INSTALLER_FLAG_HELPER=$AIROOTFS/usr/local/sbin/kibaos-installer-flag
AUTOSTART_UNIT=$AIROOTFS/etc/systemd/system/kibaos-installer-autostart.service
PROBE=$ROOT/installer/lib/kibaos-probe.sh
BASH_BIN=$(command -v bash)

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "live desktop test: $*" >&2; exit 1; }

# Fail if a file matches, with a sentence rather than a line number. `! grep`
# under `set -e` is a comment and cannot fail, which is why the repository
# has assert.sh; this file only needs the negative half.
refute() { # pattern, file, message
  if grep -Eiq -- "$1" "$2"; then
    printf 'live desktop test: %s: %s\n' "$3" "${2##*/}" >&2
    exit 1
  fi
}

install -d -m 0755 "$TMP/bin" "$TMP/bin-no-labwc"

# A fake machine in the shape kibaos-probe.sh already reads.
machine() { # name, available memory in kB, driver
  local name=$1 kib=$2 driver=$3
  install -d -m 0755 "$TMP/$name/dri" "$TMP/$name/sys/renderD128/device"
  : >"$TMP/$name/dri/renderD128"
  printf 'DRIVER=%s\n' "$driver" >"$TMP/$name/sys/renderD128/device/uevent"
  printf 'MemTotal: %s kB\nMemAvailable: %s kB\n' "$kib" "$kib" \
    >"$TMP/$name/meminfo"
}
machine roomy 8000000 i915   # 7.6 GB: the desktop has somewhere to run
machine tight 1500000 i915   # 1.4 GB: below the 4 GB floor, so KibaOS Recovery replaces the desktop

# The fakes the live path runs. Each writes down what it was asked to do, in a
# directory the test owns, because half of these assertions are about a program
# that must not have run at all.
cat >"$TMP/start" <<STUB
#!$BASH_BIN
printf '%s\n' "\$*" >>"$TMP/start.calls"
printf 'reader=%s\n' "\${KIBAOS_ACCESS_SCREEN_READER:-}" >>"$TMP/start.calls"
STUB
cat >"$TMP/session" <<STUB
#!$BASH_BIN
printf 'ran\n' >>"$TMP/session.calls"
printf 'user=%s\n' "\${USER:-}" >>"$TMP/session.calls"
printf 'home=%s\n' "\${HOME:-}" >>"$TMP/session.calls"
printf 'runtime=%s\n' "\${XDG_RUNTIME_DIR:-}" >>"$TMP/session.calls"
printf 'session-type=%s\n' "\${XDG_SESSION_TYPE:-}" >>"$TMP/session.calls"
STUB
cat >"$TMP/setpriv" <<STUB
#!$BASH_BIN
printf '%s\n' "\$*" >>"$TMP/setpriv.calls"
while (( \$# )); do
  [[ \$1 != -- ]] || { shift; break; }
  shift
done
exec "\$@"
STUB
cat >"$TMP/shell" <<STUB
#!$BASH_BIN
printf 'shell\n' >>"$TMP/shell.calls"
STUB
cat >"$TMP/systemctl" <<STUB
#!$BASH_BIN
printf '%s\n' "\$*" >>"$TMP/systemctl.calls"
exit "\${FAKE_SYSTEMCTL_STATUS:-0}"
STUB
cat >"$TMP/installer" <<STUB
#!$BASH_BIN
printf 'installer\n' >>"$TMP/installer.calls"
STUB
cat >"$TMP/bin/labwc" <<STUB
#!$BASH_BIN
exit 0
STUB
# A boot screen and a session that write to one log, so the test can prove the
# splash is handed off just before the desktop starts and not before it.
cat >"$TMP/fake-plymouth" <<STUB
#!$BASH_BIN
printf 'plymouth %s\n' "\$*" >>"$TMP/handoff.log"
exit 0
STUB
cat >"$TMP/session-animation" <<STUB
#!$BASH_BIN
printf 'session\n' >>"$TMP/handoff.log"
STUB
# A file that says what it is. An empty one is not executable on a filesystem
# that decides the bit from the contents, and the check this stands in for is
# one the image's own file_permissions sets.
printf '#!%s\nexit 0\n' "$BASH_BIN" >"$TMP/ash"
: >"$TMP/no-such-socket"
chmod +x "$TMP/start" "$TMP/session" "$TMP/setpriv" "$TMP/shell" \
  "$TMP/systemctl" "$TMP/bin/labwc" "$TMP/ash" \
  "$TMP/fake-plymouth" "$TMP/session-animation" "$TMP/installer"

# Keep the next-boot flag out of the host's /var/lib/kibaos and efivars.
export KIBAOS_INSTALLER_FLAG="$TMP/no-installer-flag"
export KIBAOS_EFIVARS_DIR="$TMP/no-efivars"
export KIBAOS_INSTALLER_START="$TMP/installer"

uid=$(id -u)
gid=$(id -g)

# The live path, with everything faked around it. `KIBAOS_LIVE_SEAT_PRESENT`
# is the file's own test seam: a unix socket cannot be made in a checkout, and
# the seat check itself is one `test -S` that only a real boot can prove.
live() { # name, machine, then extra environment
  local name=$1 machine_dir=$2
  shift 2
  : >"$TMP/console.$name"
  rm -f "$TMP/session.calls" "$TMP/setpriv.calls" "$TMP/shell.calls"
  env \
    KIBAOS_LIVE_USER="$(id -un)" \
    KIBAOS_LIVE_CONSOLE="$TMP/console.$name" \
    KIBAOS_LIVE_RUNTIME="$TMP/runtime.$name" \
    KIBAOS_LIVE_SHELL="$TMP/shell" \
    KIBAOS_SETPRIV="$TMP/setpriv" \
    KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
    KIBAOS_LIVE_SEAT_SOCKET="$TMP/no-such-socket" \
    KIBAOS_PROBE_LIB="$PROBE" \
    KIBAOS_PROBE_DRI_DIR="$TMP/$machine_dir/dri" \
    KIBAOS_PROBE_DRM_DIR="$TMP/$machine_dir/sys" \
    KIBAOS_PROBE_MEMINFO="$TMP/$machine_dir/meminfo" \
    KIBAOS_RECOVERY_MEMINFO="$TMP/$machine_dir/meminfo" \
    KIBAOS_PROBE_GL_TIMEOUT=0 \
    KIBAOS_LIVE_SESSION="$TMP/session" \
    KIBAOS_LIVE_ASH="$TMP/ash" \
    PATH="$TMP/bin:$PATH" \
    "$@" \
    "$LIVE" >"$TMP/live.$name.out" 2>&1 ||
    fail "the live path failed on $name"
}

autostart() { # request
  printf 'quiet splash kibaos.installer=%s\n' "$1" >"$TMP/cmdline"
  rm -f "$TMP/start.calls" "$TMP/stamp"
  env \
    KIBAOS_CMDLINE_FILE="$TMP/cmdline" \
    KIBAOS_INSTALLER_START="$TMP/start" \
    KIBAOS_AUTOSTART_STAMP="$TMP/stamp" \
    KIBAOS_ANSWERS_DEVICE= \
    "$AUTOSTART" >"$TMP/autostart.out" 2>&1 ||
    fail "the autostart failed on '$1'"
}

# 1. The request the menu writes, read once.
#
# `desktop` is understood and starts nothing here: the session is a user
# session on the same console and its own unit starts it. Falling into the typo
# branch would tell somebody their boot line was wrong when it was not, and
# starting an installer would be the one thing the entry did not ask for.
autostart desktop
[[ ! -s $TMP/start.calls ]] ||
  fail "kibaos.installer=desktop started an installer"
grep -Fq 'This entry starts the KibaOS desktop' "$TMP/autostart.out" ||
  fail 'kibaos.installer=desktop was not answered'
grep -Fq 'kibaos-installer-start' "$TMP/autostart.out" ||
  fail 'the desktop request did not say how to reach the installer'

# And every request that existed still starts exactly what it started.
autostart gui
grep -Fxq -- '--graphical' "$TMP/start.calls" ||
  fail 'gui no longer starts the graphical installer'
autostart safe
grep -Fxq -- '--graphical --safe-graphics' "$TMP/start.calls" ||
  fail 'safe is no longer the safe-graphics installer'
autostart text
grep -Fxq -- '--text' "$TMP/start.calls" ||
  fail 'text no longer starts the text installer'
autostart speech
grep -Fxq -- 'reader=yes' "$TMP/start.calls" ||
  fail 'speech no longer records the screen reader'
grep -Fxq -- '--text' "$TMP/start.calls" ||
  fail 'speech no longer starts the text installer'
autostart none
[[ ! -s $TMP/start.calls ]] || fail 'the recovery console now starts an installer'
autostart nonsense
[[ ! -s $TMP/start.calls ]] || fail 'a typo now starts an installer'
grep -Fq "'nonsense' is not one of the installers" "$TMP/autostart.out" ||
  fail 'a typo is no longer reported'

# 2. Exactly one unit claims tty1, whichever entry was booted, and the desktop
# one is not an installer and has no login in it.
grep -Fxq 'ConditionKernelCommandLine=kibaos.installer=desktop' "$UNIT" || {
  echo 'the live desktop unit would start on every boot entry' >&2
  exit 1
}
grep -Fxq 'ConditionKernelCommandLine=!kibaos.installer=desktop' "$AUTOSTART_UNIT" || {
  echo 'the installer console would also start on the desktop entry' >&2
  exit 1
}
grep -Fxq 'ExecStart=/usr/local/sbin/kibaos-live-desktop' "$UNIT" || {
  echo 'the live desktop unit does not run the live desktop' >&2
  exit 1
}
grep -Fxq 'Conflicts=getty@tty1.service' "$UNIT" || {
  echo 'the live desktop does not replace the console it draws on' >&2
  exit 1
}
grep -Fxq 'Before=getty@tty1.service' "$UNIT" || {
  echo 'the login console could take tty1 before the desktop does' >&2
  exit 1
}
grep -Fxq 'After=plymouth-quit.service' "$UNIT" || {
  echo 'the desktop can start before the boot screen has gone' >&2
  exit 1
}
grep -Fxq 'After=seatd.service' "$UNIT" || {
  echo 'the desktop can start before there is a seat to open' >&2
  exit 1
}
for file in "$UNIT" "$INSTALLER_UNIT"; do
  refute '^[[:space:]]*PAMName=' "$file" 'the live path starts a PAM session'
  refute '^[[:space:]]*Exec[A-Za-z]*=.*greetd' "$file" \
    'the live path starts the greeter'
done
# The script itself, with its comments taken out: only code counts here, and
# the header deliberately says that this path starts no greetd and no PAM.
if sed 's/#.*//' "$LIVE" | grep -Eiq 'greetd|PAMName'; then
  echo 'the live desktop script starts a greetd or a PAM session' >&2
  exit 1
fi
grep -Fq '/usr/bin/chromiumos-ash-session' "$LIVE" || {
  echo 'the live session does not start the packaged desktop session' >&2
  exit 1
}

# The installer is a root program on the console, started by the desktop and
# never by a boot, so it is a separate unit with no [Install] section.
grep -Fxq 'ExecStart=/usr/local/sbin/kibaos-installer-start' "$INSTALLER_UNIT" || {
  echo 'the desktop launcher does not open the installer every entry starts' >&2
  exit 1
}
grep -Eq '^Conflicts=.*(^|[[:space:]])kibaos-live-desktop\.service([[:space:]]|$)' \
  "$INSTALLER_UNIT" || {
  echo 'the installer would leave the desktop holding the console' >&2
  exit 1
}
grep -Fxq 'TTYPath=/dev/tty1' "$INSTALLER_UNIT" || {
  echo 'the installer does not draw on the console the desktop gave up' >&2
  exit 1
}
if grep -Eq '^\[Install\]' "$INSTALLER_UNIT"; then
  echo 'the desktop installer unit can be enabled, and would start at boot' >&2
  exit 1
fi

# 3. The desktop, as the unprivileged live account.
live good roomy KIBAOS_LIVE_SEAT_PRESENT=1
grep -Fxq 'ran' "$TMP/session.calls" ||
  fail 'the desktop session never ran on a machine that can draw one'
grep -Fq -- "--reuid=$uid" "$TMP/setpriv.calls" ||
  fail 'the session did not drop to the live account'
grep -Fq -- "--regid=$gid" "$TMP/setpriv.calls" ||
  fail "the session did not drop to the live account's group"
grep -Fxq 'runtime='"$TMP"'/runtime.good' "$TMP/session.calls" ||
  fail 'the session did not get the private runtime directory'
grep -Fxq 'session-type=wayland' "$TMP/session.calls" ||
  fail 'the session was not told it is a Wayland session'
grep -Fq 'This is a trial' "$TMP/live.good.out" ||
  fail 'the live session did not say what is temporary'
grep -Fq 'Install KibaOS' "$TMP/live.good.out" ||
  fail 'the live session did not say how to keep KibaOS'
grep -Fq 'The KibaOS desktop stopped' "$TMP/live.good.out" ||
  fail 'a desktop that ended was not explained'
grep -Fq 'kibaos-installer-start' "$TMP/live.good.out" ||
  fail 'the end of a session did not say how to reach the installer'
[[ -s $TMP/shell.calls ]] ||
  fail 'a session that ended left the console with nothing to type at'

# The trial notice and the ending are on the console, not only in a journal.
grep -Fq 'The KibaOS desktop stopped' "$TMP/console.good" ||
  fail 'the reason a session ended never reached the console'

# 3b. The boot animation stays up until the desktop starts. The boot screen is
# handed off with --retain-splash only after the account, seat and runtime
# checks finish, and the trial notice is not written over the animation.
: >"$TMP/handoff.log"
live animation roomy KIBAOS_LIVE_SEAT_PRESENT=1 \
  KIBAOS_PLYMOUTH="$TMP/fake-plymouth" \
  KIBAOS_LIVE_SESSION="$TMP/session-animation"
retain_line=$(grep -n '^plymouth quit --retain-splash$' "$TMP/handoff.log" | head -1 | cut -d: -f1)
session_line=$(grep -n '^session$' "$TMP/handoff.log" | head -1 | cut -d: -f1)
plain_line=$(grep -n '^plymouth quit$' "$TMP/handoff.log" | head -1 | cut -d: -f1)
[[ -n $retain_line ]] ||
  fail 'the boot animation was not handed off with --retain-splash'
[[ -n $session_line ]] || fail 'the desktop session did not start'
(( retain_line < session_line )) ||
  fail 'the desktop started before the boot animation was handed off'
if [[ -n $plain_line ]] && (( plain_line < session_line )); then
  fail 'the text console was restored before the desktop started'
fi
grep -Fxq 'plymouth --wait' "$TMP/handoff.log" ||
  fail 'the desktop did not wait for Plymouth to release the display'
if grep -Fq 'This is a trial' "$TMP/console.animation"; then
  fail 'the live desktop wrote its notice over the boot animation'
fi

# 4. Low memory shows KibaOS Recovery instead of the desktop: below the 4 GB
# floor the desktop is not started, the recovery page is drawn on the console,
# and the shell is left open underneath it.
: >"$TMP/console.tight"
rm -f "$TMP/session.calls" "$TMP/setpriv.calls" "$TMP/shell.calls"
env \
  KIBAOS_LIVE_USER="$(id -un)" \
  KIBAOS_LIVE_CONSOLE="$TMP/console.tight" \
  KIBAOS_LIVE_RUNTIME="$TMP/runtime.tight" \
  KIBAOS_LIVE_SHELL="$TMP/shell" \
  KIBAOS_SETPRIV="$TMP/setpriv" \
  KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
  KIBAOS_LIVE_SEAT_PRESENT=1 \
  KIBAOS_PROBE_LIB="$PROBE" \
  KIBAOS_PROBE_DRI_DIR="$TMP/tight/dri" \
  KIBAOS_PROBE_DRM_DIR="$TMP/tight/sys" \
  KIBAOS_PROBE_MEMINFO="$TMP/tight/meminfo" \
  KIBAOS_RECOVERY_MEMINFO="$TMP/tight/meminfo" \
  KIBAOS_PROBE_GL_TIMEOUT=0 \
  KIBAOS_LIVE_SESSION="$TMP/session" \
  KIBAOS_LIVE_ASH="$TMP/ash" \
  PATH="$TMP/bin:$PATH" \
  "$LIVE" >"$TMP/live.tight.out" 2>&1 || true
[[ ! -s $TMP/session.calls ]] ||
  fail 'the desktop started on a machine below the 4 GB floor'
grep -Fq 'KibaOS Recovery' "$TMP/console.tight" ||
  fail 'the low-memory console did not show the KibaOS Recovery heading'
grep -Fq 'not enough memory' "$TMP/console.tight" ||
  fail 'the recovery screen did not say there is not enough memory'
grep -Fq '4 GB' "$TMP/console.tight" ||
  fail 'the recovery screen did not name the 4 GB requirement'
[[ -s $TMP/shell.calls ]] ||
  fail 'the recovery screen left the console with nothing to type at'
if grep -Fq 'This is a trial' "$TMP/live.tight.out"; then
  fail 'the low-memory machine reached the trial notice'
fi

# 5. The desktop is missing from the image, piece by piece.
live nosession roomy KIBAOS_LIVE_SEAT_PRESENT=1 KIBAOS_LIVE_SESSION="$TMP/absent"
[[ ! -s $TMP/session.calls ]] || fail 'a missing session was run anyway'
grep -Fq 'no KibaOS desktop in it' "$TMP/live.nosession.out" ||
  fail 'a missing desktop was not explained'
grep -Fq "$TMP/absent" "$TMP/live.nosession.out" ||
  fail 'a missing desktop did not say which piece is missing'
grep -Fq 'kibaos-installer-start' "$TMP/live.nosession.out" ||
  fail 'a missing desktop did not say how to reach the installer'
[[ -s $TMP/shell.calls ]] || fail 'a missing desktop left no way to type'

live noash roomy KIBAOS_LIVE_SEAT_PRESENT=1 KIBAOS_LIVE_ASH="$TMP/absent"
grep -Fq 'the desktop itself' "$TMP/live.noash.out" ||
  fail 'a missing desktop binary was not named'

# A path without labwc on it, and everything else still there.
env \
  KIBAOS_LIVE_USER="$(id -un)" \
  KIBAOS_LIVE_CONSOLE="$TMP/console.nocompositor" \
  KIBAOS_LIVE_RUNTIME="$TMP/runtime.nocompositor" \
  KIBAOS_LIVE_SHELL="$TMP/shell" \
  KIBAOS_SETPRIV="$TMP/setpriv" \
  KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
  KIBAOS_LIVE_SEAT_PRESENT=1 \
  KIBAOS_PROBE_LIB="$PROBE" \
  KIBAOS_PROBE_DRI_DIR="$TMP/roomy/dri" \
  KIBAOS_PROBE_DRM_DIR="$TMP/roomy/sys" \
  KIBAOS_PROBE_MEMINFO="$TMP/roomy/meminfo" \
  KIBAOS_LIVE_SESSION="$TMP/session" \
  KIBAOS_LIVE_ASH="$TMP/ash" \
  PATH="$TMP/bin-no-labwc:$PATH" \
  "$LIVE" >"$TMP/live.nocompositor.out" 2>&1 || true
grep -Fq 'the compositor the desktop draws on (labwc)' \
  "$TMP/live.nocompositor.out" ||
  fail 'a missing compositor was not named'
grep -Fq 'no KibaOS desktop in it' "$TMP/live.nocompositor.out" ||
  fail 'a missing compositor was not reported as a missing desktop'

# 6. No account, and no seat: both say what to do rather than leaving a bare
# prompt on a medium that has no password to type at it.
env \
  KIBAOS_LIVE_USER=no-such-kibaos-user \
  KIBAOS_LIVE_CONSOLE="$TMP/console.noaccount" \
  KIBAOS_LIVE_SHELL="$TMP/shell" \
  KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
  "$LIVE" >"$TMP/live.noaccount.out" 2>&1 || true
grep -Fq 'has no account to run as' "$TMP/live.noaccount.out" ||
  fail 'a missing live account was not explained'

live noseat roomy
grep -Fq 'cannot reach the screen' "$TMP/live.noseat.out" ||
  fail 'a missing seat was not explained'
grep -Fq 'Restart this computer' "$TMP/live.noseat.out" ||
  fail 'a missing seat gave nothing to do next'
[[ ! -s $TMP/session.calls ]] || fail 'the desktop started with no seat'

# 6b. seatd's own group is `seat` (seatd's sysusers file says `g seat - -`),
# and the live account must join it before setpriv starts the session. Getting
# this wrong is what made the compositor fail with "Permission denied" on
# /run/seatd.sock while libseat fell through to logind, which has no session
# on this path.
install -d -m 0755 "$TMP/seat-bin"
cat >"$TMP/seat-bin/getent" <<STUB
#!$BASH_BIN
if [[ "\$1" == group && "\$2" == seat ]]; then
  printf 'seat:x:4242:\n'
  exit 0
fi
if [[ "\$1" == group && "\$2" == seatd ]]; then
  exit 2
fi
exec /usr/bin/getent "\$@"
STUB
cat >"$TMP/seat-bin/usermod" <<STUB
#!$BASH_BIN
printf '%s\n' "\$*" >>"$TMP/usermod.calls"
: >"$TMP/seat-added"
STUB
cat >"$TMP/seat-bin/id" <<STUB
#!$BASH_BIN
if [[ "\$1" == -G ]]; then
  printf '%s' "\$(/usr/bin/id -G "\$@")"
  [[ ! -e "$TMP/seat-added" ]] || printf ' 4242'
  printf '\n'
  exit 0
fi
exec /usr/bin/id "\$@"
STUB
chmod +x "$TMP/seat-bin/getent" "$TMP/seat-bin/usermod" "$TMP/seat-bin/id"
rm -f "$TMP/usermod.calls" "$TMP/seat-added"
live seatgroup roomy KIBAOS_LIVE_SEAT_PRESENT=1 \
  PATH="$TMP/seat-bin:$TMP/bin:$PATH"
grep -Fxq -- "-aG seat -- $(id -un)" "$TMP/usermod.calls" ||
  fail 'the live account was not added to seatd group seat'
grep -Fq -- '--groups=' "$TMP/setpriv.calls" ||
  fail 'the session was not given supplementary groups'
grep -Fq '4242' "$TMP/setpriv.calls" ||
  fail 'the session was not given the seat group'
grep -Fxq 'ran' "$TMP/session.calls" ||
  fail 'the session did not start after joining the seat group'

# The group is not touched until the real socket is there: no socket means no
# usermod attempt, even when seat's group exists.
rm -f "$TMP/usermod.calls" "$TMP/seat-added"
live noseatgroup roomy PATH="$TMP/seat-bin:$TMP/bin:$PATH"
[[ ! -s $TMP/usermod.calls ]] ||
  fail 'the seat group was changed before the seat socket existed'
grep -Fq 'cannot reach the screen' "$TMP/live.noseatgroup.out" ||
  fail 'a missing seat socket was not reported'
[[ ! -s $TMP/session.calls ]] || fail 'the session started with no seat socket'

# 7. The installer, from the desktop.
[[ -x $LAUNCH ]] || {
  echo "the installer launcher is not executable: $LAUNCH" >&2
  echo 'it has to be added with mode 100755 (on a checkout with core.filemode=false, git update-index --chmod=+x)' >&2
  exit 1
}
grep -Fxq 'Exec=kibaos-installer-launch' "$DESKTOP_FILE" || {
  echo 'the desktop entry does not start the installer launcher' >&2
  exit 1
}
grep -Fq 'temporary' "$DESKTOP_FILE" || {
  echo 'the desktop entry does not say what is temporary' >&2
  exit 1
}

: >"$TMP/console.launch"
flag=$TMP/flag-next-boot
rm -f "$flag" "$TMP/systemctl.calls"
env \
  KIBAOS_INSTALLER_FLAG="$flag" \
  KIBAOS_SYSTEMCTL="$TMP/systemctl" \
  KIBAOS_LIVE_CONSOLE="$TMP/console.launch" \
  "$LAUNCH" >"$TMP/launch.out" 2>&1 ||
  fail 'the launcher failed to write the next-boot flag'
[[ -f $flag ]] || fail 'the launcher did not write the next-boot installer flag'
[[ ! -s $TMP/systemctl.calls ]] ||
  fail 'the launcher still tries to start the installer unit instead of using the flag'

if env \
  KIBAOS_INSTALLER_FLAG=/dev/null/flag \
  KIBAOS_LIVE_CONSOLE="$TMP/console.launch" \
  "$LAUNCH" >"$TMP/launch.refused.out" 2>&1; then
  fail 'a flag that could not be written was reported as success'
fi
grep -Fq 'Restart this computer and try again from the desktop' \
  "$TMP/launch.refused.out" ||
  fail 'a flag failure gave no way forward'
grep -Fq 'The installer could not be scheduled' "$TMP/console.launch" ||
  fail 'a flag failure never reached the console'

# 7b. On the next boot the flag starts the installer instead of the desktop,
# and the flag is consumed.
: >"$TMP/flag-reboot"
rm -f "$TMP/installer.calls" "$TMP/session.calls" "$TMP/shell.calls"
env \
  KIBAOS_INSTALLER_FLAG="$TMP/flag-reboot" \
  KIBAOS_INSTALLER_START="$TMP/installer" \
  KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
  "$LIVE" >"$TMP/live.reboot.out" 2>&1 ||
  fail 'the live desktop could not start the flagged installer'
grep -Fxq 'installer' "$TMP/installer.calls" ||
  fail 'the next-boot flag did not start the installer'
[[ ! -e $TMP/flag-reboot ]] ||
  fail 'the next-boot installer flag was not consumed'
[[ ! -s $TMP/session.calls ]] ||
  fail 'the desktop started even though the next-boot flag was present'
[[ ! -s $TMP/shell.calls ]] ||
  fail 'a flagged installer left a shell behind instead of the installer only'

# 7c. The live root is RAM-backed, so a root helper mirrors the file flag into
# a UEFI variable and the next boot reads that variable too.
mkdir -p "$TMP/helper-efivars" "$TMP/efivars-boot"
env \
  KIBAOS_INSTALLER_FLAG="$TMP/helper.flag" \
  KIBAOS_EFIVARS_DIR="$TMP/helper-efivars" \
  "$INSTALLER_FLAG_HELPER" ||
  fail 'the flag helper failed to write the file and firmware flags'
[[ -f $TMP/helper.flag ]] || fail 'the flag helper did not write the file flag'
efi=$TMP/helper-efivars/KibaOSInstallerNextBoot-6b696261-6f73-4e65-7874-426f6f740001
[[ -s $efi ]] || fail 'the flag helper did not write the firmware flag'
[[ $(tail -c 1 "$efi" | od -An -tu1 | tr -d '[:space:]') == 1 ]] ||
  fail 'the firmware flag does not hold the next-boot value'
printf '\x07\x00\x00\x00\x01' \
  >"$TMP/efivars-boot/KibaOSInstallerNextBoot-6b696261-6f73-4e65-7874-426f6f740001"
rm -f "$TMP/installer.calls" "$TMP/session.calls" "$TMP/shell.calls"
env \
  KIBAOS_INSTALLER_FLAG="$TMP/no-file-flag" \
  KIBAOS_EFIVARS_DIR="$TMP/efivars-boot" \
  KIBAOS_INSTALLER_START="$TMP/installer" \
  KIBAOS_PLYMOUTH="$TMP/no-plymouth" \
  "$LIVE" >"$TMP/live.reboot-efi.out" 2>&1 ||
  fail 'the live desktop could not start the firmware-flagged installer'
grep -Fxq 'installer' "$TMP/installer.calls" ||
  fail 'the firmware flag did not start the installer'
[[ ! -e $TMP/efivars-boot/KibaOSInstallerNextBoot-6b696261-6f73-4e65-7874-426f6f740001 ]] ||
  fail 'the firmware installer flag was not consumed'
[[ ! -s $TMP/session.calls ]] ||
  fail 'the desktop started even though the firmware flag was present'

# 8. The one privileged step, the account it runs as, and the home that does
# not survive a reboot.
grep -Fq 'org.freedesktop.systemd1.manage-units' "$RULE" ||
  fail 'the polkit rule does not name the action it grants'
grep -Fq 'kibaos-live-installer.service' "$RULE" ||
  fail 'the polkit rule does not name the unit it grants'
grep -Fq 'subject.isInGroup("wheel")' "$RULE" ||
  fail 'the polkit rule is not scoped to the wheel group'
grep -Fq 'polkit.Result.YES' "$RULE" ||
  fail 'the polkit rule never grants anything'
refute '^[[:space:]]*(if|return).*subject\.(local|active)' "$RULE" \
  'the polkit rule requires a logind session, and this session has none'
grep -Fq 'u liveuser 1000 "KibaOS Live User" /home/liveuser /bin/bash' "$SYSUSERS" ||
  fail 'the live account is not made by sysusers'
grep -Fq 'd /home 0777 root root -' "$TMPFILES" ||
  fail 'the live /home is not made readable, writable and enterable by all'
grep -Fq 'd /home/liveuser 0777 liveuser liveuser -' "$TMPFILES" ||
  fail 'the live home is not made readable, writable and enterable by all'
grep -Fq 'RAM-backed' "$TMPFILES" ||
  fail 'the temporary home is not described as temporary'

echo 'live desktop test: PASS (the desktop request is read and starts no installer, every other request is unchanged, the session is the packaged one as the unprivileged live account in seatd group seat, low memory shows KibaOS Recovery instead of the desktop, a missing desktop says why and how to install, and the installer defers to the next boot through a flag file)'

# What only a real boot can prove: that seatd gives the compositor the device,
# that labwc and Ash draw on the MacBook Air, and that stopping the desktop
# with the installer unit's Conflicts releases DRM master before cage takes it.
