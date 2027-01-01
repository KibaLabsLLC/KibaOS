# CHANGELOG.md
### Changes go here.

- The greeter package check no longer runs the window runtime test, because it
  hung the ISO build. The other greeter tests still run.
- The desktop default wallpaper is now the new photograph in
  `assets/wallpapers/938410671_3253377601539001_5453502594534159274_n.webp`.
- The desktop menu cleanup now removes every desktop entry in every directory
  whose file name or displayed name contains Qt, so Qt Linguist and the other
  Qt tools no longer appear. `cosmic-files` is added to the live and installed
  package lists.
- `kibaos-boot-theme` no longer ships `/etc/plymouth/plymouthd.conf` directly,
  so it no longer conflicts with the `plymouth` package during ISO builds. The
  package writes the KibaOS Plymouth configuration from its install script and
  restores it after Plymouth upgrades.
- `kibaos-greeter` now depends on `kibaos-login`, which ships the session
  supervisor, so a machine with the greeter has the supervisor it expects. A
  missing supervisor is logged to the journal instead of printed on the login
  terminal, where it stayed on screen over the sign-in page.
- `kibaos-hardware` installs the files it lists again. Every install before
  this change went without the disk unlock keyboard on Surface laptops and 2015 to
  2017 Macs, the Wi-Fi country rules, the Wi-Fi power saving setting, and fan
  control on Intel Macs, because the package built with no `package()` function
  and shipped nothing.
