# KibaOS on a 2011 11-inch MacBook Air

This is the guide for the 11-inch MacBook Air that Apple sold from July 2011,
model identifier **MacBookAir4,1**, Apple model number **A1370**, EMC number
**2471**. If your Mac reports a different model identifier, this is not the right
guide. You can check it in macOS under the Apple menu, About This Mac, or with
`system_profiler SPHardwareDataType | grep Identifier` in Terminal.

## Which Mac this is

| | |
| --- | --- |
| Processor | 1.6 GHz Intel Core i5-2467M, or 1.8 GHz Core i7-2677M |
| Graphics | Intel HD Graphics 3000, sharing system memory |
| Memory | 2 GB or 4 GB of DDR3, soldered to the logic board, 4 GB at most |
| Display | 11.6 inch, 1366 by 768 |
| Ports | two USB 2.0, Thunderbolt, analog audio out, MagSafe, no Ethernet and no SD card slot (the 13-inch model has the card slot, this one does not) |
| Wireless | 802.11a/b/g/n Wi-Fi and Bluetooth |
| Firmware | Apple EFI, 64-bit, no BIOS and no legacy mode |

Everything in this table comes from [EveryMac's specification
page](https://everymac.com/systems/apple/macbook-air/specs/macbook-air-core-i5-1.6-11-mid-2011-specs.html)
and Apple's [tech specs for this
model](https://support.apple.com/en-us/112439). EveryMac also lists the three
order numbers: MC968LL/A with 2 GB of memory and a 64 GB flash drive, MC969LL/A
with 4 GB and 128 GB, and MD214LL/A with the 1.8 GHz processor and 256 GB.

**The memory cannot be upgraded.** It is soldered, and 4 GB is the maximum, so
the machine you have is the machine KibaOS runs on. That matters more here than
it does on a desktop, and the section on the installer below says why.

**What is here is not in a download yet.** The Mac work in this tree is newer
than the last published image, `kibaos-v632.iso` from 23 November 2026. Build an
image from this tree to run it, and
[build-from-source.md](build-from-source.md) says how.

## Before you start

- **A USB stick of 8 GB or more.** KibaOS's image is capped at 4 GiB, and a
  stick sold as 4 GB is a little smaller than that. One 8 GB stick is plenty.
- **The image file**, downloaded from [SourceForge](https://sourceforge.net/projects/kibaos/files/latest/download).
- **A Mac to write the stick on**, which can be this one. Writing the stick you
  are about to boot from works fine.
- **macOS, if the firmware has never been updated.** Apple's EFI updates arrive
  with macOS, and the Arch wiki notes that macOS is the only known way to
  install them. If this Mac still starts macOS, update it and restart before you
  begin.

You do not need to change any firmware setting. This Mac has no Secure Boot to
turn off, because Apple only added it to Intel Macs with the T2 chip, which
arrived in 2018. Apple's own [Platform
Security](https://support.apple.com/guide/security/boot-process-sec5d0fab7c6/web)
says plainly that an Intel-based Mac without a T2 chip does not support secure
boot, and the [list of T2
Macs](https://support.apple.com/en-us/103265) starts at the 2018 MacBook Air.

## Make the USB stick on a Mac

The image has to be **written to the whole stick**, not copied onto it as a
file. A stick holding `kibaos.iso` in its filesystem is not bootable here, and
neither is one formatted exFAT or NTFS, because the Mac's firmware only looks
for a small FAT partition with an `EFI` folder in it.

Open Terminal and list the disks:

```
diskutil list
```

Find the stick by its size and name. It is usually the last disk, and it is
never `disk0`, which is the Mac's own drive. Then unmount it, write the image
to the raw device, and eject it:

```
diskutil unmountDisk /dev/diskN
sudo dd if="$HOME/Downloads/kibaos.iso" of=/dev/rdiskN bs=1m
diskutil eject /dev/diskN
```

Replace `N` with the stick's number, and the path with the file you downloaded.
The `r` in `rdiskN` is the raw device, which is much faster to write to. The
`dd` progress line appears when you press Ctrl+T.

> [!WARNING]
> `diskutil list` prints every disk, and writing to the wrong one erases it.
> Check the size and the name twice before you press Return. `disk0` is the
> Mac's own drive and is never the stick.

A graphical writer works too. [Ubuntu's macOS
tutorial](https://ubuntu.com/tutorials/create-a-usb-stick-on-macos) walks through
Etcher, which writes the same bytes. Two habits from that page are worth
keeping: when macOS says the disk is not readable after the write, choose
**Eject** and not **Initialize**, and expect the stick to appear at startup as
a gold volume called **EFI Boot**.

Writing from Windows works if the tool writes the image as a disk image. A tool
that only unpacks the ISO onto a formatted stick produces a stick this Mac
cannot start from, and it does so without an error message.

## Start it

Plug the stick in, press the power button, and hold the **Option** key (⌥)
until the startup manager appears. The [Arch wiki's Mac
page](https://wiki.archlinux.org/title/Mac) describes this, and adds the detail
that the Mac's built-in boot loader shows any EFI system partition carrying
`/EFI/BOOT/BOOTX64.EFI` as an "EFI Boot" entry. KibaOS's image has that file;
`ci/verify-iso-structure.sh` refuses an image that does not.

Choose **EFI Boot**. If the screen goes black or back to the Apple logo, the
firmware did not find a bootable partition on the stick, which almost always
means the stick was not written as a disk image.

**Choose the entry for this Mac.** The stick's menu starts the graphical
installer by default, and one entry is for these Airs: **KibaOS installer (older
Mac)**, which carries `pci=nomsi`. It has no menu timeout, so hold **Space** as
soon as you choose EFI Boot and keep it held until the menu appears, then pick
that entry with the arrow keys and Enter. If the window is missed, restart and try
again; the systemd-boot documentation says to keep pressing the key and that a few
attempts usually catch it. That entry is the difference between an install that
finishes and one that freezes once Wi-Fi is used.

There is no BIOS or legacy boot mode to fall back on. Macs use UEFI, as the
Arch wiki says, and this one has no optical drive either, so the stick is the
only way in.

## In the installer

The entry you chose starts the graphical installer, and the graphical installer
checks the machine before it draws anything. That check includes a floor of 4 GiB
of free memory, below which it hands over to the text installer and prints the
reason (`KIBAOS_PROBE_MIN_GUI_MIB` in `installer/lib/kibaos-probe.sh`). **On a
2 GB machine that is what happens**, and it is not a failure: both front ends
install the same system. On a 4 GB machine the graphical installer runs, because
the HD 3000 publishes a render node the check accepts.

The questions are the same ones the README describes. Three answers matter more
on this machine than on a desktop:

- **Erase** gives KibaOS the whole disk, including the macOS partitions and
  Apple's own EFI partition. **Alongside** needs free space that already exists;
  it never shrinks anything to make room. If you want to keep macOS, make the
  free space in macOS Disk Utility first, as the [Arch wiki's Mac
  page](https://wiki.archlinux.org/title/Mac) describes, and back the Mac up
  before you do.
- **Btrfs** is the default and the only choice that can keep a copy of the
  system before each update. On a 64 GB drive that is worth having; the
  installer keeps the last three copies.
- **Hibernate** adds a swap file the size of the memory plus 2 GiB, worked out
  in `installer/bin/kibaos-install`. With 2 GB of memory that is a 4 GiB file.
  Choose it only if you want hibernate; suspend does not need it.

Disk protection (the long disk password) is optional. On this Mac the built-in
keyboard is a USB device, so the password prompt before the system starts works
with the standard initramfs. Disk protection is the one answer here that cannot
be undone if you forget the password.

## After the first start

Take the stick out and let the machine restart. The installer puts the boot
loader on the disk's own EFI partition, and checks that
`/EFI/BOOT/BOOTX64.EFI` is there before it finishes
(`installer/bin/kibaos-install`), so the Apple boot loader will show KibaOS as
**EFI Boot** on this machine too.

If macOS is still on the disk, the Mac may keep starting macOS. Hold Option,
choose **EFI Boot**, and hold **Ctrl** while you choose it: the Arch wiki says
that sets the default volume in the Apple boot loader. KibaOS cannot set that for
you from Linux, because the choice lives in the Mac's firmware, not on the disk.

The first start is slower than the ones after it, as the README says.

## What works

| Part | What to expect |
| --- | --- |
| Graphics | HD 3000 through the kernel's i915 driver, with no setup. The Arch wiki's [Intel graphics](https://wiki.archlinux.org/title/Intel_graphics) page calls Intel graphics plug and play, and says the module loads by itself. |
| Keyboard and trackpad | Both are USB devices on this model (the `05ac:0249` device in a probe of this machine), so they work before the desktop does, including at a disk password prompt. |
| Wi-Fi | The BCM43224 card, through the kernel's open `brcmsmac` driver. The firmware it needs is two files, `brcm/bcm43xx-0.fw` and `brcm/bcm43xx_hdr-0.fw` (`brcmsmac/mac80211_if.c`), carried by Arch's `linux-firmware-broadcom` package, which the `linux-firmware` package depends on. The installer image lists both packages. |
| Bluetooth | The device reports itself as a Broadcom BCM2046 (`05ac:821f`), and `btusb` names this Mac in its own table. It goes through the kernel's Apple path, `btbcm_setup_apple()`, which asks for no patch file, so no firmware package is involved. Pairing has not been checked on this model. |
| Audio | The Cirrus Logic CS4206 codec, expected to work through the kernel's `snd-hda-intel` with its generic Apple fixup for this codec. Not checked on this Mac. |
| Camera | The FaceTime camera is a USB video device (`05ac:850a` on this machine). |
| Fans | `applesmc` reads the SMC, and the `kibaos-hardware` package runs `mbpfan` on Intel Macs. The unit is enabled on Intel Airs and starts only when `/sys/devices/platform/applesmc.768` exists; if the SMC is at another port it stays off rather than failing. Fan behaviour has not been checked on this Mac. |

The Wi-Fi chip is `14e4:4353`, a BCM43224 with Apple's AirPort Extreme
subsystem `106b:00e9`, in the same probe. The Arch wiki's [Broadcom
wireless](https://wiki.archlinux.org/title/Broadcom_wireless) page says the open
`brcmsmac` driver covers exactly this older family, BCM4313, BCM43224 and
BCM43225, while `brcmfmac` covers newer chips.

## What does not work, and why

### Wi-Fi can freeze the whole machine

This is the one that costs people an evening. The Arch wiki's Broadcom wireless
page names this Mac and its 13-inch sibling in a section called "Crashes on older
Apple hardware": complete system freezes under load, which it attributes to PCI
MSI support, with `pci=nomsi` as the workaround. Reports on this exact model
describe the same thing, with the screen locking up seconds after a browser
starts using Wi-Fi, in a [Linux Mint
thread](https://forums.linuxmint.com/viewtopic.php?t=441051) and a [Fedora
thread](https://discussion.fedoraproject.org/t/fedora-44-os-freeze-on-2011-macbook-air-with-broadcom-bcm43224-wifi-card/197319).

`pci=nomsi` is a workaround and not a fix: it turns message-signalled
interrupts off for every device in the machine, which costs some performance
everywhere. It is a kernel option, so it belongs in the boot options of both
mediums, and it is the difference between an install that finishes and one that
freezes mid-install. This model is documented to freeze once Wi-Fi is in use, so
start with it, not after the first freeze.

On the installer stick, boot **KibaOS installer (older Mac)** from the menu
described above; its entry already carries `pci=nomsi`
(`installer/archiso/efiboot/loader/entries/07-kibaos-mac.conf`). The default
entry does not, so an install started from it can freeze as soon as the network is
used.

On the installed system, add the word to the end of the `options` line of the
entry systemd-boot starts:

```
sudo nano /boot/loader/entries/*.conf
```

Then restart. To take it out again, remove the word from the file you changed.

### Broadcom's own driver is not the one for this card

Arch also offers Broadcom's own `wl` driver as `broadcom-wl-dkms`, and on some
chips it is the only driver that works. This card is not one of them: this card
uses the open driver. KibaOS's installer installs `broadcom-wl-dkms` only for a list
of chip ids in `installer/lib/kibaos-hardware.sh`, for other Broadcom chips, and
`4353`, this card's id, is not in it. That is deliberate: on this model `wl`
blacklists the open driver that works, and the reports above tried it and got the
same freeze. Do not install it for this card.

### The memory is 2 GB or 4 GB, soldered, and cannot grow

If yours has 2 GB, the graphical installer will not run on it, as described above.
The installed system has no RAM-backed overlay to contend with, but 2 GB is 2 GB:
nobody has run the KibaDE desktop on a 2 GB Air, so treat the text installer as
the honest path there and the desktop as unproven. On 4 GB the desktop is expected
to run, with a browser and a few tabs using the swap file. There is no upgrade:
the memory is soldered and 4 GB is the maximum, per EveryMac.

This is the honest answer to "can I make it faster": not by adding memory. A
lighter set of apps and the Btrfs snapshots are what this machine has.

### There is no Ethernet port

The only built-in network is Wi-Fi, which is also the part most likely to
misbehave. Apple's own USB Ethernet adapter works and shows up as a normal
wired connection; the probe in the Mint thread shows one as `05ac:1402`. A USB
stick with a network port, or a phone shared over USB, is the fallback when
Wi-Fi will not stay up.

### Fan control is enabled, and not yet checked here

KibaOS enables `kibaos-mbpfan.service` on Intel Macs, because Apple leaves the
fans to the operating system and they idle at their slowest without it. The unit
starts only where `/sys/devices/platform/applesmc.768` exists, the SMC at its
default port, and if the SMC answers at another port the unit stays off rather
than failing. `mbpfan` also needs `coretemp`, which ships with the same package.
Fan speeds and temperatures have not been checked on this Mac. A machine whose fans
ever stop while the processor is busy is a machine to shut down.

The package that carries it shipped no files at all before this change, so a
system installed from an older image has no fan control either. An image built
from this tree has it.

### Hibernate is not checked here

Suspend writes nothing to the disk and needs no swap file. Hibernate writes the
whole memory to the disk, so the installer makes a swap file of the memory size
plus 2 GiB when you ask for it; with 2 GB of memory that is a 4 GiB file, a real
part of a 64 GB drive. Nobody has hibernated this model, so treat it as untested
rather than supported.

### Firmware updates come from macOS

Apple's EFI updates are installed by macOS, and the Arch wiki notes that macOS is
the only known way to install them. KibaOS does not update the Mac's firmware. If
this Mac has never had a macOS update, and something in the firmware is wrong,
the fix is to put macOS back, update it, and install KibaOS again.

### The startup chime and the boot picker belong to the Mac

KibaOS does not change them. The chime's volume is whatever macOS last set, so
a machine whose chime was muted stays muted. The volume the Mac starts from is
stored in the firmware, which is why holding Option is part of starting KibaOS on
a disk that still has macOS on it.

## If Wi-Fi does not come up at all

Check what the kernel found before you change anything:

```
dmesg | grep -i brcm
ip link
rfkill list
```

A radio that `rfkill` lists as soft blocked needs `rfkill unblock wifi`. A
`dmesg` line about missing firmware means the two `brcm/bcm43xx` files are not
on that system, which is the `linux-firmware-broadcom` package. The live image
also carries `kibaos-network-diagnostics`, which prints what the installer
decided about this machine's network.

If there is no wireless interface and `dmesg` shows `b43` loading, the other
open driver has claimed the card. `b43` and `brcmsmac` both list this core,
`b43` has no firmware on an Arch install, and whichever loads first keeps the
device. The live image answers `b43` with `brcmsmac` for this chip
(`installer/lib/kibaos-live-wl-guard`), and the installed system may not, so on
an installed system the same one-line rule fixes it:

```
echo 'install b43 /usr/bin/modprobe --ignore-install brcmsmac' | sudo tee /etc/modprobe.d/kibaos-brcmsmac.conf
sudo mkinitcpio -P
```

That file is the whole of the workaround, and it is what the live image does
for this chip already.

## Not yet checked on this machine

These are the claims this guide does not have behind it yet. Each one is worth a
report when somebody with this Mac tries it:

- Whether the brightness keys change the panel brightness. The graphics driver
  runs the panel, and the keys are read through Apple's SMC, but nobody has
  confirmed the two are connected on this model.
- Whether an installed system needs the `b43` rule above. The live image has
  it, and the installed system is the half nobody has tried yet.
- Whether suspend and resume work, and whether the Wi-Fi driver comes back
  afterwards.
- Whether hibernate works. It needs a swap file the size of the memory, which the
  installer can make, and nobody has hibernated this model.
- Whether the internal microphone and the headphone jack work. The CS4206 is
  expected to be matched by the kernel's generic Apple fixup for this codec, and
  no `model=` is shipped. The named `mba42` setting belongs to the 2012 11-inch
  Air, not this one, so it is not a fallback to try here.
- Whether a Bluetooth mouse or headset pairs and stays paired.
- Whether the camera produces a picture in an app, and whether the Thunderbolt
  port drives an external display.
- Whether fan control keeps the processor cool, and how loud it is.

## Where these facts come from

- The machine's specification, order numbers, soldered memory, ports and the
  13-inch model's SD card slot:
  [EveryMac](https://everymac.com/systems/apple/macbook-air/specs/macbook-air-core-i5-1.6-11-mid-2011-specs.html)
  and Apple's [MacBook Air (11-inch, Mid 2011) tech
  specs](https://support.apple.com/en-us/112439).
- Booting with Option, the "EFI Boot" entry, the EFI system partition, the
  Ctrl key default, and macOS as the way to update firmware: the Arch wiki's
  [Mac](https://wiki.archlinux.org/title/Mac) page.
- Holding a key to show a menu with no timeout configured, and the entry for
  these Airs that carries `pci=nomsi`:
  [systemd-boot](https://www.freedesktop.org/software/systemd/man/latest/systemd-boot.html)
  and
  [loader.conf](https://www.freedesktop.org/software/systemd/man/latest/loader.conf.html)
  documentation, and `installer/archiso/efiboot/loader/entries/07-kibaos-mac.conf`
  in this repository.
- The `brcmsmac` chip family, the freeze on this model and `pci=nomsi`: the
  Arch wiki's [Broadcom
  wireless](https://wiki.archlinux.org/title/Broadcom_wireless) page.
- Fan control, the SMC path it waits on, and `coretemp`: `kibaos-hardware/` in
  this repository.
- Intel graphics needing no setup: the Arch wiki's [Intel
  graphics](https://wiki.archlinux.org/title/Intel_graphics) page.
- No Secure Boot without a T2 chip, and the T2 model list: Apple's
  [Platform
  Security](https://support.apple.com/guide/security/boot-process-sec5d0fab7c6/web)
  and [Mac computers with the Apple T2 Security
  Chip](https://support.apple.com/en-us/103265).
- Writing the stick on macOS, the "EFI Boot" label, and Eject rather than
  Initialize: [Ubuntu's macOS
  tutorial](https://ubuntu.com/tutorials/create-a-usb-stick-on-macos).
- The two firmware files and their package: `brcmsmac/mac80211_if.c` in the
  kernel, and Arch's
  [linux-firmware](https://archlinux.org/packages/core/any/linux-firmware/) and
  [linux-firmware-broadcom](https://archlinux.org/packages/core/any/linux-firmware-broadcom/)
  packages.
- The `b43` half of the driver choice: `b43/main.c` in the kernel lists core
  revision `0x17` and keeps overlapping hardware enabled when `brcmsmac` is a
  module (`allhwsupport`), and the Arch wiki's Broadcom wireless page says
  Arch carries no `b43` firmware.
- The Bluetooth entry for this Mac and the Apple path that asks for no patch
  file: `btusb.c` and `btbcm.c` in the kernel. The chip and the USB ids: a
  probe of this model pasted into the [Linux Mint
  thread](https://forums.linuxmint.com/viewtopic.php?t=441051).
- The CS4206 codec and the generic Apple fixup that matches it:
  `sound/pci/hda/patch_cirrus.c` in the kernel, and its [HD audio
  models](https://docs.kernel.org/sound/hd-audio/models.html) page for the named
  settings that are not shipped.
- The 4 GiB floor for the graphical installer, the 4 GiB hibernation file, the
  Wi-Fi chip list, the boot loader check, and the image's own boot file:
  `installer/lib/kibaos-probe.sh`, `installer/bin/kibaos-install`,
  `installer/lib/kibaos-hardware.sh`, and `ci/verify-iso-structure.sh` in this
  repository.
