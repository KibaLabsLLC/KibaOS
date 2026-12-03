#!/bin/bash
# Concrete GN and Ninja gates for the warm weekly Chromium candidate checkout.
set -euo pipefail

MODE=${1:-}
CHROME_SRC=${CHROME_SRC:-}
OUT_DIR=${KIBAOS_GN_OUT_DIR:-}

case "$MODE" in
  gn|targeted|full-build) ;;
  *) echo "Usage: $0 gn|targeted|full-build" >&2; exit 2 ;;
esac
[[ -d "$CHROME_SRC" ]] || { echo 'CHROME_SRC is missing' >&2; exit 2; }
[[ "$OUT_DIR" == "$CHROME_SRC/out/"* ]] || {
  echo 'KIBAOS_GN_OUT_DIR must be below CHROME_SRC/out' >&2
  exit 2
}

source_owner=$(stat -c '%U' "$CHROME_SRC")
if [[ $(id -u) -eq 0 && $source_owner != root && $source_owner != UNKNOWN ]]; then
  exec runuser -u "$source_owner" -- "$0" "$MODE"
fi

GN=${KIBAOS_GN_BIN:-$CHROME_SRC/buildtools/linux64/gn}
NINJA=${KIBAOS_NINJA_BIN:-$CHROME_SRC/third_party/ninja/ninja}
[[ -x "$GN" ]] || { echo "GN is missing: $GN" >&2; exit 2; }
[[ -x "$NINJA" ]] || { echo "Ninja is missing: $NINJA" >&2; exit 2; }
cd "$CHROME_SRC"

case "$MODE" in
  gn)
    gn_args='target_os = "chromeos"
is_debug = false
is_component_build = false
is_official_build = false
symbol_level = 0
use_ozone = true
ozone_platform_wayland = true
use_system_minigbm = true
enable_rust = true'
    # Tools the bootstrap took from pacman need their own arguments; absent on
    # a checkout that uses Chromium's downloaded toolchain.
    if [[ -r "$CHROME_SRC/out/.kibaos/system-tools.gn" ]]; then
      gn_args+=$'\n'"$(<"$CHROME_SRC/out/.kibaos/system-tools.gn")"
    fi
    "$GN" gen "$OUT_DIR" --export-compile-commands --args="$gn_args"
    ;;
  targeted)
    read -r -a targets <<<"${KIBAOS_TARGETED_NINJA_TARGETS:-chromeos/dbus/power:power chromeos/ash/components/disks:disks ui/ozone/platform/wayland:wayland content/browser:browser ash}"
    "$NINJA" -C "$OUT_DIR" -j"${KIBAOS_NINJA_JOBS:-$(nproc)}" "${targets[@]}"
    ;;
  full-build)
    # -fsyntax-only over every translation unit before ninja starts. The
    # commands come from the gn mode above, which is why it exports them. Only
    # a tree whose fast_build.sh has the --check-tree mode can run it: an older
    # script takes the unknown word as a target and rebuilds with its own
    # args.gn instead, which still sets enable_nacl and stops gn gen there.
    echo "==> tree check"
    if grep -q -- '--check-tree' "$CHROME_SRC/tools/lumen/fast_build.sh" 2>/dev/null; then
      OUT_DIR="$OUT_DIR" "$CHROME_SRC/tools/lumen/fast_build.sh" --check-tree
    else
      echo 'warning: this checkout has no tools/lumen/fast_build.sh with the' >&2
      echo '         --check-tree mode, so the syntax check is skipped; refresh' >&2
      echo '         the checkout to get the check back' >&2
    fi
    "$NINJA" -C "$OUT_DIR" -j"${KIBAOS_NINJA_JOBS:-$(nproc)}" \
      chrome chrome_sandbox
    ;;
esac
