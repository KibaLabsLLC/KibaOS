#!/usr/bin/env bash
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pkgdir=$TMP/pkg
install -d "$pkgdir" "$TMP/src"

fail() { echo "kibaos-selinux package contents test: $*" >&2; exit 1; }

mapfile -t recipe_sources < <(cd "$HERE" && bash -c 'set -eu; . ./PKGBUILD; printf "%s\n" "${source[@]}"')
for source_name in "${recipe_sources[@]}"; do
  cp -p -- "$HERE/$source_name" "$TMP/src/$source_name"
done

(
  cd "$HERE"
  srcdir=$TMP/src pkgdir=$pkgdir bash -c '
    set -Eeuo pipefail
    . ./PKGBUILD
    package
  '
) || fail 'package() failed'

for path in \
  etc/selinux/config \
  etc/nftables.conf \
  usr/bin/kibaos-selinux-init \
  usr/lib/systemd/system/kibaos-selinux-init.service \
  usr/share/licenses/kibaos-selinux/LICENSE; do
  [[ -f $pkgdir/$path ]] || fail "missing $path"
done
[[ -x $pkgdir/usr/bin/kibaos-selinux-init ]] || fail 'the init program is not executable'
[[ ! -e $pkgdir/usr/lib/initcpio/install/selinux ]] || fail 'the initramfs still runs semodule'
[[ ! -e $pkgdir/usr/lib/initcpio/hooks/selinux ]] || fail 'the initramfs hook is still shipped'
grep -Fxq 'SELINUX=enforcing' "$pkgdir/etc/selinux/config" || fail 'SELinux is not configured for enforcing mode'
grep -Fxq 'SELINUXTYPE=refpolicy-arch' "$pkgdir/etc/selinux/config" || fail 'the wrong policy type is configured'
grep -Fq 'policy drop;' "$pkgdir/etc/nftables.conf" || fail 'the firewall has no default-drop input policy'
grep -Fxq 'After=initrd.target local-fs.target' "$pkgdir/usr/lib/systemd/system/kibaos-selinux-init.service" || fail 'policy loading is not ordered after the root filesystems'
grep -Fq 'fixfiles -F -r /' "$pkgdir/usr/bin/kibaos-selinux-init" || fail 'the init program does not relabel before enforcement'
grep -Fq 'setenforce 1' "$pkgdir/usr/bin/kibaos-selinux-init" || fail 'the init program never enables enforcement'

mapfile -t info_sources < <(sed -n 's/^\tsource = //p' "$HERE/.SRCINFO")
[[ $(printf '%s\n' "${recipe_sources[@]}") == $(printf '%s\n' "${info_sources[@]}") ]] || fail '.SRCINFO sources differ from PKGBUILD'
count=$(sed -n 's/^\tsha256sums = .*/x/p' "$HERE/.SRCINFO" | wc -l)
[[ $count -eq ${#recipe_sources[@]} ]] || fail '.SRCINFO checksum count differs from its sources'

echo 'kibaos-selinux package contents test: PASS'
