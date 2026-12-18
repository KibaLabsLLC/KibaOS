#!/usr/bin/env bash
# Render the greeter on a headless compositor, for design review.
set -Eeuo pipefail
HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
PACKAGE=$(cd -- "${HERE}/.." && pwd -P)
TMP=$(mktemp -d)
cleanup() { [[ -z ${LABWC_PID:-} ]] || kill "$LABWC_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

export GSK_RENDERER=cairo LIBGL_ALWAYS_SOFTWARE=1
export GTK_USE_PORTAL=0 GIO_USE_VFS=local GTK_A11Y=none NO_AT_BRIDGE=1
export GTK_IM_MODULE=gtk-im-context-simple
unset DBUS_SESSION_BUS_ADDRESS DISPLAY

install -d "$TMP/xdg" "$TMP/users" "$TMP/icons" "$TMP/state" "$TMP/sessions" "$TMP/power"
chmod 700 "$TMP/xdg"
cat >"$TMP/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/bash
ada:x:1000:1000:Ada Lovelace,,,:/home/ada:/bin/bash
grace:x:1001:1001:Grace Hopper:/home/grace:/bin/bash
kate:x:1002:1002:Katherine Johnson:/home/kate:/bin/bash
EOF
printf 'UID_MIN 1000\nUID_MAX 60000\n' >"$TMP/login.defs"
cat >"$TMP/sessions/chromiumos-ash-wayland.desktop" <<'EOF'
[Desktop Entry]
Name=KibaOS
Exec=/usr/bin/chromiumos-ash-session
Type=Application
EOF

export XDG_RUNTIME_DIR="$TMP/xdg"
export KIBAOS_GREETER_PASSWD="$TMP/passwd"
export KIBAOS_GREETER_LOGIN_DEFS="$TMP/login.defs"
export KIBAOS_GREETER_SERVICE_DIR="$TMP/users"
export KIBAOS_GREETER_ICON_DIR="$TMP/icons"
export KIBAOS_GREETER_STATE="$TMP/state/last-user"
export KIBAOS_GREETER_SESSION_DIR="$TMP/sessions"
export KIBAOS_GREETER_POWER_COMMAND="/bin/false"
export KIBAOS_POWER_DIR="$TMP/power"
# The pictures, so the screenshot shows the product rather than the
# fallback the product draws when it cannot find them.
KIBAOS_WALLPAPER_DIR="${KIBAOS_WALLPAPER_DIR:-${PACKAGE}/../installer/wallpapers}"
export KIBAOS_WALLPAPER_DIR
export KIBAOS_SHOT_DIR="${KIBAOS_SHOT_DIR:-/mnt/build/kibaos-work/private-docs/greeter-shot}"
# The weather, switched on and pointed at somewhere with weather in it. The
# reading itself is written to the cache by the python side, so this render
# never touches the network and looks the same on a machine with no network
# at all.
cat >"$TMP/greeter.conf" <<EOF
weather = on
weather_place = ${KIBAOS_SHOT_PLACE:-Ardsley, NY}
weather_latitude = ${KIBAOS_SHOT_LAT:-41.0126}
weather_longitude = ${KIBAOS_SHOT_LON:--73.8437}
weather_units = c
EOF
export KIBAOS_GREETER_CONF="$TMP/greeter.conf"
export KIBAOS_WEATHER_CACHE="$TMP/weather.json"

# Two passes, because one of these pictures does not fit on a screen.
#
# The login screen itself is shot at a laptop's size, which is the whole point
# of looking at it. The weather panel is taller than any screen it will ever
# open on, which is what the scroller inside it is for, and a popover cannot
# be allocated taller than the window holding it. So the part under the fold
# is shot again on a compositor tall enough to hold all of it.
install -d "$TMP/labwc"
cat >"$TMP/labwc/rc.xml" <<'LABWCRC'
<?xml version="1.0"?>
<labwc_config>
  <theme>
    <maximizedDecoration>none</maximizedDecoration>
    <keepBorder>no</keepBorder>
  </theme>
  <windowRules>
    <windowRule identifier="*" serverDecoration="no">
      <action name="ToggleFullscreen" />
    </windowRule>
  </windowRules>
</labwc_config>
LABWCRC
shots() {
  local height=$1 set=$2 socket_path socket
  rm -f "$XDG_RUNTIME_DIR"/wayland-* 2>/dev/null || true
  WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=1 \
    labwc --config-dir "$TMP/labwc" \
    >"$TMP/labwc-${set}.log" 2>&1 &
  LABWC_PID=$!
  disown "$LABWC_PID" 2>/dev/null || true
  socket_path=
  for _ in $(seq 1 40); do
    socket_path=$(find "$XDG_RUNTIME_DIR" -maxdepth 1 -type s -name 'wayland-*' -print -quit 2>/dev/null || true)
    [[ -n "$socket_path" ]] && break
    sleep 0.25
  done
  [[ -n "$socket_path" ]] || { echo "labwc did not start" >&2; return 1; }
  socket=${socket_path##*/}
  # The headless output starts at 1024x768. Resize it when wlr-randr is present
  # so the tall weather panel is drawn whole.
  if command -v wlr-randr >/dev/null 2>&1; then
    WAYLAND_DISPLAY="$socket" wlr-randr --output HEADLESS-1 \
      --custom-mode "1280x${height}@60Hz" >/dev/null 2>&1 || true
  fi
  WAYLAND_DISPLAY="$socket" KIBAOS_SHOT_SET="$set" \
    python3 "${PACKAGE}/tools/capture-screens.py"
  kill "$LABWC_PID" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$LABWC_PID" 2>/dev/null || break
    sleep 0.1
  done
  LABWC_PID=
  rm -f "$XDG_RUNTIME_DIR"/wayland-* 2>/dev/null || true
}

shots 860 screens
shots 1600 weather-full
