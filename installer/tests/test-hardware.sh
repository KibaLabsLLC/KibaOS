#!/usr/bin/env bash
# Each kind of machine gets what it needs and nothing else.
#
# Describes machines as directories of sysfs files and asks the hardware
# library what it would install. The trap it guards: broadcom-wl switches off
# the open drivers for every Broadcom chip, so it must only go on a machine
# whose chip needs it. And a Surface needs nothing beyond what every install
# carries, so it must not start pulling in packages.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
LIB=$ROOT/installer/lib/kibaos-hardware.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "hardware test: $*" >&2; exit 1; }

# machine NAME VENDOR PRODUCT [VENDOR:DEVICE...]
machine() {
  local dir=$TMP/$1 vendor=$2 product=$3 pci n=0
  shift 3
  mkdir -p "$dir/sys/class/dmi/id" "$dir/sys/bus/pci/devices"
  printf '%s\n' "$vendor" >"$dir/sys/class/dmi/id/sys_vendor"
  printf '%s\n' "$product" >"$dir/sys/class/dmi/id/product_name"
  # Every machine has a host bridge that matches nothing.
  set -- 8086:1237 "$@"
  for pci in "$@"; do
    mkdir -p "$dir/sys/bus/pci/devices/0000:00:0$n.0"
    printf '0x%s\n' "${pci%%:*}" >"$dir/sys/bus/pci/devices/0000:00:0$n.0/vendor"
    printf '0x%s\n' "${pci##*:}" >"$dir/sys/bus/pci/devices/0000:00:0$n.0/device"
    n=$((n + 1))
  done
}

detect() {
  KIBAOS_HW_ROOT=$TMP/$1 bash -c '. "$1"; kibaos_hw_detect
    printf "packages=%s\n" "${HW_PACKAGES[*]}"
    printf "summary=%s\n" "$HW_SUMMARY"
    printf "services=%s\n" "${HW_SERVICES[*]}"
    printf "options=%s\n" "${HW_KERNEL_OPTIONS[*]}"
    printf "note=%s\n" "${HW_NOTES[@]}"' _ "$LIB"
}

has() { grep -Fxq -- "$2" <<<"$1"; }

machine laptop1 'Microsoft Corporation' 'Surface Laptop' 11ab:2b38
machine go 'Microsoft Corporation' 'Surface Go' 168c:003e
machine macbook 'Apple Inc.' 'MacBookPro11,1' 14e4:43a0
machine air41 'Apple Inc.' 'MacBookAir4,1' 14e4:4353
machine air52 'Apple Inc.' 'MacBookAir5,2' 14e4:4353
machine air8 'Apple Inc.' 'MacBookAir8,1' 106b:1801 14e4:4464
machine t2 'Apple Inc.' 'MacBookPro15,2' 106b:1801 14e4:4464
machine chromebook 'Google' 'Drawcia' 8086:4df0
machine dell 'Dell Inc.' 'XPS 13 9310' 14e4:43b1
machine plain 'LENOVO' '20XW' 8086:a0f0 168c:003e
machine brcmfmac 'Dell Inc.' 'Inspiron' 14e4:43ba
machine vmware 'VMware, Inc.' 'VMware20,1' 15ad:0405
machine qemu 'QEMU' 'Standard PC (Q35 + ICH9, 2009)' 1af4:1050
machine vbox 'innotek GmbH' 'VirtualBox' 80ee:beef
machine hyperv 'Microsoft Corporation' 'Virtual Machine'
machine parallels 'Parallels International GmbH.' 'Parallels ARM Virtual Machine'

for surface in laptop1 go; do
  out=$(detect "$surface")
  has "$out" 'packages=' || fail "$surface: a Surface pulled in packages it does not need: $out"
  grep -q '^note=.*touchscreen and pen need the linux-surface kernel' <<<"$out" ||
    fail "$surface: nobody is told the touchscreen needs another kernel"
done
has "$(detect laptop1)" 'summary=Microsoft Surface Laptop' || fail 'the Surface Laptop is not recognised'

out=$(detect macbook)
has "$out" 'packages=broadcom-wl-dkms linux-headers' ||
  fail "MacBook with a BCM4360: the driver, or the headers it is built against, is missing: $out"

# A 2011 Air: nothing to install, because the open driver and its firmware are
# already on every install, and fan control, which is the one thing an Intel Mac
# leaves to the operating system. A package here would be broadcom-wl, which
# switches the open driver off for this exact chip, so the empty package set is
# the assertion that matters.
out=$(detect air41)
has "$out" 'summary=Mac (MacBookAir4,1)' || fail "the 2011 MacBook Air is not recognised: $out"
has "$out" 'packages=' || fail "the 2011 MacBook Air got packages it does not need: $out"
has "$out" 'services=kibaos-mbpfan.service' ||
  fail "the 2011 MacBook Air's fan control is not switched on: $out"
grep -q '^note=.*BCM43224' <<<"$out" ||
  fail "the 2011 MacBook Air is not told what its Wi-Fi is: $out"
# The freeze this model has is not a note asking somebody to edit a boot entry:
# it is written into the installed entry, because after the reboot the only
# network the machine has is the Wi-Fi that freezes without it.
has "$out" 'options=pci=nomsi' ||
  fail "the 2011 MacBook Air does not get the option its Wi-Fi needs: $out"
grep -q '^note=.*pci=nomsi' <<<"$out" &&
  fail "the 2011 MacBook Air is still told to add the option by hand: $out"
grep -q '^note=.*Bluetooth needs no patch file' <<<"$out" ||
  fail "the 2011 MacBook Air is not told its Bluetooth needs nothing: $out"

# The rest of the family gets the fan control and not the 2011 notes: the chip
# is the same in the 2012 Air, but the freeze under load is recorded for the
# 2011 models, and a sentence about it on another machine is a guess.
out=$(detect air52)
has "$out" 'services=kibaos-mbpfan.service' ||
  fail "an Intel MacBook Air's fan control is not switched on: $out"
grep -q '^options=.*pci=nomsi' <<<"$out" &&
  fail "a 2012 Air was given the 2011 model's freeze setting: $out"

# Neither of these is this machine, and neither may gain what it gained.
out=$(detect air8)
has "$out" 'services=' || fail "a T2 MacBook Air was given fan control: $out"
grep -q '^note=.*T2' <<<"$out" || fail 'a T2 MacBook Air: nobody is told it needs more'
has "$(detect macbook)" 'services=' ||
  fail 'a MacBook Pro was given the Air fan control'

out=$(detect t2)
has "$out" 'packages=' || fail "T2 Mac: installed something for hardware it cannot drive: $out"
grep -q '^note=.*T2' <<<"$out" || fail 'T2 Mac: the person is not told the keyboard and Wi-Fi need more'

out=$(detect chromebook)
has "$out" 'packages=' || fail "Chromebook: $out"
has "$out" 'summary=Chromebook (Drawcia)' || fail "Chromebook: not recognised: $out"
grep -q '^note=.*speakers and microphone.*chrultrabook' <<<"$out" ||
  fail "Chromebook: nobody is told the sound may need a per-model fix: $out"

out=$(detect dell)
has "$out" 'packages=broadcom-wl-dkms linux-headers' || fail "a PC with a BCM4352 needs the driver too: $out"

out=$(detect plain)
has "$out" 'packages=' || fail "a plain laptop got extras: $out"
has "$out" 'note=' || fail "a plain laptop got a note: $out"

out=$(detect brcmfmac)
has "$out" 'packages=' ||
  fail "broadcom-wl went on a chip the open driver handles, and would switch that driver off: $out"

# A virtual machine gets its hypervisor's guest tools and the services that
# run them, and real hardware gets neither.
guest() {
  local name=$1 packages=$2 services=$3 summary=$4 out
  out=$(detect "$name")
  has "$out" "packages=$packages" || fail "$name: wrong guest tools: $out"
  has "$out" "services=$services" || fail "$name: wrong guest services: $out"
  has "$out" "summary=$summary" || fail "$name: not recognised: $out"
}
guest vmware open-vm-tools vmtoolsd.service 'VMware virtual machine'
guest qemu qemu-guest-agent '' 'QEMU virtual machine'
guest vbox virtualbox-guest-utils-nox vboxservice.service 'VirtualBox virtual machine'
guest hyperv hyperv 'hv_kvp_daemon.service hv_vss_daemon.service' 'Hyper-V virtual machine'
guest parallels '' '' 'Parallels virtual machine'
grep -q '^note=.*Parallels Tools' <<<"$(detect parallels)" || fail 'Parallels: nobody is told where its tools come from'
# A Surface is a Microsoft machine too, and must not be taken for Hyper-V.
has "$(detect laptop1)" 'services=' || fail 'a Surface was given Hyper-V services'
has "$(detect plain)" 'services=' || fail 'a plain laptop was given guest services'

echo 'hardware test: PASS (Surface Laptop and Go, Broadcom Mac and PC, 2011 and 2012 MacBook Air, T2 Mac, Chromebook, plain PCs, five hypervisors)'
