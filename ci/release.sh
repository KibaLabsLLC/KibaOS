#!/usr/bin/env bash
# Turn a built ISO and signed repository into a GitHub release.
#
#   ci/release.sh check-repo
#       Check the hosted pacman repository (the kibaos-core release) the way
#       pacman will use it: the database is signed by the release key, and
#       every package and signature it names is up with the checksum it
#       records. Needs only curl, gpgv, bsdtar and python3; CI runs it weekly.
#   ci/release.sh fetch-published DIR
#       Download the hosted repository into DIR, checked against the digests
#       GitHub reports for each file, for the release build to reuse
#       (KIBAOS_PUBLISHED_REPO), so a version that is already published keeps
#       its published bytes.
#   ci/release.sh stage VERSION COMMIT ISO_DIR REPO_DIR OUT_DIR
#       Check the build, rename the ISO for VERSION, carry the signing key the
#       build published beside it, write the repository archive, SHA256SUMS and
#       its signature, and the release notes from the CHANGELOG section for
#       VERSION. Nothing leaves the machine.
#   ci/release.sh draft OUT_DIR
#       Tag the staged commit as vVERSION (or check an existing tag points at
#       it), push the tag, and create the GitHub release as a draft. A person
#       reads the draft and publishes it; this script never does.
#   ci/release.sh publish-repo OUT_DIR
#       After the release is public: bring the hosted pacman repository (the
#       kibaos-core) in line with the staged one, then download its
#       database back and check it. KIBAOS_RELEASE_DRY_RUN=1 prints the plan
#       and changes nothing.
#   ci/release.sh publish-repo --repo DIR
#       The same promotion for a signed repository directory a build produced,
#       with no staged release and no published ISO release to wait for; the
#       workflow runs this after every build. Every package, the database and
#       SHA256SUMS are checked against pins/kibaos-release.gpg first.
#       KIBAOS_RELEASE_DRY_RUN=1 prints the plan and changes nothing.
#   ci/release.sh aur OUT_DIR
#       After publish-repo: export the AUR packages from the vVERSION tag, with
#       chromiumos-ash-bin pinned to the chromiumos-ash package just published,
#       and push them (ci/publish-aur.sh). Without AUR_SSH_KEY it is a dry run.
#
# Signing uses the key whose fingerprint is in KIBAOS_RELEASE_FINGERPRINT,
# from whatever GNUPGHOME points at. The key never enters the repository;
# only its public half does, in pins/kibaos-release.gpg.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
GH_REPO=${KIBAOS_GH_REPO:-KibaLabsLLC/KibaOS}
REPO_TAG=${KIBAOS_REPO_TAG:-kibaos-core}
# The pacman repository the core OS ships from. Installed systems add
# [kibaos-core] and sync it for updates.
REPO_NAME=${KIBAOS_REPO_NAME:-kibaos-core}
REPO_BASE="https://github.com/${GH_REPO}/releases/download/${REPO_TAG}"
ISO_NAME=kibaos-1-x86_64.iso
PUBLIC_KEY=$ROOT/pins/kibaos-release.gpg
PUBLIC_FINGERPRINT=048C8D8F72232DA8EB9021826F3ADAA910402491

die() { printf 'release: %s\n' "$*" >&2; exit 1; }
say() { printf 'release: %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

fingerprint() {
  local fpr=${KIBAOS_RELEASE_FINGERPRINT:-}
  [[ $fpr =~ ^[0-9A-F]{40}$ ]] || die 'set KIBAOS_RELEASE_FINGERPRINT to the full release key fingerprint'
  printf '%s\n' "$fpr"
}

# gpg --verify prints the fingerprint of the key that made a good signature
# in its status output. A good signature from any other key is a failure.
verify_signature() {
  local sig=$1 file=$2 fpr=$3
  gpg --status-fd 1 --verify "$sig" "$file" 2>/dev/null |
    grep -Eq "^\[GNUPG:\] VALIDSIG ${fpr} " ||
    die "${file##*/} is not signed by ${fpr}"
}

# The same check against the pinned public key, for a machine with no
# release keyring (CI, or anyone checking the hosted repository).
verify_public() {
  local sig=$1 file=$2
  gpgv --status-fd 1 --keyring "$PUBLIC_KEY" "$sig" "$file" 2>/dev/null |
    grep -Eq "^\[GNUPG:\] VALIDSIG ${PUBLIC_FINGERPRINT} " ||
    die "${file##*/} is not signed by ${PUBLIC_FINGERPRINT}"
}

# name<TAB>sha256 for every file on the repository release, as GitHub
# reports it. This, not the SHA256SUMS file among them, is what is served.
hosted_digests() {
  local -a auth=()
  [[ -n ${GH_TOKEN:-${GITHUB_TOKEN:-}} ]] && auth=(-H "Authorization: Bearer ${GH_TOKEN:-${GITHUB_TOKEN:-}}")
  local body
  # The release is created by publish-repo on its first run, so a 404 here
  # means nothing has been published yet, not that this fails.
  body=$(curl -fsSL "${auth[@]}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/${GH_REPO}/releases/tags/${REPO_TAG}?per_page=100" 2>/dev/null) ||
    return 0
  printf '%s' "$body" |
    python3 -c '
import json, sys
for a in json.load(sys.stdin)["assets"]:
    d = a.get("digest") or ""
    if not d.startswith("sha256:"):
        sys.exit("release: GitHub reported no sha256 for " + a["name"])
    print(a["name"] + "\t" + d[7:])
' | sort
}

# GitHub can 404 a just-uploaded asset for a moment, so a read-back straight
# after the upload is retried. Anything still missing after that is real.
fetch_url() {
  local url=$1 out=$2 attempt
  for attempt in 1 2 3 4 5; do
    curl -fsSL -o "$out" "$url" && return 0
    sleep $((attempt * 2))
  done
  die "could not download ${url}"
}

changelog_section() {
  local version=$1
  awk -v v="$version" '
    $0 ~ "^## " { if (found) exit; if (index($0, "## " v ",") == 1 || $0 == "## " v) { found = 1; next } }
    found { print }
  ' "$ROOT/CHANGELOG.md"
}

cmd_stage() {
  local version=${1:?version} commit=${2:?commit} iso_dir=${3:?iso dir} repo_dir=${4:?repo dir} out=${5:?out dir}
  need gpg; need sha256sum; need git
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3, not ${version}"
  local fpr; fpr=$(fingerprint)
  commit=$(git -C "$ROOT" rev-parse --verify "${commit}^{commit}") || die "unknown commit ${commit}"
  git -C "$ROOT" fetch -q origin main
  git -C "$ROOT" merge-base --is-ancestor "$commit" origin/main ||
    die "${commit} is not on origin/main; release only what is public"

  local notes; notes=$(changelog_section "$version")
  [[ -n ${notes//[[:space:]]/} ]] || die "CHANGELOG.md has no section for ${version}"

  local iso=$iso_dir/$ISO_NAME
  for f in "$iso" "$iso.sig" "$iso.sbom.spdx.json" "$iso.sbom.spdx.json.sig" "$iso.build-info" "$repo_dir/${REPO_NAME}.db" "$repo_dir/SHA256SUMS"; do
    [[ -f $f ]] || die "missing ${f}"
  done
  grep -qx "iso_signing_fingerprint=${fpr}" "$iso.build-info" || die 'the ISO was not built for the release key'
  grep -qx "repo_fingerprint=${fpr}" "$iso.build-info" || die 'the ISO trusts a repository key other than the release key'
  # The build writes the public half of the key that signed the image beside
  # it. Carried into the release, an image and its own key are enough to check
  # the signature; the key still has to be the release key, so this can only
  # publish a signer the checks below accept.
  local iso_signing_key
  iso_signing_key=$(sed -n 's/^iso_signing_key=//p' "$iso.build-info" | head -1)
  if [[ -n $iso_signing_key && $iso_signing_key != not-created ]]; then
    local key_listing
    [[ $iso_signing_key != */* ]] || die "iso_signing_key is not a file name: ${iso_signing_key}"
    [[ -s $iso_dir/$iso_signing_key ]] || die "missing ISO signing key: $iso_dir/$iso_signing_key"
    key_listing=$(gpg --batch --with-colons --show-keys "$iso_dir/$iso_signing_key" 2>/dev/null) ||
      die "the published ISO signing key cannot be read: $iso_dir/$iso_signing_key"
    if awk -F: '$1 == "sec" {found=1} END {exit !found}' <<<"$key_listing"; then
      die 'the published ISO signing key contains a secret key'
    fi
    awk -F: '$1 == "fpr" {print toupper($10)}' <<<"$key_listing" | grep -Fxq "$fpr" ||
      die 'the published ISO signing key is not the release key'
  fi
  verify_signature "$iso.sig" "$iso" "$fpr"
  verify_signature "$iso.sbom.spdx.json.sig" "$iso.sbom.spdx.json" "$fpr"
  verify_signature "$repo_dir/${REPO_NAME}.db.sig" "$repo_dir/${REPO_NAME}.db" "$fpr"
  (cd "$repo_dir" && sha256sum -c --quiet SHA256SUMS) || die 'the repository does not match its SHA256SUMS'
  local pkg
  for pkg in "$repo_dir"/*.pkg.tar.*; do
    [[ $pkg == *.sig ]] && continue
    verify_signature "$pkg.sig" "$pkg" "$fpr"
  done
  say 'the ISO, SBOM, database and every package are signed by the release key'

  [[ ! -e $out ]] || die "${out} already exists"
  mkdir -p "$out"
  local base="kibaos-v${version}-x86_64"
  cp "$iso" "$out/$base.iso"
  cp "$iso.sig" "$out/$base.iso.sig"
  cp "$iso.sbom.spdx.json" "$out/$base.iso.sbom.spdx.json"
  cp "$iso.sbom.spdx.json.sig" "$out/$base.iso.sbom.spdx.json.sig"
  cp "$iso.build-info" "$out/$base.iso.build-info"
  if [[ -n $iso_signing_key && $iso_signing_key != not-created ]]; then
    cp "$iso_dir/$iso_signing_key" "$out/$base.iso.signing-key.gpg"
    sed -i "s|^iso_signing_key=.*|iso_signing_key=${base}.iso.signing-key.gpg|" \
      "$out/$base.iso.build-info"
  fi
  # The build records the names of the files it wrote, and the release renames
  # the ISO. Left alone, the copied record would name sidecars that are not in
  # the release, so every name it carries is pointed at what is actually here.
  # Nothing signed changes: these are references, and the digest fields are
  # untouched.
  sed -i \
    -e "s|^iso_signature=.*|iso_signature=${base}.iso.sig|" \
    -e "s|^sbom_signature=.*|sbom_signature=${base}.iso.sbom.spdx.json.sig|" \
    -e "s|^sbom_file=.*|sbom_file=${base}.iso.sbom.spdx.json|" \
    "$out/$base.iso.build-info"
  (cd "$out" && sha256sum "$base.iso" >"$base.iso.sha256")
  gpg --armor --export "$fpr" >"$out/kibaos-repository.asc"
  gpg --export "$fpr" >"$out/kibaos-repository.gpg"

  local epoch stage
  epoch=$(sed -n 's/^source_date_epoch=//p' "$iso.build-info")
  stage=$(mktemp -d)
  mkdir "$stage/repository"
  cp -a "$repo_dir/." "$stage/repository/"
  tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@${epoch:-0}" \
    -C "$stage" -czf "$out/$base-repository.tar.gz" repository
  rm -rf -- "$stage"
  mkdir "$out/repository"
  cp -a "$repo_dir/." "$out/repository/"

  local -a checksummed=(
    kibaos-repository.asc kibaos-repository.gpg "$base.iso" "$base.iso.sig"
    "$base.iso.sha256" "$base.iso.build-info" "$base.iso.sbom.spdx.json"
    "$base.iso.sbom.spdx.json.sig" "$base-repository.tar.gz"
  )
  [[ ! -f $out/$base.iso.signing-key.gpg ]] ||
    checksummed+=("$base.iso.signing-key.gpg")
  (cd "$out" && sha256sum "${checksummed[@]}" >SHA256SUMS)
  gpg --batch --yes --local-user "$fpr" --detach-sign -o "$out/SHA256SUMS.sig" "$out/SHA256SUMS"
  verify_signature "$out/SHA256SUMS.sig" "$out/SHA256SUMS" "$fpr"

  local iso_sum repo_sum
  iso_sum=$(cut -d' ' -f1 "$out/$base.iso.sha256")
  repo_sum=$(sha256sum "$out/$base-repository.tar.gz" | cut -d' ' -f1)
  {
    printf '%s\n' "$notes"
    printf '\n## Verify\n\n'
    printf '    gpg --import kibaos-repository.asc\n'
    printf '    gpg --verify SHA256SUMS.sig SHA256SUMS\n'
    printf '    sha256sum -c --ignore-missing SHA256SUMS\n'
    printf '    gpg --verify %s.iso.sig %s.iso\n' "$base" "$base"
    if [[ -f $out/$base.iso.signing-key.gpg ]]; then
      # ./ because gpgv resolves a bare --keyring name against its homedir.
      printf '    gpgv --keyring ./%s.iso.signing-key.gpg %s.iso.sig %s.iso\n' \
        "$base" "$base" "$base"
    fi
    printf '\n'
    printf -- '- ISO SHA-256: `%s`\n' "$iso_sum"
    printf -- '- Repository archive SHA-256: `%s`\n' "$repo_sum"
    printf -- '- Release key: `%s`\n' "$fpr"
  } >"$out/notes.md"
  printf 'version=%s\ncommit=%s\nfingerprint=%s\n' "$version" "$commit" "$fpr" >"$out/release.env"
  say "staged ${version} from ${commit:0:12} in ${out}"
  say "edit ${out}/notes.md if the release wants an introduction, then run: ci/release.sh draft ${out}"
}

load_stage() {
  local out=$1
  [[ -f $out/release.env ]] || die "${out} was not made by ci/release.sh stage"
  # shellcheck disable=SC1091
  source "$out/release.env"
  (cd "$out" && sha256sum -c --quiet SHA256SUMS) || die "${out} no longer matches its SHA256SUMS"
  verify_signature "$out/SHA256SUMS.sig" "$out/SHA256SUMS" "$fingerprint"
}

cmd_draft() {
  local out=${1:?out dir}
  need gh; need gpg
  load_stage "$out"
  local tag="v${version}" existing
  if existing=$(git -C "$ROOT" rev-parse -q --verify "refs/tags/${tag}^{commit}"); then
    [[ $existing == "$commit" ]] || die "${tag} already points at ${existing:0:12}, not ${commit:0:12}"
  else
    git -C "$ROOT" tag "$tag" "$commit"
  fi
  git -C "$ROOT" push origin "refs/tags/${tag}"
  local base="kibaos-v${version}-x86_64"
  local -a assets=(
    "$out/$base.iso" "$out/$base.iso.sig" "$out/$base.iso.sha256"
    "$out/$base.iso.build-info" "$out/$base.iso.sbom.spdx.json"
    "$out/$base.iso.sbom.spdx.json.sig" "$out/$base-repository.tar.gz"
    "$out/kibaos-repository.asc" "$out/kibaos-repository.gpg"
    "$out/SHA256SUMS" "$out/SHA256SUMS.sig"
  )
  [[ ! -f $out/$base.iso.signing-key.gpg ]] ||
    assets+=("$out/$base.iso.signing-key.gpg")
  gh release create "$tag" -R "$GH_REPO" --draft --verify-tag \
    --title "KibaOS ${version}" --notes-file "$out/notes.md" \
    "${assets[@]}"
  # GitHub records a digest for every asset. Each one has to be the file here.
  local name digest
  while read -r name digest; do
    [[ $digest == "sha256:$(sha256sum "$out/$name" | cut -d' ' -f1)" ]] ||
      die "the uploaded ${name} does not match the staged file"
  done < <(gh release view "$tag" -R "$GH_REPO" --json assets -q '.assets[] | "\(.name) \(.digest)"')
  say "draft ${tag} is up and every asset matches; publish it with: gh release edit ${tag} -R ${GH_REPO} --draft=false --latest"
}

# A repository directory the build itself produced, with no staged release
# behind it (CI): every package, the database and SHA256SUMS have to carry a
# signature by the key in pins/kibaos-release.gpg before anything is uploaded.
# It checks against the pin rather than a local keyring, so a machine that
# never held the release key can run it.
verify_repository_dir() {
  local dir=$1 pkg
  [[ -d $dir ]] || die "no repository directory: ${dir}"
  [[ -f $dir/${REPO_NAME}.db ]] || die "missing ${dir}/${REPO_NAME}.db"
  [[ -f $dir/SHA256SUMS ]] || die "missing ${dir}/SHA256SUMS"
  verify_public "$dir/${REPO_NAME}.db.sig" "$dir/${REPO_NAME}.db"
  verify_public "$dir/SHA256SUMS.sig" "$dir/SHA256SUMS"
  (cd "$dir" && sha256sum -c --quiet SHA256SUMS) ||
    die 'the repository does not match its SHA256SUMS'
  for pkg in "$dir"/*.pkg.tar.*; do
    [[ $pkg == *.sig ]] && continue
    verify_public "$pkg.sig" "$pkg"
  done
  say 'every package and the database are signed by the release key'
}

cmd_publish_repo() {
  local local_repo version= verify_with_pin=
  need gh; need gpg; need curl
  if [[ ${1:-} == --repo ]]; then
    verify_with_pin=1
    # A signed repository a build produced: promote it without the staged
    # release (and the published ISO release) the manual path waits for.
    local_repo=${2:?--repo needs a repository directory}
    verify_repository_dir "$local_repo"
  else
    local out=${1:?out dir}
    load_stage "$out"
    local draft
    draft=$(gh release view "v${version}" -R "$GH_REPO" --json isDraft -q .isDraft) ||
      die "there is no release v${version}"
    [[ $draft == false ]] || die "v${version} is still a draft; publish it before its packages"
    local_repo="$out/repository"
  fi

  if ! gh release view "$REPO_TAG" -R "$GH_REPO" >/dev/null 2>&1; then
    if [[ -n ${KIBAOS_RELEASE_DRY_RUN:-} ]]; then
      say "dry run: the ${REPO_TAG} release does not exist and would be created"
    else
      say "creating the ${REPO_TAG} repository release"
      gh release create "$REPO_TAG" -R "$GH_REPO" \
        --title 'KibaOS core package repository' \
        --notes 'Signed pacman repository the KibaOS core system updates from.'
    fi
  fi

  local hosted
  hosted=$(mktemp -d)
  # What GitHub serves, not the SHA256SUMS file among it: that file can say
  # one thing while an older upload of a package is what is really there.
  hosted_digests | awk -F '\t' '{ print $2 "  " $1 }' >"$hosted/SHA256SUMS"

  # Packages and their signatures first, the database after them, so a client
  # that syncs mid-update never sees a database naming a file that is not up.
  # SHA256SUMS lists every package, signature and database archive, and the
  # four names pacman fetches are real files in it too, so those are routed
  # last instead of going up with the packages.
  local -a upload_first=() upload_last=() remove=()
  local sum name
  while read -r sum name; do
    grep -qxF "${sum}  ${name}" "$hosted/SHA256SUMS" && continue
    case $name in
      "${REPO_NAME}.db"|"${REPO_NAME}.db".*|"${REPO_NAME}.files"|"${REPO_NAME}.files".*)
        upload_last+=("$local_repo/$name") ;;
      *) upload_first+=("$local_repo/$name") ;;
    esac
  done <"$local_repo/SHA256SUMS"
  # Every file goes up once, and the four names plus the manifest always go up
  # last even when the hosted copy already matches: a client reads them by
  # name, so they have to describe what is up now.
  local -A queued=()
  for name in "${upload_first[@]}" "${upload_last[@]}"; do
    queued[${name##*/}]=1
  done
  for name in "${REPO_NAME}.db" "${REPO_NAME}.db.sig" \
              "${REPO_NAME}.files" "${REPO_NAME}.files.sig" \
              SHA256SUMS SHA256SUMS.sig; do
    [[ -n ${queued[$name]:-} ]] || upload_last+=("$local_repo/$name")
  done
  # The hosted list is every asset, which includes the names SHA256SUMS does
  # not list (the four pacman fetches and SHA256SUMS itself), so what goes up
  # is never a candidate for removal.
  mapfile -t remove < <(comm -13 <({ awk '{print $2}' "$local_repo/SHA256SUMS"
                                     printf '%s\n' "${upload_last[@]##*/}"; } | sort -u) \
                                 <(awk '{print $2}' "$hosted/SHA256SUMS" | sort))

  say "packages to upload: ${#upload_first[@]}, database files: ${#upload_last[@]}, assets to remove: ${#remove[@]}"
  if [[ -n ${KIBAOS_RELEASE_DRY_RUN:-} ]]; then
    printf '  upload %s\n' "${upload_first[@]##*/}" "${upload_last[@]##*/}"
    (( ${#remove[@]} == 0 )) || printf '  remove %s\n' "${remove[@]}"
    rm -rf -- "$hosted"
    say 'dry run: nothing was changed'
    return
  fi
  (( ${#upload_first[@]} == 0 )) || gh release upload "$REPO_TAG" -R "$GH_REPO" --clobber "${upload_first[@]}"
  gh release upload "$REPO_TAG" -R "$GH_REPO" --clobber "${upload_last[@]}"
  for name in "${remove[@]}"; do
    gh release delete-asset "$REPO_TAG" "$name" -R "$GH_REPO" -y
  done

  local check
  check=$(mktemp -d)
  fetch_url "https://github.com/${GH_REPO}/releases/download/${REPO_TAG}/${REPO_NAME}.db" \
    "$check/${REPO_NAME}.db"
  fetch_url "https://github.com/${GH_REPO}/releases/download/${REPO_TAG}/${REPO_NAME}.db.sig" \
    "$check/${REPO_NAME}.db.sig"
  cmp -s "$check/${REPO_NAME}.db" "$local_repo/${REPO_NAME}.db" || die 'the hosted database is not the staged one'
  if [[ -n $verify_with_pin ]]; then
    verify_public "$check/${REPO_NAME}.db.sig" "$check/${REPO_NAME}.db"
  else
    verify_signature "$check/${REPO_NAME}.db.sig" "$check/${REPO_NAME}.db" "$fingerprint"
  fi
  rm -rf -- "$hosted" "$check"
  if [[ -n $version ]]; then
    say "the hosted repository serves the ${version} database, signed by the release key"
  else
    say 'the hosted repository serves the current database, signed by the release key'
  fi
  cmd_check_repo
}

cmd_check_repo() {
  need curl; need gpgv; need bsdtar; need python3
  local tmp problems=0 name sum
  tmp=$(mktemp -d)
  hosted_digests >"$tmp/digests"
  digest() { awk -F '\t' -v n="$1" '$1 == n { print $2 }' "$tmp/digests"; }
  problem() { printf 'release: check-repo: %s\n' "$*" >&2; problems=$((problems + 1)); }

  local db
  for db in "${REPO_NAME}.db" "${REPO_NAME}.files"; do
    fetch_url "$REPO_BASE/$db" "$tmp/$db"
    fetch_url "$REPO_BASE/$db.sig" "$tmp/$db.sig"
    verify_public "$tmp/$db.sig" "$tmp/$db"
    [[ $(digest "$db") == "$(digest "$db.tar.gz")" && $(digest "$db.sig") == "$(digest "$db.tar.gz.sig")" ]] ||
      problem "${db} and ${db}.tar.gz are not the same file"
  done

  # Every package the database names is up, with the checksum it records and
  # the signature it embeds. pacman refuses a download that differs.
  mkdir "$tmp/db"
  bsdtar -xf "$tmp/${REPO_NAME}.db" -C "$tmp/db"
  local -A named=()
  local desc file want sig
  for desc in "$tmp"/db/*/desc; do
    file=$(sed -n '/^%FILENAME%$/{n;p;q}' "$desc")
    want=$(sed -n '/^%SHA256SUM%$/{n;p;q}' "$desc")
    # repo-add embeds the signature only with --include-sigs; pacman then
    # uses the embedded one, so it has to be the one that is uploaded.
    sig=$(sed -n '/^%PGPSIG%$/{n;p;q}' "$desc")
    named[$file]=1 named[$file.sig]=1
    case $(digest "$file") in
      "") problem "${file} is in the database but not uploaded" ;;
      "$want") ;;
      *) problem "${file} is not the file the database describes; pacman will refuse it" ;;
    esac
    [[ -n $(digest "$file.sig") ]] || problem "${file}.sig is not uploaded"
    if [[ -n $sig && $(digest "$file.sig") != "$(base64 -d <<<"$sig" | sha256sum | cut -d' ' -f1)" ]]; then
      problem "${file}.sig is not the signature the database carries"
    fi
  done

  # Nothing stale is left beside them, and SHA256SUMS describes what is up.
  while IFS=$'\t' read -r name sum; do
    case $name in
      "${REPO_NAME}.db"|"${REPO_NAME}.db".*|"${REPO_NAME}.files"|"${REPO_NAME}.files".*|SHA256SUMS|SHA256SUMS.sig) ;;
      *) [[ -n ${named[$name]:-} ]] || problem "${name} is uploaded but the database does not name it" ;;
    esac
  done <"$tmp/digests"
  fetch_url "$REPO_BASE/SHA256SUMS" "$tmp/SHA256SUMS"
  while read -r sum name; do
    [[ $(digest "$name") == "$sum" ]] || problem "SHA256SUMS is wrong about ${name}"
  done <"$tmp/SHA256SUMS"

  rm -rf -- "$tmp"
  (( problems == 0 )) || die "the hosted repository has ${problems} problem(s)"
  say "the hosted repository is consistent: ${#named[@]} package files, database signed by ${PUBLIC_FINGERPRINT}"
}

cmd_fetch_published() {
  local dir=${1:?dir} name sum
  need curl; need sha256sum; need gpgv
  mkdir -p "$dir"
  hosted_digests >"$dir/.digests"
  while IFS=$'\t' read -r name sum; do
    [[ $name == *.pkg.tar.* ]] || continue
    [[ -f $dir/$name ]] && [[ $(sha256sum "$dir/$name" | cut -d' ' -f1) == "$sum" ]] && continue
    curl -fsSL -o "$dir/$name" "$REPO_BASE/$name"
    [[ $(sha256sum "$dir/$name" | cut -d' ' -f1) == "$sum" ]] || die "${name} downloaded with the wrong checksum"
  done <"$dir/.digests"
  for name in "$dir"/*.pkg.tar.*; do
    [[ $name == *.sig ]] && continue
    verify_public "$name.sig" "$name"
  done
  rm -f "$dir/.digests"
  say "fetched the published packages into ${dir}, each signed by the release key"
}

cmd_aur() {
  local out=${1:?out dir}
  need gpg; need curl
  load_stage "$out"
  # The export copies the PKGBUILDs from this checkout and the sources from
  # the tag, so the two have to be the same tree.
  [[ $(git -C "$ROOT" rev-parse HEAD) == "$commit" ]] ||
    die "check out ${commit:0:12} (v${version}) before exporting its AUR packages"
  [[ -z $(git -C "$ROOT" status --porcelain --untracked-files=no) ]] ||
    die 'the checkout has uncommitted changes'
  local -a ash=("$out"/repository/chromiumos-ash-[0-9]*.pkg.tar.zst)
  [[ -f ${ash[0]} ]] || die "the staged repository has no chromiumos-ash package"
  (( ${#ash[@]} == 1 )) || die "the staged repository has ${#ash[@]} chromiumos-ash packages"
  # chromiumos-ash-bin downloads the package from the hosted repository, so it
  # has to be the published file, byte for byte, before the AUR names it.
  local name=${ash[0]##*/}
  hosted_digests | grep -qxF "${name}"$'\t'"$(sha256sum "${ash[0]}" | cut -d' ' -f1)" ||
    die "${name} is not on ${REPO_TAG} yet; run publish-repo first"
  local export
  export=$(mktemp -d)
  KIBAOS_AUR_OUTPUT="$export/aur" KIBAOS_AUR_REF="v${version}" \
    KIBAOS_AUR_CHROMIUM_PACKAGE="${ash[0]}" "$ROOT/ci/export-aur-bundles.sh"
  "$ROOT/ci/publish-aur.sh" "$export/aur"
  rm -rf -- "${export:?}"
}

case ${1:-} in
  check-repo) shift; cmd_check_repo "$@" ;;
  fetch-published) shift; cmd_fetch_published "$@" ;;
  stage) shift; cmd_stage "$@" ;;
  draft) shift; cmd_draft "$@" ;;
  publish-repo) shift; cmd_publish_repo "$@" ;;
  aur) shift; cmd_aur "$@" ;;
  *) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
