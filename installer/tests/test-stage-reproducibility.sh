#!/usr/bin/env bash
# Compare two identical stage-only profiles without building an ISO.
set -Eeuo pipefail
# These assertions are bare `grep -Fq` under `set -e`, so a stale expectation
# ends the run with an exit code and not one word about where. This makes each
# of them name itself on the way out. Guarded on errexit still being on,
# because a non-zero exit inside a deliberate `set +e` block is an expected
# result being collected, not an assertion giving up.
trap 'case $- in *e*) printf "%s: line %s gave up: %s\n" "${0##*/}" "$LINENO" "$BASH_COMMAND" >&2 ;; esac' ERR

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
install -d -m 0755 "$TMP/repo" "$TMP/package"

while IFS= read -r name; do
  [[ -n $name ]] || continue
  printf 'pkgname = %s\npkgver = 1.0-1\narch = any\n' "$name" \
    >"$TMP/package/.PKGINFO"
  bsdtar -cf "$TMP/repo/${name}-1.0-1-any.pkg.tar.zst" \
    -C "$TMP/package" .PKGINFO
done <"$ROOT/installer/expected-packages.txt"
printf '%s\n' 'local repository database' >"$TMP/repo/kibaos-core.db.tar.gz"

stage() {
  local output=$1
  env \
    KIBAOS_ARCH_SNAPSHOT=2026/07/12 \
    KIBAOS_REPO_DIR="$TMP/repo" \
    KIBAOS_ALLOW_UNSIGNED=1 \
    KIBAOS_INSTALLER_WORK_ROOT="$output" \
    SOURCE_DATE_EPOCH=1783814400 \
    "$ROOT/installer/build-iso.sh" --stage-only >/dev/null
  # The build-time file:// server necessarily contains the temporary staging
  # directory. Normalize only that fixture path before comparing profiles.
  sed -i "s|$output|$TMP/stage|g" "$output/profile/pacman.conf"
}

manifest() {
  local root=$1 path rel mode
  while IFS= read -r -d '' path; do
    rel=${path#"$root"/}
    mode=$(stat -c '%a' -- "$path")
    if [[ -d $path ]]; then
      printf 'D %s %s\n' "$rel" "$mode"
    elif [[ -L $path ]]; then
      printf 'L %s %s %s\n' "$rel" "$mode" "$(readlink -- "$path")"
    else
      printf 'F %s %s %s\n' "$rel" "$mode" "$(sha256sum "$path" | awk '{print $1}')"
    fi
  done < <(find "$root" -mindepth 1 \( -type d -o -type f -o -type l \) -print0 | sort -z)
}

stage "$TMP/one"
stage "$TMP/two"
manifest "$TMP/one/profile" >"$TMP/one.manifest"
manifest "$TMP/two/profile" >"$TMP/two.manifest"
if ! cmp -s "$TMP/one.manifest" "$TMP/two.manifest"; then
  diff -u "$TMP/one.manifest" "$TMP/two.manifest" >&2
  exit 1
fi

echo 'stage reproducibility test: PASS'
