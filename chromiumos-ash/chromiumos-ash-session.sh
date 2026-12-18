#!/bin/bash
# Full Wayland session wrapper for display managers.
# Starts a kiosk compositor, then runs KibaOS as the only client.
set -e

# The mode this boot asked the session for, read once.
#
# One reader for one file, the way the installer already reads its own request
# from kibaos.installer=: the kernel command line carries kibaos.session= and
# KIBAOS_SESSION_MODE is the environment spelling of the same request, so a
# machine can be asked for it from the boot menu or from a shell without
# learning a second name. The last request wins, because the kernel takes the
# last occurrence of a repeated parameter and the menu is written by people,
# not by a program.
#
#   kibaos.session=safe     software rendering and verbose logging, for a
#                           machine whose desktop will not start
#   kibaos.session=verbose  normal rendering and verbose logging, for a
#                           machine whose desktop starts and then misbehaves
#
# Anything else is said out loud and then ignored: a typo must never be the
# reason a machine has no desktop.
session_mode="${KIBAOS_SESSION_MODE:-}"
CMDLINE_FILE="${KIBAOS_CMDLINE_FILE:-/proc/cmdline}"
if [[ -r ${CMDLINE_FILE} ]]; then
    for word in $(<"${CMDLINE_FILE}"); do
        case ${word} in
            kibaos.session=*) session_mode="${word#kibaos.session=}" ;;
        esac
    done
fi
KIBAOS_SESSION_VERBOSE=0
case ${session_mode} in
    '') ;;
    safe)
        KIBAOS_SESSION_VERBOSE=1
        KIBAOS_FORCE_SOFTWARE_RENDERING=1
        ;;
    verbose)
        KIBAOS_SESSION_VERBOSE=1
        ;;
    *)
        printf 'kibaos-session: unknown kibaos.session=%s; starting as usual\n' \
            "${session_mode}" >&2
        ;;
esac
export KIBAOS_SESSION_VERBOSE KIBAOS_FORCE_SOFTWARE_RENDERING
if [[ "${KIBAOS_SESSION_VERBOSE}" == 1 ]] && command -v logger >/dev/null 2>&1; then
    logger -t kibaos-session -- \
        "kibaos.session=${session_mode:-none}; the desktop will keep a verbose log" \
        2>/dev/null || true
fi

export XDG_SESSION_TYPE="${XDG_SESSION_TYPE:-wayland}"
KIBAOS_USE_XWAYLAND="${KIBAOS_USE_XWAYLAND:-1}"
if [[ "${KIBAOS_USE_XWAYLAND}" == 1 ]]; then
    export KIBAOS_OZONE_PLATFORM="${KIBAOS_OZONE_PLATFORM:-x11}"
else
    export KIBAOS_OZONE_PLATFORM="${KIBAOS_OZONE_PLATFORM:-wayland}"
fi
LABWC_BACKEND="${KIBAOS_LABWC_BACKEND:-drm}"
SESSION_ERROR="${KIBAOS_SESSION_ERROR:-/usr/bin/kibaos-session-error}"
DRI_DIR="${KIBAOS_DRI_DIR:-/dev/dri}"
SYSFS_DRM="${KIBAOS_SYSFS_DRM:-/sys/class/drm}"

# A render node with nothing behind it but software GL. virtio-gpu publishes
# one even when the host gives it no 3D, which is the default in several
# virtual machine managers. Mesa then has no driver for it, GBM cannot
# allocate the buffers Ash renders into, and Chrome's GPU process loses its
# context six times and takes the browser with it. Bit 0 of the virtio
# device's feature string is VIRTIO_GPU_F_VIRGL. Anything this cannot read is
# taken to have 3D, which is what the session assumed before it asked.
render_node_has_3d() {
    local device virtio driver
    device="$(readlink -f "${SYSFS_DRM}/${1##*/}/device" 2>/dev/null)" || return 0
    for virtio in "${device}"/virtio*; do
        [[ -r "${virtio}/features" ]] || continue
        driver="$(readlink -f "${virtio}/driver" 2>/dev/null)" || continue
        [[ "${driver##*/}" == virtio_gpu ]] || continue
        [[ "$(head -c 1 "${virtio}/features")" == 1 ]] || return 1
    done
    return 0
}

session_refuses() {
    local kind="$1" detail="$2" fallback="$3"
    if [[ -x "${SESSION_ERROR}" ]]; then
        "${SESSION_ERROR}" "${kind}" "${detail}" || true
    else
        printf '%s\n' "${fallback}" >&2
    fi
    exit 78
}

# KibaOS compatibility: decide how this desktop draws before labwc starts.
#
# A render node is the GPU. Without one, or with one that has no 3D behind
# it, the desktop still runs: labwc composites with pixman and Ash composites
# in software, which is how a virtual machine with no 3D, or a laptop whose
# graphics driver has none, gets a desktop instead of an error screen asking
# for hardware it does not have. It is slower, and it is not silent about it:
# the choice and its reason go to the journal and into the session
# environment, where the launcher reads it.
#
# What is still refused is what software cannot fix. With no /dev/dri there
# is no display device for the DRM backend to put a picture on at all. And a
# render node that exists but cannot be opened is a permissions fault on a
# machine that does have a GPU; drawing in software there would hide the fault
# behind a slower desktop, so it is reported instead.
#
# KIBAOS_ALLOW_SOFTWARE_RENDERER=0 restores the old rule of refusing whenever
# there is no GPU. KIBAOS_FORCE_SOFTWARE_RENDERING=1 draws in software even
# when there is one, for a GPU that is present and broken.

if [[ "${LABWC_BACKEND}" == drm && ! -d "${DRI_DIR}" ]]; then
    session_refuses missing-dri "the ${DRI_DIR} directory is absent" \
        "KibaOS cannot start: ${DRI_DIR} is absent."
fi

if [[ "${KIBAOS_USE_XWAYLAND}" == 1 ]] && ! command -v Xwayland >/dev/null 2>&1; then
    [[ -x /usr/bin/kibaos-session-error ]] && \
        /usr/bin/kibaos-session-error missing-xwayland 'Xwayland command not found' || true
    exit 78
fi

render_node_found=0
render_node_usable=0
render_node_no_3d=0
for render_node in "${DRI_DIR}"/renderD*; do
    [[ -e "${render_node}" ]] || continue
    render_node_found=1
    if ! render_node_has_3d "${render_node}"; then
        render_node_no_3d=1
        continue
    fi
    if [[ -r "${render_node}" && -w "${render_node}" ]]; then
        render_node_usable=1
        break
    fi
done
KIBAOS_SOFTWARE_RENDERING=0
software_reason='no usable GPU render device'
if [[ "${render_node_no_3d}" == 1 ]]; then
    software_reason='the GPU render device has no 3D behind it (virtio-gpu without virgl)'
fi
# KibaOS draws in software by default. EGL fails on some machines, and a
# compositor that exits before the session starts gives no desktop at all.
# Set KIBAOS_FORCE_SOFTWARE_RENDERING=0 to use the GPU when one has 3D.
LABWC_RENDERER="${KIBAOS_LABWC_RENDERER:-}"
if [[ "${KIBAOS_FORCE_SOFTWARE_RENDERING:-1}" == 1 ]]; then
    KIBAOS_SOFTWARE_RENDERING=1
    software_reason='software rendering is the default'
elif [[ "${render_node_usable}" == 0 ]]; then
    if [[ "${render_node_found}" == 1 && "${render_node_no_3d}" == 0 ]]; then
        session_refuses render-permission 'render-node preflight failed' \
            'KibaOS cannot start: the DRM render device cannot be opened.'
    elif [[ "${KIBAOS_ALLOW_SOFTWARE_RENDERER:-1}" == 1 ]]; then
        KIBAOS_SOFTWARE_RENDERING=1
    else
        session_refuses missing-render 'render-node preflight failed' \
            'KibaOS cannot start: no usable DRM render device was found.'
    fi
fi
export KIBAOS_SOFTWARE_RENDERING
if [[ "${KIBAOS_SOFTWARE_RENDERING}" == 1 ]]; then
    # An explicit renderer still wins, so a machine where software GL
    # composites better than pixman can say so in one variable.
    LABWC_RENDERER="${LABWC_RENDERER:-pixman}"
    if command -v logger >/dev/null 2>&1; then
        logger -t kibaos-session -- \
            "${software_reason}; drawing the desktop in software (renderer=${LABWC_RENDERER})" \
            2>/dev/null || true
    fi
fi

if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    XDG_RUNTIME_DIR="/run/user/$(id -u)"
    export XDG_RUNTIME_DIR
fi
if ! mkdir -p "${XDG_RUNTIME_DIR}" 2>/dev/null; then
    XDG_RUNTIME_DIR="${TMPDIR:-/tmp}/kibaos-runtime-$(id -u)"
    export XDG_RUNTIME_DIR
    if ! mkdir -p "${XDG_RUNTIME_DIR}" 2>/dev/null; then
        [[ -x /usr/bin/kibaos-session-error ]] && \
            /usr/bin/kibaos-session-error runtime-dir 'runtime directory creation failed' || true
        exit 78
    fi
fi
if ! chmod 700 "${XDG_RUNTIME_DIR}" 2>/dev/null ||
   [[ ! -O "${XDG_RUNTIME_DIR}" ]]; then
    [[ -x /usr/bin/kibaos-session-error ]] && \
        /usr/bin/kibaos-session-error runtime-dir 'runtime directory is not user-owned' || true
    exit 78
fi

if ! command -v labwc >/dev/null 2>&1; then
    [[ -x /usr/bin/kibaos-session-error ]] && \
        /usr/bin/kibaos-session-error missing-labwc 'labwc command not found' || true
    exit 78
fi

# The compositor configuration. labwc's stacking window manager has no kiosk
# shell, so the config makes every top-level window fullscreen with no server
# decoration. Xwayland is kept alive for the session so Ash's X11 display and
# xwayland-satellite do not race each other at startup.
LABWC_CONFIG_DIR="${KIBAOS_LABWC_CONFIG_DIR:-${XDG_RUNTIME_DIR}/kibaos-labwc}"
if ! mkdir -p "${LABWC_CONFIG_DIR}" 2>/dev/null ||
   ! cat >"${LABWC_CONFIG_DIR}/rc.xml" <<'LABWCRC'
<?xml version="1.0"?>
<labwc_config>
  <core>
    <xwaylandPersistence>yes</xwaylandPersistence>
  </core>
  <theme>
    <maximizedDecoration>none</maximizedDecoration>
    <keepBorder>no</keepBorder>
  </theme>
  <windowRules>
    <windowRule identifier="*" serverDecoration="no">
      <action name="SetFullscreen" />
    </windowRule>
  </windowRules>
</labwc_config>
LABWCRC
then
    session_refuses runtime-dir 'compositor configuration could not be written' \
        'KibaOS cannot start: the compositor configuration could not be written.'
fi

# labwc's own messages go beside ash.log. Without a file they go to the
# console, where nobody sees them, and monitor hotplugs, mode sets and output
# failures are only ever reported there. The previous session's is kept as .1.
LABWC_LOG=""
LABWC_LOG_DIR="${XDG_STATE_HOME:-${HOME}/.local/state}/kibaos"
if mkdir -p "${LABWC_LOG_DIR}" 2>/dev/null; then
    LABWC_LOG="${LABWC_LOG_DIR}/labwc.log"
    if [ -f "${LABWC_LOG}" ]; then
        mv -f "${LABWC_LOG}" "${LABWC_LOG}.1" 2>/dev/null || LABWC_LOG=""
    fi
fi

# labwc terminates with a clean status when its -S client exits, whatever that
# client's status was. A small runner records the client's own status so a
# crash is still reported as one, and not as a clean sign-out.
CHILD_STATUS_FILE="${LABWC_CONFIG_DIR}/session.status"
rm -f "${CHILD_STATUS_FILE}" 2>/dev/null || true
RUNNER="${LABWC_CONFIG_DIR}/run-session"
if ! cat >"${RUNNER}" <<'RUNNER'
#!/bin/bash
status_file=$1
shift
"$@"
status=$?
printf '%s\n' "${status}" >"${status_file}"
exit "${status}"
RUNNER
then
    session_refuses runtime-dir 'session runner could not be written' \
        'KibaOS cannot start: the session runner could not be written.'
fi
chmod 700 "${RUNNER}" 2>/dev/null || true

shell_quote() {
    local quoted="${1//\'/\'\\\'\'}"
    printf "'%s'" "${quoted}"
}

SESSION_CHILD="${KIBAOS_SESSION_CHILD:-/usr/bin/chromiumos-ash-session-child}"
SESSION_COMMAND="$(shell_quote "${RUNNER}") $(shell_quote "${CHILD_STATUS_FILE}") $(shell_quote "${SESSION_CHILD}")"
for arg in "$@"; do
    SESSION_COMMAND+=" $(shell_quote "${arg}")"
done

LABWC_ARGS=(
    --config-dir "${LABWC_CONFIG_DIR}"
    --socket "${KIBAOS_LABWC_SOCKET:-wayland-1}"
    --session "${SESSION_COMMAND}"
)

case "${LABWC_BACKEND}" in
    drm) WLR_BACKENDS="${KIBAOS_LABWC_BACKENDS:-drm,libinput}" ;;
    *) WLR_BACKENDS="${KIBAOS_LABWC_BACKENDS:-${LABWC_BACKEND}}" ;;
esac
export WLR_BACKENDS
unset WLR_RENDERER
if [[ -n "${LABWC_RENDERER}" ]]; then
    export WLR_RENDERER="${LABWC_RENDERER}"
fi
unset DISPLAY WAYLAND_DISPLAY

run_labwc() {
    if command -v dbus-run-session >/dev/null 2>&1; then
        dbus-run-session -- labwc "${LABWC_ARGS[@]}" 2>>"${LABWC_LOG:-/dev/null}" &
    else
        labwc "${LABWC_ARGS[@]}" 2>>"${LABWC_LOG:-/dev/null}" &
    fi
    LABWC_PID=$!
    trap 'kill -TERM "${LABWC_PID}" 2>/dev/null' TERM INT HUP
    status=0
    wait "${LABWC_PID}" || status=$?
    # A signal interrupts the first wait. The second one collects labwc itself.
    while kill -0 "${LABWC_PID}" 2>/dev/null; do
        status=0
        wait "${LABWC_PID}" || status=$?
    done
    if [[ -r "${CHILD_STATUS_FILE}" ]]; then
        read -r child_status <"${CHILD_STATUS_FILE}" 2>/dev/null || child_status=""
        if [[ "${child_status}" =~ ^[0-9]+$ ]]; then
            status="${child_status}"
        fi
    fi
    exit "${status}"
}

run_labwc
