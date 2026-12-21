#!/bin/bash
# LDE session wrapper for display managers.
# Starts KibaOS on LDE's own DRM/KMS output and seat input. LDE is the only
# compositor: there is no labwc, Weston or other Wayland compositor behind it.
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
# LDE owns the display now: its Wayland server opens the DRM/KMS output and
# reads seat input, and LDE's own UI connects to it. Xwayland is not part of
# this path, so X11 applications are not supported and no Xwayland binary is
# required.
KIBAOS_USE_XWAYLAND=0
export KIBAOS_USE_XWAYLAND
# Ash is a Wayland client of LDE's own server, so it must use the Wayland
# Ozone platform. The session child also gets --ozone-platform=wayland below.
export KIBAOS_OZONE_PLATFORM=wayland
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

# LDE sets the DRM mode itself, so it needs a DRM card node it can open for
# reading and writing and make DRM master. Without a card node there is no
# display device to put a picture on at all. A card node that exists but
# cannot be opened is a permissions fault; drawing in software cannot fix that
# fault, so it is reported instead of hidden behind a slower desktop.
#
# KIBAOS_LDE_DRM_DEVICE=/dev/dri/cardN passes --lde-drm-device to LDE.
# KIBAOS_LDE_WAYLAND_SOCKET=NAME passes --lde-wayland-socket to LDE, for
# example wayland-0. Helpers that join the desktop use the socket name LDE
# logs and prints.

if [[ ! -d "${DRI_DIR}" ]]; then
    session_refuses missing-dri "the ${DRI_DIR} directory is absent" \
        "KibaOS cannot start: ${DRI_DIR} is absent."
fi

card_node_found=0
card_node_usable=0
for card_node in "${DRI_DIR}"/card*; do
    [[ -e "${card_node}" ]] || continue
    card_node_found=1
    if [[ -r "${card_node}" && -w "${card_node}" ]]; then
        card_node_usable=1
        break
    fi
done
if [[ "${card_node_found}" == 1 && "${card_node_usable}" == 0 ]]; then
    session_refuses render-permission 'DRM card node preflight failed' \
        "KibaOS cannot start: the DRM card device in ${DRI_DIR} cannot be opened for reading and writing."
elif [[ "${card_node_usable}" == 0 ]]; then
    session_refuses missing-dri 'no DRM card node found' \
        "KibaOS cannot start: no DRM card device was found in ${DRI_DIR}."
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
# session that exits before the desktop starts gives no desktop at all.
# Set KIBAOS_FORCE_SOFTWARE_RENDERING=0 to use the GPU when one has 3D.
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
    if command -v logger >/dev/null 2>&1; then
        logger -t kibaos-session -- \
            "${software_reason}; drawing the desktop in software (ANGLE SwiftShader)" \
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
        session_refuses runtime-dir 'runtime directory creation failed' \
            'KibaOS cannot start: the runtime directory could not be created.'
    fi
fi
if ! chmod 700 "${XDG_RUNTIME_DIR}" 2>/dev/null ||
   [[ ! -O "${XDG_RUNTIME_DIR}" ]]; then
    session_refuses runtime-dir 'runtime directory is not user-owned' \
        'KibaOS cannot start: the runtime directory is not owned by this user.'
fi

# A small runner records the session child's own status, so a crash is still
# reported as one, and the child's status is what this wrapper exits with.
SESSION_DIR="${XDG_RUNTIME_DIR}/kibaos-session"
CHILD_STATUS_FILE="${SESSION_DIR}/session.status"
RUNNER="${SESSION_DIR}/run-session"
if ! mkdir -p "${SESSION_DIR}" 2>/dev/null; then
    session_refuses runtime-dir 'session state directory could not be created' \
        'KibaOS cannot start: the session state directory could not be created.'
fi
rm -f "${CHILD_STATUS_FILE}" 2>/dev/null || true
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

SESSION_CHILD="${KIBAOS_SESSION_CHILD:-/usr/bin/chromiumos-ash-session-child}"

# LDE owns the display: --lde-drm makes its Wayland server open DRM/KMS output
# and read /dev/input seat input before Ozone starts, then LDE's own UI
# connects to that server through Ozone Wayland.
SESSION_ARGS=(
    --lde-drm
    --ozone-platform=wayland
)
if [[ -n "${KIBAOS_LDE_DRM_DEVICE:-}" ]]; then
    SESSION_ARGS+=(--lde-drm-device="${KIBAOS_LDE_DRM_DEVICE}")
fi
if [[ -n "${KIBAOS_LDE_WAYLAND_SOCKET:-}" ]]; then
    SESSION_ARGS+=(--lde-wayland-socket="${KIBAOS_LDE_WAYLAND_SOCKET}")
fi
if [[ "${KIBAOS_SOFTWARE_RENDERING}" == 1 ]]; then
    # LDE already defaults GL to ANGLE SwiftShader for --lde-drm when no GL
    # switch is given; state it here so the choice is visible on the command
    # line. With software rendering off, GL switches are left unset; LDE's
    # --lde-drm path still picks ANGLE SwiftShader until another GL
    # implementation is selected with --use-gl/--use-angle.
    SESSION_ARGS+=(--use-gl=angle --use-angle=swiftshader)
fi

# LDE publishes its own Wayland socket and sets WAYLAND_DISPLAY for its own
# UI. Clear any socket from an earlier compositor so LDE picks a free name.
unset DISPLAY WAYLAND_DISPLAY
LDE_WAYLAND_SOCKET="${KIBAOS_LDE_WAYLAND_SOCKET:-wayland-0}"
EXO_WAYLAND_SOCKET="${KIBAOS_EXO_SOCKET:-wayland-1}"
if [[ "${EXO_WAYLAND_SOCKET}" == "${LDE_WAYLAND_SOCKET}" ]]; then
    if [[ "${LDE_WAYLAND_SOCKET}" == wayland-0 ]]; then
        EXO_WAYLAND_SOCKET=wayland-1
    else
        EXO_WAYLAND_SOCKET=wayland-0
    fi
fi
export KIBAOS_LDE_WAYLAND_SOCKET="${LDE_WAYLAND_SOCKET}"
export KIBAOS_EXO_SOCKET="${EXO_WAYLAND_SOCKET}"

# LDE's server publishes its socket in XDG_RUNTIME_DIR. LDE logs
# "WAYLAND_DISPLAY=<name>" so other Wayland apps can join the same desktop
# with that variable.
run_session() {
    if command -v dbus-run-session >/dev/null 2>&1; then
        dbus-run-session -- "${RUNNER}" "${CHILD_STATUS_FILE}" \
            "${SESSION_CHILD}" "${SESSION_ARGS[@]}" "$@" &
    else
        "${RUNNER}" "${CHILD_STATUS_FILE}" \
            "${SESSION_CHILD}" "${SESSION_ARGS[@]}" "$@" &
    fi
    CHILD_PID=$!
    trap 'kill -TERM "${CHILD_PID}" 2>/dev/null' TERM INT HUP
    status=0
    wait "${CHILD_PID}" || status=$?
    # A signal interrupts the first wait. The second one collects the child.
    while kill -0 "${CHILD_PID}" 2>/dev/null; do
        status=0
        wait "${CHILD_PID}" || status=$?
    done
    if [[ -r "${CHILD_STATUS_FILE}" ]]; then
        read -r child_status <"${CHILD_STATUS_FILE}" 2>/dev/null || child_status=""
        if [[ "${child_status}" =~ ^[0-9]+$ ]]; then
            status="${child_status}"
        fi
    fi
    exit "${status}"
}

run_session "$@"
