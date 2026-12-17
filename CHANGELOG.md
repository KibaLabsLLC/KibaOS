# CHANGELOG.md
### Changes go here.

- `kibaos-hardware` installs the files it lists again. Every install before
  this change went without the disk unlock keyboard on Surface laptops and 2015 to
  2017 Macs, the Wi-Fi country rules, the Wi-Fi power saving setting, and fan
  control on Intel Macs, because the package built with no `package()` function
  and shipped nothing.
