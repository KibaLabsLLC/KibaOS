#!/usr/bin/env bash
# Create the exact, sorted package lock consumed by kibaos-install.
set -Eeuo pipefail

REPO_DIR=${1:?Usage: generate-package-lock.sh REPO_DIR OUTPUT [EXPECTED_NAMES]}
OUTPUT=${2:?Usage: generate-package-lock.sh REPO_DIR OUTPUT [EXPECTED_NAMES]}
EXPECTED=${3:-$(cd -- "$(dirname -- "$0")/.." && pwd -P)/expected-packages.txt}

command -v bsdtar >/dev/null || { echo 'generate-package-lock: bsdtar is required' >&2; exit 1; }
[[ -d $REPO_DIR ]] || { echo "generate-package-lock: repository not found: $REPO_DIR" >&2; exit 1; }
[[ -r $EXPECTED ]] || { echo "generate-package-lock: expected package list not found: $EXPECTED" >&2; exit 1; }

tmp=$(mktemp)
names=$(mktemp)
trap 'rm -f "$tmp" "$names"' EXIT

while IFS= read -r -d '' package; do
  filename=${package##*/}
  pkginfo=$(bsdtar -xOf "$package" .PKGINFO) || { echo "generate-package-lock: cannot read $filename" >&2; exit 1; }
  pkgname=$(awk -F ' = ' '$1 == "pkgname" {print $2; exit}' <<<"$pkginfo")
  pkgver=$(awk -F ' = ' '$1 == "pkgver" {print $2; exit}' <<<"$pkginfo")
  arch=$(awk -F ' = ' '$1 == "arch" {print $2; exit}' <<<"$pkginfo")
  [[ -n $pkgname && -n $pkgver && -n $arch ]] || { echo "generate-package-lock: incomplete .PKGINFO in $filename" >&2; exit 1; }
  printf '%s\n' "$pkgname" >>"$names"
  printf '%s %s %s %s %s\n' "$(sha256sum "$package" | awk '{print $1}')" "$filename" "$pkgname" "$pkgver" "$arch" >>"$tmp"
done < <(find "$REPO_DIR" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' -print0 | sort -z)

[[ -s $tmp ]] || { echo 'generate-package-lock: repository contains no package archives' >&2; exit 1; }
LC_ALL=C sort -u "$names" -o "$names"
LC_ALL=C sort -u "$EXPECTED" | sed '/^$/d;/^#/d' >"$tmp.expected"
trap 'rm -f "$tmp" "$names" "$tmp.expected"' EXIT
# Which names disagree, not only that the two lists do.
#
# This is the check that stops a build that got all the way to the image, and
# an undifferentiated diff leaves a maintainer counting package names by hand
# against a list in another file. The one word that is missing, or that was
# built and does not belong, is the whole of what is actionable here: a name
# that was renamed, a package whose PKGBUILD stopped producing it, or a
# repository that still carries something the release set dropped. The plain
# verdict is still printed last, because that is the sentence a build log is
# searched for.
missing_names=$(LC_ALL=C comm -23 "$tmp.expected" "$names")
unexpected_names=$(LC_ALL=C comm -13 "$tmp.expected" "$names")
if [[ -n $missing_names || -n $unexpected_names ]]; then
  if [[ -n $missing_names ]]; then
    printf 'generate-package-lock: the repository is missing %s of the release set names: %s\n' \
      "$(wc -w <<<"$missing_names" | tr -d ' ')" \
      "$(printf '%s ' $missing_names | sed 's/ $//')" >&2
  fi
  if [[ -n $unexpected_names ]]; then
    printf 'generate-package-lock: the repository carries these names the release set does not: %s\n' \
      "$(printf '%s ' $unexpected_names | sed 's/ $//')" >&2
  fi
  echo 'generate-package-lock: repository package names do not match the release set' >&2
  exit 1
fi
# The same name twice is two versions in one directory, and the lock has one
# line per name. pacman would then install whichever file it read last, which
# is a different image from the same repository on a different day.
duplicate_names=$(cut -d' ' -f3 "$tmp" | LC_ALL=C sort | uniq -d | tr '\n' ' ' | sed 's/ $//')
if [[ -n $duplicate_names ]]; then
  printf 'generate-package-lock: the repository has more than one version of: %s\n' \
    "$duplicate_names" >&2
  echo 'generate-package-lock: repository contains multiple versions of a package' >&2
  exit 1
fi

install -Dm0644 /dev/null "$OUTPUT"
{
  printf '%s\n' '# sha256 filename pkgname pkgver arch'
  LC_ALL=C sort -k3,3 "$tmp"
} >"$OUTPUT"
sha256sum -c <(awk -v dir="$REPO_DIR" '!/^#/ {print $1 "  " dir "/" $2}' "$OUTPUT") >/dev/null
printf '%s\n' "$OUTPUT"
