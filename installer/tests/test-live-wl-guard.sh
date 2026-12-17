#!/usr/bin/env bash
# The installer's modprobe hook for the open Broadcom drivers: wl on the chips
# only wl drives, the module asked for everywhere else.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
GUARD=$ROOT/lib/kibaos-live-wl-guard
CONF=$ROOT/archiso/airootfs/etc/modprobe.d/kibaos-live-broadcom-wl.conf
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "live wl guard test: $*" >&2; exit 1; }

# A modprobe that writes down what it was asked, and has wl and brcmsmac or not.
cat >"$TMP/modprobe" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CALLS"
case $* in
  '-q wl') [[ ${HAVE_WL:-1} == 1 ]] ;;
  '-q --ignore-install brcmsmac') [[ ${HAVE_BRCMSCMAC:-1} == 1 ]] ;;
  *) true ;;
esac
STUB
chmod +x "$TMP/modprobe"

machine() {
  local name=$1 device=$2
  mkdir -p "$TMP/$name/sys/bus/pci/devices/0000:03:00.0"
  printf '0x14e4\n' >"$TMP/$name/sys/bus/pci/devices/0000:03:00.0/vendor"
  printf '0x%s\n' "$device" >"$TMP/$name/sys/bus/pci/devices/0000:03:00.0/device"
}
machine mac 43a0      # BCM4360, a 2013 to 2015 MacBook Pro
machine macbook43 4331  # BCM4331, the open b43 claims it and has no firmware
machine brcmfmac 43ba # BCM43602, a 2016 MacBook Pro: the open driver works
machine air41 4353    # BCM43224, the Wi-Fi in the 2011 MacBook Air
mkdir -p "$TMP/plain/sys/bus/pci/devices"

guard() {
  local name=$1
  shift
  : >"$TMP/calls"
  CALLS=$TMP/calls KIBAOS_MODPROBE=$TMP/modprobe KIBAOS_HW_ROOT=$TMP/$name \
    KIBAOS_HARDWARE_LIB=$ROOT/lib/kibaos-hardware.sh "${ENVS[@]}" "$GUARD" "$@" ||
    fail "the guard failed on $name"
  cat "$TMP/calls"
}
ENVS=(env)

out=$(guard mac bcma)
[[ $out == '-q wl' ]] || fail "a BCM4360 should get wl and nothing else, got: $out"

out=$(guard macbook43 b43 qos=0)
[[ $out == '-q wl' ]] || fail "a BCM4331 should get wl, not b43, got: $out"

out=$(guard brcmfmac bcma)
[[ $out == '--ignore-install bcma' ]] || fail "another Broadcom chip lost its open driver, got: $out"

out=$(guard plain ssb)
[[ $out == '--ignore-install ssb' ]] || fail "a machine without Broadcom Wi-Fi lost ssb, got: $out"

# The one chip two open drivers claim. b43 asking for it is answered with
# brcmsmac, because Arch carries no b43 firmware, and b43 winning the race
# leaves the machine with no Wi-Fi at all.
out=$(guard air41 b43)
[[ $out == '-q --ignore-install brcmsmac' ]] || fail "a BCM43224 should get brcmsmac instead of b43, got: $out"

# brcmsmac's own load, and its dependency, are left alone: the redirect is on
# b43 only, so the hook that loads brcmsmac does not ask for brcmsmac again.
out=$(guard air41 brcmsmac)
[[ $out == '--ignore-install brcmsmac' ]] || fail "brcmsmac asking for itself was redirected, got: $out"
out=$(guard air41 bcma)
[[ $out == '--ignore-install bcma' ]] || fail "brcmsmac's dependency was redirected, got: $out"

# An image built without brcmsmac: b43 is what is left, and it is asked for.
ENVS=(env HAVE_BRCMSCMAC=0)
out=$(guard air41 b43)
[[ $out == $'-q --ignore-install brcmsmac\n--ignore-install b43' ]] ||
  fail "with no brcmsmac on the image, b43 did not load, got: $out"
ENVS=(env)

# An image built without wl: the open driver, which is better than nothing.
ENVS=(env HAVE_WL=0)
out=$(guard mac bcma)
[[ $out == $'-q wl\n--ignore-install bcma' ]] || fail "with no wl on the image, bcma did not load, got: $out"
ENVS=(env)

# Options from the command line reach the module.
out=$(guard plain b43 qos=0 verbose=1)
[[ $out == '--ignore-install b43 qos=0 verbose=1' ]] || fail "options were lost, got: $out"

# The hook is wired for every open driver that claims those chips, and points
# at where the image installs it.
for module in bcma ssb b43 brcmsmac; do
  grep -Fxq "install $module /usr/local/lib/kibaos/kibaos-live-wl-guard $module \$CMDLINE_OPTS" "$CONF" ||
    fail "$module is not routed through the guard"
done

grep -Fxq 'blacklist wl' "$CONF" ||
  fail 'wl is not blacklisted, and its alias loads it for every Wi-Fi card'

# udev loads wl for exactly the chips the installer's own list names.
RULE=$ROOT/archiso/airootfs/etc/udev/rules.d/60-kibaos-live-wl.rules
rule_ids=$(sed -n -E 's/.*ATTR\{device\}=="([^"]+)".*/\1/p' "$RULE" | tr '|' '\n' | sed 's/^0x//' | sort)
lib_ids=$(KIBAOS_HW_ROOT=$TMP/plain bash -c '. "$1"; printf "%s\n" "${KIBAOS_HW_WL_DEVICES[@]}"' _ \
  "$ROOT/lib/kibaos-hardware.sh" | sort)
[[ -n $rule_ids && $rule_ids == "$lib_ids" ]] ||
  fail "the udev rule's chips differ from KIBAOS_HW_WL_DEVICES: rule [${rule_ids//$'\n'/ }], list [${lib_ids//$'\n'/ }]"
grep -Fq 'RUN+="/usr/bin/modprobe wl"' "$RULE" ||
  fail "the udev rule does not load wl by name with modprobe, which a blacklist does not stop"

# The 2011 MacBook Air's chip is not on that list. wl is not its driver, and
# installing it would switch the open driver off for it.
if grep -Fxq 4353 <<<"$lib_ids"; then
  fail 'BCM43224, the Wi-Fi in the 2011 MacBook Air, is on the wl list'
fi

# The other half of the decision: the chips where b43 is answered with
# brcmsmac, in the library the guard reads, so the two cannot drift apart.
grep -Fq 'KIBAOS_HW_BRCMSCMAC_DEVICES' "$GUARD" ||
  fail 'the guard does not use the list of chips brcmsmac is loaded for'
brcmsmac_ids=$(KIBAOS_HW_ROOT=$TMP/plain bash -c \
  '. "$1"; printf "%s\n" "${KIBAOS_HW_BRCMSCMAC_DEVICES[@]}"' _ "$ROOT/lib/kibaos-hardware.sh")
grep -Fxq 4353 <<<"$brcmsmac_ids" ||
  fail "BCM43224 is missing from the chips brcmsmac is loaded for: ${brcmsmac_ids//$'\n'/ }"
grep -Fxq 4353 <<<"$rule_ids" && fail 'BCM43224 is named in the live wl rule as well'

echo 'live wl guard test: PASS (BCM4360 and BCM4331 get wl, BCM43224 gets brcmsmac instead of b43, BCM43602 and others keep the open drivers, no wl or no brcmsmac falls back, options pass)'
