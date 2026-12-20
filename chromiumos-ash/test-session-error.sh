#!/usr/bin/env bash
set -euo pipefail

error_script="${1:?path to kibaos-session-error is required}"
workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
mkdir -p "${workdir}/state"
: >"${workdir}/tty"

set +e
KIBAOS_ERROR_STATE_DIR="${workdir}/state" \
  KIBAOS_ERROR_TTY="${workdir}/tty" \
  "${error_script}" missing-render 'unit-test' \
  >"${workdir}/stdout" 2>"${workdir}/stderr"
status=$?
set -e
[[ "${status}" == 78 ]]
grep -Fq 'No usable DRM render device was found.' "${workdir}/stderr"
grep -Fq 'Enable VMware 3D acceleration' "${workdir}/stderr"
grep -Fq 'kind=missing-render' "${workdir}/state/session-error.txt"
grep -Fq 'detail=unit-test' "${workdir}/state/session-error.txt"
grep -Fq 'KibaOS could not start the desktop' "${workdir}/tty"

set +e
KIBAOS_ERROR_STATE_DIR="${workdir}/state" \
  KIBAOS_ERROR_TTY="${workdir}/tty" \
  "${error_script}" compositor-failed 'status=134' \
  >"${workdir}/stdout" 2>"${workdir}/stderr"
status=$?
set -e
[[ "${status}" == 79 ]]
grep -Fq 'The compositor exited before a usable desktop appeared.' "${workdir}/stderr"
grep -Fq 'detail=status=134' "${workdir}/state/session-error.txt"

# Caller-supplied diagnostics must not inject report fields or terminal
# control sequences. The helper keeps the detail on one bounded line.
unsafe_detail=$'status=7\nINJECTED=1\t\e[2J'
set +e
KIBAOS_ERROR_STATE_DIR="${workdir}/state" \
  KIBAOS_ERROR_TTY="${workdir}/tty" \
  "${error_script}" session-failed "${unsafe_detail}" \
  >"${workdir}/unsafe-stdout" 2>"${workdir}/unsafe-stderr"
status=$?
set -e
[[ "${status}" == 79 ]]
grep -Fq 'detail=status=7 INJECTED=1  [2J' "${workdir}/state/session-error.txt"
! grep -Fq $'\nINJECTED=1' "${workdir}/state/session-error.txt"
! grep -Fq $'\033' "${workdir}/state/session-error.txt"

# The Ash child must surface a crash-loop as a structured compositor failure
# instead of silently returning to the greeter. Use disposable stubs; no real
# browser, D-Bus session, or compositor is started.
cat >"${workdir}/chrome-fails" <<'EOF'
#!/usr/bin/env bash
exit 42
EOF
cat >"${workdir}/session-error" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${KIBAOS_TEST_SESSION_ERROR:?}"
exit 79
EOF
chmod 0755 "${workdir}/chrome-fails" "${workdir}/session-error"
set +e
KIBAOS_CHROME_COMMAND="${workdir}/chrome-fails" \
  KIBAOS_SESSION_ERROR="${workdir}/session-error" \
  KIBAOS_RESTART_DELAY=0 KIBAOS_FAST_RESTART_WINDOW=60 \
  KIBAOS_MAX_FAST_RESTARTS=2 KIBAOS_TEST_SESSION_ERROR="${workdir}/child-error" \
  PATH="${workdir}:${PATH}" \
  "$(dirname "${error_script}")/chromiumos-ash-session-child.sh" \
  >"${workdir}/child-stdout" 2>"${workdir}/child-stderr"
status=$?
set -e
[[ "${status}" == 42 ]]
grep -Fq 'compositor-failed' "${workdir}/child-error"
grep -Fq 'last_status=42' "${workdir}/child-error"

# The session decides how the desktop draws before labwc starts. A GPU it can
# open means the usual renderer; no GPU means pixman and software compositing
# instead of an error screen asking for hardware the machine does not have.
# What software cannot fix is still refused. Stubs throughout: nothing real is
# started and nothing reaches this machine's journal.
session_script="$(dirname "${error_script}")/chromiumos-ash-session.sh"
stubs="${workdir}/stubs"
mkdir -p "${stubs}"
cat >"${stubs}/labwc" <<'EOF'
#!/usr/bin/env bash
printf 'labwc started\n' >&2
{
  printf 'software=%s\n' "${KIBAOS_SOFTWARE_RENDERING:-unset}"
  printf 'verbose=%s\n' "${KIBAOS_SESSION_VERBOSE:-unset}"
  printf 'backends=%s\n' "${WLR_BACKENDS:-unset}"
  printf 'renderer=%s\n' "${WLR_RENDERER:-unset}"
  printf 'ozone=%s\n' "${KIBAOS_OZONE_PLATFORM:-unset}"
  printf 'arg=%s\n' "$@"
} >"${KIBAOS_TEST_LABWC_LOG:?}"
exit "${KIBAOS_TEST_LABWC_STATUS:-0}"
EOF
cat >"${stubs}/dbus-run-session" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -- ]] && shift
exec "$@"
EOF
cat >"${stubs}/logger" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${KIBAOS_TEST_LOGGER_LOG:?}"
EOF
# The session refuses to start without Xwayland on PATH, and it is a runtime
# dependency of the package rather than a build-host tool (makepkg runs
# --nodeps here, so the builder has no xorg-xwayland). labwc is stubbed and
# never gets to start its own Xwayland; the name only has to exist for the
# session's own probe.
cat >"${stubs}/Xwayland" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 0755 "${stubs}/labwc" "${stubs}/dbus-run-session" "${stubs}/logger" \
  "${stubs}/Xwayland"

mkdir -p "${workdir}/dri-none" "${workdir}/dri-gpu"
: >"${workdir}/dri-none/card0"
: >"${workdir}/dri-gpu/card0"
: >"${workdir}/dri-gpu/renderD128"

# A sysfs with nothing in it, so no case reads the real one on whatever machine
# runs this, and two with a virtio-gpu behind renderD128: one whose host gives
# it 3D (feature bit 0, VIRGL, set) and one whose host does not.
mkdir -p "${workdir}/sysfs-none" "${workdir}/drivers/virtio_gpu"
for kind in virgl no-virgl; do
  mkdir -p "${workdir}/devices/${kind}/virtio0" "${workdir}/sysfs-${kind}/renderD128"
  ln -s "${workdir}/drivers/virtio_gpu" "${workdir}/devices/${kind}/virtio0/driver"
  ln -s "${workdir}/devices/${kind}" "${workdir}/sysfs-${kind}/renderD128/device"
done
printf '%s\n' 1100000000000000000000000000110010000000 >"${workdir}/devices/virgl/virtio0/features"
printf '%s\n' 0100000000000000000000000000110010000000 >"${workdir}/devices/no-virgl/virtio0/features"

run_session() {
  local dri="$1"
  shift
  mkdir -p "${workdir}/runtime"
  chmod 700 "${workdir}/runtime"
  rm -f "${workdir}/labwc.log" "${workdir}/logger.log" "${workdir}/child-error"
  set +e
  env KIBAOS_SYSFS_DRM="${workdir}/sysfs-none" "$@" \
    KIBAOS_DRI_DIR="${dri}" \
    KIBAOS_SESSION_ERROR="${workdir}/session-error" \
    KIBAOS_TEST_SESSION_ERROR="${workdir}/child-error" \
    KIBAOS_TEST_LABWC_LOG="${workdir}/labwc.log" \
    KIBAOS_TEST_LOGGER_LOG="${workdir}/logger.log" \
    KIBAOS_CMDLINE_FILE="${workdir}/cmdline" \
    XDG_RUNTIME_DIR="${workdir}/runtime" \
    XDG_STATE_HOME="${workdir}/state" \
    PATH="${stubs}:${PATH}" \
    bash "${session_script}" >"${workdir}/session-stdout" 2>"${workdir}/session-stderr"
  session_status=$?
  set -e
}

# labwc logs beside ash.log, and the session before keeps its log as .1.
mkdir -p "${workdir}/state/kibaos"
printf 'previous session\n' >"${workdir}/state/kibaos/labwc.log"
run_session "${workdir}/dri-gpu"
grep -Fxq 'labwc started' "${workdir}/state/kibaos/labwc.log"
grep -Fxq 'previous session' "${workdir}/state/kibaos/labwc.log.1"
grep -Fxq 'arg=--config-dir' "${workdir}/labwc.log"
grep -Fq 'ToggleFullscreen' "${workdir}/runtime/kibaos-labwc/rc.xml"
[[ ! -e "${workdir}/runtime/kibaos-labwc/rc.xml.kibaos" ]]

# No render node at all: the desktop draws in software, and says so.
run_session "${workdir}/dri-none"
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=pixman' "${workdir}/labwc.log"
grep -Fxq 'backends=drm,libinput' "${workdir}/labwc.log"
grep -Fxq 'ozone=wayland' "${workdir}/labwc.log"
grep -Fxq 'software=1' "${workdir}/labwc.log"
grep -Fq 'drawing the desktop in software' "${workdir}/logger.log"

# A render node this user can open uses the GPU only when asked.
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=unset' "${workdir}/labwc.log"
grep -Fxq 'software=0' "${workdir}/labwc.log"
[[ ! -e "${workdir}/logger.log" ]]

# The old rule on request: no GPU is an error, and labwc never starts.
run_session "${workdir}/dri-none" KIBAOS_FORCE_SOFTWARE_RENDERING=0 KIBAOS_ALLOW_SOFTWARE_RENDERER=0
[[ "${session_status}" == 78 ]]
grep -Fq 'missing-render' "${workdir}/child-error"
[[ ! -e "${workdir}/labwc.log" ]]

# A GPU that is present and broken can be told to draw in software anyway.
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=1
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=pixman' "${workdir}/labwc.log"
grep -Fxq 'software=1' "${workdir}/labwc.log"

# A render node this user can open, with no 3D behind it: virtio-gpu on a host
# that gives it none. That is no GPU, not a permissions fault, and the desktop
# draws in software and says why.
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0 KIBAOS_SYSFS_DRM="${workdir}/sysfs-no-virgl"
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=pixman' "${workdir}/labwc.log"
grep -Fxq 'software=1' "${workdir}/labwc.log"
grep -Fq 'virtio-gpu without virgl' "${workdir}/logger.log"

# The same device with the host's 3D switched on is a GPU like any other.
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0 KIBAOS_SYSFS_DRM="${workdir}/sysfs-virgl"
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=unset' "${workdir}/labwc.log"
grep -Fxq 'software=0' "${workdir}/labwc.log"

# An explicit renderer still wins over the software default.
run_session "${workdir}/dri-none" KIBAOS_LABWC_RENDERER=gles2
[[ "${session_status}" == 0 ]]
grep -Fxq 'renderer=gles2' "${workdir}/labwc.log"
grep -Fxq 'software=1' "${workdir}/labwc.log"

# No display device at all is still refused on the DRM backend...
run_session "${workdir}/no-such-dri"
[[ "${session_status}" == 78 ]]
grep -Fq 'missing-dri' "${workdir}/child-error"
[[ ! -e "${workdir}/labwc.log" ]]

# ...and is not a question for a backend that does not use one.
run_session "${workdir}/no-such-dri" KIBAOS_LABWC_BACKEND=headless
[[ "${session_status}" == 0 ]]
grep -Fxq 'backends=headless' "${workdir}/labwc.log"
grep -Fxq 'software=1' "${workdir}/labwc.log"

# A render node that exists but cannot be opened is a permissions fault on a
# machine with a GPU. It is reported, not papered over with software. Root can
# open any file whatever its mode, so this one only runs unprivileged.
if [[ "$(id -u)" != 0 ]]; then
  mkdir -p "${workdir}/dri-locked"
  : >"${workdir}/dri-locked/card0"
  : >"${workdir}/dri-locked/renderD128"
  chmod 000 "${workdir}/dri-locked/renderD128"
  run_session "${workdir}/dri-locked" KIBAOS_FORCE_SOFTWARE_RENDERING=0
  [[ "${session_status}" == 78 ]]
  grep -Fq 'render-permission' "${workdir}/child-error"
  [[ ! -e "${workdir}/labwc.log" ]]
fi

# The other half of the same decision: the launcher turns the session's
# software mode into software compositing. A ChromeOS build refuses that unless
# the fallback is allowed, so software mode allows it even over a features.conf
# that says otherwise. Run as root the launcher hands itself to the login user,
# which is why these directories are open the way the OAuth test's are.
launcher="$(dirname "${error_script}")/chromiumos-ash.sh"
lt="${workdir}/launcher"
mkdir -p "${lt}/home" "${lt}/config" "${lt}/runtime"
chmod 700 "${lt}/runtime"
chmod 755 "${workdir}"
chmod 777 "${lt}"
cat >"${lt}/chrome" <<'EOF'
#!/bin/bash
{
  printf 'fallback=%s\n' "${KIBAOS_ALLOW_GPU_COMPOSITING_FALLBACK:-unset}"
  printf 'arg=%s\n' "$@"
} >"${KIBAOS_TEST_OUTPUT:?}"
EOF
chmod 755 "${lt}/chrome"

run_launcher() {
  rm -f "${lt}/output"
  env "$@" \
    HOME="${lt}/home" \
    XDG_CONFIG_HOME="${lt}/config" \
    XDG_RUNTIME_DIR="${lt}/runtime" \
    KIBAOS_CHROME="${lt}/chrome" \
    KIBAOS_CHROME_SANDBOX=/bin/false \
    KIBAOS_GOOGLE_API_CONF=/dev/null \
    KIBAOS_TEST_OUTPUT="${lt}/output" \
    KIBAOS_SKIP_SHILL_CHECK=1 \
    KIBAOS_ENABLE_PIPEWIRE_AUDIO=0 \
    KIBAOS_ENABLE_LOCAL_ACCOUNTS=0 \
    KIBAOS_LOCAL_AI_BOOTSTRAP=0 \
    KIBAOS_FEATURE_PROFILE=standard \
    KIBAOS_OZONE_PLATFORM=wayland \
    KIBAOS_DISABLE_SANDBOX=1 \
    DBUS_SESSION_BUS_ADDRESS=disabled \
    "$@" \
    bash "${launcher}" >"${lt}/launcher.log" 2>&1
}

run_launcher KIBAOS_SOFTWARE_RENDERING=1 KIBAOS_ALLOW_GPU_COMPOSITING_FALLBACK=0
grep -Fxq 'arg=--disable-gpu-compositing' "${lt}/output"
grep -Fxq 'fallback=1' "${lt}/output"
# exo has no software path and took the desktop down with it at startup, so
# software mode does not ask for it.
if grep -Fxq 'arg=--enable-wayland-server' "${lt}/output"; then
  echo 'the launcher asked for the exo Wayland server in software mode' >&2
  exit 1
fi
grep -Fxq 'arg=--login-manager' "${lt}/output"

run_launcher KIBAOS_SOFTWARE_RENDERING=0
grep -Fxq 'arg=--ozone-platform=wayland' "${lt}/output"
grep -Fxq 'arg=--enable-wayland-server' "${lt}/output"
if grep -Fxq 'arg=--disable-gpu-compositing' "${lt}/output"; then
  echo 'the launcher asked for software compositing on a machine with a GPU' >&2
  exit 1
fi

# Ash's own Wayland server must use the socket the session chose, not the
# host compositor's socket, and software mode must not start that server.
run_launcher KIBAOS_SOFTWARE_RENDERING=0 KIBAOS_EXO_SOCKET=wayland-1
grep -Fxq 'arg=--wayland-server-socket=wayland-1' "${lt}/output"
run_launcher KIBAOS_SOFTWARE_RENDERING=1 KIBAOS_EXO_SOCKET=wayland-1
if grep -Fq 'arg=--wayland-server-socket=' "${lt}/output"; then
  echo 'the launcher asked for a Wayland server socket in software mode' >&2
  exit 1
fi

# With no platform set, the launcher still uses Wayland, even without
# WAYLAND_DISPLAY in its environment: Ash runs inside labwc.
run_launcher KIBAOS_OZONE_PLATFORM= KIBAOS_FEATURES_CONF=/dev/null
grep -Fxq 'arg=--ozone-platform=wayland' "${lt}/output"
if grep -Fxq 'arg=--ozone-platform=x11' "${lt}/output"; then
  echo 'the launcher fell back to X11 instead of Wayland' >&2
  exit 1
fi

# --- the reason survives the login screen coming back ------------------------
#
# The screen after a failed sign in is the same screen as before it, which is
# the failure this section is about: greetd starts the greeter again as soon
# as the session command exits, so a message painted on the VT lasts about a
# second. The note and the session log are the two places that do not.
printf 'previous line of the desktop\n' >"${workdir}/desktop.log"
set +e
KIBAOS_ERROR_STATE_DIR="${workdir}/state" \
  KIBAOS_ERROR_TTY="${workdir}/tty" \
  KIBAOS_SESSION_FAILURE_FILE="${workdir}/note" \
  KIBAOS_SESSION_LOG="${workdir}/session.log" \
  KIBAOS_SESSION_OUTPUT_LOG="${workdir}/desktop.log" \
  "${error_script}" compositor-failed 'status=134' \
  >"${workdir}/note-stdout" 2>"${workdir}/note-stderr"
status=$?
set -e
[[ "${status}" == 79 ]]
[[ -f "${workdir}/note" ]] || {
  echo 'no note was written for the login screen' >&2; exit 1; }
grep -Fq 'reason=The compositor exited before a usable desktop appeared.' \
  "${workdir}/note"
grep -Fq 'detail=status=134' "${workdir}/note"
grep -Fq 'kind=compositor-failed' "${workdir}/note"
grep -Fq 'text=previous line of the desktop' "${workdir}/note"
grep -Fq "log=${workdir}/session.log" "${workdir}/note"
grep -Fq "output_log=${workdir}/desktop.log" "${workdir}/note"
grep -Eq '^epoch=[0-9]+$' "${workdir}/note"
grep -Eq '^boot=' "${workdir}/note"
[[ "$(stat -c %a "${workdir}/note")" == 644 ]] || {
  echo 'the note is not readable by the greeter user' >&2; exit 1; }
# The same reason, in the account that survives a reboot, with the last lines
# of the desktop's own log under it.
grep -Fq '=== KibaOS session failed ' "${workdir}/session.log"
grep -Fq 'kind=compositor-failed' "${workdir}/session.log"
grep -Fq 'previous line of the desktop' "${workdir}/session.log"
# A note is one boot's worth: the login screen ignores one from another boot.
boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)
grep -Fxq "boot=${boot_id}" "${workdir}/note"

# A refused note is not a reason to take the screen away. The note directory
# is writable by every account, so an account may fill it, and the report in
# the session's own directory still has to be written when it is.
set +e
KIBAOS_ERROR_STATE_DIR="${workdir}/state" \
  KIBAOS_ERROR_TTY="${workdir}/tty" \
  KIBAOS_SESSION_FAILURE_FILE="${workdir}/tty/note" \
  KIBAOS_SESSION_LOG="${workdir}/tty/session.log" \
  "${error_script}" missing-dri 'unit-test-blocked' \
  >"${workdir}/blocked-stdout" 2>"${workdir}/blocked-stderr"
status=$?
set -e
[[ "${status}" == 78 ]]
grep -Fq 'kind=missing-dri' "${workdir}/state/session-error.txt"

# --- the mode a boot asked for --------------------------------------------
#
# One reader for one file, the way the installer reads kibaos.installer= from
# it. kibaos.session=safe is the one that has to work on a machine whose
# desktop will not start: software rendering, and a log that says why.
: >"${workdir}/cmdline"
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0
grep -Fxq 'software=0' "${workdir}/labwc.log"
grep -Fxq 'verbose=0' "${workdir}/labwc.log"
grep -Fxq 'renderer=unset' "${workdir}/labwc.log"
[[ ! -e "${workdir}/logger.log" ]]

printf 'quiet splash kibaos.session=safe\n' >"${workdir}/cmdline"
run_session "${workdir}/dri-gpu"
[[ "${session_status}" == 0 ]]
grep -Fxq 'software=1' "${workdir}/labwc.log"
grep -Fxq 'verbose=1' "${workdir}/labwc.log"
grep -Fxq 'renderer=pixman' "${workdir}/labwc.log"
grep -Fq 'kibaos.session=safe' "${workdir}/logger.log"

# Verbose without safe keeps the GPU: a desktop that starts and then
# misbehaves is not a machine to take the GPU away from.
printf 'kibaos.session=verbose\n' >"${workdir}/cmdline"
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0
[[ "${session_status}" == 0 ]]
grep -Fxq 'software=0' "${workdir}/labwc.log"
grep -Fxq 'verbose=1' "${workdir}/labwc.log"
grep -Fxq 'renderer=unset' "${workdir}/labwc.log"

# The kernel takes the last occurrence of a repeated parameter, and a person
# editing the boot entry is the one who repeats it.
printf 'kibaos.session=verbose kibaos.session=safe\n' >"${workdir}/cmdline"
run_session "${workdir}/dri-gpu"
grep -Fxq 'software=1' "${workdir}/labwc.log"

# A typo must never be the reason a machine has no desktop.
printf 'kibaos.session=load\n' >"${workdir}/cmdline"
run_session "${workdir}/dri-gpu" KIBAOS_FORCE_SOFTWARE_RENDERING=0
[[ "${session_status}" == 0 ]]
grep -Fxq 'software=0' "${workdir}/labwc.log"
grep -Fxq 'verbose=0' "${workdir}/labwc.log"
grep -Fq 'unknown kibaos.session=load' "${workdir}/session-stderr"
: >"${workdir}/cmdline"

# --- the desktop is asked to be louder ------------------------------------
#
# The mode reaches the desktop as arguments, because that is how the launcher
# already takes extra flags. Checked against the real child, with a stub
# desktop that records what it was given.
cat >"${workdir}/arg-recorder" <<'EOF'
#!/usr/bin/env bash
{
  printf 'arg=%s\n' "$@"
} >"${KIBAOS_TEST_ARGS:?}"
EOF
chmod 0755 "${workdir}/arg-recorder"
set +e
KIBAOS_SESSION_VERBOSE=1 \
  KIBAOS_SESSION_ON_EXIT=exit \
  KIBAOS_CHROME_COMMAND="${workdir}/arg-recorder" \
  KIBAOS_SESSION_ERROR="${workdir}/nonexistent-error-handler" \
  KIBAOS_REMOVABLE_AUTOMOUNT=0 \
  KIBAOS_EXO_SOCKET=wayland-quiet \
  KIBAOS_TEST_ARGS="${workdir}/args" \
  XDG_RUNTIME_DIR="${workdir}/runtime" \
  XDG_STATE_HOME="${workdir}/state" \
  "${session_script%/*}/chromiumos-ash-session-child.sh" quiet-run \
  >"${workdir}/quiet-stdout" 2>"${workdir}/quiet-stderr"
status=$?
set -e
[[ "${status}" == 0 ]]
grep -Fxq 'arg=--v=2' "${workdir}/args"

# The session child must not use labwc's socket as its own Wayland server
# socket. Under labwc 0.20 the compositor takes wayland-0, so the child must
# choose another name and never wait on labwc's own lock.
cat >"${workdir}/socket-recorder" <<'EOF'
#!/usr/bin/env bash
printf 'exo=%s\n' "${KIBAOS_EXO_SOCKET:-unset}" >"${KIBAOS_TEST_SOCKET:?}"
EOF
chmod 0755 "${workdir}/socket-recorder"
rm -f "${workdir}/socket-exo"
set +e
env -u KIBAOS_EXO_SOCKET WAYLAND_DISPLAY=wayland-0 \
  KIBAOS_SESSION_ON_EXIT=exit \
  KIBAOS_CHROME_COMMAND="${workdir}/socket-recorder" \
  KIBAOS_SESSION_ERROR="${workdir}/nonexistent-error-handler" \
  KIBAOS_REMOVABLE_AUTOMOUNT=0 \
  KIBAOS_SOFTWARE_RENDERING=1 \
  KIBAOS_TEST_SOCKET="${workdir}/socket-exo" \
  XDG_RUNTIME_DIR="${workdir}/runtime" \
  XDG_STATE_HOME="${workdir}/state" \
  "${session_script%/*}/chromiumos-ash-session-child.sh" socket-run \
  >"${workdir}/socket-stdout" 2>"${workdir}/socket-stderr"
status=$?
set -e
[[ "${status}" == 0 ]]
grep -Fxq 'exo=wayland-1' "${workdir}/socket-exo"

# A machine that asked for nothing is not made louder, and its desktop is
# given no arguments it did not ask for.
rm -f "${workdir}/args"
set +e
KIBAOS_SESSION_ON_EXIT=exit \
  KIBAOS_CHROME_COMMAND="${workdir}/arg-recorder" \
  KIBAOS_SESSION_ERROR="${workdir}/nonexistent-error-handler" \
  KIBAOS_REMOVABLE_AUTOMOUNT=0 \
  KIBAOS_EXO_SOCKET=wayland-quiet \
  KIBAOS_TEST_ARGS="${workdir}/args" \
  XDG_RUNTIME_DIR="${workdir}/runtime" \
  XDG_STATE_HOME="${workdir}/state" \
  "${session_script%/*}/chromiumos-ash-session-child.sh" quiet-run \
  >"${workdir}/quiet-stdout" 2>"${workdir}/quiet-stderr"
status=$?
set -e
[[ "${status}" == 0 ]]
[[ -f "${workdir}/args" ]] || {
  echo 'the desktop was not started at all' >&2; exit 1; }
if grep -Fq 'arg=--v=2' "${workdir}/args"; then
  echo 'a desktop that asked for nothing was made louder' >&2
  exit 1
fi

printf '%s\n' 'session error reporting tests passed'
