#!/usr/bin/env bash
# Sign the objects a KibaOS release is made of, in a pass of its own.
#
#   ci/sign-release-artifacts.sh --repo-dir DIR --keyring PUB.gpg \
#       --expect-fingerprint FPR [--key FPR] [--sign-dir DIR]... \
#       [--iso FILE]... [--archive-out DIR]
#
# The build runs without the signing key. The compile stage never sees it, and
# neither does anything that executes code from the source tree: this script is
# the one place the key is used, it runs against finished artifacts, and it
# verifies every signature it makes against the published public key before it
# exits. That is the whole point of it being a separate program; keeping the
# signing calls inside the build is how the key ended up owned by the compile
# user in the first place.
#
# What it signs:
#   * every package in --repo-dir and in each --sign-dir (detached .sig)
#   * the pacman database and files database of --repo-dir (repo-add --sign,
#     with --include-sigs so pacman checks the embedded package signature)
#   * the repository SHA256SUMS
#   * every --iso (detached .sig) and a one-record .sha256 beside it
#   * a signed repository archive in --archive-out, when given
#
# It is all or nothing. The first artifact that cannot be signed and verified
# fails the run, and a key that is not the expected release key is refused
# before anything is written.
#
# Environment: GNUPGHOME must hold the secret key. Nothing is read from the
# caller's shell that could put key material on a command line.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_NAME=${KIBAOS_REPO_NAME:-kibaos-core}

REPO_DIR=
KEYRING=
EXPECT_FINGERPRINT=
KEY=
ARCHIVE_OUT=
iso_files=()
sign_dirs=()

usage() {
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'sign-release-artifacts: %s\n' "$*" >&2; exit 1; }

need() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

while (( $# )); do
  case $1 in
    --repo-dir) REPO_DIR=${2:?--repo-dir needs a value}; shift 2 ;;
    --sign-dir) sign_dirs+=("${2:?--sign-dir needs a value}"); shift 2 ;;
    --iso) iso_files+=("${2:?--iso needs a value}"); shift 2 ;;
    --keyring) KEYRING=${2:?--keyring needs a value}; shift 2 ;;
    --expect-fingerprint) EXPECT_FINGERPRINT=${2:?--expect-fingerprint needs a value}; shift 2 ;;
    --key) KEY=${2:?--key needs a value}; shift 2 ;;
    --archive-out) ARCHIVE_OUT=${2:?--archive-out needs a value}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n ${GNUPGHOME:-} && -d ${GNUPGHOME} ]] ||
  die 'GNUPGHOME must name the keyring that holds the signing key'
need gpg
need gpgv
need sha256sum

# The key that will sign. Only a key whose primary fingerprint is the release
# fingerprint may sign, so a misconfigured secret fails here rather than
# publishing artifacts nothing can verify.
normalized_expected=${EXPECT_FINGERPRINT//[[:space:]]/}
normalized_expected=${normalized_expected^^}
if [[ -n ${normalized_expected} ]]; then
  [[ ${normalized_expected} =~ ^[0-9A-F]{40,64}$ ]] ||
    die '--expect-fingerprint must be a full fingerprint'
fi

mapfile -t secret_fingerprints < <(
  gpg --batch --with-colons --list-secret-keys 2>/dev/null |
    awk -F: '$1 == "fpr" { print toupper($10) }'
)
(( ${#secret_fingerprints[@]} > 0 )) ||
  die 'GNUPGHOME holds no secret key'

if [[ -n ${KEY} ]]; then
  normalized_key=${KEY//[[:space:]]/}
  normalized_key=${normalized_key^^}
  grep -Fxq "${normalized_key}" < <(printf '%s\n' "${secret_fingerprints[@]}") ||
    die "no secret key with fingerprint ${normalized_key} in GNUPGHOME"
else
  (( ${#secret_fingerprints[@]} == 1 )) ||
    die 'GNUPGHOME holds more than one secret key; name one with --key'
  normalized_key=${secret_fingerprints[0]}
fi

if [[ -n ${normalized_expected} && ${normalized_key} != "${normalized_expected}" ]]; then
  die "the signing key ${normalized_key} is not the release key ${normalized_expected}"
fi
KEY=${normalized_key}

# A published keyring carrying a secret key would let anybody re-sign a
# tampered package, so it is refused instead of trusted.
if [[ -n ${KEYRING} ]]; then
  [[ -r ${KEYRING} ]] || die "keyring is not readable: ${KEYRING}"
  if gpg --batch --show-keys --with-colons "${KEYRING}" 2>/dev/null |
      awk -F: '$1 == "sec" || $1 == "ssb" { found = 1 } END { exit !found }'; then
    die "the verification keyring contains a secret key: ${KEYRING}"
  fi
else
  # Export the public half beside the artifacts, and use exactly that file to
  # check what this run signed.
  KEYRING=$(mktemp)
  cleanup_keyring=1
  trap '[[ ${cleanup_keyring:-0} == 1 ]] && rm -f -- "${KEYRING}"' EXIT
  gpg --batch --export "${KEY}" >"${KEYRING}" ||
    die 'could not export the public key'
  [[ -s ${KEYRING} ]] || die 'the exported public key is empty'
fi

verify_sig() {
  local signature=$1 payload=$2 label=$3 status signer primary
  [[ -s ${signature} ]] || die "${label}: no signature was made"
  if ! status=$(gpgv --status-fd 1 --keyring "${KEYRING}" \
      "${signature}" "${payload}" 2>/dev/null); then
    die "${label}: signature does not verify against ${KEYRING}"
  fi
  signer=$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print toupper($3); exit }' <<<"${status}")
  primary=$(awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print toupper($NF); exit }' <<<"${status}")
  [[ ${signer} == "${KEY}" || ${primary} == "${KEY}" ]] ||
    die "${label}: signed by ${signer:-nobody}, not ${KEY}"
}

sign_file() {
  local file=$1
  [[ -f ${file} ]] || die "not a file: ${file}"
  rm -f -- "${file}.sig"
  gpg --batch --yes --local-user "${KEY}" \
    --detach-sign --output "${file}.sig" "${file}" >/dev/null 2>&1 ||
    die "could not sign ${file}"
  chmod 0644 "${file}.sig"
  verify_sig "${file}.sig" "${file}" "${file##*/}"
}

# A package a later build renamed or withdrew leaves its old signature behind.
# A signature with no package is not a published file: drop it before the
# checksum manifest is written, so it cannot end up in SHA256SUMS and be
# served as if it described something. Only package signatures are examined;
# the database, ISO and manifest signatures have payloads of their own.
remove_orphan_signatures() {
  local dir=$1 sig removed=0
  while IFS= read -r -d '' sig; do
    [[ -f ${sig%.sig} ]] && continue
    rm -f -- "$sig"
    printf 'removed stale signature: %s\n' "${sig##*/}"
    removed=$((removed + 1))
  done < <(find "$dir" -maxdepth 1 -type f -name '*.pkg.tar.*.sig' \
    -print0 | sort -z)
  (( removed == 0 )) ||
    printf 'removed %d stale package signature(s) from %s\n' "$removed" "$dir"
}

sign_packages_in() {
  local dir=$1 file signed=0
  [[ -d ${dir} ]] || die "not a directory: ${dir}"
  remove_orphan_signatures "${dir}"
  while IFS= read -r -d '' file; do
    sign_file "${file}"
    signed=$((signed + 1))
  done < <(find "${dir}" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' -print0 | sort -z)
  (( signed > 0 )) || die "no packages to sign in ${dir}"
  printf 'signed %d package(s) in %s\n' "${signed}" "${dir}"
}

if [[ -n ${REPO_DIR} ]]; then
  [[ -d ${REPO_DIR} ]] || die "not a directory: ${REPO_DIR}"
  need repo-add
  sign_packages_in "${REPO_DIR}"

  # repo-add is the only thing that may write the databases, and it signs them
  # with the same key. It is rebuilt from scratch so a stale entry cannot
  # survive a package that was renamed or withdrawn.
  rm -f -- "${REPO_DIR}/${REPO_NAME}.db"* "${REPO_DIR}/${REPO_NAME}.files"*
  mapfile -d '' packages < <(
    find "${REPO_DIR}" -maxdepth 1 -type f -name '*.pkg.tar.*' ! -name '*.sig' -print0 | sort -z
  )
  ((${#packages[@]} > 0)) || die "no packages in ${REPO_DIR}"
  repo-add --quiet --sign --include-sigs --key "${KEY}" \
    "${REPO_DIR}/${REPO_NAME}.db.tar.gz" "${packages[@]}" ||
    die 'repo-add could not build and sign the database'

  # repo-add links pacman's four default names at the archives. A mirror that
  # serves files by name (a release, a plain directory) cannot follow a link,
  # so the links become real copies and the archives stay for repo-add.
  for entry in "${REPO_NAME}.db" "${REPO_NAME}.files" \
               "${REPO_NAME}.db.sig" "${REPO_NAME}.files.sig"; do
    [[ -L ${REPO_DIR}/${entry} ]] || continue
    target=$(readlink -f -- "${REPO_DIR}/${entry}")
    [[ -f ${target} ]] || die "broken repository link: ${entry}"
    rm -f -- "${REPO_DIR}/${entry}"
    cp -f -- "${target}" "${REPO_DIR}/${entry}"
    chmod 0644 "${REPO_DIR}/${entry}"
  done

  verify_sig "${REPO_DIR}/${REPO_NAME}.db.tar.gz.sig" \
    "${REPO_DIR}/${REPO_NAME}.db.tar.gz" "${REPO_NAME}.db.tar.gz"
  verify_sig "${REPO_DIR}/${REPO_NAME}.files.tar.gz.sig" \
    "${REPO_DIR}/${REPO_NAME}.files.tar.gz" "${REPO_NAME}.files.tar.gz"

  REPO_DIR="${REPO_DIR}" bash "${SCRIPT_DIR}/write-release-checksums.sh"
  sign_file "${REPO_DIR}/SHA256SUMS"

  if [[ -n ${ARCHIVE_OUT} ]]; then
    mkdir -p "${ARCHIVE_OUT}"
    archive="${ARCHIVE_OUT}/${REPO_NAME}-repository.tar.gz"
    rm -f -- "${archive}" "${archive}.sig"
    tar --sort=name --owner=0 --group=0 --numeric-owner \
      --transform "s,^$(basename "${REPO_DIR}"),repository," \
      -C "$(dirname "$(readlink -f -- "${REPO_DIR}")")" \
      -czf "${archive}" "$(basename "$(readlink -f -- "${REPO_DIR}")")" ||
      die 'could not archive the repository'
    chmod 0644 "${archive}"
    sign_file "${archive}"
  fi

  printf 'repository %s is signed and verified: %s package(s)\n' \
    "${REPO_NAME}" "${#packages[@]}"
fi

for dir in "${sign_dirs[@]}"; do
  sign_packages_in "${dir}"
done

for iso in "${iso_files[@]}"; do
  [[ -f ${iso} ]] || die "missing ISO: ${iso}"
  sign_file "${iso}"
  checksum="${iso}.sha256"
  ( cd "$(dirname "${iso}")" && sha256sum "$(basename "${iso}")" >"${checksum}.tmp" ) ||
    die "could not checksum ${iso}"
  mv -f -- "${checksum}.tmp" "${checksum}"
  chmod 0644 "${checksum}"
  sign_file "${checksum}"
  printf 'ISO %s is signed and verified\n' "$(basename "${iso}")"
done

if [[ -n ${REPO_DIR} ]]; then
  printf 'release key: %s\n' "${KEY}"
  printf 'public key:  %s\n' "${KEYRING}"
fi
