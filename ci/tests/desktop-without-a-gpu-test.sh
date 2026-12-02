#!/usr/bin/env bash
# What keeps the desktop drawing on a machine whose GPU cannot draw it.
#
# One patch in the series, and it going missing in a rebase is a crash on some
# machine. 0091 gives the GPU process the display compositor mode a Chromebook
# is built without, so a GPU that fails every time ends in software instead of
# in "GPU process isn't usable. Goodbye." The rest of the old trio is gone from
# the series: 0090 patched the transport factory in chrome/, which the current
# Lumen build does not carry, and 0092 (exo refusing a window it has no way to
# draw) no longer applies to the Lumen tree.
#
# All of it is gated on one environment variable, which the launcher exports.
# A rename on either side would switch the fallback off without a word, so the
# name is checked on both sides.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
PATCHES="$ROOT/patches"
LAUNCHER="$ROOT/chromiumos-ash/chromiumos-ash.sh"
VARIABLE=KIBAOS_ALLOW_GPU_COMPOSITING_FALLBACK

fail() { echo "desktop without a GPU test: $*" >&2; exit 1; }

# The code a patch adds to one file, without its comments: a grep for a
# symbol passes just as happily on the comment that explains the symbol.
code_in() {
  awk -v want="+++ b/$2" '
    /^diff --git / { on = 0; next }
    /^\+\+\+ / { on = ($0 == want); next }
    on && /^\+/ { print substr($0, 2) }
  ' "$1" | grep -v '^[[:space:]]*//' || true
}

declare -A NAME=(
  [0091]=0091-a-gpu-that-keeps-failing-ends-in-software.patch
)
[[ -r $PATCHES/${NAME[0091]} ]] || fail "patch 0091 is missing"
grep -Fqx "${NAME[0091]}" "$PATCHES/SERIES" || fail "patch 0091 is not listed in SERIES"

# 0091. The display compositor mode, on ChromeOS only, and only when the
# variable allows it.
modes=$(code_in "$PATCHES/${NAME[0091]}" content/browser/gpu/gpu_data_manager_impl_private.cc)
grep -Fq '#if BUILDFLAG(IS_CHROMEOS)' <<<"$modes" || \
  fail '0091 is not confined to ChromeOS'
grep -Fq "\"$VARIABLE\"" <<<"$modes" || \
  fail '0091 no longer reads the fallback variable'
grep -Fq '!= "0"' <<<"$modes" || \
  fail '0091 adds the mode whatever the variable says'
grep -Fq 'fallback_modes_.push_back(gpu::GpuMode::DISPLAY_COMPOSITOR);' <<<"$modes" || \
  fail '0091 no longer adds the display compositor mode'

# The launcher, which is where the variable comes from.
grep -Fqx "export $VARIABLE" "$LAUNCHER" || \
  fail "the launcher does not export $VARIABLE, so none of this is ever allowed"
grep -Fqx "$VARIABLE=\"\${$VARIABLE:-1}\"" "$LAUNCHER" || \
  fail 'the launcher no longer allows the fallback unless told otherwise'

echo "desktop without a GPU test: ok"
